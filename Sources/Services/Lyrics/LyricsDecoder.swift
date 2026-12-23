import Foundation

/// Turns lyric payloads (plugin `Lyrics` objects, files, AMLL TTML) into the
/// player's `Lyrics` with word timing, translation and romanization.
enum LyricsDecoder {

    static let instrumentalText = "纯音乐，请欣赏"

    /// Any lyric text: TTML, a word-timed format (YRC/QRC/KRC/lrcx) or LRC.
    static func decode(text: String, formatHint: String? = nil) -> Lyrics {
        var source = text
        if source.hasPrefix("\u{FEFF}") { source.removeFirst() }
        if formatHint?.lowercased() == "ttml" || TTMLParser.looksLikeTTML(source) {
            let parsed = TTMLParser.parse(source)
            if !parsed.isEmpty { return parsed }
        }
        if let hint = formatHint, let format = WordLyricsParser.Format(name: hint) {
            let parsed = WordLyricsParser.parse(source, format: format)
            if !parsed.isEmpty { return parsed }
        }
        if let format = WordLyricsParser.detect(source) {
            let parsed = WordLyricsParser.parse(source, format: format)
            if !parsed.isEmpty { return parsed }
        }
        return LRCParser.parse(source)
    }

    /// A plugin `Lyrics` object (`coda.d.ts`):
    /// `{ instrumental?, lrc?, main?: { format, text, encrypted? }, translation?, romanization? }`.
    /// Also accepts the non-standard top-level `yrc` / `ttml` fields some plugins return.
    static func decode(plugin value: JSONValue) -> Lyrics {
        if value["instrumental"]?.boolValue == true {
            return Lyrics(lines: [LyricLine(id: 0, time: 0, text: instrumentalText)], metadata: ["instrumental": "1"], offset: 0, isSynced: false)
        }

        var word: Lyrics?
        if let main = value["main"], let text = main["text"]?.nonEmptyString {
            let format = (main["format"]?.stringValue ?? "").lowercased()
            var plain: String? = text
            if main["encrypted"]?.boolValue == true {
                switch format {
                case "qrc": plain = try? LyricDecryption.decryptQRC(hex: text)
                case "krc": plain = try? LyricDecryption.decryptKRC(base64: text)
                default: break
                }
            }
            if let plain, !plain.isEmpty {
                let parsed = decode(text: plain, formatHint: format.isEmpty ? nil : format)
                if !parsed.isEmpty { word = parsed }
            }
        }
        if word == nil, let ttml = value["ttml"]?.nonEmptyString {
            let parsed = TTMLParser.parse(ttml)
            if !parsed.isEmpty { word = parsed }
        }
        if word == nil, let yrc = value["yrc"]?.nonEmptyString {
            let parsed = WordLyricsParser.parse(yrc, format: WordLyricsParser.detect(yrc) ?? .yrc)
            if !parsed.isEmpty { word = parsed }
        }

        var line: Lyrics?
        if let lrc = value["lrc"]?.nonEmptyString {
            let parsed = decode(text: lrc)
            if !parsed.isEmpty { line = parsed }
        }

        // Word timing wins; a line-level LRC fills in when the word-timed
        // version is missing or clearly broken (far fewer lines).
        var result: Lyrics
        if let word, word.hasWordTiming || line == nil {
            result = word
            if let line, line.textLineCount >= 4, word.textLineCount * 2 < line.textLineCount { result = line }
            // LRC lines of the same song often carry translations on shared timestamps.
            if let line, line.hasTranslation, !result.hasTranslation {
                result.attach(Lyrics(lines: line.lines.compactMap { l in l.translation.map { LyricLine(id: l.id, time: l.time, text: $0) } },
                                     metadata: [:], offset: 0, isSynced: line.isSynced), as: .translation)
            }
        } else if let line {
            result = line
        } else {
            return .empty
        }

        if let translation = value["translation"]?.nonEmptyString {
            result.attach(decode(text: translation), as: .translation, replace: true)
        }
        if let romanization = value["romanization"]?.nonEmptyString {
            result.attach(decode(text: romanization), as: .romanization, replace: true)
        }
        if result.metadata["instrumental"] == nil, isInstrumentalPlaceholder(result) {
            result.metadata["instrumental"] = "1"
        }
        return result
    }

    /// "纯音乐，请欣赏" style one-liners.
    static func isInstrumentalPlaceholder(_ lyrics: Lyrics) -> Bool {
        guard lyrics.textLineCount <= 2 else { return false }
        return lyrics.lines.contains { $0.text.contains("纯音乐") || $0.text.lowercased().contains("instrumental") }
    }
}
