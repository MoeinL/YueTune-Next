import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Section header

@MainActor
struct OnlineSectionHeader: View {
    let title: String
    var more: OnlineRoute?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.bold())
            Spacer()
            if let more {
                NavigationLink(value: more) {
                    HStack(spacing: 2) {
                        Text("更多")
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
    }
}

// MARK: - Cards

/// Square cover with title for playlists and albums. Radios play instead of opening.
@MainActor
struct CollectionCard: View {
    let collection: RemoteCollection
    var width: CGFloat = 140

    @Environment(PlayerService.self) private var player

    var body: some View {
        if collection.isRadio {
            Button {
                Task { await SceneRadio.play(sourceID: collection.sourceID, scene: nil, radio: collection, player: player) }
            } label: { content(radio: true) }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: OnlineRoute.collection(collection)) { content(radio: false) }
                .buttonStyle(.plain)
        }
    }

    private func content(radio: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RemoteCoverImage(url: collection.coverURL, cornerRadius: 12, pixels: Int(width * 2.5),
                             placeholderSymbol: collection.kind == .album ? "square.stack" : "music.note.list")
                .frame(width: width, height: width)
                .overlay(alignment: .topTrailing) {
                    if let plays = collection.playCount, plays > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "play.fill").font(.system(size: 8))
                            Text(OnlineFormat.count(plays)).font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.35), in: Capsule())
                        .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if radio {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 28))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .padding(6)
                    }
                }
                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
            Text(collection.title)
                .font(.subheadline)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(width: width, alignment: .leading)
            let sub = collection.kind == .album ? collection.subtitle : (collection.updateNote ?? "")
            if !sub.isEmpty {
                Text(sub)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: width, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
    }
}

@MainActor
struct ArtistCircle: View {
    let artist: RemoteCollection
    var size: CGFloat = 92

    var body: some View {
        NavigationLink(value: OnlineRoute.collection(artist)) {
            VStack(spacing: 6) {
                RemoteCoverImage(url: artist.coverURL, cornerRadius: size / 2, pixels: Int(size * 2.5), placeholderSymbol: "music.mic")
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                Text(artist.title)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(width: size + 8)
            }
        }
        .buttonStyle(.plain)
    }
}

/// Chart card: cover with the chart's name and update note over a color band.
@MainActor
struct ChartCard: View {
    let chart: RemoteCollection
    var width: CGFloat = 150

    var body: some View {
        NavigationLink(value: OnlineRoute.collection(chart)) {
            ZStack(alignment: .bottomLeading) {
                RemoteCoverImage(url: chart.coverURL, cornerRadius: 14, pixels: Int(width * 2.5), placeholderSymbol: "chart.bar")
                    .frame(width: width, height: width)
                LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(chart.title).font(.subheadline.bold()).lineLimit(2)
                    if let note = chart.updateNote { Text(note).font(.caption2).opacity(0.85) }
                }
                .foregroundStyle(.white)
                .padding(10)
            }
            .frame(width: width, height: width)
            .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
    }
}

/// Compact song cell used in horizontally paged song blocks.
@MainActor
struct CompactSongCell: View {
    let song: RemoteSong
    @Environment(PlayerService.self) private var player

    private var isCurrent: Bool {
        player.currentTrack?.remote?.sourceID == song.sourceID && player.currentTrack?.remoteSong?.songID == song.songID
    }

