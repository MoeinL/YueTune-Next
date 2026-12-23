import Foundation

// Platform-neutral sync model shared by every backend (iCloud / CloudKit,
// WebDAV and the .yuetunebackup file). No app types here, so it is compiled
// straight into the unit tests (Linux + macOS).
//
// Each category is a document of keyed entries. Every entry carries the time
// it last changed and whether it was deleted (a tombstone). Two documents
// merge entry by entry: the newer write wins (last-writer-wins per record),
// so a set such as the liked songs merges as the union of both sides minus
// the songs either side removed later.

/// What can be synced. Raw values are stored in bundles and CloudKit record names.
enum SyncCategory: String, CaseIterable, Codable, Sendable {
    case playlists
    case likes
    case history
    case listening
    case settings
    case plugins
    case lyricSources
    case accounts

    var title: String {
        switch self {
        case .playlists: return "歌单"
        case .likes: return "我喜欢的音乐"
        case .history: return "播放记录"
        case .listening: return "听歌统计"
        case .settings: return "设置"
        case .plugins: return "插件列表与插件设置"
        case .lyricSources: return "歌词源选择"
        case .accounts: return "登录数据"
        }
    }

    var systemImage: String {
        switch self {
        case .playlists: return "music.note.list"
        case .likes: return "heart"
        case .history: return "clock"
        case .listening: return "chart.bar"
        case .settings: return "gearshape"
        case .plugins: return "puzzlepiece.extension"
        case .lyricSources: return "quote.bubble"
        case .accounts: return "key"
        }
    }

    /// Login secrets only sync when the user turns them on.
    var enabledByDefault: Bool { self != .accounts }

    /// `true` when a key that was synced before and is now missing locally
    /// means the user deleted it (so the deletion spreads to other devices).
    /// History and settings only grow or change; accounts never log out
    /// other devices.
    var tracksDeletions: Bool {
        switch self {
        case .playlists, .likes, .plugins, .lyricSources: return true
        case .history, .listening, .settings, .accounts: return false
        }
    }
}

/// One keyed record of a category.
struct SyncEntry: Codable, Hashable, Sendable {
    var modified: Date
    var deleted: Bool = false
    var value: JSONValue?
    /// Device that wrote it (shown in diagnostics only).
    var device: String?
}

/// A category's records.
struct SyncDocument: Codable, Hashable, Sendable {
    var entries: [String: SyncEntry] = [:]

    init(entries: [String: SyncEntry] = [:]) { self.entries = entries }

    /// Values of the entries that are not deleted.
    var liveValues: [String: JSONValue] {
        entries.compactMapValues { entry -> JSONValue? in
            if entry.deleted { return Optional<JSONValue>.none }
            return entry.value ?? JSONValue.null
        }
    }

    var liveCount: Int { entries.values.filter { !$0.deleted }.count }
    var isEmpty: Bool { entries.isEmpty }
}

