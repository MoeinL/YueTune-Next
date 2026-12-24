import Foundation

// Pure rules behind 推荐 / 探索 (no SwiftUI, unit tested):
// which blocks a platform gets (signed in or signed out), the order the blocks
// of every platform are shown in, when a block is visible, the 专属精选推荐
// cards, the one compact 登录 prompt, and which platforms the user chose to show.

// MARK: - Vocabulary

enum HomeLayoutKind: Hashable, Sendable {
    /// Songs in horizontally paged columns of three.
    case songs
    /// Square playlist / album / radio cards.
    case collections
    /// Chart cards (探索 shows them as columns).
    case charts
    /// Round artist pictures.
    case artists
    /// 听歌模式 tiles (play on tap).
    case scenes
    /// Category chips (open a grid).
    case shelves
    /// Songs by region with area chips.
    case regional
}

enum HomeItemKind: String, Equatable, Sendable {
    case playlist, album, artist
}

enum HomePlacement: Equatable, Sendable {
    case recommend, explore
}

/// How a block gets its content from the plugin.
enum HomeJobSpec: Equatable, Sendable {
    /// One `coda.home@1.getHomeFeed` call fills every `feed:<slot>` block.
    case homeFeed
    /// `coda.home@1.getHomeSongs(area)`.
    case regional
    /// Songs similar to what the user played / liked (`catalog@1.getSimilarSongs`),
    /// or `recommendations@1.getRecommendedSongs`.
    case similar
    /// `coda.home@1.getListeningScenes`.
    case scenes
    /// `explore@1` shelves (探索 shows the first few inline).
    case shelves
    case songs(capability: String, member: String)
    case collections(capability: String, member: String, kind: HomeItemKind, args: [JSONValue], paged: Bool)
}

/// One block a platform contributes to 推荐 or 探索.
struct PlannedSection: Equatable, Sendable {
    var id: String
    var title: String
    var layout: HomeLayoutKind
    var placement: HomePlacement
    /// Position among the blocks of every platform (same kinds sit together).
    var rank: Int
    /// Needs a signed-in account (never planned for a signed-out platform).
    var loginOnly: Bool
    var job: HomeJobSpec
    /// The grid behind 「更多」 (`RemoteGridKind` token), when there is one.
    var more: String?
}

/// What a platform's plugin offers for the home pages.
struct HomeCapabilities: Equatable, Sendable {
    struct Block: Equatable, Sendable {
        var slot: String
        var title: String
        var isSongs: Bool
        var requiresLogin: Bool
    }

    /// `"capability.member"` of every registered function.
    var members: Set<String>
    /// `coda.home@1.modules` (module order), when declared.
    var modules: [String]?
    var blocks: [Block]
    var canLogin: Bool

    init(members: Set<String>, modules: [String]? = nil, blocks: [Block] = [], canLogin: Bool = false) {
        self.members = members
        self.modules = modules
        self.blocks = blocks
        self.canLogin = canLogin
    }

    func has(_ capability: String, _ member: String) -> Bool { members.contains("\(capability).\(member)") }

    /// `coda.home@1.blocks` as declared by the plugin.
    static func blocks(from json: [JSONValue]) -> [Block] {
        json.compactMap { block in
            guard let slot = block["slot"]?.stringValue, !slot.isEmpty else { return nil }
            return Block(slot: slot, title: block["title"]?.stringValue ?? slot,
                         isSongs: block["layout"]?.stringValue == "songs",
                         requiresLogin: block["requiresLogin"]?.boolValue ?? false)
        }
    }

    static func modules(from json: JSONValue?) -> [String]? {
        guard let list = json?.arrayValue else { return nil }
        let names = list.compactMap(\.stringValue).filter { !$0.isEmpty }
        return names.isEmpty ? nil : names
    }
}

// MARK: - Planning

enum HomeFeedPlanner {
    /// Order of block kinds across platforms (the original groups same kinds:
    /// 听歌模式, song blocks, 电台, 为你打造, 推荐歌单, 新碟上架, 推荐歌手).
    static func rank(for token: String, isSongs: Bool) -> Int {
        switch token {
        case "scenes": return 0
        case "similarSongs": return 10
        case "similar": return 11
        case "guessYouLike", "recommendedSongs": return 12
        case "trending": return 20
        case "newSongs": return 25
        case "regional": return 30
        case "radios": return 40
        case "madeForYou": return 50
        case "dailyLists": return 55
        case "playlists", "recommendedLists": return 60
        case "radar": return 65
        case "albums", "newAlbums": return 70
        case "artists", "topArtists": return 80
        default: return isSongs ? 35 : 67
        }
    }

