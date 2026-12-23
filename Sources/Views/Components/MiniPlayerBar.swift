import SwiftUI

/// Compact player shown at the bottom of the library; tap to expand.
@MainActor
struct MiniPlayerBar: View {
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui

    var body: some View {
        if let track = player.currentTrack {
            HStack(spacing: 12) {
                ArtworkView(trackID: track.id, cornerRadius: 6, pixelSize: 120)
                    .frame(width: 44, height: 44)
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if player.isAutoMixing { AutoMixBadge(compact: true) }
                        Text(track.artist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title2)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(player.isPlaying ? "暂停" : "播放")

                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("下一首")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(alignment: .bottom) {
                MiniProgressLine()
                    .padding(.horizontal, 14)
                    .padding(.bottom, 2)
            }
            .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            .contentShape(Rectangle())
            .onTapGesture { ui.showNowPlaying = true }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("正在播放：\(track.title)，\(track.artist)")
        }
    }
}

/// Separate view so only this redraws on every time tick.
@MainActor
private struct MiniProgressLine: View {
    @Environment(PlayerService.self) private var player

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Color.accentColor)
                .frame(width: geo.size.width * player.progress, height: 2)
        }
        .frame(height: 2)
    }
}

/// Small "AutoMix" capsule shown while two songs overlap.
@MainActor
struct AutoMixBadge: View {
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                .symbolEffect(.pulse, isActive: true)
            Text("AutoMix")
        }
        .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, compact ? 6 : 8)
        .padding(.vertical, compact ? 2 : 3)
        .background(Color.accentColor.gradient, in: Capsule())
        .transition(.scale.combined(with: .opacity))
        .accessibilityLabel("AutoMix 过渡中")
    }
}
