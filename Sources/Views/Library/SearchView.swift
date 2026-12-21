import SwiftUI

/// Searches online platforms (plugins) or the local library.
@MainActor
struct SearchView: View {
    enum Scope: String, CaseIterable { case online, library }

    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @State private var query = ""
    @State private var scope: Scope = .online
    @State private var online = OnlineSearchModel()
    @State private var platformFilter: String?
    @State private var plugins = PluginManager.shared

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            Picker("范围", selection: $scope) {
                Text("在线").tag(Scope.online)
                Text("资料库").tag(Scope.library)
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)

            switch scope {
            case .online:
                if trimmed.isEmpty && !plugins.searchablePlatforms.isEmpty {
                    Text("在 \(plugins.searchablePlatforms.map(\.shortName).joined(separator: "、")) 中搜索歌曲")
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                } else {
                    OnlineSearchResultsView(model: online, filter: $platformFilter)
                }
            case .library:
                librarySection
            }
        }
        .listStyle(.plain)
        .navigationTitle("搜索")
        .searchable(text: $query, prompt: scope == .online ? "搜索在线歌曲" : "歌曲、艺人、专辑")
        .onSubmit(of: .search) { runOnlineSearch() }
        .onChange(of: scope) { _, newValue in
            if newValue == .online, trimmed != online.lastQuery { runOnlineSearch() }
        }
        .onChange(of: query) { _, newValue in
            if newValue.isEmpty { online.search("", platforms: []) }
        }
    }

    private func runOnlineSearch() {
        guard scope == .online else { return }
        platformFilter = nil
        online.search(trimmed, platforms: plugins.searchablePlatforms)
    }

    @ViewBuilder
    private var librarySection: some View {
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
}

/// Opens 设置 (sheet).
@MainActor
struct SettingsToolbarButton: View {
    @Environment(UIState.self) private var ui

    var body: some View {
        Button {
            ui.showSettings = true
        } label: {
            Label("设置", systemImage: "gearshape")
        }
        .help("设置")
    }
}