    /// Module order when the plugin declares none (GUIDE: 相似歌曲, every block, 新碟, 热门歌手).
    static func defaultModules(_ caps: HomeCapabilities) -> [String] {
        ["similar"] + caps.blocks.map(\.slot) + ["albums", "artists"]
    }

    static func canBuildSimilar(_ caps: HomeCapabilities) -> Bool {
        if caps.has("recommendations@1", "getRecommendedSongs") { return true }
        return caps.has("catalog@1", "getSimilarSongs")
            && (caps.has("library@1", "getRecentSongs") || caps.has("library@1", "getLikedSongs"))
    }

    /// Blocks of 推荐 for one platform. Signed out, only blocks that work without
    /// an account are planned (personal ones — 每日推荐, 私人 FM, 听歌模式, 电台,
    /// 雷达, 相似推荐, blocks marked `requiresLogin` — are left out).
    static func recommend(_ caps: HomeCapabilities, loggedIn: Bool) -> [PlannedSection] {
        var out: [PlannedSection] = []
        func add(_ s: PlannedSection) {
            guard !out.contains(where: { $0.id == s.id }) else { return }
            out.append(s)
        }
        let hasHome = caps.has("coda.home@1", "getHomeFeed") || caps.has("coda.home@1", "getHomeSongs")
            || caps.has("coda.home@1", "getListeningScenes")

        if hasHome {
            let tokens = caps.modules ?? defaultModules(caps)
            for token in tokens {
                switch token {
                case "similar":
                    if canBuildSimilar(caps) {
                        add(PlannedSection(id: "similar", title: "根据你喜爱的歌曲推荐", layout: .songs, placement: .recommend,
                                           rank: rank(for: "similar", isSongs: true), loginOnly: true, job: .similar))
                    }
                case "scenes":
                    if caps.has("coda.home@1", "getListeningScenes") {
                        add(PlannedSection(id: "scenes", title: "听歌模式", layout: .scenes, placement: .recommend,
                                           rank: rank(for: "scenes", isSongs: false), loginOnly: true, job: .scenes))
                    }
                case "albums":
                    if caps.has("coda.browse@1", "getNewAlbums") { add(newAlbums(placement: .recommend)) }
                case "artists":
                    if caps.has("coda.browse@1", "getTopArtists") { add(topArtists(title: "推荐歌手", placement: .recommend)) }
                default:
                    guard let block = caps.blocks.first(where: { $0.slot == token }) else { continue }
                    if block.slot == "regional", caps.has("coda.home@1", "getHomeSongs") {
                        add(PlannedSection(id: "regional", title: block.title, layout: .regional, placement: .recommend,
                                           rank: rank(for: "regional", isSongs: true), loginOnly: block.requiresLogin, job: .regional))
                    } else if caps.has("coda.home@1", "getHomeFeed") {
                        // Radios play through getSceneFeed, which needs an account on platforms that sign in.
                        let radioNeedsLogin = block.slot == "radios" && caps.canLogin
                        add(PlannedSection(id: "feed:\(block.slot)", title: block.title,
                                           layout: block.isSongs ? .songs : .collections, placement: .recommend,
                                           rank: rank(for: block.slot, isSongs: block.isSongs),
                                           loginOnly: block.requiresLogin || radioNeedsLogin, job: .homeFeed))
                    }
                }
            }
        } else {
            // No home capability: build 推荐 from the recommendation members.
            if caps.has("recommendations@1", "getRecommendedSongs") {
                add(PlannedSection(id: "recommendedSongs", title: "猜你喜欢", layout: .songs, placement: .recommend,
                                   rank: rank(for: "recommendedSongs", isSongs: true), loginOnly: true,
                                   job: .songs(capability: "recommendations@1", member: "getRecommendedSongs")))
            }
            if caps.has("recommendations@1", "getRecommendedCollections") { add(recommendedLists()) }
        }

        if loggedIn {
            if caps.has("coda.browse@1", "getDailyCollections") {
                add(PlannedSection(id: "dailyLists", title: "今日歌单", layout: .collections, placement: .recommend,
                                   rank: rank(for: "dailyLists", isSongs: false), loginOnly: true,
                                   job: .collections(capability: "coda.browse@1", member: "getDailyCollections",
                                                     kind: .playlist, args: [], paged: false),
                                   more: "dailyCollections"))
            }
            if caps.has("coda.browse@1", "getRadarPlaylists") {
                add(PlannedSection(id: "radar", title: "雷达歌单", layout: .collections, placement: .recommend,
                                   rank: rank(for: "radar", isSongs: false), loginOnly: true,
                                   job: .collections(capability: "coda.browse@1", member: "getRadarPlaylists",
                                                     kind: .playlist, args: [], paged: false),
                                   more: "radar"))
            }
        }

        var planned = out.filter { loggedIn || !$0.loginOnly }

        // Signed out with no playable list left: fall back to the public 推荐歌单.
        if !loggedIn, caps.has("recommendations@1", "getRecommendedCollections"),
           !planned.contains(where: { $0.layout == .collections && $0.rank == rank(for: "playlists", isSongs: false) }) {
            planned.append(recommendedLists())
        }
        return planned
    }

