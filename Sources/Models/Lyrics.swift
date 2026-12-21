import Foundation

/// One displayed lyric line. `translation` holds any extra lines that share
/// the same timestamp in the LRC file (commonly a translation).
struct LyricLine: Identifiable, Equatable, Hashable, Sendable {
    /// Index in `Lyrics.lines`; stable for a given lyrics document.
    var id: Int
    /// Start time in seconds, with the document `[offset:]` already applied.
    var time: TimeInterval
    var text: String
    var translation: String?

    init(id: Int, time: TimeInterval, text: String, translation: String? = nil) {
        self.id = id
        self.time = time
        self.text = text
        self.translation = translation
    }

    var isBlank: Bool {
        text.trimmingCharacters(in: .whitespaces).isEmpty
            && (translation?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }
}

/// A parsed lyrics document.
struct Lyrics: Equatable, Sendable {
    var lines: [LyricLine]
    /// ID tags such as `ti`, `ar`, `al`, `by`, `length` (keys lowercased).
    var metadata: [String: String]
    /// Value of the `[offset:]` tag in seconds (already applied to `lines`).
    var offset: TimeInterval
    /// `false` when the source had no timestamps (plain-text lyrics).
    var isSynced: Bool

    static let empty = Lyrics(lines: [], metadata: [:], offset: 0, isSynced: false)

    var isEmpty: Bool { lines.isEmpty }

    /// Index of the line that should be highlighted at `time`, i.e. the last
    /// line whose start time is `<= time`. `nil` before the first line or for
    /// unsynced lyrics.
    func lineIndex(at time: TimeInterval) -> Int? {
        guard isSynced, !lines.isEmpty, time >= lines[0].time else { return nil }
        var low = 0
        var high = lines.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lines[mid].time <= time {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low
    }
}
