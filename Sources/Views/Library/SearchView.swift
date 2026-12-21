import SwiftUI

/// Searches songs, albums and artists at once.
@MainActor
struct SearchView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @State private var query = ""

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            if trimmed.isEmpty {
                Text("输入歌曲名、艺人或专辑")
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            } else {
                let songs = library.search(trimmed)
                let albums = library.albums.filter {
                    $0.name.localizedCaseInsensitiveContains(trimmed) || $0.artist.localizedCaseInsensitiveContains(trimmed)
                }
                let artists = library.artists.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }

                if songs.isEmpty && albums.isEmpty && artists.isEmpty {
                    ContentUnavailableView.search(text: trimmed)
                        .listRowSeparator(.hidden)
                }

                if !artists.isEmpty {
                    Section("艺人") {
                        ForEach(artists.prefix(8)) { artist in
                            NavigationLink(value: ArtistRoute(name: artist.name)) {
                                Label(artist.name, systemImage: "music.mic")
                            }
                        }
                    }
                }
                if !albums.isEmpty {
                    Section("专辑") {
                        ForEach(albums.prefix(8)) { album in
                            NavigationLink(value: AlbumRoute(id: album.id)) {
                                HStack(spacing: 12) {
                                    ArtworkView(trackID: album.artworkTrackID, cornerRadius: 5, pixelSize: 120)
                                        .frame(width: 44, height: 44)
                                    VStack(alignment: .leading) {
                                        Text(album.name).lineLimit(1)
                                        Text(album.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                        }
                    }
                }
                if !songs.isEmpty {
                    Section("歌曲") {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, track in
                            TrackRow(track: track)
                                .onTapGesture { player.play(songs, startAt: index) }
                                .contextMenu { TrackContextMenu(track: track) }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("搜索")
        .searchable(text: $query, prompt: "歌曲、艺人、专辑")
    }
}
