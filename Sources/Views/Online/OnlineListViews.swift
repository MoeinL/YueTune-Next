import SwiftUI

// MARK: - Paged grid of playlists / albums / artists

@MainActor
struct CollectionGridView: View {
    let sourceID: String
    let kind: RemoteGridKind
    let title: String

    @State private var items: [RemoteCollection] = []
    @State private var state: OnlineLoadState = .idle
    @State private var hasMore = true
    @State private var cursor: Double = 0
    @State private var loadingMore = false

    private var client: PluginSourceClient? { PluginManager.shared.client(for: sourceID) }

    private var isArtists: Bool {
        switch kind {
        case .topArtists, .followedArtists: return true
        default: return false
        }
    }

    var body: some View {
        ScrollView {
            if state == .loaded || !items.isEmpty {
                if items.isEmpty {
                    ContentUnavailableView("暂无内容", systemImage: "square.grid.2x2")
                        .padding(.top, 60)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: isArtists ? 100 : 150), spacing: 14)], spacing: 18) {
                        ForEach(items) { item in
                            cell(item)
                                .onAppear { if item.id == items.last?.id { Task { await loadMore() } } }
                        }
                    }
                    .padding(16)
                    if loadingMore { ProgressView().padding() }
                }
            } else {
                OnlineStateView(state: state, sourceID: sourceID) { Task { await reload() } }
                    .padding(.top, 40)
            }
        }
        .navigationTitle(title)
        .refreshable { await reload() }
        .task { if state == .idle { await reload() } }
    }

    @ViewBuilder
    private func cell(_ item: RemoteCollection) -> some View {
        switch item.kind {
        case .artist: ArtistCircle(artist: item, size: 96)
        default:
            if kind == .charts { ChartCard(chart: item, width: 150) } else { CollectionCard(collection: item, width: 150) }
        }
    }

    private func reload() async {
        cursor = 0
        hasMore = true
        if items.isEmpty { state = .loading }
        do {
            let (page, more, next) = try await fetch(offset: 0, cursor: 0)
            items = page
            hasMore = more && !page.isEmpty
            cursor = next
            state = .loaded
        } catch {
            if items.isEmpty { state = error.onlineState }
        }
    }

    private func loadMore() async {
        guard hasMore, !loadingMore, state == .loaded else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let (page, more, next) = try await fetch(offset: items.count, cursor: cursor)
            let known = Set(items.map(\.id))
            let fresh = page.filter { !known.contains($0.id) }
            items += fresh
            hasMore = more && !fresh.isEmpty
            cursor = next
        } catch {
            hasMore = false
        }
    }

    /// One page: items, whether more exist, and the next cursor.
    private func fetch(offset: Int, cursor: Double) async throws -> ([RemoteCollection], Bool, Double) {
        guard let client else { throw PluginError("unsupported", "插件没有运行") }
        let limit = 30
        switch kind {
        case .charts:
            if offset > 0 { return ([], false, 0) }
            return try await (client.toplists(), false, 0)
        case .newAlbums:
            let list = try await client.newAlbums(limit: limit, offset: offset)
            return (list, list.count >= limit, 0)
        case .topArtists:
            if offset > 0 { return ([], false, 0) }
            return try await (client.topArtists(limit: 100), false, 0)
        case .recommended:
            if client.supports("explore@1", "getSectionItems") {
                let page = try await client.sectionItems("recommended", offset: offset, limit: limit)
                return (page.items, page.hasMore, 0)
            }
            if offset > 0 { return ([], false, 0) }
            return try await (client.recommendedCollections(limit: 60), false, 0)
        case .radar:
            if offset > 0 { return ([], false, 0) }
            return try await (client.radarPlaylists(), false, 0)
        case .dailyCollections:
            if offset > 0 { return ([], false, 0) }
            return try await (client.dailyCollections(), false, 0)
        case .shelf(let id):
            let page = try await client.sectionItems(id, offset: offset, limit: limit)
            return (page.items, page.hasMore, 0)
        case .highQuality:
            let value = try await client.highQualityPlaylists("全部", limit: limit, before: Int(cursor))
            let list = PlatformHomeFeed.collections(value["items"] ?? value, kind: .playlist, sourceID: sourceID)
            return (list, value["hasMore"]?.boolValue ?? false, value["before"]?.doubleValue ?? 0)
        case .userPlaylists:
            if offset > 0 { return ([], false, 0) }
            return try await (client.userPlaylists(), false, 0)
        case .userAlbums:
            if offset > 0 { return ([], false, 0) }
            return try await (client.userAlbums(), false, 0)
        case .followedArtists:
            if offset > 0 { return ([], false, 0) }
            return try await (client.followedArtists(), false, 0)
        }
    }
}

