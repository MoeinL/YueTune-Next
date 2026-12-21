import Foundation
import AVFoundation

/// Metadata read from an audio file.
struct TrackMetadata: Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var trackNumber: Int?
    var duration: TimeInterval
    var artworkData: Data?
    var lyrics: String?
}

/// Reads tags from audio files with the async `AVAsset` loading API.
enum MetadataLoader {

    /// The caller must hold security-scoped access to `url` while this runs.
    static func load(from url: URL) async -> TrackMetadata {
        let asset = AVURLAsset(url: url)
        var result = TrackMetadata(duration: 0)

        do {
            let (duration, common, formats) = try await asset.load(.duration, .commonMetadata, .availableMetadataFormats)
            let seconds = CMTimeGetSeconds(duration)
            result.duration = seconds.isFinite && seconds > 0 ? seconds : 0

            var items = common
            for format in formats {
                if let formatItems = try? await asset.loadMetadata(for: format) {
                    items.append(contentsOf: formatItems)
                }
            }

            result.title = await firstString(in: items, identifiers: [
                .commonIdentifierTitle, .id3MetadataTitleDescription, .iTunesMetadataSongName
            ], keys: ["TITLE"])
            result.artist = await firstString(in: items, identifiers: [
                .commonIdentifierArtist, .id3MetadataLeadPerformer, .iTunesMetadataArtist
            ], keys: ["ARTIST"])
            result.album = await firstString(in: items, identifiers: [
                .commonIdentifierAlbumName, .id3MetadataAlbumTitle, .iTunesMetadataAlbum
            ], keys: ["ALBUM"])
            result.albumArtist = await firstString(in: items, identifiers: [
                .id3MetadataBand, .iTunesMetadataAlbumArtist
            ], keys: ["ALBUMARTIST", "ALBUM ARTIST"])
            result.lyrics = await firstString(in: items, identifiers: [
                .id3MetadataUnsynchronizedLyric, .iTunesMetadataLyrics
            ], keys: ["LYRICS", "UNSYNCEDLYRICS"])
            result.trackNumber = await trackNumber(in: items)
            result.artworkData = await artwork(in: items)
        } catch {
            // Unreadable metadata is not fatal; the file name is used as title.
        }
        return result
    }

    // MARK: - Helpers

    private static func firstString(in items: [AVMetadataItem],
                                    identifiers: [AVMetadataIdentifier],
                                    keys: [String]) async -> String? {
        for identifier in identifiers {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) {
                if let value = await stringValue(of: item) { return value }
            }
        }
        // Vorbis comments (FLAC) and other free-form keys.
        let upperKeys = Set(keys.map { $0.uppercased() })
        for item in items {
            guard let key = item.key as? String, upperKeys.contains(key.uppercased()) else { continue }
            if let value = await stringValue(of: item) { return value }
        }
        return nil
    }

    private static func stringValue(of item: AVMetadataItem) async -> String? {
        guard let value = try? await item.load(.stringValue) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func trackNumber(in items: [AVMetadataItem]) async -> Int? {
        for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .id3MetadataTrackNumber) {
            if let s = await stringValue(of: item), let n = Int(s.split(separator: "/").first ?? "") {
                return n
            }
        }
        for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .iTunesMetadataTrackNumber) {
            // iTunes stores track numbers as binary: [0, 0, track(2 bytes), total(2 bytes), 0, 0].
            if let data = try? await item.load(.dataValue), data.count >= 4 {
                let bytes = [UInt8](data)
                let n = Int(bytes[2]) << 8 | Int(bytes[3])
                if n > 0 { return n }
            }
        }
        for item in items {
            guard let key = item.key as? String, key.uppercased() == "TRACKNUMBER" else { continue }
            if let s = await stringValue(of: item), let n = Int(s.split(separator: "/").first ?? "") {
                return n
            }
        }
        return nil
    }

    private static func artwork(in items: [AVMetadataItem]) async -> Data? {
        let identifiers: [AVMetadataIdentifier] = [.commonIdentifierArtwork, .id3MetadataAttachedPicture, .iTunesMetadataCoverArt]
        for identifier in identifiers {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) {
                if let data = try? await item.load(.dataValue), !data.isEmpty { return data }
                if let value = try? await item.load(.value), let data = value as? Data, !data.isEmpty { return data }
            }
        }
        return nil
    }
}
