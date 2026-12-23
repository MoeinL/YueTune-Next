import Foundation
import Observation
import Security

// MARK: - Errors

/// An error with a Coda error code (`auth-required`, `no-stream`, `network`, …).
struct PluginError: LocalizedError, Equatable, Sendable {
    var code: String
    var message: String
    var details: JSONValue?

    init(_ code: String, _ message: String = "", details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    init(json: JSONValue) {
        code = json["code"]?.stringValue ?? "script"
        message = json["message"]?.stringValue ?? ""
        details = json["details"]
    }

    var errorDescription: String? {
        if !message.isEmpty { return message }
        return PluginError.defaultMessage(for: code)
    }

    var json: JSONValue {
        var o: [String: JSONValue] = ["code": .string(code), "message": .string(message)]
        if let details { o["details"] = details }
        return .object(o)
    }

    static func defaultMessage(for code: String) -> String {
        switch code {
        case "auth-required": return "需要登录，或登录已过期"
        case "membership-required": return "需要会员才能播放"
        case "region-blocked": return "当前地区无法使用"
        case "not-found": return "找不到这首歌"
        case "no-stream": return "没有可播放的音源"
        case "unsupported": return "平台不支持此操作"
        case "network": return "网络连接失败"
        case "rate-limited": return "请求过于频繁，请稍后再试"
        case "permission-denied": return "插件没有声明所需的权限"
        case "timeout": return "插件响应超时"
        case "cancelled": return "已取消"
        case "storage-full": return "插件存储空间已满"
        default: return "插件出错（\(code)）"
        }
    }

    static let cancelled = PluginError("cancelled")
}

// MARK: - Paths

enum PluginPaths {
    static var root: URL { ensure(AppPaths.root.appendingPathComponent("Plugins", isDirectory: true)) }
    static var installed: URL { ensure(root.appendingPathComponent("Installed", isDirectory: true)) }
    static var staging: URL { ensure(root.appendingPathComponent("Staging", isDirectory: true)) }
    static var data: URL { ensure(root.appendingPathComponent("Data", isDirectory: true)) }
    static var registryFile: URL { root.appendingPathComponent("registry.json") }
    static var sourcesFile: URL { root.appendingPathComponent("sources.json") }
    static var accountsFile: URL { root.appendingPathComponent("accounts.json") }

    static func dataDirectory(for pluginID: String) -> URL {
        ensure(data.appendingPathComponent(pluginID, isDirectory: true))
    }

    static var cache: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return ensure(base.appendingPathComponent("PluginAudio", isDirectory: true))
    }

    static var picks: URL { ensure(URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("PluginPicks", isDirectory: true)) }

    @discardableResult
    static func ensure(_ url: URL) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in e {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

// MARK: - Logs

/// App-wide run log (设置 → 运行日志), persisted on disk with rotation, plus
/// per-plugin logs for the plugin detail page. Messages are redacted
/// (cookies, tokens, search terms) before they are kept anywhere.
@MainActor
@Observable
final class AppLog {
    static let shared = AppLog()

    /// Newest `displayLimit` entries, oldest first.
    private(set) var entries: [LogEntry] = []
    /// Entries stored on disk (all rotated files).
    private(set) var totalCount = 0
    private(set) var pluginEntries: [String: [LogEntry]] = [:]
    let displayLimit = 1500
    private let pluginLimit = 400

    @ObservationIgnored let store: LogFileStore
    @ObservationIgnored private let queue = DispatchQueue(label: "yuetune.log", qos: .utility)
    @ObservationIgnored private var pending: [LogEntry] = []
    @ObservationIgnored private var flushScheduled = false

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        store = LogFileStore(directory: dir)
        let store = self.store
        let limit = displayLimit
        queue.async {
            let loaded = store.loadRecent(limit: limit)
            let total = store.totalCount
            Task { @MainActor in AppLog.shared.merge(loaded: loaded, total: total) }
        }
    }

    private func merge(loaded: [LogEntry], total: Int) {
        let seen = Set(entries.map(\.id))
        let older = loaded.filter { !seen.contains($0.id) }
        entries = older + entries
        if entries.count > displayLimit { entries.removeFirst(entries.count - displayLimit) }
        totalCount = max(total + pending.count, entries.count)
    }

    func add(_ level: LogEntry.Level, _ category: String, _ message: String) {
        let entry = LogEntry(level: level, category: category, message: LogRedactor.redact(message))
        entries.append(entry)
        if entries.count > displayLimit { entries.removeFirst(entries.count - displayLimit) }
        totalCount += 1
        pending.append(entry)
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            self.flush()
        }
    }

    /// Writes pending entries now (also called when the app goes to the background).
    func flush() {
        flushScheduled = false
        let batch = pending
        pending = []
        guard !batch.isEmpty else { return }
        let store = self.store
        queue.async { store.append(batch) }
    }