    var body: some View {
        HStack(spacing: 10) {
            RemoteCoverImage(url: song.coverURL, cornerRadius: 6, pixels: 120)
                .frame(width: 48, height: 48)
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.35))
                        Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                            .font(.caption).foregroundStyle(.white)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .font(.subheadline)
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                Text(song.albumName.isEmpty ? song.artistText : "\(song.artistText) - \(song.albumName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if song.duration > 0 {
                Text(Formatting.time(song.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Songs laid out in columns of four, scrolling sideways.
@MainActor
struct SongGridBlock: View {
    let songs: [RemoteSong]
    var rows = 4
    @Environment(PlayerService.self) private var player

    var body: some View {
        GeometryReader { geo in
            let columnWidth = min(max(geo.size.width - 64, 240), 340)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: Array(repeating: GridItem(.fixed(56), spacing: 6), count: rows), spacing: 16) {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        Button { player.playRemote(songs, startAt: index) } label: {
                            CompactSongCell(song: song)
                        }
                        .buttonStyle(.plain)
                        .frame(width: columnWidth)
                        .contextMenu { RemoteSongMenu(song: song) }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 16)
            }
            .scrollTargetBehavior(.viewAligned)
        }
        .frame(height: CGFloat(rows) * 62)
    }
}

// MARK: - Skeletons

@MainActor
struct ShimmerModifier: ViewModifier {
    @State private var phase = false
    func body(content: Content) -> some View {
        content
            .opacity(phase ? 0.45 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: phase)
            .onAppear { phase = true }
    }
}

extension View {
    func shimmering() -> some View { modifier(ShimmerModifier()) }
}

@MainActor
struct SkeletonBlock: View {
    let layout: HomeSection.Layout
    var cardWidth: CGFloat = 176

    var body: some View {
        Group {
            switch layout {
            case .songs, .regional:
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous).frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 7) {
                                RoundedRectangle(cornerRadius: 3).frame(width: 150, height: 12)
                                RoundedRectangle(cornerRadius: 3).frame(width: 96, height: 10)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            case .artists:
                HStack(spacing: 16) {
                    ForEach(0..<5, id: \.self) { _ in
                        VStack(spacing: 6) {
                            Circle().frame(width: 84, height: 84)
                            RoundedRectangle(cornerRadius: 3).frame(width: 50, height: 10)
                        }
                    }
                }
                .padding(.horizontal, 20)
            case .scenes:
                HStack(spacing: 14) {
                    ForEach(0..<4, id: \.self) { _ in RoundedRectangle(cornerRadius: 24, style: .continuous).frame(width: 118, height: 118) }
                }
                .padding(.horizontal, 20)
            case .shelves:
                HStack(spacing: 8) {
                    ForEach(0..<5, id: \.self) { _ in Capsule().frame(width: 72, height: 32) }
                }
                .padding(.horizontal, 20)
            default:
                HStack(alignment: .top, spacing: 16) {
                    ForEach(0..<3, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .frame(width: cardWidth, height: cardWidth)
                                .overlay {
                                    Image(systemName: "music.note")
                                        .font(.system(size: 26))
                                        .foregroundStyle(Color.gray.opacity(0.45))
                                }
                            RoundedRectangle(cornerRadius: 3).frame(width: cardWidth * 0.6, height: 12)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .foregroundStyle(Color.gray.opacity(0.16))
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .shimmering()
        .accessibilityLabel("正在载入")
    }
}

// MARK: - Chips

@MainActor
struct PlatformChip: View {
    let source: PlatformSource
    let selected: Bool
    let action: () -> Void

    var body: some View {
        let colors = PlatformStyle.colors(for: source)
        Button(action: action) {
            HStack(spacing: 6) {
                SourceMarkView(source: source, size: 15, color: selected ? .white : colors[0])
                Text(source.shortName)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
                if selected {
                    Capsule().fill(PlatformStyle.cardGradient(for: source))
                } else {
                    Capsule().fill(Color.secondary.opacity(0.12))
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

@MainActor
struct TextChip: View {
    let title: String
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12), in: Capsule())
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Cover-colored header background

/// Blurred cover and its colors fading into the page, like the original YueTune pages.
@MainActor
struct CoverColorBackground: View {
    let url: URL?
    var height: CGFloat = 420

    @State private var palette: [RGBColor] = []

    var body: some View {
        ZStack(alignment: .top) {
            let colors = palette.isEmpty ? [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.15)]
                : palette.prefix(3).map { $0.clampedBrightness(min: 0.22, max: 0.55).color }
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            if let url {
                RemoteCoverImage(url: url, cornerRadius: 0, pixels: 200)
                    .frame(maxWidth: .infinity)
                    .frame(height: height)
                    .clipped()
                    .blur(radius: 60)
                    .opacity(0.55)
            }
            LinearGradient(colors: [.clear, backgroundColor], startPoint: .init(x: 0.5, y: 0.45), endPoint: .bottom)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .clipped()
        .ignoresSafeArea(edges: .top)
        .task(id: url) {
            guard let url else { return }
            let colors = await RemoteImageCache.shared.palette(url)
            withAnimation(.easeInOut(duration: 0.6)) { palette = colors }
        }
    }

    private var backgroundColor: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }
}

// MARK: - State views

@MainActor
struct LoginNeededCard: View {
    let source: PlatformSource
    var message: String?
    @Environment(UIState.self) private var ui

    var body: some View {
        HStack(spacing: 14) {
            SourceMarkView(source: source, size: 30, color: .white)
            VStack(alignment: .leading, spacing: 3) {
                Text("登录\(source.name)")
                    .font(.headline)
                Text(message ?? "登录后查看每日推荐、私人 FM 和你的歌单")
                    .font(.caption)
                    .opacity(0.9)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button("登录") { ui.loginSourceID = source.id }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(PlatformStyle.colors(for: source)[0])
        }
        .foregroundStyle(.white)
        .padding(14)
        .background(PlatformStyle.cardGradient(for: source), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 16)
    }
}

@MainActor
struct OnlineErrorView: View {
    let message: String
    var retry: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("载入失败", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            if let retry { Button("重试", action: retry).buttonStyle(.borderedProminent) }
        }
    }
}

/// Inline state for detail pages.
@MainActor
struct OnlineStateView: View {
    let state: OnlineLoadState
    var sourceID: String?
    var retry: (() -> Void)?
    @Environment(UIState.self) private var ui

    var body: some View {
        switch state {
        case .idle, .loading:
            ProgressView().frame(maxWidth: .infinity).padding(40)
        case .loaded:
            EmptyView()
        case .authRequired(let message):
            ContentUnavailableView {
                Label("需要登录", systemImage: "person.crop.circle.badge.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                if let sourceID {
                    Button("登录") { ui.loginSourceID = sourceID }.buttonStyle(.borderedProminent)
                }
            }
        case .failed(let message):
            OnlineErrorView(message: message, retry: retry)
        }
    }
}
