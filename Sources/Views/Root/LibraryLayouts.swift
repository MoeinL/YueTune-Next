import SwiftUI

/// iPad / Mac: sidebar + detail.
@MainActor
struct SplitLibraryView: View {
    @Environment(LibraryStore.self) private var library
    @State private var selection: SidebarItem? = .home

    var body: some View {
        NavigationSplitView {
            SidebarView(selection: $selection)
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 300)
                #endif
        } detail: {
            RoutedNavigationStack {
                detail
            }
            .id(selection)
            .miniPlayerInset()
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selection ?? .home {
        case .home: HomeView()
        case .songs: SongsView()
        case .albums: AlbumsView()
        case .artists: ArtistsView()
        case .playlists: PlaylistsView()
        case .search: SearchView()
        case .downloaded: DownloadedSongsView()
        case .downloads: DownloadsView()
        case .recent: RecentlyPlayedView()
        case .report: ListeningReportView()
        case .playlist(let id): PlaylistDetailView(playlistID: id)
        }
    }
}

@MainActor
struct SidebarView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui
    @Binding var selection: SidebarItem?

    var body: some View {
        List(selection: $selection) {
            Section("在线") {
                Label("主页", systemImage: "house").tag(SidebarItem.home)
                Label("搜索", systemImage: "magnifyingglass").tag(SidebarItem.search)
            }
            Section("资料库") {
                Label("歌曲", systemImage: "music.note").tag(SidebarItem.songs)
                Label("专辑", systemImage: "square.stack").tag(SidebarItem.albums)
                Label("艺人", systemImage: "music.mic").tag(SidebarItem.artists)
                Label("最近播放", systemImage: "clock").tag(SidebarItem.recent)
                Label("听歌报告", systemImage: "chart.bar.xaxis").tag(SidebarItem.report)
                Label("已下载", systemImage: "arrow.down.circle").tag(SidebarItem.downloaded)
                Label("下载管理", systemImage: "arrow.down.to.line.circle").tag(SidebarItem.downloads)
                    .badge(DownloadManager.shared.activeCount)
            }
            Section("歌单") {
                Label("全部歌单", systemImage: "music.note.list").tag(SidebarItem.playlists)
                ForEach(library.playlists) { playlist in
                    Label(playlist.name, systemImage: playlist.isFavorites == true ? "heart" : "music.note.list")
                        .tag(SidebarItem.playlist(playlist.id))
                        .contextMenu {
                            Button("重命名…") { ui.promptRename(playlist) }
                            Button("删除歌单", role: .destructive) {
                                if selection == .playlist(playlist.id) { selection = .playlists }
                                library.deletePlaylist(playlist.id)
                            }
                        }
                }
            }
        }
        .navigationTitle("YueTune")
        #if os(macOS)
        .listStyle(.sidebar)
        #endif
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("导入音乐…", systemImage: "square.and.arrow.down") { ui.isImporterPresented = true }
                    Button("新建歌单…", systemImage: "plus") { ui.promptNewPlaylist() }
                } label: {
                    Label("添加", systemImage: "plus")
                }
            }
            ToolbarItem {
                SettingsToolbarButton()
            }
        }
    }
}

/// iPhone (compact width): tabs.
@MainActor
struct PhoneTabView: View {
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            tab(0) { HomeView() }
                .tabItem { Label("主页", systemImage: "house.fill") }
                .tag(0)
            tab(1) { LibraryHubView() }
                .tabItem { Label("资料库", systemImage: "music.note.house") }
                .tag(1)
            tab(2) { SearchView() }
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                .tag(2)
        }
    }

    private func tab<Content: View>(_ index: Int, @ViewBuilder _ content: () -> Content) -> some View {
        RoutedNavigationStack(isActive: selectedTab == index) {
            content()
                .toolbar {
                    #if os(iOS)
                    ToolbarItem(placement: .topBarLeading) { SettingsToolbarButton() }
                    #else
                    ToolbarItem { SettingsToolbarButton() }
                    #endif
                }
        }
        .miniPlayerInset()
    }
}

