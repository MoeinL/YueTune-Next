import Foundation

/// Locations inside Application Support used by the app.
enum AppPaths {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundleID = Bundle.main.bundleIdentifier ?? "YueTune"
        return ensure(base.appendingPathComponent(bundleID, isDirectory: true))
    }

    static var libraryFile: URL { root.appendingPathComponent("library.json") }
    static var artworkDirectory: URL { ensure(root.appendingPathComponent("Artwork", isDirectory: true)) }
    static var lyricsDirectory: URL { ensure(root.appendingPathComponent("Lyrics", isDirectory: true)) }

    static func artworkURL(for trackID: UUID) -> URL {
        artworkDirectory.appendingPathComponent("\(trackID.uuidString).jpg")
    }

    /// Lyrics imported from a sidecar `.lrc` (or added manually by the user).
    static func sidecarLyricsURL(for trackID: UUID) -> URL {
        lyricsDirectory.appendingPathComponent("\(trackID.uuidString).lrc")
    }

    /// Lyrics found embedded in the audio file's metadata.
    static func embeddedLyricsURL(for trackID: UUID) -> URL {
        lyricsDirectory.appendingPathComponent("\(trackID.uuidString).embedded.lrc")
    }

    @discardableResult
    private static func ensure(_ url: URL) -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }
}
