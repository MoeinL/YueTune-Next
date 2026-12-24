import Foundation
import Observation

/// One block of 推荐 or 探索, with its content.
struct HomeSection: Identifiable {
    typealias Layout = HomeLayoutKind

    var id: String
    var title: String
    var layout: Layout
    var placement: HomePlacement
    var rank: Int
    var loginOnly: Bool
    var job: HomeJobSpec
    var state: OnlineLoadState = .loading
    var songs: [RemoteSong] = []
    var collections: [RemoteCollection] = []
    var scenes: [JSONValue] = []
    var shelves: [HomeShelf] = []
    /// The page behind 「更多」.
    var more: OnlineRoute?
    /// First songs of each chart (排行榜 on 探索), by collection id.
    var chartSongs: [String: [RemoteSong]] = [:]

    init(planned p: PlannedSection, sourceID: String) {
        id = p.id
        title = p.title
        layout = p.layout
        placement = p.placement
        rank = p.rank
        loginOnly = p.loginOnly
        job = p.job
        more = p.more.flatMap { HomeSection.gridKind($0) }.map { OnlineRoute.grid(sourceID: sourceID, kind: $0, title: p.title) }
    }

    var hasContent: Bool { !songs.isEmpty || !collections.isEmpty || !scenes.isEmpty || !shelves.isEmpty }

    var visibilityState: HomeVisibility.State {
        switch state {
        case .idle, .loading: return .loading
        case .loaded: return .loaded(hasContent: hasContent)
        case .authRequired: return .authRequired
        case .failed: return .failed
        }
    }

    static func gridKind(_ token: String) -> RemoteGridKind? {
        switch token {
        case "charts": return .charts
        case "newAlbums": return .newAlbums
        case "topArtists": return .topArtists
        case "recommended": return .recommended
        case "radar": return .radar
        case "dailyCollections": return .dailyCollections
        case "highQuality": return .highQuality
        default: return nil
        }
    }
}

struct HomeShelf: Identifiable, Hashable {
    var id: String
    var title: String
}

/// The big cards (每日推荐, 连续推荐) of a platform.
struct HomeHero: Equatable {
    var dailyTitle = "每日推荐"
    var dailyNote: String?
    var daily: OnlineLoadState = .idle
    var dailySongs: [RemoteSong] = []
    var hasDaily = false
    var hasFM = false
    var fm: OnlineLoadState = .idle
    var fmCover: URL?
}

/// Region chips of `coda.home@1.getHomeSongs`.
enum HomeRegion: Int, CaseIterable, Identifiable {
    case all = 0, chinese = 7, western = 96, japanese = 8, korean = 16
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .chinese: return "华语"
        case .western: return "欧美"
        case .japanese: return "日本"
        case .korean: return "韩国"
        }
    }
}

/// Everything 推荐 and 探索 show for one platform, loaded through its plugin.
@MainActor
@Observable
final class PlatformHomeFeed {
    let sourceID: String
    private(set) var sections: [HomeSection] = []
    private(set) var hero = HomeHero()
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    private(set) var pluginMissing = false
    /// Whether the feed was planned for a signed-in account.
    private(set) var loggedIn = false
    private(set) var capabilities = HomeCapabilities(members: [])
    var region: HomeRegion = .all
    /// Active account when the feed was loaded (reload after sign-in changes).
    @ObservationIgnored private(set) var accountKey: UUID?
    @ObservationIgnored private var generation = 0

    init(sourceID: String) { self.sourceID = sourceID }

    private func visible(_ placement: HomePlacement) -> [HomeSection] {
        sections.filter { section in
            guard section.placement == placement else { return false }
            if section.layout == .regional, section.state == .loaded, region != .all { return true }
            return HomeVisibility.isVisible(section.visibilityState, loginOnly: section.loginOnly, loggedIn: loggedIn)
        }
    }

    var recommendSections: [HomeSection] { visible(.recommend) }
    var exploreSections: [HomeSection] { visible(.explore) }

