import XCTest
// CacheIndex and LRCLIB are compiled straight into the test target (see project.yml).

final class CacheIndexTests: XCTestCase {

    private func entry(_ key: String, size: Int64, at seconds: TimeInterval) -> CacheEntry {
        let date = Date(timeIntervalSince1970: seconds)
        return CacheEntry(key: key, fileName: key + ".m4a", size: size, lastAccess: date, created: date, quality: "exhigh")
    }

    func testTotalsAndLRUOrder() {
        var index = CacheIndex()
        index.insert(entry("b", size: 20, at: 200))
        index.insert(entry("a", size: 10, at: 100))
        index.insert(entry("c", size: 30, at: 300))
        XCTAssertEqual(index.totalSize, 60)
        XCTAssertEqual(index.count, 3)
        XCTAssertEqual(index.lruOrder.map(\.key), ["a", "b", "c"])
    }

    func testEvictsLeastRecentlyUsedFirst() {
        var index = CacheIndex(entries: [entry("a", size: 40, at: 1), entry("b", size: 40, at: 2), entry("c", size: 40, at: 3)])
        let removed = index.evict(toFit: 80)
        XCTAssertEqual(removed.map(\.key), ["a"])
        XCTAssertEqual(index.totalSize, 80)
        XCTAssertNil(index.entry("a"))
    }

    func testTouchProtectsRecentlyPlayed() {
        var index = CacheIndex(entries: [entry("a", size: 40, at: 1), entry("b", size: 40, at: 2), entry("c", size: 40, at: 3)])
        index.touch("a", at: Date(timeIntervalSince1970: 10))
        let removed = index.evict(toFit: 80)
        XCTAssertEqual(removed.map(\.key), ["b"])
        XCTAssertNotNil(index.entry("a"))
    }

    func testReservingRoomForNextFile() {
        var index = CacheIndex(entries: [entry("a", size: 50, at: 1), entry("b", size: 50, at: 2)])
        let removed = index.evict(toFit: 100, reserving: 30)
        XCTAssertEqual(removed.map(\.key), ["a"])
        XCTAssertEqual(index.totalSize, 50)
    }

    func testPinnedEntriesAreNeverEvicted() {
        var index = CacheIndex(entries: [entry("playing", size: 100, at: 1), entry("old", size: 10, at: 2), entry("next", size: 100, at: 3)])
        let removed = index.evict(toFit: 50, pinned: ["playing", "next"])
        XCTAssertEqual(removed.map(\.key), ["old"])
        XCTAssertEqual(index.totalSize, 200) // still over: only pinned files are left
        XCTAssertNotNil(index.entry("playing"))
        XCTAssertNotNil(index.entry("next"))
    }

    func testZeroLimitClearsUnpinned() {
        var index = CacheIndex(entries: [entry("a", size: 5, at: 1), entry("b", size: 5, at: 2), entry("c", size: 5, at: 3)])
        let removed = index.evict(toFit: 0, pinned: ["c"])
        XCTAssertEqual(Set(removed.map(\.key)), ["a", "b"])
        XCTAssertEqual(index.count, 1)
    }

    func testNoEvictionUnderLimit() {
        var index = CacheIndex(entries: [entry("a", size: 5, at: 1)])
        XCTAssertTrue(index.evict(toFit: 100).isEmpty)
        XCTAssertEqual(index.count, 1)
    }

    func testReplacingEntryReturnsOldFile() {
        var index = CacheIndex()
        index.insert(entry("a", size: 10, at: 1))
        var newer = entry("a", size: 25, at: 2)
        newer.fileName = "a-2.flac"
        let replaced = index.insert(newer)
        XCTAssertEqual(replaced?.fileName, "a.m4a")
        XCTAssertEqual(index.totalSize, 25)
        XCTAssertNil(index.insert(newer)) // same file: nothing to delete
    }

    func testReconcileDropsMissingFilesAndReportsOrphans() {
        var index = CacheIndex(entries: [entry("a", size: 10, at: 1), entry("b", size: 10, at: 2)])
        let orphans = index.reconcile(files: ["a.m4a": 12, "stray.tmp": 3])
        XCTAssertEqual(orphans, ["stray.tmp"])
        XCTAssertNil(index.entry("b"))
        XCTAssertEqual(index.entry("a")?.size, 12)
    }

    func testCodableRoundTrip() throws {
        let index = CacheIndex(entries: [entry("netease:1", size: 10, at: 1), entry("qq:2", size: 20, at: 2)])
        let data = try JSONEncoder().encode(index)
        let decoded = try JSONDecoder().decode(CacheIndex.self, from: data)
        XCTAssertEqual(decoded, index)
    }

    func testSafeNameIsUniqueAndFileSystemSafe() {
        let a = CacheIndex.safeName("netease:123/x")
        let b = CacheIndex.safeName("netease:123:x")
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(a.contains("/"))
        XCTAssertFalse(a.contains(":"))
        XCTAssertEqual(a, CacheIndex.safeName("netease:123/x"))
    }
}

final class LRCLIBTests: XCTestCase {

