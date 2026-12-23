import XCTest
// LogCore is compiled straight into the test target (see project.yml).

final class LogRedactionTests: XCTestCase {

    func testCookieHeaderIsHidden() {
        let out = LogRedactor.redact("request headers Cookie: MUSIC_U=abcdef123456; __csrf=xyz")
        XCTAssertFalse(out.contains("abcdef123456"))
        XCTAssertFalse(out.contains("xyz"))
        XCTAssertTrue(out.contains(LogRedactor.hidden))
    }

    func testSensitiveKeyValuePairs() {
        let out = LogRedactor.redact("refresh ok token=AbC123xyz&uin=12345 \"access_token\": \"zz9988\" MUSIC_U=deadbeef")
        for secret in ["AbC123xyz", "12345", "zz9988", "deadbeef"] {
            XCTAssertFalse(out.contains(secret), "\(secret) leaked: \(out)")
        }
    }

    func testBearerAndJWT() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        let out = LogRedactor.redact("Authorization: Bearer abc.def.ghi123 and \(jwt)")
        XCTAssertFalse(out.contains("abc.def.ghi123"))
        XCTAssertFalse(out.contains(jwt))
    }

    func testSearchTermsAreHidden() {
        let out = LogRedactor.redact("GET https://example.com/api/search?keywords=周杰伦&limit=30 搜索“晴天”失败 {\"query\":\"七里香\"}")
        XCTAssertFalse(out.contains("周杰伦"))
        XCTAssertFalse(out.contains("晴天"))
        XCTAssertFalse(out.contains("七里香"))
        XCTAssertTrue(out.contains("limit=30"))
        XCTAssertTrue(out.contains(LogRedactor.searchTerm))
    }

    func testLongOpaqueStrings() {
        let key = "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9T0u1V2w3X4y5Z6"
        XCTAssertFalse(LogRedactor.redact("session \(key) restored").contains(key))
    }

    func testOrdinaryMessagesAreUnchanged() {
        let messages = [
            "app foreground playing=false engine=idle resolving=false at=234",
            "摘要 前台 46秒（进入后台） · CPU 平均 26% 峰值 28% · 内存 129 MB",
            "“晴天” 换源到 QQ 音乐",
            "下载完成 “七里香”（9.8 MB）",
            "检查更新失败：GitHub 返回 HTTP 500",
        ]
        for m in messages { XCTAssertEqual(LogRedactor.redact(m), m) }
    }
}

final class LogFilterTests: XCTestCase {
    private let entries = [
        LogEntry(level: .info, category: "播放", message: "a"),
        LogEntry(level: .warn, category: "更新", message: "b"),
        LogEntry(level: .error, category: "播放", message: "c"),
        LogEntry(level: .info, category: "性能", message: "d"),
    ]

    func testAll() {
        XCTAssertEqual(LogFilter().apply(entries).map(\.message), ["a", "b", "c", "d"])
    }

    func testCategory() {
        XCTAssertEqual(LogFilter(category: "播放").apply(entries).map(\.message), ["a", "c"])
    }

    func testProblemsOnly() {
        XCTAssertEqual(LogFilter(problemsOnly: true).apply(entries).map(\.message), ["b", "c"])
        XCTAssertEqual(LogFilter(category: "播放", problemsOnly: true).apply(entries).map(\.message), ["c"])
    }

    func testCategoryChoicesKeepOrderAndAddUnknown() {
        let choices = LogCategory.choices(for: entries + [LogEntry(level: .info, category: "其他", message: "e")])
        XCTAssertEqual(Array(choices.prefix(LogCategory.all.count)), LogCategory.all)
        XCTAssertEqual(choices.last, "其他")
    }

    func testFormatting() {
        var c = DateComponents()
        c.year = 2026; c.month = 12; c.day = 23; c.hour = 20; c.minute = 1; c.second = 34; c.nanosecond = 461_000_000
        let date = Calendar.current.date(from: c)!
        XCTAssertEqual(LogFormatter.timestamp(date), "12-23 20:01:34.461")
        let line = LogFormatter.line(LogEntry(date: date, level: .warn, category: "更新", message: "x"))
        XCTAssertEqual(line, "12-23 20:01:34.461 [更新] 警告 x")
        XCTAssertEqual(LogEntry.Level.error.tag, "错误")
        XCTAssertNil(LogEntry.Level.info.tag)
    }
}

final class LogFileStoreTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("logstore-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func testAppendAndLoadRoundTrip() {
        let store = LogFileStore(directory: dir)
        let items = (0..<10).map { LogEntry(level: $0 % 3 == 0 ? .warn : .info, category: "播放", message: "m\($0)") }
        store.append(items)
        XCTAssertEqual(store.totalCount, 10)
        let loaded = store.loadRecent(limit: 4)
        XCTAssertEqual(loaded.map(\.message), ["m6", "m7", "m8", "m9"])
        XCTAssertEqual(loaded.first?.level, .warn)
        XCTAssertEqual(loaded.first?.id, items[6].id)
        // A fresh store reads the same files.
        XCTAssertEqual(LogFileStore(directory: dir).totalCount, 10)
    }

    func testRotationKeepsNewestAndCapsArchives() {
        let store = LogFileStore(directory: dir, maxBytes: 2_000, maxArchives: 2)
        for i in 0..<200 {
            store.append([LogEntry(level: .info, category: "性能", message: "entry \(i) " + String(repeating: "x", count: 40))])
        }
        let files = store.files
        XCTAssertLessThanOrEqual(files.count, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.archiveURL(3).path))
        for f in files {
            let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
            XCTAssertLessThanOrEqual(size, 2_000)
        }
        let all = store.loadAll()
        XCTAssertEqual(all.count, store.totalCount)
        XCTAssertLessThan(all.count, 200)
        XCTAssertEqual(all.last?.message.hasPrefix("entry 199 "), true)
        // Oldest first, contiguous.
        let numbers = all.compactMap { Int($0.message.split(separator: " ")[1]) }
        XCTAssertEqual(numbers, Array(numbers.first!...199))
    }

    func testClear() {
        let store = LogFileStore(directory: dir, maxBytes: 500, maxArchives: 1)
        for i in 0..<30 { store.append([LogEntry(level: .info, category: "a", message: "\(i)")]) }
        store.clear()
        XCTAssertEqual(store.totalCount, 0)
        XCTAssertTrue(store.loadAll().isEmpty)
        store.append([LogEntry(level: .info, category: "a", message: "after")])
        XCTAssertEqual(store.loadAll().map(\.message), ["after"])
    }
}

final class ReleaseVersionTests: XCTestCase {
    func testBuildNumbers() {
        XCTAssertEqual(ReleaseVersion.buildNumber(fromTag: "build-26"), 26)
        XCTAssertEqual(ReleaseVersion.buildNumber(fromTag: "v1.0.0-build-31"), 31)
        XCTAssertNil(ReleaseVersion.buildNumber(fromTag: "latest"))
    }

    func testNewestSkipsDrafts() throws {
        let json = try JSONValue.parse("""
        [{"tag_name":"build-26","draft":false,"html_url":"https://x/26"},
         {"tag_name":"build-30","draft":true},
         {"tag_name":"build-28","draft":false,"html_url":"https://x/28"}]
        """)
        let newest = ReleaseVersion.newest(in: json.arrayValue ?? [])
        XCTAssertEqual(newest?.build, 28)
        XCTAssertEqual(newest?.url, "https://x/28")
        XCTAssertNil(ReleaseVersion.newest(in: []))
    }
}
