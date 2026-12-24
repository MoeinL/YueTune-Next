import XCTest

final class HomeFeedCoreTests: XCTestCase {
    // Capabilities as the 网易云 / 汽水 / Spotify plugins declare them.
    private var netease: HomeCapabilities {
        HomeCapabilities(
            members: ["coda.home@1.getHomeFeed", "coda.home@1.getHomeSongs",
                      "recommendations@1.getDailySongs", "recommendations@1.getPersonalFm",
                      "recommendations@1.getRecommendedCollections",
                      "coda.browse@1.getNewAlbums", "coda.browse@1.getTopArtists", "coda.browse@1.getDailyCollections",
                      "coda.browse@1.getRadarPlaylists", "coda.browse@1.getHighQualityPlaylists",
                      "coda.charts@1.getToplists", "explore@1.getSectionItems",
                      "catalog@1.getSimilarSongs", "library@1.getRecentSongs", "library@1.getLikedSongs"],
            modules: ["similar", "trending", "regional", "playlists", "albums", "artists"],
            blocks: [.init(slot: "playlists", title: "推荐歌单", isSongs: false, requiresLogin: false),
                     .init(slot: "trending", title: "近期热播", isSongs: true, requiresLogin: false),
                     .init(slot: "regional", title: "分地区热门", isSongs: true, requiresLogin: false)],
            canLogin: true)
    }

    private var qishui: HomeCapabilities {
        HomeCapabilities(
            members: ["coda.home@1.getHomeFeed", "coda.home@1.getListeningScenes", "coda.home@1.getSceneFeed",
                      "recommendations@1.getRecommendedCollections", "recommendations@1.getPersonalFm",
                      "coda.charts@1.getToplists", "explore@1.getSectionItems"],
            modules: ["scenes", "radios"],
            blocks: [.init(slot: "radios", title: "电台", isSongs: false, requiresLogin: false)],
            canLogin: true)
    }

    private var spotify: HomeCapabilities {
        HomeCapabilities(
            members: ["coda.home@1.getHomeFeed", "recommendations@1.getDailySongs", "recommendations@1.getRecommendedCollections",
                      "recommendations@1.getPersonalFm", "coda.browse@1.getNewAlbums", "explore@1.getShelves",
                      "explore@1.getSectionItems"],
            modules: ["similarSongs", "madeForYou", "playlists", "albums"],
            blocks: [.init(slot: "madeForYou", title: "为你打造", isSongs: false, requiresLogin: true),
                     .init(slot: "playlists", title: "推荐歌单", isSongs: false, requiresLogin: true),
                     .init(slot: "similarSongs", title: "和你喜欢的歌相似", isSongs: true, requiresLogin: true)],
            canLogin: true)
    }

    private func ids(_ sections: [PlannedSection]) -> [String] { sections.map(\.id) }

    func testNeteaseSignedInFollowsModules() {
        let plan = HomeFeedPlanner.recommend(netease, loggedIn: true)
        XCTAssertEqual(ids(plan), ["similar", "feed:trending", "regional", "feed:playlists", "newAlbums", "topArtists",
                                   "dailyLists", "radar"])
        XCTAssertEqual(plan.first?.title, "根据你喜爱的歌曲推荐")
        XCTAssertEqual(plan.first { $0.id == "topArtists" }?.title, "推荐歌手")
        XCTAssertEqual(plan.first { $0.id == "regional" }?.job, .regional)
    }

    func testNeteaseSignedOutKeepsOnlyAnonymousBlocks() {
        let plan = HomeFeedPlanner.recommend(netease, loggedIn: false)
        XCTAssertEqual(ids(plan), ["feed:trending", "regional", "feed:playlists", "newAlbums", "topArtists"])
        XCTAssertFalse(plan.contains { $0.loginOnly })
        // The public 推荐歌单 block is there, so no fallback list is added.
        XCTAssertFalse(plan.contains { $0.id == "recommendedLists" })
    }

    func testQishuiSignedInVersusSignedOut() {
        let signedIn = HomeFeedPlanner.recommend(qishui, loggedIn: true)
        XCTAssertEqual(ids(signedIn), ["scenes", "feed:radios"])
        XCTAssertTrue(signedIn.allSatisfy(\.loginOnly), "听歌模式 and 电台 play through an account")
        let signedOut = HomeFeedPlanner.recommend(qishui, loggedIn: false)
        XCTAssertEqual(ids(signedOut), ["recommendedLists"], "signed out falls back to the public 推荐歌单")
        XCTAssertEqual(signedOut.first?.more, "recommended")
    }

