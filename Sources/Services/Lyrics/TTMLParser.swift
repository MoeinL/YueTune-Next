import Foundation

/// Parser for Apple Music / AMLL TTML lyrics (AMLL TTML DB, `.ttml` files).
///
/// Supported:
/// - `<p begin end>` lines with timed `<span begin end>` words (word-by-word)
///   or plain text (line-synced, `itunes:timing="Line"`).
/// - Background vocals `<span ttm:role="x-bg">` (和声) with their own words,
///   translation and romanization.
/// - Inline `<span ttm:role="x-translation">` / `x-roman` per line, and
///   Apple's `<iTunesMetadata><translations>/<transliterations>` keyed by
///   `itunes:key`.
/// - Duets: lines whose `ttm:agent` is not the first (main) agent are
///   flagged `isDuet`.
/// - TTML2 ruby (`tts:ruby="container"|"base"|"text"`) as word ruby.
/// - Clock times `h:mm:ss.fff`, `mm:ss.fff`, `ss.fff`, and offsets `1.5s`, `1500ms`.
enum TTMLParser {

    static func looksLikeTTML(_ text: String) -> Bool {
        text.contains("<tt") && (text.contains("<p") || text.contains("<body"))
    }

    static func parse(_ text: String) -> Lyrics {
        guard let root = XMLLite.parse(text), let tt = root.first("tt") ?? root.elements.first else { return .empty }

        var metadata: [String: String] = [:]
        for meta in tt.descendants("meta") {
            if let key = meta.attribute("key"), let value = meta.attribute("value"), !value.isEmpty {
                if key == "musicName" { metadata["ti"] = value }
                else if key == "artists" { metadata["ar"] = metadata["ar"].map { $0 + " / " + value } ?? value }
                else if key == "album" { metadata["al"] = value }
                else { metadata[key] = value }
            }
        }
        if let author = tt.descendants("meta").first(where: { $0.attribute("key") == "ttmlAuthorGithubLogin" })?.attribute("value") {
            metadata["by"] = author
        }

        // Agents: the first declared person (or `v1`) is the main voice.
        let agents = tt.descendants("agent").compactMap { $0.attribute("id") }
        let mainAgent = tt.descendants("agent").first(where: { $0.attribute("type") == "person" })?.attribute("id")
            ?? agents.first ?? "v1"

        // Apple's head translations / transliterations keyed by line key.
        var headTranslations: [String: String] = [:]
        var headRomanizations: [String: String] = [:]
        for translation in tt.descendants("translation") {
            for t in translation.descendants("text") {
                if let key = t.attribute("for") { headTranslations[key] = clean(t.textContent) }
            }
        }
        for transliteration in tt.descendants("transliteration") {
            for t in transliteration.descendants("text") {
                if let key = t.attribute("for") { headRomanizations[key] = clean(t.textContent) }
            }
        }

        guard let body = tt.first("body") else { return .empty }
        var lines: [LyricLine] = []
        var anyTimed = false
        for p in body.descendants("p") {
            var content = Content()
            collect(p, into: &content, inheritedStart: time(p.attribute("begin")))
            WordLyricsParser.mergeSpaces(&content.words)
            WordLyricsParser.mergeSpaces(&content.bg.words)

            let begin = time(p.attribute("begin")) ?? content.words.first?.start
            let end = time(p.attribute("end")) ?? content.words.last?.end
            if begin != nil { anyTimed = true }

            let lineText = content.words.isEmpty ? clean(content.plain) : content.words.map(\.text).joined()
            let key = p.attribute("key")
            var line = LyricLine(id: 0, time: begin ?? 0, text: lineText.trimmingCharacters(in: .whitespaces))
            line.endTime = end
            line.words = content.words
            line.translation = nonEmpty(content.translation) ?? key.flatMap { headTranslations[$0] }.flatMap(nonEmpty)
            line.romanization = nonEmpty(content.romanization) ?? key.flatMap { headRomanizations[$0] }.flatMap(nonEmpty)
            if !content.bg.words.isEmpty || !content.bg.plain.trimmingCharacters(in: .whitespaces).isEmpty {
                line.backgroundWords = content.bg.words
                let bgText = content.bg.words.isEmpty ? clean(content.bg.plain) : content.bg.words.map(\.text).joined()
                line.backgroundText = nonEmpty(bgText)
                line.backgroundTranslation = nonEmpty(content.bg.translation)
                line.backgroundRomanization = nonEmpty(content.bg.romanization)
            }
            if let agent = p.attribute("agent"), agent != mainAgent { line.isDuet = true }
            if line.text.isEmpty && line.backgroundText == nil { continue }
            lines.append(line)
        }
        lines.sort { $0.time < $1.time }
        var lyrics = Lyrics(lines: lines, metadata: metadata, offset: 0, isSynced: anyTimed && !lines.isEmpty)
        lyrics.renumber()
        return lyrics
    }

