import XCTest
// The test target compiles LRCParser.swift and Lyrics.swift directly
// (see project.yml), so no `@testable import` is needed.

final class LRCParserTests: XCTestCase {

    func testBasicTimestamps() {
        let lyrics = LRCParser.parse("""
        [00:01.00]第一行
        [00:05.50]第二行
        [01:02.25]第三行
        """)
        XCTAssertTrue(lyrics.isSynced)
        XCTAssertEqual(lyrics.lines.map(\.text), ["第一行", "第二行", "第三行"])
        XCTAssertEqual(lyrics.lines[0].time, 1.0, accuracy: 0.0001)
        XCTAssertEqual(lyrics.lines[1].time, 5.5, accuracy: 0.0001)
        XCTAssertEqual(lyrics.lines[2].time, 62.25, accuracy: 0.0001)
        XCTAssertEqual(lyrics.lines.map(\.id), [0, 1, 2])
    }

    func testTimestampFormats() {
        XCTAssertEqual(LRCParser.parseTimestamp("00:12")!, 12, accuracy: 0.0001)
        XCTAssertEqual(LRCParser.parseTimestamp("00:12.3")!, 12.3, accuracy: 0.0001)
        XCTAssertEqual(LRCParser.parseTimestamp("00:12.34")!, 12.34, accuracy: 0.0001)
        XCTAssertEqual(LRCParser.parseTimestamp("00:12.345")!, 12.345, accuracy: 0.0001)
        XCTAssertEqual(LRCParser.parseTimestamp("00:12:34")!, 12.34, accuracy: 0.0001)
        XCTAssertEqual(LRCParser.parseTimestamp("75:00.00")!, 4500, accuracy: 0.0001)
        XCTAssertEqual(LRCParser.parseTimestamp("1:02:03.50")!, 3723.5, accuracy: 0.0001)
        XCTAssertNil(LRCParser.parseTimestamp("ar:Someone"))
        XCTAssertNil(LRCParser.parseTimestamp("offset:500"))
        XCTAssertNil(LRCParser.parseTimestamp(""))
        XCTAssertNil(LRCParser.parseTimestamp("12"))
    }

    func testMultipleTimestampsPerLine() {
        let lyrics = LRCParser.parse("""
        [00:10.00][00:30.00]副歌
        [00:20.00]主歌
        """)
        XCTAssertEqual(lyrics.lines.map(\.text), ["副歌", "主歌", "副歌"])
        XCTAssertEqual(lyrics.lines.map(\.time), [10, 20, 30])
    }

    func testPositiveOffsetShowsLyricsSooner() {
        let lyrics = LRCParser.parse("""
        [offset:+500]
        [00:10.00]A
        [00:20.00]B
        """)
        XCTAssertEqual(lyrics.offset, 0.5, accuracy: 0.0001)
        XCTAssertEqual(lyrics.lines[0].time, 9.5, accuracy: 0.0001)
        XCTAssertEqual(lyrics.lines[1].time, 19.5, accuracy: 0.0001)
    }

    func testNegativeOffsetDelaysLyrics() {
        let lyrics = LRCParser.parse("""
        [offset:-250]
        [00:10.00]A
        """)
        XCTAssertEqual(lyrics.offset, -0.25, accuracy: 0.0001)
        XCTAssertEqual(lyrics.lines[0].time, 10.25, accuracy: 0.0001)
    }

    func testOffsetNeverProducesNegativeTimes() {
        let lyrics = LRCParser.parse("""
        [offset:2000]
        [00:01.00]A
        """)
        XCTAssertEqual(lyrics.lines[0].time, 0, accuracy: 0.0001)
    }

