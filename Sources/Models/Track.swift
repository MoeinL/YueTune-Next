import Foundation

/// A single audio file in the local library.
///
/// The file itself is never copied: we keep a security-scoped bookmark so the
/// app can re-open the file across launches (sandbox on macOS, document
/// picker grants on iOS).
struct Track: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    /// Security-scoped bookmark to the audio file.
    var bookmark: Data
    /// Path at import time. Used for de-duplication and as a display hint only.
    var originalPath: String
    var fileName: String

    var title: String
    var artist: String
    var album: String
    var albumArtist: String?
    var trackNumber: Int?
    var duration: TimeInterval

    /// Whether an artwork thumbnail was cached in Application Support.
    var hasArtwork: Bool
    var dateAdded: Date

    /// Source identifier: `"local"` for imported files, otherwise the plugin
    /// source (platform) id.
    var sourceID: String = "local"

    /// Set for songs that play through a plugin (search results, online lists).
    var remote: RemoteSongRef? = nil

    static let unknownArtist = "未知艺人"
    static let unknownAlbum = "未知专辑"

    /// Artist used for album grouping.
    var albumGroupingArtist: String {
        if let albumArtist, !albumArtist.isEmpty { return albumArtist }
        return artist
    }

    var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }
}

extension Track {
    /// `true` when `query` (case/diacritic insensitive) matches title, artist or album.
    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return title.range(of: q, options: options) != nil
            || artist.range(of: q, options: options) != nil
            || album.range(of: q, options: options) != nil
    }
}