    /// Every block has an outcome (loaded, failed or needs an account).
    var isSettled: Bool { !isLoading && !sections.contains { $0.state.isLoading } }

    /// The list shown as the 推荐歌单 card of 专属精选推荐 (为你打造 / 推荐歌单).
    var featuredPlaylist: RemoteCollection? {
        let candidates = sections.filter { $0.placement == .recommend && $0.layout == .collections && ($0.rank == 50 || $0.rank == 60) }
            .sorted { $0.rank < $1.rank }
        return candidates.lazy.compactMap { $0.collections.first { !$0.isRadio } }.first
    }

    var featuredCards: [FeaturedRule.Kind] {
        FeaturedRule.cards(capabilities, loggedIn: loggedIn, hasFeaturedPlaylist: featuredPlaylist != nil)
    }

    func loadIfNeeded() async {
        let account = AccountStore.shared.activeAccount(for: sourceID)?.id
        if isLoading && account == accountKey { return }
        if loadedAt == nil || account != accountKey || (loadedAt.map { Date().timeIntervalSince($0) > 1800 } ?? true) {
            await load(refresh: false)
        }
    }

    static func capabilities(of client: PluginSourceClient, canLogin: Bool) -> HomeCapabilities {
        var members: Set<String> = []
        for (cap, d) in client.descriptor?.capabilities ?? [:] {
            for f in d.functions { members.insert("\(cap).\(f)") }
        }
        return HomeCapabilities(members: members,
                                modules: HomeCapabilities.modules(from: client.constant("coda.home@1", "modules")),
                                blocks: HomeCapabilities.blocks(from: client.homeBlocks),
                                canLogin: canLogin)
    }

    func load(refresh: Bool) async {
        generation += 1
        let gen = generation
        accountKey = AccountStore.shared.activeAccount(for: sourceID)?.id
        guard let client = PluginManager.shared.client(for: sourceID) else {
            pluginMissing = true
            sections = []
            return
        }
        pluginMissing = false
        isLoading = true
        let signedIn = accountKey != nil
        let caps = Self.capabilities(of: client, canLogin: PluginManager.shared.platform(sourceID)?.canLogin ?? false)
        let recommend = HomeFeedPlanner.recommend(caps, loggedIn: signedIn)
        let explore = HomeFeedPlanner.explore(caps, loggedIn: signedIn, recommendIDs: Set(recommend.map(\.id)))
        let planned = (recommend + explore).map { HomeSection(planned: $0, sourceID: sourceID) }

        if refresh && signedIn == loggedIn {
            // Pull to refresh: keep what is on screen until new content arrives.
            let old = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var next = planned.map { fresh in
                guard let previous = old[fresh.id], previous.hasContent else { return fresh }
                var kept = previous
                kept.title = fresh.title
                kept.more = fresh.more
                kept.rank = fresh.rank
                return kept
            }
            // Inline 歌单广场 shelves stay until their refresh arrives.
            let shelves = sections.filter { $0.id.hasPrefix("shelf:") && $0.hasContent }
            if !shelves.isEmpty, let anchor = next.firstIndex(where: { $0.job == .shelves }) {
                next.insert(contentsOf: shelves, at: anchor)
            }
            sections = next
        } else {
            sections = planned
        }
        loggedIn = signedIn
        capabilities = caps

        var newHero = HomeHero()
        newHero.dailyTitle = client.constant("coda.home@1", "dailyTitle")?.stringValue
            ?? client.constant("recommendations@1", "dailyTitle")?.stringValue ?? "每日推荐"
        newHero.dailyNote = client.constant("recommendations@1", "dailyRefreshNote")?.stringValue
        newHero.hasDaily = signedIn && caps.has("recommendations@1", "getDailySongs")
        newHero.hasFM = signedIn && caps.has("recommendations@1", "getPersonalFm")
        if newHero.hasDaily {
            newHero.daily = .loading
            if refresh, !hero.dailySongs.isEmpty { newHero.dailySongs = hero.dailySongs; newHero.daily = .loaded }
        }
        if refresh { newHero.fmCover = hero.fmCover }
        hero = newHero

        await withTaskGroup(of: Void.self) { group in
            if newHero.hasDaily {
                group.addTask { await self.runDaily(client: client, gen: gen) }
            }
            if sections.contains(where: { $0.job == .homeFeed }) {
                group.addTask { await self.runHomeFeed(client: client, gen: gen, refresh: refresh) }
            }
            for section in sections where section.job != .homeFeed && !section.id.hasPrefix("shelf:") {
                let id = section.id
                let job = section.job
                group.addTask { await self.run(job, id: id, client: client, gen: gen) }
            }
        }
        guard gen == generation else { return }
        isLoading = false
        loadedAt = Date()
        if !signedIn {
            let produced = sections.contains { $0.state == .loaded && $0.hasContent }
            let auth = sections.filter { $0.state.needsLogin }.count
            HomeFeedStore.shared.recordAnonymous(sourceID, producedContent: produced, authFailures: auth)
        }
    }

