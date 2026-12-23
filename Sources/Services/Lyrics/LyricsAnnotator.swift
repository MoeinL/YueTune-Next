import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// A run of lyric text with an optional reading shown above it (furigana).
struct RubySegment: Equatable, Sendable {
    var text: String
    var ruby: String?
}

/// Japanese furigana and romanization / pinyin for lyrics that don't carry
/// them. Uses `CFStringTokenizer` (Japanese readings) and
/// `CFStringTransform` on Apple platforms; elsewhere it returns no
/// annotations.
enum LyricsAnnotator {

    // MARK: Script checks

    static func isKana(_ u: Unicode.Scalar) -> Bool {
        (0x3040...0x309F).contains(u.value) || (0x30A0...0x30FF).contains(u.value) || (0x31F0...0x31FF).contains(u.value)
    }

    static func isKanji(_ u: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value)
            || (0xF900...0xFAFF).contains(u.value) || u.value == 0x3005 // 々
    }

    static func containsKana(_ s: String) -> Bool { s.unicodeScalars.contains(where: isKana) }
    static func containsKanji(_ s: String) -> Bool { s.unicodeScalars.contains(where: isKanji) }

    /// Japanese when a fair share of the lines have kana (Chinese lyrics
    /// have none), or the source says so.
    static func isJapanese(_ lyrics: Lyrics) -> Bool {
        if let lang = lyrics.metadata["language"]?.lowercased() ?? lyrics.metadata["lang"]?.lowercased() {
            if lang.hasPrefix("ja") { return true }
        }
        let lines = lyrics.lines.map(\.text).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return false }
        let kana = lines.filter(containsKana).count
        return kana >= max(1, lines.count / 5)
    }

    static func katakanaToHiragana(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if (0x30A1...0x30F6).contains(u.value), let h = Unicode.Scalar(u.value - 0x60) { out.append(h) } else { out.append(u) }
        }
        return String(out)
    }

    // MARK: Furigana

    /// Splits `text` into runs, giving kanji runs their hiragana reading.
    static func rubySegments(_ text: String) -> [RubySegment] {
        guard containsKanji(text) else { return [RubySegment(text: text, ruby: nil)] }
        #if canImport(Darwin)
        let ns = text as NSString
        let locale = Locale(identifier: "ja_JP") as CFLocale
        guard let tokenizer = CFStringTokenizerCreate(kCFAllocatorDefault, text as CFString,
                                                      CFRange(location: 0, length: ns.length),
                                                      kCFStringTokenizerUnitWordBoundary, locale) else {
            return [RubySegment(text: text, ruby: nil)]
        }
        var segments: [RubySegment] = []
        var cursor = 0
        while true {
            let type = CFStringTokenizerAdvanceToNextToken(tokenizer)
            if type.isEmpty { break }
            let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard r.location != kCFNotFound, r.length > 0 else { break }
            if r.location > cursor {
                segments.append(RubySegment(text: ns.substring(with: NSRange(location: cursor, length: r.location - cursor)), ruby: nil))
            }
            let surface = ns.substring(with: NSRange(location: r.location, length: r.length))
            if containsKanji(surface),
               let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               let reading = hiragana(fromLatin: latin) {
                segments += splitOkurigana(surface: surface, reading: reading)
            } else {
                segments.append(RubySegment(text: surface, ruby: nil))
            }
            cursor = r.location + r.length
        }
        if cursor < ns.length {
            segments.append(RubySegment(text: ns.substring(from: cursor), ruby: nil))
        }
        return merged(segments)
        #else
        return [RubySegment(text: text, ruby: nil)]
        #endif
    }

    #if canImport(Darwin)
    private static func hiragana(fromLatin latin: String) -> String? {
        let m = NSMutableString(string: latin)
        guard CFStringTransform(m as CFMutableString, nil, kCFStringTransformLatinHiragana, false) else { return nil }
        let result = (m as String).replacingOccurrences(of: " ", with: "")
        // Leftover latin letters mean the transcription failed.
        guard !result.isEmpty, !result.unicodeScalars.contains(where: { $0.isASCII && CharacterSet.letters.contains($0) }) else { return nil }
        return result
    }
    #endif

    /// `食べる` + `たべる` → `[食(た)][べる]`; kana shared by the surface and
    /// the reading stays without ruby.
    static func splitOkurigana(surface: String, reading: String) -> [RubySegment] {
        let s = Array(surface), r = Array(reading)
        let sh = Array(katakanaToHiragana(surface))
        var prefix = 0
        while prefix < s.count, prefix < r.count, sh[prefix] == r[prefix], !isKanjiChar(s[prefix]) { prefix += 1 }
        var suffix = 0
        while suffix < s.count - prefix, suffix < r.count - prefix,
              sh[s.count - 1 - suffix] == r[r.count - 1 - suffix], !isKanjiChar(s[s.count - 1 - suffix]) { suffix += 1 }
        let midS = String(s[prefix..<(s.count - suffix)])
        let midR = String(r[prefix..<(r.count - suffix)])
        var out: [RubySegment] = []
        if prefix > 0 { out.append(RubySegment(text: String(s[0..<prefix]), ruby: nil)) }
        if !midS.isEmpty {
            if midR.isEmpty || katakanaToHiragana(midS) == midR {
                out.append(RubySegment(text: midS, ruby: nil))
            } else {
                out += splitInnerKana(surface: midS, reading: midR)
            }
        }
        if suffix > 0 { out.append(RubySegment(text: String(s[(s.count - suffix)...]), ruby: nil)) }
        return out
    }

    /// `取り扱` + `とりあつか` → `[取(と)][り][扱(あつか)]`.
    private static func splitInnerKana(surface: String, reading: String) -> [RubySegment] {
        let s = Array(surface)
        guard let kanaStart = s.firstIndex(where: { !isKanjiChar($0) }), kanaStart > 0 else {
            return [RubySegment(text: surface, ruby: reading)]
        }
        var kanaEnd = kanaStart
        while kanaEnd < s.count, !isKanjiChar(s[kanaEnd]) { kanaEnd += 1 }
        guard kanaEnd < s.count else { return [RubySegment(text: surface, ruby: reading)] }
        let kana = katakanaToHiragana(String(s[kanaStart..<kanaEnd]))
        let r = reading
        // The kana must sit after at least one reading character.
        guard let found = r.range(of: kana, range: r.index(after: r.startIndex)..<r.endIndex) else {
            return [RubySegment(text: surface, ruby: reading)]
        }
        let headReading = String(r[..<found.lowerBound])
        let tailReading = String(r[found.upperBound...])
        guard !tailReading.isEmpty else { return [RubySegment(text: surface, ruby: reading)] }
        return [RubySegment(text: String(s[..<kanaStart]), ruby: headReading),
                RubySegment(text: String(s[kanaStart..<kanaEnd]), ruby: nil)]
            + splitInnerKana(surface: String(s[kanaEnd...]), reading: tailReading)
    }

    private static func isKanjiChar(_ c: Character) -> Bool { c.unicodeScalars.contains(where: isKanji) }

    private static func merged(_ segments: [RubySegment]) -> [RubySegment] {
        var out: [RubySegment] = []
        for seg in segments where !seg.text.isEmpty {
            if seg.ruby == nil, let last = out.last, last.ruby == nil {
                out[out.count - 1].text += seg.text
            } else {
                out.append(seg)
            }
        }
        return out
    }

    /// Distributes the ruby of `segments` (computed over the joined words)
    /// onto the words. A reading spanning several words is split by their
    /// share of the characters.
    static func wordRubies(words: [String], segments: [RubySegment]) -> [String?] {
        var owner: [Int] = []
        for (i, w) in words.enumerated() { owner += Array(repeating: i, count: w.count) }
        var result = [String?](repeating: nil, count: words.count)
        var position = 0
        for seg in segments {
            let length = seg.text.count
            defer { position += length }
            guard let ruby = seg.ruby, position < owner.count else { continue }
            let span = owner[position..<min(position + length, owner.count)]
            var counts: [(word: Int, chars: Int)] = []
            for w in span {
                if let last = counts.last, last.word == w { counts[counts.count - 1].chars += 1 } else { counts.append((w, 1)) }
            }
            let kana = Array(ruby)
            var used = 0
            for (k, entry) in counts.enumerated() {
                let take: Int
                if k == counts.count - 1 { take = kana.count - used }
                else { take = max(1, Int((Double(kana.count) * Double(entry.chars) / Double(length)).rounded())) }
                let end = min(kana.count, used + take)
                guard used < end else { continue }
                let piece = String(kana[used..<end])
                used = end
                result[entry.word] = (result[entry.word] ?? "") + piece
            }
        }
        return result
    }

    // MARK: Romanization

    /// Romaji (Japanese) or pinyin / other latin transcription.
    static func romanize(_ text: String, japanese: Bool) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.contains(where: { !$0.isASCII && CharacterSet.letters.contains($0) }) else { return nil }
        #if canImport(Darwin)
        if japanese {
            let ns = trimmed as NSString
            guard let tokenizer = CFStringTokenizerCreate(kCFAllocatorDefault, trimmed as CFString,
                                                          CFRange(location: 0, length: ns.length),
                                                          kCFStringTokenizerUnitWordBoundary, Locale(identifier: "ja_JP") as CFLocale) else { return nil }
            var parts: [String] = []
            while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
                let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                let surface = ns.substring(with: NSRange(location: r.location, length: r.length))
                if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
                   !latin.isEmpty {
                    parts.append(latin)
                } else {
                    parts.append(surface)
                }
            }
            let joined = parts.joined(separator: " ")
            return joined.isEmpty ? nil : joined
        }
        let m = NSMutableString(string: trimmed)
        guard CFStringTransform(m as CFMutableString, nil, kCFStringTransformToLatin, false) else { return nil }
        let result = m as String
        return result == trimmed ? nil : result
        #else
        return nil
        #endif
    }
}
