import SwiftUI

/// 推荐: greeting card, then every platform's personal content
/// (专属精选推荐 carousel, 猜你喜欢 / 为你打造 / 推荐歌单 / 听歌模式 …), each block
/// marked with its platform. "无内容" when nothing is available.
@MainActor
struct RecommendView: View {
    @State private var plugins = PluginManager.shared
    @State private var store = HomeFeedStore.shared
    @State private var accounts = AccountStore.shared
    @Environment(UIState.self) private var ui

    private var platforms: [PlatformSource] { HomeFeedStore.homePlatforms(plugins) }

    private var reloadKey: String {
        platforms.map { "\($0.id):\(accounts.activeAccount(for: $0.id)?.id.uuidString ?? "-")" }.joined(separator: ",")
    }

    private var featured: [FeaturedItem] {
        platforms.flatMap { source -> [FeaturedItem] in
            let hero = store.feed(source.id).hero
            var items: [FeaturedItem] = []
            if hero.hasDaily { items.append(FeaturedItem(source: source, kind: .daily)) }
            if hero.hasFM { items.append(FeaturedItem(source: source, kind: .fm)) }
            return items
        }
    }

    private func sections(_ source: PlatformSource) -> [HomeSection] {
        store.feed(source.id).visibleSections.filter { $0.placement == .recommend }
    }

    private var hasContent: Bool {
        !featured.isEmpty || platforms.contains { !sections($0).isEmpty }
    }

    private var isLoading: Bool {
        plugins.states.values.contains(.starting) || platforms.contains { store.feed($0.id).isLoading }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                GreetingCard()
                    .padding(.horizontal, 20)
                    .padding(.top, 4)

                if hasContent {
                    if !featured.isEmpty { FeaturedCarousel(items: featured) }
                    ForEach(platforms) { source in
                        let feed = store.feed(source.id)
                        if feed.pluginMissing {
                            OnlineErrorView(message: "\(source.name)插件没有运行。可以在 设置 → 插件 中重新启动它。") {
                                Task { await feed.load(refresh: false) }
                            }
                        }
                        ForEach(sections(source)) { section in
                            VStack(alignment: .leading, spacing: 14) {
                                FeedSectionHeader(title: section.title, source: source,
                                                  more: section.state == .loaded ? section.more : nil)
                                FeedSectionContent(section: section, source: source, feed: feed)
                            }
                        }
                    }
                } else if isLoading {
                    VStack(alignment: .leading, spacing: 28) {
                        SkeletonBlock(layout: .collections)
                        SkeletonBlock(layout: .songs)
                    }
                } else {
                    emptyState
                }
            }
            .padding(.bottom, 24)
        }
        .navigationTitle("推荐")
        .refreshable { await store.loadAll(platforms, refresh: true) }
        .task(id: reloadKey) { await store.loadAll(platforms, refresh: false) }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Text("无内容")
                .font(.title3)
                .foregroundStyle(.secondary)
            if plugins.installedCount == 0 {
                Button("安装插件") { ui.openPluginSources() }
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
            } else if platforms.isEmpty {
                Button("管理插件") { ui.openPlugins() }
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 420)
    }
}