    /// Blocks of 探索 for one platform (the catalog), skipping what 推荐 already shows.
    static func explore(_ caps: HomeCapabilities, loggedIn: Bool, recommendIDs: Set<String>) -> [PlannedSection] {
        var out: [PlannedSection] = []
        if caps.has("coda.charts@1", "getToplists") {
            out.append(PlannedSection(id: "charts", title: "排行榜", layout: .charts, placement: .explore, rank: 0,
                                      loginOnly: false,
                                      job: .collections(capability: "coda.charts@1", member: "getToplists",
                                                        kind: .playlist, args: [], paged: false),
                                      more: "charts"))
        }
        if caps.has("explore@1", "getSectionItems") {
            out.append(PlannedSection(id: "shelves", title: "歌单广场", layout: .shelves, placement: .explore, rank: 10,
                                      loginOnly: false, job: .shelves))
        }
        if caps.has("coda.browse@1", "getHighQualityPlaylists") {
            out.append(PlannedSection(id: "highQuality", title: "精品歌单", layout: .collections, placement: .explore, rank: 20,
                                      loginOnly: false,
                                      job: .collections(capability: "coda.browse@1", member: "getHighQualityPlaylists",
                                                        kind: .playlist, args: [.string("全部"), .number(18), .number(0)], paged: true),
                                      more: "highQuality"))
        }
        if caps.has("coda.browse@1", "getNewAlbums"), !recommendIDs.contains("newAlbums") {
            var s = newAlbums(placement: .explore)
            s.rank = 30
            out.append(s)
        }
        if caps.has("coda.browse@1", "getTopArtists"), !recommendIDs.contains("topArtists") {
            var s = topArtists(title: "热门歌手", placement: .explore)
            s.rank = 40
            out.append(s)
        }
        if caps.has("coda.home@1", "getHomeSongs"), !recommendIDs.contains("regional") {
            out.append(PlannedSection(id: "regional", title: "新歌速递", layout: .regional, placement: .explore, rank: 50,
                                      loginOnly: false, job: .regional))
        }
        return out.filter { loggedIn || !$0.loginOnly }
    }

    private static func newAlbums(placement: HomePlacement) -> PlannedSection {
        PlannedSection(id: "newAlbums", title: "新碟上架", layout: .collections, placement: placement,
                       rank: rank(for: "albums", isSongs: false), loginOnly: false,
                       job: .collections(capability: "coda.browse@1", member: "getNewAlbums",
                                         kind: .album, args: [.number(18), .number(0)], paged: false),
                       more: "newAlbums")
    }

    private static func topArtists(title: String, placement: HomePlacement) -> PlannedSection {
        PlannedSection(id: "topArtists", title: title, layout: .artists, placement: placement,
                       rank: rank(for: "artists", isSongs: false), loginOnly: false,
                       job: .collections(capability: "coda.browse@1", member: "getTopArtists",
                                         kind: .artist, args: [.number(30)], paged: false),
                       more: "topArtists")
    }

    private static func recommendedLists() -> PlannedSection {
        PlannedSection(id: "recommendedLists", title: "推荐歌单", layout: .collections, placement: .recommend,
                       rank: rank(for: "recommendedLists", isSongs: false), loginOnly: false,
                       job: .collections(capability: "recommendations@1", member: "getRecommendedCollections",
                                         kind: .playlist, args: [.number(18)], paged: false),
                       more: "recommended")
    }
}

// MARK: - Ordering across platforms