    // MARK: - Content of one <p>

    private final class Box { var content = Content() }

    private struct Content {
        var words: [LyricWord] = []
        var plain = ""
        var translation = ""
        var romanization = ""
        var bgBox: Box?
        var bg: Content {
            get { bgBox?.content ?? Content() }
            set { if bgBox == nil { bgBox = Box() }; bgBox!.content = newValue }
        }
    }

    private static func collect(_ element: XMLLite.Element, into content: inout Content, inheritedStart: TimeInterval?) {
        for node in element.children {
            switch node {
            case .text(let raw):
                let text = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
                content.plain += text
                // Whitespace/text between timed spans joins the previous word.
                if !content.words.isEmpty {
                    if text.trimmingCharacters(in: .whitespaces).isEmpty {
                        if !content.words[content.words.count - 1].text.hasSuffix(" ") { content.words[content.words.count - 1].text += " " }
                    } else {
                        content.words[content.words.count - 1].text += text
                    }
                }
            case .element(let child):
                guard child.localName == "span" else {
                    if child.localName == "br" { content.plain += " " }
                    continue
                }
                switch child.attribute("role") {
                case "x-translation":
                    content.translation += child.textContent
                    continue
                case "x-roman", "x-romanization", "x-transliteration":
                    content.romanization += child.textContent
                    continue
                case "x-bg":
                    var bg = content.bg
                    collect(child, into: &bg, inheritedStart: time(child.attribute("begin")))
                    content.bg = bg
                    continue
                default:
                    break
                }
                if child.attribute("ruby") == "container" {
                    let base = child.elements.first { $0.attribute("ruby") == "base" }
                    let rubyText = child.elements.first { $0.attribute("ruby") == "text" }?.textContent
                    let text = base?.textContent ?? child.textContent
                    let start = time(child.attribute("begin")) ?? time(base?.attribute("begin"))
                    let end = time(child.attribute("end")) ?? time(base?.attribute("end"))
                    content.plain += text
                    if let start {
                        content.words.append(LyricWord(text: text, start: start, end: end ?? start, ruby: rubyText.flatMap(nonEmpty)))
                    }
                    continue
                }
                let start = time(child.attribute("begin"))
                let end = time(child.attribute("end"))
                let timedChildren = child.elements.contains { $0.localName == "span" && $0.attribute("begin") != nil }
                if timedChildren {
                    collect(child, into: &content, inheritedStart: start)
                } else if let start {
                    let text = child.textContent.replacingOccurrences(of: "\n", with: " ")
                    content.plain += text
                    guard !text.isEmpty else { continue }
                    content.words.append(LyricWord(text: text, start: start, end: end ?? start))
                } else {
                    let text = child.textContent
                    content.plain += text
                    if !content.words.isEmpty { content.words[content.words.count - 1].text += text }
                }
            }
        }
    }

    private static func clean(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        while t.contains("  ") { t = t.replacingOccurrences(of: "  ", with: " ") }
        return t.trimmingCharacters(in: .whitespaces)
    }

    private static func nonEmpty(_ s: String) -> String? {
        let t = clean(s)
        return t.isEmpty ? nil : t
    }

    // MARK: - Times

    /// `h:mm:ss.fff`, `mm:ss.fff`, `ss.fff`, `1.5s`, `1500ms`, `0.5m`, `1h`.
    static func time(_ raw: String?) -> TimeInterval? {
        guard var s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasSuffix("ms") { return Double(s.dropLast(2)).map { $0 / 1000 } }
        if s.hasSuffix("s") { return Double(s.dropLast()) }
        if s.hasSuffix("m") { return Double(s.dropLast()).map { $0 * 60 } }
        if s.hasSuffix("h") { return Double(s.dropLast()).map { $0 * 3600 } }
        s = s.replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        let v = parts.map { $0! }
        switch v.count {
        case 1: return v[0]
        case 2: return v[0] * 60 + v[1]
        case 3: return v[0] * 3600 + v[1] * 60 + v[2]
        default: return v[0] * 3600 + v[1] * 60 + v[2] // frames ignored
        }
    }
}