    func testTranslationLinesShareTimestamp() {
        let lyrics = LRCParser.parse("""
        [00:01.00]Hello
        [00:01.00]你好
        [00:03.00]World
        [00:03.00]世界
        """)
        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].text, "Hello")
        XCTAssertEqual(lyrics.lines[0].translation, "你好")
        XCTAssertEqual(lyrics.lines[1].text, "World")
        XCTAssertEqual(lyrics.lines[1].translation, "世界")
    }

    func testTranslationBlockAfterOriginalBlock() {
        // Some files list all originals first and then all translations.
        let lyrics = LRCParser.parse("""
        [00:01.00]Line one
        [00:02.00]Line two
        [00:01.00]第一行
        [00:02.00]第二行
        """)
        XCTAssertEqual(lyrics.lines.count, 2)
        XCTAssertEqual(lyrics.lines[0].text, "Line one")
        XCTAssertEqual(lyrics.lines[0].translation, "第一行")
        XCTAssertEqual(lyrics.lines[1].text, "Line two")
        XCTAssertEqual(lyrics.lines[1].translation, "第二行")
    }

    func testMetadataTags() {
        let lyrics = LRCParser.parse("""
        [ti:Song Title]
        [ar:Artist Name]
        [al:Album]
        [by:someone]
        [00:00.50]start
        """)
        XCTAssertEqual(lyrics.metadata["ti"], "Song Title")
        XCTAssertEqual(lyrics.metadata["ar"], "Artist Name")
        XCTAssertEqual(lyrics.metadata["al"], "Album")
        XCTAssertEqual(lyrics.metadata["by"], "someone")
        XCTAssertEqual(lyrics.lines.count, 1)
        XCTAssertEqual(lyrics.lines[0].text, "start")
    }

    func testLinesAreSortedByTime() {
        let lyrics = LRCParser.parse("""
        [00:30.00]C
        [00:10.00]A
        [00:20.00]B
        """)
        XCTAssertEqual(lyrics.lines.map(\.text), ["A", "B", "C"])
        XCTAssertEqual(lyrics.lines.map(\.id), [0, 1, 2])
    }

    func testBlankTimedLineIsKeptAsInterlude() {
        let lyrics = LRCParser.parse("""
        [00:01.00]A
        [00:05.00]
        [00:09.00]B
        """)
        XCTAssertEqual(lyrics.lines.count, 3)
        XCTAssertEqual(lyrics.lines[1].text, "")
        XCTAssertTrue(lyrics.lines[1].isBlank)
    }

    func testEnhancedWordTagsAreStripped() {
        let lyrics = LRCParser.parse("[00:01.00]<00:01.00>Hello <00:01.50>World")
        XCTAssertEqual(lyrics.lines.first?.text, "Hello World")
    }

    func testCRLFAndBOM() {
        let lyrics = LRCParser.parse("\u{FEFF}[ti:T]\r\n[00:01.00]A\r\n[00:02.00]B\r\n")
        XCTAssertEqual(lyrics.metadata["ti"], "T")
        XCTAssertEqual(lyrics.lines.map(\.text), ["A", "B"])
    }

    func testUnsyncedPlainTextLyrics() {
        let lyrics = LRCParser.parse("""
        First line
        Second line
        """)
        XCTAssertFalse(lyrics.isSynced)
        XCTAssertEqual(lyrics.lines.map(\.text), ["First line", "Second line"])
        XCTAssertNil(lyrics.lineIndex(at: 10))
    }

    func testNonTimeBracketTextIsPreserved() {
        let lyrics = LRCParser.parse("[00:01.00][Chorus] la la")
        XCTAssertEqual(lyrics.lines.first?.text, "[Chorus] la la")
    }

    func testLineIndexLookup() {
        let lyrics = LRCParser.parse("""
        [00:01.00]A
        [00:05.00]B
        [00:09.00]C
        """)
        XCTAssertNil(lyrics.lineIndex(at: 0.5))
        XCTAssertEqual(lyrics.lineIndex(at: 1.0), 0)
        XCTAssertEqual(lyrics.lineIndex(at: 4.99), 0)
        XCTAssertEqual(lyrics.lineIndex(at: 5.0), 1)
        XCTAssertEqual(lyrics.lineIndex(at: 8), 1)
        XCTAssertEqual(lyrics.lineIndex(at: 100), 2)
    }

    func testEmptyInput() {
        let lyrics = LRCParser.parse("")
        XCTAssertTrue(lyrics.isEmpty)
        XCTAssertFalse(lyrics.isSynced)
    }
}
