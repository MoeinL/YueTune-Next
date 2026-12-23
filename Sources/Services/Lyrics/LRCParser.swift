import Foundation

/// Parser for the LRC lyrics format.
///
/// Supported:
/// - Time tags `[mm:ss]`, `[mm:ss.x]`, `[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss:xx]`
///   and `[hh:mm:ss.xx]`; minutes may exceed 59.
/// - Several time tags on one line (`[00:12.00][01:30.00]chorus`).
/// - ID tags (`[ti:]`, `[ar:]`, `[al:]`, `[by:]`, `[length:]`, …) and the
///   `[offset:+/-ms]` tag. A positive offset makes lyrics appear sooner.
/// - Lines that share a timestamp: the first non-empty one is the original,
///   the following ones are joined into `translation`.
/// - Enhanced (A2) word tags `<mm:ss.xx>` become word timing (`LyricLine.words`)
///   and are stripped from the text.
/// - Files without any time tag become unsynced lyrics (one line per row).
enum LRCParser {

    static func parse(_ source: String) -> Lyrics {
        var metadata: [String: String] = [:]
        var offsetMilliseconds: Double = 0
        var timed: [(time: TimeInterval, order: Int, text: String, words: [RawWord])] = []
        var plainLines: [String] = []
        var order = 0

        var text = source
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            var rest = Substring(line)
            var times: [TimeInterval] = []
            var sawTag = false

            // Consume every leading [..] tag.
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let content = rest[rest.index(after: rest.startIndex)..<close]
                if let t = parseTimestamp(content) {
                    times.append(t)
                    sawTag = true
                } else if let (key, value) = parseIDTag(content) {
                    sawTag = true
                    if key == "offset" {
                        offsetMilliseconds = Double(value.replacingOccurrences(of: "+", with: "")) ?? 0
                    } else {
                        metadata[key] = value
                    }
                } else {
                    // Not a tag we understand: treat the rest as text.
                    break
                }
                rest = rest[rest.index(after: close)...]
            }

            let rawBody = String(rest)
            let body = stripWordTags(rawBody).trimmingCharacters(in: .whitespaces)

