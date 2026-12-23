import XCTest
// The test target compiles the lyric parsers directly (see project.yml).

final class WordLyricsTests: XCTestCase {

    // MARK: Enhanced LRC

    func testEnhancedLRCWords() {
        let lyrics = LRCParser.parse("""
        [00:01.00]<00:01.00>Hello <00:01.50>World<00:02.20>
        [00:03.00]Plain line
        """)
        XCTAssertEqual(lyrics.lines[0].text, "Hello World")
        let words = lyrics.lines[0].words
        XCTAssertEqual(words.map(\.text), ["Hello ", "World"])
        XCTAssertEqual(words[0].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(words[0].end, 1.5, accuracy: 0.001)
        XCTAssertEqual(words[1].end, 2.2, accuracy: 0.001)
        XCTAssertTrue(lyrics.lines[1].words.isEmpty)
        XCTAssertTrue(lyrics.hasWordTiming)
    }

    func testEnhancedLRCLastWordEndsAtNextLine() {
        let lyrics = LRCParser.parse("""
        [00:01.00]你<00:01.40>好
        [00:02.00]再见
        """)
        let words = lyrics.lines[0].words
        XCTAssertEqual(words.map(\.text), ["你", "好"])
        XCTAssertEqual(words[0].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(words[0].end, 1.4, accuracy: 0.001)
        XCTAssertEqual(words[1].end, 2.0, accuracy: 0.001)
    }

    func testEnhancedLRCOffsetShiftsWords() {
        let lyrics = LRCParser.parse("[offset:500]\n[00:02.00]<00:02.00>a<00:02.50>b<00:03.00>")
        XCTAssertEqual(lyrics.lines[0].time, 1.5, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].words[0].start, 1.5, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].words[1].end, 2.5, accuracy: 0.001)
    }

    // MARK: YRC / QRC / KRC / 汽水

