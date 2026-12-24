import SwiftUI

/// 推荐: greeting card, then (signed in) 专属精选推荐 and every shown platform's
/// blocks merged by kind like the original (听歌模式, song blocks, 电台, 为你打造,
/// 推荐歌单, 新碟上架, 推荐歌手), each marked with its platform.
///
/// Signed out, a platform contributes only what plays without an account
/// (近期热播, 分地区热门, public 推荐歌单, 新碟, 歌手 …); personal blocks never
/// show as placeholders. With no platform signed in, one compact 登录 row sits
/// under the greeting. Blocks that fail or turn out empty disappear silently.
@MainActor
struct RecommendView: View {
    @State private var plugins = PluginManager.shared
    @State private var store = HomeFeedStore.shared
    @State private var accounts = AccountStore.shared
    @State private var visibility = PlatformVisibilityStore.shared
    @AppStorage("recommend.loginPromptDismissedAt") private var promptDismissedAt: Double = 0
    @Environment(UIState.self) private var ui
    @State private var pageWidth: CGFloat = 390

    /// Every platform the user shows (pull to refresh retries all of them).
    private var allPlatforms: [PlatformSource] { HomeFeedStore.homePlatforms(plugins) }
    /// The platforms shown now.
    private var platforms: [PlatformSource] { store.shownPlatforms(plugins, accounts: accounts) }

    private var reloadKey: String {
        platforms.map { "\($0.id):\(accounts.activeAccount(for: $0.id)?.id.uuidString ?? "-")" }.joined(separator: ",")
    }

    private var featured: [FeaturedItem] {
        platforms.flatMap { source in
            store.feed(source.id).featuredCards.map { FeaturedItem(source: source, kind: $0) }
        }
    }

    private struct Block: Identifiable {
        let source: PlatformSource
        let section: HomeSection
        var id: String { "\(source.id):\(section.id)" }
    }

    private var blocks: [Block] {
        let list = platforms
        let merged = HomeOrdering.merge(list.map { store.feed($0.id).recommendSections }, rank: { $0.rank })
        return merged.map { Block(source: list[$0.platform], section: $0.section) }
    }

    private var loginablePlatforms: [PlatformSource] {
        // Only platforms the user keeps selected (✓) in 设置 → 账号管理.
        plugins.platformSources.filter { $0.canLogin && $0.mode == .enabled && visibility.isShown($0.id) }
    }

    private var showLoginPrompt: Bool {
        let signedIn = loginablePlatforms.filter { accounts.activeAccount(for: $0.id) != nil }.count
        return LoginPromptRule.shouldShow(loginablePlatforms: loginablePlatforms.count, signedInPlatforms: signedIn,
                                          dismissedAt: promptDismissedAt > 0 ? Date(timeIntervalSince1970: promptDismissedAt) : nil,
                                          now: Date())
    }

    private var isStarting: Bool {
        plugins.states.values.contains(.starting) || platforms.contains { store.feed($0.id).isLoading }
    }

    var body: some View {
        ScrollView {
                LazyVStack(alignment: .leading, spacing: 32) {
                    VStack(alignment: .leading, spacing: 14) {
                        GreetingCard()
                        if showLoginPrompt {
                            LoginPromptRow(platforms: loginablePlatforms, open: { ui.openLogin() }) {
                                withAnimation(.easeOut(duration: 0.25)) { promptDismissedAt = Date().timeIntervalSince1970 }
                            }
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)

                    let items = featured
                    if !items.isEmpty { FeaturedCarousel(items: items) }

                    let list = blocks
                    ForEach(list) { block in
                        FeedBlock(section: block.section, source: block.source, feed: store.feed(block.source.id))
                    }

                    if list.isEmpty && items.isEmpty {
                        if isStarting && !platforms.isEmpty {
                            loadingPlaceholder
                        } else {
                            emptyState
                        }
                    }
                }
                .padding(.bottom, 28)
                .animation(.easeOut(duration: 0.25), value: blockIDs)
        }
        .measureWidth($pageWidth)
        .homeCardMetrics(pageWidth: pageWidth)
        .navigationTitle("推荐")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
        .refreshable { await store.loadAll(allPlatforms, refresh: true) }
        .task(id: reloadKey) { await store.loadAll(platforms, refresh: false) }
    }

    private var blockIDs: [String] { blocks.map(\.id) }

    /// Shown while the plugins start: two blocks' worth of skeleton with header bars.
    private var loadingPlaceholder: some View {
        VStack(alignment: .leading, spacing: 32) {
            ForEach([HomeSection.Layout.collections, .songs], id: \.self) { layout in
                VStack(alignment: .leading, spacing: 14) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.gray.opacity(0.16))
                        .frame(width: 130, height: 22)
                        .padding(.horizontal, 20)
                        .shimmering()
                    SkeletonBlock(layout: layout)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            if !allDeselected {
                Image(systemName: "music.note.house")
                    .font(.system(size: 40))
                    .foregroundStyle(.tertiary)
            }
            Text(emptyMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if plugins.installedCount == 0 {
                Button("安装插件") { ui.openPluginSources() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            } else if allDeselected {
                EmptyView()
            } else if allPlatforms.isEmpty {
                Button("管理插件") { ui.openPlugins() }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 360)
    }

    private var hasHiddenPlatforms: Bool {
        plugins.platformSources.contains { !visibility.isShown($0.id) }
    }

    /// Nothing to show because the user deselected every platform.
    private var allDeselected: Bool { allPlatforms.isEmpty && hasHiddenPlatforms }

    private var emptyMessage: String {
        if plugins.installedCount == 0 { return "安装平台插件后，这里会显示推荐歌单、新歌和热门歌曲" }
        // Every platform deselected in 设置 → 账号管理: the original just says 无内容.
        if allDeselected { return "无内容" }
        if allPlatforms.isEmpty { return "已安装的插件没有推荐内容" }
        return "暂时没有内容，下拉刷新试试"
    }
}
