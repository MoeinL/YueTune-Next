import SwiftUI

// Building blocks of 推荐 and 探索 (both read the per-platform HomeFeedStore feeds).

// MARK: - Greeting

/// Pink gradient card on top of 推荐: 早上好/中午好/下午好/晚上好 · YueTune · 今天想听什么？
@MainActor
struct GreetingCard: View {
    var body: some View {
        TimelineView(.everyMinute) { context in
            HStack(spacing: 18) {
                ZStack {
                    Circle().fill(.white.opacity(0.22))
                    Image(systemName: "music.note")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)
                }
                .frame(width: 62, height: 62)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Greeting.text(for: context.date))
                        .font(.system(size: 22, weight: .bold))
                    Text(Greeting.subtitle)
                        .font(.subheadline)
                        .opacity(0.88)
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .background {
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 0.91, green: 0.55, blue: 0.68),
                                                  Color(red: 0.83, green: 0.38, blue: 0.53),
                                                  Color(red: 0.76, green: 0.25, blue: 0.42)],
                                         startPoint: .leading, endPoint: .trailing))
            }
            .shadow(color: Color(red: 0.85, green: 0.35, blue: 0.5).opacity(0.3), radius: 18, y: 8)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 登录 prompt

/// One compact row under the greeting when no platform is signed in:
/// platform marks, 「登录音乐平台」, what it unlocks, and a close button.
@MainActor
struct LoginPromptRow: View {
    let platforms: [PlatformSource]
    let open: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    HStack(spacing: -8) {
                        ForEach(platforms.prefix(3)) { source in
                            SourceMarkView(source: source, size: 15, color: .white)
                                .frame(width: 30, height: 30)
                                .background(PlatformStyle.cardGradient(for: source), in: Circle())
                                .overlay(Circle().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
                                .background(Circle().fill(.background).padding(-1.5))
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录音乐平台")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("解锁每日推荐、私人 FM 和你的歌单")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("不再提示")
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Section header

/// Title with an optional platform mark and a pink chevron when the block has a 「更多」 page.
@MainActor
struct FeedSectionHeader: View {
    let title: String
    var source: PlatformSource?
    var more: OnlineRoute?

    var body: some View {
        Group {
            if let more {
                NavigationLink(value: more) { label(chevron: true) }
                    .buttonStyle(.plain)
            } else {
                label(chevron: false)
            }
        }
        .padding(.horizontal, 20)
    }

    private func label(chevron: Bool) -> some View {
        HStack(spacing: 8) {
            if let source {
                SourceMarkView(source: source, size: 22, color: .primary)
            }
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
            if chevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 28)
        .contentShape(Rectangle())
    }
}

/// Width of the square cards on 推荐 / 探索 (two and a peek across the page).
private struct HomeCardWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 176
}

/// Width of the 推荐 / 探索 page.
private struct HomePageWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 390
}

@MainActor
extension View {
    /// Keeps `width` equal to this view's width (without wrapping it in a GeometryReader).
    func measureWidth(_ width: Binding<CGFloat>) -> some View {
        background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { if geo.size.width > 0 { width.wrappedValue = geo.size.width } }
                    .onChange(of: geo.size.width) { _, w in if w > 0 { width.wrappedValue = w } }
            }
        }
    }

    /// Sets the card width of 推荐 / 探索 from the page width.
    func homeCardMetrics(pageWidth: CGFloat) -> some View {
        environment(\.homePageWidth, pageWidth)
            .environment(\.homeCardWidth, CGFloat(HomeMetrics.cardWidth(container: Double(pageWidth))))
    }
}

extension EnvironmentValues {
    var homePageWidth: CGFloat {
        get { self[HomePageWidthKey.self] }
        set { self[HomePageWidthKey.self] = newValue }
    }

    var homeCardWidth: CGFloat {
        get { self[HomeCardWidthKey.self] }
        set { self[HomeCardWidthKey.self] = newValue }
    }
}

/// One block of 推荐 / 探索: header (with 「更多」 once loaded) and its content.
@MainActor
struct FeedBlock: View {
    let section: HomeSection
    let source: PlatformSource
    let feed: PlatformHomeFeed
    var showMark = true
    var gridCollections = false

