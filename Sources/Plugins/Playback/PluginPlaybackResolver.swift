import Foundation

/// Resolves plugin songs at play time (`PlayerService` calls this for every
/// remote track) and loads their lyrics.
@MainActor
protocol RemotePlaybackResolving: AnyObject {
    func playableURL(for track: Track) async throws -> URL
    func lyrics(for track: Track) async -> Lyrics
    func trackDidStart(_ track: Track)
}

/// Downloads cover art of remote songs into the artwork cache so every view
/// (lists, Now Playing, lock screen) finds it by track id.
enum RemoteArtwork {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [UUID: URL] = [:]
    nonisolated(unsafe) private static var inFlight: Set<UUID> = []

    static func register(_ track: Track) {
        guard let url = track.remoteSong?.coverURL else { return }
        lock.lock(); urls[track.id] = url; lock.unlock()
    }

    static func url(for id: UUID) -> URL? {
        lock.lock(); defer { lock.unlock() }
        return urls[id]
    }

    private static func claim(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return inFlight.insert(id).inserted
    }

    private static func release(_ id: UUID) {
        lock.lock(); inFlight.remove(id); lock.unlock()
    }

    static func isCached(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: AppPaths.artworkURL(for: id).path)
    }

    /// Downloads and stores the cover if needed. Returns `true` when cached.
    @discardableResult
    static func ensure(_ id: UUID, url: URL?) async -> Bool {
        if isCached(id) { return true }
        guard let url = url ?? self.url(for: id), claim(id) else { return false }
        defer { release(id) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let result = try? await URLSession.shared.data(for: request),
              ((result.1 as? HTTPURLResponse)?.statusCode ?? 200) < 400, !result.0.isEmpty else { return false }
        return ArtworkCache.shared.store(result.0, for: id)
    }
}

@MainActor
final class PluginPlaybackResolver: RemotePlaybackResolving {
    static let shared = PluginPlaybackResolver()

    private var manager: PluginManager { PluginManager.shared }

    /// Quality ids from lowest to highest (GUIDE §9).
    static let qualityOrder = ["standard", "higher", "exhigh", "lossless", "hires", "jyeffect", "sky", "jymaster"]
    static let qualityTitles: [String: String] = [
        "standard": "标准", "higher": "较高", "exhigh": "极高", "lossless": "无损", "hires": "Hi-Res",
        "jyeffect": "高清臻音", "sky": "全景声", "jymaster": "母带",
    ]

    /// The preferred tier, lowered to the best tier the source offers.
    func quality(for client: PluginSourceClient, preferred: String? = nil) -> String {
        let preferred = preferred ?? manager.quality
        let offered = client.qualities
        guard !offered.isEmpty, !offered.contains(preferred) else { return preferred }
        let rank = Self.qualityOrder.firstIndex(of: preferred) ?? 2
        let candidates = offered.filter { (Self.qualityOrder.firstIndex(of: $0) ?? 0) <= rank }
        return candidates.max { (Self.qualityOrder.firstIndex(of: $0) ?? 0) < (Self.qualityOrder.firstIndex(of: $1) ?? 0) }
            ?? offered.first ?? preferred
    }

    /// A plugin `AudioSource` and how to fetch it.
    struct ResolvedAudio: Sendable {
        let source: JSONValue
        let wholeFile: Bool
        let quality: String
        /// Platform that served it (differs from the song's own after 换源).
        let via: String
    }

    // MARK: Playback

    func playableURL(for track: Track) async throws -> URL {
        guard let song = track.remoteSong else { throw PluginError("not-found", "不是在线歌曲") }
        RemoteArtwork.register(track)

        // 1. Downloaded songs play offline.
        if let local = DownloadManager.shared.localAudioURL(for: song.id) {
            DownloadManager.shared.restoreArtworkIfNeeded(song.id)
            return local
        }
        async let artwork: Bool = RemoteArtwork.ensure(track.id, url: song.coverURL)
        // 2. 边听边缓存.
        if let cached = AudioCache.shared.lookup(song.id) {
            _ = await artwork
            return cached
        }
        // 3. Resolve through the plugin (own platform, then 换源).
        let resolved = try await audioSource(for: song, preferredQuality: nil)
        let url = try await materialize(resolved, songID: song.id)
        _ = await artwork
        return url
    }

