import Foundation

// Run log core (设置 → 运行日志): entries, redaction, filtering and the
// rotating on-disk store. Foundation only, so it is unit-tested on Linux too.

struct LogEntry: Identifiable, Hashable, Sendable, Codable {
    enum Level: String, Sendable, Codable, CaseIterable {
        case debug, info, warn, error

        /// Tag shown next to the category (nothing for info / debug).
        var tag: String? {
            switch self {
            case .warn: return "警告"
            case .error: return "错误"
            default: return nil
            }
        }

        var isProblem: Bool { self == .warn || self == .error }
    }

    var id = UUID()
    let date: Date
    let level: Level
    let category: String
    let message: String

    init(id: UUID = UUID(), date: Date = Date(), level: Level, category: String, message: String) {
        self.id = id
        self.date = date
        self.level = level
        self.category = category
        self.message = message
    }

    private enum CodingKeys: String, CodingKey { case id, t, l, c, m }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        date = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .t))
        level = Level(rawValue: (try? c.decode(String.self, forKey: .l)) ?? "info") ?? .info
        category = (try? c.decode(String.self, forKey: .c)) ?? "其他"
        message = (try? c.decode(String.self, forKey: .m)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode((date.timeIntervalSince1970 * 1000).rounded() / 1000, forKey: .t)
        try c.encode(level.rawValue, forKey: .l)
        try c.encode(category, forKey: .c)
        try c.encode(message, forKey: .m)
    }
}

/// Categories offered by the 分类 picker, in display order.
enum LogCategory {
    static let launch = "启动"
    static let playback = "播放"
    static let performance = "性能"
    static let update = "更新"
    static let account = "账号"
    static let download = "下载"
    static let cache = "缓存"
    static let sync = "同步"
    static let settings = "设置"
    static let plugin = "插件"
    static let interface = "界面"

    static let all = [launch, playback, performance, update, account, download, cache, sync, settings, plugin, interface]

    /// Picker choices: the known categories plus any others found in `entries`.
    static func choices(for entries: [LogEntry]) -> [String] {
        var result = all
        for e in entries where !result.contains(e.category) { result.append(e.category) }
        return result
    }
}

// MARK: - Redaction

/// Removes cookies, login tokens and search terms before anything is stored.
enum LogRedactor {
    static let hidden = "<已隐藏>"
    static let searchTerm = "<搜索词>"

    private struct Rule {
        let regex: NSRegularExpression
        let template: String
    }

    private static let sensitiveKeys = [
        "cookie", "set-cookie", "music_u", "music_a", "music_r_t", "__csrf", "csrf_token", "csrf", "token",
        "access_token", "refresh_token", "accesstoken", "refreshtoken", "authorization", "auth", "session",
        "sessionid", "session_id", "sid", "uin", "qm_keyst", "qqmusic_key", "psrf_qqaccess_token", "musickey",
        "password", "passwd", "pwd", "secret", "api_key", "apikey", "key", "sign", "signature", "ticket",
        "skey", "p_skey", "openid", "unionid", "kg_mid", "userkey", "authkey", "vkey", "guid",
    ]

    private static let searchKeys = ["keyword", "keywords", "query", "q", "s", "w", "word", "search", "searchkey", "kw", "term"]

    private static let rules: [Rule] = {
        func rule(_ pattern: String, _ template: String) -> Rule {
            Rule(regex: try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive]), template: template)
        }
        let keys = sensitiveKeys.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let search = searchKeys.joined(separator: "|")
        return [
            // Whole cookie headers.
            rule("\\b(cookie|set-cookie)(\"?\\s*[:=]\\s*)(\"[^\"]*\"|[^\\n]+)", "$1$2\(hidden)"),
            // Bearer / Basic credentials.
            rule("\\b(bearer|basic)\\s+[A-Za-z0-9._~+/=-]{6,}", "$1 \(hidden)"),
            // JSON web tokens anywhere.
            rule("eyJ[A-Za-z0-9_-]{6,}\\.[A-Za-z0-9_-]{6,}\\.[A-Za-z0-9_-]{6,}", hidden),
            // key=value / "key": "value" for sensitive keys.
            rule("(?<![A-Za-z0-9_])(\(keys))(\"?\\s*[:=]\\s*\"?)([^\\s\"'&;,}\\]]+)", "$1$2\(hidden)"),
            // Search terms in query strings.
            rule("([?&](?:\(search))=)([^&\\s#]+)", "$1\(searchTerm)"),
            // Search terms in JSON-ish payloads.
            rule("(\"(?:\(search))\"\\s*:\\s*\")([^\"]*)(\")", "$1\(searchTerm)$3"),
            // 搜索“…” / 搜索 "…"
            rule("(搜索\\s*[“\"「])([^”\"」]*)([”\"」])", "$1\(searchTerm)$3"),
            // Long opaque strings (session ids, keys).
            rule("(?<![A-Za-z0-9_+=/-])(?=[A-Za-z0-9_+=-]*[0-9])(?=[A-Za-z0-9_+=-]*[A-Za-z])[A-Za-z0-9_+=-]{48,}", hidden),
        ]
    }()

    static func redact(_ text: String) -> String {
        var result = text
        for rule in rules {
            let range = NSRange(result.startIndex..., in: result)
            result = rule.regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: rule.template)
        }
        return result
    }
}

// MARK: - Filtering

struct LogFilter: Equatable, Sendable {
    /// nil = 全部.
    var category: String?
    var problemsOnly = false

    func matches(_ entry: LogEntry) -> Bool {
        if problemsOnly && !entry.level.isProblem { return false }
        if let category, entry.category != category { return false }
        return true
    }

