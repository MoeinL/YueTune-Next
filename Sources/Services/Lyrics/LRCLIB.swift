import Foundation

/// One lyrics record from LRCLIB (https://lrclib.net), an open, keyless
/// lyrics database. Used as a low-priority fallback lyric source.
struct LRCLIBRecord: Decodable, Equatable, Sendable {
    var id: Int
    var trackName: String
    var artistName: String
    var albumName: String?
    /// Seconds.
    var duration: Double?
    var instrumental: Bool?
    var plainLyrics: String?
    var syncedLyrics: String?

    var hasSynced: Bool { !(syncedLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
    var hasPlain: Bool { !(plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
}

/// Request building, response parsing and matching for LRCLIB. No network
/// code here, so it is unit-tested on any platform (`LRCLIBClient` fetches).
enum LRCLIB {
    static let base = "https://lrclib.net/api"
    /// LRCLIB asks clients to identify themselves.
    static let userAgent = "YueTune/1.0 (https://github.com/MoeinL/YueTune-Next)"

    // MARK: Requests

    /// `/api/get`: exact signature match (track, artist, album, duration).
    static func getURL(title: String, artist: String, album: String?, duration: TimeInterval) -> URL? {
        guard var c = URLComponents(string: base + "/get") else { return nil }
        var items = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
        if let album, !album.isEmpty { items.append(URLQueryItem(name: "album_name", value: album)) }
        if duration > 0 { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        c.queryItems = items
        return c.url
    }

    /// `/api/search` by fields, or by free text `q` when `artist` is empty.
    static func searchURL(title: String, artist: String?) -> URL? {
        guard var c = URLComponents(string: base + "/search") else { return nil }
        if let artist, !artist.isEmpty {
            c.queryItems = [URLQueryItem(name: "track_name", value: title), URLQueryItem(name: "artist_name", value: artist)]
        } else {
            c.queryItems = [URLQueryItem(name: "q", value: title)]
        }
        return c.url
    }

    // MARK: Parsing

    static func decodeSearch(_ data: Data) -> [LRCLIBRecord] {
        (try? JSONDecoder().decode([LRCLIBRecord].self, from: data)) ?? []
    }

    /// `/api/get` answers one record, or `{ statusCode: 404, … }`.
    static func decodeGet(_ data: Data) -> LRCLIBRecord? {
        try? JSONDecoder().decode(LRCLIBRecord.self, from: data)
    }

    /// The player's lyrics for a record (synced preferred over plain).
    static func lyrics(from record: LRCLIBRecord) -> Lyrics {
        if record.instrumental == true && !record.hasSynced && !record.hasPlain {
            return Lyrics(lines: [LyricLine(id: 0, time: 0, text: LyricsDecoder.instrumentalText)],
                          metadata: ["instrumental": "1"], offset: 0, isSynced: false)
        }
        if let synced = record.syncedLyrics, record.hasSynced {
            let parsed = LRCParser.parse(synced)
            if !parsed.isEmpty { return parsed }
        }
        if let plain = record.plainLyrics, record.hasPlain {
            let lines = plain.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            var out: [LyricLine] = []
            for text in lines where !text.isEmpty {
                out.append(LyricLine(id: out.count, time: 0, text: text))
            }
            return Lyrics(lines: out, metadata: [:], offset: 0, isSynced: false)
        }
        return .empty
    }

    /// The exported LRC text (for saving next to a download).
    static func lrcText(from record: LRCLIBRecord) -> String? {
        if record.hasSynced { return record.syncedLyrics }
        if record.hasPlain { return record.plainLyrics }
        return nil
    }

    // MARK: Matching

    static func normalize(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "[\\s\\p{P}\\p{S}]+", with: "", options: .regularExpression)
    }

    static func stripNotes(_ s: String) -> String {
        s.replacingOccurrences(of: "[（(\\[【][^）)\\]】]*[）)\\]】]", with: "", options: .regularExpression)
    }

    /// How well `record` fits the song; `nil` when it is a different song
    /// (title mismatch, or a version whose length is far off).
    static func score(_ record: LRCLIBRecord, title: String, artist: String, duration: TimeInterval) -> Double? {
        let t1 = normalize(title), t2 = normalize(record.trackName)
        guard !t1.isEmpty, !t2.isEmpty else { return nil }
        var score = 0.0
        if t1 == t2 { score += 3 }
        else if normalize(stripNotes(title)) == normalize(stripNotes(record.trackName)) { score += 2 }
        else if t1.contains(t2) || t2.contains(t1) { score += 1 }
        else { return nil }

        let wanted = artistSet(artist)
        if !wanted.isEmpty {
            let got = artistSet(record.artistName)
            if !got.isDisjoint(with: wanted) { score += 2 }
            else if wanted.contains(where: { w in got.contains { $0.contains(w) || w.contains($0) } }) { score += 1 }
            else { score -= 1.5 }
        }

        if duration > 0, let d = record.duration, d > 0 {
            let diff = abs(d - duration)
            if diff > 10 { return nil }
            if diff <= 2 { score += 2 } else if diff <= 5 { score += 1 }
        }
        if record.hasSynced { score += 1.5 } else if !record.hasPlain && record.instrumental != true { return nil }
        return score
    }

    /// Best record for the song, when one matches well enough.
    static func best(_ records: [LRCLIBRecord], title: String, artist: String, duration: TimeInterval) -> LRCLIBRecord? {
        var bestRecord: LRCLIBRecord?
        var bestScore = -Double.infinity
        for record in records {
            guard let s = score(record, title: title, artist: artist, duration: duration), s >= 2.5 else { continue }
            if s > bestScore { bestScore = s; bestRecord = record }
        }
        return bestRecord
    }

    private static func artistSet(_ text: String) -> Set<String> {
        let parts = text.split(whereSeparator: { "/、,&;，".contains($0) })
            .flatMap { $0.components(separatedBy: " feat. ") }
            .flatMap { $0.components(separatedBy: " ft. ") }
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
        return Set(parts)
    }
}
