import SwiftUI

/// Routes `OnlineRoute` values to their pages.
@MainActor
struct OnlineDestination: View {
    let route: OnlineRoute

    var body: some View {
        switch route {
        case .collection(let c):
            if c.kind == .artist {
                RemoteArtistView(artist: c)
            } else {
                RemoteCollectionView(collection: c)
            }
        case .songs(let sourceID, let kind, let title):
            RemoteSongListView(sourceID: sourceID, kind: kind, title: title)
        case .grid(let sourceID, let kind, let title):
            CollectionGridView(sourceID: sourceID, kind: kind, title: title)
        case .profile(let sourceID):
            RemoteProfileView(sourceID: sourceID)
        case .songList(let title, let songs):
            LoadedSongListView(title: title, songs: songs)
        }
    }
}

extension View {
    func onlineDestinations() -> some View {
        navigationDestination(for: OnlineRoute.self) { OnlineDestination(route: $0) }
    }
}

private struct PushOnlineRouteKey: EnvironmentKey {
    static let defaultValue: ((OnlineRoute) -> Void)? = nil
}

extension EnvironmentValues {
    /// Pushes an online page onto the enclosing navigation stack (used from context menus).
    var pushOnlineRoute: ((OnlineRoute) -> Void)? {
        get { self[PushOnlineRouteKey.self] }
        set { self[PushOnlineRouteKey.self] = newValue }
    }
}

/// A `NavigationStack` with library + online destinations and a push action.
@MainActor
struct RoutedNavigationStack<Content: View>: View {
    private let content: Content
    /// Whether this stack takes pushes from the player menu (the visible tab).
    private let isActive: Bool
    @State private var path = NavigationPath()
    @Environment(UIState.self) private var ui

    init(isActive: Bool = true, @ViewBuilder content: () -> Content) {
        self.isActive = isActive
        self.content = content()
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .libraryDestinations()
        }
        .environment(\.pushOnlineRoute, { route in path.append(route) })
        .onChange(of: ui.routeRequest) { _, request in
            guard isActive, let request else { return }
            push(request.route)
            ui.routeRequest = nil
        }
    }

    private func push(_ route: AppRoute) {
        switch route {
        case .online(let r): path.append(r)
        case .album(let r): path.append(r)
        case .artist(let r): path.append(r)
        case .downloads: path.append(OfflineRoute.downloads)
        case .downloaded: path.append(OfflineRoute.downloaded)
        }
    }
}

// MARK: - Shared header

/// Cover, title and actions over the cover's colors.
@MainActor
struct CoverHeader<Actions: View>: View {
    let coverURL: URL?
    let title: String
    var subtitle: String?
    var detail: String?
    var description: String?
    var round = false
    var sourceID: String
    @ViewBuilder var actions: () -> Actions

    @State private var expanded = false
    @State private var plugins = PluginManager.shared

