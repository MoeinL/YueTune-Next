import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// LX Music (洛雪音乐) custom source scripts: the pure parts of the contract
// described in the public docs (lxmusic.toside.cn → 自定义源脚本编写说明):
// the header comment, the `inited` payload, `lx.request` options,
// `musicInfo` objects and quality ids. The JavaScriptCore host is LXRuntime.

/// `@name` / `@description` / … from the script's leading comment.
struct LXScriptInfo: Codable, Hashable, Sendable {
    var name: String
    var description: String
    var version: String
    var author: String
    var homepage: String

    static func parse(_ script: String) -> LXScriptInfo {
        var info = LXScriptInfo(name: "", description: "", version: "", author: "", homepage: "")
        // Only the first block comment counts.
        let head: Substring = {
            guard let start = script.range(of: "/*") else { return "" }
            guard let end = script.range(of: "*/", range: start.upperBound..<script.endIndex) else { return "" }
            // The comment has to be at the top (allow a BOM / whitespace / short preamble).
            guard script.distance(from: script.startIndex, to: start.lowerBound) < 200 else { return "" }
            return script[start.upperBound..<end.lowerBound]
        }()
        for raw in head.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            while line.hasPrefix("*") { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("@") else { continue }
            let parts = line.dropFirst().split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard let key = parts.first else { continue }
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            switch key.lowercased() {
            case "name": info.name = String(value.prefix(48))
            case "description": info.description = String(value.prefix(120))
            case "version": info.version = String(value.prefix(36))
            case "author": info.author = String(value.prefix(56))
            case "homepage": info.homepage = String(value.prefix(1024))
            default: break
            }
        }
        if info.name.isEmpty { info.name = "未命名自定义源" }
        return info
    }

    var foundationValue: [String: Any] {
        ["name": name, "description": description, "version": version, "author": author, "homepage": homepage]
    }
}

/// Source keys a script can serve.
enum LXSourceKey: String, CaseIterable, Codable, Sendable {
    case wy, tx, kg, kw, mg, local

    var title: String {
        switch self {
        case .wy: return "网易云"
        case .tx: return "QQ 音乐"
        case .kg: return "酷狗"
        case .kw: return "酷我"
        case .mg: return "咪咕"
        case .local: return "本地"
        }
    }

    /// Matches a plugin platform (by id, then display name) to an LX source.
    static func forPlatform(id: String, name: String) -> LXSourceKey? {
        let i = id.lowercased()
        let n = name.lowercased()
        func idHas(_ words: [String]) -> Bool {
            let tokens = i.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            return words.contains { w in tokens.contains(w) || (w.count > 3 && i.contains(w)) }
        }
        if idHas(["netease", "neteasecloud", "ncm", "wy", "163", "wangyi", "cloudmusic"]) || n.contains("网易") { return .wy }
        if idHas(["qq", "qqmusic", "tencent", "tx", "y"]) || n.hasPrefix("qq") || n.contains("qq音乐") || n.contains("qq 音乐") { return .tx }
        if idHas(["kugou", "kg"]) || n.contains("酷狗") { return .kg }
        if idHas(["kuwo", "kw"]) || n.contains("酷我") { return .kw }
        if idHas(["migu", "mg"]) || n.contains("咪咕") { return .mg }
        return nil
    }
}

/// `128k` / `320k` / `flac` / `flac24bit`.
enum LXQuality {
    static let order = ["128k", "320k", "flac", "flac24bit"]

    /// The player's quality tier → LX type.
    static func type(forTier tier: String) -> String {
        switch tier {
        case "standard": return "128k"
        case "higher", "exhigh": return "320k"
        case "lossless": return "flac"
        case "hires", "jyeffect", "sky", "jymaster": return "flac24bit"
        default: return "320k"
        }
    }

    /// LX type → the player's tier (for cache bookkeeping).
    static func tier(forType type: String) -> String {
        switch type {
        case "128k": return "standard"
        case "320k": return "exhigh"
        case "flac": return "lossless"
        case "flac24bit": return "hires"
        default: return "exhigh"
        }
    }

    /// Best type the script offers that does not exceed `wanted`; otherwise its lowest.
    static func best(wanted: String, offered: [String]) -> String {
        let valid = offered.filter(order.contains)
        guard !valid.isEmpty else { return wanted }
        if valid.contains(wanted) { return wanted }
        let rank = order.firstIndex(of: wanted) ?? 1
        let lower = valid.filter { (order.firstIndex(of: $0) ?? 0) <= rank }
        if let best = lower.max(by: { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }) { return best }
        return valid.min(by: { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }) ?? wanted
    }
}