    func loadRegion(_ region: HomeRegion) async {
        self.region = region
        guard let client = PluginManager.shared.client(for: sourceID) else { return }
        update("regional") { $0.state = .loading; $0.songs = [] }
        do {
            let songs = try await client.homeSongs(area: region.rawValue)
            guard self.region == region else { return }
            update("regional") { $0.songs = Array(songs.prefix(60)); $0.state = .loaded }
        } catch {
            update("regional") { $0.state = error.onlineState }
        }
    }

    // MARK: Running

    private func runDaily(client: PluginSourceClient, gen: Int) async {
        do {
            let songs = try await client.dailySongs()
            guard gen == generation else { return }
            hero.dailySongs = songs
            hero.daily = .loaded
        } catch {
            guard gen == generation else { return }
            hero.daily = error.onlineState
        }
    }

    private func runHomeFeed(client: PluginSourceClient, gen: Int, refresh: Bool) async {
        let ids = sections.filter { $0.job == .homeFeed }.map(\.id)
        do {
            let feed = try await client.homeFeed(refresh: refresh)
            guard gen == generation else { return }
            let object = feed.objectValue ?? [:]
            for id in ids {
                let slot = String(id.dropFirst("feed:".count))
                update(id) { section in
                    self.fill(&section, with: object[slot] ?? .array([]), isSongs: section.layout == .songs)
                    section.state = .loaded
                }
            }
        } catch {
            guard gen == generation else { return }
            for id in ids { update(id) { $0.state = error.onlineState } }
        }
    }

    private func run(_ job: HomeJobSpec, id: String, client: PluginSourceClient, gen: Int) async {
        do {
            switch job {
            case .homeFeed:
                return
            case .regional:
                let songs = try await client.homeSongs(area: region.rawValue)
                guard gen == generation else { return }
                update(id) { $0.songs = Array(songs.prefix(60)); $0.state = .loaded }
            case .similar:
                let songs = try await similarSongs(client: client)
                guard gen == generation else { return }
                update(id) { $0.songs = songs; $0.state = .loaded }
            case .songs(let capability, let member):
                let value = try await client.call(capability, member)
                guard gen == generation else { return }
                update(id) { self.fill(&$0, with: value, isSongs: true); $0.state = .loaded }
            case .collections(let capability, let member, let kind, let args, let paged):
                let value = try await client.call(capability, member, args)
                guard gen == generation else { return }
                let k = RemoteCollection.Kind(rawValue: kind.rawValue) ?? .playlist
                update(id) { section in
                    section.collections = Self.collections(paged ? (value["items"] ?? value) : value, kind: k, sourceID: client.sourceID)
                    section.state = .loaded
                }
                if id == "charts" { await loadChartPreviews(client: client, gen: gen) }
            case .scenes:
                let scenes = try await client.listeningScenes()
                guard gen == generation else { return }
                update(id) { $0.scenes = scenes; $0.state = .loaded }
            case .shelves:
                try await runShelves(id: id, client: client, gen: gen)
            }
        } catch {
            guard gen == generation else { return }
            update(id) { $0.state = error.onlineState }
        }
    }

