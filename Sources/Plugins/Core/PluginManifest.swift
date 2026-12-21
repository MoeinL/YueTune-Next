import Foundation

/// The Coda plugin-format version this host implements, and the Coda host
/// version it reports to plugins (`coda.version`, manifest `host` checks).
enum CodaCompat {
    static let formatVersion = 1
    static let hostVersion = "0.2.0"

    /// Every standard capability id the host knows (plugin format 1).
    static let capabilityIDs: Set<String> = [
        "search@1", "songs@1", "playback.audio@1", "reports@1", "lyrics@1", "auth@1", "library@1",
        "catalog@1", "recommendations@1", "explore@1", "mutations@1", "covers@1",
        "coda.home@1", "coda.charts@1", "coda.browse@1", "coda.comments@1", "coda.cloud@1", "coda.stats@1",
        "coda.settingsSync@1",
    ]

    static let permissions: Set<String> = ["net", "storage", "secrets", "ui.web", "files.pick"]

    /// Source ids that had built-in palettes in Coda.
    static let legacySourceIDs: Set<String> = ["netease", "qq", "kugou", "qishui", "bodian"]
}

/// `string` or `{ "zh-Hans": "…", "en": "…" }`.
struct LocalizedText: Hashable, Sendable, Codable {
    var values: [String: String]
    var plain: String?

    init(_ plain: String) {
        self.plain = plain
        self.values = [:]
    }

    init(json: JSONValue?) {
        switch json {
        case .string(let s)?:
            plain = s
            values = [:]
        case .object(let o)?:
            plain = nil
            values = o.compactMapValues(\.stringValue)
        default:
            plain = nil
            values = [:]
        }
    }

    var isEmpty: Bool { (plain ?? "").isEmpty && values.values.allSatisfy(\.isEmpty) }

    /// Best text for the user's languages (Chinese first, as the app UI is Chinese).
    var resolved: String {
        if let plain { return plain }
        return LocalizedText.lookup(values, languages: Locale.preferredLanguages + ["zh-Hans", "zh", "en"]) ?? values.values.first ?? ""
    }

    /// Most specific to broadest: `zh-Hans-CN` → `zh-Hans` → `zh` → any `zh-*`, then `en`.
    static func lookup(_ table: [String: String], languages: [String]) -> String? {
        for language in languages {
            var parts = language.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
            while !parts.isEmpty {
                let key = parts.joined(separator: "-")
                if let v = table[key] { return v }
                if let match = table.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame }) { return match.value }
                parts.removeLast()
            }
            let base = language.split(separator: "-").first.map(String.init) ?? language
            if let match = table.first(where: { $0.key.hasPrefix(base + "-") }) { return match.value }
        }
        return table["en"]
    }
}

struct SourceMark: Hashable, Sendable, Codable {
    var glyph: String?
    var image: String?
    var palette: [String]
}

struct PluginSourceManifest: Hashable, Sendable, Codable, Identifiable {
    var id: String
    var name: LocalizedText
    var shortName: LocalizedText?
    var mark: SourceMark?
    var requires: [String]
    var enableNotice: LocalizedText?

    var displayName: String { name.resolved }
    var displayShortName: String {
        let s = shortName?.resolved ?? ""
        return s.isEmpty ? displayName : s
    }
}

struct PluginManifest: Hashable, Sendable, Codable {
    var coda: Int
    var id: String
    var name: LocalizedText
    var version: String
    var author: String?
    var description: LocalizedText?
    var main: String
    var host: String?
    var locales: String?
    var assets: String?
    var permissions: [String]
    var hosts: [String]
    var secrets: [String]
    var sources: [PluginSourceManifest]
    var legacy: [String: [String]]
    var updateURL: String?
    var repository: String?
    var bugs: String?
    /// The manifest exactly as written.
    var raw: JSONValue

    var displayName: String { name.resolved }

    func allows(_ permission: String) -> Bool { permissions.contains(permission) }

    var allowsAnyHost: Bool { hosts.contains("*") }
}

struct ManifestError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

