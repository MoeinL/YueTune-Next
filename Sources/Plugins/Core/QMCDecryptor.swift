import Foundation

/// QQ Music encrypted audio (`mflac`, `mgg`, `mmp4`, `qmc*`): the
/// `encryption: { scheme: 'qmc', key: ekey }` scheme of `playback.audio@1`.
///
/// Key derivation (QQMusic `ekey`): base64 → optional `QQMusic EncV2,Key:`
/// layer (two Tencent-TEA passes + base64) → V1 layer (8 plain bytes + TEA
/// with a key mixed from a tan()-based "simple key"). Ciphers: keys longer
/// than 300 bytes use QQ's segmented RC4 variant, shorter ones the "map"
/// cipher.
enum QMCError: LocalizedError {
    case invalidKey
    case unsupported(String)
    var errorDescription: String? {
        switch self {
        case .invalidKey: return "QQ 音乐加密音频的密钥无效"
        case .unsupported(let m): return m
        }
    }
}

protocol QMCCipher {
    /// Decrypts `buffer` in place; `offset` is the position of `buffer[0]` in the file.
    func decrypt(_ buffer: inout [UInt8], offset: Int)
}

enum QMCDecryptor {

    // MARK: Key derivation

    static func deriveKey(ekey: String) throws -> [UInt8] {
        let cleaned = ekey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var raw = Base64.decode(cleaned) else { throw QMCError.invalidKey }
        let v2Prefix = Array("QQMusic EncV2,Key:".utf8)
        if raw.count > v2Prefix.count, Array(raw[0..<v2Prefix.count]) == v2Prefix {
            raw = try deriveV2(Array(raw[v2Prefix.count...]))
        }
        return try deriveV1(raw)
    }

    private static let v2Key1: [UInt8] = [0x33, 0x38, 0x36, 0x5A, 0x4A, 0x59, 0x21, 0x40, 0x23, 0x2A, 0x24, 0x25, 0x5E, 0x26, 0x29, 0x28]
    private static let v2Key2: [UInt8] = [0x2A, 0x2A, 0x23, 0x21, 0x28, 0x23, 0x24, 0x25, 0x26, 0x5E, 0x61, 0x31, 0x63, 0x5A, 0x2C, 0x54]

    private static func deriveV2(_ raw: [UInt8]) throws -> [UInt8] {
        let a = try TencentTEA.decrypt(raw, key: v2Key1)
        let b = try TencentTEA.decrypt(a, key: v2Key2)
        guard let decoded = Base64.decode(String(decoding: b, as: UTF8.self)) else { throw QMCError.invalidKey }
        return decoded
    }

    private static func deriveV1(_ raw: [UInt8]) throws -> [UInt8] {
        guard raw.count >= 16 else { throw QMCError.invalidKey }
        let simple = simpleKey(salt: 106, length: 8)
        var teaKey = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            teaKey[i << 1] = simple[i]
            teaKey[(i << 1) + 1] = raw[i]
        }
        let rest = try TencentTEA.decrypt(Array(raw[8...]), key: teaKey)
        return Array(raw[0..<8]) + rest
    }

    static func simpleKey(salt: Int, length: Int) -> [UInt8] {
        (0..<length).map { i in
            let v = abs(tan(Double(salt) + Double(i) * 0.1)) * 100
            return UInt8(truncatingIfNeeded: Int(v))
        }
    }

    static func cipher(for key: [UInt8]) -> QMCCipher {
        if key.count > 300 { return QMCRC4Cipher(key: key) }
        return QMCMapCipher(key: key)
    }

    // MARK: Files

    /// Where the audio ends and which key the file carries in its trailer.
    struct Layout {
        var audioLength: Int
        var embeddedKey: String?
    }

    /// Reads the trailer: `QTag` / `STag` blocks, or a raw base64 key with a
    /// little-endian length (local `mflac` files). Streamed files usually have none.
    static func layout(fileLength: Int, tail: [UInt8]) -> Layout {
        guard tail.count >= 8 else { return Layout(audioLength: fileLength, embeddedKey: nil) }
        let n = tail.count
        let magic = String(decoding: tail[(n - 4)...], as: UTF8.self)
        if magic == "QTag" || magic == "STag" {
            let size = Int(tail[n - 8]) << 24 | Int(tail[n - 7]) << 16 | Int(tail[n - 6]) << 8 | Int(tail[n - 5])
            let audioLength = fileLength - 8 - size
            var key: String?
            if magic == "QTag", size > 0, size <= n - 8 {
                let payload = String(decoding: tail[(n - 8 - size)..<(n - 8)], as: UTF8.self)
                key = payload.split(separator: ",").first.map(String.init)
            }
            return Layout(audioLength: max(0, audioLength), embeddedKey: key)
        }
        let size = Int(tail[n - 4]) | Int(tail[n - 3]) << 8 | Int(tail[n - 2]) << 16 | Int(tail[n - 1]) << 24
        if size > 0, size < 0x400, size + 4 <= n {
            let keyBytes = tail[(n - 4 - size)..<(n - 4)]
            let allowed = Set(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=".utf8))
            if keyBytes.allSatisfy({ allowed.contains($0) }) {
                return Layout(audioLength: fileLength - 4 - size, embeddedKey: String(decoding: keyBytes, as: UTF8.self))
            }
        }
        return Layout(audioLength: fileLength, embeddedKey: nil)
    }

    /// Decrypts `source` into `destination`, chunk by chunk.
    static func decryptFile(_ source: URL, to destination: URL, ekey: String?) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
        let fileLength = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        let tailLength = min(fileLength, 4096)
        try input.seek(toOffset: UInt64(fileLength - tailLength))
        let tail = [UInt8](input.readData(ofLength: tailLength))
        let layout = layout(fileLength: fileLength, tail: tail)

        let keyText = (ekey?.isEmpty == false ? ekey : nil) ?? layout.embeddedKey
        guard let keyText else { throw QMCError.unsupported("这首歌的加密文件没有附带密钥，请换用其他音质") }
        let key = try deriveKey(ekey: keyText)
        let cipher = cipher(for: key)

        _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }

        try input.seek(toOffset: 0)
        var offset = 0
        let chunk = 1 << 20
        while offset < layout.audioLength {
            let length = min(chunk, layout.audioLength - offset)
            var buffer = [UInt8](input.readData(ofLength: length))
            if buffer.isEmpty { break }
            cipher.decrypt(&buffer, offset: offset)
            output.write(Data(buffer))
            offset += buffer.count
        }
    }

    /// Guesses the container of decrypted audio from its first bytes.
    static func detectExtension(_ head: [UInt8]) -> String? {
        if head.starts(with: Array("fLaC".utf8)) { return "flac" }
        if head.starts(with: Array("OggS".utf8)) { return "ogg" }
        if head.starts(with: Array("ID3".utf8)) || (head.count > 1 && head[0] == 0xFF && head[1] & 0xE0 == 0xE0) { return "mp3" }
        if head.count >= 8, String(decoding: head[4..<8], as: UTF8.self) == "ftyp" { return "m4a" }
        if head.starts(with: Array("RIFF".utf8)) { return "wav" }
        return nil
    }
}

