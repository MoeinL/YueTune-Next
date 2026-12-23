import Foundation
import Network
import SwiftUI
import AVFoundation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 动态封面 (experimental): finds an album's motion artwork on the Apple Music
/// web pages by title / artist / album, downloads it once (~10 MB per album)
/// and plays it full-screen behind the player's large cover. Skipped in Low
/// Data Mode; when nothing matches the static cover stays.
actor AnimatedArtworkService {
    static let shared = AnimatedArtworkService()

    private let directory: URL
    private var misses: [String: Date] = [:]
    private var inFlight: [String: Task<URL?, Never>] = [:]
    private let pathMonitor = NWPathMonitor()
    private let constrainedFlag = ConstrainedFlag()

    final class ConstrainedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }

    static let maxBytes = 40 * 1024 * 1024

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("AnimatedArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let monitor = pathMonitor
        let flag = constrainedFlag
        monitor.pathUpdateHandler = { path in flag.isOn = path.isConstrained }
        monitor.start(queue: DispatchQueue(label: "yuetune.animated-artwork.path"))
    }

    nonisolated var isLowDataMode: Bool { constrainedFlag.isOn }

    struct Query: Sendable, Hashable {
        var title: String
        var artist: String
        var album: String

        /// One video per album (falls back to the song when the album is unknown).
        var cacheKey: String {
            let base = album.isEmpty || album == Track.unknownAlbum ? "song:\(title)|\(artist)" : "album:\(album)|\(artist)"
            return String(format: "%016llx", StableHash.fnv(base.lowercased()))
        }
    }

    private func fileURL(_ key: String) -> URL { directory.appendingPathComponent("\(key).mp4") }

    /// A playable video URL (cached file, or a stream when it can't be stored), or nil.
    func video(for query: Query) async -> URL? {
        let key = query.cacheKey
        let file = fileURL(key)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        if let miss = misses[key], Date().timeIntervalSince(miss) < 6 * 3600 { return nil }
        if constrainedFlag.isOn { return nil }
        if let task = inFlight[key] { return await task.value }
        let task = Task<URL?, Never> { await Self.fetch(query, to: file) }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if result == nil { misses[key] = Date() }
        return result
    }

    func clearCache() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        misses = [:]
    }

    nonisolated var cacheSize: Int64 {
        guard let e = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    // MARK: Lookup

    private static func get(_ url: URL, timeout: TimeInterval = 15) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard status < 400 else { throw URLError(.badServerResponse) }
        return data
    }

    private static func fetch(_ query: Query, to file: URL) async -> URL? {
        do {
            guard let page = try await albumPage(for: query) else { return nil }
            let html = String(decoding: try await get(page), as: UTF8.self)
            guard let master = AnimatedArtworkParser.motionPlaylist(in: html) else { return nil }
            if let stored = try await download(master: master, to: file) {
                AppLog.log(.info, LogCategory.interface, "已下载动态封面（\(ByteCountFormatter.string(fromByteCount: Int64(stored), countStyle: .file))）")
                return file
            }
            return master // segmented .ts: stream it
        } catch {
            AppLog.log(.warn, LogCategory.interface, "动态封面获取失败：\(error.localizedDescription)")
            return nil
        }
    }

    /// iTunes Search → the album's music.apple.com page.
    private static func albumPage(for query: Query) async throws -> URL? {
        let hasAlbum = !query.album.isEmpty && query.album != Track.unknownAlbum
        let term = hasAlbum ? "\(query.album) \(query.artist)" : "\(query.title) \(query.artist)"
        for country in ["cn", "us", "jp"] {
            var c = URLComponents(string: "https://itunes.apple.com/search")!
            c.queryItems = [
                URLQueryItem(name: "term", value: term),
                URLQueryItem(name: "entity", value: hasAlbum ? "album" : "song"),
                URLQueryItem(name: "limit", value: "15"),
                URLQueryItem(name: "country", value: country),
            ]
            guard let url = c.url, let json = try? JSONValue.parse(try await get(url)) else { continue }
            let results = json["results"]?.arrayValue ?? []
            if let match = AnimatedArtworkParser.bestMatch(results, query: query, byAlbum: hasAlbum),
               let page = URL(string: match) {
                return page
            }
        }
        return nil
    }

    /// Downloads the variant closest to ~4 Mbit/s when it's one fMP4 file (or
    /// fMP4 segments). Returns the stored byte count, nil when it must stream.
    private static func download(master: URL, to file: URL) async throws -> Int? {
        let masterText = String(decoding: try await get(master), as: UTF8.self)
        let mediaURL = AnimatedArtworkParser.pickVariant(masterText, base: master) ?? master
        let mediaText = mediaURL == master ? masterText : String(decoding: try await get(mediaURL), as: UTF8.self)
        guard let parts = AnimatedArtworkParser.segments(mediaText, base: mediaURL) else { return nil }
        var blob = Data()
        for part in parts {
            let data = try await get(part, timeout: 30)
            blob.append(data)
            if blob.count > maxBytes { return nil }
        }
        guard blob.count > 10_000 else { return nil }
        try blob.write(to: file, options: .atomic)
        return blob.count
    }
}