/// One source entry of the `inited` payload.
struct LXSourceCapability: Codable, Hashable, Sendable {
    var name: String
    var actions: [String]
    var qualitys: [String]
}

enum LXInitPayload {
    /// `{ sources: { kw: { name, type, actions, qualitys } } }` → known keys only.
    static func parse(_ value: JSONValue) -> [LXSourceKey: LXSourceCapability] {
        var out: [LXSourceKey: LXSourceCapability] = [:]
        for (k, v) in value["sources"]?.objectValue ?? [:] {
            guard let key = LXSourceKey(rawValue: k) else { continue }
            if let type = v["type"]?.stringValue, type != "music" { continue }
            let actions = v["actions"]?.arrayValue?.compactMap(\.stringValue) ?? ["musicUrl"]
            let qualitys = v["qualitys"]?.arrayValue?.compactMap(\.stringValue).filter(LXQuality.order.contains) ?? []
            out[key] = LXSourceCapability(name: v["name"]?.stringValue ?? key.title, actions: actions, qualitys: qualitys)
        }
        return out
    }
}

/// Builds the `musicInfo` object handed to `request` handlers from a plugin
/// song. Both the flat shape (songmid, hash, copyrightId …) and the newer
/// `meta` shape are filled so older and newer scripts find their fields.
enum LXMusicInfo {
    static func make(song: JSONValue, key: LXSourceKey) -> JSONValue {
        func str(_ v: JSONValue?) -> String? {
            guard let v else { return nil }
            if let s = v.stringValue, !s.isEmpty { return s }
            if let d = v.doubleValue { return d == d.rounded() ? String(Int64(d)) : String(d) }
            return nil
        }
        let extra = song["extra"] ?? song["raw"] ?? song["data"]
        func field(_ names: String...) -> String? {
            for n in names {
                if let s = str(song[n]) { return s }
                if let s = str(extra?[n]) { return s }
            }
            return nil
        }
        let id = field("id") ?? ""
        let name = str(song["title"]) ?? str(song["name"]) ?? ""
        let singer: String = {
            if let list = song["artists"]?.arrayValue {
                return list.compactMap { $0.stringValue ?? $0["name"]?.stringValue }.joined(separator: "、")
            }
            return str(song["artists"]) ?? str(song["artist"]) ?? str(song["singer"]) ?? ""
        }()
        let albumName = str(song["album"]) ?? str(song["album"]?["name"]) ?? str(song["albumName"]) ?? ""
        let albumID = str(song["album"]?["id"]) ?? field("albumId", "albumMid", "albummid") ?? ""
        let durationMs = song["durationMs"]?.doubleValue ?? 0
        let seconds = Int((durationMs / 1000).rounded())
        let interval = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        let cover = str(song["coverUrl"]) ?? ""

        let songmid: String
        switch key {
        case .tx: songmid = field("mid", "songmid", "songMid") ?? id
        case .kg: songmid = field("songmid", "audioId", "audio_id") ?? id
        default: songmid = field("songmid") ?? id
        }
        let hash = field("hash", "fileHash", "FileHash") ?? (key == .kg ? id : "")
        let copyrightId = field("copyrightId", "copyright_id") ?? (key == .mg ? id : "")
        let strMediaMid = field("strMediaMid", "mediaMid", "media_mid") ?? (key == .tx ? songmid : "")

        let types: [JSONValue] = LXQuality.order.map { ["type": .string($0)] }
        var info: [String: JSONValue] = [
            "id": .string("\(key.rawValue)_\(songmid)"),
            "name": .string(name),
            "singer": .string(singer),
            "source": .string(key.rawValue),
            "songmid": .string(songmid),
            "albumName": .string(albumName),
            "albumId": .string(albumID),
            "interval": .string(interval),
            "img": .string(cover),
            "types": .array(types),
            "_types": .object(Dictionary(uniqueKeysWithValues: LXQuality.order.map { ($0, JSONValue.object([:])) })),
            "typeUrl": .object([:]),
        ]
        if !hash.isEmpty { info["hash"] = .string(hash) }
        if !copyrightId.isEmpty { info["copyrightId"] = .string(copyrightId) }
        if !strMediaMid.isEmpty { info["strMediaMid"] = .string(strMediaMid) }
        if key == .tx, let numeric = field("songId", "songid") ?? (Int64(id) != nil ? id : nil) { info["songId"] = .string(numeric) }
        var meta: [String: JSONValue] = [
            "songId": .string(songmid),
            "albumName": .string(albumName),
            "picUrl": .string(cover),
            "qualitys": .array(types),
            "_qualitys": .object(Dictionary(uniqueKeysWithValues: LXQuality.order.map { ($0, JSONValue.object([:])) })),
            "albumId": .string(albumID),
        ]
        if !hash.isEmpty { meta["hash"] = .string(hash) }
        if !copyrightId.isEmpty { meta["copyrightId"] = .string(copyrightId) }
        if !strMediaMid.isEmpty { meta["strMediaMid"] = .string(strMediaMid) }
        info["meta"] = .object(meta)
        return .object(info)
    }
}

