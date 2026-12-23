import Foundation

/// How the user wants a source used (设置 → 插件 → 平台).
enum SourceMode: String, Codable, CaseIterable, Sendable {
    case enabled
    case matchOnly
    case disabled

    var title: String {
        switch self {
        case .enabled: return "启用"
        case .matchOnly: return "只用于匹配"
        case .disabled: return "停用"
        }
    }
}

/// Where an installed plugin came from (for updates and the detail page).
enum PluginOrigin: Codable, Hashable, Sendable {
    case file
    case url(String)
    case index(indexURL: String)
    case development(String)

    var title: String {
        switch self {
        case .file: return "文件"
        case .url(let u): return "网址 · \(URL(string: u)?.host ?? u)"
        case .index(let indexURL): return "插件源 · \(URL(string: indexURL)?.host ?? indexURL)"
        case .development: return "开发"
        }
    }
}

enum SignatureStatus: Codable, Hashable, Sendable {
    case unsigned
    case signed(keyID: String)
    case invalid

    var title: String {
        switch self {
        case .unsigned: return "未签名"
        case .signed(let key): return "作者密钥已固定（\(key.prefix(12))…）"
        case .invalid: return "签名无效（按未签名处理）"
        }
    }
}

struct InstalledPluginRecord: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var version: String
    var origin: PluginOrigin
    var enabled: Bool
    var installedAt: Date
    var contentDigest: String
    var packageSHA256: String?
    /// Base64 Ed25519 key pinned at first signed install.
    var pinnedKey: String?
    var signature: SignatureStatus
    var sourceModes: [String: SourceMode]
    /// The digest the user confirmed permissions for.
    var confirmedDigest: String?
}

/// A package unpacked into a staging folder and validated, not yet installed.
struct StagedPlugin: Identifiable, Sendable {
    var id: String { manifest.id }
    let manifest: PluginManifest
    let directory: URL
    let contentDigest: String
    let packageSHA256: String
    let signature: SignatureStatus
    let signerKey: String?
    let origin: PluginOrigin
    /// Set when the manifest's `host` range does not admit this host version.
    let hostWarning: String?
    /// Set when a plugin source's `sha256` did not match and the user may still choose to install.
    var checksumWarning: String?
}

enum PluginInstallError: LocalizedError {
    case tooLarge
    case download(String)
    case checksum(expected: String, actual: String)
    case manifest(String)
    case conflict(String)
    case signatureMismatch

    var errorDescription: String? {
        switch self {
        case .tooLarge: return "插件包超过 32 MB"
        case .download(let m): return "下载失败：\(m)"
        case .checksum(let e, let a): return "校验值不一致（插件源 \(e.prefix(12))…，实际 \(a.prefix(12))…）"
        case .manifest(let m): return m
        case .conflict(let m): return m
        case .signatureMismatch: return "签名与已安装版本不符，已拒绝更新。需要先卸载旧版本才能安装。"
        }
    }
}

/// Unpacks, validates and installs `.codaplugin` packages.
enum PluginInstaller {
    static let maxPackageSize = 32 * 1024 * 1024