    private var more: OnlineRoute? {
        guard section.state == .loaded, section.hasContent else { return nil }
        if let more = section.more { return more }
        if (section.layout == .songs || section.layout == .regional), section.songs.count > 3 {
            return .songList(title: section.title, songs: section.songs)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FeedSectionHeader(title: section.title, source: showMark ? source : nil, more: more)
            FeedSectionContent(section: section, source: source, feed: feed, gridCollections: gridCollections)
        }
        .transition(.opacity)
    }
}

// MARK: - Featured carousel (专属精选推荐)

/// One big card of a signed-in platform: 每日推荐, 连续推荐 (私人 FM) or a 推荐歌单.
struct FeaturedItem: Identifiable {
    let source: PlatformSource
    let kind: FeaturedRule.Kind
    var id: String { "\(source.id):\(kind.rawValue)" }
}

@MainActor
struct FeaturedCarousel: View {
    let items: [FeaturedItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FeedSectionHeader(title: "专属精选推荐")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(items) { item in
                        FeaturedCard(item: item)
                            .containerRelativeFrame(.horizontal) { width, _ in max(260, width - 72) }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollClipDisabled()
        }
    }
}

@MainActor
struct FeaturedCard: View {
    let item: FeaturedItem
    @State private var store = HomeFeedStore.shared
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui

    private var feed: PlatformHomeFeed { store.feed(item.source.id) }

    var body: some View {
        let hero = feed.hero
        switch item.kind {
        case .daily:
            switch hero.daily {
            case .authRequired:
                // The saved session expired: signing in again brings the card back.
                Button { ui.loginSourceID = item.source.id } label: {
                    face(kicker: "专属推荐", title: hero.dailyTitle, detail: "登录已过期，点按重新登录", cover: nil, loading: false)
                }
                .buttonStyle(.plain)
            case .failed:
                Button { Task { await feed.load(refresh: true) } } label: {
                    face(kicker: "专属推荐", title: hero.dailyTitle, detail: "没有载入，点按重试", cover: nil, loading: false)
                }
                .buttonStyle(.plain)
            default:
                NavigationLink(value: OnlineRoute.songs(sourceID: item.source.id, kind: .daily, title: hero.dailyTitle)) {
                    face(kicker: "专属推荐", title: hero.dailyTitle, detail: dailyDetail(hero), cover: hero.dailySongs.first?.coverURL,
                         loading: hero.daily.isLoading,
                         play: hero.dailySongs.isEmpty ? nil : { player.playRemote(hero.dailySongs) })
                }
                .buttonStyle(.plain)
            }
        case .mix:
            Button { Task { await feed.playFM(player: player) } } label: {
                face(kicker: FeaturedRule.mixKicker,
                     title: FeaturedRule.mixTitle(sourceID: item.source.id, shortName: item.source.shortName),
                     detail: FeaturedRule.mixDetail,
                     cover: hero.fmCover ?? hero.dailySongs.dropFirst(3).first?.coverURL, loading: hero.fm == .loading)
            }
            .buttonStyle(.plain)
        case .playlist:
            if let list = feed.featuredPlaylist {
                NavigationLink(value: OnlineRoute.collection(list)) {
                    face(kicker: "推荐歌单", title: list.title, detail: list.creatorName ?? item.source.name,
                         cover: list.coverURL, loading: false)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func dailyDetail(_ hero: HomeHero) -> String {
        var seen = Set<String>()
        let names = hero.dailySongs.flatMap { $0.artists.map(\.name) }.filter { !$0.isEmpty && seen.insert($0).inserted }
        if !names.isEmpty { return names.prefix(6).joined(separator: "、") }
        return hero.dailyNote ?? "根据你的口味每日更新"
    }

    private func face(kicker: String, title: String, detail: String, cover: URL?, loading: Bool,
                      play: (() -> Void)? = nil) -> some View {
        ZStack(alignment: .bottomLeading) {
            PlatformStyle.cardGradient(for: item.source)
            if let cover {
                Color.clear.overlay {
                    RemoteCoverImage(url: cover, cornerRadius: 0, pixels: 700)
                        .aspectRatio(1, contentMode: .fill)
                }
                .clipped()
            }
            LinearGradient(colors: [.black.opacity(0.3), .clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 3) {
                Text(kicker).font(.system(size: 13, weight: .medium)).opacity(0.85)
                Text(title).font(.system(size: 22, weight: .bold)).lineLimit(1)
                Text(detail).font(.system(size: 14)).opacity(0.9).lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.bottom, 18)
            .padding(.trailing, play == nil ? 18 : 64)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 6) {
                if loading { ProgressView().tint(.white).controlSize(.small) }
                SourceMarkView(source: item.source, size: 18, color: .white)
                Text(item.source.shortName).font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(16)
        }
        .overlay(alignment: .bottomTrailing) {
            if let play {
                Button(action: play) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.25), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(16)
                .accessibilityLabel("播放")
            }
        }
        .frame(height: 220)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 5)
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}

// MARK: - Cards

/// Square card of 推荐 / 探索: cover (play count on playlists, ▶︎ on radios), title,
/// artist under albums. The block header already names the platform.
@MainActor
struct HomeCollectionCard: View {
    let collection: RemoteCollection
    var width: CGFloat
    /// Shows the platform mark on the cover (mixed lists such as 收藏的专辑).
    var badge = false
    @Environment(PlayerService.self) private var player
    @State private var plugins = PluginManager.shared

    static func height(width: CGFloat, kind: RemoteCollection.Kind) -> CGFloat {
        width + 8 + (kind == .album ? 40 : 42)
    }

    var body: some View {
        if collection.isRadio {
            Button {
                Task { await SceneRadio.play(sourceID: collection.sourceID, scene: nil, radio: collection, player: player) }
            } label: { content }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: OnlineRoute.collection(collection)) { content }
                .buttonStyle(.plain)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            RemoteCoverImage(url: collection.coverURL, cornerRadius: 22, pixels: Int(width * 2.5),
                             placeholderSymbol: collection.kind == .album ? "square.stack" : "music.note")
                .frame(width: width, height: width)
                .overlay(alignment: .topTrailing) {
                    if let plays = collection.playCount, plays > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill").font(.system(size: 8, weight: .bold))
                            Text(OnlineFormat.count(plays)).font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.32), in: Capsule())
                        .padding(9)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if badge {
                        SourceMarkView(source: plugins.platform(collection.sourceID), size: 15, color: .white)
                            .padding(5)
                            .background(.black.opacity(0.3), in: Circle())
                            .padding(9)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if collection.isRadio {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 30))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .padding(8)
                    }
                }
                .shadow(color: .black.opacity(0.1), radius: 6, y: 3)
            if collection.kind == .album {
                VStack(alignment: .leading, spacing: 2) {
                    Text(collection.title).font(.system(size: 16)).lineLimit(1)
                    Text(collection.subtitle).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(width: width, alignment: .leading)
            } else {
                Text(collection.title)
                    .font(.system(size: 16))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(width: width, alignment: .topLeading)
            }
        }
        .frame(width: width, alignment: .topLeading)
        .contentShape(Rectangle())
    }
}

/// 听歌模式 tile: colored gradient square with a symbol and the scene's name.
@MainActor
struct SceneTile: View {
    let title: String
    let index: Int
    var size: CGFloat = 118

