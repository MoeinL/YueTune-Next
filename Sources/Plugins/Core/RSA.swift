import Foundation

/// RSA public-key encryption for `coda.crypto.rsa.encrypt`: PEM / base64 DER
/// (SPKI or PKCS#1) keys or a hex modulus, padding `pkcs1`, `oaep`,
/// `oaep-sha256` or `none`. Pure Swift so every key format and padding mode
/// behaves the same on both platforms.
enum RSAEncryptor {
    enum RSAError: LocalizedError {
        case invalidKey
        case messageTooLong
        var errorDescription: String? {
            switch self {
            case .invalidKey: return "RSA 公钥无效"
            case .messageTooLong: return "RSA 加密的数据太长"
            }
        }
    }

    struct PublicKey {
        var modulus: BigUInt
        var exponent: BigUInt
        var byteLength: Int
    }

    /// `hash` is SHA-1 or SHA-256 for OAEP; `random` supplies padding bytes.
    static func encrypt(_ message: [UInt8], key: PublicKey, padding: String,
                        sha1: @escaping ([UInt8]) -> [UInt8], sha256: @escaping ([UInt8]) -> [UInt8],
                        random: (Int) -> [UInt8]) throws -> [UInt8] {
        let k = key.byteLength
        var block: [UInt8]
        switch padding {
        case "none":
            guard message.count <= k else { throw RSAError.messageTooLong }
            block = [UInt8](repeating: 0, count: k - message.count) + message
        case "oaep", "oaep-sha1", "oaep-sha256":
            let useSHA256 = padding == "oaep-sha256"
            let hash: ([UInt8]) -> [UInt8] = { useSHA256 ? sha256($0) : sha1($0) }
            let hLen = hash([]).count
            guard message.count <= k - 2 * hLen - 2 else { throw RSAError.messageTooLong }
            let lHash = hash([])
            let ps = [UInt8](repeating: 0, count: k - message.count - 2 * hLen - 2)
            let db = lHash + ps + [0x01] + message
            let seed = random(hLen)
            let dbMask = mgf1(seed, length: k - hLen - 1, hash: hash)
            let maskedDB = zip(db, dbMask).map { $0 ^ $1 }
            let seedMask = mgf1(maskedDB, length: hLen, hash: hash)
            let maskedSeed = zip(seed, seedMask).map { $0 ^ $1 }
            block = [0x00] + maskedSeed + maskedDB
        default: // pkcs1 v1.5
            guard message.count <= k - 11 else { throw RSAError.messageTooLong }
            var ps = [UInt8]()
            while ps.count < k - message.count - 3 {
                ps += random(k - message.count - 3 - ps.count).filter { $0 != 0 }
            }
            block = [0x00, 0x02] + ps + [0x00] + message
        }
        let m = BigUInt(bytes: block)
        let c = m.power(key.exponent, modulus: key.modulus)
        return c.bytes(length: k)
    }

    static func mgf1(_ seed: [UInt8], length: Int, hash: ([UInt8]) -> [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        var counter: UInt32 = 0
        while out.count < length {
            var c = [UInt8](repeating: 0, count: 4)
            for i in 0..<4 { c[i] = UInt8(truncatingIfNeeded: counter >> UInt32(24 - 8 * i)) }
            out += hash(seed + c)
            counter += 1
        }
        return Array(out[0..<length])
    }

    // MARK: Key parsing

    static func parseKey(_ text: String) throws -> PublicKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("-----BEGIN") {
            let body = trimmed.components(separatedBy: .newlines)
                .filter { !$0.hasPrefix("-----") && !$0.contains(":") }
                .joined()
            guard let der = Base64.decode(body) else { throw RSAError.invalidKey }
            return try parseDER(der)
        }
        // A hex modulus (exponent 65537).
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        if !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
            let padded = trimmed.count % 2 == 0 ? trimmed : "0" + trimmed
            guard let bytes = Hex.decode(padded) else { throw RSAError.invalidKey }
            let n = BigUInt(bytes: bytes)
            return PublicKey(modulus: n, exponent: BigUInt(65537), byteLength: (n.bitWidth + 7) / 8)
        }
        guard let der = Base64.decode(trimmed) else { throw RSAError.invalidKey }
        return try parseDER(der)
    }

    /// SPKI (`SEQUENCE { AlgorithmIdentifier, BIT STRING { RSAPublicKey } }`) or PKCS#1 `RSAPublicKey`.
    static func parseDER(_ der: [UInt8]) throws -> PublicKey {
        var reader = DERReader(bytes: der)
        guard let outer = reader.read(), outer.tag == 0x30 else { throw RSAError.invalidKey }
        var inner = DERReader(bytes: outer.content)
        guard let first = inner.read() else { throw RSAError.invalidKey }
        if first.tag == 0x02 {
            // PKCS#1
            guard let e = inner.read(), e.tag == 0x02 else { throw RSAError.invalidKey }
            return make(first.content, e.content)
        }
        guard first.tag == 0x30, let bits = inner.read(), bits.tag == 0x03, bits.content.count > 1 else {
            throw RSAError.invalidKey
        }
        var keyReader = DERReader(bytes: Array(bits.content.dropFirst()))
        guard let seq = keyReader.read(), seq.tag == 0x30 else { throw RSAError.invalidKey }
        var ints = DERReader(bytes: seq.content)
        guard let n = ints.read(), n.tag == 0x02, let e = ints.read(), e.tag == 0x02 else { throw RSAError.invalidKey }
        return make(n.content, e.content)
    }

    private static func make(_ n: [UInt8], _ e: [UInt8]) -> PublicKey {
        let modulus = BigUInt(bytes: n)
        return PublicKey(modulus: modulus, exponent: BigUInt(bytes: e), byteLength: (modulus.bitWidth + 7) / 8)
    }

    struct DERReader {
        let bytes: [UInt8]
        var pos = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func read() -> (tag: UInt8, content: [UInt8])? {
            guard pos + 2 <= bytes.count else { return nil }
            let tag = bytes[pos]
            var length = Int(bytes[pos + 1])
            pos += 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count <= 4, pos + count <= bytes.count else { return nil }
                length = 0
                for _ in 0..<count { length = length << 8 | Int(bytes[pos]); pos += 1 }
            }
            guard pos + length <= bytes.count else { return nil }
            let content = Array(bytes[pos..<(pos + length)])
            pos += length
            return (tag, content)
        }
    }
}

