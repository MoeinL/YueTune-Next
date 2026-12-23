import XCTest
// SyncCore and EntitlementsReader are compiled straight into the test target (see project.yml).

final class SyncMergeTests: XCTestCase {

    private func t(_ s: TimeInterval) -> Date { Date(timeIntervalSince1970: 1_700_000_000 + s) }

    private func entry(_ value: JSONValue?, at s: TimeInterval, deleted: Bool = false) -> SyncEntry {
        SyncEntry(modified: t(s), deleted: deleted, value: value)
    }

    func testNewerWriteWinsPerRecord() {
        let a = SyncDocument(entries: ["p1": entry(["name": "旧名字"], at: 10), "p2": entry(["name": "B"], at: 50)])
        let b = SyncDocument(entries: ["p1": entry(["name": "新名字"], at: 20), "p2": entry(["name": "B-old"], at: 40)])
        let merged = SyncMerge.merge(a, b)
        XCTAssertEqual(merged.entries["p1"]?.value?["name"], "新名字")
        XCTAssertEqual(merged.entries["p2"]?.value?["name"], "B")
    }

    func testMergeIsCommutativeAndIdempotent() {
        let a = SyncDocument(entries: ["x": entry(1, at: 5), "y": entry(nil, at: 7, deleted: true), "z": entry("a", at: 9)])
        let b = SyncDocument(entries: ["x": entry(2, at: 5), "y": entry(3, at: 6), "w": entry(true, at: 1), "z": entry("b", at: 9)])
        XCTAssertEqual(SyncMerge.merge(a, b), SyncMerge.merge(b, a))
        let m = SyncMerge.merge(a, b)
        XCTAssertEqual(SyncMerge.merge(m, m), m)
        XCTAssertEqual(SyncMerge.merge(m, a), m)
    }

    func testTieBreakPrefersDeletion() {
        let live = entry("v", at: 10)
        let dead = entry(nil, at: 10, deleted: true)
        XCTAssertTrue(SyncMerge.wins(dead, over: live))
        XCTAssertFalse(SyncMerge.wins(live, over: dead))
    }

    func testLikesMergeAsSetsWithRemovals() {
        // Device A liked s1, s2; device B liked s3 and later unliked s1.
        let base = SyncDocument(entries: ["s1": entry("1", at: 1)])
        let a = SyncMerge.stamp(current: ["s1": "1", "s2": "2"], previous: base, now: t(10), tracksDeletions: true)
        let b = SyncMerge.stamp(current: ["s3": "3"], previous: base, now: t(20), tracksDeletions: true)
        let merged = SyncMerge.merge(a, b)
        XCTAssertEqual(Set(merged.liveValues.keys), ["s2", "s3"])
        XCTAssertEqual(merged.entries["s1"]?.deleted, true)
    }

    func testStampKeepsUnchangedEntries() {
        let prev = SyncDocument(entries: ["a": entry("same", at: 1), "b": entry("old", at: 1)])
        let doc = SyncMerge.stamp(current: ["a": "same", "b": "new", "c": "added"], previous: prev, now: t(100), tracksDeletions: true)
        XCTAssertEqual(doc.entries["a"]?.modified, t(1))
        XCTAssertEqual(doc.entries["b"]?.modified, t(100))
        XCTAssertEqual(doc.entries["c"]?.value, "added")
    }

    func testStampWithoutDeletionTrackingKeepsMissingKeys() {
        let prev = SyncDocument(entries: ["quality": entry("lossless", at: 1)])
        let doc = SyncMerge.stamp(current: [:], previous: prev, now: t(5), tracksDeletions: false)
        XCTAssertEqual(doc.entries["quality"]?.deleted, false)
        XCTAssertEqual(doc.liveValues["quality"], "lossless")
    }

    func testDeletedThenRecreatedLocallyWinsAgain() {
        let prev = SyncDocument(entries: ["p": entry(nil, at: 5, deleted: true)])
        let doc = SyncMerge.stamp(current: ["p": "back"], previous: prev, now: t(9), tracksDeletions: true)
        XCTAssertEqual(doc.entries["p"]?.deleted, false)
        XCTAssertEqual(doc.entries["p"]?.modified, t(9))
    }

    func testPruneTombstones() {
        let doc = SyncDocument(entries: ["old": entry(nil, at: 1, deleted: true), "new": entry(nil, at: 100, deleted: true),
                                         "live": entry(1, at: 1)])
        let pruned = SyncMerge.pruneTombstones(doc, olderThan: t(50))
        XCTAssertEqual(Set(pruned.entries.keys), ["new", "live"])
    }