    /// Resolves the song's `AudioSource` on its own platform, falling back
    /// to other platforms' copies. Used by playback and downloads.
    func audioSource(for song: RemoteSong, preferredQuality: String?) async throws -> ResolvedAudio {
        var ownError: Error?
        if let client = manager.client(for: song.sourceID), client.supports("playback.audio@1", "getAudioSource") {
            do {
                let q = quality(for: client, preferred: preferredQuality)
                let source = try await client.getAudioSource(song.pluginShape, quality: q)
                return ResolvedAudio(source: source, wholeFile: client.fetchesWholeFile, quality: q,
                                     via: manager.platform(song.sourceID)?.name ?? song.sourceID)
            } catch {
                ownError = error
                let code = (error as? PluginError)?.code ?? ""
                guard ["no-stream", "membership-required", "not-found", "region-blocked", "timeout"].contains(code) else { throw error }
            }
        } else if manager.platform(song.sourceID) == nil {
            ownError = PluginError("unsupported", "未安装“\(song.sourceID)”平台插件")
        }
        // 自定义源 (LX Music scripts) for 网易云 / QQ / 酷狗 / 酷我 / 咪咕 songs.
        let lx = LXSourceManager.shared
        if lx.canResolve(song) {
            do {
                let result = try await lx.resolve(song, tier: preferredQuality ?? manager.quality)
                return ResolvedAudio(source: ["url": .string(result.url.absoluteString)], wholeFile: false,
                                     quality: result.tier, via: result.via)
            } catch {
                // Fall through to other platforms.
            }
        }
        do {
            let resolved = try await crossSource(song, preferredQuality: preferredQuality)
            AppLog.shared.add(.info, "播放", "“\(song.title)” 换源到 \(resolved.via)")
            return resolved
        } catch {
            throw ownError ?? error
        }
    }