    func testYRC() {
        let yrc = """
        {"t":0,"c":[{"tx":"作词: "},{"tx":"某人"}]}
        [1000,2000](1000,500,0)第(1500,500,0)一(2000,1000,0)句
        [3500,1500](3500,700,0)Hello (4200,800,0)world
        """
        let lyrics = WordLyricsParser.parse(yrc, format: .yrc)
        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].text, "第一句")
        XCTAssertEqual(lyrics.lines[0].time, 1.0, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].words.map(\.text), ["第", "一", "句"])
        XCTAssertEqual(lyrics.lines[0].words[2].start, 2.0, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].words[2].end, 3.0, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[1].text, "Hello world")
        XCTAssertEqual(lyrics.lines[1].words.map(\.text), ["Hello ", "world"])
        XCTAssertEqual(WordLyricsParser.detect(yrc), .yrc)
    }

    func testQRCWrappedInXML() {
        let qrc = """
        <?xml version="1.0" encoding="utf-8"?>
        <QrcInfos><LyricInfo LyricCount="1"><Lyric_1 LyricType="1" LyricContent="[ti:晴天]
        [0,2000]故(0,400)事(400,400)的(800,400)小(1200,400)黄(1600,400)
        [2000,1000]A (2000,500)B(2500,500)
        "/></LyricInfo></QrcInfos>
        """
        XCTAssertEqual(WordLyricsParser.detect(qrc), .qrc)
        let lyrics = WordLyricsParser.parse(qrc, format: .qrc)
        XCTAssertEqual(lyrics.metadata["ti"], "晴天")
        XCTAssertEqual(lyrics.lines.map(\.text), ["故事的小黄", "A B"])
        XCTAssertEqual(lyrics.lines[0].words.count, 5)
        XCTAssertEqual(lyrics.lines[0].words[4].start, 1.6, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[1].words.map(\.text), ["A ", "B"])
    }

    func testKRCRelativeOffsetsAndLanguage() {
        let language: [String: Any] = ["content": [
            ["language": 0, "type": 1, "lyricContent": [["ni", "hao"], ["zai", "jian"]]],
            ["language": 0, "type": 0, "lyricContent": [["Hello"], ["Goodbye"]]],
        ]]
        let json = try! JSONSerialization.data(withJSONObject: language)
        let krc = """
        [ar:歌手]
        [language:\(json.base64EncodedString())]
        [10000,1000]<0,500,0>你<500,500,0>好
        [12000,1000]<0,400,0>再<400,600,0>见
        """
        XCTAssertEqual(WordLyricsParser.detect(krc), .krc)
        let lyrics = WordLyricsParser.parse(krc, format: .krc)
        XCTAssertEqual(lyrics.lines.map(\.text), ["你好", "再见"])
        XCTAssertEqual(lyrics.lines[0].words[1].start, 10.5, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[1].words[1].end, 13.0, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].translation, "Hello")
        XCTAssertEqual(lyrics.lines[1].romanization, "zai jian")
        XCTAssertEqual(lyrics.metadata["ar"], "歌手")
    }

    func testQishuiWordLyricsViaPluginFormat() {
        // 汽水 returns KRC-style relative offsets, labelled "krc" by the plugin.
        let value: JSONValue = .object([
            "main": .object(["format": .string("krc"), "text": .string("[5000,2000]<0,1000,0>晴<1000,1000,0>天")]),
            "translation": .string("[00:05.00]Sunny"),
        ])
        let lyrics = LyricsDecoder.decode(plugin: value)
        XCTAssertEqual(lyrics.lines[0].words.map(\.start), [5.0, 6.0])
        XCTAssertEqual(lyrics.lines[0].translation, "Sunny")
    }

    func testLRCX() {
        // kuwo 0173 (octal) = 123 → factors (12, 3).
        let text = "[kuwo:0173]\n[00:10.00]<1500,-1500>你<7500,4500>好"
        let lyrics = WordLyricsParser.parse(text, format: .lrcx)
        XCTAssertEqual(lyrics.lines[0].text, "你好")
        XCTAssertEqual(lyrics.lines[0].words.count, 2)
        XCTAssertEqual(lyrics.lines[0].words[0].start, 10.0, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].words[0].end, 10.5, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[0].words[1].start, 10.5, accuracy: 0.001)
    }

    // MARK: TTML

    static let ttml = """
    <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" xmlns:amll="http://www.example.com/ns/amll" xmlns:itunes="http://music.apple.com/lyric-ttml-internal">
    <head><metadata><ttm:agent type="person" xml:id="v1"/><ttm:agent type="other" xml:id="v2"/>
    <amll:meta key="musicName" value="Test &amp; Song"/>
    <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal"><translations><translation lang="zh"><text for="L2">第二行译文</text></translation></translations></iTunesMetadata>
    </metadata></head>
    <body dur="1:00.000"><div begin="00:01.000" end="00:20.000">
    <p begin="00:01.000" end="00:04.000" ttm:agent="v1" itunes:key="L1"><span begin="00:01.000" end="00:01.500">Hello</span> <span begin="00:01.500" end="00:02.000">world</span><span ttm:role="x-bg" begin="00:02.000" end="00:03.000"><span begin="00:02.000" end="00:02.500">(ooh</span> <span begin="00:02.500" end="00:03.000">ah)</span></span><span ttm:role="x-translation" xml:lang="zh-CN">你好世界</span><span ttm:role="x-roman">ni hao shi jie</span></p>
    <p begin="00:05.000" end="00:07.000" ttm:agent="v2" itunes:key="L2"><span begin="5.0s" end="5500ms">Second</span></p>
    <p begin="00:08.000" end="00:09.000">Line level &lt;3</p>
    </div></body></tt>
    """

    func testTTMLWordsBackgroundDuetTranslation() {
        let lyrics = TTMLParser.parse(Self.ttml)
        XCTAssertTrue(lyrics.isSynced)
        XCTAssertEqual(lyrics.lines.count, 3)
        let first = lyrics.lines[0]
        XCTAssertEqual(first.text, "Hello world")
        XCTAssertEqual(first.words.map(\.text), ["Hello ", "world"])
        XCTAssertEqual(first.words[1].start, 1.5, accuracy: 0.001)
        XCTAssertEqual(first.backgroundText, "(ooh ah)")
        XCTAssertEqual(first.backgroundWords.count, 2)
        XCTAssertEqual(first.translation, "你好世界")
        XCTAssertEqual(first.romanization, "ni hao shi jie")
        XCTAssertFalse(first.isDuet)
        XCTAssertEqual(first.endTime ?? 0, 4.0, accuracy: 0.001)

        let second = lyrics.lines[1]
        XCTAssertTrue(second.isDuet)
        XCTAssertEqual(second.translation, "第二行译文")
        XCTAssertEqual(second.words[0].start, 5.0, accuracy: 0.001)
        XCTAssertEqual(second.words[0].end, 5.5, accuracy: 0.001)

        let third = lyrics.lines[2]
        XCTAssertEqual(third.text, "Line level <3")
        XCTAssertTrue(third.words.isEmpty)
        XCTAssertEqual(third.time, 8.0, accuracy: 0.001)
        XCTAssertEqual(lyrics.metadata["ti"], "Test & Song")
        XCTAssertTrue(lyrics.hasDuet)
        XCTAssertTrue(lyrics.hasBackgroundVocals)
    }

    func testTTMLTimes() {
        XCTAssertEqual(TTMLParser.time("1:02.500")!, 62.5, accuracy: 0.0001)
        XCTAssertEqual(TTMLParser.time("01:01:02.5")!, 3662.5, accuracy: 0.0001)
        XCTAssertEqual(TTMLParser.time("28.571")!, 28.571, accuracy: 0.0001)
        XCTAssertEqual(TTMLParser.time("1500ms")!, 1.5, accuracy: 0.0001)
        XCTAssertEqual(TTMLParser.time("2.25s")!, 2.25, accuracy: 0.0001)
        XCTAssertNil(TTMLParser.time("abc"))
        XCTAssertNil(TTMLParser.time(nil))
    }

    func testTTMLRuby() {
        let ttml = """
        <tt xmlns:tts="http://www.w3.org/ns/ttml#styling"><body><div><p begin="1" end="3"><span tts:ruby="container" begin="1" end="2"><span tts:ruby="base">空</span><span tts:ruby="text">そら</span></span><span begin="2" end="3">を</span></p></div></body></tt>
        """
        let lyrics = TTMLParser.parse(ttml)
        XCTAssertEqual(lyrics.lines[0].text, "空を")
        XCTAssertEqual(lyrics.lines[0].words[0].ruby, "そら")
        XCTAssertNil(lyrics.lines[0].words[1].ruby)
        XCTAssertTrue(lyrics.hasRuby)
    }

    func testDecoderDetectsTTML() {
        let lyrics = LyricsDecoder.decode(text: Self.ttml)
        XCTAssertEqual(lyrics.lines.count, 3)
        XCTAssertTrue(lyrics.hasWordTiming)
    }

    func testXMLLiteKeepsWhitespaceAndEntities() {
        let root = XMLLite.parse("<a x='1 &amp; 2'><b>A</b> <b>&#x4F60;&#22909;</b><!-- c --><![CDATA[<raw>]]></a>")
        let a = root?.first("a")
        XCTAssertEqual(a?.attribute("x"), "1 & 2")
        XCTAssertEqual(a?.textContent, "A 你好<raw>")
        XCTAssertEqual(a?.elements.count, 2)
    }

    // MARK: Plugin payloads

    func testPluginYRCWithTranslationAndRomanization() {
        let value: JSONValue = .object([
            "lrc": .string("[00:01.00]第一句\n[00:03.50]Hello world"),
            "main": .object(["format": .string("yrc"), "text": .string("[1000,2000](1000,500,0)第(1500,500,0)一(2000,1000,0)句\n[3480,1500](3480,700,0)Hello (4200,800,0)world")]),
            "translation": .string("[00:01.00]The first line\n[00:03.50]你好世界"),
            "romanization": .string("[00:01.00]di yi ju"),
        ])
        let lyrics = LyricsDecoder.decode(plugin: value)
        XCTAssertTrue(lyrics.hasWordTiming)
        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].translation, "The first line")
        // Translation at 3.50 attaches to the word line starting at 3.48.
        XCTAssertEqual(lyrics.lines[1].translation, "你好世界")
        XCTAssertEqual(lyrics.lines[0].romanization, "di yi ju")
        XCTAssertNil(lyrics.lines[1].romanization)
    }

    func testPluginTopLevelYRCAndInstrumental() {
        let yrc: JSONValue = .object(["lrc": .string("[00:01.00]a"), "yrc": .string("[1000,1000](1000,1000,0)a")])
        XCTAssertTrue(LyricsDecoder.decode(plugin: yrc).hasWordTiming)
        let instrumental = LyricsDecoder.decode(plugin: .object(["instrumental": .bool(true)]))
        XCTAssertEqual(instrumental.lines.first?.text, LyricsDecoder.instrumentalText)
        XCTAssertNotNil(instrumental.metadata["instrumental"])
        XCTAssertTrue(LyricsDecoder.decode(plugin: .object([:])).isEmpty)
    }

    func testPluginLineLyricsOnly() {
        let value: JSONValue = .object(["lrc": .string("[00:01.00]一\n[00:02.00]二"), "translation": .string("[00:02.00]two")])
        let lyrics = LyricsDecoder.decode(plugin: value)
        XCTAssertFalse(lyrics.hasWordTiming)
        XCTAssertNil(lyrics.lines[0].translation)
        XCTAssertEqual(lyrics.lines[1].translation, "two")
    }

    // MARK: Scoring

    func testScoringPrefersWordTimingTranslationAndMatchingDuration() {
        func doc(word: Bool, translation: Bool, lastAt: TimeInterval) -> Lyrics {
            var lines: [LyricLine] = []
            for i in 0..<12 {
                let t = lastAt * Double(i) / 11
                var line = LyricLine(id: i, time: t, text: "line \(i)")
                if word { line.words = [LyricWord(text: "line \(i)", start: t, end: t + 1)] }
                if translation { line.translation = "译 \(i)" }
                lines.append(line)
            }
            return Lyrics(lines: lines, metadata: [:], offset: 0, isSynced: true)
        }
        let duration = 200.0
        let word = LyricsScoring.score(doc(word: true, translation: false, lastAt: 190), origin: .crossSource, matchScore: 6, trackDuration: duration)
        let line = LyricsScoring.score(doc(word: false, translation: false, lastAt: 190), origin: .crossSource, matchScore: 6, trackDuration: duration)
        let lineTranslated = LyricsScoring.score(doc(word: false, translation: true, lastAt: 190), origin: .crossSource, matchScore: 6, trackDuration: duration)
        let wrongVersion = LyricsScoring.score(doc(word: true, translation: true, lastAt: 260), origin: .crossSource, matchScore: 6, trackDuration: duration)
        XCTAssertGreaterThan(word, lineTranslated)
        XCTAssertGreaterThan(lineTranslated, line)
        XCTAssertGreaterThan(line, wrongVersion)
        XCTAssertEqual(LyricsScoring.score(doc(word: false, translation: false, lastAt: 10), origin: .imported, trackDuration: duration), 1000)
        XCTAssertEqual(LyricsScoring.badges(doc(word: true, translation: true, lastAt: 190)), ["逐字", "翻译"])
    }

    // MARK: Attach / annotate

    func testAttachUsesNearestLineWithinTolerance() {
        var main = LRCParser.parse("[00:01.00]a\n[00:05.00]b\n[00:09.00]c")
        main.attach(LRCParser.parse("[00:01.30]甲\n[00:08.50]丙\n[00:20.00]Z"), as: .translation)
        XCTAssertEqual(main.lines.map(\.translation), ["甲", nil, "丙"])
    }

    func testOkuriganaSplit() {
        XCTAssertEqual(LyricsAnnotator.splitOkurigana(surface: "食べる", reading: "たべる"),
                       [RubySegment(text: "食", ruby: "た"), RubySegment(text: "べる", ruby: nil)])
        XCTAssertEqual(LyricsAnnotator.splitOkurigana(surface: "お花", reading: "おはな"),
                       [RubySegment(text: "お", ruby: nil), RubySegment(text: "花", ruby: "はな")])
        XCTAssertEqual(LyricsAnnotator.splitOkurigana(surface: "取り扱い", reading: "とりあつかい"),
                       [RubySegment(text: "取", ruby: "と"), RubySegment(text: "り", ruby: nil),
                        RubySegment(text: "扱", ruby: "あつか"), RubySegment(text: "い", ruby: nil)])
        XCTAssertEqual(LyricsAnnotator.katakanaToHiragana("カタカナ"), "かたかな")
    }

    func testWordRubiesSplitAcrossWords() {
        let segments = [RubySegment(text: "漢字", ruby: "かんじ"), RubySegment(text: "を", ruby: nil)]
        XCTAssertEqual(LyricsAnnotator.wordRubies(words: ["漢", "字", "を"], segments: segments), ["かん", "じ", nil])
        XCTAssertEqual(LyricsAnnotator.wordRubies(words: ["漢字を"], segments: segments), ["かんじ"])
    }

    func testJapaneseDetection() {
        XCTAssertTrue(LyricsAnnotator.isJapanese(LRCParser.parse("[00:01.00]君の名は\n[00:02.00]空を見上げて")))
        XCTAssertFalse(LyricsAnnotator.isJapanese(LRCParser.parse("[00:01.00]故事的小黄花\n[00:02.00]从出生那年就飘着")))
    }
}
