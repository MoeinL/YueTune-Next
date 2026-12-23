import SwiftUI
import UniformTypeIdentifiers

/// Full-screen player: artwork, scrubber, controls and synced lyrics on top
/// of a flowing background made from the artwork's colors.
///
/// Layout:
/// - Wide (landscape iPhone, iPad, Mac): artwork + controls left, lyrics right.
/// - Tall (portrait iPhone): artwork or lyrics (toggle), controls below.
@MainActor
struct NowPlayingView: View {
    @Environment(PlayerService.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui

    @State private var palette: [RGBColor] = RGBColor.fallbackPalette
    @State private var showLyrics = false
    @State private var showQueue = false
    @State private var showLyricsImporter = false
    @State private var dragOffset: CGFloat = 0
    @State private var likes = LikeStore.shared

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > geo.size.height && geo.size.width >= 560
            ZStack {
                FlowingBackground(colors: palette.map(\.color))
                Color.black.opacity(0.18).ignoresSafeArea()
                // 动态封面: full-screen behind the large cover.
                AnimatedArtworkBackground(track: player.currentTrack, isPlaying: player.isPlaying)
                    .opacity(isWide || !showLyrics ? 1 : 0)
                    .animation(.easeInOut(duration: 0.3), value: showLyrics)

                VStack(spacing: 0) {
                    header
                    if isWide {
                        wideLayout(size: geo.size)
                    } else {
                        tallLayout(size: geo.size)
                    }
                }
                .padding(.horizontal, isWide ? 32 : 24)
                .padding(.bottom, 12)
            }
        }
        .foregroundStyle(.white)
        .offset(y: dragOffset)
        .onAppear { IdleTimer.playerVisible = true }
        .onDisappear { IdleTimer.playerVisible = false }
        .task(id: player.currentTrack?.remote?.sourceID) {
            if let source = player.currentTrack?.remote?.sourceID { await likes.ensureLoaded(source) }
        }
        .task(id: player.currentTrack?.id) {
            guard let id = player.currentTrack?.id else { return }
            let colors = await ArtworkColorExtractor.palette(for: id)
            withAnimation(.easeInOut(duration: 1.0)) { palette = colors }
        }
        .onChange(of: player.currentTrack == nil) { _, isEmpty in
            if isEmpty { ui.showNowPlaying = false }
        }
        .sheet(isPresented: $showQueue) {
            QueueView()
        }
        .fileImporter(
            isPresented: $showLyricsImporter,
            allowedContentTypes: [UTType(filenameExtension: "lrc") ?? .plainText, UTType(filenameExtension: "ttml") ?? .xml, .xml, .plainText],
            allowsMultipleSelection: false
        ) { result in
            guard case .success(let urls) = result, let url = urls.first,
                  let track = player.currentTrack else { return }
            if library.attachLyrics(from: url, to: track) {
                player.reloadLyrics()
            }
        }
        #if os(macOS)
        .onExitCommand { ui.showNowPlaying = false }
        #endif
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Button {
                ui.showNowPlaying = false
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("收起")
            .keyboardShortcut(.cancelAction)

            Spacer()

            Capsule()
                .fill(.white.opacity(0.4))
                .frame(width: 40, height: 5)

            Spacer()

            Menu {
                Button("播放队列", systemImage: "list.bullet") { showQueue = true }
                Button("导入歌词…", systemImage: "text.quote") { showLyricsImporter = true }
                Menu("歌词源", systemImage: "music.note.list") { LyricsSourceMenuItems() }
                if let track = player.currentTrack {
                    Button("收藏到歌单…", systemImage: "text.badge.plus") { ui.collectTracks = [track] }
                    Button("查看评论", systemImage: "text.bubble") { ui.commentsTrack = track }
                    DownloadMenuItems(track: track)
                    Divider()
                    PlayerLinkItems(track: track)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.top, 8)
        .contentShape(Rectangle())
        .gesture(dismissDrag)
    }

    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                dragOffset = max(0, value.translation.height)
            }
            .onEnded { value in
                if value.translation.height > 120 {
                    ui.showNowPlaying = false
                }
                withAnimation(.spring()) { dragOffset = 0 }
            }
    }

    // MARK: - Layouts

    private func tallLayout(size: CGSize) -> some View {
        let artworkSide = max(120, min(size.width - 48, size.height * 0.45))
        return VStack(spacing: 20) {
            ZStack {
                if showLyrics {
                    LyricsView(fontSize: size.width >= 700 ? 32 : 24, onImportLyrics: { showLyricsImporter = true })
                        .transition(.opacity)
                } else {
                    VStack {
                        Spacer(minLength: 0)
                        largeArtwork
                            .frame(width: artworkSide, height: artworkSide)
                            .scaleEffect(player.isPlaying ? 1 : 0.88)
                            .animation(.spring(response: 0.5, dampingFraction: 0.75), value: player.isPlaying)
                        Spacer(minLength: 0)
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxHeight: .infinity)
            .animation(.easeInOut(duration: 0.3), value: showLyrics)

            trackInfo
            PlaybackScrubber()
            TransportControls()
            bottomBar
        }
    }

    private func wideLayout(size: CGSize) -> some View {
        let leftWidth = min(size.width * 0.42, 460)
        let artworkSide = min(leftWidth, size.height - 290)
        return HStack(alignment: .center, spacing: 40) {
            VStack(spacing: 16) {
                Spacer(minLength: 0)
                largeArtwork
                    .frame(width: max(artworkSide, 120), height: max(artworkSide, 120))
                trackInfo
                PlaybackScrubber()
                TransportControls(scale: size.height < 500 ? 0.8 : 1)
                bottomBar
                Spacer(minLength: 0)
            }
            .frame(width: leftWidth)

            LyricsView(fontSize: size.width > 1000 ? 32 : 26, onImportLyrics: { showLyricsImporter = true })
                .frame(maxWidth: 820, maxHeight: .infinity)
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Pieces

    private var largeArtwork: some View {
        ArtworkView(trackID: player.currentTrack?.id, cornerRadius: 14, pixelSize: ArtworkCache.storedPixelSize)
            .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
    }

    private var trackInfo: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(player.currentTrack?.title ?? "未在播放")
                        .font(.title3.bold())
                        .lineLimit(1)
                    if player.isAutoMixing { AutoMixBadge() }
                }
                .animation(.spring(duration: 0.3), value: player.isAutoMixing)
                Text(player.currentTrack.map { "\($0.artist) — \($0.album)" } ?? " ")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            Spacer()
            if let track = player.currentTrack {
                let liked = likes.isLiked(track, library: library)
                Button {
                    Task { await likes.toggle(track, library: library) }
                } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.title3)
                        .foregroundStyle(liked ? Color(red: 1, green: 0.42, blue: 0.6) : .white)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(liked ? "取消喜欢" : "喜欢")
                Menu {
                    Button("收藏到歌单…", systemImage: "text.badge.plus") { ui.collectTracks = [track] }
                    Button("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") {
                        player.playNext([track])
                    }
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Button {
                showLyrics.toggle()
            } label: {
                Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                    .font(.title3)
                    .frame(width: 44, height: 36)
                    .contentShape(Rectangle())
            }
            .help("歌词")
            Spacer()
            Button {
                if let track = player.currentTrack { ui.commentsTrack = track }
            } label: {
                Image(systemName: "text.bubble")
                    .font(.title3)
                    .frame(width: 44, height: 36)
                    .contentShape(Rectangle())
            }
            .help("评论")
            .disabled(player.currentTrack == nil)
            Spacer()
            Button {
                showQueue = true
            } label: {
                Image(systemName: "list.bullet")
                    .font(.title3)
                    .frame(width: 44, height: 36)
                    .contentShape(Rectangle())
            }
            .help("播放队列")
        }
        .buttonStyle(.plain)
        .opacity(0.85)
    }
}

/// 查看专辑 / 查看歌手 in the player menu: closes the player and opens the
/// page in the visible tab (online pages for plugin songs, library pages
/// for local files).
@MainActor
struct PlayerLinkItems: View {
    let track: Track
    @Environment(UIState.self) private var ui

    var body: some View {
        if let song = track.remoteSong {
            if let album = RemoteCollection.album(of: song) {
                Button("查看专辑", systemImage: "square.stack") { ui.open(.online(.collection(album))) }
            }
            let credits = song.artists.filter { $0.id?.isEmpty == false }
            if credits.count == 1, let credit = credits.first {
                Button("查看歌手", systemImage: "music.mic") {
                    ui.open(.online(.collection(.artist(sourceID: song.sourceID, id: credit.id ?? "", name: credit.name))))
                }
            } else if credits.count > 1 {
                Menu("查看歌手", systemImage: "music.mic") {
                    ForEach(credits, id: \.name) { credit in
                        Button(credit.name) {
                            ui.open(.online(.collection(.artist(sourceID: song.sourceID, id: credit.id ?? "", name: credit.name))))
                        }
                    }
                }
            }
        } else {
            Button("查看专辑", systemImage: "square.stack") {
                ui.open(.album(AlbumRoute(id: "\(track.albumGroupingArtist)\u{1F}\(track.album)")))
            }
            Button("查看歌手", systemImage: "music.mic") {
                ui.open(.artist(ArtistRoute(name: track.artist)))
            }
        }
    }
}
