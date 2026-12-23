import Foundation
import Observation

/// Every play with its listened time (听歌报告). Kept separately from the
/// 300-song 最近播放 list, in Application Support/listening.json.
@MainActor
@Observable
final class ListeningStatsStore {
    static let shared = ListeningStatsStore()

    private(set) var events: [ListeningEvent] = []
    private(set) var clearedAt: Date?
    /// Bumped on every change (report views recompute on it).
    private(set) var revision = 0

    @ObservationIgnored private var byID: [String: Int] = [:]
    @ObservationIgnored private let fileURL = AppPaths.root.appendingPathComponent("listening.json")
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private struct FileFormat: Codable, Sendable {
        var version = 1
        var events: [ListeningEvent]
        var clearedAt: Date?
    }

    private init() {
        if let data = try? Data(contentsOf: fileURL),
           let file = try? JSONDecoder().decode(FileFormat.self, from: data) {
            events = file.events.sorted { $0.startedAt < $1.startedAt }
            clearedAt = file.clearedAt
        }
        reindex()
    }

    /// Adds or updates (same id) a play.
    func record(_ event: ListeningEvent) {
        guard event.played > 0 else { return }
        if let i = byID[event.id] {
            guard events[i] != event else { return }
            events[i] = event
        } else {
            events.append(event)
            if events.count > 1, events[events.count - 2].startedAt > event.startedAt {
                events.sort { $0.startedAt < $1.startedAt }
                reindex()
            } else {
                byID[event.id] = events.count - 1
            }
        }
        changed()
    }

    func clear() {
        events = []
        clearedAt = Date()
        reindex()
        changed()
    }

    /// Replaces the events with the synced ones.
    func replace(with newEvents: [ListeningEvent], clearedAt: Date?) {
        events = newEvents.sorted { $0.startedAt != $1.startedAt ? $0.startedAt < $1.startedAt : $0.id < $1.id }
        self.clearedAt = clearedAt
        reindex()
        changed()
    }

    var totalSeconds: Double { events.reduce(0) { $0 + $1.played } }

    private func reindex() {
        byID = Dictionary(events.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { _, b in b })
    }

    private func changed() {
        revision &+= 1
        saveTask?.cancel()
        let file = FileFormat(events: events, clearedAt: clearedAt)
        let url = fileURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(file) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// The play that is going on right now (PlayerService keeps one).
struct ListeningSession {
    let id = UUID().uuidString
    let track: Track
    let startedAt = Date()
    var played: Double = 0
    var maxPosition: Double = 0
    var lastTick: Date?
    var lastCheckpoint: Double = 0
    var length: Double = 0

    func event(completed: Bool) -> ListeningEvent {
        ListeningEvent(id: id, songKey: LibraryStore.syncKey(for: track), title: track.title, artist: track.artist,
                       album: track.album, source: track.remote?.sourceID ?? track.sourceID, startedAt: startedAt,
                       played: (played * 10).rounded() / 10, length: length,
                       completed: completed || ListeningEvent.isCompletion(position: maxPosition, length: length))
    }
}