    // Trimmed from a real https://lrclib.net/api/search response.
    private let searchJSON = #"""
    [
     {"id": 17788, "name": "晴天", "trackName": "晴天", "artistName": "周杰伦", "albumName": "叶惠美",
      "duration": 270.0, "instrumental": false, "hasWordSync": true,
      "plainLyrics": "故事的小黃花\n從出生那年就飄著\n\n童年的盪鞦韆",
      "syncedLyrics": "[00:29.36] 故事的小黃花\n[00:32.77] 從出生那年就飄著\n[00:36.15] 童年的盪鞦韆\n[00:39.66] 隨記憶一直晃到現在",
      "lyricsfile": "version: '1.0'"},
     {"id": 30639144, "name": "晴天", "trackName": "晴天", "artistName": "周杰伦",
      "albumName": "周杰伦 2004 无与伦比 演唱会 Live", "duration": 299.0, "instrumental": false,
      "plainLyrics": "故事的小黃花", "syncedLyrics": "[00:29.36] 故事的小黃花"},
     {"id": 5, "trackName": "晴天 (伴奏)", "artistName": "周杰伦", "albumName": null, "duration": 270.0,
      "instrumental": true, "plainLyrics": null, "syncedLyrics": null},
     {"id": 6, "trackName": "七里香", "artistName": "周杰伦", "albumName": "七里香", "duration": 299.0,
      "instrumental": false, "plainLyrics": "窗外的麻雀", "syncedLyrics": null}
    ]
    """#

    func testDecodeSearch() {
        let records = LRCLIB.decodeSearch(Data(searchJSON.utf8))
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(records[0].id, 17788)
        XCTAssertEqual(records[0].trackName, "晴天")
        XCTAssertEqual(records[0].albumName, "叶惠美")
        XCTAssertEqual(records[0].duration ?? 0, 270, accuracy: 0.01)
        XCTAssertTrue(records[0].hasSynced)
        XCTAssertNil(records[2].albumName)
        XCTAssertFalse(records[2].hasSynced)
        XCTAssertFalse(records[3].hasSynced)
        XCTAssertTrue(records[3].hasPlain)
    }

    func testDecodeGetAndNotFound() {
        let one = #"{"id": 1, "trackName": "A", "artistName": "B", "albumName": "C", "duration": 200, "instrumental": false, "plainLyrics": "x", "syncedLyrics": "[00:01.00]x"}"#
        XCTAssertEqual(LRCLIB.decodeGet(Data(one.utf8))?.id, 1)
        let missing = #"{"message":"Failed to find specified track","name":"TrackNotFound","statusCode":404}"#
        XCTAssertNil(LRCLIB.decodeGet(Data(missing.utf8)))
        XCTAssertTrue(LRCLIB.decodeSearch(Data("not json".utf8)).isEmpty)
    }

    func testSyncedLyricsConversion() {
        let record = LRCLIB.decodeSearch(Data(searchJSON.utf8))[0]
        let lyrics = LRCLIB.lyrics(from: record)
        XCTAssertTrue(lyrics.isSynced)
        XCTAssertEqual(lyrics.lines.count, 4)
        XCTAssertEqual(lyrics.lines[0].text, "故事的小黃花")
        XCTAssertEqual(lyrics.lines[0].time, 29.36, accuracy: 0.001)
        XCTAssertEqual(lyrics.lines[3].time, 39.66, accuracy: 0.001)
    }

    func testPlainAndInstrumentalConversion() {
        let records = LRCLIB.decodeSearch(Data(searchJSON.utf8))
        let plain = LRCLIB.lyrics(from: records[3])
        XCTAssertFalse(plain.isSynced)
        XCTAssertEqual(plain.lines.map(\.text), ["窗外的麻雀"])
        let instrumental = LRCLIB.lyrics(from: records[2])
        XCTAssertNotNil(instrumental.metadata["instrumental"])
        XCTAssertEqual(LRCLIB.lrcText(from: records[0])?.hasPrefix("[00:29.36]"), true)
        XCTAssertNil(LRCLIB.lrcText(from: records[2]))
    }

    func testBestMatchPrefersDurationAndRejectsLiveVersion() {
        let records = LRCLIB.decodeSearch(Data(searchJSON.utf8))
        XCTAssertEqual(LRCLIB.best(records, title: "晴天", artist: "周杰伦", duration: 269)?.id, 17788)
        // The 299 s live cut matches a 300 s track; the studio cut is 30 s off and rejected.
        XCTAssertEqual(LRCLIB.best(records, title: "晴天", artist: "周杰伦", duration: 300)?.id, 30639144)
        XCTAssertNil(LRCLIB.score(records[0], title: "晴天", artist: "周杰伦", duration: 320))
    }

    func testTitleMismatchIsRejected() {
        let records = LRCLIB.decodeSearch(Data(searchJSON.utf8))
        XCTAssertNil(LRCLIB.score(records[3], title: "晴天", artist: "周杰伦", duration: 299))
        XCTAssertNil(LRCLIB.best(records, title: "稻香", artist: "周杰伦", duration: 223))
    }

    func testUnknownDurationAndArtistStillMatch() {
        let records = LRCLIB.decodeSearch(Data(searchJSON.utf8))
        let match = LRCLIB.best(records, title: "晴天", artist: "", duration: 0)
        XCTAssertNotNil(match)
        XCTAssertEqual(match?.trackName, "晴天")
    }

    func testRequestURLs() throws {
        let get = try XCTUnwrap(LRCLIB.getURL(title: "晴天", artist: "周杰伦", album: "叶惠美", duration: 269.6))
        let comps = try XCTUnwrap(URLComponents(url: get, resolvingAgainstBaseURL: false))
        XCTAssertEqual(comps.path, "/api/get")
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["track_name"], "晴天")
        XCTAssertEqual(items["artist_name"], "周杰伦")
        XCTAssertEqual(items["album_name"], "叶惠美")
        XCTAssertEqual(items["duration"], "270")

        let search = try XCTUnwrap(LRCLIB.searchURL(title: "Hello World", artist: nil))
        XCTAssertTrue(search.absoluteString.hasPrefix("https://lrclib.net/api/search?q=Hello"))
        XCTAssertTrue(LRCLIB.userAgent.hasPrefix("YueTune/"))
    }
}
