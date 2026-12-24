import XCTest

final class NavigationCoreTests: XCTestCase {
    func testGreetingByHour() {
        XCTAssertEqual(Greeting.text(forHour: 0), "晚上好")
        XCTAssertEqual(Greeting.text(forHour: 4), "晚上好")
        XCTAssertEqual(Greeting.text(forHour: 5), "早上好")
        XCTAssertEqual(Greeting.text(forHour: 10), "早上好")
        XCTAssertEqual(Greeting.text(forHour: 11), "中午好")
        XCTAssertEqual(Greeting.text(forHour: 12), "中午好")
        XCTAssertEqual(Greeting.text(forHour: 13), "下午好")
        XCTAssertEqual(Greeting.text(forHour: 17), "下午好")
        XCTAssertEqual(Greeting.text(forHour: 18), "晚上好")
        XCTAssertEqual(Greeting.text(forHour: 19), "晚上好")
        XCTAssertEqual(Greeting.text(forHour: 23), "晚上好")
        XCTAssertEqual(Greeting.text(forHour: 24 + 9), "早上好")
        XCTAssertEqual(Greeting.text(forHour: -1), "晚上好")
    }

    func testGreetingForDate() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 19, minute: 37))!
        XCTAssertEqual(Greeting.text(for: date, calendar: calendar), "晚上好")
        XCTAssertEqual(Greeting.subtitle, "YueTune · 今天想听什么？")
    }

    func testRecentSearchesOrderAndDedup() {
        var r = RecentSearches()
        r.add("Silent Sea")
        r.add("Call your name")
        r.add("  never got you  ")
        XCTAssertEqual(r.terms, ["never got you", "Call your name", "Silent Sea"])
        r.add("silent sea")
        XCTAssertEqual(r.terms, ["silent sea", "never got you", "Call your name"])
        r.add("   ")
        XCTAssertEqual(r.terms.count, 3)
        r.add("ＣＡＬＬ YOUR NAME") // full-width matches too
        XCTAssertEqual(r.terms.first, "ＣＡＬＬ YOUR NAME")
        XCTAssertEqual(r.terms.count, 3)
    }

    func testRecentSearchesLimitRemoveClear() {
        var r = RecentSearches(limit: 3)
        for t in ["a", "b", "c", "d"] { r.add(t) }
        XCTAssertEqual(r.terms, ["d", "c", "b"])
        r.remove("C")
        XCTAssertEqual(r.terms, ["d", "b"])
        r.clear()
        XCTAssertTrue(r.terms.isEmpty)
    }

    func testRecentSearchesInitKeepsOrderAndCodable() throws {
        let r = RecentSearches(terms: ["x", "y", "X", "z"], limit: 10)
        XCTAssertEqual(r.terms, ["x", "y", "z"])
        let data = try JSONEncoder().encode(r)
        XCTAssertEqual(try JSONDecoder().decode(RecentSearches.self, from: data), r)
    }

    private func items() -> [LibraryPlaylistSort.Item] {
        [
            .init(id: "l1", title: "我的歌单 1", platform: "", count: 0, isLiked: false, order: 0),
            .init(id: "s1", title: "Beta", platform: "spotify", count: 12, isLiked: false, order: 1),
            .init(id: "q1", title: "x.喜欢的音乐", platform: "qishui", count: 19, isLiked: true, order: 2),
            .init(id: "s0", title: "已点赞的歌曲", platform: "spotify", count: 2, isLiked: true, order: 3),
            .init(id: "q2", title: "Alpha", platform: "qishui", count: nil, isLiked: false, order: 4),
        ]
    }

    func testPlaylistSortDefaultPutsLikedFirst() {
        let ids = LibraryPlaylistSort.default.sorted(items()).map(\.id)
        XCTAssertEqual(ids, ["q1", "s0", "l1", "s1", "q2"])
    }

    func testPlaylistSortByNameCountPlatform() {
        XCTAssertEqual(LibraryPlaylistSort.name.sorted(items()).map(\.id).suffix(3), ["q2", "s1", "l1"])
        XCTAssertEqual(LibraryPlaylistSort.count.sorted(items()).map(\.id), ["q1", "s0", "s1", "l1", "q2"])
        XCTAssertEqual(LibraryPlaylistSort.platform.sorted(items(), platformOrder: ["spotify", "qishui"]).map(\.id),
                       ["s0", "q1", "l1", "s1", "q2"])
    }

    func testSceneStyle() {
        XCTAssertEqual(SceneStyle.symbol(for: "DJ 模式"), "headphones")
        XCTAssertEqual(SceneStyle.symbol(for: "Chill 放松"), "leaf.fill")
        XCTAssertEqual(SceneStyle.symbol(for: "怀旧老歌"), "radio.fill")
        XCTAssertEqual(SceneStyle.symbol(for: "说唱"), "music.mic")
        XCTAssertEqual(SceneStyle.symbol(for: "KTV 必点"), "music.mic.circle.fill")
        XCTAssertEqual(SceneStyle.symbol(for: "随便听听"), "music.note")
        XCTAssertEqual(SceneStyle.palette(at: 0).0, SceneStyle.palette(at: SceneStyle.palettes.count).0)
        XCTAssertEqual(SceneStyle.palette(at: -1).0, SceneStyle.palettes.last!.0)
    }

    func testLibraryDestinationsCoverEveryFeature() {
        let all = Set(LibraryDestination.roundButtons + LibraryDestination.moreMenu)
        XCTAssertEqual(all, Set(LibraryDestination.allCases))
        XCTAssertEqual(LibraryDestination.roundButtons.map(\.symbol), ["icloud", "clock", "arrow.down"])
    }
}
