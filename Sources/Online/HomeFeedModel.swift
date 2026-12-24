import Foundation
import Observation

/// One block of a platform's home page.
struct HomeSection: Identifiable {
    enum Layout: Equatable {
        /// 每日推荐 / 私人 FM / 雷达 cards.
        case hero
        /// Songs in a horizontally paged grid.
        case songs
        /// Square playlist / album cards.
        case collections
        /// Chart cards.
        case charts
        /// Round artist pictures.
        case artists
        /// Listening scenes (play on tap).
        case scenes
        /// Category shelves (open a grid).
        case shelves
        /// Songs by region with area chips.
        case regional
        /// The signed-in account's playlists.
        case mine
    }

    var id: String
    var title: String
    var layout: Layout
    var state: OnlineLoadState = .loading
    var songs: [RemoteSong] = []
    var collections: [RemoteCollection] = []
    var scenes: [JSONValue] = []
    var shelves: [HomeShelf] = []
    /// The page behind 「更多」.
    var more: OnlineRoute?
    var requiresLogin = false
    /// First songs of each chart (排行榜 on 探索), by collection id.
    var chartSongs: [String: [RemoteSong]] = [:]

    var hasContent: Bool { !songs.isEmpty || !collections.isEmpty || !scenes.isEmpty || !shelves.isEmpty }

    /// Which top-level page shows the block.
    enum Placement { case recommend, explore }

    /// 推荐 gets the personal blocks (feed, daily lists, radar, 猜你喜欢, 听歌模式);
    /// 探索 gets the catalog (排行榜, 新碟, 歌手, 精品歌单, 新歌, 歌单广场 shelves).
    var placement: Placement {
        switch id {
        case "charts", "newAlbums", "topArtists", "highQuality", "shelves", "regional": return .explore
        default: return id.hasPrefix("shelf:") ? .explore : .recommend
        }
    }
}

struct HomeShelf: Identifiable, Hashable {
    var id: String
    var title: String
}

/// The hero cards (每日推荐, 私人 FM) of a platform.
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

/// Everything the home page shows for one platform, loaded through its plugin.
@MainActor
@Observable
final class PlatformHomeFeed {
    let sourceID: String
    private(set) var sections: [HomeSection] = []
    private(set) var hero = HomeHero()
    private(set) var isLoading = false
    private(set) var loadedAt: Date?
    private(set) var pluginMissing = false
    var region: HomeRegion = .all
    /// Active account when the feed was loaded (reload after sign-in changes).
    @ObservationIgnored private(set) var accountKey: UUID?
    @ObservationIgnored private var generation = 0

    init(sourceID: String) { self.sourceID = sourceID }

    var visibleSections: [HomeSection] {
        sections.filter { section in
            switch section.state {
            case .loading, .idle: return true
            case .loaded: return section.hasContent || section.layout == .regional
            case .authRequired, .failed: return false
            }
        }
    }

    /// Every block failed (not counting ones that only need a sign-in).
    var allFailed: String? {
        guard !isLoading, !sections.isEmpty else { return nil }
        let loaded = sections.contains { $0.state == .loaded && $0.hasContent }
        if loaded || hero.daily == .loaded { return nil }
        let failures = sections.compactMap { section -> String? in
            if case .failed(let m) = section.state { return m }
            return nil
        }
        return failures.isEmpty ? nil : failures.first
    }

    /// Some blocks only show after signing in.
    var needsLogin: Bool {
        if case .authRequired = hero.daily { return true }
        return sections.contains { if case .authRequired = $0.state { return true } else { return false } }
    }