    var body: some View {
        let p = SceneStyle.palette(at: index)
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Color(hex: p.0) ?? .purple, Color(hex: p.1) ?? .blue],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(.white.opacity(0.12)).frame(width: size * 0.9).offset(x: size * 0.45, y: -size * 0.1)
            VStack(alignment: .leading) {
                Image(systemName: SceneStyle.symbol(for: title))
                    .font(.system(size: size * 0.26, weight: .semibold))
                Spacer(minLength: 0)
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .padding(12)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

// MARK: - Section content

/// The body of one feed block (songs, cards, artists, scenes, shelves).
@MainActor
struct FeedSectionContent: View {
    let section: HomeSection
    let source: PlatformSource
    let feed: PlatformHomeFeed
    /// 探索 shows playlist shelves as a two-column grid.
    var gridCollections = false
    @Environment(PlayerService.self) private var player
    @Environment(\.homeCardWidth) private var cardWidth
    @Environment(\.homePageWidth) private var pageWidth

    var body: some View {
        if section.state.isLoading && !section.hasContent && section.layout != .regional {
            SkeletonBlock(layout: section.layout, cardWidth: cardWidth)
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section.layout {
        case .songs, .regional:
            VStack(alignment: .leading, spacing: 12) {
                if section.layout == .regional {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(HomeRegion.allCases) { region in
                                TextChip(title: region.title, selected: feed.region == region) {
                                    Task { await feed.loadRegion(region) }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                if section.songs.isEmpty {
                    SkeletonBlock(layout: .songs, cardWidth: cardWidth)
                        .opacity(section.state.isLoading ? 1 : 0)
                        .overlay {
                            if !section.state.isLoading {
                                Text("暂无歌曲").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                } else {
                    SongGridBlock(songs: section.songs, rows: min(3, section.songs.count))
                }
            }
        case .collections:
            let isAlbum = section.collections.first?.kind == .album
            if gridCollections {
                let w = max(120, (pageWidth - 56) / 2)
                LazyVGrid(columns: [GridItem(.fixed(w), spacing: 16), GridItem(.fixed(w), spacing: 16)],
                          alignment: .leading, spacing: 20) {
                    ForEach(section.collections.prefix(6)) { HomeCollectionCard(collection: $0, width: w) }
                }
                .padding(.horizontal, 20)
            } else {
                let rows = HomeMetrics.collectionRows(count: section.collections.count, isAlbum: isAlbum)
                let height = HomeCollectionCard.height(width: cardWidth, kind: isAlbum ? .album : .playlist)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHGrid(rows: Array(repeating: GridItem(.fixed(height), spacing: 22, alignment: .top), count: rows),
                              alignment: .top, spacing: CGFloat(HomeMetrics.spacing)) {
                        ForEach(section.collections) { HomeCollectionCard(collection: $0, width: cardWidth) }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, CGFloat(HomeMetrics.margin))
                }
                .scrollTargetBehavior(.viewAligned)
                .frame(height: CGFloat(rows) * height + CGFloat(rows - 1) * 22)
            }
        case .charts:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(section.collections.prefix(20)) { ChartCard(chart: $0) }
                }
                .padding(.horizontal, 20)
            }
        case .artists:
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(section.collections.prefix(30)) { ArtistCircle(artist: $0, size: 84) }
                }
                .padding(.horizontal, 20)
            }
        case .scenes:
            let rows = section.scenes.count > 4 ? 2 : 1
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(118), spacing: 14), count: rows), spacing: 14) {
                    ForEach(section.scenes.indices, id: \.self) { i in
                        let scene = section.scenes[i]
                        let title = scene["title"]?.stringValue ?? "场景"
                        Button {
                            Task { await SceneRadio.play(sourceID: source.id, scene: scene, radio: nil, player: player) }
                        } label: {
                            SceneTile(title: title, index: i)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(title)
                    }
                }
                .padding(.horizontal, 20)
            }
            .frame(height: CGFloat(rows) * 118 + CGFloat(rows - 1) * 14)
        case .shelves:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(section.shelves) { shelf in
                        NavigationLink(value: OnlineRoute.grid(sourceID: source.id, kind: .shelf(shelf.id), title: shelf.title)) {
                            Text(shelf.title)
                                .font(.subheadline)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.accentColor.opacity(0.13), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }
}

// MARK: - 排行榜 columns (探索)

/// One chart as a column: header row, then its top songs with rank numbers.
@MainActor
struct ChartColumn: View {
    let chart: RemoteCollection
    let songs: [RemoteSong]
    let source: PlatformSource?
    @Environment(PlayerService.self) private var player

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink(value: OnlineRoute.collection(chart)) {
                HStack(spacing: 12) {
                    RemoteCoverImage(url: chart.coverURL, cornerRadius: 8, pixels: 140, placeholderSymbol: "chart.bar")
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            SourceMarkView(source: source, size: 16, color: .primary)
                            Text(chart.title).font(.headline).lineLimit(1)
                        }
                        Text(source?.name ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if songs.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
            } else {
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    Button { player.playRemote(songs, startAt: index) } label: {
                        HStack(spacing: 12) {
                            RemoteCoverImage(url: song.coverURL, cornerRadius: 8, pixels: 140)
                                .frame(width: 52, height: 52)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(song.title).font(.body).lineLimit(1)
                                Text(song.albumName.isEmpty ? song.artistText : "\(song.artistText) - \(song.albumName)")
                                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            VStack(spacing: 2) {
                                Text("\(index + 1)")
                                    .font(.subheadline.monospacedDigit().weight(index < 3 ? .semibold : .regular))
                                    .foregroundStyle(index < 3 ? Color(red: 0.86, green: 0.24, blue: 0.3) : Color.secondary)
                                Text("—").font(.caption2).foregroundStyle(.tertiary)
                            }
                            .frame(width: 28)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { RemoteSongMenu(song: song) }
                }
            }
        }
    }
}
