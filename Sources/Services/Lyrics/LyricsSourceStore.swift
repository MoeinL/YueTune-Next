import Foundation
import Observation

/// One set of lyrics the player could show for the current track.
struct LyricsCandidate: Identifiable, Equatable, Sendable {
    /// Stable key, e.g. `plugin:netease:12345`, `amll:ncm-lyrics:12345`, `local`.
    let id: String
    /// Key of the provider, used when remembering the user's choice
    /// (`plugin:netease`, `amll`, `local`).
    let providerKey: String
    let origin: LyricsOrigin
    let sourceName: String
    /// Matched song, e.g. "晴天 – 周杰伦".
    let detail: String
    let lyrics: Lyrics
    let score: Double

    var badges: [String] { LyricsScoring.badges(lyrics) }
}

/// Finds lyrics for the playing track on every enabled lyric source, ranks
/// them and applies the best one; the 「歌词源」 picker switches manually and
/// the choice is remembered per song.
@MainActor
@Observable
final class LyricsSourceStore {
    static let shared = LyricsSourceStore()

    private(set) var trackID: UUID?
    private(set) var candidates: [LyricsCandidate] = []
    private(set) var selectedID: String?
    private(set) var isSearching = false
    /// `true` when the shown lyrics were picked by the user for this song.
    private(set) var isManual = false

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var apply: ((Lyrics) -> Void)?
    @ObservationIgnored private var currentTrack: Track?
    @ObservationIgnored private var currentAudioURL: URL?
    /// Recently searched tracks, so going back to a song doesn't query again.
    @ObservationIgnored private var memory: [UUID: [LyricsCandidate]] = [:]
    @ObservationIgnored private var memoryOrder: [UUID] = []

    private static let choicesKey = "lyrics.sourceChoice.v1"

    private var manager: PluginManager { PluginManager.shared }

    // MARK: Public

    var selected: LyricsCandidate? { candidates.first { $0.id == selectedID } }

    /// Starts the lookup for `track`. `apply` is called with the lyrics to
    /// show (several times while better candidates arrive).
    func load(for track: Track, audioURL: URL?, apply: @escaping (Lyrics) -> Void) {
        task?.cancel()
        self.apply = apply
        currentTrack = track
        currentAudioURL = audioURL
        trackID = track.id
        candidates = []
        selectedID = nil
        isManual = false

        if let cached = memory[track.id], !cached.isEmpty {
            candidates = cached
            isSearching = false
            chooseAndApply()
            return
        }
        isSearching = true
        task = Task { [weak self] in
            await self?.search(track: track, audioURL: audioURL)
        }
    }

    /// Re-runs the search for the current track (「重新搜索歌词」).
    func refresh() {
        guard let track = currentTrack, let apply else { return }
        memory[track.id] = nil
        load(for: track, audioURL: currentAudioURL, apply: apply)
    }

    /// Drops the remembered candidates and choice of a track (the user
    /// imported new lyrics for it).
    func forget(_ id: UUID) {
        memory[id] = nil
        memoryOrder.removeAll { $0 == id }
        var choices = Self.loadChoices()
        choices[id.uuidString] = nil
        UserDefaults.standard.set(choices, forKey: Self.choicesKey)
    }

    /// Manual choice from the 「歌词源」 picker; remembered for this song.
    func select(_ candidateID: String) {
        guard let candidate = candidates.first(where: { $0.id == candidateID }), let trackID else { return }
        selectedID = candidate.id
        isManual = true
        var choices = Self.loadChoices()
        choices[trackID.uuidString] = candidate.id
        UserDefaults.standard.set(choices, forKey: Self.choicesKey)
        apply?(candidate.lyrics)
    }

    /// Forgets the manual choice and goes back to the best-ranked lyrics.
    func useAutomatic() {
        guard let trackID else { return }
        var choices = Self.loadChoices()
        choices[trackID.uuidString] = nil
        UserDefaults.standard.set(choices, forKey: Self.choicesKey)
        isManual = false
        chooseAndApply(force: true)
    }

    // MARK: Search

