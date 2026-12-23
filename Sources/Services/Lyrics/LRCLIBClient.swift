import Foundation

/// Fetches lyrics from LRCLIB: `/api/get` for an exact match, then
/// `/api/search` ranked by `LRCLIB.best`.
enum LRCLIBClient {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var misses: [String: Date] = [:]

    static func find(title: String, artist: String, album: String?, duration: TimeInterval) async -> LRCLIBRecord? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let cleanArtist = artist == Track.unknownArtist ? "" : artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album == Track.unknownAlbum ? nil : album
        let missKey = "\(cleanTitle)\u{1F}\(cleanArtist)\u{1F}\(Int(duration))"
        if isMissed(missKey) { return nil }

        // 1. Exact signature (needs artist and duration to be useful).
        if !cleanArtist.isEmpty, duration > 0,
           let url = LRCLIB.getURL(title: cleanTitle, artist: firstArtist(cleanArtist), album: cleanAlbum, duration: duration),
           let data = await fetch(url), let record = LRCLIB.decodeGet(data),
           LRCLIB.score(record, title: cleanTitle, artist: cleanArtist, duration: duration) != nil {
            return record
        }
        // 2. Search by fields, then by free text.
        var queries: [URL] = []
        if !cleanArtist.isEmpty, let u = LRCLIB.searchURL(title: cleanTitle, artist: firstArtist(cleanArtist)) { queries.append(u) }
        if let u = LRCLIB.searchURL(title: cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(firstArtist(cleanArtist))", artist: nil) {
            queries.append(u)
        }
        for url in queries {
            guard let data = await fetch(url) else { continue }
            let records = LRCLIB.decodeSearch(data)
            if let match = LRCLIB.best(records, title: cleanTitle, artist: cleanArtist, duration: duration) {
                return match
            }
        }
        markMissed(missKey)
        return nil
    }

    private static func firstArtist(_ text: String) -> String {
        text.split(whereSeparator: { "/、,&;，".contains($0) }).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? text
    }

    private static func fetch(_ url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(LRCLIB.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(LRCLIB.userAgent, forHTTPHeaderField: "Lrclib-Client")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    private static func isMissed(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return misses[key].map { Date().timeIntervalSince($0) < 1800 } ?? false
    }

    private static func markMissed(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        misses[key] = Date()
    }
}