/// 资料库 tab on iPhone: the local library's sections and playlists.
@MainActor
struct LibraryHubView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui

    var body: some View {
        List {
            Section {
                NavigationLink { SongsView() } label: { hubRow("歌曲", "music.note", library.tracks.count) }
                NavigationLink { AlbumsView() } label: { hubRow("专辑", "square.stack", library.albums.count) }
                NavigationLink { ArtistsView() } label: { hubRow("艺人", "music.mic", library.artists.count) }
                NavigationLink { PlaylistsView() } label: { hubRow("歌单", "music.note.list", library.playlists.count) }
            }
            Section {
                NavigationLink { RecentlyPlayedView() } label: {
                    hubRow("最近播放", "clock", PlayHistoryStore.shared.entries.count)
                }
                NavigationLink { ListeningReportView() } label: {
                    HStack {
                        Image(systemName: "chart.bar.xaxis").foregroundStyle(Color.accentColor).frame(width: 28)
                        Text("听歌报告")
                    }
                }
                NavigationLink(value: OfflineRoute.downloaded) {
                    hubRow("已下载", "arrow.down.circle", DownloadManager.shared.completed.count)
                }
                NavigationLink(value: OfflineRoute.downloads) {
                    hubRow("下载管理", "arrow.down.to.line.circle", DownloadManager.shared.activeCount)
                }
            }
            if !library.playlists.isEmpty {
                Section("我的歌单") {
                    ForEach(library.playlists) { playlist in
                        NavigationLink(value: PlaylistRoute(id: playlist.id)) {
                            HStack(spacing: 12) {
                                ArtworkView(trackID: library.tracks(in: playlist).first?.id, cornerRadius: 6, pixelSize: 120)
                                    .frame(width: 44, height: 44)
                                VStack(alignment: .leading) {
                                    Text(playlist.name)
                                    Text("\(playlist.trackIDs.count) 首").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("资料库")
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("导入音乐…", systemImage: "square.and.arrow.down") { ui.isImporterPresented = true }
                    Button("新建歌单…", systemImage: "plus") { ui.promptNewPlaylist() }
                } label: {
                    Label("添加", systemImage: "plus")
                }
            }
        }
    }

    private func hubRow(_ title: String, _ symbol: String, _ count: Int) -> some View {
        HStack {
            Image(systemName: symbol).foregroundStyle(Color.accentColor).frame(width: 28)
            Text(title)
            Spacer()
            Text("\(count)").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Shared modifiers

@MainActor
extension View {
    /// Registers navigation destinations for albums, artists and playlists.
    func libraryDestinations() -> some View {
        self
            .navigationDestination(for: AlbumRoute.self) { AlbumDetailView(albumID: $0.id) }
            .navigationDestination(for: ArtistRoute.self) { ArtistDetailView(artistName: $0.name) }
            .navigationDestination(for: PlaylistRoute.self) { PlaylistDetailView(playlistID: $0.id) }
            .navigationDestination(for: OfflineRoute.self) { route in
                switch route {
                case .downloads: DownloadsView()
                case .downloaded: DownloadedSongsView()
                }
            }
            .onlineDestinations()
    }

    /// Pins the mini player above the bottom edge (and above the tab bar).
    func miniPlayerInset() -> some View {
        modifier(MiniPlayerInset())
    }
}

@MainActor
private struct MiniPlayerInset: ViewModifier {
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if player.currentTrack != nil && !ui.showNowPlaying {
                MiniPlayerBar()
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

/// Toolbar button that opens the file importer.
@MainActor
struct ImportToolbarButton: View {
    @Environment(UIState.self) private var ui

    var body: some View {
        Button {
            ui.isImporterPresented = true
        } label: {
            Label("导入", systemImage: "square.and.arrow.down")
        }
        .help("导入音乐文件、文件夹或 LRC 歌词")
    }
}