    /// 根据你喜爱的歌曲推荐: songs similar to one the user played recently (or liked).
    private func similarSongs(client: PluginSourceClient) async throws -> [RemoteSong] {
        if client.supports("recommendations@1", "getRecommendedSongs") {
            return try await client.recommendedSongs()
        }
        var seeds: [RemoteSong] = []
        if client.supports("library@1", "getRecentSongs") {
            seeds = (try? await client.recentSongs(limit: 20)) ?? []
        }
        if seeds.isEmpty, client.supports("library@1", "getLikedSongs") {
            seeds = Array(try await client.likedSongs().prefix(20))
        }
        guard let seed = seeds.prefix(5).randomElement() else { return [] }
        let songs = try await client.similarSongs(seed.pluginShape, limit: 30)
        return songs.filter { $0.songID != seed.songID }
    }

    private func runShelves(id: String, client: PluginSourceClient, gen: Int) async throws {
        let shelves = try await client.shelves()
        guard gen == generation else { return }
        let list = shelves.compactMap { s -> HomeShelf? in
            guard let id = s["id"]?.stringValue, let title = s["title"]?.stringValue else { return nil }
            return HomeShelf(id: id, title: title)
        }
        // The first shelves are shown inline on 探索; the rest stay as chips.
        let inline = Array(list.prefix(Self.inlineShelfCount))
        update(id) {
            $0.shelves = Array(list.dropFirst(Self.inlineShelfCount))
            $0.title = inline.isEmpty ? "歌单广场" : "更多分类"
            $0.state = .loaded
        }
        if let anchor = sections.firstIndex(where: { $0.id == id }) {
            let base = sections[anchor]
            let fresh = inline.filter { shelf in !sections.contains { $0.id == "shelf:\(shelf.id)" } }.map { shelf -> HomeSection in
                var s = HomeSection(planned: PlannedSection(id: "shelf:\(shelf.id)", title: shelf.title, layout: .collections,
                                                            placement: .explore, rank: base.rank, loginOnly: base.loginOnly,
                                                            job: .shelves), sourceID: sourceID)
                s.more = .grid(sourceID: sourceID, kind: .shelf(shelf.id), title: shelf.title)
                return s
            }
            sections.insert(contentsOf: fresh, at: anchor)
        }
        await withTaskGroup(of: Void.self) { group in
            for shelf in inline {
                group.addTask { await self.loadShelf(shelf, client: client, gen: gen) }
            }
        }
    }

    static let inlineShelfCount = 6
    static let chartPreviewCount = 4

    private func loadShelf(_ shelf: HomeShelf, client: PluginSourceClient, gen: Int) async {
        let id = "shelf:\(shelf.id)"
        do {
            let page = try await client.sectionItems(shelf.id, offset: 0, limit: 6)
            guard gen == generation else { return }
            update(id) { $0.collections = page.items; $0.state = .loaded }
        } catch {
            guard gen == generation else { return }
            update(id) { $0.state = error.onlineState }
        }
    }