    func testChangesSummary() {
        let merged = SyncDocument(entries: ["a": entry(1, at: 1), "b": entry(3, at: 1), "c": entry(nil, at: 1, deleted: true)])
        let c = SyncMerge.changes(from: ["b": 2, "c": 1, "d": 4], to: merged)
        XCTAssertEqual(c.added, 1)
        XCTAssertEqual(c.updated, 1)
        XCTAssertEqual(c.removed, 2)
    }

    func testHistoryKeepsNewestAndHonoursClear() {
        var items: [SyncHistory.Item] = []
        for i in 0..<10 { items.append(.init(key: "r:s:\(i)", playedAt: t(Double(i)), value: ["title": .string("\(i)")])) }
        let a = SyncHistory.document(items: items, clearedAt: nil)
        let b = SyncHistory.document(items: [.init(key: "r:s:new", playedAt: t(50), value: ["title": "new"])], clearedAt: t(4.5))
        let merged = SyncHistory.normalize(SyncMerge.merge(a, b), limit: 3)
        let list = SyncHistory.items(merged)
        XCTAssertEqual(list.map(\.key), ["r:s:new", "r:s:9", "r:s:8"])
        XCTAssertEqual(SyncHistory.clearedAt(merged), t(4.5))
        // Replaying a song moves it to the top on every device.
        let replay = SyncHistory.document(items: [.init(key: "r:s:8", playedAt: t(60), value: ["title": "8"])], clearedAt: nil)
        XCTAssertEqual(SyncHistory.items(SyncMerge.merge(merged, replay)).first?.key, "r:s:8")
    }

    func testSongKeysNormalise() {
        XCTAssertEqual(SyncKeys.local(title: " 晴天 ", artist: "周杰伦", album: "叶惠美"),
                       SyncKeys.local(title: "晴天", artist: "周杰伦", album: "叶惠美"))
        XCTAssertEqual(SyncKeys.local(title: "Hello  World", artist: "ADELE", album: "25"),
                       SyncKeys.local(title: "hello world", artist: "adele", album: "25"))
        XCTAssertTrue(SyncKeys.isRemote(SyncKeys.remote("netease:123")))
    }
}

final class SyncBundleTests: XCTestCase {

    private func sample() -> SyncBundle {
        let now = Date(timeIntervalSince1970: 1_766_400_000.123)
        let playlists = SyncDocument(entries: [
            "8F0E": SyncEntry(modified: now, value: ["name": "通勤", "items": ["r:netease:1", "l:晴天|周杰伦|叶惠美"],
                                                     "nested": ["n": 1.5, "flag": true, "nil": nil]], device: "iPhone"),
            "DEAD": SyncEntry(modified: now.addingTimeInterval(-10), deleted: true, value: nil, device: "Mac"),
        ])
        let settings = SyncDocument(entries: ["plugins.quality": SyncEntry(modified: now, value: "lossless")])
        return SyncBundle(device: "iPhone", createdAt: now, categories: [.playlists: playlists, .settings: settings])
    }

    func testBackupRoundTrip() throws {
        let bundle = sample()
        let data = try bundle.encoded(pretty: true)
        let decoded = try SyncBundle.decode(data)
        XCTAssertEqual(decoded, bundle)
        XCTAssertEqual(decoded.includedCategories, [.playlists, .settings])
        XCTAssertEqual(decoded.document(.playlists).liveCount, 1)
        // Encoding is deterministic (sorted keys), so unchanged data is not re-uploaded.
        XCTAssertEqual(try decoded.encoded(), try bundle.encoded())
    }

    func testDecodeRejectsForeignAndNewer() throws {
        XCTAssertThrowsError(try SyncBundle.decode(Data("{\"hello\":1}".utf8))) { error in
            XCTAssertEqual(error as? SyncError, .invalidBundle)
        }
        var newer = sample()
        newer.version = 99
        XCTAssertThrowsError(try SyncBundle.decode(try newer.encoded())) { error in
            XCTAssertEqual(error as? SyncError, .newerVersion(99))
        }
    }

    func testBundleMergeLimitsCategories() {
        let a = sample()
        let later = Date(timeIntervalSince1970: 1_766_500_000)
        let b = SyncBundle(device: "Mac", createdAt: later, categories: [
            .settings: SyncDocument(entries: ["plugins.quality": SyncEntry(modified: later, value: "hires")]),
            .likes: SyncDocument(entries: ["r:qq:9": SyncEntry(modified: later, value: ["title": "x"])]),
        ])
        let merged = a.merged(with: b, only: [.settings, .playlists])
        XCTAssertEqual(merged.document(.settings).liveValues["plugins.quality"], "hires")
        XCTAssertNil(merged.categories["likes"])
        XCTAssertEqual(merged.document(.playlists), a.document(.playlists))
    }

