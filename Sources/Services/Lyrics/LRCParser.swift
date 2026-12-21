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
/// - Enhanced (A2) word tags `<mm:ss.xx>` are stripped from the text.
/// - Files without any time tag become unsynced lyrics (one line per row).
enum LRCParser {

    static func parse(_ source: String) -> Lyrics {
        var metadata: [String: String] = [:]
        var offsetMilliseconds: Double = 0
        var timed: [(time: TimeInterval, order: Int, text: String)] = []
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

            let body = stripWordTags(String(rest)).trimmingCharacters(in: .whitespaces)

            if !times.isEmpty {
                for t in times {
                    timed.append((t, order, body))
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
            var texts: [String] = []
            while index < timed.count, abs(timed[index].time - groupTime) < 0.0005 {
                texts.append(timed[index].text)
                index += 1
            }
            let nonEmpty = texts.filter { !$0.isEmpty }
            let original = nonEmpty.first ?? ""
            let translation = nonEmpty.count > 1 ? nonEmpty.dropFirst().joined(separator: "\n") : nil
            let time = max(0, groupTime - offset)
            lines.append(LyricLine(id: lines.count, time: time, text: original, translation: translation))
        }

        return Lyrics(lines: lines, metadata: metadata, offset: offset, isSynced: true)
    }

    // MARK: - Helpers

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
