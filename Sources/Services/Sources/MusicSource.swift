import Foundation

/// Placeholder for future online-source plugins (e.g. self-hosted servers,
/// streaming providers). v1 only ships `LocalMusicSource`.
///
/// A source turns its own identifiers into something the player can stream
/// and may also provide lyrics and artwork. Plugins are expected to be loaded
/// from user-installed scripts/bundles in a later version.
protocol MusicSource: Sendable {
    /// Stable identifier stored on `Track.sourceID`, e.g. `"local"`.
    var id: String { get }
    var displayName: String { get }
    var capabilities: MusicSourceCapabilities { get }

    func search(_ query: String, limit: Int) async throws -> [RemoteTrack]
    /// A URL `AVPlayer` can open (file or http(s)).
    func playbackURL(for track: RemoteTrack) async throws -> URL
    func lyrics(for track: RemoteTrack) async throws -> String?
    func artworkURL(for track: RemoteTrack) async throws -> URL?
}

struct MusicSourceCapabilities: OptionSet, Sendable {
    let rawValue: Int
    static let search = MusicSourceCapabilities(rawValue: 1 << 0)
    static let lyrics = MusicSourceCapabilities(rawValue: 1 << 1)
    static let artwork = MusicSourceCapabilities(rawValue: 1 << 2)
    static let playlists = MusicSourceCapabilities(rawValue: 1 << 3)
}

/// A track as described by a remote source, before it is added to the library.
struct RemoteTrack: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var sourceID: String
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval?
    /// Free-form data the plugin needs to resolve the track later.
    var payload: [String: String] = [:]
}

enum MusicSourceError: Error {
    case unsupported
    case notFound
}

/// The built-in source for imported files. Search and resolution go through
/// `LibraryStore`, so this mainly reserves the `"local"` identifier.
struct LocalMusicSource: MusicSource {
    let id = "local"
    let displayName = "本地音乐"
    let capabilities: MusicSourceCapabilities = [.lyrics, .artwork]

    func search(_ query: String, limit: Int) async throws -> [RemoteTrack] { [] }
    func playbackURL(for track: RemoteTrack) async throws -> URL { throw MusicSourceError.unsupported }
    func lyrics(for track: RemoteTrack) async throws -> String? { nil }
    func artworkURL(for track: RemoteTrack) async throws -> URL? { nil }
}

/// Registry that future plugins will register with.
@MainActor
final class MusicSourceRegistry {
    static let shared = MusicSourceRegistry()
    private(set) var sources: [String: any MusicSource] = [:]

    private init() {
        register(LocalMusicSource())
    }

    func register(_ source: any MusicSource) {
        sources[source.id] = source
    }

    func source(withID id: String) -> (any MusicSource)? {
        sources[id]
    }
}
