import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Glass look

@MainActor
extension View {
    /// Liquid Glass on iOS 26 / macOS 26 (when built with that SDK), a light
    /// material with a hairline edge and soft shadow before that.
    @ViewBuilder
    func glassBackground<S: Shape>(_ shape: S, shadow: Bool = true) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: shape)
        } else {
            materialGlass(shape, shadow: shadow)
        }
        #else
        materialGlass(shape, shadow: shadow)
        #endif
    }

    private func materialGlass<S: Shape>(_ shape: S, shadow: Bool) -> some View {
        self
            .background(.ultraThinMaterial, in: shape)
            .background(shape.fill(Color.white.opacity(0.18)))
            .overlay(shape.strokeBorderCompat(Color.primary.opacity(0.09), lineWidth: 0.7))
            .shadow(color: .black.opacity(shadow ? 0.10 : 0), radius: 14, y: 5)
    }
}

private extension Shape {
    func strokeBorderCompat(_ color: Color, lineWidth: CGFloat) -> some View {
        self.stroke(color, lineWidth: lineWidth)
    }
}

/// A round (or capsule) button face: glass circle with an icon or a short label.
@MainActor
struct GlassCircleLabel: View {
    var systemImage: String?
    var text: String?
    var size: CGFloat = 48
    var tint: Color = .primary

    var body: some View {
        Group {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.4, weight: .medium))
                    .frame(width: size, height: size)
                    .glassBackground(Circle(), shadow: false)
            } else if let text {
                Text(text)
                    .font(.headline)
                    .padding(.horizontal, 18)
                    .frame(height: size)
                    .glassBackground(Capsule(), shadow: false)
            }
        }
        .foregroundStyle(tint)
        .contentShape(Rectangle())
    }
}

/// Toolbar face for a round button: plain on iOS 26 (the bar draws the glass), glass circle before.
@MainActor
struct ToolbarRoundLabel: View {
    var systemImage: String?
    var text: String?
    var tint: Color = .accentColor

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if let systemImage { Image(systemName: systemImage).foregroundStyle(tint) }
            else if let text { Text(text).fontWeight(.semibold).foregroundStyle(tint) }
        } else {
            #if os(iOS)
            GlassCircleLabel(systemImage: systemImage, text: text, size: 40, tint: tint)
            #else
            if let systemImage { Image(systemName: systemImage).foregroundStyle(tint) }
            else if let text { Text(text).foregroundStyle(tint) }
            #endif
        }
    }
}

// MARK: - Tabs

enum PhoneTab: Int, CaseIterable, Identifiable {
    case recommend, explore, library

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .recommend: return "推荐"
        case .explore: return "探索"
        case .library: return "音乐库"
        }
    }

    var symbol: String {
        switch self {
        case .recommend: return "house.fill"
        case .explore: return "safari.fill"
        case .library: return "music.note.square.stack.fill"
        }
    }
}

/// The floating capsule tab bar with the selected tab in a lighter pill.
@MainActor
struct FloatingTabBar: View {
    @Binding var selection: PhoneTab
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 0) {
            ForEach(PhoneTab.allCases) { tab in
                let selected = tab == selection
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { selection = tab }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 21, weight: .semibold))
                            .frame(height: 26)
                        Text(tab.title)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background {
                        if selected {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(5)
        .glassBackground(Capsule())
    }
}

/// Capsule mini player floating above the tab bar: cover, title, artist, ⏮ ▶︎ ⏭.
@MainActor
struct CapsuleMiniPlayer: View {
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui

    var body: some View {
        if let track = player.currentTrack {
            HStack(spacing: 12) {
                ArtworkView(trackID: track.id, cornerRadius: 9, pixelSize: 120)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if player.isAutoMixing { AutoMixBadge(compact: true) }
                        Text(track.artist)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                control("backward.fill", "上一首") { player.previous() }
                control(player.isPlaying ? "pause.fill" : "play.fill", player.isPlaying ? "暂停" : "播放", large: true) {
                    player.togglePlayPause()
                }
                control("forward.fill", "下一首") { player.next() }
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(height: 58)
            .glassBackground(Capsule())
            .contentShape(Capsule())
            .onTapGesture { ui.showNowPlaying = true }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("正在播放：\(track.title)，\(track.artist)")
        }
    }

    private func control(_ symbol: String, _ label: String, large: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: large ? 24 : 21, weight: .semibold))
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityLabel(label)
    }
}

/// iPhone (compact width): 推荐 / 探索 / 音乐库, each with its own navigation
/// stack kept alive, under a floating mini player and tab bar.
@MainActor
struct PhoneShell: View {
    @AppStorage("phone.tab") private var tabRaw = PhoneTab.recommend.rawValue
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui
    @State private var keyboardVisible = false

    private var tab: PhoneTab { PhoneTab(rawValue: tabRaw) ?? .recommend }

    var body: some View {
        ZStack {
            ForEach(PhoneTab.allCases) { t in
                RoutedNavigationStack(isActive: tab == t) {
                    root(t)
                }
                .opacity(tab == t ? 1 : 0)
                .allowsHitTesting(tab == t)
                .accessibilityHidden(tab != t)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !keyboardVisible {
                VStack(spacing: 8) {
                    if player.currentTrack != nil && !ui.showNowPlaying {
                        CapsuleMiniPlayer()
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    FloatingTabBar(selection: Binding(get: { tab }, set: { tabRaw = $0.rawValue }))
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 2)
                .animation(.spring(response: 0.4, dampingFraction: 0.86), value: player.currentTrack?.id)
            }
        }
        #if canImport(UIKit)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        #endif
    }

    @ViewBuilder
    private func root(_ t: PhoneTab) -> some View {
        switch t {
        case .recommend: RecommendView()
        case .explore: ExploreView()
        case .library: MusicLibraryView()
        }
    }
}