    /// Loads the first songs of the first few charts for the 排行榜 columns.
    private func loadChartPreviews(client: PluginSourceClient, gen: Int) async {
        guard let charts = sections.first(where: { $0.id == "charts" })?.collections.prefix(Self.chartPreviewCount),
              !charts.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for chart in charts {
                group.addTask {
                    guard let detail = try? await client.playlistDetail(chart.json) else { return }
                    let songs = detail.1
                    await MainActor.run {
                        guard gen == self.generation else { return }
                        self.update("charts") { $0.chartSongs[chart.id] = Array(songs.prefix(10)) }
                    }
                }
            }
        }
    }

    private func fill(_ section: inout HomeSection, with value: JSONValue, isSongs: Bool) {
        let items = value.arrayValue ?? value["items"]?.arrayValue ?? []
        if isSongs {
            section.songs = items.compactMap { RemoteSong(sourceID: sourceID, json: $0["song"] ?? $0) }
        } else {
            section.collections = items.compactMap { item in
                guard item["id"]?.stringValue?.isEmpty == false else { return nil }
                return RemoteCollection(sourceID: sourceID, kind: .playlist, json: item)
            }
        }
    }

    nonisolated static func collections(_ value: JSONValue, kind: RemoteCollection.Kind, sourceID: String) -> [RemoteCollection] {
        (value.arrayValue ?? value["items"]?.arrayValue ?? []).compactMap { item in
            guard item["id"]?.stringValue?.isEmpty == false else { return nil }
            return RemoteCollection(sourceID: sourceID, kind: kind, json: item)
        }
    }

    private func update(_ id: String, _ change: (inout HomeSection) -> Void) {
        guard let i = sections.firstIndex(where: { $0.id == id }) else { return }
        change(&sections[i])
    }

    // MARK: FM

    /// Plays 私人 FM: a few batches, deduplicated.
    func playFM(player: PlayerService) async {
        guard let client = PluginManager.shared.client(for: sourceID) else { return }
        hero.fm = .loading
        var songs: [RemoteSong] = []
        var lastError: Error?
        for _ in 0..<3 {
            do {
                let batch = try await client.personalFM()
                let known = Set(songs.map(\.id))
                songs += batch.filter { !known.contains($0.id) }
                if songs.count >= 6 { break }
            } catch {
                lastError = error
                break
            }
        }
        if songs.isEmpty {
            hero.fm = lastError?.onlineState ?? .failed("没有拿到歌曲")
            if let lastError { PluginUI.shared.toast(lastError.isAuthRequired ? "需要重新登录" : lastError.localizedDescription) }
            return
        }
        hero.fm = .loaded
        hero.fmCover = songs.first?.coverURL
        player.playRemote(songs, startAt: 0, shuffled: false)
    }
}

/// Platforms the user turned off by tapping their account card in 设置.
@MainActor
@Observable
final class PlatformVisibilityStore {
    static let shared = PlatformVisibilityStore()
    private static let key = "platforms.visibility"

    private(set) var visibility: PlatformVisibility {
        didSet {
            if let data = try? JSONEncoder().encode(visibility) { UserDefaults.standard.set(data, forKey: Self.key) }
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(PlatformVisibility.self, from: data) {
            visibility = saved
        } else {
            visibility = PlatformVisibility()
        }
    }

    func isShown(_ id: String) -> Bool { visibility.isShown(id) }

    func toggle(_ id: String) {
        visibility.toggle(id)
        AppLog.shared.add(.info, LogCategory.settings, "平台\(id)：\(visibility.isShown(id) ? "显示" : "隐藏")于推荐和音乐库")
    }
}

/// Holds one feed per platform for the session.
@MainActor
@Observable
final class HomeFeedStore {
    static let shared = HomeFeedStore()
    @ObservationIgnored private var feeds: [String: PlatformHomeFeed] = [:]
    private static let anonymousKey = "home.anonymousUnsupported"

    /// Platforms whose signed-out home had nothing (skipped until a pull to refresh).
    private(set) var anonymous: AnonymousHomeMemory {
        didSet {
            if let data = try? JSONEncoder().encode(anonymous) { UserDefaults.standard.set(data, forKey: Self.anonymousKey) }
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.anonymousKey),
           let saved = try? JSONDecoder().decode(AnonymousHomeMemory.self, from: data) {
            anonymous = saved
        } else {
            anonymous = AnonymousHomeMemory()
        }
    }