enum SyncMerge {
    /// Dates are kept at millisecond precision so they survive JSON and CloudKit unchanged.
    static func rounded(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    /// Whether `a` replaces `b`. Newer write wins; on an exact tie a deletion
    /// wins, then the larger value, so every device picks the same entry.
    static func wins(_ a: SyncEntry, over b: SyncEntry) -> Bool {
        let ta = rounded(a.modified), tb = rounded(b.modified)
        if ta != tb { return ta > tb }
        if a.deleted != b.deleted { return a.deleted }
        let va = a.value?.jsonString ?? "", vb = b.value?.jsonString ?? ""
        if va != vb { return va > vb }
        return (a.device ?? "") > (b.device ?? "")
    }

    /// Entry-wise last-writer-wins merge. Commutative, associative and idempotent.
    static func merge(_ a: SyncDocument, _ b: SyncDocument) -> SyncDocument {
        var out = a.entries
        for (key, entry) in b.entries {
            if let mine = out[key] {
                if wins(entry, over: mine) { out[key] = entry }
            } else {
                out[key] = entry
            }
        }
        return SyncDocument(entries: out)
    }

    /// Turns the current local values into a document, using `previous`
    /// (what was last synced) to find what changed since: changed or new
    /// keys get `now`, unchanged keys keep their old entry, and keys that
    /// disappeared become tombstones when the category tracks deletions.
    static func stamp(current: [String: JSONValue], previous: SyncDocument, now: Date,
                      device: String? = nil, tracksDeletions: Bool) -> SyncDocument {
        let now = rounded(now)
        var out: [String: SyncEntry] = [:]
        for (key, value) in current {
            if let old = previous.entries[key], !old.deleted, (old.value ?? .null) == value {
                out[key] = old
            } else {
                out[key] = SyncEntry(modified: now, deleted: false, value: value, device: device)
            }
        }
        for (key, old) in previous.entries where current[key] == nil {
            if old.deleted || !tracksDeletions {
                out[key] = old
            } else {
                out[key] = SyncEntry(modified: now, deleted: true, value: nil, device: device)
            }
        }
        return SyncDocument(entries: out)
    }

    /// Drops tombstones older than `date` (every device has seen them by then).
    static func pruneTombstones(_ doc: SyncDocument, olderThan date: Date) -> SyncDocument {
        SyncDocument(entries: doc.entries.filter { !($0.value.deleted && $0.value.modified < date) })
    }

    /// What applying `merged` changes compared with the local values.
    static func changes(from current: [String: JSONValue], to merged: SyncDocument) -> (added: Int, updated: Int, removed: Int) {
        let target = merged.liveValues
        var added = 0, updated = 0, removed = 0
        for (key, value) in target {
            if let mine = current[key] { if mine != value { updated += 1 } } else { added += 1 }
        }
        for key in current.keys where target[key] == nil { removed += 1 }
        return (added, updated, removed)
    }
}

// MARK: - History

/// Play history: one entry per song (its last play time is `modified`), the
/// newest `limit` songs are kept, and 「清空播放记录」 is a marker entry so the
/// clear reaches other devices without tombstoning every song.
enum SyncHistory {
    static let clearedKey = "__cleared"
    static let limit = 300

    struct Item: Hashable, Sendable {
        var key: String
        var playedAt: Date
        var value: JSONValue
    }

    static func document(items: [Item], clearedAt: Date?, device: String? = nil) -> SyncDocument {
        var entries: [String: SyncEntry] = [:]
        for item in items {
            let entry = SyncEntry(modified: SyncMerge.rounded(item.playedAt), value: item.value, device: device)
            if let old = entries[item.key], !SyncMerge.wins(entry, over: old) { continue }
            entries[item.key] = entry
        }
        if let clearedAt {
            entries[clearedKey] = SyncEntry(modified: SyncMerge.rounded(clearedAt), value: .bool(true), device: device)
        }
        return SyncDocument(entries: entries)
    }

    static func clearedAt(_ doc: SyncDocument) -> Date? { doc.entries[clearedKey]?.modified }

    /// Removes songs played before the last clear and keeps the newest `limit`.
    static func normalize(_ doc: SyncDocument, limit: Int = limit) -> SyncDocument {
        let cleared = clearedAt(doc)
        var songs = doc.entries.filter { key, entry in
            key != clearedKey && !entry.deleted && (cleared == nil || entry.modified > cleared!)
        }
        if songs.count > limit {
            let keep = Set(songs.sorted { $0.value.modified > $1.value.modified }.prefix(limit).map(\.key))
            songs = songs.filter { keep.contains($0.key) }
        }
        if let marker = doc.entries[clearedKey] { songs[clearedKey] = marker }
        return SyncDocument(entries: songs)
    }

    /// Songs newest first.
    static func items(_ doc: SyncDocument) -> [Item] {
        normalize(doc).entries
            .filter { $0.key != clearedKey }
            .compactMap { key, entry in entry.value.map { Item(key: key, playedAt: entry.modified, value: $0) } }
            .sorted { $0.playedAt != $1.playedAt ? $0.playedAt > $1.playedAt : $0.key < $1.key }
    }
}

// MARK: - Song keys

/// Device-independent keys for songs. Online songs use their platform id;
/// local files only exist on one device, so they are matched by their tags.
enum SyncKeys {
    static func remote(_ songKey: String) -> String { "r:" + songKey }

