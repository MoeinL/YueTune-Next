import SwiftUI

@MainActor
struct PlaylistsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui

    var body: some View {
        Group {
            if library.playlists.isEmpty {
                ContentUnavailableView {
                    Label("还没有歌单", systemImage: "music.note.list")
                } description: {
                    Text("新建一个歌单，然后在歌曲的菜单里选择“添加到歌单”。")
                } actions: {
                    Button("新建歌单") { ui.promptNewPlaylist() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    ForEach(library.playlists) { playlist in
                        NavigationLink(value: PlaylistRoute(id: playlist.id)) {
                            PlaylistRow(playlist: playlist)
                        }
                        .contextMenu {
                            if tracks.contains(where: \.isRemote) {
                            Button("下载歌单中的在线歌曲", systemImage: "arrow.down.circle") { ui.requestDownload(tracks) }
                        }
                        Button("重命名…", systemImage: "pencil") { ui.promptRename(playlist) }
                            Button("删除歌单", systemImage: "trash", role: .destructive) {
                                library.deletePlaylist(playlist.id)
                            }
                        }
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { library.playlists[$0].id }
                        ids.forEach(library.deletePlaylist)
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("歌单")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    ui.promptNewPlaylist()
                } label: {
                    Label("新建歌单", systemImage: "plus")
                }
            }
        }
    }
}

@MainActor
private struct PlaylistRow: View {
    @Environment(LibraryStore.self) private var library
    let playlist: Playlist

    var body: some View {
        let tracks = library.tracks(in: playlist)
        HStack(spacing: 12) {
            ArtworkView(trackID: tracks.first(where: { $0.hasArtwork })?.id, cornerRadius: 6, pixelSize: 120)
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).lineLimit(1)
                Text("\(tracks.count) 首歌曲")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
struct PlaylistDetailView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui
    let playlistID: UUID

    @State private var showAddSongs = false

    var body: some View {
        if let playlist = library.playlist(withID: playlistID) {
            let tracks = library.tracks(in: playlist)
            List {
                VStack(alignment: .leading, spacing: 12) {
                    Text(Formatting.summary(count: tracks.count, duration: tracks.reduce(0) { $0 + $1.duration }))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    PlayShuffleButtons(tracks: tracks)
                }
                .listRowSeparator(.hidden)
                .padding(.vertical, 6)

                if tracks.isEmpty {
                    Button {
                        showAddSongs = true
                    } label: {
                        Label("添加歌曲", systemImage: "plus.circle")
                    }
                    .listRowSeparator(.hidden)
                }

                ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                    TrackRow(track: track)
                        .onTapGesture { player.play(tracks, startAt: index) }
                        .contextMenu {
                            TrackContextMenu(track: track) {
                                library.removeTracks(at: IndexSet(integer: index), fromPlaylist: playlist.id)
                            }
                        }
                }
                .onMove { source, destination in
                    library.moveTracks(inPlaylist: playlist.id, from: source, to: destination)
                }
                .onDelete { offsets in
                    library.removeTracks(at: offsets, fromPlaylist: playlist.id)
                }
            }
            .listStyle(.plain)
            .navigationTitle(playlist.name)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showAddSongs = true
                    } label: {
                        Label("添加歌曲", systemImage: "plus")
                    }
                    Menu {
                        if tracks.contains(where: \.isRemote) {
                            Button("下载歌单中的在线歌曲", systemImage: "arrow.down.circle") { ui.requestDownload(tracks) }
                        }
                        Button("重命名…", systemImage: "pencil") { ui.promptRename(playlist) }
                        Button("删除歌单", systemImage: "trash", role: .destructive) {
                            library.deletePlaylist(playlist.id)
                        }
                    } label: {
                        Label("更多", systemImage: "ellipsis.circle")
                    }
                    #if os(iOS)
                    EditButton()
                    #endif
                }
            }
            .sheet(isPresented: $showAddSongs) {
                AddSongsSheet(playlistID: playlist.id)
            }
        } else {
            ContentUnavailableView("歌单已删除", systemImage: "music.note.list")
        }
    }
}

/// Multi-select picker for adding library songs to a playlist.
@MainActor
struct AddSongsSheet: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    let playlistID: UUID

    @State private var selection = Set<UUID>()
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List(library.search(query)) { track in
                Button {
                    if selection.contains(track.id) {
                        selection.remove(track.id)
                    } else {
                        selection.insert(track.id)
                    }
                } label: {
                    HStack {
                        Image(systemName: selection.contains(track.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selection.contains(track.id) ? Color.accentColor : Color.secondary)
                        TrackRow(track: track)
                    }
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "搜索")
            .navigationTitle("添加歌曲")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加 (\(selection.count))") {
                        // Keep library order for a predictable result.
                        let ids = library.tracks.map(\.id).filter { selection.contains($0) }
                        library.addTracks(ids, toPlaylist: playlistID)
                        dismiss()
                    }
                    .disabled(selection.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }
}
