import SwiftUI

/// One song in a list.
@MainActor
struct TrackRow: View {
    @Environment(PlayerService.self) private var player
    let track: Track
    var showArtwork = true
    var showsAlbum = true
    var number: Int?

    private var isCurrent: Bool { player.currentTrack?.id == track.id }

    var body: some View {
        HStack(spacing: 12) {
            if let number {
                Group {
                    if isCurrent {
                        Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text("\(number)").foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline.monospacedDigit())
                .frame(width: 26)
            } else if showArtwork {
                ArtworkView(trackID: track.id, cornerRadius: 5, pixelSize: 120)
                    .frame(width: 44, height: 44)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.35))
                            Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                .font(.caption)
                                .foregroundStyle(.white)
                        }
                    }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(track.title)
                        .font(.body)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .lineLimit(1)
                    DownloadedMark(songKey: track.remoteSong?.id)
                }
                Text(showsAlbum ? "\(track.artist) · \(track.album)" : track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(Formatting.time(track.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

/// Context menu shared by every song list.
@MainActor
struct TrackContextMenu: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui
    let track: Track
    /// When shown inside a playlist: removes the song from that playlist.
    var removeFromPlaylist: (() -> Void)?

    var body: some View {
        Button("播放", systemImage: "play") { player.play([track]) }
        Button("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") { player.playNext([track]) }
        Button("添加到播放队列", systemImage: "text.line.last.and.arrowtriangle.forward") { player.addToQueue([track]) }
        AddToPlaylistMenu(trackIDs: [track.id])
        Button("收藏到歌单…", systemImage: "text.badge.plus") { ui.collectTracks = [track] }
        Button(library.isFavorite(track.id) ? "取消喜欢" : "喜欢", systemImage: library.isFavorite(track.id) ? "heart.slash" : "heart") {
            Task { await LikeStore.shared.toggle(track, library: library) }
        }
        Button("查看评论", systemImage: "text.bubble") { ui.commentsTrack = track }
        DownloadMenuItems(track: track)
        Divider()
        if let removeFromPlaylist {
            Button("从歌单中移除", systemImage: "minus.circle") { removeFromPlaylist() }
        }
        Button("从资料库删除…", systemImage: "trash", role: .destructive) {
            ui.pendingDeletion = [track.id]
        }
    }
}

/// "Add to playlist" submenu.
@MainActor
struct AddToPlaylistMenu: View {
    @Environment(LibraryStore.self) private var library
    @Environment(UIState.self) private var ui
    let trackIDs: [UUID]

    var body: some View {
        Menu {
            Button("新建歌单…", systemImage: "plus") { ui.promptNewPlaylist(adding: trackIDs) }
            if !library.playlists.isEmpty {
                Divider()
                ForEach(library.playlists) { playlist in
                    Button(playlist.name) { library.addTracks(trackIDs, toPlaylist: playlist.id) }
                }
            }
        } label: {
            Label("添加到歌单", systemImage: "text.badge.plus")
        }
    }
}

/// "Play" + "Shuffle" buttons used at the top of collections.
@MainActor
struct PlayShuffleButtons: View {
    @Environment(PlayerService.self) private var player
    let tracks: [Track]
    var context: QueueContext = .other

    var body: some View {
        HStack(spacing: 12) {
            Button {
                player.play(tracks, startAt: 0, shuffled: false, context: context)
            } label: {
                Label("播放", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            Button {
                player.shufflePlay(tracks, context: context)
            } label: {
                Label("随机播放", systemImage: "shuffle")
                    .frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .disabled(tracks.isEmpty)
    }
}