// MARK: - Ciphers

struct QMCMapCipher: QMCCipher {
    let key: [UInt8]

    func mask(_ offset: Int) -> UInt8 {
        var o = offset
        if o > 0x7FFF { o %= 0x7FFF }
        let idx = (o * o + 71214) % key.count
        let bits = (UInt8(idx & 0x7) + 4) % 8
        let v = key[idx]
        // QQ's "rotate" shifts both ways by the same amount (not a true rotation).
        return (v << bits) | (v >> bits)
    }

    func decrypt(_ buffer: inout [UInt8], offset: Int) {
        for i in buffer.indices { buffer[i] ^= mask(offset + i) }
    }
}

struct QMCRC4Cipher: QMCCipher {
    let key: [UInt8]
    let n: Int
    let box: [UInt8]
    let hash: UInt32

    static let segmentSize = 5120
    static let firstSegmentSize = 128

    init(key: [UInt8]) {
        self.key = key
        n = key.count
        var box = [UInt8](repeating: 0, count: key.count)
        for i in 0..<key.count { box[i] = UInt8(truncatingIfNeeded: i) }
        var j = 0
        for i in 0..<key.count {
            j = (j + Int(box[i]) + Int(key[i % key.count])) % key.count
            box.swapAt(i, j)
        }
        self.box = box
        var h: UInt32 = 1
        for byte in key {
            let v = UInt32(byte)
            if v == 0 { continue }
            let next = h &* v
            if next == 0 || next <= h { break }
            h = next
        }
        hash = h
    }

    func segmentSkip(_ id: Int) -> Int {
        let seed = Int(key[id % n])
        guard seed != 0 else { return 0 }
        let idx = Int64(Double(hash) / Double((id + 1) * seed) * 100.0)
        return Int(idx % Int64(n))
    }

    func decrypt(_ buffer: inout [UInt8], offset start: Int) {
        var offset = start
        var processed = 0
        var remaining = buffer.count

        if offset < Self.firstSegmentSize {
            let len = min(remaining, Self.firstSegmentSize - offset)
            for i in 0..<len { buffer[i] ^= key[segmentSkip(offset + i)] }
            offset += len; processed += len; remaining -= len
            if remaining == 0 { return }
        }
        if offset % Self.segmentSize != 0 {
            let len = min(remaining, Self.segmentSize - offset % Self.segmentSize)
            encSegment(&buffer, from: processed, length: len, offset: offset)
            offset += len; processed += len; remaining -= len
            if remaining == 0 { return }
        }
        while remaining > Self.segmentSize {
            encSegment(&buffer, from: processed, length: Self.segmentSize, offset: offset)
            offset += Self.segmentSize; processed += Self.segmentSize; remaining -= Self.segmentSize
        }
        if remaining > 0 {
            encSegment(&buffer, from: processed, length: remaining, offset: offset)
        }
    }