enum HomeOrdering {
    struct Entry<Section> {
        var platform: Int
        var index: Int
        var rank: Int
        var section: Section
    }

    /// Every platform's blocks in one list: by kind rank, then platform order,
    /// then the platform's own order. `rank` reads a block's rank.
    static func merge<Section>(_ perPlatform: [[Section]], rank: (Section) -> Int) -> [Entry<Section>] {
        var all: [Entry<Section>] = []
        for (p, sections) in perPlatform.enumerated() {
            for (i, s) in sections.enumerated() {
                all.append(Entry(platform: p, index: i, rank: rank(s), section: s))
            }
        }
        return all.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.platform != b.platform { return a.platform < b.platform }
            return a.index < b.index
        }
    }
}

extension HomeOrdering.Entry: Equatable where Section: Equatable {}

// MARK: - Visibility

enum HomeVisibility {
    enum State: Equatable {
        case loading
        case loaded(hasContent: Bool)
        case authRequired
        case failed
    }

    /// Loading blocks show a skeleton; loaded blocks only with content; blocks
    /// that failed or need an account disappear silently; login-only blocks are
    /// never shown signed out.
    static func isVisible(_ state: State, loginOnly: Bool, loggedIn: Bool) -> Bool {
        if loginOnly && !loggedIn { return false }
        switch state {
        case .loading: return true
        case .loaded(let hasContent): return hasContent
        case .authRequired, .failed: return false
        }
    }
}

/// Platforms whose signed-out home produced nothing (every block needed an
/// account). They are skipped while signed out so 推荐 does not flash
/// skeletons that then vanish; a pull to refresh tries them again.
struct AnonymousHomeMemory: Codable, Equatable {
    private(set) var unsupported: Set<String> = []

    /// Records the outcome once every block of a signed-out platform settled.
    mutating func record(platform: String, producedContent: Bool, authFailures: Int) {
        if producedContent {
            unsupported.remove(platform)
        } else if authFailures > 0 {
            unsupported.insert(platform)
        }
    }

    func skipsSignedOut(_ platform: String) -> Bool { unsupported.contains(platform) }

    mutating func forget(_ platform: String) { unsupported.remove(platform) }
}

// MARK: - 专属精选推荐

enum FeaturedRule {
    enum Kind: String, Equatable, Sendable {
        /// 每日推荐 (`dailyTitle`).
        case daily
        /// 连续推荐: 私人 FM / 私人漫游 / 「平台」推荐.
        case mix
        /// The first 推荐歌单 / 为你打造 list.
        case playlist
    }

    /// Big cards a platform puts in the carousel: personal, so signed in only.
    static func cards(_ caps: HomeCapabilities, loggedIn: Bool, hasFeaturedPlaylist: Bool) -> [Kind] {
        guard loggedIn else { return [] }
        var kinds: [Kind] = []
        if caps.has("recommendations@1", "getPersonalFm") { kinds.append(.mix) }
        if caps.has("recommendations@1", "getDailySongs") { kinds.append(.daily) }
        if hasFeaturedPlaylist { kinds.append(.playlist) }
        return kinds
    }

    /// Title of the 连续推荐 card: 网易云 calls it 私人漫游, others 「平台」推荐.
    static func mixTitle(sourceID: String, shortName: String) -> String {
        if sourceID == "netease" { return "私人漫游" }
        let name = shortName.trimmingCharacters(in: .whitespaces)
        guard let last = name.unicodeScalars.last else { return "私人推荐" }
        let latin = last.isASCII && CharacterSet.alphanumerics.contains(last)
        return latin ? "\(name) 推荐" : "\(name)推荐"
    }

    static let mixKicker = "连续推荐"
    static let mixDetail = "根据你的口味，一首接一首"
}

// MARK: - 登录 prompt

enum LoginPromptRule {
    /// Hidden for two weeks after the user closes it.
    static let snooze: TimeInterval = 14 * 24 * 3600

    /// One compact prompt under the greeting, only when no platform is signed in.
    static func shouldShow(loginablePlatforms: Int, signedInPlatforms: Int, dismissedAt: Date?, now: Date) -> Bool {
        guard loginablePlatforms > 0, signedInPlatforms == 0 else { return false }
        if let dismissedAt, now.timeIntervalSince(dismissedAt) < snooze { return false }
        return true
    }
}

// MARK: - Which platforms show

