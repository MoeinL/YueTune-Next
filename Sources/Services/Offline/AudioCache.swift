import Foundation

/// Size-capped LRU cache of online songs, filled while they play.
///
/// Files are stored already decrypted and playable (the same output the
/// encrypted pipeline produces), so a cache hit is opened by AVPlayer
/// directly. Plain streams are played from the network and downloaded into
/// the cache next to playback; encrypted / whole-file sources land here as
/// part of being decrypted.
final class AudioCache: @unchecked Sendable {
    static let shared = AudioCache()

    private let lock = NSLock()
    private var index = CacheIndex()
    private var pins: [String] = []
    private var fills: [String: Task<Void, Never>] = [:]
    private var fillOrder: [String] = []
    private var saveScheduled = false

    private enum Key {
        static let enabled = "cache.enabled"
        static let limitMB = "cache.limitMB"
    }

    static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return PluginPaths.ensure(base.appendingPathComponent("AudioCache", isDirectory: true))
    }

    private static var indexFile: URL { directory.appendingPathComponent("index.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.indexFile),
           let decoded = try? JSONDecoder().decode(CacheIndex.self, from: data) {
            index = decoded
        }
        // Files decrypted by earlier builds (kept-recent-3 scheme).
        let legacy = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PluginAudio", isDirectory: true)
        if let legacy { try? FileManager.default.removeItem(at: legacy) }
        reconcile()
    }

    // MARK: Settings

    /// 边听边缓存. When off, decrypted files are still kept for the songs
    /// that are playing, but nothing else is retained.
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Key.enabled) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.enabled)
            enforceLimit()
        }
    }

    var limitMB: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: Key.limitMB)
            return v > 0 ? v : CacheLimits.defaultMB
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Key.limitMB)
            enforceLimit()
        }
    }

    var limitBytes: Int64 { isEnabled ? Int64(limitMB) * 1024 * 1024 : 0 }

    // MARK: Queries

    var usage: (bytes: Int64, count: Int) {
        lock.lock(); defer { lock.unlock() }
        return (index.totalSize, index.count)
    }

    /// Cached playable file for a song, marking it as recently used.
    func lookup(_ key: String) -> URL? {
        lock.lock()
        guard let entry = index.entry(key) else { lock.unlock(); return nil }
        let url = Self.directory.appendingPathComponent(entry.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            index.remove(key)
            lock.unlock()
            scheduleSave()
            return nil
        }
        index.touch(key)
        pinLocked(key)
        lock.unlock()
        scheduleSave()
        return url
    }

    func contains(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return index.entry(key) != nil
    }

    /// Base URL (no extension) for a new file of `key` inside the cache.
    func newFileBase(for key: String) -> URL {
        Self.directory.appendingPathComponent(CacheIndex.safeName(key) + "-" + String(UUID().uuidString.prefix(6)))
    }

    // MARK: Updates

    /// Registers a playable file that already lives in the cache directory.
    @discardableResult
    func register(_ file: URL, key: String, quality: String?) -> URL {
        let size = Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let now = Date()
        lock.lock()
        let replaced = index.insert(CacheEntry(key: key, fileName: file.lastPathComponent, size: size,
                                               lastAccess: now, created: now, quality: quality))
        pinLocked(key)
        let evicted = index.evict(toFit: limitBytes, pinned: Set(pins))
        lock.unlock()
        for old in [replaced].compactMap({ $0 }) + evicted {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(old.fileName))
        }
        Self.logEviction(evicted)
        scheduleSave()
        return file
    }

    /// Downloads a plain stream into the cache in the background (边听边缓存).
    func fill(key: String, remoteURL: URL, format: String?, quality: String?) {
        guard isEnabled, remoteURL.scheme?.lowercased().hasPrefix("http") == true else { return }
        lock.lock()
        if index.entry(key) != nil || fills[key] != nil { lock.unlock(); return }
        // At most two fills at once: newer songs win.
        var cancelled: [Task<Void, Never>] = []
        while fillOrder.count >= 2 {
            let oldest = fillOrder.removeFirst()
            if let task = fills.removeValue(forKey: oldest) { cancelled.append(task) }
        }
        let task = Task<Void, Never>.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runFill(key: key, remoteURL: remoteURL, format: format, quality: quality)
        }
        fills[key] = task
        fillOrder.append(key)
        lock.unlock()
        cancelled.forEach { $0.cancel() }
    }

    private func runFill(key: String, remoteURL: URL, format: String?, quality: String?) async {
        defer {
            lock.lock()
            fills[key] = nil
            fillOrder.removeAll { $0 == key }
            lock.unlock()
        }
        do {
            let temp = try await EncryptedAudio.download(remoteURL)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard !Task.isCancelled else { return }
            let output = try await EncryptedAudio.prepare(temp, scheme: nil, key: nil, format: format,
                                                          remoteURL: remoteURL, outputBase: newFileBase(for: key))
            guard !Task.isCancelled else { try? FileManager.default.removeItem(at: output); return }
            register(output, key: key, quality: quality)
        } catch {
            // Best effort: the song keeps streaming either way.
        }
    }

    func remove(_ key: String) {
        lock.lock()
        let entry = index.remove(key)
        lock.unlock()
        if let entry { try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(entry.fileName)) }
        scheduleSave()
    }

    /// 清除缓存: removes every cached song except the ones playing now.
    func clear() {
        lock.lock()
        let keep = Set(pins)
        var removed: [CacheEntry] = []
        for entry in index.lruOrder where !keep.contains(entry.key) {
            index.remove(entry.key)
            removed.append(entry)
        }
        let tasks = Array(fills.values)
        fills.removeAll()
        fillOrder.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
        for entry in removed {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(entry.fileName))
        }
        reconcile()
        saveNow()
    }

    /// Applies a new limit (or the 边听边缓存 switch) right away.
    func enforceLimit() {
        lock.lock()
        let evicted = index.evict(toFit: limitBytes, pinned: Set(pins))
        lock.unlock()
        for entry in evicted {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(entry.fileName))
        }
        Self.logEviction(evicted)
        scheduleSave()
    }

    private static func logEviction(_ evicted: [CacheEntry]) {
        guard !evicted.isEmpty else { return }
        let bytes = evicted.reduce(Int64(0)) { $0 + $1.size }
        AppLog.log(.info, LogCategory.cache, "缓存超过上限，已清理 \(evicted.count) 首（\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))）")
    }

    // MARK: Internals

    /// The last few resolved songs (playing + preloaded) are protected from eviction.
    private func pinLocked(_ key: String) {
        pins.removeAll { $0 == key }
        pins.append(key)
        if pins.count > 3 { pins.removeFirst(pins.count - 3) }
    }

    private func reconcile() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var files: [String: Int64] = [:]
        for url in urls where url.lastPathComponent != "index.json" {
            files[url.lastPathComponent] = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        lock.lock()
        let orphans = index.reconcile(files: files)
        let evicted = index.evict(toFit: limitBytes, pinned: Set(pins))
        lock.unlock()
        for name in orphans { try? fm.removeItem(at: Self.directory.appendingPathComponent(name)) }
        for entry in evicted { try? fm.removeItem(at: Self.directory.appendingPathComponent(entry.fileName)) }
        saveNow()
    }

    private func scheduleSave() {
        lock.lock()
        if saveScheduled { lock.unlock(); return }
        saveScheduled = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.saveNow()
        }
    }

    private func saveNow() {
        lock.lock()
        saveScheduled = false
        let snapshot = index
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: Self.indexFile, options: .atomic)
        }
    }
}
