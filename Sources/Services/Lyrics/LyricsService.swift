import Foundation

/// Finds and parses lyrics for a track.
///
/// Lookup order:
/// 1. A sidecar `.lrc` copied into Application Support at import time (or
///    added by the user from the lyrics view).
/// 2. A `.lrc` with the same base name next to the audio file (works when the
///    app can read that folder, e.g. non-sandboxed or folder imports).
/// 3. Lyrics embedded in the file's metadata (cached at import time).
enum LyricsService {

    static func lyrics(for track: Track, audioURL: URL?) async -> Lyrics {
        // Nonisolated async function: file I/O and parsing run off the main actor.
        let trackID = track.id
        if let text = readText(at: AppPaths.sidecarLyricsURL(for: trackID)) {
            return LyricsDecoder.decode(text: text)
        }
        if let audioURL, let text = readSibling(of: audioURL) {
            return LyricsDecoder.decode(text: text)
        }
        if let text = readText(at: AppPaths.embeddedLyricsURL(for: trackID)) {
            return LyricsDecoder.decode(text: text)
        }
        return Lyrics.empty
    }

    /// Stores user-provided lyrics for `trackID`, replacing earlier ones.
    static func saveSidecar(_ text: String, for trackID: UUID) throws {
        try text.write(to: AppPaths.sidecarLyricsURL(for: trackID), atomically: true, encoding: .utf8)
    }

    static func saveEmbedded(_ text: String, for trackID: UUID) throws {
        try text.write(to: AppPaths.embeddedLyricsURL(for: trackID), atomically: true, encoding: .utf8)
    }

    static func removeAll(for trackID: UUID) {
        try? FileManager.default.removeItem(at: AppPaths.sidecarLyricsURL(for: trackID))
        try? FileManager.default.removeItem(at: AppPaths.embeddedLyricsURL(for: trackID))
    }

    /// Reads a text file trying UTF-8, UTF-16 (BOM) and GB18030 (common for Chinese LRC files).
    static func readText(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return decodeText(data)
    }

    static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let s = String(data: data, encoding: .utf16) { return s }
        }
        if let s = String(data: data, encoding: .utf8) { return s }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gb18030) { return s }
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)))
        if let s = String(data: data, encoding: big5) { return s }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func readSibling(of audioURL: URL) -> String? {
        let base = audioURL.deletingPathExtension()
        for ext in ["lrc", "LRC"] {
            let candidate = base.appendingPathExtension(ext)
            if let text = readText(at: candidate) { return text }
        }
        return nil
    }
}
