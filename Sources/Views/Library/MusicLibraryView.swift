import SwiftUI
import Observation

// MARK: - Model

/// One tile of the 音乐库 playlist grid.
struct LibraryPlaylistEntry: Identifiable {
    enum Kind {
        case local(Playlist)
        case remote(RemoteCollection)
        /// A platform's liked songs when it has no liked playlist of its own (library@1.getLikedSongs).
        case liked(sourceID: String)
    }

    let kind: Kind
    let id: String
    let title: String
    /// Platform id; empty for YueTune's own playlists.
    let sourceID: String
    let count: Int?
    let isLiked: Bool
    let coverURL: URL?
    let localTrackID: UUID?
    let order: Int

    var sortItem: LibraryPlaylistSort.Item {
        .init(id: id, title: title, platform: sourceID, count: count, isLiked: isLiked, order: order)
    }
}

/// The signed-in accounts' platform playlists for 音乐库 (loaded per active account).
@MainActor
@Observable
final class LibraryPlaylistsModel {
    static let shared = LibraryPlaylistsModel()

    struct PlatformLists {
        var accountID: UUID
        var playlists: [RemoteCollection] = []
        var likedSongs: [RemoteSong]?
        /// 收藏的专辑 (library@1.getUserAlbums).
        var albums: [RemoteCollection] = []
        var state: OnlineLoadState = .loading
        var loadedAt: Date?
    }

    private(set) var lists: [String: PlatformLists] = [:]

    /// Platforms with an active account that the user shows (✓ on its card in 设置).
    func libraryPlatforms(_ plugins: PluginManager, _ accounts: AccountStore) -> [(PlatformSource, PluginAccount)] {
        let visibility = PlatformVisibilityStore.shared
        return plugins.platformSources.compactMap { source in
            guard source.mode != .disabled, visibility.isShown(source.id),
                  let account = accounts.activeAccount(for: source.id) else { return nil }
            return (source, account)
        }
    }

    func loadAll(_ pairs: [(PlatformSource, PluginAccount)], force: Bool) async {
        // Forget platforms that were signed out.
        let ids = Set(pairs.map(\.0.id))
        for key in lists.keys where !ids.contains(key) { lists[key] = nil }
        await withTaskGroup(of: Void.self) { group in
            for (source, account) in pairs {
                group.addTask { await self.load(sourceID: source.id, accountID: account.id, force: force) }
            }
        }
    }

    private func load(sourceID: String, accountID: UUID, force: Bool) async {
        if !force, let existing = lists[sourceID], existing.accountID == accountID, existing.state == .loaded,
           let at = existing.loadedAt, Date().timeIntervalSince(at) < 900 { return }
        guard let client = PluginManager.shared.client(for: sourceID) else { return }
        var entry = lists[sourceID]?.accountID == accountID ? lists[sourceID]! : PlatformLists(accountID: accountID)
        if entry.playlists.isEmpty { entry.state = .loading; lists[sourceID] = entry }
        if client.supports("library@1", "getUserPlaylists") {
            do {
                entry.playlists = try await client.userPlaylists()
                entry.state = .loaded
            } catch {
                entry.state = error.onlineState
            }
        } else {
            entry.state = .loaded
        }
        if client.supports("library@1", "getLikedSongs"), !Self.hasLikedPlaylist(entry.playlists) {
            entry.likedSongs = (try? await client.likedSongs()) ?? entry.likedSongs ?? []
        } else {
            entry.likedSongs = nil
        }
        if client.supports("library@1", "getUserAlbums") {
            entry.albums = (try? await client.userAlbums()) ?? entry.albums
        }
        entry.loadedAt = Date()
        lists[sourceID] = entry
    }

    nonisolated static func isLikedTitle(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.contains("喜欢的音乐") || t.contains("我喜欢") || t.contains("已点赞") || t.contains("liked songs")
    }

    nonisolated static func hasLikedPlaylist(_ lists: [RemoteCollection]) -> Bool {
        lists.contains { $0.isLikedList || isLikedTitle($0.title) }
    }

