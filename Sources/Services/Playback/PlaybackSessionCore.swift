import Foundation

/// Pure rules for keeping the last queue across launches (the mini player
/// shows the last song, paused, like the original).
enum PlaybackSessionRules {
    /// Most entries kept around the current one.
    static let maxEntries = 500

    /// Keeps at most `limit` items around `current` (a few before, the rest after),
    /// returning the trimmed list and the current index inside it.
    static func trim<T>(_ items: [T], current: Int, limit: Int = maxEntries) -> (items: [T], current: Int) {
        guard !items.isEmpty else { return ([], 0) }
        let current = min(max(current, 0), items.count - 1)
        let limit = max(1, limit)
        guard items.count > limit else { return (items, current) }
        let before = min(current, limit / 10)
        var start = current - before
        var end = start + limit
        if end > items.count {
            end = items.count
            start = max(0, end - limit)
        }
        return (Array(items[start..<end]), current - start)
    }

    /// Position to resume at: near the end (or unknown length) starts over.
    static func resumePosition(saved: TimeInterval, duration: TimeInterval) -> TimeInterval {
        guard saved.isFinite, saved > 3 else { return 0 }
        if duration > 0, saved > duration - 5 { return 0 }
        return saved
    }
}