enum StableHash {
    static func fnv(_ text: String) -> UInt64 {
        var h: UInt64 = 0xCBF29CE484222325
        for b in text.utf8 { h = (h ^ UInt64(b)) &* 0x100000001B3 }
        return h
    }
}

/// Pure parsing helpers for 动态封面.
enum AnimatedArtworkParser {
    static func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "[（(\\[【][^）)\\]】]*[）)\\]】]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[\\s\\p{P}\\p{S}]+", with: "", options: .regularExpression)
    }

    static func bestMatch(_ results: [JSONValue], query: AnimatedArtworkService.Query, byAlbum: Bool) -> String? {
        let wantAlbum = normalize(query.album)
        let wantTitle = normalize(query.title)
        let wantArtists = query.artist.split(whereSeparator: { "/、,&".contains($0) }).map { normalize(String($0)) }.filter { !$0.isEmpty }
        var best: (String, Int)?
        for r in results {
            guard let link = r["collectionViewUrl"]?.stringValue else { continue }
            var score = 0
            let album = normalize(r["collectionName"]?.stringValue ?? "")
            let artist = normalize(r["artistName"]?.stringValue ?? "")
            if byAlbum {
                if album == wantAlbum { score += 3 } else if !album.isEmpty && (album.contains(wantAlbum) || wantAlbum.contains(album)) { score += 1 } else { continue }
            } else {
                let title = normalize(r["trackName"]?.stringValue ?? "")
                if title == wantTitle { score += 3 } else if !title.isEmpty && (title.contains(wantTitle) || wantTitle.contains(title)) { score += 1 } else { continue }
            }
            if wantArtists.isEmpty || wantArtists.contains(where: { artist.contains($0) || $0.contains(artist) }) { score += 2 } else { score -= 2 }
            if score >= 3, score > (best?.1 ?? 0) { best = (link, score) }
        }
        return best?.0
    }

    /// The motion artwork HLS playlist on an album page (square first).
    static func motionPlaylist(in html: String) -> URL? {
        let text = html.replacingOccurrences(of: "\\u002F", with: "/").replacingOccurrences(of: "\\/", with: "/")
        let keyed = try! NSRegularExpression(pattern: "\"(motion[A-Za-z0-9]*)\"\\s*:\\s*\\{[^{}]*?\"video\"\\s*:\\s*\"(https://[^\"]+?\\.m3u8[^\"]*)\"")
        var found: [(String, String)] = []
        for m in keyed.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let k = Range(m.range(at: 1), in: text), let v = Range(m.range(at: 2), in: text) else { continue }
            found.append((String(text[k]), String(text[v])))
        }
        let preferred = found.first { $0.0.lowercased().contains("square") } ?? found.first
        if let url = preferred.flatMap({ URL(string: $0.1) }) { return url }
        let loose = try! NSRegularExpression(pattern: "https://mvod\\.itunes\\.apple\\.com/[^\"\\s<>]+?\\.m3u8")
        if let m = loose.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let r = Range(m.range, in: text) {
            return URL(string: String(text[r]))
        }
        return nil
    }

    /// Master playlist → media playlist with bandwidth closest to `target`.
    static func pickVariant(_ master: String, base: URL, target: Double = 4_000_000) -> URL? {
        let lines = master.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var variants: [(Double, URL)] = []
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            var bandwidth = 0.0
            if let r = line.range(of: "BANDWIDTH=") {
                bandwidth = Double(line[r.upperBound...].prefix { $0.isNumber }) ?? 0
            }
            if line.contains("CODECS=\"") && line.lowercased().contains("dvh1") { continue } // Dolby Vision
            if i + 1 < lines.count, !lines[i + 1].hasPrefix("#"), let url = URL(string: lines[i + 1], relativeTo: base) {
                variants.append((bandwidth, url.absoluteURL))
            }
        }
        return variants.min { abs($0.0 - target) < abs($1.0 - target) }?.1
    }

    /// The URLs to concatenate into one fMP4 file, or nil when the playlist
    /// uses MPEG-TS segments (which can't be stored as a single .mp4).
    static func segments(_ media: String, base: URL) -> [URL]? {
        var mapURL: URL?
        var parts: [URL] = []
        for raw in media.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-MAP:"), let r = line.range(of: "URI=\"") {
                let uri = line[r.upperBound...].prefix { $0 != "\"" }
                mapURL = URL(string: String(uri), relativeTo: base)?.absoluteURL
            } else if !line.isEmpty, !line.hasPrefix("#"), let url = URL(string: line, relativeTo: base)?.absoluteURL {
                parts.append(url)
            }
        }
        guard !parts.isEmpty else { return nil }
        if parts.contains(where: { $0.pathExtension.lowercased() == "ts" }) { return nil }
        // Byte-range playlists point every segment (and the map) at one file.
        let unique = Array(NSOrderedSet(array: ([mapURL].compactMap { $0 } + parts).map { $0.absoluteString })) as? [String] ?? []
        if unique.count == 1, let only = URL(string: unique[0]) { return [only] }
        var result: [URL] = []
        if let mapURL { result.append(mapURL) }
        for p in parts where !result.contains(p) { result.append(p) }
        return result
    }
}

