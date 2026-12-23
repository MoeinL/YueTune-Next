import SwiftUI

/// Auto-scrolling synced lyrics with Apple Music / AMLL style word-by-word
/// fill. Tapping a line seeks to it. Translation, romanization and Japanese
/// furigana can be toggled from the lyrics menu, which also holds the
/// 「歌词源」 picker.
@MainActor
struct LyricsView: View {
    @Environment(PlayerService.self) private var player
    var fontSize: CGFloat = 26
    var onImportLyrics: (() -> Void)?

    @AppStorage("lyrics.showTranslation") private var showTranslation = true
    @AppStorage("lyrics.showRomanization") private var showRomanization = false
    @AppStorage("lyrics.showRuby") private var showRuby = true

    /// While the user scrolls manually, auto-scroll pauses for a few seconds.
    @State private var userScrolledAt: Date?
    @State private var sources = LyricsSourceStore.shared

    var body: some View {
        let lyrics = player.lyrics
        ZStack(alignment: .topTrailing) {
            if lyrics.isEmpty {
                emptyState
            } else {
                lyricsList(lyrics)
            }
            optionsMenu(lyrics)
                .padding(.top, 4)
                .padding(.trailing, 4)
        }
    }

    // MARK: Empty

    private var emptyState: some View {
        VStack(spacing: 14) {
            if sources.isSearching {
                ProgressView().controlSize(.large).tint(.white)
                Text("正在搜索歌词…")
                    .font(.headline)
                    .opacity(0.8)
            } else {
                Image(systemName: "text.quote")
                    .font(.system(size: 36))
                    .opacity(0.6)
                Text("暂无歌词")
                    .font(.headline)
                    .opacity(0.8)
                if let onImportLyrics {
                    Button("导入歌词…", action: onImportLyrics)
                        .buttonStyle(.bordered)
                        .tint(.white)
                }
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: List

    private func lyricsList(_ lyrics: Lyrics) -> some View {
        let options = LyricsDisplayOptions(
            showTranslation: showTranslation,
            showRomanization: showRomanization,
            showRuby: showRuby,
            isJapanese: LyricsAnnotationCache.shared.isJapanese(lyrics)
        )
        let current = player.currentLyricIndex
        let scrolling = userScrolledAt.map { Date().timeIntervalSince($0) < 3 } ?? false
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: fontSize * 0.9) {
                    Color.clear.frame(height: 80)
                    ForEach(lyrics.lines) { line in
                        let state = lineState(line, lyrics: lyrics, current: current)
                        Group {
                            if state == .current {
                                CurrentLyricLine(line: line, fontSize: fontSize, options: options)
                            } else {
                                LyricLineView(line: line, state: state,
                                              distance: current.map { abs($0 - line.id) } ?? 0,
                                              isBrowsing: scrolling, fontSize: fontSize, options: options, time: nil)
                            }
                        }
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
            .onChange(of: lyrics) { _, _ in
                if let index = player.currentLyricIndex {
                    proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.3))
                }
            }
            .onAppear {
                if let index = player.currentLyricIndex {
                    proxy.scrollTo(index, anchor: UnitPoint(x: 0.5, y: 0.3))
                }
            }
        }
    }

    private func lineState(_ line: LyricLine, lyrics: Lyrics, current: Int?) -> LyricLineView.LineState {
        guard lyrics.isSynced else { return .plain }
        guard let current else { return .upcoming }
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

    // MARK: Menu

    private func optionsMenu(_ lyrics: Lyrics) -> some View {
        Menu {
            Section("显示") {
                Toggle("翻译", isOn: $showTranslation)
                Toggle("罗马音 / 拼音", isOn: $showRomanization)
                if LyricsAnnotationCache.shared.isJapanese(lyrics) {
                    Toggle("假名注音", isOn: $showRuby)
                }
            }
            Section("歌词源") {
                LyricsSourceMenuItems()
            }
            if let onImportLyrics {
                Button("导入歌词…", systemImage: "square.and.arrow.down", action: onImportLyrics)
            }
        } label: {
            Image(systemName: "captions.bubble")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.14), in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(.white)
        .help("歌词设置与歌词源")
    }
}

// MARK: - Source picker

/// The 「歌词源」 entries: every candidate found for the playing song.
@MainActor
struct LyricsSourceMenuItems: View {
    @State private var store = LyricsSourceStore.shared

    var body: some View {
        if store.candidates.isEmpty {
            Text(store.isSearching ? "正在搜索歌词…" : "没有找到歌词")
        }
        ForEach(store.candidates) { candidate in
            Button {
                store.select(candidate.id)
            } label: {
                if candidate.id == store.selectedID {
                    Label {
                        Text(title(candidate))
                        Text(candidate.detail)
                    } icon: {
                        Image(systemName: "checkmark")
                    }
                } else {
                    Text(title(candidate))
                    Text(candidate.detail)
                }
            }
        }
        if store.isSearching && !store.candidates.isEmpty {
            Text("仍在搜索其他来源…")
        }
        Button("自动选择最佳", systemImage: "wand.and.stars") { store.useAutomatic() }
            .disabled(!store.isManual)
        Button("重新搜索歌词", systemImage: "arrow.clockwise") { store.refresh() }
            .disabled(store.isSearching)
    }

    private func title(_ c: LyricsCandidate) -> String {
        ([c.sourceName] + c.badges).joined(separator: " · ")
    }
}

// MARK: - Display model

struct LyricsDisplayOptions: Equatable {
    var showTranslation: Bool
    var showRomanization: Bool
    var showRuby: Bool
    var isJapanese: Bool
}

/// One drawn piece of a line: a timed word, or an untimed run with ruby.
struct LyricCell: Hashable {
    var text: String
    var ruby: String?
    var start: TimeInterval?
    var end: TimeInterval?

    func progress(at time: TimeInterval) -> Double {
        guard let start else { return 1 }
        let end = self.end ?? start
        if time <= start { return 0 }
        if time >= end { return 1 }
        return end > start ? (time - start) / (end - start) : 1
    }
}

/// Caches furigana and generated romanization per line text.
@MainActor
final class LyricsAnnotationCache {
    static let shared = LyricsAnnotationCache()

    private var segments: [String: [RubySegment]] = [:]
    private var romanized: [String: String] = [:]
    private var japanese: (lyrics: Lyrics, value: Bool)?

    func isJapanese(_ lyrics: Lyrics) -> Bool {
        if let japanese, japanese.lyrics == lyrics { return japanese.value }
        let value = LyricsAnnotator.isJapanese(lyrics)
        japanese = (lyrics, value)
        return value
    }

    func rubySegments(_ text: String) -> [RubySegment] {
        if let cached = segments[text] { return cached }
        if segments.count > 3000 { segments.removeAll() }
        let value = LyricsAnnotator.rubySegments(text)
        segments[text] = value
        return value
    }

    func romanization(_ text: String, japanese: Bool) -> String? {
        let key = (japanese ? "ja:" : "zh:") + text
        if let cached = romanized[key] { return cached.isEmpty ? nil : cached }
        if romanized.count > 3000 { romanized.removeAll() }
        let value = LyricsAnnotator.romanize(text, japanese: japanese)
        romanized[key] = value ?? ""
        return value
    }

    /// Cells for a run of words (or an untimed text), with ruby from the data
    /// or generated for Japanese kanji.
    func cells(words: [LyricWord], text: String, options: LyricsDisplayOptions) -> [LyricCell]? {
        let wantsGenerated = options.showRuby && options.isJapanese && LyricsAnnotator.containsKanji(text)
        if !words.isEmpty {
            var cells = words.map { LyricCell(text: $0.text, ruby: options.showRuby ? $0.ruby : nil, start: $0.start, end: $0.end) }
            if wantsGenerated && !words.contains(where: { $0.ruby != nil }) {
                let rubies = LyricsAnnotator.wordRubies(words: words.map(\.text), segments: rubySegments(words.map(\.text).joined()))
                for i in cells.indices { cells[i].ruby = rubies[i] }
            }
            return cells
        }
        guard wantsGenerated else { return nil }
        let segs = rubySegments(text)
        guard segs.contains(where: { $0.ruby != nil }) else { return nil }
        // Split plain runs into characters so long lines can still wrap.
        var cells: [LyricCell] = []
        for seg in segs {
            if seg.ruby != nil {
                cells.append(LyricCell(text: seg.text, ruby: seg.ruby))
            } else {
                for piece in Self.wrapPieces(seg.text) { cells.append(LyricCell(text: piece)) }
            }
        }
        return cells
    }

    /// Words for latin text, characters for CJK.
    static func wrapPieces(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        for ch in text {
            let isCJK = ch.unicodeScalars.contains { $0.value >= 0x2E80 }
            if isCJK {
                if !current.isEmpty { out.append(current); current = "" }
                out.append(String(ch))
            } else {
                current.append(ch)
                if ch == " " { out.append(current); current = "" }
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

// MARK: - Lines

/// The playing line, redrawn every frame while music plays.
@MainActor
struct CurrentLyricLine: View {
    @Environment(PlayerService.self) private var player
    let line: LyricLine
    let fontSize: CGFloat
    let options: LyricsDisplayOptions

    var body: some View {
        if line.hasWordTiming || !line.backgroundWords.isEmpty {
            TimelineView(.animation(minimumInterval: nil, paused: !player.isPlaying)) { _ in
                LyricLineView(line: line, state: .current, distance: 0, isBrowsing: false,
                              fontSize: fontSize, options: options, time: player.playbackTime())
            }
        } else {
            LyricLineView(line: line, state: .current, distance: 0, isBrowsing: false,
                          fontSize: fontSize, options: options, time: nil)
        }
    }
}

@MainActor
struct LyricLineView: View {
    enum LineState {
        case past, current, upcoming, plain
    }

    let line: LyricLine
    let state: LineState
    /// Lines away from the playing one (drives the depth blur).
    let distance: Int
    /// The user is scrolling through the lyrics: show everything sharp.
    let isBrowsing: Bool
    let fontSize: CGFloat
    let options: LyricsDisplayOptions
    /// Playback time for the word fill (current line only).
    let time: TimeInterval?

    private var alignment: HorizontalAlignment { line.isDuet ? .trailing : .leading }
    private var frameAlignment: Alignment { line.isDuet ? .trailing : .leading }

    var body: some View {
        VStack(alignment: alignment, spacing: fontSize * 0.16) {
            mainText
            if let bg = line.backgroundText {
                runText(words: line.backgroundWords, text: bg, size: fontSize * 0.62, weight: .semibold)
                    .opacity(0.8)
                if options.showTranslation, let t = line.backgroundTranslation {
                    Text(t).font(.system(size: fontSize * 0.5, weight: .medium)).opacity(0.65)
                }
            }
            if options.showTranslation, let translation = line.translation, !translation.isEmpty {
                Text(translation)
                    .font(.system(size: fontSize * 0.62, weight: .semibold))
                    .opacity(0.8)
            }
            if options.showRomanization, let romanization {
                Text(romanization)
                    .font(.system(size: fontSize * 0.52, weight: .medium))
                    .opacity(0.68)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(line.isDuet ? .trailing : .leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        .padding(line.isDuet ? .leading : .trailing, fontSize * 1.2)
        .opacity(opacity)
        .scaleEffect(state == .current ? 1.0 : 0.95, anchor: line.isDuet ? .trailing : .leading)
        .blur(radius: blur)
        .animation(.easeInOut(duration: 0.35), value: state)
    }

    private var romanization: String? {
        if let r = line.romanization, !r.isEmpty { return r }
        guard options.showRomanization, !line.text.isEmpty else { return nil }
        return LyricsAnnotationCache.shared.romanization(line.text, japanese: options.isJapanese)
    }

    @ViewBuilder
    private var mainText: some View {
        if line.text.isEmpty && line.backgroundText == nil {
            Text("♪").font(.system(size: fontSize, weight: .bold))
        } else if !line.text.isEmpty {
            runText(words: line.words, text: line.text, size: fontSize, weight: .bold)
        }
    }

    @ViewBuilder
    private func runText(words: [LyricWord], text: String, size: CGFloat, weight: Font.Weight) -> some View {
        let cells = LyricsAnnotationCache.shared.cells(words: words, text: text, options: options)
        if let cells {
            let hasRuby = cells.contains { $0.ruby != nil }
            FlowLayout(alignment: alignment, lineSpacing: size * 0.12) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                    LyricWordCell(cell: cell, size: size, weight: weight, reservesRuby: hasRuby,
                                  progress: state == .current ? time.map { cell.progress(at: $0) } : nil)
                }
            }
        } else {
            Text(text).font(.system(size: size, weight: weight))
        }
    }

    private var opacity: Double {
        switch state {
        case .current, .plain: return 1
        case .past: return 0.35
        case .upcoming: return 0.45
        }
    }

    private var blur: CGFloat {
        guard !isBrowsing, state == .past || state == .upcoming else { return 0 }
        return min(CGFloat(distance), 5) * 0.45
    }
}

/// A word with its fill: a dim base and a bright copy masked up to the sung
/// part, lifted slightly while it's sung (AMLL style).
@MainActor
struct LyricWordCell: View {
    let cell: LyricCell
    let size: CGFloat
    let weight: Font.Weight
    let reservesRuby: Bool
    /// `nil` when the line isn't the playing one.
    let progress: Double?

    private var rubySize: CGFloat { size * 0.42 }

    var body: some View {
        if let progress {
            let eased = 1 - pow(1 - progress, 2)
            content
                .foregroundStyle(.white.opacity(0.38))
                .overlay {
                    content
                        .foregroundStyle(.white)
                        .mask(fillMask(progress))
                }
                .offset(y: -size * 0.05 * CGFloat(eased))
                .shadow(color: .white.opacity(progress > 0 && progress < 1 && isLong ? 0.45 : 0), radius: size * 0.2)
        } else {
            content
        }
    }

    private var isLong: Bool {
        guard let start = cell.start, let end = cell.end else { return false }
        return end - start >= 1.0 && cell.text.count <= 8
    }

    private var content: some View {
        // Trailing spaces become explicit padding: SwiftUI may not measure them.
        let trimmed = cell.text.hasSuffix(" ") ? String(cell.text.reversed().drop { $0 == " " }.reversed()) : cell.text
        return Text(trimmed)
            .font(.system(size: size, weight: weight))
            .fixedSize()
            .padding(.trailing, trimmed.count < cell.text.count ? size * 0.27 : 0)
            .padding(.top, reservesRuby ? rubySize * 1.15 : 0)
            .overlay(alignment: .top) {
                if let ruby = cell.ruby {
                    Text(ruby)
                        .font(.system(size: rubySize, weight: .semibold))
                        .fixedSize()
                        .lineLimit(1)
                }
            }
    }

    private func fillMask(_ p: Double) -> some View {
        let feather = 0.3
        let edge = p * (1 + feather)
        return LinearGradient(
            stops: [
                .init(color: .white, location: max(0, min(1, edge - feather))),
                .init(color: .clear, location: max(0, min(1, edge)))
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

/// Lays out word cells left to right, wrapping onto new rows.
struct FlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = arrange(subviews, maxWidth: maxWidth)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(subviews, maxWidth: bounds.width)
        var y = bounds.minY
        for row in rows {
            var x: CGFloat
            switch alignment {
            case .trailing: x = bounds.maxX - row.width
            case .center: x = bounds.minX + (bounds.width - row.width) / 2
            default: x = bounds.minX
            }
            for item in row.items {
                let size = item.size
                // Align on the bottom (text baseline region) so ruby rows line up.
                subviews[item.index].place(at: CGPoint(x: x, y: y + row.height - size.height),
                                           proposal: ProposedViewSize(size))
                x += size.width
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > maxWidth { size = subviews[index].sizeThatFits(ProposedViewSize(width: maxWidth, height: nil)) }
            if row.width + size.width > maxWidth, !row.items.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.items.append((index, size))
            row.width += size.width
            row.height = max(row.height, size.height)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}
