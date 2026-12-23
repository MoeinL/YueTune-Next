import SwiftUI

@MainActor
struct AlbumsView: View {
    @Environment(LibraryStore.self) private var library
    @State private var query = ""

    private var albums: [Album] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return library.albums }
        return library.albums.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.artist.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        Group {
            if library.albums.isEmpty {
                EmptyLibraryView()
            } else {
                ScrollView {
                    AlbumGrid(albums: albums)
                        .padding()
                }
            }
        }
        .navigationTitle("专辑")
        .searchable(text: $query, prompt: "搜索专辑")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { ImportToolbarButton() }
        }
    }
}

@MainActor
struct AlbumGrid: View {
    let albums: [Album]
    var minimumWidth: CGFloat = 150

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 16)], spacing: 20) {
            ForEach(albums) { album in
                NavigationLink(value: AlbumRoute(id: album.id)) {
                    AlbumCard(album: album)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

@MainActor
struct AlbumCard: View {
    @Environment(PlayerService.self) private var player
    let album: Album

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(trackID: album.artworkTrackID, cornerRadius: 8, pixelSize: 400)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            Text(album.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Text(album.artist)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("播放", systemImage: "play") { player.play(album.tracks, context: .collection) }
            Button("随机播放", systemImage: "shuffle") { player.shufflePlay(album.tracks, context: .collection) }
            Button("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") { player.playNext(album.tracks) }
            Button("添加到播放队列", systemImage: "text.line.last.and.arrowtriangle.forward") { player.addToQueue(album.tracks) }
            AddToPlaylistMenu(trackIDs: album.tracks.map(\.id))
        }
    }
}

@MainActor
struct AlbumDetailView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    let albumID: String

    private var album: Album? { library.albums.first { $0.id == albumID } }

    var body: some View {
        if let album {
            List {
                VStack(spacing: 12) {
                    ArtworkView(trackID: album.artworkTrackID, cornerRadius: 12, pixelSize: 600)
                        .frame(maxWidth: 260)
                        .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
                    VStack(spacing: 4) {
                        Text(album.name).font(.title2.bold()).multilineTextAlignment(.center)
                        NavigationLink(value: ArtistRoute(name: album.artist)) {
                            Text(album.artist).font(.title3).foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        Text(Formatting.summary(count: album.tracks.count, duration: album.duration))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    PlayShuffleButtons(tracks: album.tracks, context: .collection)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowSeparator(.hidden)

                ForEach(Array(album.tracks.enumerated()), id: \.element.id) { index, track in
                    TrackRow(track: track, showsAlbum: false, number: track.trackNumber ?? index + 1)
                        .onTapGesture { player.play(album.tracks, startAt: index, context: .collection) }
                        .contextMenu { TrackContextMenu(track: track) }
                }
            }
            .listStyle(.plain)
            .navigationTitle(album.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        } else {
            ContentUnavailableView("专辑不存在", systemImage: "square.stack")
        }
    }
}
