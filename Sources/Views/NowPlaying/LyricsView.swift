import SwiftUI

/// Auto-scrolling synced lyrics. Tapping a line seeks to it.
@MainActor
struct LyricsView: View {
    @Environment(PlayerService.self) private var player
    var fontSize: CGFloat = 26
    var onImportLyrics: (() -> Void)?

    /// While the user scrolls manually, auto-scroll pauses for a few seconds.
    @State private var userScrolledAt: Date?

    var body: some View {
        let lyrics = player.lyrics
        if lyrics.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: "text.quote")
                    .font(.system(size: 36))
                    .opacity(0.6)
                Text("暂无歌词")
                    .font(.headline)
                    .opacity(0.8)
                if let onImportLyrics {
                    Button("导入 LRC 歌词…", action: onImportLyrics)
                        .buttonStyle(.bordered)
                        .tint(.white)
                }
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: fontSize * 0.85) {
                        Color.clear.frame(height: 80)
                        ForEach(lyrics.lines) { line in
                            LyricLineView(
                                line: line,
                                state: lineState(line, lyrics: lyrics),
                                fontSize: fontSize
                            )
                            .id(line.id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard lyrics.isSynced else { return }
                                userScrolledAt = nil
                                player.seek(to: line.time)
                                if !player.isPlaying { player.play() }
                            }
                        }
                        Color.clear.frame(height: 260)
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .simultaneousGesture(DragGesture().onChanged { _ in userScrolledAt = Date() })
                .mask(edgeFade)
                .onChange(of: player.currentLyricIndex) { _, newIndex in
                    guard let newIndex else { return }
                    if let userScrolledAt, Date().timeIntervalSince(userScrolledAt) < 3 { return }
                    withAnimation(.spring(response: 0.6, dampingFraction: 0.9)) {
                        proxy.scrollTo(newIndex, anchor: UnitPoint(x: 0.5, y: 0.3))
                    }
                }
                .onAppear {
                    if let index = player.currentLyricIndex {
                        proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.3))
                    }
                }
            }
        }
    }

    private func lineState(_ line: LyricLine, lyrics: Lyrics) -> LyricLineView.LineState {
        guard lyrics.isSynced else { return .plain }
        guard let current = player.currentLyricIndex else { return .upcoming }
        if line.id == current { return .current }
        return line.id < current ? .past : .upcoming
    }

    private var edgeFade: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .black, location: 0.1),
                .init(color: .black, location: 0.85),
                .init(color: .clear, location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

@MainActor
struct LyricLineView: View {
    enum LineState {
        case past, current, upcoming, plain
    }

    let line: LyricLine
    let state: LineState
    let fontSize: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(line.text.isEmpty ? "♪" : line.text)
                .font(.system(size: fontSize, weight: .bold))
            if let translation = line.translation {
                Text(translation)
                    .font(.system(size: fontSize * 0.68, weight: .semibold))
                    .opacity(0.85)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .opacity(opacity)
        .scaleEffect(state == .current ? 1.0 : 0.96, anchor: .leading)
        .blur(radius: state == .current || state == .plain ? 0 : 0.6)
        .animation(.easeInOut(duration: 0.35), value: state)
    }

    private var opacity: Double {
        switch state {
        case .current, .plain: return 1
        case .past: return 0.35
        case .upcoming: return 0.45
        }
    }
}