    func testSpotifyBlocksRequireLogin() {
        let signedIn = HomeFeedPlanner.recommend(spotify, loggedIn: true)
        XCTAssertEqual(ids(signedIn), ["feed:similarSongs", "feed:madeForYou", "feed:playlists", "newAlbums"])
        let signedOut = HomeFeedPlanner.recommend(spotify, loggedIn: false)
        XCTAssertEqual(ids(signedOut), ["newAlbums", "recommendedLists"])
    }

    func testDefaultModulesWhenUndeclared() {
        var caps = netease
        caps.modules = nil
        XCTAssertEqual(HomeFeedPlanner.defaultModules(caps), ["similar", "playlists", "trending", "regional", "albums", "artists"])
        XCTAssertEqual(ids(HomeFeedPlanner.recommend(caps, loggedIn: false)),
                       ["feed:playlists", "feed:trending", "regional", "newAlbums", "topArtists"])
    }

    func testPlatformWithoutHomeUsesRecommendations() {
        let caps = HomeCapabilities(members: ["recommendations@1.getRecommendedSongs", "recommendations@1.getRecommendedCollections"])
        XCTAssertEqual(ids(HomeFeedPlanner.recommend(caps, loggedIn: true)), ["recommendedSongs", "recommendedLists"])
        XCTAssertEqual(ids(HomeFeedPlanner.recommend(caps, loggedIn: false)), ["recommendedLists"])
    }

    func testExploreSkipsWhatRecommendShows() {
        let rec = HomeFeedPlanner.recommend(netease, loggedIn: false)
        let explore = HomeFeedPlanner.explore(netease, loggedIn: false, recommendIDs: Set(rec.map(\.id)))
        XCTAssertEqual(ids(explore), ["charts", "shelves", "highQuality"])
        let qishuiRec = HomeFeedPlanner.recommend(qishui, loggedIn: false)
        XCTAssertEqual(ids(HomeFeedPlanner.explore(qishui, loggedIn: false, recommendIDs: Set(qishuiRec.map(\.id)))),
                       ["charts", "shelves"])
        XCTAssertTrue(HomeFeedPlanner.explore(netease, loggedIn: true, recommendIDs: []).contains { $0.id == "regional" && $0.title == "新歌速递" })
    }

    func testMergeGroupsKindsAcrossPlatformsLikeTheOriginal() {
        // Platform order of 设置: 汽水, Spotify, 网易云.
        let per = [HomeFeedPlanner.recommend(qishui, loggedIn: true),
                   HomeFeedPlanner.recommend(spotify, loggedIn: true),
                   HomeFeedPlanner.recommend(netease, loggedIn: true)]
        let merged = HomeOrdering.merge(per, rank: { $0.rank })
        let labels = merged.map { "\($0.platform):\($0.section.title)" }
        XCTAssertEqual(labels, [
            "0:听歌模式", "1:和你喜欢的歌相似", "2:根据你喜爱的歌曲推荐", "2:近期热播", "2:分地区热门", "0:电台",
            "1:为你打造", "2:今日歌单", "1:推荐歌单", "2:推荐歌单", "2:雷达歌单", "1:新碟上架", "2:新碟上架", "2:推荐歌手",
        ])
    }

    func testMergeIsStableWithinAPlatform() {
        let merged = HomeOrdering.merge([[5, 1, 5], [1]], rank: { $0 })
        XCTAssertEqual(merged.map { "\($0.platform)/\($0.index)" }, ["0/1", "1/0", "0/0", "0/2"])
    }

    func testVisibilityRules() {
        XCTAssertTrue(HomeVisibility.isVisible(.loading, loginOnly: false, loggedIn: false))
        XCTAssertTrue(HomeVisibility.isVisible(.loaded(hasContent: true), loginOnly: false, loggedIn: false))
        XCTAssertFalse(HomeVisibility.isVisible(.loaded(hasContent: false), loginOnly: false, loggedIn: true))
        XCTAssertFalse(HomeVisibility.isVisible(.authRequired, loginOnly: false, loggedIn: false))
        XCTAssertFalse(HomeVisibility.isVisible(.failed, loginOnly: false, loggedIn: true))
        XCTAssertFalse(HomeVisibility.isVisible(.loaded(hasContent: true), loginOnly: true, loggedIn: false))
        XCTAssertTrue(HomeVisibility.isVisible(.loaded(hasContent: true), loginOnly: true, loggedIn: true))
    }

    func testAnonymousMemory() {
        var m = AnonymousHomeMemory()
        m.record(platform: "spotify", producedContent: false, authFailures: 3)
        XCTAssertTrue(m.skipsSignedOut("spotify"))
        m.record(platform: "netease", producedContent: false, authFailures: 0) // network trouble: not remembered
        XCTAssertFalse(m.skipsSignedOut("netease"))
        m.record(platform: "spotify", producedContent: true, authFailures: 1)
        XCTAssertFalse(m.skipsSignedOut("spotify"))
        let data = try! JSONEncoder().encode(m)
        XCTAssertEqual(try! JSONDecoder().decode(AnonymousHomeMemory.self, from: data), m)
    }