    var body: some View {
        VStack(spacing: 14) {
            RemoteCoverImage(url: coverURL, cornerRadius: round ? 110 : 16, pixels: 600,
                             placeholderSymbol: round ? "music.mic" : "music.note.list")
                .frame(width: 210, height: 210)
                .clipShape(round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: 16, style: .continuous)))
                .shadow(color: .black.opacity(0.3), radius: 18, y: 10)
                .padding(.top, 12)
            VStack(spacing: 4) {
                Text(title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.headline).foregroundStyle(Color.accentColor).multilineTextAlignment(.center)
                }
                HStack(spacing: 5) {
                    let source = plugins.platform(sourceID)
                    SourceMarkView(source: source, size: 12, color: .secondary)
                    Text([source?.name, detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            if let description, !description.isEmpty {
                Text(description)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(expanded ? nil : 2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .onTapGesture { withAnimation { expanded.toggle() } }
            }
            actions()
                .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity)
    }
}

/// 播放全部 / 随机播放 for online songs.
@MainActor
struct RemotePlayButtons: View {
    let songs: [RemoteSong]
    var context: QueueContext = .other
    @Environment(PlayerService.self) private var player

    var body: some View {
        HStack(spacing: 12) {
            Button {
                player.playRemote(songs, startAt: 0, shuffled: false, context: context)
            } label: {
                Label("播放全部", systemImage: "play.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            Button {
                player.shufflePlayRemote(songs, context: context)
            } label: {
                Label("随机播放", systemImage: "shuffle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.large)
        .disabled(songs.isEmpty)
        .frame(maxWidth: 460)
    }
}

/// Numbered song rows; tapping plays the list from that song.
@MainActor
struct RemoteSongList: View {
    let songs: [RemoteSong]
    var numbered = true
    var context: QueueContext = .other
    var onReachEnd: (() -> Void)?
    @Environment(PlayerService.self) private var player

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                HStack(spacing: 10) {
                    if numbered {
                        Text("\(index + 1)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(index < 3 ? Color.accentColor : .secondary)
                            .frame(width: 30)
                    }
                    RemoteSongRow(song: song)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .onTapGesture { player.playRemote(songs, startAt: index, context: context) }
                .contextMenu { RemoteSongMenu(song: song) }
                .onAppear { if index == songs.count - 1 { onReachEnd?() } }
                Divider().padding(.leading, numbered ? 102 : 72)
            }
        }
    }
}

// MARK: - Playlist / album

@MainActor
struct RemoteCollectionView: View {
    let collection: RemoteCollection

    @State private var info: RemoteCollection?
    @State private var songs: [RemoteSong] = []
    @State private var state: OnlineLoadState = .idle
    @State private var subscribed: Bool?
    @State private var shown = 100
    @State private var accounts = AccountStore.shared
    @Environment(UIState.self) private var ui

    private var current: RemoteCollection { info ?? collection }
    private var client: PluginSourceClient? { PluginManager.shared.client(for: collection.sourceID) }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                CoverHeader(coverURL: current.coverURL ?? songs.first?.coverURL, title: current.title,
                            subtitle: subtitleText, detail: detailText, description: current.descriptionText,
                            sourceID: collection.sourceID) {
                    VStack(spacing: 10) {
                        RemotePlayButtons(songs: songs, context: .collection)
                        HStack(spacing: 18) {
                            if canSubscribe {
                                Button {
                                    Task { await toggleSubscribe() }
                                } label: {
                                    Label(subscribed == true ? "已收藏" : "收藏",
                                          systemImage: subscribed == true ? "checkmark.circle.fill" : "plus.circle")
                                }
                            }
                            if !songs.isEmpty {
                                Button {
                                    ui.collectTracks = songs.map { $0.toTrack() }
                                } label: {
                                    Label("全部收藏到歌单", systemImage: "text.badge.plus")
                                }
                                Button {
                                    ui.requestDownload(songs.map { $0.toTrack() })
                                } label: {
                                    Label("下载全部", systemImage: "arrow.down.circle")
                                }
                            }
                        }
                        .font(.subheadline)
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                    }
                }

                if state == .loaded {
                    if songs.isEmpty {
                        Text("没有歌曲").foregroundStyle(.secondary).padding(30)
                    } else {
                        RemoteSongList(songs: Array(songs.prefix(shown)), numbered: true, context: .collection) {
                            if shown < songs.count { shown += 100 }
                        }
                    }
                } else {
                    OnlineStateView(state: state, sourceID: collection.sourceID) { Task { await load() } }
                }
            }
            .padding(.bottom, 24)
        }
        .background(alignment: .top) { CoverColorBackground(url: current.coverURL ?? songs.first?.coverURL) }
        .navigationTitle(current.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await load() }
        .task { if state == .idle { await load() } }
    }

    private var subtitleText: String? {
        switch collection.kind {
        case .album: return current.subtitle
        default: return current.creatorName
        }
    }

    private var detailText: String? {
        var parts: [String] = []
        if collection.kind == .album {
            if let d = current.releaseDate { parts.append(OnlineFormat.date(d)) }
            if let c = current.json["company"]?.nonEmptyString { parts.append(c) }
        } else {
            if current.isChart, let note = current.updateNote { parts.append(note) }
            if let plays = current.playCount, plays > 0 { parts.append("\(OnlineFormat.count(plays)) 次播放") }
        }
        let count = songs.isEmpty ? current.trackCount : songs.count
        if let count { parts.append("\(count) 首") }
        return parts.joined(separator: " · ")
    }

    private var canSubscribe: Bool {
        guard accounts.activeAccount(for: collection.sourceID) != nil, let client else { return false }
        if collection.kind == .album { return client.supports("mutations@1", "subscribeAlbum") }
        if current.isChart || current.isLikedList || current.json["isOwned"]?.boolValue == true { return false }
        if current.json["subscribable"]?.boolValue == false { return false }
        return client.supports("mutations@1", "subscribePlaylist")
    }

    private func load() async {
        guard let client else { state = .failed("\(collection.sourceID) 插件没有运行"); return }
        if songs.isEmpty { state = .loading }
        do {
            if collection.kind == .album {
                let (album, list) = try await client.albumDetail(collection.json)
                info = collection.with(json: merge(collection.json, album))
                songs = list
                if accounts.activeAccount(for: collection.sourceID) != nil, client.supports("mutations@1", "isAlbumSubscribed") {
                    subscribed = try? await client.isAlbumSubscribed(collection.json)
                }
            } else {
                let value = try await client.call("catalog@1", "getPlaylistDetail", [collection.json])
                let playlist = value["playlist"] ?? collection.json
                info = collection.with(json: merge(collection.json, playlist))
                songs = (value["songs"]?.arrayValue ?? []).compactMap { RemoteSong(sourceID: collection.sourceID, json: $0["song"] ?? $0) }
                subscribed = value["isSubscribed"]?.boolValue ?? playlist["isSubscribed"]?.boolValue
            }
            state = .loaded
        } catch {
            if songs.isEmpty { state = error.onlineState }
        }
    }

    private func merge(_ base: JSONValue, _ extra: JSONValue) -> JSONValue {
        var o = base.objectValue ?? [:]
        for (k, v) in extra.objectValue ?? [:] where !v.isNull { o[k] = v }
        return .object(o)
    }

    private func toggleSubscribe() async {
        guard let client else { return }
        let target = !(subscribed ?? false)
        do {
            if collection.kind == .album {
                try await client.subscribeAlbum(current.json, target)
            } else {
                try await client.subscribePlaylist(current.json, target)
            }
            subscribed = target
            PluginUI.shared.toast(target ? "已收藏" : "已取消收藏")
        } catch {
            PluginUI.shared.toast(error.localizedDescription)
        }
    }
}

// MARK: - Artist

@MainActor
struct RemoteArtistView: View {
    enum Tab: String, CaseIterable { case songs = "热门歌曲", albums = "专辑", similar = "相似歌手" }

    let artist: RemoteCollection

    @State private var info: RemoteCollection?
    @State private var songs: [RemoteSong] = []
    @State private var songsHasMore = false
    @State private var albums: [RemoteCollection] = []
    @State private var albumsHasMore = true
    @State private var similar: [RemoteCollection] = []
    @State private var state: OnlineLoadState = .idle
    @State private var tab: Tab = .songs
    @State private var loadingMore = false
    @State private var followed: Bool?
    @State private var accounts = AccountStore.shared

    private var current: RemoteCollection { info ?? artist }
    private var client: PluginSourceClient? { PluginManager.shared.client(for: artist.sourceID) }

    private var tabs: [Tab] {
        var t: [Tab] = [.songs]
        if client?.supports("catalog@1", "getArtistAlbums") == true { t.append(.albums) }
        if client?.supports("catalog@1", "getSimilarArtists") == true { t.append(.similar) }
        return t
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                CoverHeader(coverURL: current.coverURL, title: current.title, subtitle: current.subtitle,
                            detail: detailText, description: current.descriptionText, round: true, sourceID: artist.sourceID) {
                    VStack(spacing: 10) {
                        RemotePlayButtons(songs: songs)
                        if canFollow {
                            Button {
                                Task { await toggleFollow() }
                            } label: {
                                Label(followed == true ? "已关注" : "关注", systemImage: followed == true ? "checkmark" : "plus")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if tabs.count > 1 {
                    Picker("", selection: $tab) {
                        ForEach(tabs, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: 480)
                }

                if state != .loaded {
                    OnlineStateView(state: state, sourceID: artist.sourceID) { Task { await load() } }
                } else {
                    switch tab {
                    case .songs:
                        RemoteSongList(songs: songs, numbered: true) { Task { await moreSongs() } }
                        if loadingMore { ProgressView().padding() }
                    case .albums:
                        albumGrid
                    case .similar:
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 14)], spacing: 16) {
                            ForEach(similar) { ArtistCircle(artist: $0) }
                        }
                        .padding(.horizontal, 16)
                        .task { if similar.isEmpty { await loadSimilar() } }
                    }
                }
            }
            .padding(.bottom, 24)
        }
        .background(alignment: .top) { CoverColorBackground(url: current.coverURL) }
        .navigationTitle(current.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { if state == .idle { await load() } }
    }

    private var albumGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], spacing: 18) {
            ForEach(albums) { album in
                CollectionCard(collection: album, width: 140)
                    .onAppear { if album.id == albums.last?.id { Task { await moreAlbums() } } }
            }
        }
        .padding(.horizontal, 16)
        .task { if albums.isEmpty { await moreAlbums() } }
    }