    func feed(_ sourceID: String) -> PlatformHomeFeed {
        if let f = feeds[sourceID] { return f }
        let f = PlatformHomeFeed(sourceID: sourceID)
        feeds[sourceID] = f
        return f
    }

    func recordAnonymous(_ sourceID: String, producedContent: Bool, authFailures: Int) {
        var memory = anonymous
        memory.record(platform: sourceID, producedContent: producedContent, authFailures: authFailures)
        if memory != anonymous { anonymous = memory }
    }

    /// Loads (or refreshes) every platform's feed at once (推荐 and 探索 share them).
    func loadAll(_ platforms: [PlatformSource], refresh: Bool) async {
        let list = platforms.map { feed($0.id) }
        await withTaskGroup(of: Void.self) { group in
            for f in list {
                group.addTask {
                    if refresh { await f.load(refresh: true) } else { await f.loadIfNeeded() }
                }
            }
        }
    }

    /// Platforms whose plugin offers anything for the home pages and that the user shows.
    static func homePlatforms(_ plugins: PluginManager) -> [PlatformSource] {
        let visibility = PlatformVisibilityStore.shared
        return plugins.platformSources.filter { source in
            guard source.mode == .enabled, let d = source.descriptor, visibility.isShown(source.id) else { return false }
            return d.has("coda.home@1") || d.has("recommendations@1") || d.has("coda.charts@1")
                || d.has("coda.browse@1") || d.has("explore@1")
        }
    }

    /// The platforms 推荐 / 探索 show now: signed-in ones always; signed-out ones
    /// unless their home needed an account for everything last time.
    func shownPlatforms(_ plugins: PluginManager, accounts: AccountStore) -> [PlatformSource] {
        Self.homePlatforms(plugins).filter { source in
            accounts.activeAccount(for: source.id) != nil || !anonymous.skipsSignedOut(source.id)
        }
    }
}

// MARK: - Scenes and radios

/// Continuous playback for listening scenes and radios (`getSceneFeed`).
@MainActor
enum SceneRadio {
    static func play(sourceID: String, scene: JSONValue?, radio: RemoteCollection?, player: PlayerService) async {
        guard let client = PluginManager.shared.client(for: sourceID) else { return }
        var request: [String: JSONValue] = [
            "state": .object(["startedAt": .number(Date().timeIntervalSince1970 * 1000), "requestCount": .number(0),
                              "cursor": .string(""), "hasMore": .bool(true)]),
        ]
        if let radio {
            let info = radio.json["data"]?["radio"]
            request["kind"] = .string("radio")
            request["radio"] = .object(["id": .string(radio.itemID),
                                        "flowType": info?["flowType"] ?? .number(0),
                                        "triggerInfo": info?["triggerInfo"] ?? .string("")])
        } else if let scene {
            request["kind"] = .string("scene")
            request["scene"] = scene
        } else { return }
        PluginUI.shared.toast("正在载入…")
        do {
            let first = try await client.sceneFeed(.object(request))
            var songs = (first["songs"]?.arrayValue ?? []).compactMap { RemoteSong(sourceID: sourceID, json: $0) }
            if let state = first["state"], state["hasMore"]?.boolValue != false {
                request["state"] = state
                request["excluding"] = .array(songs.map { .string($0.songID) })
                if let second = try? await client.sceneFeed(.object(request)) {
                    let known = Set(songs.map(\.id))
                    songs += (second["songs"]?.arrayValue ?? []).compactMap { RemoteSong(sourceID: sourceID, json: $0) }
                        .filter { !known.contains($0.id) }
                }
            }
            guard !songs.isEmpty else { PluginUI.shared.toast("暂时没有可播放的歌曲"); return }
            player.playRemote(songs, startAt: 0, shuffled: false)
        } catch {
            PluginUI.shared.toast(error.isAuthRequired ? "需要登录\(PluginManager.shared.platform(sourceID)?.name ?? "")才能收听" : error.localizedDescription)
        }
    }
}