/// `lx.request(url, options, callback)` options → URLRequest.
enum LXRequestBuilder {
    struct BuildError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let defaultTimeout: TimeInterval = 15

    static func make(url text: String, options: JSONValue) throws -> URLRequest {
        guard let url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw BuildError(message: "无效的请求地址：\(text.prefix(120))")
        }
        var request = URLRequest(url: url)
        var method = (options["method"]?.stringValue ?? "GET").uppercased()
        var headers: [String: String] = [:]
        for (k, v) in options["headers"]?.objectValue ?? [:] {
            if let s = v.stringValue { headers[k] = s }
            else if let d = v.doubleValue { headers[k] = d == d.rounded() ? String(Int64(d)) : String(d) }
            else if let b = v.boolValue { headers[k] = b ? "true" : "false" }
        }
        func hasHeader(_ name: String) -> Bool { headers.keys.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }

        if let body = options["body"], !body.isNull {
            if let s = body.stringValue {
                request.httpBody = Data(s.utf8)
            } else {
                request.httpBody = Data(body.jsonString.utf8)
                if !hasHeader("Content-Type") { headers["Content-Type"] = "application/json" }
            }
        } else if let form = options["form"], !form.isNull {
            if let s = form.stringValue {
                request.httpBody = Data(s.utf8)
            } else {
                request.httpBody = Data(formEncode(form).utf8)
            }
            if !hasHeader("Content-Type") { headers["Content-Type"] = "application/x-www-form-urlencoded" }
        } else if let formData = options["formData"]?.objectValue {
            let boundary = "----YueTuneLX\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
            var data = Data()
            for (k, v) in formData.sorted(by: { $0.key < $1.key }) {
                data.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n".utf8))
                data.append(Data(scalar(v).utf8))
                data.append(Data("\r\n".utf8))
            }
            data.append(Data("--\(boundary)--\r\n".utf8))
            request.httpBody = data
            headers["Content-Type"] = "multipart/form-data; boundary=\(boundary)"
        }
        if request.httpBody != nil && method == "GET" { method = "POST" }
        request.httpMethod = method
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        if !hasHeader("User-Agent") {
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")
        }
        if let ms = options["timeout"]?.doubleValue, ms > 0 {
            request.timeoutInterval = min(max(ms / 1000, 1), 60)
        } else {
            request.timeoutInterval = defaultTimeout
        }
        return request
    }

    private static func scalar(_ v: JSONValue) -> String {
        if let s = v.stringValue { return s }
        if let d = v.doubleValue { return d == d.rounded() ? String(Int64(d)) : String(d) }
        if let b = v.boolValue { return b ? "true" : "false" }
        if v.isNull { return "" }
        return v.jsonString
    }

    static func formEncode(_ form: JSONValue) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return (form.objectValue ?? [:]).sorted(by: { $0.key < $1.key }).map { k, v in
            let key = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let value = scalar(v).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            return "\(key)=\(value)"
        }.joined(separator: "&")
    }
}

enum LXResponse {
    /// `resp.body`: parsed JSON when the payload is JSON, else text.
    static func body(_ data: Data) -> JSONValue {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.first, first == "{" || first == "[", let json = try? JSONValue.parse(trimmed) {
            return json
        }
        return .string(text)
    }

    /// A `musicUrl` handler's resolved value → playable http(s) URL.
    static func musicURL(_ value: JSONValue) -> URL? {
        let text = value.stringValue ?? value["url"]?.stringValue ?? value["data"]?.stringValue ?? value["data"]?["url"]?.stringValue
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }
}