    static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw PluginInstallError.download("HTTP \(http.statusCode)")
            }
            guard data.count <= maxPackageSize else { throw PluginInstallError.tooLarge }
            return data
        } catch let error as PluginInstallError {
            throw error
        } catch {
            throw PluginInstallError.download(PluginNetwork.describe(error))
        }
    }

    /// Unzips `data` and validates the manifest without running any script.
    static func stage(_ data: Data, origin: PluginOrigin, expectedSHA256: String?) throws -> StagedPlugin {
        guard data.count <= maxPackageSize else { throw PluginInstallError.tooLarge }
        let sha = HostCrypto.sha256Hex(data)
        var checksumWarning: String?
        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty, expected != sha {
            checksumWarning = PluginInstallError.checksum(expected: expected, actual: sha).localizedDescription
        }
        let dir = PluginPaths.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let archive = try ZipArchive(data: data)
            try archive.extractAll(to: dir)
            var staged = try validate(directory: dir, origin: origin, packageSHA256: sha)
            staged.checksumWarning = checksumWarning
            return staged
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    /// Validates an unpacked plugin folder (also used for development folders).
    static func validate(directory: URL, origin: PluginOrigin, packageSHA256: String) throws -> StagedPlugin {
        let manifestURL = directory.appendingPathComponent("plugin.json")
        guard let data = try? Data(contentsOf: manifestURL) else { throw PluginInstallError.manifest("插件包里没有 plugin.json") }
        let manifest: PluginManifest
        do { manifest = try PluginManifest.parse(data) } catch { throw PluginInstallError.manifest(error.localizedDescription) }
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(manifest.main).path) else {
            throw PluginInstallError.manifest("找不到入口脚本 \(manifest.main)")
        }
        let digest = try contentDigest(of: directory)
        let (signature, key) = verifySignature(in: directory, digest: digest)
        var hostWarning: String?
        if !PluginManifest.hostRange(manifest.host, admits: CodaCompat.hostVersion) {
            hostWarning = "插件要求的宿主版本为 \(manifest.host ?? "")，YueTune 的插件接口版本为 \(CodaCompat.hostVersion)，可能无法正常工作"
        }
        return StagedPlugin(manifest: manifest, directory: directory, contentDigest: digest, packageSHA256: packageSHA256,
                            signature: signature, signerKey: key, origin: origin, hostWarning: hostWarning, checksumWarning: nil)
    }

    /// SHA-256 over every file (sorted relative path, newline, file SHA-256),
    /// excluding the signature file itself and hidden files.
    static func contentDigest(of directory: URL) throws -> String {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                             options: [.skipsHiddenFiles]) else { return "" }
        var entries: [(String, String)] = []
        let base = directory.standardizedFileURL.path
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            var relative = url.standardizedFileURL.path
            if relative.hasPrefix(base) { relative = String(relative.dropFirst(base.count)) }
            if relative.hasPrefix("/") { relative.removeFirst() }
            if relative == "coda.sig.json" { continue }
            let data = try Data(contentsOf: url)
            entries.append((relative, HostCrypto.sha256Hex(data)))
        }
        entries.sort { $0.0 < $1.0 }
        let manifest = entries.map { "\($0.0)\n\($0.1)\n" }.joined()
        return HostCrypto.sha256Hex(Data(manifest.utf8))
    }

    /// `coda.sig.json`: `{ "publicKey": base64, "signature": base64 }` (Ed25519
    /// over the content digest). An invalid signature counts as unsigned.
    static func verifySignature(in directory: URL, digest: String) -> (SignatureStatus, String?) {
        let url = directory.appendingPathComponent("coda.sig.json")
        guard let data = try? Data(contentsOf: url), let json = try? JSONValue.parse(data) else { return (.unsigned, nil) }
        let keyText = json["publicKey"]?.stringValue ?? json["key"]?.stringValue ?? json["public_key"]?.stringValue
        let sigText = json["signature"]?.stringValue ?? json["sig"]?.stringValue
        guard let keyText, let sigText,
              let key = Base64.decode(keyText) ?? Hex.decode(keyText),
              let sig = Base64.decode(sigText) ?? Hex.decode(sigText) else { return (.invalid, nil) }
        var candidates: [[UInt8]] = [Array(digest.utf8)]
        if let raw = Hex.decode(digest) { candidates.append(raw) }
        if let stated = json["digest"]?.stringValue {
            candidates.append(Array(stated.utf8))
            if let raw = Hex.decode(stated) ?? Base64.decode(stated) { candidates.append(raw) }
        }
        for message in candidates where HostCrypto.verifyEd25519(publicKey: key, signature: sig, message: message) {
            return (.signed(keyID: Base64.encode(key)), Base64.encode(key))
        }
        return (.invalid, nil)
    }

    /// Moves a staged plugin into place, replacing an older version atomically.
    static func commit(_ staged: StagedPlugin) throws -> URL {
        let target = PluginPaths.installed.appendingPathComponent(staged.manifest.id, isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: staged.directory)
        } else {
            try fm.moveItem(at: staged.directory, to: target)
        }
        return target
    }

    static func discard(_ staged: StagedPlugin) {
        if staged.directory.path.hasPrefix(PluginPaths.staging.path) {
            try? FileManager.default.removeItem(at: staged.directory)
        }
    }
}