    private func encSegment(_ buffer: inout [UInt8], from: Int, length: Int, offset: Int) {
        var s = box
        var j = 0, k = 0
        let skip = (offset % Self.segmentSize) + segmentSkip(offset / Self.segmentSize)
        var i = -skip
        while i < length {
            j = (j + 1) % n
            k = (Int(s[j]) + k) % n
            s.swapAt(j, k)
            if i >= 0 {
                buffer[from + i] ^= s[(Int(s[j]) + Int(s[k])) % n]
            }
            i += 1
        }
    }
}

// MARK: - Tencent TEA (16-cycle TEA in QQ's CBC-like mode)

enum TencentTEA {
    private static let delta: UInt32 = 0x9E3779B9

    static func decryptBlock(_ block: [UInt8], key: [UInt32]) -> [UInt8] {
        var v0 = UInt32(block[0]) << 24 | UInt32(block[1]) << 16 | UInt32(block[2]) << 8 | UInt32(block[3])
        var v1 = UInt32(block[4]) << 24 | UInt32(block[5]) << 16 | UInt32(block[6]) << 8 | UInt32(block[7])
        var sum = delta &* 16
        for _ in 0..<16 {
            v1 &-= ((v0 << 4) &+ key[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ key[3])
            v0 &-= ((v1 << 4) &+ key[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ key[1])
            sum &-= delta
        }
        return [UInt8(v0 >> 24), UInt8(v0 >> 16 & 0xFF), UInt8(v0 >> 8 & 0xFF), UInt8(v0 & 0xFF),
                UInt8(v1 >> 24), UInt8(v1 >> 16 & 0xFF), UInt8(v1 >> 8 & 0xFF), UInt8(v1 & 0xFF)]
    }

    static func encryptBlock(_ block: [UInt8], key: [UInt32]) -> [UInt8] {
        var v0 = UInt32(block[0]) << 24 | UInt32(block[1]) << 16 | UInt32(block[2]) << 8 | UInt32(block[3])
        var v1 = UInt32(block[4]) << 24 | UInt32(block[5]) << 16 | UInt32(block[6]) << 8 | UInt32(block[7])
        var sum: UInt32 = 0
        for _ in 0..<16 {
            sum &+= delta
            v0 &+= ((v1 << 4) &+ key[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ key[1])
            v1 &+= ((v0 << 4) &+ key[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ key[3])
        }
        return [UInt8(v0 >> 24), UInt8(v0 >> 16 & 0xFF), UInt8(v0 >> 8 & 0xFF), UInt8(v0 & 0xFF),
                UInt8(v1 >> 24), UInt8(v1 >> 16 & 0xFF), UInt8(v1 >> 8 & 0xFF), UInt8(v1 & 0xFF)]
    }

    static func words(_ key: [UInt8]) -> [UInt32] {
        (0..<4).map { i in
            UInt32(key[i * 4]) << 24 | UInt32(key[i * 4 + 1]) << 16 | UInt32(key[i * 4 + 2]) << 8 | UInt32(key[i * 4 + 3])
        }
    }

    /// QQ TEA decryption: 1 byte (pad length in low 3 bits) + padding + 2 salt
    /// bytes + plaintext + 7 zero bytes, chained as `P = D(C ^ prevP) ^ prevC`.
    static func decrypt(_ input: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard input.count % 8 == 0, input.count >= 16, key.count == 16 else { throw QMCError.invalidKey }
        let k = words(key)
        var plain = [UInt8](repeating: 0, count: input.count)
        var prevCipher = [UInt8](repeating: 0, count: 8)
        var prevDecrypted = [UInt8](repeating: 0, count: 8)
        var block = 0
        while block < input.count {
            let c = Array(input[block..<(block + 8)])
            var x = [UInt8](repeating: 0, count: 8)
            for i in 0..<8 { x[i] = c[i] ^ prevDecrypted[i] }
            let d = decryptBlock(x, key: k)
            for i in 0..<8 { plain[block + i] = d[i] ^ prevCipher[i] }
            prevDecrypted = d
            prevCipher = c
            block += 8
        }
        let padLength = Int(plain[0] & 0x7)
        let start = 1 + padLength + 2
        let end = plain.count - 7
        guard start <= end else { throw QMCError.invalidKey }
        return Array(plain[start..<end])
    }
}

// MARK: - Base64 (lenient: whitespace, missing padding, URL alphabet)

enum Base64 {
    static func decode(_ text: String) -> [UInt8]? {
        var s = text.filter { !$0.isWhitespace }
        s = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s) else { return nil }
        return [UInt8](d)
    }

    static func encode(_ bytes: [UInt8], url: Bool = false) -> String {
        let s = Data(bytes).base64EncodedString()
        guard url else { return s }
        return s.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
