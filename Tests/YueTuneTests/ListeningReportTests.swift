import XCTest
// ListeningStatsCore and SyncCore are compiled straight into the test target (see project.yml).

final class ListeningReportTests: XCTestCase {
    private let tz = TimeZone(identifier: "Asia/Shanghai")!
    private var cal: Calendar { ListeningReportBuilder.calendar(timeZone: tz) }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func event(_ id: String, song: String, artist: String = "歌手A", album: String = "专辑1", source: String = "wy",
                       at: Date, played: Double, length: Double = 200, completed: Bool? = nil) -> ListeningEvent {
        ListeningEvent(id: id, songKey: "r:" + song, title: "歌" + song, artist: artist, album: album, source: source,
                       startedAt: at, played: played, length: length, completed: completed ?? (played >= length * 0.85))
    }

    func testQualifiedPlays() {
        XCTAssertTrue(event("1", song: "a", at: date(2026, 12, 21), played: 30).isQualifiedPlay)
        XCTAssertFalse(event("2", song: "a", at: date(2026, 12, 21), played: 20, length: 200).isQualifiedPlay)
        XCTAssertTrue(event("3", song: "a", at: date(2026, 12, 21), played: 20, length: 35).isQualifiedPlay)
        XCTAssertTrue(ListeningEvent.isCompletion(position: 175, length: 200))
        XCTAssertFalse(ListeningEvent.isCompletion(position: 100, length: 200))
    }

    func testWeeklyAggregation() {
        // Week of Mon 2026-12-21 … Sun 2026-12-27.
        let events = [
            event("e0", song: "old", at: date(2026, 12, 14), played: 200),            // previous week
            event("e1", song: "a", at: date(2026, 12, 21, 8), played: 200),
            event("e2", song: "a", at: date(2026, 12, 22, 8), played: 200),
            event("e3", song: "b", artist: "歌手B / 歌手A", album: "专辑2", source: "qq", at: date(2026, 12, 22, 22), played: 100),
            event("e4", song: "c", source: "local", at: date(2026, 12, 23, 9), played: 10),   // skip, not a play
            event("e5", song: "old", at: date(2026, 12, 25, 23, 30), played: 3600, length: 3600), // crosses midnight
        ]
        let r = ListeningReportBuilder.build(events: events, kind: .week, containing: date(2026, 12, 23),
                                             now: date(2026, 12, 26, 10), calendar: cal)
        XCTAssertEqual(r.interval.start, date(2026, 12, 21, 0))
        XCTAssertEqual(r.interval.end, date(2026, 12, 28, 0))
        XCTAssertEqual(r.totalSeconds, 200 + 200 + 100 + 10 + 3600, accuracy: 1e-6)
        XCTAssertEqual(r.plays, 4)
        XCTAssertEqual(r.uniqueSongs, 4)
        XCTAssertEqual(r.topSongs.first?.key, "r:a")
        XCTAssertEqual(r.topSongs.first?.plays, 2)
        XCTAssertEqual(r.topArtists.first?.title, "歌手A")
        XCTAssertEqual(r.topArtists.first?.plays, 4)
        XCTAssertTrue(r.topArtists.contains { $0.title == "歌手B" })
        XCTAssertEqual(r.topAlbums.first?.title, "专辑1")
        XCTAssertEqual(r.previousTotalSeconds, 200, accuracy: 1e-6)
        XCTAssertNotNil(r.changeFromPrevious)

        // Platform share sums to 1.
        XCTAssertEqual(r.platforms.reduce(0) { $0 + $1.fraction }, 1, accuracy: 1e-9)
        XCTAssertEqual(r.platforms.first?.source, "wy")

        // Heatmap: Monday 08:00 has 200 s; Friday 23:00 has 1800 s, Saturday 00:00 1800 s.
        XCTAssertEqual(r.heatmap[0][8], 200, accuracy: 1e-6)
        XCTAssertEqual(r.heatmap[4][23], 1800, accuracy: 1e-6)
        XCTAssertEqual(r.heatmap[5][0], 1800, accuracy: 1e-6)
        XCTAssertEqual(r.heatmap.flatMap { $0 }.reduce(0, +), r.totalSeconds, accuracy: 1e-6)
        XCTAssertEqual(r.busiestWeekday, 4)

        // Daily totals and streaks: listened Mon, Tue, Wed, Fri, Sat.
        XCTAssertEqual(r.daily.count, 7)
        XCTAssertEqual(r.activeDays, 5)
        XCTAssertEqual(r.longestStreak, 3)
        XCTAssertEqual(r.currentStreak, 2) // Fri + Sat, "now" is Saturday

        // Discoveries: a, b, c are new this week; "old" was first heard last week.
        XCTAssertEqual(r.discoveryCount, 3)
        XCTAssertFalse(r.discoveries.contains { $0.key == "r:old" })
    }