    /// Every tile: YueTune's playlists, then each platform's (liked first inside the source's order).
    func entries(library: LibraryStore, platforms: [PlatformSource]) -> [LibraryPlaylistEntry] {
        var result: [LibraryPlaylistEntry] = []
        var order = 0
        for playlist in library.playlists {
            let tracks = library.tracks(in: playlist)
            result.append(LibraryPlaylistEntry(kind: .local(playlist), id: "local:\(playlist.id.uuidString)", title: playlist.name,
                                               sourceID: "", count: playlist.trackIDs.count, isLiked: playlist.isFavorites == true,
                                               coverURL: nil, localTrackID: tracks.first?.id, order: order))
            order += 1
        }
        for source in platforms {
            guard let entry = lists[source.id] else { continue }
            if let liked = entry.likedSongs {
                result.append(LibraryPlaylistEntry(kind: .liked(sourceID: source.id), id: "liked:\(source.id)", title: "我喜欢的音乐",
                                                   sourceID: source.id, count: liked.count, isLiked: true,
                                                   coverURL: liked.first?.coverURL, localTrackID: nil, order: order))
                order += 1
            }
            for c in entry.playlists {
                result.append(LibraryPlaylistEntry(kind: .remote(c), id: c.id, title: c.title, sourceID: source.id,
                                                   count: c.trackCount, isLiked: c.isLikedList || Self.isLikedTitle(c.title),
                                                   coverURL: c.coverURL, localTrackID: nil, order: order))
                order += 1
            }
        }
        return result
    }

    var isLoading: Bool { lists.values.contains { $0.state == .loading } }

    /// 收藏的专辑 of the shown platforms, in platform order.
    func albums(platforms: [PlatformSource]) -> [RemoteCollection] {
        platforms.flatMap { lists[$0.id]?.albums ?? [] }
    }
}

// MARK: - 音乐库

