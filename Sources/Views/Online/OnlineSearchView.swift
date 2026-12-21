import SwiftUI
import Observation

/// Results of one platform for the aggregate search.
struct PlatformSearchResult: Identifiable {
    var id: String { sourceID }
    let sourceID: String
    var songs: [RemoteSong] = []
    var hasMore = false
    var isLoading = true
    var error: String?
}

/// Searches every enabled platform plugin at once.
@MainActor
@Observable
final class OnlineSearchModel {
    var results: [PlatformSearchResult] = []
    var lastQuery = ""
    @ObservationIgnored private var task: Task<Void, Never>?

    func search(_ query: String, platforms: [PlatformSource]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        task?.cancel()
        lastQuery = q
        guard !q.isEmpty else { results = []; return }
        results = platforms.map { PlatformSearchResult(sourceID: $0.id) }
        task = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for platform in platforms {
                    group.addTask { await self?.searchOne(q, sourceID: platform.id, offset: 0) }
                }
            }
        }
    }

    func loadMore(_ sourceID: String) {
        guard let r = results.first(where: { $0.sourceID == sourceID }), r.hasMore, !r.isLoading else { return }
        let q = lastQuery
        let offset = r.songs.count
        update(sourceID) { $0.isLoading = true }
        Task { await searchOne(q, sourceID: sourceID, offset: offset) }
    }

    private func searchOne(_ query: String, sourceID: String, offset: Int) async {
        guard let client = PluginManager.shared.client(for: sourceID) else {
            update(sourceID) { $0.isLoading = false; $0.error = "插件没有运行" }
            return
        }
        do {
            let page = try await client.searchSongs(query, limit: 30, offset: offset)
            guard query == lastQuery else { return }
            update(sourceID) { r in
                let known = Set(r.songs.map(\.id))
                r.songs += page.items.filter { !known.contains($0.id) }
                r.hasMore = page.hasMore && !page.items.isEmpty
                r.isLoading = false
                r.error = nil
            }
        } catch {
            guard query == lastQuery else { return }
            update(sourceID) { $0.isLoading = false; $0.error = error.localizedDescription }
        }
    }

    private func update(_ sourceID: String, _ change: (inout PlatformSearchResult) -> Void) {
        guard let i = results.firstIndex(where: { $0.sourceID == sourceID }) else { return }
        change(&results[i])
    }
}

/// Online search across platforms; tapping a song plays that platform's list.
@MainActor
struct OnlineSearchResultsView: View {
    let model: OnlineSearchModel
    @Binding var filter: String?
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui
    @State private var plugins = PluginManager.shared

    private var platforms: [PlatformSource] { plugins.searchablePlatforms }

    var body: some View {
        if platforms.isEmpty {
            ContentUnavailableView {
                Label("还没有在线平台", systemImage: "puzzlepiece.extension")
            } description: {
                Text("YueTune 不内置任何平台。在 设置 → 插件 → 插件源 安装网易云、QQ 音乐、汽水音乐等插件后即可搜索在线歌曲。")
            } actions: {
                Button("打开设置") { ui.showSettings = true }
                    .buttonStyle(.borderedProminent)
            }
            .listRowSeparator(.hidden)
        } else {
            if platforms.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip("全部", selected: filter == nil) { filter = nil }
                        ForEach(platforms) { p in
                            chip(p.shortName, selected: filter == p.id) { filter = p.id }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listRowSeparator(.hidden)
            }
            ForEach(model.results.filter { filter == nil || $0.sourceID == filter }) { result in
                Section {
                    if result.isLoading && result.songs.isEmpty {
                        HStack { ProgressView(); Text("搜索中…").foregroundStyle(.secondary) }
                    } else if let error = result.error, result.songs.isEmpty {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                    } else if result.songs.isEmpty {
                        Text("没有结果").font(.footnote).foregroundStyle(.secondary)
                    }
                    let shown = filter == nil ? Array(result.songs.prefix(8)) : result.songs
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, song in
                        RemoteSongRow(song: song)
                            .onTapGesture { play(result.songs, at: index) }
                            .contextMenu { RemoteSongMenu(song: song) }
                    }
                    if filter == nil, result.songs.count > 8 {
                        Button("查看全部 \(result.songs.count)\(result.hasMore ? "+" : "") 首") { filter = result.sourceID }
                            .font(.footnote)
                    } else if filter != nil, result.hasMore {
                        HStack {
                            Spacer()
                            if result.isLoading { ProgressView() } else { Button("加载更多") { model.loadMore(result.sourceID) } }
                            Spacer()
                        }
                        .onAppear { model.loadMore(result.sourceID) }
                    }
                } header: {
                    HStack(spacing: 6) {
                        SourceMarkView(source: plugins.platform(result.sourceID), size: 14,
                                       color: PlatformStyle.colors(for: plugins.platform(result.sourceID))[0])
                        Text(plugins.platform(result.sourceID)?.name ?? result.sourceID)
                    }
                }
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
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

    private func play(_ songs: [RemoteSong], at index: Int) {
        let tracks = songs.map { $0.toTrack() }
        tracks.forEach(RemoteArtwork.register)
        player.play(tracks, startAt: index)
    }
}

@MainActor
struct RemoteSongRow: View {
    let song: RemoteSong
    @Environment(PlayerService.self) private var player

    private var isCurrent: Bool { player.currentTrack?.remote?.sourceID == song.sourceID && player.currentTrack?.remoteSong?.songID == song.songID }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(Color.gray.opacity(0.2))
                if let url = song.coverURL {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image { image.resizable().scaledToFill() } else { Image(systemName: "music.note").foregroundStyle(.secondary) }
                    }
                } else {
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
                if isCurrent {
                    RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.35))
                    if player.isResolving {
                        ProgressView().tint(.white).controlSize(.small)
                    } else {
                        Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill").font(.caption).foregroundStyle(.white)
                    }
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 5))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(song.title)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    if song.needsMembership {
                        Text("VIP").font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 3).padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: 1))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text(song.albumName.isEmpty ? song.artistText : "\(song.artistText) · \(song.albumName)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if song.duration > 0 {
                Text(Formatting.time(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

@MainActor
struct RemoteSongMenu: View {
    let song: RemoteSong
    @Environment(PlayerService.self) private var player

    var body: some View {
        Button { player.playNext([track]) } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button { player.addToQueue([track]) } label: {
            Label("加入播放队列", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
    }

    private var track: Track {
        let t = song.toTrack()
        RemoteArtwork.register(t)
        return t
    }
}