/// Platforms the user turned off by tapping their account card in 设置
/// (green ✓ shown, — hidden). Hidden platforms leave 推荐, 探索 and 音乐库.
struct PlatformVisibility: Codable, Equatable {
    private(set) var hidden: Set<String> = []

    func isShown(_ id: String) -> Bool { !hidden.contains(id) }

    mutating func toggle(_ id: String) {
        if hidden.contains(id) { hidden.remove(id) } else { hidden.insert(id) }
    }

    mutating func setShown(_ id: String, _ shown: Bool) {
        if shown { hidden.remove(id) } else { hidden.insert(id) }
    }

    func filter<T>(_ items: [T], id: (T) -> String) -> [T] { items.filter { isShown(id($0)) } }
}

// MARK: - Card size

enum HomeMetrics {
    static let margin: Double = 20
    static let spacing: Double = 16
    /// How much of the third card peeks in at the edge.
    static let peek: Double = 28

    /// Two cards and a peek of the third across the page, within sensible bounds.
    static func cardWidth(container: Double) -> Double {
        guard container.isFinite, container > 0 else { return 176 }
        let w = (container - margin - spacing - peek) / 2
        return min(max(w, 140), 220)
    }

    /// Two rows of cards when there are enough to fill them.
    static func collectionRows(count: Int, isAlbum: Bool) -> Int {
        (!isAlbum && count >= 6) ? 2 : 1
    }
}

// MARK: - 设置 → 账号管理 cards

/// One card of 设置 → 账号管理. Tapping a card only selects (✓) or deselects (—)
/// the platform for 推荐 / 探索 / 音乐库, like the original; signing in happens
/// only through 登录账号. Signed-out platforms keep a card so they can be
/// deselected too.
struct AccountCardEntry: Equatable, Identifiable {
    let platformID: String
    /// The account the card shows (the active one), nil when not signed in.
    let accountID: String?
    let shown: Bool

    var id: String { platformID }
    var isSignedIn: Bool { accountID != nil }
}

enum AccountCardRules {
    /// Cards in display order: signed-in platforms first, then the rest, each
    /// group in plugin order. `platforms` are the loginable platforms in plugin
    /// order; `accounts` maps a platform to its card's account. Platforms that
    /// only appear in `accounts` (plugin gone or disabled) come after the
    /// signed-in plugin platforms so their account can still be managed.
    static func cards(platforms: [String], accounts: [String: String], visibility: PlatformVisibility) -> [AccountCardEntry] {
        var order: [String] = []
        var seen = Set<String>()
        for id in platforms where seen.insert(id).inserted { order.append(id) }
        for id in accounts.keys.sorted() where seen.insert(id).inserted { order.append(id) }
        let entries = order.map { AccountCardEntry(platformID: $0, accountID: accounts[$0], shown: visibility.isShown($0)) }
        return entries.filter(\.isSignedIn) + entries.filter { !$0.isSignedIn }
    }

    /// Second line of a card: 未登录 · nickname · 查询中… · nickname · membership.
    static func statusLine(nickname: String?, membership: String, refreshing: Bool) -> String {
        guard let nickname, !nickname.isEmpty else { return "未登录" }
        return "\(nickname) · \(refreshing ? "查询中…" : membership)"
    }

    /// Short name for the platform picker of 添加音乐平台账号 (汽水音乐 → 汽水).
    static func shortName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasSuffix("音乐"), trimmed.count > 2 else { return trimmed }
        return String(trimmed.dropLast(2))
    }

    /// Whether every card is deselected (推荐 then shows 无内容).
    static func allHidden(_ cards: [AccountCardEntry]) -> Bool {
        !cards.isEmpty && cards.allSatisfy { !$0.shown }
    }
}

/// The 「正在更新账号…」 row under 登录账号 / 导出 / 导入: shown while any
/// toggle's follow-up work runs, and at least `minimumVisible` seconds so it
/// does not flash.
struct AccountUpdateTracker: Equatable {
    static let minimumVisible: Double = 0.8
    private(set) var pending: Set<Int> = []
    private var next = 0

    var isUpdating: Bool { !pending.isEmpty }

    mutating func begin() -> Int {
        next += 1
        pending.insert(next)
        return next
    }

    mutating func end(_ token: Int) { pending.remove(token) }

    /// How much longer to wait before ending an update that started at `started`.
    static func remainingDelay(started: Double, now: Double) -> Double {
        max(0, minimumVisible - (now - started))
    }
}