    private var detailText: String? {
        var parts: [String] = []
        if let n = current.json["songCount"]?.intValue, n > 0 { parts.append("\(n) 首歌曲") }
        if let n = current.json["albumCount"]?.intValue, n > 0 { parts.append("\(n) 张专辑") }
        return parts.joined(separator: " · ")
    }

    private var canFollow: Bool {
        accounts.activeAccount(for: artist.sourceID) != nil && client?.supports("mutations@1", "followArtist") == true
    }

    private func load() async {
        guard let client else { state = .failed("插件没有运行"); return }
        state = .loading
        do {
            if client.supports("catalog@1", "getArtistDetail") {
                let (detail, list) = try await client.artistDetail(artist.json)
                var o = artist.json.objectValue ?? [:]
                for (k, v) in detail.objectValue ?? [:] where !v.isNull { o[k] = v }
                info = artist.with(json: .object(o))
                songs = list
            }
            if client.supports("catalog@1", "getArtistTracks") {
                let page = try await client.artistTracks(artist.json, limit: 50, offset: 0)
                if page.items.count >= songs.count { songs = page.items }
                songsHasMore = page.hasMore && !page.items.isEmpty
            }
            state = .loaded
            if canFollow, client.supports("mutations@1", "isArtistFollowed") {
                followed = try? await client.isArtistFollowed(artist.json)
            }
        } catch {
            state = error.onlineState
        }
    }

    private func moreSongs() async {
        guard songsHasMore, !loadingMore, let client else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let page = try? await client.artistTracks(artist.json, limit: 50, offset: songs.count) {
            let known = Set(songs.map(\.id))
            let fresh = page.items.filter { !known.contains($0.id) }
            songs += fresh
            songsHasMore = page.hasMore && !fresh.isEmpty
        } else {
            songsHasMore = false
        }
    }

    private func moreAlbums() async {
        guard albumsHasMore, !loadingMore, let client else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let page = try? await client.artistAlbums(artist.json, limit: 30, offset: albums.count) {
            let known = Set(albums.map(\.id))
            let fresh = page.items.filter { !known.contains($0.id) }
            albums += fresh
            albumsHasMore = page.hasMore && !fresh.isEmpty
        } else {
            albumsHasMore = false
        }
    }

    private func loadSimilar() async {
        similar = (try? await client?.similarArtists(artist.json)) ?? []
    }

    private func toggleFollow() async {
        guard let client else { return }
        let target = !(followed ?? false)
        do {
            try await client.followArtist(current.json, target)
            followed = target
            PluginUI.shared.toast(target ? "已关注" : "已取消关注")
        } catch {
            PluginUI.shared.toast(error.localizedDescription)
        }
    }
}