    func testFeaturedCardsOnlyWhenSignedIn() {
        XCTAssertEqual(FeaturedRule.cards(netease, loggedIn: false, hasFeaturedPlaylist: true), [])
        XCTAssertEqual(FeaturedRule.cards(netease, loggedIn: true, hasFeaturedPlaylist: false), [.mix, .daily])
        XCTAssertEqual(FeaturedRule.cards(qishui, loggedIn: true, hasFeaturedPlaylist: false), [.mix])
        XCTAssertEqual(FeaturedRule.cards(spotify, loggedIn: true, hasFeaturedPlaylist: true), [.mix, .daily, .playlist])
        XCTAssertEqual(FeaturedRule.mixTitle(sourceID: "netease", shortName: "网易云"), "私人漫游")
        XCTAssertEqual(FeaturedRule.mixTitle(sourceID: "qishui", shortName: "汽水"), "汽水推荐")
        XCTAssertEqual(FeaturedRule.mixTitle(sourceID: "spotify", shortName: "Spotify"), "Spotify 推荐")
    }

    func testLoginPrompt() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(LoginPromptRule.shouldShow(loginablePlatforms: 3, signedInPlatforms: 0, dismissedAt: nil, now: now))
        XCTAssertFalse(LoginPromptRule.shouldShow(loginablePlatforms: 3, signedInPlatforms: 1, dismissedAt: nil, now: now))
        XCTAssertFalse(LoginPromptRule.shouldShow(loginablePlatforms: 0, signedInPlatforms: 0, dismissedAt: nil, now: now))
        XCTAssertFalse(LoginPromptRule.shouldShow(loginablePlatforms: 2, signedInPlatforms: 0,
                                                  dismissedAt: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(LoginPromptRule.shouldShow(loginablePlatforms: 2, signedInPlatforms: 0,
                                                 dismissedAt: now.addingTimeInterval(-15 * 24 * 3600), now: now))
    }

    func testPlatformVisibility() {
        var v = PlatformVisibility()
        XCTAssertTrue(v.isShown("netease"))
        v.toggle("netease")
        XCTAssertFalse(v.isShown("netease"))
        XCTAssertEqual(v.filter(["qishui", "netease", "spotify"], id: { $0 }), ["qishui", "spotify"])
        v.setShown("netease", true)
        XCTAssertTrue(v.isShown("netease"))
    }

    func testAccountCardsOrderAndSelection() {
        var v = PlatformVisibility()
        v.toggle("spotify")
        let cards = AccountCardRules.cards(platforms: ["netease", "qishui", "spotify"],
                                           accounts: ["spotify": "A", "qishui": "B"], visibility: v)
        XCTAssertEqual(cards.map(\.platformID), ["qishui", "spotify", "netease"])
        XCTAssertEqual(cards.map(\.isSignedIn), [true, true, false])
        XCTAssertEqual(cards.map(\.shown), [true, false, true])
        // Signed-out platforms can be deselected too.
        v.toggle("netease")
        let again = AccountCardRules.cards(platforms: ["netease", "qishui", "spotify"],
                                           accounts: ["spotify": "A", "qishui": "B"], visibility: v)
        XCTAssertFalse(again.first { $0.platformID == "netease" }!.shown)
        XCTAssertFalse(AccountCardRules.allHidden(again))
        v.toggle("qishui")
        let none = AccountCardRules.cards(platforms: ["netease", "qishui", "spotify"],
                                          accounts: ["spotify": "A", "qishui": "B"], visibility: v)
        XCTAssertTrue(AccountCardRules.allHidden(none))
        XCTAssertFalse(AccountCardRules.allHidden([]))
        // The visibility the cards show is the one the home pages filter by.
        XCTAssertEqual(v.filter(["netease", "qishui", "spotify"], id: { $0 }), [])
        v.toggle("spotify")
        XCTAssertEqual(v.filter(["netease", "qishui", "spotify"], id: { $0 }), ["spotify"])
    }

    func testAccountCardsKeepOrphanAccounts() {
        let cards = AccountCardRules.cards(platforms: ["netease"], accounts: ["kuwo": "K"], visibility: PlatformVisibility())
        XCTAssertEqual(cards.map(\.platformID), ["kuwo", "netease"])
        let dup = AccountCardRules.cards(platforms: ["netease", "netease"], accounts: [:], visibility: PlatformVisibility())
        XCTAssertEqual(dup.count, 1)
    }

    func testAccountCardTexts() {
        XCTAssertEqual(AccountCardRules.statusLine(nickname: nil, membership: "非会员", refreshing: false), "未登录")
        XCTAssertEqual(AccountCardRules.statusLine(nickname: "", membership: "非会员", refreshing: true), "未登录")
        XCTAssertEqual(AccountCardRules.statusLine(nickname: "Q", membership: "会员状态未知", refreshing: false), "Q · 会员状态未知")
        XCTAssertEqual(AccountCardRules.statusLine(nickname: "Q", membership: "黑胶 VIP", refreshing: true), "Q · 查询中…")
        XCTAssertEqual(AccountCardRules.shortName("汽水音乐"), "汽水")
        XCTAssertEqual(AccountCardRules.shortName("网易云音乐"), "网易云")
        XCTAssertEqual(AccountCardRules.shortName("Spotify"), "Spotify")
        XCTAssertEqual(AccountCardRules.shortName("音乐"), "音乐")
    }

    func testAccountUpdateTracker() {
        var t = AccountUpdateTracker()
        XCTAssertFalse(t.isUpdating)
        let a = t.begin()
        let b = t.begin()
        XCTAssertTrue(t.isUpdating)
        t.end(a)
        XCTAssertTrue(t.isUpdating)
        t.end(b)
        XCTAssertFalse(t.isUpdating)
        t.end(b)
        XCTAssertFalse(t.isUpdating)
        XCTAssertEqual(AccountUpdateTracker.remainingDelay(started: 10, now: 10.3), 0.5, accuracy: 0.0001)
        XCTAssertEqual(AccountUpdateTracker.remainingDelay(started: 10, now: 12), 0)
    }

    func testCapabilitiesFromJSON() {
        let blocks = HomeCapabilities.blocks(from: [
            .object(["slot": .string("madeForYou"), "title": .string("为你打造"), "layout": .string("playlists"), "requiresLogin": .bool(true)]),
            .object(["slot": .string("trending"), "title": .string("近期热播"), "layout": .string("songs")]),
            .object(["title": .string("no slot")]),
        ])
        XCTAssertEqual(blocks.count, 2)
        XCTAssertTrue(blocks[0].requiresLogin)
        XCTAssertTrue(blocks[1].isSongs)
        XCTAssertEqual(HomeCapabilities.modules(from: .array([.string("scenes"), .string(""), .string("radios")])), ["scenes", "radios"])
        XCTAssertNil(HomeCapabilities.modules(from: nil))
    }

    func testCardMetrics() {
        XCTAssertEqual(HomeMetrics.cardWidth(container: 428), 182)
        XCTAssertEqual(HomeMetrics.cardWidth(container: 390), 163)
        XCTAssertEqual(HomeMetrics.cardWidth(container: 320), 140)
        XCTAssertEqual(HomeMetrics.cardWidth(container: 1200), 220)
        XCTAssertEqual(HomeMetrics.collectionRows(count: 8, isAlbum: false), 2)
        XCTAssertEqual(HomeMetrics.collectionRows(count: 8, isAlbum: true), 1)
        XCTAssertEqual(HomeMetrics.collectionRows(count: 4, isAlbum: false), 1)
    }

    func testPlaybackSessionTrim() {
        let items = Array(0..<1000)
        let a = PlaybackSessionRules.trim(items, current: 100, limit: 500)
        XCTAssertEqual(a.items.count, 500)
        XCTAssertEqual(a.items[a.current], 100)
        XCTAssertEqual(a.items.first, 50)
        let b = PlaybackSessionRules.trim(items, current: 990, limit: 500)
        XCTAssertEqual(b.items.count, 500)
        XCTAssertEqual(b.items[b.current], 990)
        XCTAssertEqual(b.items.last, 999)
        let c = PlaybackSessionRules.trim([1, 2, 3], current: 9)
        XCTAssertEqual(c.items, [1, 2, 3])
        XCTAssertEqual(c.current, 2)
        XCTAssertEqual(PlaybackSessionRules.trim([Int](), current: 0).items, [])
    }

    func testResumePosition() {
        XCTAssertEqual(PlaybackSessionRules.resumePosition(saved: 2, duration: 200), 0)
        XCTAssertEqual(PlaybackSessionRules.resumePosition(saved: 80, duration: 200), 80)
        XCTAssertEqual(PlaybackSessionRules.resumePosition(saved: 198, duration: 200), 0)
        XCTAssertEqual(PlaybackSessionRules.resumePosition(saved: 80, duration: 0), 80)
        XCTAssertEqual(PlaybackSessionRules.resumePosition(saved: .nan, duration: 200), 0)
    }
}