            if !times.isEmpty {
                for t in times {
                    let words = rawBody.contains("<") ? wordTags(rawBody, lineStart: t) : []
                    timed.append((t, order, body, words))
                    order += 1
                }
            } else if !sawTag {
                plainLines.append(body)
            }
        }

        let offset = offsetMilliseconds / 1000

        guard !timed.isEmpty else {
            let lines = plainLines.enumerated().map { LyricLine(id: $0.offset, time: 0, text: $0.element) }
            return Lyrics(lines: lines, metadata: metadata, offset: offset, isSynced: false)
        }

        // Stable sort by time, keeping file order for equal timestamps.
        timed.sort { lhs, rhs in
            lhs.time == rhs.time ? lhs.order < rhs.order : lhs.time < rhs.time
        }

        var lines: [LyricLine] = []
        var index = 0
        while index < timed.count {
            let groupTime = timed[index].time
            var group: [(text: String, words: [RawWord])] = []
            while index < timed.count, abs(timed[index].time - groupTime) < 0.0005 {
                group.append((timed[index].text, timed[index].words))
                index += 1
            }
            let nonEmpty = group.filter { !$0.text.isEmpty }
            let original = nonEmpty.first?.text ?? ""
            let translation = nonEmpty.count > 1 ? nonEmpty.dropFirst().map(\.text).joined(separator: "\n") : nil
            let time = max(0, groupTime - offset)
            let nextTime = index < timed.count ? timed[index].time : nil
            var words: [LyricWord] = []
            if let raw = nonEmpty.first?.words, !raw.isEmpty {
                for (i, w) in raw.enumerated() {
                    let end = w.end ?? (i + 1 < raw.count ? raw[i + 1].start : (nextTime.map { min($0, w.start + 10) } ?? w.start + 1))
                    words.append(LyricWord(text: w.text, start: max(0, w.start - offset), end: max(0, end - offset)))
                }
            }
            lines.append(LyricLine(id: lines.count, time: time, text: original, translation: translation,
                                   endTime: words.last?.end, words: words))
        }

        return Lyrics(lines: lines, metadata: metadata, offset: offset, isSynced: true)
    }

    // MARK: - Helpers

    struct RawWord: Equatable {
        var text: String
        var start: TimeInterval
        var end: TimeInterval?
    }

    /// Splits a line body with enhanced-LRC tags (`<00:01.20>word <00:01.80>…`)
    /// into timed words. Text before the first tag starts at the line time;
    /// a trailing tag gives the end of the last word.
    static func wordTags(_ body: String, lineStart: TimeInterval) -> [RawWord] {
        var words: [RawWord] = []
        var currentStart: TimeInterval? = lineStart
        var currentText = ""
        var sawTag = false
        var i = body.startIndex
        func flush(until time: TimeInterval?) {
            if let start = currentStart, !currentText.isEmpty {
                words.append(RawWord(text: currentText, start: start, end: time))
            }
            currentText = ""
        }
        while i < body.endIndex {
            if body[i] == "<", let close = body[i...].firstIndex(of: ">"),
               let t = parseTimestamp(body[body.index(after: i)..<close]) {
                flush(until: t)
                currentStart = t
                sawTag = true
                i = body.index(after: close)
                continue
            }
            currentText.append(body[i])
            i = body.index(after: i)
        }
        flush(until: nil)
        guard sawTag else { return [] }
        // Leading whitespace belongs to the previous word.
        var cleaned: [RawWord] = []
        for var w in words {
            if w.text.trimmingCharacters(in: .whitespaces).isEmpty {
                if !cleaned.isEmpty { cleaned[cleaned.count - 1].text += w.text }
                continue
            }
            let leading = w.text.prefix { $0 == " " }
            if !leading.isEmpty, !cleaned.isEmpty {
                cleaned[cleaned.count - 1].text += leading
                w.text.removeFirst(leading.count)
            }
            cleaned.append(w)
        }
        if let first = cleaned.first, first.text.hasPrefix(" ") { cleaned[0].text = String(first.text.drop { $0 == " " }) }
        if let last = cleaned.last { cleaned[cleaned.count - 1].text = String(last.text.reversed().drop { $0 == " " }.reversed()) }
        // Collapse runs of spaces inside words the same way `stripWordTags` does.
        for k in cleaned.indices {
            while cleaned[k].text.contains("  ") { cleaned[k].text = cleaned[k].text.replacingOccurrences(of: "  ", with: " ") }
        }
        return cleaned
    }

    /// Parses `mm:ss`, `mm:ss.xx`, `mm:ss:xx` or `hh:mm:ss.xx` into seconds.
    static func parseTimestamp<S: StringProtocol>(_ raw: S) -> TimeInterval? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard let first = s.first, first.isNumber else { return nil }
        guard s.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ":" || $0 == ".") }) else { return nil }

        var parts = s.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.count <= 3, parts.allSatisfy({ !$0.isEmpty }) else { return nil }

        var fraction: Double = 0
        if parts.count == 3 {
            if parts[1].contains(".") || parts[2].contains(".") {
                // hh:mm:ss.xx
                guard let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]),
                      !parts[0].contains("."), !parts[1].contains(".") else { return nil }
                return h * 3600 + m * 60 + sec
            }
            // mm:ss:xx — last field is a fraction of a second.
            let digits = parts.removeLast()
            guard let value = Double(digits) else { return nil }
            fraction = value / pow(10, Double(digits.count))
        }

        guard parts.count == 2, !parts[0].contains("."),
              let minutes = Double(parts[0]), let seconds = Double(parts[1]) else { return nil }
        return minutes * 60 + seconds + fraction
    }

    /// Parses an ID tag like `ar:Artist` into `("ar", "Artist")`.
    static func parseIDTag<S: StringProtocol>(_ raw: S) -> (String, String)? {
        guard let colon = raw.firstIndex(of: ":") else { return nil }
        let key = raw[raw.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0 == "_" || $0 == "-" }) else { return nil }
        let value = raw[raw.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (key, value)
    }

    /// Removes enhanced-LRC word timing tags like `<00:12.34>`.
    static func stripWordTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var result = ""
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "<", let close = text[i...].firstIndex(of: ">"),
               parseTimestamp(text[text.index(after: i)..<close]) != nil {
                i = text.index(after: close)
                continue
            }
            result.append(text[i])
            i = text.index(after: i)
        }
        // Collapse double spaces left behind by removed tags.
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        return result
    }
}
