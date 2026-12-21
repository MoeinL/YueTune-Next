import Foundation

/// An album derived from the tracks in the library (not persisted).
struct Album: Identifiable, Hashable, Sendable {
    var id: String { "\(artist)\u{1F}\(name)" }
    var name: String
    var artist: String
    var tracks: [Track]

    /// First track that carries artwork; used for the cover.
    var artworkTrackID: UUID? {
        (tracks.first(where: { $0.hasArtwork }) ?? tracks.first)?.id
    }

    var duration: TimeInterval { tracks.reduce(0) { $0 + $1.duration } }
}

/// An artist derived from the tracks in the library (not persisted).
struct Artist: Identifiable, Hashable, Sendable {
    var id: String { name }
    var name: String
    var tracks: [Track]
    var albums: [Album]

    var artworkTrackID: UUID? {
        (tracks.first(where: { $0.hasArtwork }) ?? tracks.first)?.id
    }
}
