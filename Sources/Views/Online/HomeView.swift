import SwiftUI

/// 主页: per-platform online content from the installed plugins.
@MainActor
struct HomeView: View {
    @State private var plugins = PluginManager.shared
    @AppStorage("home.platform") private var selectedID = ""
    @Environment(UIState.self) private var ui

    private var platforms: [PlatformSource] { HomeFeedStore.homePlatforms(plugins) }
    private var current: PlatformSource? { platforms.first { $0.id == selectedID } ?? platforms.first }
    private var pluginsStarting: Bool { plugins.states.values.contains(.starting) }

    var body: some View {
        Group {
            if let current {
                HomePlatformPage(source: current, platforms: platforms, selectedID: $selectedID)
                    .id(current.id)
            } else if pluginsStarting {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        SkeletonBlock(layout: .collections)
                        SkeletonBlock(layout: .songs)
                        SkeletonBlock(layout: .collections)
                    }
                    .padding(.top, 12)
                }
            } else if plugins.installedCount == 0 {
                ContentUnavailableView {
                    Label("未安装插件", systemImage: "puzzlepiece.extension")
                } description: {
                    Text("YueTune 不内置任何音乐平台。从插件源安装网易云音乐、汽水音乐、QQ 音乐等插件后，主页会显示每日推荐、歌单、排行榜和新歌。")
                } actions: {
                    Button("打开插件源") { ui.openPluginSources() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView {
                    Label("没有可显示的平台", systemImage: "music.note.house")
                } description: {
                    Text("已安装的插件没有启用，或没有提供主页内容（推荐、排行榜、歌单广场）。")
                } actions: {
                    Button("管理插件") { ui.openPlugins() }
                        .buttonStyle(.borderedProminent)
                    Button("打开插件源") { ui.openPluginSources() }
                }
            }
        }
        .navigationTitle("主页")
    }
}

@MainActor
private struct HomePlatformPage: View {
    let source: PlatformSource
    let platforms: [PlatformSource]
    @Binding var selectedID: String

    @State private var store = HomeFeedStore.shared
    @State private var accounts = AccountStore.shared
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui

