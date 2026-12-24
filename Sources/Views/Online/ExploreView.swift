import SwiftUI
import Observation

/// Recent search terms shown as pink chips on 探索.
@MainActor
@Observable
final class RecentSearchStore {
    static let shared = RecentSearchStore()
    private static let key = "search.recent"

    private(set) var recents: RecentSearches {
        didSet {
            if let data = try? JSONEncoder().encode(recents) { UserDefaults.standard.set(data, forKey: Self.key) }
        }
    }

    var terms: [String] { recents.terms }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(RecentSearches.self, from: data) {
            recents = saved
        } else {
            recents = RecentSearches()
        }
    }

    func add(_ term: String) { recents.add(term) }
    func remove(_ term: String) { recents.remove(term) }
    func clear() { recents.clear() }
}

/// 探索: search field 「搜索歌曲、歌手、专辑、歌单」 with recent-search chips, then the
/// platforms' catalog (排行榜, 歌单广场 shelves, 新碟, 歌手, 新歌…). Typing shows the
/// search results (在线 with type tabs and platform filter, or 资料库).
@MainActor
struct ExploreView: View {
    @State private var query = ""
    @State private var scope: SearchScope = .online
    @State private var online = OnlineSearchModel()
    @State private var platformFilter: String?
    @State private var plugins = PluginManager.shared
    @State private var recents = RecentSearchStore.shared

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ExploreBody(query: $query, scope: $scope, online: online, platformFilter: $platformFilter,
                    runSearch: runSearch, pick: pick)
            .navigationTitle("探索")
            #if os(iOS)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索歌曲、歌手、专辑、歌单")
            #else
            .searchable(text: $query, prompt: "搜索歌曲、歌手、专辑、歌单")
            #endif
            .onSubmit(of: .search) {
                recents.add(trimmed)
                runSearch()
            }
            .onChange(of: scope) { _, newValue in
                if newValue == .online, trimmed != online.lastQuery { runSearch() }
            }
            .onChange(of: query) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespaces).isEmpty { online.search("", platforms: []) }
            }
    }

    private func runSearch() {
        guard scope == .online else { return }
        platformFilter = nil
        online.search(trimmed, platforms: plugins.searchablePlatforms)
    }

    private func pick(_ term: String) {
        query = term
        recents.add(term)
        scope = .online
        platformFilter = nil
        online.search(term, platforms: plugins.searchablePlatforms)
    }
}

enum SearchScope: String, CaseIterable { case online, library }

/// Reads `isSearching` (only available below `.searchable`).
@MainActor
private struct ExploreBody: View {
    @Binding var query: String
    @Binding var scope: SearchScope
    let online: OnlineSearchModel
    @Binding var platformFilter: String?
    let runSearch: () -> Void
    let pick: (String) -> Void

    @Environment(\.isSearching) private var isSearching
    @State private var recents = RecentSearchStore.shared

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if !trimmed.isEmpty {
            SearchResultsList(query: trimmed, scope: $scope, online: online, platformFilter: $platformFilter)
        } else if isSearching {
            List {
                if recents.terms.isEmpty {
                    Text("输入歌曲、歌手、专辑或歌单名称")
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                } else {
                    Section {
                        ForEach(recents.terms, id: \.self) { term in
                            Button { pick(term) } label: {
                                Label(term, systemImage: "clock.arrow.circlepath")
                                    .foregroundStyle(.primary)
                            }
                            .swipeActions { Button("删除", role: .destructive) { recents.remove(term) } }
                        }
                    } header: {
                        HStack {
                            Text("最近搜索")
                            Spacer()
                            Button("清除") { recents.clear() }.font(.footnote)
                        }
                    }
                }
            }
            .listStyle(.plain)
        } else {
            ExploreHome(pick: pick)
        }
    }
}

/// The browse content of 探索 (no query).
@MainActor
private struct ExploreHome: View {
    let pick: (String) -> Void
    @State private var plugins = PluginManager.shared
    @State private var store = HomeFeedStore.shared
    @State private var accounts = AccountStore.shared
    @State private var recents = RecentSearchStore.shared
    @Environment(UIState.self) private var ui

    @State private var pageWidth: CGFloat = 390

    private var allPlatforms: [PlatformSource] { HomeFeedStore.homePlatforms(plugins) }
    private var platforms: [PlatformSource] { store.shownPlatforms(plugins, accounts: accounts) }

    private var reloadKey: String {
        platforms.map { "\($0.id):\(accounts.activeAccount(for: $0.id)?.id.uuidString ?? "-")" }.joined(separator: ",")
    }

    /// Charts with their preview songs, across platforms.
    private struct ChartItem: Identifiable {
        let chart: RemoteCollection
        let songs: [RemoteSong]
        let source: PlatformSource
        var id: String { chart.id }
    }

    private var chartColumns: [ChartItem] {
        platforms.flatMap { source -> [ChartItem] in
            guard let section = store.feed(source.id).exploreSections.first(where: { $0.id == "charts" }) else { return [] }
            return section.collections.prefix(PlatformHomeFeed.chartPreviewCount).map { chart in
                ChartItem(chart: chart, songs: section.chartSongs[chart.id] ?? [], source: source)
            }
        }
    }

    private var chartsLoading: Bool {
        platforms.contains { source in
            store.feed(source.id).exploreSections.contains { $0.id == "charts" && $0.state.isLoading }
        }
    }

