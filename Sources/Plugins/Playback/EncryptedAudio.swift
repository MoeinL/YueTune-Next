import Foundation

/// Download-then-decrypt for `AudioSource.encryption` and `wholeFile`
/// streams. Decrypted files go to the audio cache; the most recent few are
/// kept for replay, older ones are removed.
enum EncryptedAudio {
    static let keepRecent = 3

    static func download(_ url: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue(PluginNetwork.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (temp, response) = try await URLSession.shared.download(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: temp)
                throw PluginError("no-stream", "音频下载失败（HTTP \(http.statusCode)）")
            }
            // The system removes `temp` when this call returns; move it first.
            let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: temp, to: kept)
            return kept
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError("network", "音频下载失败：\(PluginNetwork.describe(error))")
        }
    }

    /// Decrypts (or just keeps) `file`, returning a playable local file.
    static func prepare(_ file: URL, scheme: String?, key: String?, format: String?, remoteURL: URL, cacheKey: String) async throws -> URL {
        let safeKey = cacheKey.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        let base = PluginPaths.cache.appendingPathComponent(safeKey + "-" + UUID().uuidString.prefix(8))
        let result: URL = try await Task.detached(priority: .userInitiated) {
            switch scheme {
            case "qmc"?:
                let raw = base.appendingPathExtension("tmp")
                do {
                    try QMCDecryptor.decryptFile(file, to: raw, ekey: key)
                } catch {
                    throw PluginError("decrypt", error.localizedDescription)
                }
                let head = try EncryptedAudio.readHead(raw)
                let ext = QMCDecryptor.detectExtension(head) ?? EncryptedAudio.guessExtension(format: format, url: remoteURL)
                if ext == "ogg" {
                    try? FileManager.default.removeItem(at: raw)
                    throw PluginError("no-stream", "这个音质是 Ogg 格式，系统播放器不支持，请在 设置 → 通用 换一个音质")
                }
                let output = base.appendingPathExtension(ext)
                try FileManager.default.moveItem(at: raw, to: output)
                return output
            case "qishui"?:
                guard let key else { throw PluginError("decrypt", "汽水音乐音频缺少 play_auth") }
                do {
                    let aesKey = try QishuiDecryptor.key(fromPlayAuth: key)
                    let input = [UInt8](try Data(contentsOf: file))
                    let decrypted = try QishuiDecryptor.decrypt(input, key: aesKey, ctr: { k, iv, data in
                        try HostCrypto.aesCTR(key: k, iv: iv, data: data)
                    })
                    let output = base.appendingPathExtension(QishuiDecryptor.fileExtension(of: decrypted))
                    try Data(decrypted).write(to: output)
                    return output
                } catch let error as PluginError {
                    throw error
                } catch {
                    throw PluginError("decrypt", error.localizedDescription)
                }
            case nil:
                let head = try EncryptedAudio.readHead(file)
                let ext = QMCDecryptor.detectExtension(head) ?? EncryptedAudio.guessExtension(format: format, url: remoteURL)
                let output = base.appendingPathExtension(ext)
                try FileManager.default.copyItem(at: file, to: output)
                return output
            case let other?:
                throw PluginError("no-stream", "不支持的音频加密方式：\(other)")
            }
        }.value
        prune(keeping: result)
        return result
    }

    private static func readHead(_ url: URL) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return [UInt8](handle.readData(ofLength: 16))
    }

    static func guessExtension(format: String?, url: URL) -> String {
        if let f = format?.lowercased(), ["mp3", "flac", "m4a", "aac", "wav", "mp4", "ogg"].contains(f) {
            return f == "mp4" ? "m4a" : f
        }
        switch url.pathExtension.lowercased() {
        case "mflac", "mflac0", "mflac1": return "flac"
        case "mgg", "mgg0", "mgg1": return "ogg"
        case "mmp4", "m4a", "mp4": return "m4a"
        case "mp3": return "mp3"
        case "flac": return "flac"
        default: return "m4a"
        }
    }

    private static func prune(keeping current: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: PluginPaths.cache, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(keepRecent + 1) where file != current {
            try? fm.removeItem(at: file)
        }
    }
}