    func testWebDAVPaths() {
        XCTAssertEqual(WebDAVPaths.fileURL(base: "https://dav.jianguoyun.com/dav")?.absoluteString,
                       "https://dav.jianguoyun.com/dav/YueTune/yuetune-sync.json")
        XCTAssertEqual(WebDAVPaths.fileURL(base: "dav.example.com/files/me/")?.absoluteString,
                       "https://dav.example.com/files/me/YueTune/yuetune-sync.json")
        XCTAssertNil(WebDAVPaths.fileURL(base: "  "))
        XCTAssertEqual(WebDAVPaths.basicAuth(user: "a", password: "b"), "Basic YTpi")
    }
}

final class EntitlementsReaderTests: XCTestCase {

    private func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    private func le(_ v: UInt32) -> [UInt8] { be(v).reversed() }

    /// A minimal 64-bit Mach-O with an LC_CODE_SIGNATURE pointing at a
    /// SuperBlob that holds an entitlements blob.
    private func machO(entitlements xml: String?) -> Data {
        var sig: [UInt8] = []
        if let xml {
            let payload = Array(xml.utf8)
            let entBlob = be(0xFADE7171) + be(UInt32(8 + payload.count)) + payload
            let codeDir = be(0xFADE0C02) + be(12) + be(0)
            let headerLen = 12 + 2 * 8
            sig = be(0xFADE0CC0) + be(UInt32(headerLen + codeDir.count + entBlob.count)) + be(2)
                + be(0) + be(UInt32(headerLen))
                + be(5) + be(UInt32(headerLen + codeDir.count))
                + codeDir + entBlob
        }
        let headerSize = 32
        let cmds: [UInt8]
        let sigOffset = 4096
        if xml != nil {
            cmds = le(0x19) + le(16) + [UInt8](repeating: 0, count: 8) // dummy command
                + le(0x1D) + le(16) + le(UInt32(sigOffset)) + le(UInt32(sig.count))
        } else {
            cmds = le(0x19) + le(16) + [UInt8](repeating: 0, count: 8)
        }
        let ncmds: UInt32 = xml != nil ? 2 : 1
        var bytes = le(0xFEEDFACF) + le(0x0100000C) + le(0) + le(2) + le(ncmds) + le(UInt32(cmds.count)) + le(0) + le(0)
        XCTAssertEqual(bytes.count, headerSize)
        bytes += cmds
        bytes += [UInt8](repeating: 0, count: max(0, sigOffset - bytes.count))
        bytes += sig
        return Data(bytes)
    }

    private let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>application-identifier</key><string>TEAM.com.moeinl.yuetune</string>
    <key>com.apple.developer.icloud-container-identifiers</key><array><string>iCloud.other</string><string>iCloud.com.moeinl.yuetune</string></array>
    <key>com.apple.developer.icloud-services</key><array><string>CloudKit</string></array>
    </dict></plist>
    """

    func testReadsCloudKitContainerFromSignature() {
        let ents = EntitlementsReader.entitlements(fromExecutable: machO(entitlements: plist))
        XCTAssertEqual(ents?["application-identifier"] as? String, "TEAM.com.moeinl.yuetune")
        XCTAssertEqual(EntitlementsReader.cloudKitContainer(in: ents), "iCloud.com.moeinl.yuetune")
    }

    func testFatBinary() {
        let thin = machO(entitlements: plist)
        var fat = be(0xCAFEBABE) + be(1) + be(0x0100000C) + be(0) + be(4096) + be(UInt32(thin.count)) + be(12)
        fat += [UInt8](repeating: 0, count: 4096 - fat.count)
        let data = Data(fat) + thin
        XCTAssertEqual(EntitlementsReader.cloudKitContainer(in: EntitlementsReader.entitlements(fromExecutable: data)),
                       "iCloud.com.moeinl.yuetune")
    }

    func testUnsignedOrStrippedHasNoCloudKit() {
        XCTAssertNil(EntitlementsReader.entitlements(fromExecutable: machO(entitlements: nil)))
        let sideloaded = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
        <key>application-identifier</key><string>ABC.com.moeinl.yuetune.ABC</string>
        <key>get-task-allow</key><true/></dict></plist>
        """
        let ents = EntitlementsReader.entitlements(fromExecutable: machO(entitlements: sideloaded))
        XCTAssertNotNil(ents)
        XCTAssertNil(EntitlementsReader.cloudKitContainer(in: ents))
        XCTAssertNil(EntitlementsReader.entitlements(fromExecutable: Data("not a binary at all".utf8)))
        XCTAssertNil(EntitlementsReader.cloudKitContainer(in: ["com.apple.developer.icloud-services": ["CloudDocuments"],
                                                               "com.apple.developer.icloud-container-identifiers": ["iCloud.x"]]))
    }
}
