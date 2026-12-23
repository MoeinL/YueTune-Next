import Foundation

/// One file in the online audio cache.
struct CacheEntry: Codable, Equatable, Sendable {
    /// Song key (`<sourceID>:<songID>`).
    var key: String
    /// File name inside the cache directory.
    var fileName: String
    var size: Int64
    var lastAccess: Date
    var created: Date
    /// Quality tier the file was fetched at (`exhigh`, `lossless`, …).
    var quality: String?
}

/// Bookkeeping for the size-capped LRU audio cache: which song lives in
/// which file, how large it is and when it was last played.
///
/// Pure value type with no file I/O, so the eviction rules are unit-tested
/// on any platform; `AudioCache` applies its decisions to disk.
struct CacheIndex: Codable, Equatable, Sendable {
    private(set) var entries: [String: CacheEntry] = [:]

    init(entries: [CacheEntry] = []) {
        for entry in entries { self.entries[entry.key] = entry }
    }

    var totalSize: Int64 { entries.values.reduce(0) { $0 + $1.size } }
    var count: Int { entries.count }

    func entry(_ key: String) -> CacheEntry? { entries[key] }

    /// Least recently used first.
    var lruOrder: [CacheEntry] {
        entries.values.sorted {
            if $0.lastAccess != $1.lastAccess { return $0.lastAccess < $1.lastAccess }
            return $0.key < $1.key
        }
    }

    /// Adds (or replaces) an entry. Returns the replaced entry when its file
    /// differs, so the caller can delete the old file.
    @discardableResult
    mutating func insert(_ entry: CacheEntry) -> CacheEntry? {
        let old = entries[entry.key]
        entries[entry.key] = entry
        if let old, old.fileName != entry.fileName { return old }
        return nil
    }

    /// Marks an entry as just used.
    mutating func touch(_ key: String, at date: Date = Date()) {
        entries[key]?.lastAccess = date
    }

    @discardableResult
    mutating func remove(_ key: String) -> CacheEntry? {
        entries.removeValue(forKey: key)
    }

    mutating func removeAll() -> [CacheEntry] {
        let all = Array(entries.values)
        entries.removeAll()
        return all
    }

    /// Removes least-recently-used entries until the total size (plus
    /// `reserving` bytes about to be added) fits in `limit`. Entries in
    /// `pinned` (playing / queued next) are never removed, so the result may
    /// still exceed the limit when the pinned files alone do.
    /// - Returns: the removed entries, oldest first.
    mutating func evict(toFit limit: Int64, reserving: Int64 = 0, pinned: Set<String> = []) -> [CacheEntry] {
        var total = totalSize + max(0, reserving)
        let cap = max(0, limit)
        guard total > cap else { return [] }
        var removed: [CacheEntry] = []
        for entry in lruOrder where !pinned.contains(entry.key) {
            if total <= cap { break }
            entries.removeValue(forKey: entry.key)
            total -= entry.size
            removed.append(entry)
        }
        return removed
    }

    /// Syncs the index with the files really on disk (`name → size`).
    /// Entries whose file is gone are dropped and sizes are corrected.
    /// - Returns: names of files on disk that no entry owns (to delete).
    mutating func reconcile(files: [String: Int64]) -> [String] {
        for (key, entry) in entries {
            if let size = files[entry.fileName] {
                if size != entry.size { entries[key]?.size = size }
            } else {
                entries.removeValue(forKey: key)
            }
        }
        let owned = Set(entries.values.map(\.fileName))
        return files.keys.filter { !owned.contains($0) }.sorted()
    }

    /// File-system safe name for a song key.
    static func safeName(_ key: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var out = String(key.map { allowed.contains($0) ? $0 : "_" })
        if out.count > 120 { out = String(out.prefix(120)) }
        // Keep different keys apart after the substitution.
        var h: UInt64 = 0xCBF29CE484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001B3 }
        return out + "-" + String(h & 0xFFFFFFFF, radix: 16)
    }
}

/// Cache size choices offered in 存储空间 (megabytes).
enum CacheLimits {
    static let choices: [Int] = [256, 512, 1024, 2048, 5120, 10240]
    static let defaultMB = 1024

    static func title(_ mb: Int) -> String {
        mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }
}
