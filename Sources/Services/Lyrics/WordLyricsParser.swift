import Foundation

/// Parsers for word-by-word ("逐字") lyric formats returned by plugins:
///
/// - NetEase YRC: `[lineStart,lineDur](wordStart,wordDur,0)字…` — absolute ms,
///   timing before each word. JSON credit lines (`{"t":…}`) are skipped.
/// - QQ QRC: `[lineStart,lineDur]字(wordStart,wordDur)…` — absolute ms, timing
///   after each word; may be wrapped in `<Lyric_1 LyricContent="…"/>` XML.
/// - Kugou KRC and 汽水 (Qishui) word lyrics: `[lineStart,lineDur]<offset,dur,0>字…`
///   — word offsets relative to the line start. KRC's `[language:…]` tag
///   (base64 JSON) carries per-line translation and per-word romanization.
/// - Kuwo / Bodian `lrcx`: `[mm:ss.xx]<a,b>字…` with `[kuwo:NNN]` factors.
///
/// All of them return `Lyrics` with `LyricLine.words` filled in.
enum WordLyricsParser {

    enum Format: String, CaseIterable, Sendable {
        case yrc, qrc, krc, lrcx

        init?(name: String) {
            switch name.lowercased() {
            case "yrc", "netease", "ncm": self = .yrc
            case "qrc", "qq": self = .qrc
            case "krc", "kugou", "qishui", "qs": self = .krc
            case "lrcx", "kuwo", "bodian": self = .lrcx
            default: return nil
            }
        }
    }

    static func parse(_ text: String, format: Format) -> Lyrics {
        var source = text
        if source.hasPrefix("\u{FEFF}") { source.removeFirst() }
        switch format {
        case .yrc: return parseBracketLines(source, style: .timingBeforeWord)
        case .krc: return parseBracketLines(source, style: .timingBeforeWord)
        case .qrc: return parseBracketLines(unwrapQRC(source), style: .timingAfterWord)
        case .lrcx: return parseLRCX(source)
        }
    }