extension PluginManifest {
    private static let pluginIDPattern = try! NSRegularExpression(pattern: "^[a-z0-9-]{1,64}$")
    private static let sourceIDPattern = try! NSRegularExpression(pattern: "^[a-z0-9._-]{1,64}$")

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Parses and validates `plugin.json` without running any script.
    static func parse(_ data: Data) throws -> PluginManifest {
        let json: JSONValue
        do { json = try JSONValue.parse(data) } catch { throw ManifestError("plugin.json 不是合法的 JSON") }
        guard case .object = json else { throw ManifestError("plugin.json 必须是一个对象") }
        return try parse(json)
    }

    static func parse(_ json: JSONValue) throws -> PluginManifest {
        guard json["coda"]?.intValue == CodaCompat.formatVersion else {
            throw ManifestError("不支持的插件格式（coda 字段须为 1）")
        }
        guard let id = json["id"]?.stringValue, matches(pluginIDPattern, id) else {
            throw ManifestError("插件 id 不合法：只能包含小写字母、数字和 -，最长 64 个字符")
        }
        let name = LocalizedText(json: json["name"])
        guard !name.isEmpty else { throw ManifestError("缺少插件名称 name") }
        guard let version = json["version"]?.stringValue, SemanticVersion(version) != nil else {
            throw ManifestError("版本号 version 须为 主.次.修订，例如 1.2.0")
        }
        guard let main = json["main"]?.stringValue, main.hasSuffix(".js"), !main.hasPrefix("/"),
              !main.split(separator: "/").contains("..") else {
            throw ManifestError("入口 main 须为插件包内以 .js 结尾的相对路径")
        }
        let permissions = json["permissions"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if let unknown = permissions.first(where: { !CodaCompat.permissions.contains($0) }) {
            throw ManifestError("未知的权限：\(unknown)")
        }
        let hosts = json["hosts"]?.arrayValue?.compactMap(\.stringValue).map { $0.lowercased() } ?? []
        let secrets = json["secrets"]?.arrayValue?.compactMap(\.stringValue) ?? []

        guard let rawSources = json["sources"]?.arrayValue, !rawSources.isEmpty else {
            throw ManifestError("sources 至少要有一项")
        }
        var sources: [PluginSourceManifest] = []
        var seen = Set<String>()
        for raw in rawSources {
            guard let sid = raw["id"]?.stringValue, matches(sourceIDPattern, sid) else {
                throw ManifestError("平台 id 不合法：只能包含小写字母、数字、.、_、-，最长 64 个字符")
            }
            guard seen.insert(sid).inserted else { throw ManifestError("平台 id 重复：\(sid)") }
            let sname = LocalizedText(json: raw["name"])
            guard !sname.isEmpty else { throw ManifestError("平台 \(sid) 缺少名称") }
            guard let requires = raw["requires"]?.arrayValue?.compactMap(\.stringValue), !requires.isEmpty else {
                throw ManifestError("平台 \(sid) 缺少 requires")
            }
            if let unknown = requires.first(where: { !$0.hasPrefix("x.") && !CodaCompat.capabilityIDs.contains($0) }) {
                throw ManifestError("宿主不支持能力 \(unknown)")
            }
            var mark: SourceMark?
            if let m = raw["mark"]?.objectValue {
                mark = SourceMark(glyph: m["glyph"]?.stringValue, image: m["image"]?.stringValue,
                                  palette: m["palette"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            }
            let short = raw["shortName"].map { LocalizedText(json: $0) }
            let notice = raw["enableNotice"].map { LocalizedText(json: $0) }
            sources.append(PluginSourceManifest(id: sid, name: sname, shortName: short, mark: mark,
                                                requires: requires, enableNotice: notice))
        }

        var legacy: [String: [String]] = [:]
        if let l = json["legacy"]?.objectValue {
            for (key, value) in l {
                legacy[key] = value["keychain"]?.arrayValue?.compactMap(\.stringValue) ?? []
            }
        }
        if let updateURL = json["updateURL"]?.stringValue, !updateURL.lowercased().hasPrefix("https://") {
            throw ManifestError("updateURL 必须是 https 地址")
        }

        return PluginManifest(
            coda: 1, id: id, name: name, version: version,
            author: json["author"]?.stringValue,
            description: json["description"].map { LocalizedText(json: $0) },
            main: main, host: json["host"]?.stringValue,
            locales: json["locales"]?.stringValue, assets: json["assets"]?.stringValue,
            permissions: permissions, hosts: hosts, secrets: secrets, sources: sources,
            legacy: legacy, updateURL: json["updateURL"]?.stringValue,
            repository: json["repository"]?.stringValue, bugs: json["bugs"]?.stringValue,
            raw: json)
    }

    /// `true` when `host` (e.g. `>=0.1.0 <1`) admits `version`. Unparsable ranges admit.
    static func hostRange(_ range: String?, admits version: String) -> Bool {
        guard let range, !range.trimmingCharacters(in: .whitespaces).isEmpty,
              let current = SemanticVersion(version) else { return true }
        for raw in range.split(separator: " ") {
            var term = String(raw)
            var op = "="
            for candidate in [">=", "<=", ">", "<", "=", "^", "~"] where term.hasPrefix(candidate) {
                op = candidate
                term.removeFirst(candidate.count)
                break
            }
            guard let bound = SemanticVersion(term, lenient: true) else { continue }
            switch op {
            case ">=": if current < bound { return false }
            case "<=": if current > bound { return false }
            case ">": if current <= bound { return false }
            case "<": if current >= bound { return false }
            case "^": if current < bound || current.major != bound.major { return false }
            case "~": if current < bound || current.major != bound.major || current.minor != bound.minor { return false }
            default: if current != bound { return false }
            }
        }
        return true
    }
}

/// `major.minor.patch`, ignoring a `-prerelease` suffix in comparisons.
struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    var major: Int
    var minor: Int
    var patch: Int

    init?(_ text: String, lenient: Bool = false) {
        let core = text.trimmingCharacters(in: .whitespaces).split(separator: "-", maxSplits: 1).first.map(String.init) ?? ""
        let cleaned = core.hasPrefix("v") ? String(core.dropFirst()) : core
        let parts = cleaned.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        if lenient {
            guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { return nil }
            major = parts[0]!
            minor = parts.count > 1 ? parts[1]! : 0
            patch = parts.count > 2 ? parts[2]! : 0
        } else {
            guard parts.count == 3, let a = parts[0], let b = parts[1], let c = parts[2] else { return nil }
            major = a; minor = b; patch = c
        }
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var description: String { "\(major).\(minor).\(patch)" }

    /// `true` when `candidate` is a newer version than `installed`.
    static func isNewer(_ candidate: String, than installed: String) -> Bool {
        guard let c = SemanticVersion(candidate, lenient: true), let i = SemanticVersion(installed, lenient: true) else {
            return candidate != installed
        }
        return c > i
    }
}

/// Host allow-list matching for `plugin.json` `hosts`.
enum HostPattern {
    static func allows(_ host: String?, patterns: [String]) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        for pattern in patterns {
            if pattern == "*" { return true }
            if pattern.hasPrefix("*.") {
                let base = String(pattern.dropFirst(2))
                if host == base || host.hasSuffix("." + base) { return true }
            } else if host == pattern {
                return true
            }
        }
        return false
    }
}

/// A plugin source (`index.json`): `{ name, plugins: [{ id, name, version, url, sha256, … }] }`.
struct PluginIndex: Hashable, Sendable, Codable {
    struct Entry: Hashable, Sendable, Codable, Identifiable {
        var id: String
        var name: String
        var version: String
        var author: String?
        var description: String?
        var url: String
        var sha256: String?
        var tag: String?
    }

    var name: String
    var plugins: [Entry]

    static func parse(_ data: Data) throws -> PluginIndex {
        let json: JSONValue
        do { json = try JSONValue.parse(data) } catch { throw ManifestError("插件源不是合法的 JSON") }
        guard let list = json["plugins"]?.arrayValue else { throw ManifestError("插件源缺少 plugins 列表") }
        let entries: [Entry] = list.compactMap { item in
            guard let id = item["id"]?.stringValue, let url = item["url"]?.stringValue else { return nil }
            return Entry(id: id,
                         name: LocalizedText(json: item["name"]).resolved.isEmpty ? id : LocalizedText(json: item["name"]).resolved,
                         version: item["version"]?.stringValue ?? "0.0.0",
                         author: item["author"]?.stringValue,
                         description: item["description"].map { LocalizedText(json: $0).resolved },
                         url: url,
                         sha256: item["sha256"]?.stringValue?.lowercased(),
                         tag: item["tag"]?.stringValue)
        }
        let name = json["name"].map { LocalizedText(json: $0).resolved } ?? ""
        return PluginIndex(name: name.isEmpty ? "插件源" : name, plugins: entries)
    }
}