    func apply(_ entries: [LogEntry]) -> [LogEntry] { entries.filter(matches) }
}

// MARK: - Formatting

enum LogFormatter {
    /// `12-23 20:01:34.461`
    static func timestamp(_ date: Date) -> String {
        let totalMs = (date.timeIntervalSince1970 * 1000).rounded()
        let seconds = (totalMs / 1000).rounded(.down)
        let ms = min(999, max(0, Int(totalMs - seconds * 1000)))
        let c = Calendar.current.dateComponents([.month, .day, .hour, .minute, .second],
                                                from: Date(timeIntervalSince1970: seconds))
        return String(format: "%02d-%02d %02d:%02d:%02d.%03d", c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0, ms)
    }

    static func line(_ entry: LogEntry) -> String {
        var s = "\(timestamp(entry.date)) [\(entry.category)]"
        if let tag = entry.level.tag { s += " \(tag)" }
        return s + " " + entry.message
    }

    static func text(_ entries: [LogEntry], header: String? = nil) -> String {
        var lines: [String] = []
        if let header { lines.append(header); lines.append("") }
        lines += entries.map(line)
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - On-disk store

/// JSON-lines files: `run.log` plus up to `maxArchives` rotated files
/// (`run.1.log` newest). Thread-safe.
final class LogFileStore: @unchecked Sendable {
    let directory: URL
    let maxBytes: Int
    let maxArchives: Int

    private let lock = NSLock()
    private var currentSize = 0
    private var counted = false
    private var total = 0

    init(directory: URL, maxBytes: Int = 1_000_000, maxArchives: Int = 3) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.maxArchives = maxArchives
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        currentSize = (try? FileManager.default.attributesOfItem(atPath: currentURL.path)[.size] as? Int) ?? 0
    }

    var currentURL: URL { directory.appendingPathComponent("run.log") }
    func archiveURL(_ n: Int) -> URL { directory.appendingPathComponent("run.\(n).log") }

    /// Files from oldest to newest.
    var files: [URL] {
        let archives = (1...max(1, maxArchives)).reversed().map(archiveURL)
        return (archives + [currentURL]).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Number of entries stored on disk.
    var totalCount: Int {
        lock.lock(); defer { lock.unlock() }
        ensureCounted()
        return total
    }

    private func ensureCounted() {
        guard !counted else { return }
        total = files.reduce(0) { $0 + Self.lineCount($1) }
        counted = true
    }

    private static func lineCount(_ url: URL) -> Int {
        guard let data = try? Data(contentsOf: url) else { return 0 }
        return data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    func append(_ entries: [LogEntry]) {
        guard !entries.isEmpty else { return }
        let encoder = JSONEncoder()
        var blob = Data()
        for e in entries {
            guard var line = try? encoder.encode(e) else { continue }
            line.append(0x0A)
            blob.append(line)
        }
        lock.lock(); defer { lock.unlock() }
        ensureCounted()
        if currentSize > 0 && currentSize + blob.count > maxBytes { rotate() }
        if let handle = try? FileHandle(forWritingTo: currentURL) {
            handle.seekToEndOfFile()
            handle.write(blob)
            try? handle.close()
        } else {
            try? blob.write(to: currentURL)
        }
        currentSize += blob.count
        total += entries.count
    }

    private func rotate() {
        let fm = FileManager.default
        try? fm.removeItem(at: archiveURL(maxArchives))
        if maxArchives > 1 {
            for n in stride(from: maxArchives - 1, through: 1, by: -1) where fm.fileExists(atPath: archiveURL(n).path) {
                try? fm.moveItem(at: archiveURL(n), to: archiveURL(n + 1))
            }
        }
        if maxArchives >= 1 {
            try? fm.moveItem(at: currentURL, to: archiveURL(1))
        } else {
            try? fm.removeItem(at: currentURL)
        }
        currentSize = 0
        total = files.reduce(0) { $0 + Self.lineCount($1) }
    }

    /// The newest `limit` entries, oldest first.
    func loadRecent(limit: Int) -> [LogEntry] {
        lock.lock(); defer { lock.unlock() }
        let decoder = JSONDecoder()
        var result: [LogEntry] = []
        for url in files.reversed() {
            guard let data = try? Data(contentsOf: url) else { continue }
            let lines = data.split(separator: 0x0A)
            var chunk: [LogEntry] = []
            for line in lines.reversed() {
                if result.count + chunk.count >= limit { break }
                if let e = try? decoder.decode(LogEntry.self, from: Data(line)) { chunk.append(e) }
            }
            result = chunk.reversed() + result
            if result.count >= limit { break }
        }
        return result
    }

    /// Every stored entry, oldest first.
    func loadAll() -> [LogEntry] { loadRecent(limit: Int.max) }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        for url in files { try? FileManager.default.removeItem(at: url) }
        currentSize = 0
        total = 0
        counted = true
    }
}

// MARK: - Releases

/// `build-26` style tags published by CI.
enum ReleaseVersion {
    static func buildNumber(fromTag tag: String) -> Int? {
        let digits = tag.split(whereSeparator: { !$0.isNumber }).last.map(String.init)
        return digits.flatMap(Int.init)
    }

    /// The newest release among GitHub `/releases` JSON objects (skips drafts).
    static func newest(in releases: [JSONValue]) -> (tag: String, build: Int, url: String?)? {
        releases.compactMap { r -> (String, Int, String?)? in
            guard r["draft"]?.boolValue != true, let tag = r["tag_name"]?.stringValue,
                  let build = buildNumber(fromTag: tag) else { return nil }
            return (tag, build, r["html_url"]?.stringValue)
        }
        .max { $0.1 < $1.1 }
        .map { (tag: $0.0, build: $0.1, url: $0.2) }
    }
}