    private func search(track: Track, audioURL: URL?) async {
        let duration = track.duration

        // 1. The file's own / imported lyrics.
        if !track.isRemote {
            let imported = FileManager.default.fileExists(atPath: AppPaths.sidecarLyricsURL(for: track.id).path)
            let local = await LyricsService.lyrics(for: track, audioURL: audioURL)
            guard !Task.isCancelled else { return }
            if !local.isEmpty {
                let origin: LyricsOrigin = imported ? .imported : .local
                add(LyricsCandidate(id: "local", providerKey: "local", origin: origin,
                                    sourceName: imported ? "导入的歌词" : "本地歌词", detail: track.fileName,
                                    lyrics: local, score: LyricsScoring.score(local, origin: origin, trackDuration: duration)))
            }
        }

        // 1b. Lyrics saved with a download (works offline).
        if let song = track.remoteSong, let saved = await DownloadManager.shared.savedLyrics(for: song.id) {
            guard !Task.isCancelled else { return }
            add(LyricsCandidate(id: "download", providerKey: "download", origin: .local,
                                sourceName: "已下载的歌词", detail: "\(track.title) – \(track.artist)",
                                lyrics: saved, score: LyricsScoring.score(saved, origin: .local, trackDuration: duration)))
        }

        // 2. Every enabled lyric source (own platform first, others by
        // search), plus LRCLIB as a low-ranked fallback.
        let target = track.remoteSong ?? Self.pseudoSong(for: track)
        let jobs = lyricJobs(for: target)
        await withTaskGroup(of: [LyricsCandidate].self) { group in
            for job in jobs {
                group.addTask { @MainActor in
                    await Self.run(job, target: target, duration: duration)
                }
            }
            group.addTask { @MainActor in
                await Self.lrclib(track: track, duration: duration)
            }
            for await found in group {
                guard !Task.isCancelled else { return }
                for candidate in found { add(candidate) }
            }
        }
        guard !Task.isCancelled, trackID == track.id else { return }
        isSearching = false
        remember(track.id)
        chooseAndApply()
    }

    private struct Job: Sendable {
        let client: PluginSourceClient
        let sourceID: String
        let name: String
        let exact: Bool
    }

    private func lyricJobs(for target: RemoteSong) -> [Job] {
        var jobs: [Job] = []
        for source in manager.platformSources where source.mode != .disabled
            && (source.descriptor?.has("lyrics@1", "getLyrics") ?? false) {
            guard let client = manager.client(for: source.id) else { continue }
            let exact = source.id == target.sourceID
            if !exact && !source.canSearch { continue }
            jobs.append(Job(client: client, sourceID: source.id, name: source.shortName.isEmpty ? source.name : source.shortName, exact: exact))
        }
        // The song's own platform first.
        return jobs.sorted { $0.exact && !$1.exact }
    }

    private static func run(_ job: Job, target: RemoteSong, duration: TimeInterval) async -> [LyricsCandidate] {
        var song: RemoteSong?
        var matchScore = 0.0
        if job.exact {
            song = target
        } else {
            let artist = target.artists.first?.name ?? ""
            let keyword = artist.isEmpty || artist == Track.unknownArtist ? target.title : "\(target.title) \(artist)"
            guard let page = try? await job.client.searchSongs(keyword, limit: 8, offset: 0),
                  let match = SongMatcher.best(for: target, in: page.items) else { return [] }
            song = match
            matchScore = SongMatcher.score(target, match)
        }
        guard let song, !Task.isCancelled else { return [] }
        let detail = "\(song.title) – \(song.artistText)"
        var out: [LyricsCandidate] = []

        async let amll = AMLLDatabase.lyrics(for: song)
        if let value = try? await job.client.getLyrics(song.pluginShape) {
            let lyrics = await Task.detached(priority: .userInitiated) { LyricsDecoder.decode(plugin: value) }.value
            if !lyrics.isEmpty {
                let origin: LyricsOrigin = job.exact ? .ownSource : .crossSource
                out.append(LyricsCandidate(id: "plugin:\(job.sourceID):\(song.songID)", providerKey: "plugin:\(job.sourceID)",
                                           origin: origin, sourceName: job.name, detail: detail, lyrics: lyrics,
                                           score: LyricsScoring.score(lyrics, origin: origin, matchScore: matchScore, trackDuration: duration)))
            }
        }
        if let hit = await amll {
            let key = hit.0
            var lyrics = hit.1
            // AMLL files rarely carry translations; borrow the platform's.
            if let platform = out.first?.lyrics, platform.hasTranslation, !lyrics.hasTranslation {
                lyrics.attach(Self.auxiliary(platform, \.translation), as: .translation)
            }
            if let platform = out.first?.lyrics, platform.hasRomanization, !lyrics.hasRomanization {
                lyrics.attach(Self.auxiliary(platform, \.romanization), as: .romanization)
            }
            let penalty = job.exact ? 0 : max(0, 7.5 - matchScore)
            out.append(LyricsCandidate(id: "amll:\(key)", providerKey: "amll", origin: .amll,
                                       sourceName: "AMLL 词库", detail: detail, lyrics: lyrics,
                                       score: LyricsScoring.score(lyrics, origin: .amll, trackDuration: duration) - penalty))
        }
        return out
    }

    /// LRCLIB (lrclib.net) lookup by title / artist / album / duration.
    private static func lrclib(track: Track, duration: TimeInterval) async -> [LyricsCandidate] {
        guard let record = await LRCLIBClient.find(title: track.title, artist: track.artist,
                                                   album: track.album, duration: duration),
              !Task.isCancelled else { return [] }
        let lyrics = await Task.detached(priority: .userInitiated) { LRCLIB.lyrics(from: record) }.value
        guard !lyrics.isEmpty else { return [] }
        let match = LRCLIB.score(record, title: track.title, artist: track.artist, duration: duration) ?? 0
        return [LyricsCandidate(id: "lrclib:\(record.id)", providerKey: "lrclib", origin: .lrclib, sourceName: "LRCLIB",
                                detail: "\(record.trackName) – \(record.artistName)", lyrics: lyrics,
                                score: LyricsScoring.score(lyrics, origin: .lrclib, trackDuration: duration) + min(match, 8) * 0.5)]
    }