    func loadIfNeeded() async {
        let account = AccountStore.shared.activeAccount(for: sourceID)?.id
        if isLoading && account == accountKey { return }
        if loadedAt == nil || account != accountKey || (loadedAt.map { Date().timeIntervalSince($0) > 1800 } ?? true) {
            await load(refresh: false)
        }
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
        let loggedIn = accountKey != nil
        let plan = Self.plan(client: client, loggedIn: loggedIn)
        if refresh {
            // Pull to refresh: keep what is on screen until new content arrives.
            let old = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            sections = plan.sections.map { fresh in
                guard let previous = old[fresh.id], previous.hasContent else { return fresh }
                var kept = previous
                kept.title = fresh.title
                kept.more = fresh.more
                return kept
            }
        } else {
            sections = plan.sections
        }
        let previousDaily = hero.dailySongs
        hero = plan.hero
        if refresh, !previousDaily.isEmpty { hero.dailySongs = previousDaily; hero.daily = .loaded }

        await withTaskGroup(of: Void.self) { group in
            for job in plan.jobs {
                group.addTask { await self.run(job, client: client, gen: gen, refresh: refresh) }
            }
        }
        guard gen == generation else { return }
        isLoading = false
        loadedAt = Date()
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

    // MARK: Plan

    enum Job: Sendable {
        case daily
        case fmCover
        case homeFeed(slots: [String])
        case regional(Int)
        case songs(id: String, capability: String, member: String)
        case collections(id: String, capability: String, member: String, kind: RemoteCollection.Kind, args: [JSONValue])
        case pagedCollections(id: String, capability: String, member: String, args: [JSONValue])
        case scenes
        case shelves
        case mine
    }

    struct Plan {
        var sections: [HomeSection] = []
        var hero = HomeHero()
        var jobs: [Job] = []
    }

    static func plan(client: PluginSourceClient, loggedIn: Bool) -> Plan {
        var p = Plan()
        let id = client.sourceID
        func has(_ c: String, _ m: String) -> Bool { client.supports(c, m) }

        // Hero: 每日推荐, 私人 FM.
        p.hero.dailyTitle = client.constant("coda.home@1", "dailyTitle")?.stringValue
            ?? client.constant("recommendations@1", "dailyTitle")?.stringValue ?? "每日推荐"
        p.hero.dailyNote = client.constant("recommendations@1", "dailyRefreshNote")?.stringValue
        if has("recommendations@1", "getDailySongs") {
            p.hero.hasDaily = true
            p.hero.daily = .loading
            p.jobs.append(.daily)
        }
        if has("recommendations@1", "getPersonalFm") {
            p.hero.hasFM = true
            p.hero.fm = .idle
        }

        // 我的歌单 are shown in 音乐库, which loads them itself.

        // Discovery blocks of coda.home@1.
        var usedSlots: Set<String> = []
        var regionalTitle = "新歌速递"
        if has("coda.home@1", "getHomeFeed") {
            var slots: [String] = []
            for block in client.homeBlocks {
                guard let slot = block["slot"]?.stringValue, !slot.isEmpty else { continue }
                let requiresLogin = block["requiresLogin"]?.boolValue ?? false
                if requiresLogin && !loggedIn { continue }
                if slot == "regional", has("coda.home@1", "getHomeSongs") {
                    regionalTitle = block["title"]?.stringValue ?? regionalTitle
                    continue
                }
                let layout: HomeSection.Layout = block["layout"]?.stringValue == "songs" ? .songs : .collections
                p.sections.append(HomeSection(id: "feed:\(slot)", title: block["title"]?.stringValue ?? slot,
                                              layout: layout, requiresLogin: requiresLogin))
                slots.append(slot)
                usedSlots.insert(slot)
            }
            if slots.isEmpty {
                // No declared blocks: show whatever the feed returns.
                slots = ["*"]
            }
            p.jobs.append(.homeFeed(slots: slots))
        }

        if has("coda.home@1", "getHomeSongs") {
            p.sections.append(HomeSection(id: "regional", title: regionalTitle, layout: .regional))
            p.jobs.append(.regional(0))
        }

        if !usedSlots.contains("trending"), has("recommendations@1", "getRecommendedSongs") {
            p.sections.append(HomeSection(id: "recommendedSongs", title: "猜你喜欢", layout: .songs))
            p.jobs.append(.songs(id: "recommendedSongs", capability: "recommendations@1", member: "getRecommendedSongs"))
        }

        if !usedSlots.contains("playlists"), has("recommendations@1", "getRecommendedCollections") {
            p.sections.append(HomeSection(id: "recommendedLists", title: "推荐歌单", layout: .collections,
                                          more: .grid(sourceID: id, kind: .recommended, title: "推荐歌单")))
            p.jobs.append(.collections(id: "recommendedLists", capability: "recommendations@1", member: "getRecommendedCollections",
                                       kind: .playlist, args: [.number(18)]))
        }

        if has("coda.browse@1", "getRadarPlaylists") {
            p.sections.append(HomeSection(id: "radar", title: "雷达歌单", layout: .collections,
                                          more: .grid(sourceID: id, kind: .radar, title: "雷达歌单")))
            p.jobs.append(.collections(id: "radar", capability: "coda.browse@1", member: "getRadarPlaylists", kind: .playlist, args: []))
        }

        if loggedIn, has("coda.browse@1", "getDailyCollections") {
            p.sections.append(HomeSection(id: "dailyLists", title: "今日歌单", layout: .collections, requiresLogin: true))
            p.jobs.append(.collections(id: "dailyLists", capability: "coda.browse@1", member: "getDailyCollections", kind: .playlist, args: []))
        }

        if has("coda.charts@1", "getToplists") {
            p.sections.append(HomeSection(id: "charts", title: "排行榜", layout: .charts,
                                          more: .grid(sourceID: id, kind: .charts, title: "排行榜")))
            p.jobs.append(.collections(id: "charts", capability: "coda.charts@1", member: "getToplists", kind: .playlist, args: []))
        }

        if has("coda.browse@1", "getNewAlbums") {
            p.sections.append(HomeSection(id: "newAlbums", title: "新碟上架", layout: .collections,
                                          more: .grid(sourceID: id, kind: .newAlbums, title: "新碟上架")))
            p.jobs.append(.collections(id: "newAlbums", capability: "coda.browse@1", member: "getNewAlbums", kind: .album,
                                       args: [.number(18), .number(0)]))
        }

        if has("coda.browse@1", "getTopArtists") {
            p.sections.append(HomeSection(id: "topArtists", title: "热门歌手", layout: .artists,
                                          more: .grid(sourceID: id, kind: .topArtists, title: "热门歌手")))
            p.jobs.append(.collections(id: "topArtists", capability: "coda.browse@1", member: "getTopArtists", kind: .artist,
                                       args: [.number(30)]))
        }

        if has("coda.browse@1", "getHighQualityPlaylists") {
            p.sections.append(HomeSection(id: "highQuality", title: "精品歌单", layout: .collections,
                                          more: .grid(sourceID: id, kind: .highQuality, title: "精品歌单")))
            p.jobs.append(.pagedCollections(id: "highQuality", capability: "coda.browse@1", member: "getHighQualityPlaylists",
                                            args: [.string("全部"), .number(18), .number(0)]))
        }

        if has("coda.home@1", "getListeningScenes") {
            p.sections.append(HomeSection(id: "scenes", title: "听歌模式", layout: .scenes, requiresLogin: false))
            p.jobs.append(.scenes)
        }

        if has("explore@1", "getSectionItems") {
            p.sections.append(HomeSection(id: "shelves", title: "歌单广场", layout: .shelves))
            p.jobs.append(.shelves)
        }
        return p
    }

    // MARK: Running

    private func run(_ job: Job, client: PluginSourceClient, gen: Int, refresh: Bool) async {
        switch job {
        case .daily:
            do {
                let songs = try await client.dailySongs()
                guard gen == generation else { return }
                hero.dailySongs = songs
                hero.daily = .loaded
            } catch {
                guard gen == generation else { return }
                hero.daily = error.onlineState
            }
        case .fmCover:
            break
        case .homeFeed(let slots):
            do {
                let feed = try await client.homeFeed(refresh: refresh)
                guard gen == generation else { return }
                let object = feed.objectValue ?? [:]
                if slots == ["*"] {
                    for (slot, value) in object.sorted(by: { $0.key < $1.key }) {
                        let items = value.arrayValue ?? []
                        let isSongs = items.first.map { $0["artists"] != nil || $0["durationMs"] != nil } ?? false
                        var section = HomeSection(id: "feed:\(slot)", title: slot, layout: isSongs ? .songs : .collections, state: .loaded)
                        fill(&section, with: value, isSongs: isSongs)
                        sections.append(section)
                    }
                } else {
                    for slot in slots {
                        update("feed:\(slot)") { section in
                            self.fill(&section, with: object[slot] ?? .array([]), isSongs: section.layout == .songs)
                            section.state = .loaded
                        }
                    }
                }
            } catch {
                guard gen == generation else { return }
                for slot in slots { update("feed:\(slot)") { $0.state = error.onlineState } }
            }
        case .regional(let area):
            do {
                let songs = try await client.homeSongs(area: area)
                guard gen == generation else { return }
                update("regional") { $0.songs = Array(songs.prefix(60)); $0.state = .loaded }
            } catch {
                guard gen == generation else { return }
                update("regional") { $0.state = error.onlineState }
            }
        case .songs(let id, let capability, let member):
            do {
                let value = try await client.call(capability, member)
                guard gen == generation else { return }
                update(id) { self.fill(&$0, with: value, isSongs: true); $0.state = .loaded }
            } catch {
                guard gen == generation else { return }
                update(id) { $0.state = error.onlineState }
            }
        case .collections(let id, let capability, let member, let kind, let args):
            do {
                let value = try await client.call(capability, member, args)
                guard gen == generation else { return }
                update(id) { section in
                    section.collections = Self.collections(value, kind: kind, sourceID: client.sourceID)
                    section.state = .loaded
                }
                if id == "charts" { await loadChartPreviews(client: client, gen: gen) }
            } catch {
                guard gen == generation else { return }
                update(id) { $0.state = error.onlineState }
            }
        case .pagedCollections(let id, let capability, let member, let args):
            do {
                let value = try await client.call(capability, member, args)
                guard gen == generation else { return }
                update(id) { section in
                    section.collections = Self.collections(value["items"] ?? value, kind: .playlist, sourceID: client.sourceID)
                    section.state = .loaded
                }
            } catch {
                guard gen == generation else { return }
                update(id) { $0.state = error.onlineState }
            }
        case .scenes:
            do {
                let scenes = try await client.listeningScenes()
                guard gen == generation else { return }
                update("scenes") { $0.scenes = scenes; $0.state = .loaded }
            } catch {
                guard gen == generation else { return }
                update("scenes") { $0.state = error.onlineState }
            }
        case .shelves:
            do {
                let shelves = try await client.shelves()
                guard gen == generation else { return }
                let list = shelves.compactMap { s -> HomeShelf? in
                    guard let id = s["id"]?.stringValue, let title = s["title"]?.stringValue else { return nil }
                    return HomeShelf(id: id, title: title)
                }
                // The first shelves are shown inline on 探索; the rest stay as chips.
                let inline = Array(list.prefix(Self.inlineShelfCount))
                update("shelves") {
                    $0.shelves = Array(list.dropFirst(Self.inlineShelfCount))
                    $0.title = inline.isEmpty ? "歌单广场" : "更多分类"
                    $0.state = .loaded
                }
                if let anchor = sections.firstIndex(where: { $0.id == "shelves" }) {
                    let fresh = inline.filter { shelf in !sections.contains { $0.id == "shelf:\(shelf.id)" } }.map { shelf in
                        HomeSection(id: "shelf:\(shelf.id)", title: shelf.title, layout: .collections,
                                    more: .grid(sourceID: sourceID, kind: .shelf(shelf.id), title: shelf.title))
                    }
                    sections.insert(contentsOf: fresh, at: anchor)
                }
                await withTaskGroup(of: Void.self) { group in
                    for shelf in inline {
                        group.addTask { await self.loadShelf(shelf, client: client, gen: gen) }
                    }
                }
            } catch {
                guard gen == generation else { return }
                update("shelves") { $0.state = error.onlineState }
            }
        case .mine:
            do {
                let lists = try await client.userPlaylists()
                guard gen == generation else { return }
                update("mine") { $0.collections = lists; $0.state = .loaded }
            } catch {
                guard gen == generation else { return }
                update("mine") { $0.state = error.onlineState }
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
            if let lastError { PluginUI.shared.toast(lastError.isAuthRequired ? "私人 FM 需要登录" : lastError.localizedDescription) }
            return
        }
        hero.fm = .loaded
        hero.fmCover = songs.first?.coverURL
        player.playRemote(songs, startAt: 0, shuffled: false)
    }
}

/// Holds one feed per platform for the session.
@MainActor
@Observable
final class HomeFeedStore {
    static let shared = HomeFeedStore()
    @ObservationIgnored private var feeds: [String: PlatformHomeFeed] = [:]

    func feed(_ sourceID: String) -> PlatformHomeFeed {
        if let f = feeds[sourceID] { return f }
        let f = PlatformHomeFeed(sourceID: sourceID)
        feeds[sourceID] = f
        return f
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

    /// Platforms whose plugin offers anything for the home page.
    static func homePlatforms(_ plugins: PluginManager) -> [PlatformSource] {
        plugins.platformSources.filter { source in
            guard source.mode == .enabled, let d = source.descriptor else { return false }
            return d.has("coda.home@1") || d.has("recommendations@1") || d.has("coda.charts@1")
                || d.has("coda.browse@1") || d.has("explore@1")
                || (d.has("library@1") && source.canLogin)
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
