import Foundation

/// One timed syllable / word of a word-by-word lyric line. Times are
/// seconds on the song's timeline (document offset already applied).
struct LyricWord: Equatable, Hashable, Sendable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
    /// Reading shown above the word (furigana), when the source has one.
    var ruby: String?

    init(text: String, start: TimeInterval, end: TimeInterval, ruby: String? = nil) {
        self.text = text
        self.start = start
        self.end = max(end, start)
        self.ruby = ruby
    }

    /// Fill progress of this word at `time`, 0…1.
    func progress(at time: TimeInterval) -> Double {
        if time <= start { return 0 }
        if time >= end { return 1 }
        let length = end - start
        return length > 0 ? (time - start) / length : 1
    }
}

/// One displayed lyric line.
///
/// `translation` / `romanization` are shown under the line. `words` is empty
/// for line-synced lyrics. `backgroundWords` / `backgroundText` hold backing
/// vocals (和声, TTML `x-bg`), shown smaller under the main line.
struct LyricLine: Identifiable, Equatable, Hashable, Sendable {
    /// Index in `Lyrics.lines`; stable for a given lyrics document.
    var id: Int
    /// Start time in seconds, with the document `[offset:]` already applied.
    var time: TimeInterval
    var text: String
    var translation: String?
    var romanization: String?
    /// End time when the source gives one (word-timed formats, TTML).
    var endTime: TimeInterval?
    var words: [LyricWord]
    var backgroundText: String?
    var backgroundWords: [LyricWord]
    var backgroundTranslation: String?
    var backgroundRomanization: String?
    /// Sung by a second voice (TTML agent other than the first one): drawn
    /// on the opposite side, like Apple Music duets.
    var isDuet: Bool

    init(id: Int, time: TimeInterval, text: String, translation: String? = nil,
         romanization: String? = nil, endTime: TimeInterval? = nil, words: [LyricWord] = [],
         backgroundText: String? = nil, backgroundWords: [LyricWord] = [],
         backgroundTranslation: String? = nil, backgroundRomanization: String? = nil,
         isDuet: Bool = false) {
        self.id = id
        self.time = time
        self.text = text
        self.translation = translation
        self.romanization = romanization
        self.endTime = endTime
        self.words = words
        self.backgroundText = backgroundText
        self.backgroundWords = backgroundWords
        self.backgroundTranslation = backgroundTranslation
        self.backgroundRomanization = backgroundRomanization
        self.isDuet = isDuet
    }

    var isBlank: Bool {
        text.trimmingCharacters(in: .whitespaces).isEmpty
            && (translation?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }

    var hasWordTiming: Bool { !words.isEmpty }

    /// Last moment anything on this line is sung.
    var effectiveEnd: TimeInterval? {
        let ends = [endTime, words.last?.end, backgroundWords.last?.end].compactMap { $0 }
        return ends.max()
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

    var hasWordTiming: Bool { lines.contains { $0.hasWordTiming } }
    var hasTranslation: Bool { lines.contains { !($0.translation ?? "").isEmpty } }
    var hasRomanization: Bool { lines.contains { !($0.romanization ?? "").isEmpty } }
    var hasRuby: Bool { lines.contains { $0.words.contains { $0.ruby != nil } } }
    var hasDuet: Bool { lines.contains { $0.isDuet } }
    var hasBackgroundVocals: Bool { lines.contains { !$0.backgroundWords.isEmpty || $0.backgroundText != nil } }

    /// Lines with real text (not interlude placeholders).
    var textLineCount: Int { lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.count }

    /// Time of the last timed line (seconds).
    var lastLineTime: TimeInterval { lines.last.map { $0.effectiveEnd ?? $0.time } ?? 0 }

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

    /// Re-numbers ids after lines were sorted, inserted or removed.
    mutating func renumber() {
        for i in lines.indices { lines[i].id = i }
    }
}

// MARK: - Attaching translation / romanization documents

extension Lyrics {

    enum AuxKind { case translation, romanization }

    /// Attaches the lines of a separate timed document (a translation or a
    /// romanization LRC) to the nearest main line. Lines already carrying
    /// that kind keep it unless `replace` is set.
    mutating func attach(_ aux: Lyrics, as kind: AuxKind, tolerance: TimeInterval = 1.0, replace: Bool = false) {
        guard !lines.isEmpty else { return }
        let auxLines = aux.lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !auxLines.isEmpty else { return }

        if !aux.isSynced || !isSynced {
            // Untimed: pair by order when counts line up.
            let mainText = lines.indices.filter { !lines[$0].text.trimmingCharacters(in: .whitespaces).isEmpty }
            guard mainText.count == auxLines.count else { return }
            for (i, index) in mainText.enumerated() { set(auxLines[i].text, at: index, kind: kind, replace: replace) }
            return
        }

        var used = Set<Int>()
        for auxLine in auxLines {
            // Line start times of word-timed lyrics can differ from the LRC
            // translation by a few hundred ms: take the nearest free line.
            guard let nearest = nearestLine(to: auxLine.time, excluding: used), abs(lines[nearest].time - auxLine.time) <= tolerance else { continue }
            let value = auxLine.text
            // A translation that equals the original adds nothing.
            if normalized(value) == normalized(lines[nearest].text) { used.insert(nearest); continue }
            set(value, at: nearest, kind: kind, replace: replace)
            used.insert(nearest)
        }
    }

    private func normalized(_ s: String) -> String {
        s.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    private func nearestLine(to time: TimeInterval, excluding used: Set<Int>) -> Int? {
        var best: Int?
        var bestDistance = Double.infinity
        let anchor = lineIndex(at: time + 0.0001) ?? 0
        let low = max(0, anchor - 4), high = min(lines.count - 1, anchor + 4)
        for i in low...high where !used.contains(i) {
            if lines[i].text.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let d = abs(lines[i].time - time)
            if d < bestDistance { bestDistance = d; best = i }
        }
        return best
    }

    private mutating func set(_ value: String, at index: Int, kind: AuxKind, replace: Bool) {
        switch kind {
        case .translation:
            if replace || (lines[index].translation ?? "").isEmpty { lines[index].translation = value }
        case .romanization:
            if replace || (lines[index].romanization ?? "").isEmpty { lines[index].romanization = value }
        }
    }
}