    static func local(title: String, artist: String, album: String) -> String {
        "l:" + [title, artist, album].map(normalize).joined(separator: "|")
    }

    static func isLocal(_ key: String) -> Bool { key.hasPrefix("l:") }
    static func isRemote(_ key: String) -> Bool { key.hasPrefix("r:") }

    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

// MARK: - Bundle

/// Everything one device knows, as exchanged with a backend or saved as a
/// `.yuetunebackup` file.
struct SyncBundle: Codable, Sendable, Equatable {
    static let format = "yuetune.sync"
    static let currentVersion = 1
    static let fileExtension = "yuetunebackup"

    var format: String = SyncBundle.format
    var version: Int = SyncBundle.currentVersion
    var device: String
    var createdAt: Date
    var categories: [String: SyncDocument]

    init(device: String, createdAt: Date = Date(), categories: [SyncCategory: SyncDocument]) {
        self.device = device
        self.createdAt = SyncMerge.rounded(createdAt)
        self.categories = Dictionary(uniqueKeysWithValues: categories.map { ($0.key.rawValue, $0.value) })
    }

    func document(_ category: SyncCategory) -> SyncDocument { categories[category.rawValue] ?? SyncDocument() }

    var includedCategories: [SyncCategory] { SyncCategory.allCases.filter { categories[$0.rawValue] != nil } }

    /// Category-wise merge of two bundles (only the categories in `only`, when given).
    func merged(with other: SyncBundle, only: Set<SyncCategory>? = nil) -> SyncBundle {
        var out: [SyncCategory: SyncDocument] = [:]
        for category in SyncCategory.allCases where only?.contains(category) ?? true {
            let a = categories[category.rawValue], b = other.categories[category.rawValue]
            guard a != nil || b != nil else { continue }
            var doc = SyncMerge.merge(a ?? SyncDocument(), b ?? SyncDocument())
            if category == .history { doc = SyncHistory.normalize(doc) }
            if category == .listening { doc = SyncListening.normalize(doc) }
            out[category] = doc
        }
        return SyncBundle(device: device, createdAt: max(createdAt, other.createdAt), categories: out)
    }

    static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]
        return e
    }

    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }

    func encoded(pretty: Bool = false) throws -> Data { try Self.encoder(pretty: pretty).encode(self) }

    static func decode(_ data: Data) throws -> SyncBundle {
        let bundle: SyncBundle
        do {
            bundle = try decoder.decode(SyncBundle.self, from: data)
        } catch {
            throw SyncError.invalidBundle
        }
        guard bundle.format == format else { throw SyncError.invalidBundle }
        guard bundle.version <= currentVersion else { throw SyncError.newerVersion(bundle.version) }
        return bundle
    }
}

enum SyncError: LocalizedError, Equatable {
    case invalidBundle
    case newerVersion(Int)
    case unavailable(String)
    case http(Int, String)
    case conflict
    case message(String)

    var errorDescription: String? {
        switch self {
        case .invalidBundle: return "不是有效的 YueTune 同步包"
        case .newerVersion(let v): return "同步数据来自更新版本的 YueTune（格式 \(v)），请先更新应用"
        case .unavailable(let m): return m
        case .http(let code, let m): return m.isEmpty ? "服务器返回 \(code)" : "服务器返回 \(code)：\(m)"
        case .conflict: return "其他设备正在同时同步，请稍后重试"
        case .message(let m): return m
        }
    }
}

// MARK: - WebDAV paths

enum WebDAVPaths {
    static let folder = "YueTune"
    static let fileName = "yuetune-sync.json"

    /// `https://dav.example.com/remote.php/dav/files/me` → `…/me/YueTune/`.
    static func folderURL(base: String) -> URL? {
        var text = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") { text = "https://" + text }
        guard var url = URL(string: text), url.host != nil else { return nil }
        if !url.absoluteString.hasSuffix("/") { url = URL(string: url.absoluteString + "/")! }
        return url.appendingPathComponent(folder, isDirectory: true)
    }

    static func fileURL(base: String) -> URL? {
        folderURL(base: base)?.appendingPathComponent(fileName, isDirectory: false)
    }

    static func basicAuth(user: String, password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }
}