/// 音乐库: profile header (avatar, platform marks, account name or 「登录 YueTune」),
/// round buttons 同步 / 最近播放 / 已下载 / 「…」, then 排序 · N 个歌单 · ＋ and the
/// playlist grid (YueTune playlists + every signed-in platform's playlists).
/// The settings gear sits top-right (only on this page).
@MainActor
struct MusicLibraryView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui
    @Environment(\.pushOnlineRoute) private var push
    @State private var accounts = AccountStore.shared
    @State private var plugins = PluginManager.shared
    @State private var model = LibraryPlaylistsModel.shared
    @AppStorage("library.playlistSort") private var sortRaw = LibraryPlaylistSort.default.rawValue
    @State private var menuDestination: LibraryDestination?
    @State private var visibility = PlatformVisibilityStore.shared
    @State private var pageWidth: CGFloat = 390

    private var sort: LibraryPlaylistSort { LibraryPlaylistSort(rawValue: sortRaw) ?? .default }
    private var pairs: [(PlatformSource, PluginAccount)] { model.libraryPlatforms(plugins, accounts) }
    private var reloadKey: String { pairs.map { "\($0.0.id):\($0.1.id.uuidString)" }.joined(separator: ",") }

    private var entries: [LibraryPlaylistEntry] {
        let platforms = pairs.map(\.0)
        let all = model.entries(library: library, platforms: platforms)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return sort.sorted(all.map(\.sortItem), platformOrder: platforms.map(\.id)).compactMap { byID[$0.id] }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                playlistBar
                grid
                savedAlbums
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .measureWidth($pageWidth)
        .navigationTitle("音乐库")
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) { gearButton }
            #else
            ToolbarItem { gearButton }
            #endif
        }
        .navigationDestination(item: $menuDestination) { LibraryDestinationView(destination: $0) }
        .refreshable { await model.loadAll(pairs, force: true) }
        .task(id: reloadKey) { await model.loadAll(pairs, force: false) }
    }

    private var gearButton: some View {
        Button { ui.showSettings = true } label: {
            ToolbarRoundLabel(systemImage: "gearshape")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("设置")
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            LibraryAvatarStack(accounts: pairs.map(\.1))
                .frame(width: 104, height: 104)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if pairs.isEmpty {
                        AppMarkBadge(size: 20)
                        Text("YueTune").font(.subheadline).foregroundStyle(.secondary)
                    } else if pairs.count == 1 {
                        SourceMarkView(source: pairs[0].0, size: 17, color: .secondary)
                        Text(pairs[0].0.name).font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ForEach(pairs, id: \.0.id) { pair in
                            SourceMarkView(source: pair.0, size: 19, color: .secondary)
                        }
                    }
                }
                if let primary = pairs.first?.1 {
                    Text(primary.nickname)
                        .font(.system(size: 26, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else {
                    Button(action: signIn) {
                        Text("登录 YueTune")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    ForEach(LibraryDestination.roundButtons) { destination in
                        NavigationLink(value: destination) {
                            GlassCircleLabel(systemImage: destination.symbol, size: 46,
                                             tint: destination == .sync && SyncManager.shared.backend == .off ? .secondary : .primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(destination.title)
                    }
                    moreMenu
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var moreMenu: some View {
        Menu {
            Section {
                ForEach(LibraryDestination.moreMenu) { destination in
                    Button { menuDestination = destination } label: {
                        Label(menuTitle(destination), systemImage: destination.symbol)
                    }
                }
            }
            if !pairs.isEmpty, let push {
                Section {
                    ForEach(pairs, id: \.0.id) { pair in
                        Button { push(.profile(sourceID: pair.0.id)) } label: {
                            Label("我的\(pair.0.shortName)", systemImage: "person.crop.circle")
                        }
                    }
                }
            }
            Section {
                Button { ui.isImporterPresented = true } label: { Label("导入音乐…", systemImage: "square.and.arrow.down") }
                Button { ui.promptNewPlaylist() } label: { Label("新建歌单…", systemImage: "plus") }
                Button { ui.showSettings = true } label: { Label("设置", systemImage: "gearshape") }
            }
        } label: {
            GlassCircleLabel(systemImage: "ellipsis", size: 46)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("更多")
    }

    private func menuTitle(_ d: LibraryDestination) -> String {
        switch d {
        case .songs: return "\(d.title)（\(library.tracks.count)）"
        case .albums: return "\(d.title)（\(library.albums.count)）"
        case .artists: return "\(d.title)（\(library.artists.count)）"
        case .localPlaylists: return "\(d.title)（\(library.playlists.count)）"
        case .downloads:
            let n = DownloadManager.shared.activeCount
            return n > 0 ? "\(d.title)（\(n) 首进行中）" : d.title
        default: return d.title
        }
    }

    private func signIn() {
        let hiddenSignedIn = plugins.platformSources.contains {
            accounts.activeAccount(for: $0.id) != nil && !PlatformVisibilityStore.shared.isShown($0.id)
        }
        // Signed in but every platform hidden: 设置 is where they come back.
        if hiddenSignedIn { ui.showSettings = true } else { ui.openLogin() }
    }

    // MARK: 收藏的专辑

    @ViewBuilder
    private var savedAlbums: some View {
        let platforms = pairs.map(\.0)
        let albums = model.albums(platforms: platforms)
        if !albums.isEmpty {
            let owners = platforms.filter { !(model.lists[$0.id]?.albums.isEmpty ?? true) }
            VStack(alignment: .leading, spacing: 14) {
                Group {
                    if owners.count == 1, let owner = owners.first {
                        NavigationLink(value: OnlineRoute.grid(sourceID: owner.id, kind: .userAlbums, title: "收藏的专辑")) {
                            albumsHeader(count: albums.count, chevron: true)
                        }
                        .buttonStyle(.plain)
                    } else {
                        albumsHeader(count: albums.count, chevron: false)
                    }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(albums.prefix(20)) { album in
                            HomeCollectionCard(collection: album, width: albumWidth, badge: true)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.horizontal, -20)
            }
            .padding(.top, 8)
        }
    }

    private var albumWidth: CGFloat { (pageWidth - 56) / 2 }

    private func albumsHeader(count: Int, chevron: Bool) -> some View {
        HStack(spacing: 6) {
            Text("收藏的专辑").font(.system(size: 22, weight: .bold))
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            Text("\(count)").font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    // MARK: Playlists

    private var playlistBar: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("排序", selection: $sortRaw) {
                    ForEach(LibraryPlaylistSort.allCases) { Text($0.title).tag($0.rawValue) }
                }
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 16)
                    .frame(height: 42)
                    .glassBackground(Capsule(), shadow: false)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            Text("\(entries.count) 个歌单")
                .foregroundStyle(.secondary)
            if model.isLoading { ProgressView().controlSize(.small) }
            Spacer()
            Menu {
                Button { ui.promptNewPlaylist() } label: { Label("新建歌单…", systemImage: "music.note.list") }
                Button { ui.isImporterPresented = true } label: { Label("导入音乐…", systemImage: "square.and.arrow.down") }
            } label: {
                GlassCircleLabel(systemImage: "plus", size: 42)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("新建")
        }
    }

    @ViewBuilder
    private var grid: some View {
        let list = entries
        if list.isEmpty {
            VStack(spacing: 10) {
                Text("还没有歌单").foregroundStyle(.secondary)
                Button("新建歌单") { ui.promptNewPlaylist() }
                    .foregroundStyle(Color.accentColor)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 50)
        } else {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible(), spacing: 18)],
                      alignment: .leading, spacing: 22) {
                ForEach(list) { entry in
                    LibraryPlaylistCard(entry: entry)
                }
            }
        }
    }
}

/// Pushes the page behind a round button / 「…」 entry.
@MainActor
struct LibraryDestinationView: View {
    let destination: LibraryDestination

    var body: some View {
        switch destination {
        case .sync: SyncSettingsView()
        case .recent: RecentlyPlayedView()
        case .downloaded: DownloadedSongsView()
        case .downloads: DownloadsView()
        case .songs: SongsView()
        case .albums: AlbumsView()
        case .artists: ArtistsView()
        case .localPlaylists: PlaylistsView()
        case .report: ListeningReportView()
        }
    }
}

// MARK: - Pieces

/// Small pink app mark (shown with 「YueTune」 when signed out).
@MainActor
struct AppMarkBadge: View {
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: "music.note")
            .font(.system(size: size * 0.6, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
    }
}

/// Large round avatar; with several accounts the others peek out behind.
@MainActor
struct LibraryAvatarStack: View {
    let accounts: [PluginAccount]

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            ZStack {
                if accounts.isEmpty {
                    Circle().fill(Color.gray.opacity(0.25))
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.38))
                        .foregroundStyle(Color.gray.opacity(0.85))
                } else {
                    let shown = Array(accounts.prefix(3))
                    ForEach(Array(shown.enumerated().reversed()), id: \.element.id) { index, account in
                        avatar(account, size: size)
                            .scaleEffect(1 - CGFloat(index) * 0.08)
                            .offset(x: -CGFloat(index) * size * 0.1)
                            .opacity(index == 0 ? 1 : 0.75)
                    }
                }
            }
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }

    private func avatar(_ account: PluginAccount, size: CGFloat) -> some View {
        ZStack {
            Circle().fill(Color.gray.opacity(0.25))
            Text(String(account.nickname.prefix(1)).uppercased())
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.secondary)
            if let s = account.avatarURL, let url = URL(string: s) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() }
                }
                .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(Color.white.opacity(0.8), lineWidth: 2))
    }
}