    /// Plays another platform's copy of the song: source-only plugins get the
    /// song directly, platform plugins search and match title, artist and duration.
    private func crossSource(_ song: RemoteSong, preferredQuality: String?) async throws -> ResolvedAudio {
        let candidates = manager.platformSources.filter { $0.mode != .disabled && $0.canPlay && $0.id != song.sourceID }
        guard !candidates.isEmpty else {
            throw PluginError("no-stream", "没有可用的音源。可以在 设置 → 插件 安装提供音源的插件。")
        }
        let clients: [(PlatformSource, PluginSourceClient, String)] = candidates.compactMap { s in
            manager.client(for: s.id).map { (s, $0, quality(for: $0, preferred: preferredQuality)) }
        }
        let budget: TimeInterval = clients.contains { $0.1.fetchesWholeFile } ? 20 : 12

        enum Outcome: Sendable { case found(ResolvedAudio), failed, deadline }
        let result: ResolvedAudio? = await withTaskGroup(of: Outcome.self) { group in
            for (source, client, quality) in clients {
                group.addTask {
                    do {
                        if source.acceptsForeignSongs {
                            let audio = try await client.getAudioSource(song.foreignShape, quality: quality, timeout: client.fetchesWholeFile ? 20 : 10)
                            return .found(ResolvedAudio(source: audio, wholeFile: client.fetchesWholeFile, quality: quality, via: source.name))
                        }
                        guard source.canSearch else { return .failed }
                        let artist = song.artists.first?.name ?? ""
                        let page = try await client.searchSongs("\(song.title) \(artist)".trimmingCharacters(in: .whitespaces), limit: 10, offset: 0)
                        guard let match = SongMatcher.best(for: song, in: page.items) else { return .failed }
                        let audio = try await client.getAudioSource(match.pluginShape, quality: quality, timeout: 10)
                        return .found(ResolvedAudio(source: audio, wholeFile: client.fetchesWholeFile, quality: quality, via: source.name))
                    } catch {
                        return .failed
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
                return .deadline
            }
            var failures = 0
            while let outcome = await group.next() {
                switch outcome {
                case .found(let resolved):
                    group.cancelAll()
                    return resolved
                case .deadline:
                    group.cancelAll()
                    return nil
                case .failed:
                    failures += 1
                    if failures >= clients.count {
                        group.cancelAll()
                        return nil
                    }
                }
            }
            return nil
        }
        guard let result else {
            throw PluginError("no-stream", "其他平台也没有找到可播放的版本")
        }
        return result
    }

    /// Turns an `AudioSource` into something AVPlayer can open: the stream
    /// itself (cached in the background) or a downloaded, decrypted file in
    /// the audio cache.
    private func materialize(_ resolved: ResolvedAudio, songID: String) async throws -> URL {
        let source = resolved.source
        guard let urlText = source["url"]?.nonEmptyString, let url = URL(string: urlText) else {
            throw PluginError("no-stream", "插件没有返回播放地址")
        }
        let encryption = source["encryption"]
        let scheme = encryption?["scheme"]?.stringValue
        if url.isFileURL { return url }
        if scheme == nil && !resolved.wholeFile && url.scheme?.lowercased().hasPrefix("http") == true {
            AudioCache.shared.fill(key: songID, remoteURL: url, format: source["format"]?.stringValue, quality: resolved.quality)
            return url
        }
        let downloaded = try await EncryptedAudio.download(url)
        defer { try? FileManager.default.removeItem(at: downloaded) }
        let file = try await EncryptedAudio.prepare(downloaded, scheme: scheme, key: encryption?["key"]?.stringValue,
                                                    format: source["format"]?.stringValue, remoteURL: url,
                                                    outputBase: AudioCache.shared.newFileBase(for: songID))
        return AudioCache.shared.register(file, key: songID, quality: resolved.quality)
    }

    func trackDidStart(_ track: Track) {
        guard let song = track.remoteSong, let client = manager.client(for: song.sourceID) else { return }
        let quality = manager.quality
        Task {
            if client.supports("reports@1", "reportPlayback") {
                await client.reportPlayback(["type": "start", "song": song.pluginShape, "position": 0, "quality": .string(quality)])
            }
            if client.supports("reports@1", "recentPlay"), AccountStore.shared.activeAccount(for: song.sourceID) != nil {
                await client.recentPlay(song.pluginShape)
            }
        }
    }

    // MARK: Lyrics

    func lyrics(for track: Track) async -> Lyrics {
        guard let song = track.remoteSong else { return .empty }
        if let client = manager.client(for: song.sourceID), client.supports("lyrics@1", "getLyrics"),
           let value = try? await client.getLyrics(song.pluginShape) {
            let parsed = Self.parseLyrics(value)
            if !parsed.isEmpty { return parsed }
        }
        // Other platforms' lyric sources.
        for source in manager.platformSources where source.id != song.sourceID && source.mode != .disabled
            && (source.descriptor?.has("lyrics@1", "getLyrics") ?? false) && source.canSearch {
            guard let client = manager.client(for: source.id),
                  let page = try? await client.searchSongs("\(song.title) \(song.artists.first?.name ?? "")", limit: 8, offset: 0),
                  let match = SongMatcher.best(for: song, in: page.items),
                  let value = try? await client.getLyrics(match.pluginShape) else { continue }
            let parsed = Self.parseLyrics(value)
            if !parsed.isEmpty { return parsed }
        }
        return .empty
    }

    /// Plugin `Lyrics` → the player's lyrics (word timing, translation, romanization).
    nonisolated static func parseLyrics(_ value: JSONValue) -> Lyrics {
        LyricsDecoder.decode(plugin: value)
    }
}

/// Picks the same recording on another platform.
enum SongMatcher {
    static func normalize(_ s: String) -> String {
        var t = s.lowercased()
        // Drop bracketed notes such as (Live) / （伴奏） only when comparing loosely.
        t = t.replacingOccurrences(of: "[\\s\\p{P}\\p{S}]+", with: "", options: .regularExpression)
        return t
    }

    static func stripNotes(_ s: String) -> String {
        s.replacingOccurrences(of: "[（(\\[【][^）)\\]】]*[）)\\]】]", with: "", options: .regularExpression)
    }

    static func score(_ target: RemoteSong, _ candidate: RemoteSong) -> Double {
        let t1 = normalize(target.title), t2 = normalize(candidate.title)
        var score = 0.0
        if t1 == t2 { score += 3 }
        else if normalize(stripNotes(target.title)) == normalize(stripNotes(candidate.title)) { score += 2 }
        else if !t1.isEmpty && !t2.isEmpty && (t1.contains(t2) || t2.contains(t1)) { score += 1 }
        else { return 0 }
        let a1 = Set(target.artists.map { normalize($0.name) }.filter { !$0.isEmpty })
        let a2 = Set(candidate.artists.map { normalize($0.name) }.filter { !$0.isEmpty })
        if !a1.isEmpty && !a2.isEmpty {
            if !a1.isDisjoint(with: a2) { score += 2 }
            else if a1.contains(where: { x in a2.contains { $0.contains(x) || x.contains($0) } }) { score += 1 }
            else { score -= 2 }
        }
        if let d1 = target.durationMs, let d2 = candidate.durationMs, d1 > 0, d2 > 0 {
            let diff = abs(d1 - d2) / 1000
            if diff <= 3 { score += 1.5 } else if diff <= 8 { score += 0.5 } else if diff > 20 { score -= 2 }
        }
        if candidate.needsMembership { score -= 0.25 }
        return score
    }

    static func best(for target: RemoteSong, in candidates: [RemoteSong]) -> RemoteSong? {
        let scored = candidates.map { ($0, score(target, $0)) }.filter { $0.1 >= 3.5 }
        return scored.max { $0.1 < $1.1 }?.0
    }
}
