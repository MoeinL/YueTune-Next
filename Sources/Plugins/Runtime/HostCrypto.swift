import Foundation
import CryptoKit
import CommonCrypto
import Security

/// Native implementations behind `coda.crypto` (hashes, HMAC, AES/DES/3DES,
/// RSA, random). Errors surface to plugins with the `crypto` code.
enum HostCrypto {

    struct CryptoError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    // MARK: Hashes

    static func hash(_ algorithm: String, _ data: [UInt8]) throws -> [UInt8] {
        switch algorithm.lowercased().replacingOccurrences(of: "-", with: "") {
        case "md5": return Array(Insecure.MD5.hash(data: data))
        case "sha1": return Array(Insecure.SHA1.hash(data: data))
        case "sha256": return Array(SHA256.hash(data: data))
        case "sha384": return Array(SHA384.hash(data: data))
        case "sha512": return Array(SHA512.hash(data: data))
        default: throw CryptoError(message: "不支持的哈希算法：\(algorithm)")
        }
    }

    static func hmac(_ algorithm: String, key: [UInt8], data: [UInt8]) throws -> [UInt8] {
        let k = SymmetricKey(data: key)
        switch algorithm.lowercased().replacingOccurrences(of: "-", with: "") {
        case "md5": return Array(HMAC<Insecure.MD5>.authenticationCode(for: data, using: k))
        case "sha1": return Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: k))
        case "sha256": return Array(HMAC<SHA256>.authenticationCode(for: data, using: k))
        case "sha384": return Array(HMAC<SHA384>.authenticationCode(for: data, using: k))
        case "sha512": return Array(HMAC<SHA512>.authenticationCode(for: data, using: k))
        default: throw CryptoError(message: "不支持的 HMAC 算法：\(algorithm)")
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        Hex.encode(Array(SHA256.hash(data: data)))
    }

    static func md5Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while true {
            let chunk = handle.readData(ofLength: 1 << 20)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return Hex.encode(Array(hasher.finalize()))
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: max(0, count))
        if count > 0 { _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes) }
        return bytes
    }

    // MARK: Block ciphers

    enum Cipher { case aes, des, tripleDes }

    struct CipherOptions {
        var mode: String = "cbc"
        var iv: [UInt8]?
        var padding: Bool = true
        var aad: [UInt8]?
        var tag: [UInt8]?
    }

    static func crypt(_ cipher: Cipher, encrypt: Bool, data: [UInt8], key: [UInt8], options: CipherOptions) throws -> [UInt8] {
        let mode = options.mode.lowercased()
        if cipher == .aes && mode == "gcm" {
            return try gcm(encrypt: encrypt, data: data, key: key, options: options)
        }
        let algorithm: CCAlgorithm
        let blockSize: Int
        switch cipher {
        case .aes:
            guard [16, 24, 32].contains(key.count) else { throw CryptoError(message: "AES 密钥长度须为 16、24 或 32 字节") }
            algorithm = CCAlgorithm(kCCAlgorithmAES)
            blockSize = kCCBlockSizeAES128
        case .des:
            guard key.count == 8 else { throw CryptoError(message: "DES 密钥长度须为 8 字节") }
            algorithm = CCAlgorithm(kCCAlgorithmDES)
            blockSize = kCCBlockSizeDES
        case .tripleDes:
            guard key.count == 24 || key.count == 16 else { throw CryptoError(message: "3DES 密钥长度须为 16 或 24 字节") }
            algorithm = CCAlgorithm(kCCAlgorithm3DES)
            blockSize = kCCBlockSize3DES
        }
        let effectiveKey = (cipher == .tripleDes && key.count == 16) ? key + key[0..<8] : key
        var iv = options.iv ?? [UInt8](repeating: 0, count: blockSize)
        if iv.count < blockSize { iv += [UInt8](repeating: 0, count: blockSize - iv.count) }
        if iv.count > blockSize { iv = Array(iv[0..<blockSize]) }

        let ccMode: CCMode
        var modeOptions = CCModeOptions(0)
        var usePadding = options.padding
        switch mode {
        case "ecb": ccMode = CCMode(kCCModeECB)
        case "ctr":
            guard cipher == .aes else { throw CryptoError(message: "CTR 模式只支持 AES") }
            ccMode = CCMode(kCCModeCTR)
            modeOptions = CCModeOptions(kCCModeOptionCTR_BE)
            usePadding = false
        case "cbc", "": ccMode = CCMode(kCCModeCBC)
        default: throw CryptoError(message: "不支持的加密模式：\(mode)")
        }

        var cryptor: CCCryptorRef?
        var status = effectiveKey.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), ccMode, algorithm,
                    CCPadding(usePadding ? ccPKCS7Padding : ccNoPadding),
                    ccMode == CCMode(kCCModeECB) ? nil : ivPtr.baseAddress,
                    keyPtr.baseAddress, effectiveKey.count, nil, 0, 0, modeOptions, &cryptor)
            }
        }
        guard Int(status) == kCCSuccess, let cryptor else { throw CryptoError(message: "加密初始化失败（\(status)）") }
        defer { CCCryptorRelease(cryptor) }

        if !usePadding, ccMode != CCMode(kCCModeCTR), data.count % blockSize != 0 {
            throw CryptoError(message: "数据长度不是块大小的整数倍，且未启用填充")
        }
        let capacity = CCCryptorGetOutputLength(cryptor, data.count, true)
        var out = [UInt8](repeating: 0, count: max(capacity, 1))
        var moved = 0
        status = data.withUnsafeBytes { dataPtr in
            out.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(cryptor, dataPtr.baseAddress, data.count, outPtr.baseAddress, capacity, &moved)
            }
        }
        guard Int(status) == kCCSuccess else { throw CryptoError(message: "加解密失败（\(status)）") }
        var finalMoved = 0
        status = out.withUnsafeMutableBytes { outPtr in
            CCCryptorFinal(cryptor, outPtr.baseAddress! + moved, capacity - moved, &finalMoved)
        }
        guard Int(status) == kCCSuccess else {
            throw CryptoError(message: encrypt ? "加密失败（\(status)）" : "解密失败：密钥、IV 或填充不正确（\(status)）")
        }
        return Array(out[0..<(moved + finalMoved)])
    }

    private static func gcm(encrypt: Bool, data: [UInt8], key: [UInt8], options: CipherOptions) throws -> [UInt8] {
        guard let iv = options.iv, !iv.isEmpty else { throw CryptoError(message: "GCM 模式必须提供 iv") }
        let symmetric = SymmetricKey(data: key)
        do {
            let nonce = try AES.GCM.Nonce(data: iv)
            if encrypt {
                let box: AES.GCM.SealedBox
                if let aad = options.aad {
                    box = try AES.GCM.seal(data, using: symmetric, nonce: nonce, authenticating: aad)
                } else {
                    box = try AES.GCM.seal(data, using: symmetric, nonce: nonce)
                }
                return Array(box.ciphertext) + Array(box.tag)
            }
            var ciphertext = data
            var tag = options.tag ?? []
            if tag.isEmpty {
                guard data.count >= 16 else { throw CryptoError(message: "GCM 密文缺少校验标签") }
                tag = Array(data.suffix(16))
                ciphertext = Array(data.dropLast(16))
            }
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            if let aad = options.aad {
                return Array(try AES.GCM.open(box, using: symmetric, authenticating: aad))
            }
            return Array(try AES.GCM.open(box, using: symmetric))
        } catch let error as CryptoError {
            throw error
        } catch {
            throw CryptoError(message: "GCM \(encrypt ? "加密" : "解密")失败：\(error.localizedDescription)")
        }
    }

    /// AES-128/256-CTR used by the 汽水 decryptor.
    static func aesCTR(key: [UInt8], iv: [UInt8], data: [UInt8]) throws -> [UInt8] {
        try crypt(.aes, encrypt: false, data: data, key: key, options: CipherOptions(mode: "ctr", iv: iv, padding: false))
    }

    // MARK: RSA

    static func rsaEncrypt(_ data: [UInt8], key: String, padding: String) throws -> [UInt8] {
        let parsed = try RSAEncryptor.parseKey(key)
        return try RSAEncryptor.encrypt(
            data, key: parsed, padding: padding.lowercased(),
            sha1: { Array(Insecure.SHA1.hash(data: $0)) },
            sha256: { Array(SHA256.hash(data: $0)) },
            random: { randomBytes($0) })
    }

    // MARK: Signatures (plugin packages)

    static func verifyEd25519(publicKey: [UInt8], signature: [UInt8], message: [UInt8]) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: message)
    }
}
