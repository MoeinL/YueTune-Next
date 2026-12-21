import SwiftUI

/// Scrubber with elapsed / remaining time.
@MainActor
struct PlaybackScrubber: View {
    @Environment(PlayerService.self) private var player
    @State private var dragValue: Double?

    var body: some View {
        let upperBound = max(player.duration, 0.1)
        let shown = min(dragValue ?? player.currentTime, upperBound)
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { shown },
                    set: { dragValue = $0 }
                ),
                in: 0...upperBound,
                onEditingChanged: { editing in
                    if !editing, let value = dragValue {
                        player.seek(to: value)
                        dragValue = nil
                    }
                }
            )
            .tint(.white)
            .controlSize(.small)

            HStack {
                Text(Formatting.time(shown))
                Spacer()
                Text("-" + Formatting.time(max(0, player.duration - shown)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.7))
        }
    }
}

/// Shuffle / previous / play-pause / next / repeat.
@MainActor
struct TransportControls: View {
    @Environment(PlayerService.self) private var player
    var scale: CGFloat = 1

    var body: some View {
        HStack {
            Button {
                player.toggleShuffle()
            } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 18 * scale, weight: .semibold))
                    .opacity(player.shuffleEnabled ? 1 : 0.45)
                    .frame(width: 44 * scale, height: 44 * scale)
                    .contentShape(Rectangle())
            }
            .help("随机播放")

            Spacer()

            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 28 * scale))
                    .frame(width: 56 * scale, height: 56 * scale)
                    .contentShape(Rectangle())
            }
            .help("上一首")

            Spacer()

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 42 * scale))
                    .frame(width: 72 * scale, height: 72 * scale)
                    .contentShape(Rectangle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .keyboardShortcut(.space, modifiers: [])
            .help(player.isPlaying ? "暂停" : "播放")

            Spacer()

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 28 * scale))
                    .frame(width: 56 * scale, height: 56 * scale)
                    .contentShape(Rectangle())
            }
            .help("下一首")

            Spacer()

            Button {
                player.cycleRepeatMode()
            } label: {
                Image(systemName: player.repeatMode.systemImage)
                    .font(.system(size: 18 * scale, weight: .semibold))
                    .opacity(player.repeatMode == .off ? 0.45 : 1)
                    .frame(width: 44 * scale, height: 44 * scale)
                    .contentShape(Rectangle())
            }
            .help("重复：\(repeatLabel)")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private var repeatLabel: String {
        switch player.repeatMode {
        case .off: return "关闭"
        case .all: return "全部"
        case .one: return "单曲"
        }
    }
}