/// Minimal arbitrary-precision unsigned integer (32-bit limbs, little endian)
/// with just what RSA public-key operations need.
struct BigUInt: Equatable {
    var limbs: [UInt32] // little endian

    init(_ value: UInt64) {
        limbs = [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)]
        normalize()
    }

    init(bytes: [UInt8]) {
        var result = [UInt32]()
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 4)
            var limb: UInt32 = 0
            for b in bytes[start..<i] { limb = limb << 8 | UInt32(b) }
            result.append(limb)
            i = start
        }
        limbs = result
        normalize()
    }

    init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let last = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - last.leadingZeroBitCount)
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 32
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> UInt32(i % 32)) & 1 == 1
    }

    func bytes(length: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: length)
        var index = length - 1
        for limb in limbs {
            for shift in stride(from: 0, to: 32, by: 8) where index >= 0 {
                out[index] = UInt8(truncatingIfNeeded: limb >> UInt32(shift))
                index -= 1
            }
        }
        return out
    }

    static func compare(_ a: BigUInt, _ b: BigUInt) -> Int {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count ? -1 : 1 }
        var i = a.limbs.count - 1
        while i >= 0 {
            if a.limbs[i] != b.limbs[i] { return a.limbs[i] < b.limbs[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt(limbs: []) }
        var result = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let t = ai * UInt64(b.limbs[j]) + UInt64(result[i + j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: t)
                carry = t >> 32
            }
            var k = i + b.limbs.count
            while carry > 0 {
                let t = UInt64(result[k]) + carry
                result[k] = UInt32(truncatingIfNeeded: t)
                carry = t >> 32
                k += 1
            }
        }
        return BigUInt(limbs: result)
    }

    /// `self mod m` by shift-and-subtract (adequate for 1024–4096-bit keys).
    func modulo(_ m: BigUInt) -> BigUInt {
        if BigUInt.compare(self, m) < 0 { return self }
        var remainder = BigUInt(limbs: [])
        var i = bitWidth - 1
        while i >= 0 {
            remainder.shiftLeftOne(setting: bit(i))
            if BigUInt.compare(remainder, m) >= 0 { remainder.subtract(m) }
            i -= 1
        }
        return remainder
    }

    private mutating func shiftLeftOne(setting low: Bool) {
        var carry: UInt32 = low ? 1 : 0
        for i in 0..<limbs.count {
            let next = limbs[i] >> 31
            limbs[i] = limbs[i] << 1 | carry
            carry = next
        }
        if carry != 0 { limbs.append(carry) }
    }

    private mutating func subtract(_ b: BigUInt) {
        var borrow: Int64 = 0
        for i in 0..<limbs.count {
            var t = Int64(limbs[i]) - borrow - (i < b.limbs.count ? Int64(b.limbs[i]) : 0)
            if t < 0 { t += 1 << 32; borrow = 1 } else { borrow = 0 }
            limbs[i] = UInt32(truncatingIfNeeded: t)
        }
        normalize()
    }

    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt(1)
        var base = self.modulo(modulus)
        let bits = exponent.bitWidth
        for i in 0..<bits {
            if exponent.bit(i) { result = (result * base).modulo(modulus) }
            if i + 1 < bits { base = (base * base).modulo(modulus) }
        }
        return result
    }
}