// MARK: - View

/// Looping, muted video filling its frame (aspect fill).
struct LoopingVideoView {
    let url: URL
    var isPlaying: Bool

    final class Coordinator {
        let player = AVQueuePlayer()
        var looper: AVPlayerLooper?
        var url: URL?

        func load(_ url: URL) {
            guard self.url != url else { return }
            self.url = url
            player.isMuted = true
            player.preventsDisplaySleepDuringVideoPlayback = false
            #if os(iOS)
            player.audiovisualBackgroundPlaybackPolicy = .pauses
            #endif
            let item = AVPlayerItem(url: url)
            looper = AVPlayerLooper(player: player, templateItem: item)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}

#if canImport(UIKit)
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

extension LoopingVideoView: UIViewRepresentable {
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = context.coordinator.player
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        context.coordinator.load(url)
        if isPlaying { context.coordinator.player.play() } else { context.coordinator.player.pause() }
    }

    static func dismantleUIView(_ view: PlayerLayerView, coordinator: Coordinator) {
        coordinator.player.pause()
        coordinator.looper = nil
    }
}
#elseif canImport(AppKit)
extension LoopingVideoView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: context.coordinator.player)
        layer.videoGravity = .resizeAspectFill
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer = layer
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.load(url)
        if isPlaying { context.coordinator.player.play() } else { context.coordinator.player.pause() }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.player.pause()
        coordinator.looper = nil
    }
}
#endif

/// Full-screen 动态封面 behind the player (empty when off / not found).
@MainActor
struct AnimatedArtworkBackground: View {
    let track: Track?
    let isPlaying: Bool
    @State private var prefs = AppPreferences.shared
    @State private var videoURL: URL?

    var body: some View {
        ZStack {
            if prefs.animatedArtwork, let videoURL {
                LoopingVideoView(url: videoURL, isPlaying: isPlaying)
                    .ignoresSafeArea()
                    .overlay(
                        LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.05), .black.opacity(0.55)],
                                       startPoint: .top, endPoint: .bottom)
                            .ignoresSafeArea()
                    )
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.8), value: videoURL)
        .task(id: TaskKey(trackID: track?.id, enabled: prefs.animatedArtwork)) {
            videoURL = nil
            guard prefs.animatedArtwork, let track else { return }
            let query = AnimatedArtworkService.Query(title: track.title, artist: track.artist, album: track.album)
            let url = await AnimatedArtworkService.shared.video(for: query)
            guard !Task.isCancelled else { return }
            videoURL = url
        }
    }

    private struct TaskKey: Hashable {
        var trackID: UUID?
        var enabled: Bool
    }
}
