import Foundation

enum DownloadState: String, Codable, Sendable {
    case queued, downloading, processing, paused, failed, completed

    var isActive: Bool { self == .queued || self == .downloading || self == .processing }
}

/// One song in 下载管理. Persisted in `downloads.json`; the files live in
/// `Downloads/<folder>/` (audio.<ext>, cover.jpg, lyrics.json / lyrics.lrc).
struct DownloadRecord: Codable, Identifiable, Hashable, Sendable {
    /// Song key (`<sourceID>:<songID>`).
    var id: String
    var track: Track
    /// Quality the user asked for.
    var quality: String
    /// Quality the platform served (may be lower).
    var servedQuality: String?
    var state: DownloadState
    var receivedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var error: String?
    var dateAdded: Date
    var dateCompleted: Date?
    var folder: String
    var audioFile: String?
    var hasCover = false
    var lyricsFile: String?
    /// Source being transferred (kept until the file is decrypted).
    var sourceURL: String?
    var encryptionScheme: String?
    var encryptionKey: String?
    var format: String?

    var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1 : 0 }
        return min(1, Double(receivedBytes) / Double(totalBytes))
    }

    var fileSize: Int64 = 0
}

extension DownloadRecord {
    static func folderName(for key: String) -> String { CacheIndex.safeName(key) }
}
