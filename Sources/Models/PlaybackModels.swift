import Foundation

enum RepeatMode: String, Codable, CaseIterable, Sendable {
    case off
    case all
    case one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }

    var systemImage: String {
        switch self {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

/// One entry in the play queue. The same track may appear several times,
/// so every entry gets its own identity (needed for reordering in lists).
struct QueueEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    let track: Track

    init(track: Track, id: UUID = UUID()) {
        self.id = id
        self.track = track
    }
}