    func plugin(_ pluginID: String, _ level: LogEntry.Level, _ message: String) {
        let text = LogRedactor.redact(message)
        var list = pluginEntries[pluginID, default: []]
        list.append(LogEntry(level: level, category: pluginID, message: text))
        if list.count > pluginLimit { list.removeFirst(list.count - pluginLimit) }
        pluginEntries[pluginID] = list
        if level == .warn || level == .error {
            add(level, LogCategory.plugin, "[\(PluginManager.shared.displayName(pluginID))] \(text)")
        }
    }

    func clear() {
        entries.removeAll()
        pluginEntries.removeAll()
        pending.removeAll()
        totalCount = 0
        let store = self.store
        queue.async { store.clear() }
    }

    func clearPlugin(_ id: String) { pluginEntries[id] = nil }

    /// Re-reads the newest entries from disk.
    func reload() async {
        flush()
        let store = self.store
        let limit = displayLimit
        let (loaded, total) = await withCheckedContinuation { (cont: CheckedContinuation<([LogEntry], Int), Never>) in
            queue.async { cont.resume(returning: (store.loadRecent(limit: limit), store.totalCount)) }
        }
        entries = loaded
        totalCount = total
    }

    /// Every stored entry as text (for 导出到文件…).
    func exportAll() async -> [LogEntry] {
        flush()
        let store = self.store
        return await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: store.loadAll()) }
        }
    }

    nonisolated static func log(_ level: LogEntry.Level, _ category: String, _ message: String) {
        Task { @MainActor in AppLog.shared.add(level, category, message) }
    }

    nonisolated static func pluginLog(_ id: String, _ level: LogEntry.Level, _ message: String) {
        Task { @MainActor in AppLog.shared.plugin(id, level, message) }
    }
}

// MARK: - Storage (coda.storage)

/// JSON values per plugin, synchronous for the script, written to disk lazily.
final class PluginStorage: @unchecked Sendable {
    static let limit = 4 * 1024 * 1024

    private let url: URL
    private let metaURL: URL
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var meta: [String: String] = [:]
    private var dirty = false
    private var saveScheduled = false

    init(pluginID: String) {
        let dir = PluginPaths.dataDirectory(for: pluginID)
        url = dir.appendingPathComponent("storage.json")
        metaURL = dir.appendingPathComponent("meta.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            values = decoded
        }
        if let data = try? Data(contentsOf: metaURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            meta = decoded
        }
    }

    func get(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func set(_ key: String, json: String) throws {
        lock.lock()
        let current = values.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        let previous = values[key].map { key.utf8.count + $0.utf8.count } ?? 0
        if current - previous + key.utf8.count + json.utf8.count > Self.limit {
            lock.unlock()
            throw PluginError("storage-full", "插件存储已超过 4 MB")
        }
        values[key] = json
        lock.unlock()
        scheduleSave()
    }

    func remove(_ key: String) {
        lock.lock(); values[key] = nil; lock.unlock()
        scheduleSave()
    }

    func keys() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return values.keys.sorted()
    }

    func clear() {
        lock.lock(); values.removeAll(); lock.unlock()
        scheduleSave()
    }

    /// Random per plugin and device (`coda.device.deviceId`).
    func deviceID() -> String {
        lock.lock()
        if let id = meta["deviceId"] { lock.unlock(); return id }
        let id = UUID().uuidString.lowercased()
        meta["deviceId"] = id
        let snapshot = meta
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: metaURL, options: .atomic) }
        return id
    }

    private func scheduleSave() {
        lock.lock()
        dirty = true
        let shouldSchedule = !saveScheduled
        saveScheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.flush() }
    }

    func flush() {
        lock.lock()
        let snapshot = values
        let needs = dirty
        dirty = false
        saveScheduled = false
        lock.unlock()
        guard needs, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Keychain

enum Keychain {
    static func set(_ value: String?, service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard let value else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(service: String, account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func removeAll(service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// `coda.secrets`: keychain slots declared in `plugin.json`.
struct PluginSecrets: Sendable {
    let pluginID: String
    let slots: [String]

    private var service: String { "com.moeinl.yuetune.plugin.\(pluginID)" }

    func get(_ slot: String) throws -> String? {
        try check(slot)
        return Keychain.get(service: service, account: slot)
    }

    func set(_ slot: String, _ value: String?) throws {
        try check(slot)
        if let value, value.utf8.count > 64 * 1024 { throw PluginError("secrets", "钥匙串槽位最多 64 KB") }
        Keychain.set(value, service: service, account: slot)
    }

    func clear() { Keychain.removeAll(service: service) }

    private func check(_ slot: String) throws {
        guard slots.contains(slot) else { throw PluginError("secrets", "plugin.json 没有声明钥匙串槽位 \(slot)") }
    }
}