    private var chartsMore: OnlineRoute? {
        for source in platforms {
            if let section = store.feed(source.id).exploreSections.first(where: { $0.id == "charts" }), section.state == .loaded {
                return section.more
            }
        }
        return nil
    }

    private struct Block: Identifiable {
        let source: PlatformSource
        let section: HomeSection
        var id: String { "\(source.id):\(section.id)" }
    }

    private var blocks: [Block] {
        let list = platforms
        let merged = HomeOrdering.merge(list.map { p in store.feed(p.id).exploreSections.filter { $0.id != "charts" } },
                                        rank: { $0.rank })
        return merged.map { Block(source: list[$0.platform], section: $0.section) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 32) {
                if !recents.terms.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(recents.terms, id: \.self) { term in
                                Button { pick(term) } label: {
                                    Text(term)
                                        .font(.system(size: 17))
                                        .lineLimit(1)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("删除", systemImage: "trash", role: .destructive) { recents.remove(term) }
                                    Button("清除全部搜索记录", systemImage: "xmark.circle") { recents.clear() }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.top, 4)
                }

                let columns = chartColumns
                if !columns.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        FeedSectionHeader(title: "排行榜", more: chartsMore)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 18) {
                                ForEach(columns) { column in
                                    ChartColumn(chart: column.chart, songs: column.songs, source: column.source)
                                        .containerRelativeFrame(.horizontal) { width, _ in max(260, width - 64) }
                                }
                            }
                            .scrollTargetLayout()
                            .padding(.horizontal, 20)
                        }
                        .scrollTargetBehavior(.viewAligned)
                    }
                } else if chartsLoading {
                    VStack(alignment: .leading, spacing: 14) {
                        FeedSectionHeader(title: "排行榜")
                        SkeletonBlock(layout: .songs)
                    }
                }

                let multiple = platforms.count > 1
                ForEach(blocks) { block in
                    FeedBlock(section: block.section, source: block.source, feed: store.feed(block.source.id),
                              showMark: multiple,
                              gridCollections: block.section.id.hasPrefix("shelf:") || block.section.id == "highQuality")
                }

                if plugins.installedCount == 0 {
                    VStack(spacing: 10) {
                        Text("安装插件后，这里会显示排行榜、歌单广场和新歌")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("安装插件") { ui.openPluginSources() }
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                    .padding(.horizontal, 30)
                }
            }
            .padding(.bottom, 28)
        }
        .measureWidth($pageWidth)
        .homeCardMetrics(pageWidth: pageWidth)
        .refreshable { await store.loadAll(allPlatforms, refresh: true) }
        .task(id: reloadKey) { await store.loadAll(platforms, refresh: false) }
    }
}

/// Search results: 在线 (type tabs + platform filter) or 资料库 (local songs, albums, artists).
@MainActor
struct SearchResultsList: View {
    let query: String
    @Binding var scope: SearchScope
    let online: OnlineSearchModel
    @Binding var platformFilter: String?

    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @State private var plugins = PluginManager.shared

    private var trimmed: String { query }

    var body: some View {
        List {
            Picker("范围", selection: $scope) {
                Text("在线").tag(SearchScope.online)
                Text("资料库").tag(SearchScope.library)
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)

            switch scope {
            case .online:
                if online.lastQuery != trimmed && !plugins.searchablePlatforms.isEmpty {
                    Label("按搜索键在 \(plugins.searchablePlatforms.map(\.shortName).joined(separator: "、")) 中搜索", systemImage: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                } else {
                    OnlineSearchResultsView(model: online, filter: $platformFilter)
                }
            case .library:
                librarySection
            }
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private var librarySection: some View {
        if trimmed.isEmpty {
            Text("输入歌曲名、艺人或专辑")
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
        } else {
            let songs = library.search(trimmed)
            let albums = library.albums.filter {
                $0.name.localizedCaseInsensitiveContains(trimmed) || $0.artist.localizedCaseInsensitiveContains(trimmed)
            }
            let artists = library.artists.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }

            if songs.isEmpty && albums.isEmpty && artists.isEmpty {
                ContentUnavailableView.search(text: trimmed)
                    .listRowSeparator(.hidden)
            }

            if !artists.isEmpty {
                Section("艺人") {
                    ForEach(artists.prefix(8)) { artist in
                        NavigationLink(value: ArtistRoute(name: artist.name)) {
                            Label(artist.name, systemImage: "music.mic")
                        }
                    }
                }
            }
            if !albums.isEmpty {
                Section("专辑") {
                    ForEach(albums.prefix(8)) { album in
                        NavigationLink(value: AlbumRoute(id: album.id)) {
                            HStack(spacing: 12) {
                                ArtworkView(trackID: album.artworkTrackID, cornerRadius: 5, pixelSize: 120)
                                    .frame(width: 44, height: 44)
                                VStack(alignment: .leading) {
                                    Text(album.name).lineLimit(1)
                                    Text(album.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            if !songs.isEmpty {
                Section("歌曲") {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, track in
                        TrackRow(track: track)
                            .onTapGesture { player.play(songs, startAt: index) }
                            .contextMenu { TrackContextMenu(track: track) }
                    }
                }
            }
        }
    }
}

/// Opens 设置 (sheet).
@MainActor
struct SettingsToolbarButton: View {
    @Environment(UIState.self) private var ui

    var body: some View {
        Button {
            ui.showSettings = true
        } label: {
            Label("设置", systemImage: "gearshape")
        }
        .help("设置")
    }
}
