import SwiftUI

@MainActor
struct ArtistsView: View {
    @Environment(LibraryStore.self) private var library
    @State private var query = ""

    private var artists: [Artist] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return library.artists }
        return library.artists.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        Group {
            if library.artists.isEmpty {
                EmptyLibraryView()
            } else {
                List(artists) { artist in
                    NavigationLink(value: ArtistRoute(name: artist.name)) {
                        HStack(spacing: 12) {
                            ArtworkView(trackID: artist.artworkTrackID, cornerRadius: 24, pixelSize: 120)
                                .frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(artist.name).lineLimit(1)
                                Text("\(artist.albums.count) 张专辑 · \(artist.tracks.count) 首歌曲")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("艺人")
        .searchable(text: $query, prompt: "搜索艺人")
    }
}

@MainActor
struct ArtistDetailView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    let artistName: String

    private var artist: Artist? { library.artists.first { $0.name == artistName } }

    var body: some View {
        if let artist {
            List {
                VStack(alignment: .leading, spacing: 16) {
                    Text(Formatting.summary(count: artist.tracks.count,
                                            duration: artist.tracks.reduce(0) { $0 + $1.duration }))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    PlayShuffleButtons(tracks: artist.tracks)
                    Text("专辑").font(.title3.bold())
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 16) {
                            ForEach(artist.albums) { album in
                                NavigationLink(value: AlbumRoute(id: album.id)) {
                                    AlbumCard(album: album).frame(width: 150)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Text("歌曲").font(.title3.bold())
                }
                .listRowSeparator(.hidden)
                .padding(.vertical, 8)

                ForEach(Array(artist.tracks.enumerated()), id: \.element.id) { index, track in
                    TrackRow(track: track)
                        .onTapGesture { player.play(artist.tracks, startAt: index) }
                        .contextMenu { TrackContextMenu(track: track) }
                }
            }
            .listStyle(.plain)
            .navigationTitle(artist.name)
        } else {
            ContentUnavailableView("艺人不存在", systemImage: "music.mic")
        }
    }
}