    /// Guesses the format of an unlabeled word-timed text.
    static func detect(_ text: String) -> Format? {
        if text.contains("LyricContent=") { return .qrc }
        if text.contains("[kuwo:") { return .lrcx }
        for raw in text.split(whereSeparator: \.isNewline).prefix(60) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let head = line[line.index(after: line.startIndex)..<close]
            guard head.split(separator: ",").count == 2, head.allSatisfy({ $0.isNumber || $0 == "," }) else { continue }
            let body = line[line.index(after: close)...]
            if body.hasPrefix("(") { return .yrc }
            if body.hasPrefix("<") { return .krc }
            if body.contains("(") { return .qrc }
        }
        return nil
    }

    // MARK: - [start,dur] line formats

    enum Style { case timingBeforeWord, timingAfterWord }

    private struct Marker {
        var range: Range<String.Index>
        var a: Int
        var b: Int
    }

    static func parseBracketLines(_ text: String, style: Style) -> Lyrics {
        var lines: [LyricLine] = []
        var metadata: [String: String] = [:]
        var language: String?
        var offsetMs = 0.0

        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("{") { continue } // YRC JSON credit lines
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { continue }
            let head = String(line[line.index(after: line.startIndex)..<close])
            let parts = head.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count >= 2, let lineStart = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let lineDur = Int(parts[1].trimmingCharacters(in: .whitespaces)) else {
                if let (key, value) = LRCParser.parseIDTag(head) {
                    if key == "language" { language = value }
                    else if key == "offset" { offsetMs = Double(value.replacingOccurrences(of: "+", with: "")) ?? 0 }
                    else { metadata[key] = value }
                }
                continue
            }
            let body = String(line[line.index(after: close)...])
            let raws = words(in: body, style: style)
            let lineStartS = Double(lineStart) / 1000
            let lineEndS = Double(lineStart + lineDur) / 1000

            // Word offsets are absolute in YRC/QRC and relative in KRC/汽水;
            // decide per line so mislabeled input still lines up.
            let relative: Bool = {
                guard let first = raws.first else { return false }
                if lineStart < 400 { return false }
                return first.a + 50 < lineStart
            }()
            var lineWords: [LyricWord] = raws.map { w in
                let start = Double(relative ? lineStart + w.a : w.a) / 1000
                return LyricWord(text: w.text, start: start, end: start + Double(w.b) / 1000)
            }
            mergeSpaces(&lineWords)
            let textValue = lineWords.isEmpty ? LRCParser.stripWordTags(body).trimmingCharacters(in: .whitespaces)
                                              : lineWords.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            lines.append(LyricLine(id: 0, time: lineStartS, text: textValue,
                                   endTime: max(lineEndS, lineWords.last?.end ?? lineEndS), words: lineWords))
        }

        let offset = offsetMs / 1000
        if offset != 0 {
            for i in lines.indices { shift(&lines[i], by: -offset) }
        }
        lines.sort { $0.time < $1.time }
        var lyrics = Lyrics(lines: lines, metadata: metadata, offset: offset, isSynced: !lines.isEmpty)
        lyrics.renumber()
        if let language { applyKRCLanguage(language, to: &lyrics) }
        return lyrics
    }

    private struct RawWord { var text: String; var a: Int; var b: Int }

    private static let markerBefore = try! NSRegularExpression(pattern: "[(<](-?\\d+),(-?\\d+)(?:,-?\\d+)?[)>]")
    private static let markerAfter = try! NSRegularExpression(pattern: "\\((\\d+),(\\d+)\\)")

    private static func markers(in body: String, regex: NSRegularExpression) -> [Marker] {
        let ns = body as NSString
        return regex.matches(in: body, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let r = Range(m.range, in: body),
                  let a = Int(ns.substring(with: m.range(at: 1))),
                  let b = Int(ns.substring(with: m.range(at: 2))) else { return nil }
            return Marker(range: r, a: a, b: b)
        }
    }

    private static func words(in body: String, style: Style) -> [RawWord] {
        switch style {
        case .timingBeforeWord:
            let ms = markers(in: body, regex: markerBefore)
            var out: [RawWord] = []
            for (i, m) in ms.enumerated() {
                let end = i + 1 < ms.count ? ms[i + 1].range.lowerBound : body.endIndex
                let text = String(body[m.range.upperBound..<end])
                if text.isEmpty { continue }
                out.append(RawWord(text: text, a: m.a, b: m.b))
            }
            return out
        case .timingAfterWord:
            let ms = markers(in: body, regex: markerAfter)
            var out: [RawWord] = []
            var cursor = body.startIndex
            for m in ms {
                let text = String(body[cursor..<m.range.lowerBound])
                cursor = m.range.upperBound
                if text.isEmpty { continue }
                out.append(RawWord(text: text, a: m.a, b: m.b))
            }
            return out
        }
    }

    /// Moves whitespace-only words onto the previous word so spaces don't
    /// become separately timed cells.
    static func mergeSpaces(_ words: inout [LyricWord]) {
        var merged: [LyricWord] = []
        for w in words {
            if w.text.trimmingCharacters(in: .whitespaces).isEmpty {
                if !merged.isEmpty { merged[merged.count - 1].text += w.text }
                continue
            }
            merged.append(w)
        }
        if let first = merged.first {
            let trimmed = String(first.text.drop { $0 == " " })
            if trimmed.isEmpty { merged.removeFirst() } else { merged[0].text = trimmed }
        }
        if let last = merged.last {
            merged[merged.count - 1].text = String(last.text.reversed().drop { $0 == " " }.reversed())
        }
        words = merged
    }

    static func shift(_ line: inout LyricLine, by delta: TimeInterval) {
        line.time = max(0, line.time + delta)
        line.endTime = line.endTime.map { max(0, $0 + delta) }
        for i in line.words.indices {
            line.words[i].start = max(0, line.words[i].start + delta)
            line.words[i].end = max(0, line.words[i].end + delta)
        }
        for i in line.backgroundWords.indices {
            line.backgroundWords[i].start = max(0, line.backgroundWords[i].start + delta)
            line.backgroundWords[i].end = max(0, line.backgroundWords[i].end + delta)
        }
    }

    // MARK: - QRC wrapper

    static func unwrapQRC(_ text: String) -> String {
        guard let attr = text.range(of: "LyricContent=\"") else { return text }
        let rest = text[attr.upperBound...]
        var content = String(rest)
        if let end = rest.range(of: "\"/>") ?? rest.range(of: "\" />") ?? rest.range(of: "\">") {
            content = String(rest[..<end.lowerBound])
        }
        return XMLLite.unescape(content)
    }

    // MARK: - KRC [language:] tag

    /// Kugou's `[language:<base64 JSON>]`: `content[]` entries with `type`
    /// 0 = translation (one string per line), 1 = romanization (one string
    /// per word). Only lines with words count.
    static func applyKRCLanguage(_ base64: String, to lyrics: inout Lyrics) {
        guard let data = Data(base64Encoded: base64.trimmingCharacters(in: .whitespaces), options: .ignoreUnknownCharacters),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = root["content"] as? [[String: Any]] else { return }
        let indices = lyrics.lines.indices.filter { !lyrics.lines[$0].text.isEmpty }
        for entry in content {
            let type = (entry["type"] as? Int) ?? (entry["type"] as? NSNumber)?.intValue ?? -1
            guard let rows = entry["lyricContent"] as? [[Any]] else { continue }
            for (row, index) in zip(rows, indices) {
                let parts = row.compactMap { $0 as? String }
                let joined: String
                if type == 1 {
                    joined = parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                } else {
                    joined = parts.joined().trimmingCharacters(in: .whitespaces)
                }
                guard !joined.isEmpty else { continue }
                if type == 0 { lyrics.lines[index].translation = joined }
                else if type == 1 { lyrics.lines[index].romanization = joined }
            }
        }
    }

    // MARK: - lrcx

    static func parseLRCX(_ text: String) -> Lyrics {
        let factors = LyricDecryption.lrcxFactors(text)
        let marker = try! NSRegularExpression(pattern: "<(-?\\d+),(-?\\d+)>")
        // Line timing and text come from the LRC parser after removing the
        // word markers; words are filled in per line afterwards.
        var timedBodies: [(TimeInterval, String)] = []
        for raw in text.components(separatedBy: .newlines) {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
            var times: [TimeInterval] = []
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                guard let t = LRCParser.parseTimestamp(rest[rest.index(after: rest.startIndex)..<close]) else { break }
                times.append(t)
                rest = rest[rest.index(after: close)...]
            }
            for t in times { timedBodies.append((t, String(rest))) }
        }
        let stripped = text.components(separatedBy: .newlines).map { line in
            marker.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "")
        }.joined(separator: "\n")
        var lyrics = LRCParser.parse(stripped)
        guard let factors, lyrics.isSynced else { return lyrics }

        var used = Set<Int>()
        for (time, body) in timedBodies {
            let ns = body as NSString
            let matches = marker.matches(in: body, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            var words: [LyricWord] = []
            for (i, m) in matches.enumerated() {
                guard let a = Int(ns.substring(with: m.range(at: 1))), let b = Int(ns.substring(with: m.range(at: 2))) else { continue }
                let textStart = m.range.location + m.range.length
                let textEnd = i + 1 < matches.count ? matches[i + 1].range.location : ns.length
                let word = ns.substring(with: NSRange(location: textStart, length: textEnd - textStart))
                guard !word.isEmpty else { continue }
                let timing = LyricDecryption.lrcxTiming(a: a, b: b, factors: factors)
                let start = time + Double(timing.start) / 1000
                words.append(LyricWord(text: word, start: start, end: start + Double(timing.duration) / 1000))
            }
            mergeSpaces(&words)
            let target = time - lyrics.offset
            guard let index = lyrics.lines.firstIndex(where: { abs($0.time - max(0, target)) < 0.0005 && !used.contains($0.id) }),
                  !words.isEmpty else { continue }
            used.insert(index)
            for k in words.indices { words[k].start -= lyrics.offset; words[k].end -= lyrics.offset }
            lyrics.lines[index].words = words
            lyrics.lines[index].endTime = words.last?.end
        }
        return lyrics
    }
}
