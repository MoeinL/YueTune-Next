import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Resolves a library track to a playable file URL.
@MainActor
protocol TrackURLResolving: AnyObject {
    func resolveURL(for track: Track) -> URL?
}

/// The local library: tracks, playlists and derived albums/artists.
/// Persisted as JSON in Application Support.
@MainActor
@Observable
final class LibraryStore: TrackURLResolving {

    private(set) var tracks: [Track] = []
    private(set) var playlists: [Playlist] = []
    private(set) var albums: [Album] = []
    private(set) var artists: [Artist] = []

    private(set) var isImporting = false
    private(set) var importCompleted = 0
    private(set) var importTotal = 0
    var lastError: String?

    @ObservationIgnored private var tracksByID: [UUID: Track] = [:]
    /// Online songs saved into local playlists (not shown as library songs).
    private(set) var remoteTracks: [UUID: Track] = [:]
    @ObservationIgnored private let writer = LibraryWriter()
    @ObservationIgnored private let fileURL: URL

    nonisolated static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "flac", "wav", "aif", "aiff", "caf", "alac", "mp4"]
    nonisolated static let lyricsExtensions: Set<String> = ["lrc", "ttml"]

    /// Content types offered by the file importer.
    static var importableTypes: [UTType] {
        var types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff, .folder]
        if let flac = UTType(filenameExtension: "flac") { types.append(flac) }
        if let lrc = UTType(filenameExtension: "lrc") { types.append(lrc) }
        types.append(.plainText)
        return types
    }

    init(fileURL: URL = AppPaths.libraryFile) {
        self.fileURL = fileURL
        load()
    }

    // MARK: - Lookup

    func track(withID id: UUID) -> Track? { tracksByID[id] ?? remoteTracks[id] }

    func tracks(in playlist: Playlist) -> [Track] {
        playlist.trackIDs.compactMap { tracksByID[$0] ?? remoteTracks[$0] }
    }

    // MARK: - Online songs in local playlists

    /// Keeps online songs so local playlists can hold them.
    func addRemoteTracks(_ newTracks: [Track]) {
        var changed = false
        for track in newTracks where track.isRemote && remoteTracks[track.id] == nil {
            remoteTracks[track.id] = track
            RemoteArtwork.register(track)
            changed = true
        }
        if changed { save() }
    }

    /// Adds any tracks (local or online) to a local playlist, skipping duplicates.
    func addAny(_ newTracks: [Track], toPlaylist id: UUID) {
        addRemoteTracks(newTracks)
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        let existing = Set(playlists[index].trackIDs)
        playlists[index].trackIDs.append(contentsOf: newTracks.map(\.id).filter { !existing.contains($0) })
        save()
    }

    @discardableResult
    func createPlaylist(named name: String, adding newTracks: [Track]) -> Playlist {
        addRemoteTracks(newTracks)
        return createPlaylist(named: name, trackIDs: newTracks.map(\.id))
    }

    // MARK: - 我喜欢的音乐

    var favoritesPlaylist: Playlist? { playlists.first { $0.isFavorites == true } }

    func isFavorite(_ trackID: UUID) -> Bool { favoritesPlaylist?.trackIDs.contains(trackID) ?? false }

    func setFavorite(_ track: Track, _ liked: Bool) {
        if liked { addRemoteTracks([track]) }
        var index = playlists.firstIndex { $0.isFavorites == true }
        if index == nil {
            guard liked else { return }
            playlists.insert(Playlist(name: "我喜欢的音乐", trackIDs: [], isFavorites: true), at: 0)
            index = 0
        }
        guard let i = index else { return }
        if liked {
            if !playlists[i].trackIDs.contains(track.id) { playlists[i].trackIDs.insert(track.id, at: 0) }
        } else {
            playlists[i].trackIDs.removeAll { $0 == track.id }
        }
        save()
    }

    func playlist(withID id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    func search(_ query: String) -> [Track] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return tracks }
        return tracks.filter { $0.matches(q) }
    }

    func resolveURL(for track: Track) -> URL? {
        do {
            let (url, isStale) = try SecurityScopedBookmark.resolve(track.bookmark)
            if isStale {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                if let fresh = try? SecurityScopedBookmark.create(for: url),
                   let index = tracks.firstIndex(where: { $0.id == track.id }) {
                    tracks[index].bookmark = fresh
                    tracksByID[track.id] = tracks[index]
                    save()
                }
            }
            return url
        } catch {
            lastError = "无法打开“\(track.title)”：文件可能已被移动或删除。"
            return nil
        }
    }

    // MARK: - Import

    /// Imports audio files, folders and `.lrc` files selected by the user.
    /// Returns the number of new tracks.
    @discardableResult
    func importItems(at urls: [URL]) async -> Int {
        guard !isImporting else { return 0 }
        isImporting = true
        importCompleted = 0
        importTotal = 0
        defer { isImporting = false }

        // Keep every picked URL accessible for the whole import.
        var scoped: [URL] = []
        for url in urls where url.startAccessingSecurityScopedResource() {
            scoped.append(url)
        }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }

        let (audioFiles, lyricFiles) = Self.collectFiles(from: urls)
        importTotal = audioFiles.count

        var lyricsByKey: [String: URL] = [:]
        var lyricsByName: [String: URL] = [:]
        for lrc in lyricFiles {
            lyricsByKey[Self.matchKey(lrc)] = lrc
            lyricsByName[Self.baseName(lrc)] = lrc
        }
        var usedLyrics = Set<URL>()

        var knownPaths = Set(tracks.map(\.originalPath))
        var newTracks: [Track] = []
        var failures = 0

        for file in audioFiles {
            defer { importCompleted += 1 }
            guard !knownPaths.contains(file.path) else { continue }

            let bookmark: Data
            do {
                bookmark = try SecurityScopedBookmark.create(for: file)
            } catch {
                failures += 1
                continue
            }

            let metadata = await MetadataLoader.load(from: file)
            let id = UUID()

            var hasArtwork = false
            if let artwork = metadata.artworkData {
                hasArtwork = await Task.detached(priority: .utility) {
                    ArtworkCache.shared.store(artwork, for: id)
                }.value
            }

            // Sidecar lyrics: picked together with the audio, or next to it on disk.
            let lrcURL = lyricsByKey[Self.matchKey(file)] ?? lyricsByName[Self.baseName(file)]
            if let lrcURL, let text = LyricsService.readText(at: lrcURL) {
                try? LyricsService.saveSidecar(text, for: id)
                usedLyrics.insert(lrcURL)
            } else if let text = LyricsService.readText(at: file.deletingPathExtension().appendingPathExtension("lrc")) {
                try? LyricsService.saveSidecar(text, for: id)
            }
            if let embedded = metadata.lyrics {
                try? LyricsService.saveEmbedded(embedded, for: id)
            }

            let fileName = file.lastPathComponent
            let track = Track(
                id: id,
                bookmark: bookmark,
                originalPath: file.path,
                fileName: fileName,
                title: metadata.title ?? file.deletingPathExtension().lastPathComponent,
                artist: metadata.artist ?? Track.unknownArtist,
                album: metadata.album ?? Track.unknownAlbum,
                albumArtist: metadata.albumArtist,
                trackNumber: metadata.trackNumber,
                duration: metadata.duration,
                hasArtwork: hasArtwork,
                dateAdded: Date()
            )
            newTracks.append(track)
            knownPaths.insert(file.path)
        }

        // `.lrc` files picked on their own: attach to existing tracks by name.
        var attachedLyrics = 0
        for lrc in lyricFiles where !usedLyrics.contains(lrc) {
            let name = Self.baseName(lrc)
            if let track = tracks.first(where: { Self.baseName(fileName: $0.fileName) == name }),
               let text = LyricsService.readText(at: lrc) {
                try? LyricsService.saveSidecar(text, for: track.id)
                attachedLyrics += 1
            }
        }

        if !newTracks.isEmpty {
            tracks.append(contentsOf: newTracks)
            rebuildIndexes()
            save()
        }
        if failures > 0 {
            lastError = "有 \(failures) 个文件无法导入。"
        } else if newTracks.isEmpty && attachedLyrics == 0 && !audioFiles.isEmpty {
            lastError = "所选歌曲已在资料库中。"
        }
        return newTracks.count
    }

    /// Saves lyrics the user picked for a single track.
    func attachLyrics(from url: URL, to track: Track) -> Bool {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let text = LyricsService.readText(at: url) else {
            lastError = "无法读取歌词文件。"
            return false
        }
        do {
            try LyricsService.saveSidecar(text, for: track.id)
            return true
        } catch {
            lastError = "保存歌词失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Removal

    func removeTracks(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        tracks.removeAll { ids.contains($0.id) }
        for i in playlists.indices {
            playlists[i].trackIDs.removeAll { ids.contains($0) }
        }
        for id in ids {
            ArtworkCache.shared.remove(for: id)
            LyricsService.removeAll(for: id)
        }
        rebuildIndexes()
        save()
    }

    // MARK: - Playlists

    @discardableResult
    func createPlaylist(named name: String, trackIDs: [UUID] = []) -> Playlist {
        let playlist = Playlist(name: Self.cleanName(name, fallback: "新歌单"), trackIDs: trackIDs)
        playlists.append(playlist)
        save()
        return playlist
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].name = Self.cleanName(name, fallback: playlists[index].name)
        save()
    }

    func deletePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        save()
    }

    func addTracks(_ trackIDs: [UUID], toPlaylist id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].trackIDs.append(contentsOf: trackIDs)
        save()
    }

    func removeTracks(at offsets: IndexSet, fromPlaylist id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].trackIDs.remove(atOffsets: offsets)
        save()
    }

    func moveTracks(inPlaylist id: UUID, from source: IndexSet, to destination: Int) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[index].trackIDs.move(fromOffsets: source, toOffset: destination)
        save()
    }

    // MARK: - Sync

    /// Device-independent key of a song (see `SyncKeys`).
    nonisolated static func syncKey(for track: Track) -> String {
        if let song = track.remoteSong { return SyncKeys.remote(song.id) }
        return SyncKeys.local(title: track.title, artist: track.artist, album: track.album)
    }

    /// Local files by sync key (online songs are not included).
    func localTracksBySyncKey() -> [String: Track] {
        Dictionary(tracks.map { (Self.syncKey(for: $0), $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Replaces the playlists (all but 我喜欢的音乐) and/or the liked songs
    /// with synced ones. `nil` keeps the current value.
    func applySynced(playlists synced: [Playlist]?, favorites: [UUID]?, remoteTracks newRemote: [Track]) {
        for track in newRemote where remoteTracks[track.id] == nil {
            remoteTracks[track.id] = track
            RemoteArtwork.register(track)
        }
        var favoritesList = favoritesPlaylist
        if let favorites {
            if favoritesList == nil, !favorites.isEmpty {
                favoritesList = Playlist(name: "我喜欢的音乐", trackIDs: [], isFavorites: true)
            }
            favoritesList?.trackIDs = favorites
        }
        var list = synced ?? playlists.filter { $0.isFavorites != true }
        list.removeAll { $0.isFavorites == true }
        if let favoritesList { list.insert(favoritesList, at: 0) }
        playlists = list
        save()
    }

    // MARK: - Persistence

    private struct LibraryFile: Codable {
        var version: Int = 1
        var tracks: [Track]
        var playlists: [Playlist]
        var remoteTracks: [Track]? = nil
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            let file = try JSONDecoder().decode(LibraryFile.self, from: data)
            tracks = file.tracks
            playlists = file.playlists
            for track in file.remoteTracks ?? [] {
                remoteTracks[track.id] = track
                RemoteArtwork.register(track)
            }
            rebuildIndexes()
        } catch {
            lastError = "资料库文件损坏，已重新开始。"
            // Keep a copy of the broken file for debugging.
            let backup = fileURL.deletingPathExtension().appendingPathExtension("broken.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: fileURL, to: backup)
        }
    }

    private func save() {
        // Only online songs some playlist still holds are kept.
        let referenced = Set(playlists.flatMap(\.trackIDs))
        let keptRemote = remoteTracks.values.filter { referenced.contains($0.id) }
        let file = LibraryFile(tracks: tracks, playlists: playlists, remoteTracks: keptRemote)
        guard let data = try? JSONEncoder().encode(file) else { return }
        let url = fileURL
        let writer = self.writer
        Task.detached(priority: .utility) {
            await writer.write(data, to: url)
        }
    }

    private func rebuildIndexes() {
        tracks.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        tracksByID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let albumGroups = Dictionary(grouping: tracks) { AlbumKey(name: $0.album, artist: $0.albumGroupingArtist) }
        albums = albumGroups.map { key, tracks in
            Album(name: key.name, artist: key.artist, tracks: Self.sortedForAlbum(tracks))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        let artistGroups = Dictionary(grouping: tracks) { $0.artist }
        artists = artistGroups.map { name, tracks in
            let albumsForArtist = Dictionary(grouping: tracks) { $0.album }
                .map { group in
                    // Use the same artist as the library-wide album so routes match.
                    Album(name: group.key,
                          artist: group.value.first?.albumGroupingArtist ?? name,
                          tracks: Self.sortedForAlbum(group.value))
                }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return Artist(name: name, tracks: tracks, albums: albumsForArtist)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - Helpers

    private struct AlbumKey: Hashable {
        var name: String
        var artist: String
    }

    private static func sortedForAlbum(_ tracks: [Track]) -> [Track] {
        tracks.sorted { lhs, rhs in
            switch (lhs.trackNumber, rhs.trackNumber) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }

    private static func cleanName(_ name: String, fallback: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    private static func baseName(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.lowercased()
    }

    private static func baseName(fileName: String) -> String {
        (fileName as NSString).deletingPathExtension.lowercased()
    }

    private static func matchKey(_ url: URL) -> String {
        url.deletingLastPathComponent().path + "/" + baseName(url)
    }

    /// Expands folders (recursively) and splits files into audio and lyrics.
    /// Synchronous on purpose: `FileManager.DirectoryEnumerator` cannot be
    /// iterated from async contexts.
    nonisolated static func collectFiles(from urls: [URL]) -> (audio: [URL], lyrics: [URL]) {
        var audio: [URL] = []
        var lyrics: [URL] = []

        func consider(_ url: URL) {
            let ext = url.pathExtension.lowercased()
            if audioExtensions.contains(ext) {
                audio.append(url)
            } else if lyricsExtensions.contains(ext) {
                lyrics.append(url)
            }
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                guard let enumerator = FileManager.default.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else { continue }
                while let child = enumerator.nextObject() as? URL {
                    consider(child)
                }
            } else {
                consider(url)
            }
        }
        audio.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return (audio, lyrics)
    }
}

/// Serialises writes of the library file.
private actor LibraryWriter {
    func write(_ data: Data, to url: URL) {
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            print("[LibraryStore] Failed to save library: \(error)")
        }
    }
}
