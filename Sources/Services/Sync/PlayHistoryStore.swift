import Foundation
import Observation

/// 最近播放: one row per song, newest first, kept in Application Support.
@MainActor
@Observable
final class PlayHistoryStore {
    static let shared = PlayHistoryStore()

    struct Entry: Codable, Hashable, Identifiable, Sendable {
        var track: Track
        var playedAt: Date
        var id: UUID { track.id }
    }

    private(set) var entries: [Entry] = []
    /// When the user last cleared the history (synced so the clear reaches other devices).
    private(set) var clearedAt: Date?

    @ObservationIgnored private let fileURL = AppPaths.root.appendingPathComponent("history.json")
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private struct FileFormat: Codable, Sendable {
        var version = 1
        var entries: [Entry]
        var clearedAt: Date?
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let file = try? JSONDecoder().decode(FileFormat.self, from: data) {
            entries = file.entries
            clearedAt = file.clearedAt
            for entry in entries where entry.track.isRemote { RemoteArtwork.register(entry.track) }
        }
    }

    var tracks: [Track] { entries.map(\.track) }

    func record(_ track: Track) {
        var copy = track
        copy.bookmark = track.isRemote ? Data() : track.bookmark
        entries.removeAll { $0.track.id == track.id }
        entries.insert(Entry(track: copy, playedAt: Date()), at: 0)
        if entries.count > SyncHistory.limit { entries.removeLast(entries.count - SyncHistory.limit) }
        scheduleSave()
    }

    func remove(_ id: UUID) {
        entries.removeAll { $0.track.id == id }
        scheduleSave()
    }

    func clear() {
        entries = []
        clearedAt = Date()
        scheduleSave()
    }

    /// Replaces the history with the synced one.
    func replace(with newEntries: [Entry], clearedAt: Date?) {
        entries = Array(newEntries.prefix(SyncHistory.limit))
        self.clearedAt = clearedAt
        for entry in entries where entry.track.isRemote { RemoteArtwork.register(entry.track) }
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let file = FileFormat(entries: entries, clearedAt: clearedAt)
        let url = fileURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(file) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}