    private var feed: PlatformHomeFeed { store.feed(source.id) }
    private var account: PluginAccount? { accounts.activeAccount(for: source.id) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if platforms.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(platforms) { p in
                                PlatformChip(source: p, selected: p.id == source.id) { selectedID = p.id }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 2)
                    }
                }

                if feed.pluginMissing {
                    OnlineErrorView(message: "\(source.name)插件没有运行。可以在 设置 → 插件 中重新启动它。") {
                        Task { await feed.load(refresh: false) }
                    }
                } else {
                    heroRow

                    if account == nil, source.canLogin {
                        LoginNeededCard(source: source)
                    }

                    ForEach(feed.visibleSections) { section in
                        sectionView(section)
                    }

                    if let message = feed.allFailed {
                        OnlineErrorView(message: message) { Task { await feed.load(refresh: false) } }
                    } else if !feed.isLoading, feed.visibleSections.isEmpty, !feed.hero.hasDaily {
                        ContentUnavailableView("暂时没有内容", systemImage: "music.note.house",
                                               description: Text(feed.needsLogin ? "\(source.name)的主页内容需要登录后才能查看。" : "下拉刷新试试。"))
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(alignment: .top) { platformTint }
        .refreshable { await feed.load(refresh: true) }
        .task(id: account?.id) { await feed.loadIfNeeded() }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await feed.load(refresh: true) }
                } label: {
                    if feed.isLoading { ProgressView().controlSize(.small) } else { Label("刷新", systemImage: "arrow.clockwise") }
                }
                .help("刷新")
                .disabled(feed.isLoading)
            }
            if account != nil {
                ToolbarItem {
                    NavigationLink(value: OnlineRoute.profile(sourceID: source.id)) {
                        Label("我的", systemImage: "person.crop.circle")
                    }
                    .help("我的\(source.shortName)")
                }
            }
        }
    }

    private var platformTint: some View {
        let colors = PlatformStyle.colors(for: source)
        return LinearGradient(colors: [colors[0].opacity(0.22), colors[1].opacity(0.08), .clear],
                              startPoint: .top, endPoint: .bottom)
            .frame(height: 360)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
    }

    // MARK: Hero

    @ViewBuilder
    private var heroRow: some View {
        let hero = feed.hero
        if hero.hasDaily || hero.hasFM || account != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    if hero.hasDaily { dailyCard(hero) }
                    if hero.hasFM { fmCard(hero) }
                    if account != nil, PluginManager.shared.client(for: source.id)?.supports("library@1", "getLikedSongs") == true {
                        NavigationLink(value: OnlineRoute.songs(sourceID: source.id, kind: .liked, title: "我喜欢的音乐")) {
                            HeroCard(title: "我喜欢的音乐", subtitle: account?.nickname ?? "", symbol: "heart.fill",
                                     colors: [Color(red: 0.93, green: 0.36, blue: 0.55), Color(red: 0.98, green: 0.62, blue: 0.70)])
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private func dailyCard(_ hero: HomeHero) -> some View {
        let colors = PlatformStyle.colors(for: source)
        let day = Calendar.current.component(.day, from: Date())
        switch hero.daily {
        case .authRequired:
            Button { ui.loginSourceID = source.id } label: {
                HeroCard(title: hero.dailyTitle, subtitle: "登录后查看", bigText: String(format: "%02d", day),
                         symbol: "lock.fill", colors: [colors[0], colors[1]], loading: false)
            }
            .buttonStyle(.plain)
        case .failed(let message):
            Button { Task { await feed.load(refresh: true) } } label: {
                HeroCard(title: hero.dailyTitle, subtitle: message, bigText: String(format: "%02d", day),
                         symbol: "arrow.clockwise", colors: [colors[0], colors[1]], loading: false)
            }
            .buttonStyle(.plain)
        default:
            NavigationLink(value: OnlineRoute.songs(sourceID: source.id, kind: .daily, title: hero.dailyTitle)) {
                HeroCard(title: hero.dailyTitle, subtitle: hero.dailyNote ?? "根据你的口味每日更新", bigText: String(format: "%02d", day),
                         symbol: nil, colors: [colors[0], colors[1]], loading: hero.daily.isLoading,
                         playAction: hero.dailySongs.isEmpty ? nil : { player.playRemote(hero.dailySongs) })
            }
            .buttonStyle(.plain)
        }
    }

    private func fmCard(_ hero: HomeHero) -> some View {
        let colors = PlatformStyle.colors(for: source)
        return Button {
            Task { await feed.playFM(player: player) }
        } label: {
            HeroCard(title: "私人 FM", subtitle: hero.fm.needsLogin ? "需要登录" : "一键收听，越听越懂你",
                     symbol: "radio.fill", colors: [colors[2], colors.count > 3 ? colors[3] : colors[1]],
                     loading: hero.fm == .loading)
        }
        .buttonStyle(.plain)
    }

    // MARK: Sections

    @ViewBuilder
    private func sectionView(_ section: HomeSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            OnlineSectionHeader(title: section.title, more: section.state == .loaded ? section.more : nil)
            if section.layout == .regional {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(HomeRegion.allCases) { region in
                            TextChip(title: region.title, selected: feed.region == region) {
                                Task { await feed.loadRegion(region) }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            if section.state.isLoading && !section.hasContent {
                SkeletonBlock(layout: section.layout)
            } else {
                content(section)
            }
        }
    }

    @ViewBuilder
    private func content(_ section: HomeSection) -> some View {
        switch section.layout {
        case .songs, .regional:
            if section.songs.isEmpty {
                Text("暂无歌曲").font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
            } else {
                SongGridBlock(songs: section.songs, rows: min(4, section.songs.count))
            }
        case .collections, .mine:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(section.collections) { CollectionCard(collection: $0) }
                }
                .padding(.horizontal, 16)
            }
        case .charts:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(section.collections.prefix(20)) { ChartCard(chart: $0) }
                }
                .padding(.horizontal, 16)
            }
        case .artists:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(section.collections.prefix(30)) { ArtistCircle(artist: $0) }
                }
                .padding(.horizontal, 16)
            }
        case .scenes:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(section.scenes.indices, id: \.self) { i in
                        let scene = section.scenes[i]
                        TextChip(title: scene["title"]?.stringValue ?? "场景") {
                            Task { await SceneRadio.play(sourceID: source.id, scene: scene, radio: nil, player: player) }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        case .shelves:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(section.shelves) { shelf in
                        NavigationLink(value: OnlineRoute.grid(sourceID: source.id, kind: .shelf(shelf.id), title: shelf.title)) {
                            Text(shelf.title)
                                .font(.subheadline)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        case .hero:
            EmptyView()
        }
    }
}

/// A big gradient card on top of 主页.
@MainActor
struct HeroCard: View {
    let title: String
    let subtitle: String
    var bigText: String?
    var symbol: String?
    let colors: [Color]
    var loading = false
    var playAction: (() -> Void)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(.white.opacity(0.12)).frame(width: 140).offset(x: 110, y: 50)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let bigText {
                        Text(bigText).font(.system(size: 40, weight: .heavy, design: .rounded))
                    } else if let symbol {
                        Image(systemName: symbol).font(.system(size: 30, weight: .semibold))
                    }
                    Spacer()
                    if loading {
                        ProgressView().tint(.white)
                    } else if bigText != nil, let symbol {
                        Image(systemName: symbol).font(.headline)
                    }
                }
                Spacer(minLength: 0)
                Text(title).font(.headline)
                Text(subtitle).font(.caption).opacity(0.9).lineLimit(1)
            }
            .padding(14)
            if let playAction {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button(action: playAction) {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 32))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(colors[0], .white)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
            }
        }
        .foregroundStyle(.white)
        .frame(width: 200, height: 130)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: colors[0].opacity(0.3), radius: 8, y: 4)
    }
}