// MARK: - Song lists (每日推荐, 我喜欢, 最近播放)

@MainActor
struct RemoteSongListView: View {
    let sourceID: String
    let kind: RemoteSongListKind
    let title: String

    @State private var songs: [RemoteSong] = []
    @State private var state: OnlineLoadState = .idle
    @State private var shown = 100
    @Environment(UIState.self) private var ui

    private var client: PluginSourceClient? { PluginManager.shared.client(for: sourceID) }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                if state == .loaded {
                    if songs.isEmpty {
                        Text("没有歌曲").foregroundStyle(.secondary).padding(30)
                    } else {
                        RemoteSongList(songs: Array(songs.prefix(shown))) { if shown < songs.count { shown += 100 } }
                    }
                } else {
                    OnlineStateView(state: state, sourceID: sourceID) { Task { await load() } }
                }
            }
            .padding(.bottom, 24)
        }
        .background(alignment: .top) { CoverColorBackground(url: songs.first?.coverURL, height: 360) }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await load() }
        .task { if state == .idle { await load() } }
    }

    private var header: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(PlatformStyle.cardGradient(for: PluginManager.shared.platform(sourceID)))
                VStack(spacing: 2) {
                    switch kind {
                    case .daily:
                        Text(String(format: "%02d", Calendar.current.component(.day, from: Date())))
                            .font(.system(size: 54, weight: .heavy, design: .rounded))
                        Text(Date().formatted(.dateTime.month(.wide).locale(Locale(identifier: "zh_CN"))))
                            .font(.subheadline)
                    case .liked:
                        Image(systemName: "heart.fill").font(.system(size: 48))
                    case .recent:
                        Image(systemName: "clock.fill").font(.system(size: 48))
                    case .recommended, .fm:
                        Image(systemName: "sparkles").font(.system(size: 48))
                    }
                }
                .foregroundStyle(.white)
            }
            .frame(width: 170, height: 170)
            .shadow(color: .black.opacity(0.2), radius: 14, y: 8)
            .padding(.top, 12)
            Text(title).font(.title2.bold())
            if !songs.isEmpty { Text("\(songs.count) 首").font(.caption).foregroundStyle(.secondary) }
            RemotePlayButtons(songs: songs).padding(.horizontal, 20)
            if !songs.isEmpty {
                Button { ui.collectTracks = songs.map { $0.toTrack() } } label: {
                    Label("全部收藏到歌单", systemImage: "text.badge.plus").font(.subheadline)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    private func load() async {
        guard let client else { state = .failed("插件没有运行"); return }
        if songs.isEmpty { state = .loading }
        do {
            switch kind {
            case .daily: songs = try await client.dailySongs()
            case .liked: songs = try await client.likedSongs()
            case .recent: songs = try await client.recentSongs(limit: client.constant("library@1", "recentPlaysLimit")?.intValue ?? 100)
            case .recommended: songs = try await client.recommendedSongs()
            case .fm: songs = try await client.personalFM()
            }
            state = .loaded
        } catch {
            if songs.isEmpty { state = error.onlineState }
        }
    }
}

/// A block's songs on their own page (「更多」 of 近期热播, 分地区热门, …).
@MainActor
struct LoadedSongListView: View {
    let title: String
    let songs: [RemoteSong]
    @State private var shown = 100
    @Environment(UIState.self) private var ui

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    RemoteCoverImage(url: songs.first?.coverURL, cornerRadius: 20, pixels: 480)
                        .frame(width: 170, height: 170)
                        .shadow(color: .black.opacity(0.2), radius: 14, y: 8)
                        .padding(.top, 12)
                    Text(title).font(.title2.bold())
                    Text("\(songs.count) 首").font(.caption).foregroundStyle(.secondary)
                    RemotePlayButtons(songs: songs).padding(.horizontal, 20)
                    Button { ui.collectTracks = songs.map { $0.toTrack() } } label: {
                        Label("全部收藏到歌单", systemImage: "text.badge.plus").font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
                RemoteSongList(songs: Array(songs.prefix(shown))) { if shown < songs.count { shown += 100 } }
            }
            .padding(.bottom, 24)
        }
        .background(alignment: .top) { CoverColorBackground(url: songs.first?.coverURL, height: 360) }
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// MARK: - 我的 (account page)

@MainActor
struct RemoteProfileView: View {
    let sourceID: String

    @State private var accounts = AccountStore.shared
    @State private var playlists: [RemoteCollection] = []
    @State private var state: OnlineLoadState = .idle
    @State private var stats: JSONValue?
    @Environment(UIState.self) private var ui

    private var account: PluginAccount? { accounts.activeAccount(for: sourceID) }
    private var source: PlatformSource? { PluginManager.shared.platform(sourceID) }
    private var client: PluginSourceClient? { PluginManager.shared.client(for: sourceID) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let account {
                    AccountCardView(account: account, source: source)
                        .padding(.horizontal, 16)
                    if let stats { statsRow(stats) }
                    linksRow
                    playlistSections
                } else if let source {
                    LoginNeededCard(source: source, message: "登录后查看你的歌单、喜欢的音乐和听歌排行")
                        .padding(.top, 20)
                }
            }
            .padding(.vertical, 16)
        }
        .background(alignment: .top) {
            LinearGradient(colors: [PlatformStyle.colors(for: source)[0].opacity(0.25), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 320).ignoresSafeArea(edges: .top)
        }
        .navigationTitle("我的\(source?.shortName ?? "")")
        .refreshable { await load() }
        .task(id: account?.id) { await load() }
    }

    private func statsRow(_ s: JSONValue) -> some View {
        HStack {
            stat("等级", s["level"]?.intValue.map { "Lv.\($0)" })
            stat("累计听歌", s["listenSongs"]?.intValue.map { String($0) })
            stat("关注", s["follows"]?.intValue.map { String($0) })
            stat("粉丝", s["followeds"]?.intValue.map { String($0) })
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func stat(_ title: String, _ value: String?) -> some View {
        if let value {
            VStack(spacing: 2) {
                Text(value).font(.headline)
                Text(title).font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var linksRow: some View {
        VStack(spacing: 0) {
            if client?.supports("library@1", "getLikedSongs") == true {
                profileLink("我喜欢的音乐", "heart.fill", .songs(sourceID: sourceID, kind: .liked, title: "我喜欢的音乐"))
            }
            if client?.supports("library@1", "getRecentSongs") == true {
                profileLink("最近播放", "clock.fill", .songs(sourceID: sourceID, kind: .recent, title: "最近播放"))
            }
            NavigationLink { ListeningReportView() } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chart.bar.xaxis").foregroundStyle(Color.accentColor).frame(width: 26)
                    Text("听歌报告")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if client?.supports("library@1", "getUserAlbums") == true {
                profileLink("收藏的专辑", "square.stack.fill", .grid(sourceID: sourceID, kind: .userAlbums, title: "收藏的专辑"))
            }
            if client?.supports("library@1", "getFollowedArtists") == true {
                profileLink("关注的歌手", "music.mic", .grid(sourceID: sourceID, kind: .followedArtists, title: "关注的歌手"))
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func profileLink(_ title: String, _ symbol: String, _ route: OnlineRoute) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(Color.accentColor).frame(width: 26)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var playlistSections: some View {
        let userID = account?.userId
        let created = playlists.filter { p in
            if let owned = p.isOwned { return owned }
            if let owner = p.ownerID, let userID { return owner == userID }
            return p.json["isSubscribed"]?.boolValue != true
        }
        let collected = playlists.filter { p in !created.contains(p) }
        switch state {
        case .loaded:
            if !created.isEmpty {
                playlistGrid(client?.constant("library@1", "playlistSectionTitle")?.stringValue ?? "创建的歌单", created)
            }
            if !collected.isEmpty { playlistGrid("收藏的歌单", collected) }
            if playlists.isEmpty { Text("还没有歌单").foregroundStyle(.secondary).padding(.horizontal, 16) }
        default:
            OnlineStateView(state: state, sourceID: sourceID) { Task { await load() } }
        }
    }

    private func playlistGrid(_ title: String, _ items: [RemoteCollection]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(title) (\(items.count))").font(.title3.bold()).padding(.horizontal, 16)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], spacing: 18) {
                ForEach(items) { CollectionCard(collection: $0, width: 140) }
            }
            .padding(.horizontal, 16)
        }
    }

    private func load() async {
        guard account != nil, let client else { return }
        if playlists.isEmpty { state = .loading }
        do {
            playlists = try await client.userPlaylists()
            state = .loaded
        } catch {
            if playlists.isEmpty { state = error.onlineState }
        }
        if let userID = account?.userId, client.supports("coda.stats@1", "getProfileStatistics") {
            stats = try? await client.profileStatistics(userID: userID)
        }
    }
}