/// A playlist tile: square cover (liked lists get a big heart), 「平台 · N 首」 badge, title.
@MainActor
struct LibraryPlaylistCard: View {
    let entry: LibraryPlaylistEntry
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui
    @State private var plugins = PluginManager.shared

    var body: some View {
        switch entry.kind {
        case .local(let playlist):
            NavigationLink(value: PlaylistRoute(id: playlist.id)) { face }
                .buttonStyle(.plain)
                .contextMenu {
                    if playlist.isFavorites != true {
                        Button("重命名…", systemImage: "pencil") { ui.promptRename(playlist) }
                        Button("删除歌单", systemImage: "trash", role: .destructive) { library.deletePlaylist(playlist.id) }
                    }
                }
        case .remote(let collection):
            NavigationLink(value: OnlineRoute.collection(collection)) { face }
                .buttonStyle(.plain)
        case .liked(let sourceID):
            NavigationLink(value: OnlineRoute.songs(sourceID: sourceID, kind: .liked, title: entry.title)) { face }
                .buttonStyle(.plain)
        }
    }

    private var face: some View {
        VStack(alignment: .leading, spacing: 8) {
            cover
                .overlay(alignment: .topLeading) { badge }
                .shadow(color: .black.opacity(0.1), radius: 6, y: 3)
            Text(entry.title)
                .font(.body)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var coverImage: some View {
        if let url = entry.coverURL {
            RemoteCoverImage(url: url, cornerRadius: 0, pixels: 500, placeholderSymbol: "music.note.list")
        } else if let trackID = entry.localTrackID {
            ArtworkView(trackID: trackID, cornerRadius: 0, pixelSize: 500)
                .aspectRatio(1, contentMode: .fill)
        } else if entry.isLiked {
            LinearGradient(colors: [Color.accentColor.opacity(0.9), Color.accentColor.opacity(0.5)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        } else {
            ZStack {
                Color.gray.opacity(0.16)
                Image(systemName: "music.note").font(.system(size: 30)).foregroundStyle(.tertiary)
            }
        }
    }

    private var cover: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if entry.isLiked {
                    ZStack {
                        coverImage.blur(radius: 1.5)
                        Color.black.opacity(0.25)
                        Image(systemName: "heart.fill")
                            .font(.system(size: 62))
                            .foregroundStyle(.white.opacity(0.92))
                            .shadow(color: .black.opacity(0.2), radius: 6)
                    }
                } else {
                    coverImage
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var badge: some View {
        HStack(spacing: 4) {
            if entry.sourceID.isEmpty {
                Image(systemName: "music.note").font(.system(size: 11, weight: .bold))
            } else {
                SourceMarkView(source: plugins.platform(entry.sourceID), size: 13, color: .white)
            }
            if let count = entry.count {
                Text("\(count) 首").font(.system(size: 13, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(.black.opacity(0.4), in: Capsule())
        .padding(10)
    }
}