    nonisolated static func auxiliary(_ lyrics: Lyrics, _ path: KeyPath<LyricLine, String?>) -> Lyrics {
        Lyrics(lines: lyrics.lines.compactMap { l in l[keyPath: path].map { LyricLine(id: l.id, time: l.time, text: $0) } },
               metadata: [:], offset: 0, isSynced: lyrics.isSynced)
    }

    /// A search target for a local file.
    static func pseudoSong(for track: Track) -> RemoteSong {
        var json: [String: JSONValue] = ["id": .string("local-" + track.id.uuidString), "title": .string(track.title)]
        if track.artist != Track.unknownArtist {
            let names = track.artist.split(whereSeparator: { "/、,&;".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }
            json["artists"] = .array(names.filter { !$0.isEmpty }.map { .object(["name": .string($0)]) })
        }
        if track.duration > 0 { json["durationMs"] = .number(track.duration * 1000) }
        // The id is never empty, so the failable init always succeeds.
        return RemoteSong(sourceID: "local", json: .object(json))!
    }

    // MARK: Ranking

    private func add(_ candidate: LyricsCandidate) {
        guard currentTrack != nil else { return }
        candidates.removeAll { $0.id == candidate.id }
        candidates.append(candidate)
        candidates.sort { $0.score > $1.score }
        chooseAndApply()
    }

    private func chooseAndApply(force: Bool = false) {
        guard let trackID else { return }
        let choice = Self.loadChoices()[trackID.uuidString]
        var pick: LyricsCandidate?
        if let choice {
            // Exact candidate, else the same provider (the match can change).
            let provider = choice.split(separator: ":").prefix(choice.hasPrefix("plugin:") ? 2 : 1).joined(separator: ":")
            pick = candidates.first { $0.id == choice } ?? candidates.first { $0.providerKey == provider }
            if pick != nil { isManual = true }
        }
        if pick == nil {
            if isManual && !force, let current = selected { pick = current } else { pick = candidates.first }
        }
        guard let pick else {
            if !isSearching { apply?(.empty) }
            return
        }
        if pick.id != selectedID || force {
            selectedID = pick.id
            apply?(pick.lyrics)
        }
    }

    private func remember(_ id: UUID) {
        memory[id] = candidates
        memoryOrder.removeAll { $0 == id }
        memoryOrder.append(id)
        while memoryOrder.count > 30 {
            memory[memoryOrder.removeFirst()] = nil
        }
    }

    private static func loadChoices() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: choicesKey) as? [String: String] ?? [:]
    }

    /// Per-song choices keyed by track id (for sync).
    static var savedChoices: [String: String] {
        get { loadChoices() }
        set { UserDefaults.standard.set(newValue, forKey: choicesKey) }
    }
}

/// AMLL TTML DB (github.com/amll-dev/amll-ttml-db): community word-by-word
/// TTML lyrics stored per platform song id. Read through public CDN mirrors.
enum AMLLDatabase {
    static let mirrors = [
        "https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/",
        "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/",
        "https://fastly.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/",
    ]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var misses: [String: Date] = [:]

    /// Folder and file id for a platform song, when AMLL indexes that platform.
    static func path(for song: RemoteSong) -> (folder: String, id: String)? {
        let id = song.songID
        switch song.sourceID {
        case "netease", "ncm":
            return id.allSatisfy(\.isNumber) && !id.isEmpty ? ("ncm-lyrics", id) : nil
        case "qq", "qqmusic":
            if let sid = song.json["data"]?["qqSongId"]?.stringValue, !sid.isEmpty { return ("qq-lyrics", sid) }
            return id.allSatisfy(\.isNumber) && !id.isEmpty ? ("qq-lyrics", id) : nil
        case "applemusic", "apple":
            return id.allSatisfy(\.isNumber) && !id.isEmpty ? ("am-lyrics", id) : nil
        case "spotify":
            return id.isEmpty ? nil : ("spotify-lyrics", id)
        default:
            return nil
        }
    }

    /// `(key, lyrics)` when the database has this song.
    static func lyrics(for song: RemoteSong) async -> (String, Lyrics)? {
        guard let location = path(for: song) else { return nil }
        let folder = location.folder, id = location.id
        let key = "\(folder):\(id)"
        if isMissed(key) { return nil }
        for mirror in mirrors {
            guard let url = URL(string: mirror + folder + "/" + id + ".ttml") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { continue }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { break }
            guard status == 200, let text = String(data: data, encoding: .utf8), text.contains("<tt") else { continue }
            let lyrics = await Task.detached(priority: .userInitiated) { TTMLParser.parse(text) }.value
            return lyrics.isEmpty ? nil : (key, lyrics)
        }
        markMissed(key)
        return nil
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
