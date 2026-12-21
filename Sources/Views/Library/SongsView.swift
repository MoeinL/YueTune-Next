import SwiftUI

@MainActor
struct SongsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui
    @State private var query = ""

    private var tracks: [Track] { library.search(query) }

    var body: some View {
        Group {
            if library.tracks.isEmpty {
                EmptyLibraryView()
            } else {
                SongList(tracks: tracks, header: query.isEmpty ? AnyView(PlayShuffleButtons(tracks: tracks)) : nil)
            }
        }
        .navigationTitle("歌曲")
        .searchable(text: $query, prompt: "搜索歌曲、艺人、专辑")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { ImportToolbarButton() }
        }
    }
}

/// A plain list of tracks that plays the list from the tapped row.
@MainActor
struct SongList: View {
    @Environment(PlayerService.self) private var player
    let tracks: [Track]
    var header: AnyView?

    var body: some View {
        List {
            if let header {
                header
                    .listRowSeparator(.hidden)
                    .padding(.vertical, 4)
            }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                TrackRow(track: track)
                    .onTapGesture { player.play(tracks, startAt: index) }
                    .contextMenu { TrackContextMenu(track: track) }
                    #if os(iOS)
                    .swipeActions(edge: .leading) {
                        Button { player.playNext([track]) } label: {
                            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                        .tint(.indigo)
                        Button { player.addToQueue([track]) } label: {
                            Label("加入队列", systemImage: "text.line.last.and.arrowtriangle.forward")
                        }
                        .tint(.orange)
                    }
                    #endif
            }
        }
        .listStyle(.plain)
    }
}

@MainActor
struct EmptyLibraryView: View {
    @Environment(UIState.self) private var ui

    var body: some View {
        ContentUnavailableView {
            Label("资料库为空", systemImage: "music.note.house")
        } description: {
            Text("导入 MP3、M4A、FLAC、WAV 文件或整个文件夹。同名的 .lrc 歌词可以一起选择。")
        } actions: {
            Button("导入音乐") { ui.isImporterPresented = true }
                .buttonStyle(.borderedProminent)
        }
    }
}