    func testMonthAndYearPeriods() {
        let events = [
            event("1", song: "a", at: date(2026, 1, 5), played: 100),
            event("2", song: "a", at: date(2026, 12, 5), played: 100),
            event("3", song: "b", at: date(2025, 12, 31, 23), played: 100),
        ]
        let month = ListeningReportBuilder.build(events: events, kind: .month, containing: date(2026, 12, 20), now: date(2026, 12, 20), calendar: cal)
        XCTAssertEqual(month.totalSeconds, 100, accuracy: 1e-9)
        XCTAssertEqual(month.daily.count, 31)
        XCTAssertEqual(month.discoveryCount, 0) // "a" was first heard in January
        let year = ListeningReportBuilder.build(events: events, kind: .year, containing: date(2026, 6, 1), now: date(2026, 12, 20), calendar: cal)
        XCTAssertEqual(year.totalSeconds, 200, accuracy: 1e-9)
        XCTAssertEqual(year.daily.count, 365)
        XCTAssertEqual(year.previousTotalSeconds, 100, accuracy: 1e-9)
        XCTAssertEqual(year.discoveryCount, 1)
        let shifted = ListeningReportBuilder.shift(date(2026, 12, 20), kind: .month, by: -1, calendar: cal)
        XCTAssertEqual(cal.component(.month, from: shifted), 11)
    }

    func testEmptyReport() {
        let r = ListeningReportBuilder.build(events: [], kind: .week, containing: date(2026, 12, 23), now: date(2026, 12, 23), calendar: cal)
        XCTAssertTrue(r.isEmpty)
        XCTAssertNil(r.busiestHour)
        XCTAssertNil(r.changeFromPrevious)
        XCTAssertEqual(r.currentStreak, 0)
    }

    func testArtistSplittingAndFormatting() {
        XCTAssertEqual(ListeningReportBuilder.artists("周杰伦 / 费玉清"), ["周杰伦", "费玉清"])
        XCTAssertEqual(ListeningReportBuilder.artists("A、B;C"), ["A", "B", "C"])
        XCTAssertEqual(ListeningReportBuilder.artists(""), ["未知艺人"])
        XCTAssertEqual(ListeningReportBuilder.formatDuration(38 * 60), "38 分钟")
        XCTAssertEqual(ListeningReportBuilder.formatDuration(3600 * 12 + 300), "12 小时 5 分")
        XCTAssertEqual(ListeningReportBuilder.formatDuration(7200), "2 小时")
    }

    func testEventJSONRoundTrip() throws {
        let e = event("id-1", song: "x", at: Date(timeIntervalSince1970: 1_766_000_000.123), played: 123.45)
        let back = try XCTUnwrap(ListeningEvent(id: "id-1", json: e.json))
        XCTAssertEqual(back.songKey, e.songKey)
        XCTAssertEqual(back.startedAt.timeIntervalSince1970, 1_766_000_000.123, accuracy: 0.001)
        XCTAssertEqual(back.played, 123.5, accuracy: 1e-9)
        XCTAssertEqual(back.completed, e.completed)
    }

    func testSyncMergeByEventID() {
        let a1 = event("ev1", song: "a", at: date(2026, 12, 21), played: 60)
        let a1Longer = event("ev1", song: "a", at: date(2026, 12, 21), played: 180)
        let b = event("ev2", song: "b", at: date(2026, 12, 22), played: 50)
        let docA = SyncListening.document(events: [a1], clearedAt: nil, device: "A")
        let docB = SyncListening.document(events: [a1Longer, b], clearedAt: nil, device: "B")
        let merged = SyncMerge.merge(docA, docB)
        XCTAssertEqual(merged, SyncMerge.merge(docB, docA))
        let events = SyncListening.events(merged)
        XCTAssertEqual(events.map(\.id), ["ev1", "ev2"])
        XCTAssertEqual(events.first?.played, 180)

        // A clear on one device drops older events everywhere.
        let cleared = SyncListening.document(events: [], clearedAt: date(2026, 12, 21, 18), device: "A")
        let afterClear = SyncListening.normalize(SyncMerge.merge(merged, cleared))
        XCTAssertEqual(SyncListening.events(afterClear).map(\.id), ["ev2"])
        XCTAssertNotNil(SyncListening.clearedAt(afterClear))

        // Bundle merge applies the normalisation for the category.
        let bundleA = SyncBundle(device: "A", categories: [.listening: merged])
        let bundleB = SyncBundle(device: "B", categories: [.listening: cleared])
        XCTAssertEqual(SyncListening.events(bundleA.merged(with: bundleB).document(.listening)).map(\.id), ["ev2"])

        // Local union keeps the longer copy.
        XCTAssertEqual(SyncListening.merge([a1], [a1Longer, b]).map(\.played), [180, 50])
        XCTAssertFalse(SyncCategory.listening.tracksDeletions)
    }
}
