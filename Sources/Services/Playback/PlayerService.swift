import Foundation
import AVFoundation
import Observation
import SwiftUI

/// Playback engine built on `AVQueuePlayer`.
///
/// The logical queue (`queue`, `currentIndex`) is owned here. The underlying
/// `AVQueuePlayer` only ever holds the current item plus the next one
/// (preloaded for gapless transitions), so shuffle/repeat/reordering never
/// fight with AVFoundation's own queue.
@MainActor
@Observable
final class PlayerService {

    // MARK: Observable state

    private(set) var queue: [QueueEntry] = []
    private(set) var currentIndex: Int?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var shuffleEnabled: Bool
    private(set) var repeatMode: RepeatMode
    private(set) var lyrics: Lyrics = .empty
    private(set) var currentLyricIndex: Int?
    /// `true` while an online song's stream is being resolved by its plugin.
    private(set) var isResolving = false
    /// `true` while AutoMix overlaps two songs (player indicator).
    private(set) var isAutoMixing = false
    /// How the current queue was started (AutoMix 「只在歌单/专辑连续播放时启用」).
    private(set) var queueContext: QueueContext = .other
    var errorMessage: String?

    var currentEntry: QueueEntry? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    var currentTrack: Track? { currentEntry?.track }

    /// `idle` / `playing` / `paused` / `waiting` (run log).
    var engineState: String {
        guard currentItem != nil else { return isResolving ? "resolving" : "idle" }
        switch player.timeControlStatus {
        case .playing: return "playing"
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        @unknown default: return "unknown"
        }
    }

    /// One-line state for foreground / background log entries.
    var stateSummary: String {
        "playing=\(isPlaying) engine=\(engineState) resolving=\(isResolving) at=\(Int(currentTime))"
    }

    /// Entries after the current one.
    var upNext: [QueueEntry] {
        guard let currentIndex else { return queue }
        let start = min(currentIndex + 1, queue.count)
        return Array(queue[start...])
    }

    var progress: Double {
        duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
    }

    // MARK: Private state

    @ObservationIgnored private let player = AVQueuePlayer()
    @ObservationIgnored private weak var resolver: TrackURLResolving?
    @ObservationIgnored private let nowPlaying = NowPlayingService()
    @ObservationIgnored private let audioSession = AudioSessionManager()
    @ObservationIgnored private let scopes = SecurityScopeKeeper()

    /// Queue order before shuffling, used to restore it.
    @ObservationIgnored private var originalQueue: [QueueEntry] = []
    @ObservationIgnored private var currentItem: AVPlayerItem?
    @ObservationIgnored private var preloadedItem: AVPlayerItem?
    @ObservationIgnored private var preloadedEntryID: UUID?
    @ObservationIgnored private var itemURLs: [ObjectIdentifier: URL] = [:]
    /// Playable URL of every item (local, cached, decrypted or stream), for AutoMix.
    @ObservationIgnored private var itemPlayableURLs: [ObjectIdentifier: URL] = [:]
    /// The play being listened to now (听歌报告).
    @ObservationIgnored private var listenSession: ListeningSession?
    @ObservationIgnored private var mix = AutoMixState()

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
    /// Resolves plugin songs (online search results) to playable URLs.
    @ObservationIgnored weak var remoteResolver: RemotePlaybackResolving?
    /// Called when a song starts playing (最近播放).
    @ObservationIgnored var onTrackStarted: (@MainActor (Track) -> Void)?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var resumeAfterInterruption = false

    private enum DefaultsKey {
        static let shuffle = "player.shuffle"
        static let repeatMode = "player.repeatMode"
    }

    // MARK: Init

    init(resolver: TrackURLResolving?) {
        self.resolver = resolver
        let defaults = UserDefaults.standard
        shuffleEnabled = defaults.bool(forKey: DefaultsKey.shuffle)
        repeatMode = RepeatMode(rawValue: defaults.string(forKey: DefaultsKey.repeatMode) ?? "") ?? .off

        player.automaticallyWaitsToMinimizeStalling = false
        applyRepeatMode()
        observePlayer()
        configureSystemIntegration()
        restoreSession()
    }

    // MARK: - Last session (queue kept across launches)

    private struct SavedSession: Codable {
        var tracks: [Track]
        var index: Int
        var position: TimeInterval
        var savedAt: Date
    }

    private struct PendingResume {
        let entryID: UUID
        let time: TimeInterval
    }

    @ObservationIgnored private var pendingResume: PendingResume?
    @ObservationIgnored private var lastSessionSave = Date.distantPast

    private static var sessionURL: URL { AppPaths.root.appendingPathComponent("playback-session.json") }

    /// Saves the queue, the current song and the position (called on pause,
    /// song change, every few seconds while playing and when the app goes to the background).
    func saveSession() {
        lastSessionSave = Date()
        guard let index = currentIndex, !queue.isEmpty else {
            try? FileManager.default.removeItem(at: Self.sessionURL)
            return
        }
        let trimmed = PlaybackSessionRules.trim(queue.map(\.track), current: index)
        let session = SavedSession(tracks: trimmed.items, index: trimmed.current, position: currentTime, savedAt: Date())
        let url = Self.sessionURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(session) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Puts the last queue back, paused, so the mini player shows the last song.
    private func restoreSession() {
        guard let data = try? Data(contentsOf: Self.sessionURL),
              let session = try? JSONDecoder().decode(SavedSession.self, from: data),
              !session.tracks.isEmpty else { return }
        let entries = session.tracks.map { QueueEntry(track: $0) }
        let index = min(max(session.index, 0), entries.count - 1)
        session.tracks.filter(\.isRemote).forEach(RemoteArtwork.register)
        queue = entries
        originalQueue = entries
        currentIndex = index
        duration = entries[index].track.duration
        let resume = PlaybackSessionRules.resumePosition(saved: session.position, duration: duration)
        currentTime = resume
        if resume > 0 { pendingResume = PendingResume(entryID: entries[index].id, time: resume) }
        AppLog.shared.add(.info, LogCategory.playback, "恢复上次的播放队列（\(entries.count) 首）")
    }

    /// Seeks a freshly loaded item to the saved position once it can play.
    private func applyPendingResume(_ item: AVPlayerItem, entryID: UUID) {
        guard let resume = pendingResume else { return }
        pendingResume = nil
        guard resume.entryID == entryID else { return }
        currentTime = resume.time
        Task { [weak self] in
            for _ in 0..<100 {
                if item.status == .readyToPlay { break }
                if item.status == .failed { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self, self.currentItem === item, item.status == .readyToPlay else { return }
            self.player.seek(to: CMTime(seconds: resume.time, preferredTimescale: 600),
                             toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        }
    }

    // MARK: - Starting playback

    /// Replaces the queue with `tracks` and starts at `index`.
    /// - Parameter shuffled: overrides the current shuffle setting when non-nil.
    func play(_ tracks: [Track], startAt index: Int = 0, shuffled: Bool? = nil, context: QueueContext = .other) {
        guard !tracks.isEmpty else { return }
        queueContext = context
        let entries = tracks.map { QueueEntry(track: $0) }
        let start = min(max(index, 0), entries.count - 1)
        if let shuffled, shuffled != shuffleEnabled {
            shuffleEnabled = shuffled
            UserDefaults.standard.set(shuffled, forKey: DefaultsKey.shuffle)
        }
        originalQueue = entries
        if shuffleEnabled {
            var rest = entries
            let first = rest.remove(at: start)
            rest.shuffle()
            queue = [first] + rest
            currentIndex = 0
        } else {
            queue = entries
            currentIndex = start
        }
        loadCurrent(autoplay: true)
    }

    /// Shuffles all `tracks` and starts from a random one.
    func shufflePlay(_ tracks: [Track], context: QueueContext = .other) {
        guard !tracks.isEmpty else { return }
        play(tracks, startAt: Int.random(in: 0..<tracks.count), shuffled: true, context: context)
    }

    /// Plays the queue entry with `id`.
    func jump(to id: QueueEntry.ID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        currentIndex = index
        loadCurrent(autoplay: true)
    }

    // MARK: - Transport

    func play() {
        if currentEntry == nil {
            guard !queue.isEmpty else { return }
            currentIndex = 0
        }
        if currentItem == nil {
            if isResolving { return }
            loadCurrent(autoplay: true)
            return
        }
        audioSession.activate()
        player.play()
        isPlaying = true
        resumeTransition()
        publishNowPlaying()
    }

    func pause() {
        player.pause()
        isPlaying = false
        pauseTransition()
        listenSession?.lastTick = nil
        publishNowPlaying()
        saveSession()
    }

    func togglePlayPause() {
        isPlaying ? pause() : play()
    }

    func next() {
        guard let index = currentIndex, !queue.isEmpty else { return }
        if index + 1 < queue.count {
            currentIndex = index + 1
        } else if repeatMode != .off {
            currentIndex = 0
        } else {
            // End of queue: stay on the last track, rewound and paused.
            pause()
            seek(to: 0)
            return
        }
        loadCurrent(autoplay: true)
    }

    func previous() {
        guard let index = currentIndex else { return }
        if currentTime > 3 {
            seek(to: 0)
            return
        }
        if index > 0 {
            currentIndex = index - 1
        } else if repeatMode != .off {
            currentIndex = queue.count - 1
        } else {
            seek(to: 0)
            return
        }
        loadCurrent(autoplay: true)
    }

    func seek(to time: TimeInterval) {
        guard currentItem != nil else { return }
        let target = max(0, duration > 0 ? min(time, duration) : time)
        abortAutoMix(reason: "跳转进度")
        isSeeking = true
        currentTime = target
        updateLyricIndex()
        let cmTime = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.isSeeking = false
                self.publishNowPlaying()
            }
        }
    }

    func stop() {
        abortAutoMix(reason: nil)
        finishListening(completed: false)
        player.pause()
        player.volume = 1
        lyricsTask?.cancel()
        resolveTask?.cancel()
        preloadTask?.cancel()
        isResolving = false
        let items = [currentItem, preloadedItem]
        currentItem = nil
        preloadedItem = nil
        preloadedEntryID = nil
        player.removeAllItems()
        items.forEach(releaseItem)
        isPlaying = false
        currentTime = 0
        duration = 0
        lyrics = .empty
        currentLyricIndex = nil
        nowPlaying.clear()
    }

    // MARK: - Modes

    func toggleShuffle() {
        setShuffle(!shuffleEnabled)
    }

    func setShuffle(_ enabled: Bool) {
        guard enabled != shuffleEnabled else { return }
        shuffleEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: DefaultsKey.shuffle)

        let current = currentEntry
        if enabled {
            originalQueue = queue
            var rest = queue.filter { $0.id != current?.id }
            rest.shuffle()
            if let current {
                queue = [current] + rest
                currentIndex = 0
            } else {
                queue = rest
            }
        } else {
            let liveIDs = Set(queue.map(\.id))
            var restored = originalQueue.filter { liveIDs.contains($0.id) }
            let restoredIDs = Set(restored.map(\.id))
            restored.append(contentsOf: queue.filter { !restoredIDs.contains($0.id) })
            queue = restored
            if let current {
                currentIndex = queue.firstIndex { $0.id == current.id }
            }
        }
        preloadNext()
        publishNowPlaying()
    }

    func cycleRepeatMode() {
        setRepeatMode(repeatMode.next)
    }

    func setRepeatMode(_ mode: RepeatMode) {
        repeatMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.repeatMode)
        applyRepeatMode()
        preloadNext()
        publishNowPlaying()
    }

    // MARK: - Queue management

    /// Inserts `tracks` right after the current entry.
    func playNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        guard currentEntry != nil else {
            play(tracks)
            return
        }
        let entries = tracks.map { QueueEntry(track: $0) }
        let insertAt = (currentIndex ?? -1) + 1
        queue.insert(contentsOf: entries, at: insertAt)
        if shuffleEnabled, let current = currentEntry,
           let originalIndex = originalQueue.firstIndex(where: { $0.id == current.id }) {
            originalQueue.insert(contentsOf: entries, at: originalIndex + 1)
        }
        preloadNext()
    }

    /// Appends `tracks` to the end of the queue.
    func addToQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let entries = tracks.map { QueueEntry(track: $0) }
        let wasEmpty = currentEntry == nil
        queue.append(contentsOf: entries)
        if shuffleEnabled {
            originalQueue.append(contentsOf: entries)
        }
        if wasEmpty {
            currentIndex = queue.count - entries.count
            loadCurrent(autoplay: false)
        } else {
            preloadNext()
        }
    }

    /// Reorders entries of `upNext` (offsets are relative to `upNext`).
    func moveUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        let base = (currentIndex ?? -1) + 1
        let shiftedSource = IndexSet(source.map { $0 + base })
        queue.move(fromOffsets: shiftedSource, toOffset: destination + base)
        preloadNext()
    }

    /// Removes entries of `upNext` (offsets are relative to `upNext`).
    func removeUpNext(atOffsets offsets: IndexSet) {
        let base = (currentIndex ?? -1) + 1
        let ids = Set(offsets.compactMap { queue.indices.contains($0 + base) ? queue[$0 + base].id : nil })
        queue.removeAll { ids.contains($0.id) }
        originalQueue.removeAll { ids.contains($0.id) }
        preloadNext()
    }

    func clearUpNext() {
        guard let currentIndex else {
            queue.removeAll()
            originalQueue.removeAll()
            return
        }
        let removed = Set(queue[(currentIndex + 1)...].map(\.id))
        queue.removeAll { removed.contains($0.id) }
        originalQueue.removeAll { removed.contains($0.id) }
        preloadNext()
    }

    /// Drops tracks that were deleted from the library.
    func handleRemovedTracks(_ ids: Set<UUID>) {
        let currentWasRemoved = currentTrack.map { ids.contains($0.id) } ?? false
        let currentID = currentEntry?.id
        let oldIndex = currentIndex ?? 0
        queue.removeAll { ids.contains($0.track.id) }
        originalQueue.removeAll { ids.contains($0.track.id) }

        if currentWasRemoved {
            if queue.isEmpty {
                currentIndex = nil
                stop()
            } else {
                currentIndex = min(oldIndex, queue.count - 1)
                loadCurrent(autoplay: false)
            }
        } else {
            currentIndex = currentID.flatMap { id in queue.firstIndex { $0.id == id } }
            preloadNext()
        }
    }

    /// Re-reads lyrics for the current track (e.g. after the user attached an .lrc).
    func reloadLyrics() {
        guard let track = currentTrack else { return }
        LyricsSourceStore.shared.forget(track.id)
        loadLyrics(for: track)
    }

    // MARK: - Item management

    private func loadCurrent(autoplay: Bool) {
        abortAutoMix(reason: nil)
        finishListening(completed: false)
        player.volume = 1
        lyricsTask?.cancel()
        resolveTask?.cancel()
        preloadTask?.cancel()
        isResolving = false
        let oldItems = [currentItem, preloadedItem]
        currentItem = nil
        preloadedItem = nil
        preloadedEntryID = nil
        player.removeAllItems()
        oldItems.forEach(releaseItem)

        guard let entry = currentEntry else {
            stop()
            return
        }
        currentTime = 0
        duration = entry.track.duration
        beginListening(entry.track)
        if autoplay { onTrackStarted?(entry.track) }

        if entry.track.isRemote {
            startRemoteLoad(entry, autoplay: autoplay)
            return
        }

        guard let item = makeItem(for: entry.track) else {
            isPlaying = false
            errorMessage = "无法播放“\(entry.track.title)”。文件可能已被移动、删除，或需要重新导入。"
            AppLog.shared.add(.error, LogCategory.playback, "本地文件无法打开：“\(entry.track.title)”")
            lyrics = .empty
            currentLyricIndex = nil
            publishNowPlaying()
            return
        }
        currentItem = item
        player.insert(item, after: nil)
        applyPendingResume(item, entryID: entry.id)
        preloadNext()
        loadLyrics(for: entry.track)
        saveSession()

        if autoplay {
            audioSession.activate()
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        publishNowPlaying()
    }

    /// Resolves an online song through its plugin, then starts it.
    private func startRemoteLoad(_ entry: QueueEntry, autoplay: Bool) {
        isResolving = true
        lyrics = .empty
        currentLyricIndex = nil
        loadLyrics(for: entry.track)
        publishNowPlaying()
        let entryID = entry.id
        let track = entry.track
        resolveTask = Task { [weak self] in
            guard let self else { return }
            guard let resolver = self.remoteResolver else {
                self.isResolving = false
                self.errorMessage = "插件系统尚未就绪，无法播放在线歌曲。"
                return
            }
            let started = Date()
            do {
                let url = try await resolver.playableURL(for: track)
                guard !Task.isCancelled, self.currentEntry?.id == entryID, self.currentItem == nil else { return }
                self.isResolving = false
                let kind = url.isFileURL ? "本地文件" : (url.host ?? "网络")
                AppLog.shared.add(.info, LogCategory.playback,
                                  String(format: "音源就绪 “%@”（%@，%.1fs）", track.title, kind, Date().timeIntervalSince(started)))
                let item = AVPlayerItem(asset: AVURLAsset(url: url))
                self.itemPlayableURLs[ObjectIdentifier(item)] = url
                self.currentItem = item
                self.player.insert(item, after: nil)
                self.applyPendingResume(item, entryID: entryID)
                self.preloadNext()
                self.saveSession()
                if autoplay {
                    self.audioSession.activate()
                    self.player.play()
                    self.isPlaying = true
                    resolver.trackDidStart(track)
                } else {
                    self.player.pause()
                    self.isPlaying = false
                }
                self.publishNowPlaying()
            } catch {
                guard !Task.isCancelled, self.currentEntry?.id == entryID else { return }
                self.isResolving = false
                self.isPlaying = false
                self.errorMessage = "无法播放“\(track.title)”：\(error.localizedDescription)"
                AppLog.shared.add(.error, LogCategory.playback, "无法播放“\(track.title)”（\(track.sourceID)）：\(error.localizedDescription)")
                self.publishNowPlaying()
            }
        }
    }

    /// Resolves the next online song ahead of time and queues it for a gapless start.
    private func preloadRemote(_ entry: QueueEntry, after current: AVPlayerItem) {
        guard let resolver = remoteResolver else { return }
        let entryID = entry.id
        let track = entry.track
        preloadTask = Task { [weak self] in
            let resolved: URL
            do {
                resolved = try await resolver.playableURL(for: track)
            } catch {
                if !Task.isCancelled {
                    AppLog.shared.add(.warn, LogCategory.playback, "预加载下一首失败 “\(track.title)”：\(error.localizedDescription)")
                    self?.preloadTask = nil
                }
                return
            }
            guard !Task.isCancelled, let self else { return }
            let url = resolved
            guard self.currentItem === current, self.preloadedItem == nil, let index = self.currentIndex,
                  let next = self.naturalNextIndex(after: index), self.queue[next].id == entryID else { return }
            let item = AVPlayerItem(asset: AVURLAsset(url: url))
            if self.player.canInsert(item, after: current) {
                self.itemPlayableURLs[ObjectIdentifier(item)] = url
                self.player.insert(item, after: current)
                self.preloadedItem = item
                self.preloadedEntryID = entryID
                self.requestAutoMixAnalyses()
            }
        }
    }

    private func makeItem(for track: Track) -> AVPlayerItem? {
        guard !track.isRemote else { return nil }
        guard let url = resolver?.resolveURL(for: track) else { return nil }
        scopes.retain(url)
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        itemURLs[ObjectIdentifier(item)] = url
        itemPlayableURLs[ObjectIdentifier(item)] = url
        return item
    }

    private func releaseItem(_ item: AVPlayerItem?) {
        if let item { itemPlayableURLs[ObjectIdentifier(item)] = nil }
        guard let item, let url = itemURLs.removeValue(forKey: ObjectIdentifier(item)) else { return }
        scopes.release(url)
    }

    /// Index that follows `index` when playback finishes naturally.
    private func naturalNextIndex(after index: Int) -> Int? {
        if index + 1 < queue.count { return index + 1 }
        if repeatMode == .all, !queue.isEmpty { return 0 }
        return nil
    }

    /// Keeps exactly one upcoming item in the `AVQueuePlayer` for gapless playback.
    private func preloadNext() {
        preloadTask?.cancel()
        cancelAutoMixArm()
        if let preloadedItem {
            player.remove(preloadedItem)
            releaseItem(preloadedItem)
        }
        preloadedItem = nil
        preloadedEntryID = nil

        guard repeatMode != .one,
              let currentItem,
              let index = currentIndex,
              let nextIndex = naturalNextIndex(after: index) else { return }

        let entry = queue[nextIndex]
        if entry.track.isRemote {
            preloadRemote(entry, after: currentItem)
            return
        }
        guard let item = makeItem(for: entry.track) else { return }
        if player.canInsert(item, after: currentItem) {
            player.insert(item, after: currentItem)
            preloadedItem = item
            preloadedEntryID = entry.id
            requestAutoMixAnalyses()
        } else {
            releaseItem(item)
        }
    }

    private func applyRepeatMode() {
        // With `.none` the player stays on the item at its end, and
        // `handleItemDidEnd` rewinds it for repeat-one.
        player.actionAtItemEnd = repeatMode == .one ? .none : .advance
        updateAutoAdvance()
    }

    // MARK: - Observation

    private func observePlayer() {
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                self?.handleTick(time)
            }
        }

        observations.append(player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.handleCurrentItemChange() }
        })

        observations.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in self?.handleTimeControlStatus(status) }
        })

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let endedItem = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                self?.handleItemDidEnd(endedItem)
            }
        }
    }

    private func handleTick(_ time: CMTime) {
        guard !isSeeking, currentItem != nil else { return }
        let seconds = CMTimeGetSeconds(time)
        if seconds.isFinite { currentTime = max(0, seconds) }
        if let itemDuration = player.currentItem?.duration {
            let d = CMTimeGetSeconds(itemDuration)
            if d.isFinite, d > 0, abs(d - duration) > 0.5 {
                duration = d
                publishNowPlaying()
            }
        }
        updateLyricIndex()
        tickListening()
        if isPlaying, Date().timeIntervalSince(lastSessionSave) > 15 { saveSession() }
        autoMixTick()
    }

    private func handleCurrentItemChange() {
        let item = player.currentItem
        if item === currentItem { return }

        if let item, item === preloadedItem {
            // Natural advance to the preloaded item (or an AutoMix hand-off).
            finishListening(completed: true)
            releaseItem(currentItem)
            currentItem = item
            preloadedItem = nil
            if let id = preloadedEntryID, let index = queue.firstIndex(where: { $0.id == id }) {
                currentIndex = index
            }
            preloadedEntryID = nil
            currentTime = mix.active != nil ? (mix.active?.plan.incomingStart ?? 0) : 0
            duration = currentTrack?.duration ?? 0
            if let track = currentTrack {
                beginListening(track)
                onTrackStarted?(track)
                loadLyrics(for: track)
                if track.isRemote { remoteResolver?.trackDidStart(track) }
            }
            preloadNext()
            publishNowPlaying()
        } else if item == nil, currentItem != nil {
            // The queue ran out (repeat off): stay on the last track, rewound.
            loadCurrent(autoplay: false)
        }
    }

    private func handleTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        // Reflect pauses initiated by the system (e.g. errors, route changes).
        if status == .paused, isPlaying, currentItem != nil, player.rate == 0 {
            if repeatMode == .one { return } // rewinding in handleItemDidEnd
            if player.currentItem?.status == .failed {
                isPlaying = false
                errorMessage = "播放失败：\(player.currentItem?.error?.localizedDescription ?? "未知错误")"
                AppLog.shared.add(.error, LogCategory.playback, "播放器错误：\(player.currentItem?.error?.localizedDescription ?? "未知错误")（\(currentTrack?.title ?? "")）")
                publishNowPlaying()
            }
        }
    }

    private func handleItemDidEnd(_ item: AVPlayerItem?) {
        guard let item, item === currentItem else { return }
        if repeatMode == .one {
            if let track = currentTrack {
                finishListening(completed: true)
                beginListening(track)
            }
            player.seek(to: .zero) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isPlaying else { return }
                    self.player.play()
                }
            }
            currentTime = 0
            updateLyricIndex()
            publishNowPlaying()
            return
        }
        // AutoMix holds the queue: advance ourselves.
        if autoMixHandleNaturalEnd() { return }
        // An online song that was not resolved in time: advance and resolve now.
        if preloadedItem == nil, let index = currentIndex, let next = naturalNextIndex(after: index),
           queue[next].track.isRemote {
            currentIndex = next
            loadCurrent(autoplay: true)
            return
        }
        if player.actionAtItemEnd == .pause {
            // AutoMix paused at the end with nothing queued: behave like the end of the queue.
            if let index = currentIndex, let next = naturalNextIndex(after: index) {
                currentIndex = next
                loadCurrent(autoplay: true)
            } else {
                loadCurrent(autoplay: false)
            }
            return
        }
        // Other modes: AVQueuePlayer advances to `preloadedItem` (or empties),
        // which `handleCurrentItemChange` picks up.
    }

    // MARK: - Lyrics

    private func loadLyrics(for track: Track) {
        lyricsTask?.cancel()
        lyrics = .empty
        currentLyricIndex = nil
        let audioURL = currentItem.flatMap { itemURLs[ObjectIdentifier($0)] }
        // Every enabled lyric source is queried and ranked; the best one (or
        // the user's 「歌词源」 choice for this song) is applied as it arrives.
        LyricsSourceStore.shared.load(for: track, audioURL: audioURL) { [weak self] loaded in
            guard let self, self.currentTrack?.id == track.id else { return }
            self.lyrics = loaded
            self.updateLyricIndex()
        }
    }

    /// Precise playback position for word-by-word lyrics (read straight from
    /// the player between the periodic time updates).
    func playbackTime() -> TimeInterval {
        guard currentItem != nil, !isSeeking else { return currentTime }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : currentTime
    }

    private func updateLyricIndex() {
        let index = lyrics.lineIndex(at: currentTime)
        if index != currentLyricIndex {
            currentLyricIndex = index
        }
    }

    // MARK: - System integration

    private func configureSystemIntegration() {
        audioSession.configure()
        audioSession.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            AppLog.shared.add(.info, LogCategory.playback, "音频被其他应用或来电打断 \(self.stateSummary)")
            self.resumeAfterInterruption = self.isPlaying
            self.pause()
        }
        audioSession.onInterruptionEnded = { [weak self] shouldResume in
            guard let self else { return }
            if shouldResume && self.resumeAfterInterruption {
                self.play()
            }
            self.resumeAfterInterruption = false
        }
        audioSession.onOutputDeviceLost = { [weak self] in
            self?.pause()
        }

        nowPlaying.registerCommands(.init(
            play: { [weak self] in self?.play() },
            pause: { [weak self] in self?.pause() },
            togglePlayPause: { [weak self] in self?.togglePlayPause() },
            next: { [weak self] in self?.next() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] time in self?.seek(to: time) },
            setRepeatMode: { [weak self] mode in self?.setRepeatMode(mode) },
            setShuffle: { [weak self] enabled in self?.setShuffle(enabled) }
        ))
    }

    private func publishNowPlaying() {
        nowPlaying.update(
            track: currentTrack,
            elapsed: currentTime,
            duration: duration,
            isPlaying: isPlaying,
            repeatMode: repeatMode,
            shuffle: shuffleEnabled
        )
    }
}

// MARK: - AutoMix

/// AutoMix bookkeeping for the current song.
struct AutoMixState {
    struct Active {
        var plan: TransitionPlan
        var tail: OutgoingTail
        var mode: AutoMixMode
        /// Wall clock of the ramp (reset when the incoming song really starts / resumes).
        var resumedAt: Date
        var firedAt: Date
        var elapsedBefore: Double = 0
        var paused = false
        var tailStopped = false
        /// `true` once the incoming song is actually playing (ramp clock running).
        var audible = false
        /// Incoming start position still to apply with `player.seek` after the hand-off.
        var pendingIncomingSeek: Double?
        var timer: Timer?
        var outgoingTitle: String
        var incomingTitle: String
    }

    /// Item the plan / analyses belong to.
    var plannedItem: ObjectIdentifier?
    var plan: TransitionPlan?
    /// How many of the two analyses the plan used (re-planned when more arrive).
    var planQuality = -1
    var armed = false
    var mode: AutoMixMode = .crossfade
    var preparedTail: OutgoingTail?
    var preSeekedItem: AVPlayerItem?
    /// Fire attempts deferred because the stream tail was still buffering.
    var tailWaitStarted: Date?
    var skippedItem: ObjectIdentifier?
    var analysisRequested: Set<String> = []
    var lateRequestItem: ObjectIdentifier?
    var preloadRetryItem: ObjectIdentifier?
    /// One log line per reason per song.
    var logItem: ObjectIdentifier?
    var logged: Set<String> = []
    var lastTickTime: Double?
    var active: Active?
}

extension PlayerService {
    private var autoMixSettings: AutoMixSettings { AutoMixPreferences.shared.settings }

    /// Logs `message` once per song for `key` (avoids flooding at 10 Hz).
    private func mixLogOnce(_ key: String, _ message: String, level: LogEntry.Level = .info) {
        let item = currentItem.map { ObjectIdentifier($0) }
        if mix.logItem != item {
            mix.logItem = item
            mix.logged = []
        }
        guard !mix.logged.contains(key) else { return }
        mix.logged.insert(key)
        AppLog.shared.add(level, LogCategory.playback, message)
    }

    private func mixLog(_ message: String, level: LogEntry.Level = .info) {
        AppLog.shared.add(level, LogCategory.playback, message)
    }

    /// Local playable file of the current song (local, downloaded, decrypted or cached stream).
    private func outgoingFileURL() -> URL? {
        guard let item = currentItem else { return nil }
        if let url = itemPlayableURLs[ObjectIdentifier(item)], url.isFileURL { return url }
        if let song = currentTrack?.remoteSong, AudioCache.shared.contains(song.id) {
            return AudioCache.shared.lookup(song.id)
        }
        return nil
    }

    private var preloadedEntry: QueueEntry? {
        guard let id = preloadedEntryID else { return nil }
        return queue.first { $0.id == id }
    }

    /// Best known length of the current song (item, else metadata / plugin).
    var autoMixDuration: Double? {
        let item = player.currentItem.map { CMTimeGetSeconds($0.duration) }
        return AutoMixTiming.resolvedDuration(item: item, metadata: duration > 0 ? duration : currentTrack?.duration)
    }

    private func autoMixGateInput(duration: Double?) -> AutoMixGateInput {
        let settings = autoMixSettings
        return AutoMixGateInput(enabled: settings.enabled, onlyInCollections: settings.onlyInCollections,
                                isCollection: queueContext == .collection, repeatOne: repeatMode == .one,
                                hasNextInQueue: currentIndex.flatMap { naturalNextIndex(after: $0) } != nil,
                                duration: duration)
    }

    /// With AutoMix on (and allowed for this queue) the queue player pauses at the
    /// end of a song instead of advancing by itself, so the switch is ours.
    func updateAutoAdvance() {
        let want: AVPlayer.ActionAtItemEnd
        if repeatMode == .one {
            want = .none
        } else if AutoMixGate.blockReason(autoMixGateInput(duration: autoMixDuration ?? 60)) == nil {
            want = .pause
        } else {
            want = .advance
        }
        if player.actionAtItemEnd != want { player.actionAtItemEnd = want }
    }

    /// Starts background analysis of the current and the next song when their files are local.
    func requestAutoMixAnalyses() {
        guard autoMixSettings.enabled else { return }
        let store = AutoMixAnalysisStore.shared
        if let track = currentTrack, let url = outgoingFileURL() {
            let key = AutoMixAnalysisStore.key(for: track)
            if !mix.analysisRequested.contains(key) || store.cached(key) == nil {
                mix.analysisRequested.insert(key)
                store.analyze(key: key, url: url, title: track.title)
            }
        }
        if let next = preloadedItem, let entry = preloadedEntry,
           let url = itemPlayableURLs[ObjectIdentifier(next)], url.isFileURL {
            let key = AutoMixAnalysisStore.key(for: entry.track)
            if !mix.analysisRequested.contains(key) {
                mix.analysisRequested.insert(key)
                store.analyze(key: key, url: url, title: entry.track.title)
            }
        }
    }

    /// Runs on every periodic time tick (0.1 s): plans, arms and fires the transition.
    func autoMixTick() {
        updateAutoAdvance()
        guard mix.active == nil, isPlaying, !isSeeking, let item = currentItem, let track = currentTrack else { return }
        let id = ObjectIdentifier(item)
        let now = playbackTime()
        // A jump backwards (re-buffer, external seek) re-plans an armed transition.
        if let last = mix.lastTickTime, now < last - 2, mix.armed {
            mixLog(String(format: "automix: re-planning after time jump %.1fs → %.1fs", last, now))
            cancelAutoMixArm()
            mix.skippedItem = nil
        }
        mix.lastTickTime = now

        let total = autoMixDuration
        let remaining = (total ?? .infinity) - now
        if let reason = AutoMixGate.blockReason(autoMixGateInput(duration: total)) {
            if autoMixSettings.enabled, remaining < AutoMixTiming.planWindow {
                mixLogOnce("gate:" + reason, "automix: skipped because \(reason) “\(track.title)”")
            }
            return
        }
        guard let total else { return }
        if mix.skippedItem == id { return }
        guard remaining < AutoMixTiming.planWindow else { return }

        if mix.plannedItem != id && mix.lateRequestItem != id && remaining < 40 {
            // Streams may have finished caching by now.
            mix.lateRequestItem = id
            requestAutoMixAnalyses()
        }

        // The next song must be in the queue player (online songs are resolved ahead).
        guard let next = preloadedItem, let nextEntry = preloadedEntry else {
            if preloadTask == nil || preloadTask?.isCancelled == true || remaining < 30, mix.preloadRetryItem != id {
                mix.preloadRetryItem = id
                mixLog("automix: next song not ready yet, retrying preload “\(track.title)”")
                preloadNext()
            } else {
                mixLogOnce("wait-next", "automix: waiting for the next song to resolve “\(track.title)”")
            }
            return
        }
        if next.status == .failed {
            mixLogOnce("next-failed", "automix: skipped because next item failed to load: \(next.error?.localizedDescription ?? "unknown")", level: .warn)
            mix.skippedItem = id
            return
        }

        // Plan (and re-plan while analyses arrive, until armed).
        let store = AutoMixAnalysisStore.shared
        if !mix.armed {
            let outA = store.cached(AutoMixAnalysisStore.key(for: track))
            let inA = store.cached(AutoMixAnalysisStore.key(for: nextEntry.track))
            let quality = (outA != nil ? 1 : 0) + (inA != nil ? 1 : 0)
            if mix.plannedItem != id || quality > mix.planQuality {
                let nextLength = AutoMixTiming.resolvedDuration(item: CMTimeGetSeconds(next.duration),
                                                                metadata: nextEntry.track.duration)
                mix.plan = TransitionPlanner.plan(outgoingDuration: total, outgoing: outA, incoming: inA,
                                                  incomingDuration: nextLength, settings: autoMixSettings,
                                                  canStretch: outgoingFileURL() != nil)
                mix.plannedItem = id
                mix.planQuality = quality
                if mix.plan == nil {
                    mixLogOnce("noplan", String(format: "automix: skipped because no transition fits (duration %.1fs)", total))
                    mix.skippedItem = id
                    return
                }
            }
        }
        guard mix.plannedItem == id, let plan = mix.plan else { return }

        switch AutoMixTiming.decide(currentTime: now, triggerAt: plan.outgoingStart, planned: plan.duration,
                                    duration: total, armed: mix.armed) {
        case .wait:
            return
        case .arm:
            armAutoMix(plan, next: next, itemID: id, total: total)
        case .fire(let overlap):
            fireAutoMix(overlap: overlap, position: now, total: total)
        case .missed:
            cancelAutoMixArm()
            mix.skippedItem = id
            mixLog(String(format: "automix: skipped because too close to the end (at %.1fs of %.1fs) “%@”", now, total, track.title))
        }
    }

    private func armAutoMix(_ plan: TransitionPlan, next: AVPlayerItem, itemID: ObjectIdentifier, total: Double) {
        mix.armed = true
        var plan = plan
        let tail: OutgoingTail
        let mode: AutoMixMode
        var why: String
        if let file = outgoingFileURL(), let engineTail = EngineTail(url: file, maxSeconds: plan.duration * 1.1 + 4) {
            tail = engineTail
            mode = .full
            why = "local file"
        } else if let item = currentItem, let url = itemPlayableURLs[ObjectIdentifier(item)] {
            tail = PlayerTail(url: url, preparedAt: plan.outgoingStart)
            mode = .crossfade
            why = url.isFileURL ? "file, audio engine unavailable" : "streaming, not cached"
            plan.outgoingRate = 1
            plan.rateRamp = 0
            plan.filterSweep = false
            if plan.beatAligned {
                plan.beatAligned = false
                plan.incomingStart = autoMixSettings.skipSilence ? max(0, plan.incomingStart) : 0
            }
        } else {
            mix.skippedItem = itemID
            mixLog("automix: skipped because the current song has no playable URL for the outgoing tail", level: .warn)
            return
        }
        if !plan.reason.isEmpty { why += ", " + plan.reason }
        mix.plan = plan
        mix.mode = mode
        mix.preparedTail = tail
        mix.tailWaitStarted = nil
        // AVPlayerItem.seek throws before readyToPlay; otherwise the seek happens after the hand-off.
        if plan.incomingStart > 0.02, next.status == .readyToPlay {
            next.seek(to: CMTime(seconds: plan.incomingStart, preferredTimescale: 44_100),
                      toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            mix.preSeekedItem = next
        }
        mixLog(String(format: "automix: armed at %.1fs (mode=%@, %@; overlap %.1fs, song %.1fs, next item %@) “%@”",
                      plan.outgoingStart, mode.rawValue, why, plan.duration, total,
                      next.status == .readyToPlay ? "ready" : "loading", currentTrack?.title ?? ""))
    }

    private func fireAutoMix(overlap: Double, position pos: Double, total: Double) {
        guard mix.active == nil, var plan = mix.plan, let tail = mix.preparedTail,
              let outgoing = currentItem, ObjectIdentifier(outgoing) == mix.plannedItem,
              preloadedItem != nil, let nextEntry = preloadedEntry else { return }
        // Stream tail still buffering: keep the song on the main player a bit longer.
        if !tail.isReady {
            if let pt = tail as? PlayerTail, pt.failed {
                mixLog("automix: skipped because the stream tail failed to load", level: .warn)
                cancelAutoMixArm()
                mix.skippedItem = ObjectIdentifier(outgoing)
                return
            }
            if mix.tailWaitStarted == nil {
                mix.tailWaitStarted = Date()
                mixLog("automix: waiting for the outgoing stream to buffer")
            }
            return // next tick tries again; `decide` reports .missed when too late
        }
        if overlap < plan.duration - 0.05 {
            plan.duration = overlap
            plan.reason += plan.reason.isEmpty ? "late start" : ", late start"
        }
        guard tail.start(at: pos) else {
            mixLog("automix: skipped because the outgoing tail could not start", level: .warn)
            cancelAutoMixArm()
            mix.skippedItem = ObjectIdentifier(outgoing)
            return
        }
        let outgoingTitle = currentTrack?.title ?? ""
        finishListening(completed: true)
        tail.apply(gain: Crossfade.outgoingGain(0, trimDB: plan.outgoingTrimDB), rate: 1,
                   cutoff: plan.filterSweep ? Crossfade.sweepCutoff(0) : nil)
        player.volume = 0
        let preSeeked = mix.preSeekedItem != nil
        mix.preparedTail = nil
        mix.preSeekedItem = nil
        mix.active = AutoMixState.Active(plan: plan, tail: tail, mode: mix.mode, resumedAt: Date(), firedAt: Date(),
                                         pendingIncomingSeek: (!preSeeked && plan.incomingStart > 0.02) ? plan.incomingStart : nil,
                                         outgoingTitle: outgoingTitle, incomingTitle: nextEntry.track.title)
        isAutoMixing = true
        player.advanceToNextItem()
        if let seekTo = mix.active?.pendingIncomingSeek {
            player.seek(to: CMTime(seconds: seekTo, preferredTimescale: 44_100), toleranceBefore: .zero, toleranceAfter: .zero)
            mix.active?.pendingIncomingSeek = nil
        }
        player.play()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoMixRampTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        mix.active?.timer = timer
        var details = String(format: "%.1fs, out %.1fs/%.1fs → in %.1fs", plan.duration, pos, total, plan.incomingStart)
        if plan.outgoingTrimDB != 0 || plan.incomingTrimDB != 0 {
            details += String(format: ", gain %.1f/%.1f dB", plan.outgoingTrimDB, plan.incomingTrimDB)
        }
        if plan.beatAligned { details += String(format: ", beat-aligned ×%.3f", plan.outgoingRate) }
        if plan.filterSweep { details += ", filter sweep" }
        if !plan.reason.isEmpty { details += ", " + plan.reason }
        mixLog("automix: fired (mode=\(mix.active?.mode.rawValue ?? "?")) “\(outgoingTitle)” → “\(nextEntry.track.title)”: \(details)")
    }

    private func autoMixRampTick() {
        guard var active = mix.active else { return }
        guard !active.paused else { return }
        let plan = active.plan
        if !active.audible {
            // Ramp clock starts once the incoming song is really playing.
            let waited = Date().timeIntervalSince(active.firedAt)
            if player.timeControlStatus == .playing || waited > 4 {
                active.audible = true
                active.resumedAt = Date()
                active.elapsedBefore = 0
                mix.active = active
                mixLog(String(format: "automix: started (mode=%@, incoming %@ after %.2fs, overlap %.1fs)",
                              active.mode.rawValue, player.timeControlStatus == .playing ? "playing" : "still buffering",
                              waited, plan.duration))
            } else {
                active.tail.apply(gain: Crossfade.outgoingGain(0, trimDB: plan.outgoingTrimDB), rate: 1,
                                  cutoff: plan.filterSweep ? Crossfade.sweepCutoff(0) : nil)
                player.volume = 0
                return
            }
        }
        let elapsed = active.elapsedBefore + Date().timeIntervalSince(active.resumedAt)
        let x = elapsed / plan.duration
        let recovery: Double = plan.incomingTrimDB < -0.1 ? 3 : 0
        if x < 1 {
            active.tail.apply(gain: Crossfade.outgoingGain(x, trimDB: plan.outgoingTrimDB),
                              rate: Crossfade.rate(elapsed: elapsed, ramp: plan.rateRamp, target: plan.outgoingRate),
                              cutoff: plan.filterSweep ? Crossfade.sweepCutoff(x) : nil)
            player.volume = Float(Crossfade.incomingGain(x, trimDB: plan.incomingTrimDB))
        } else if elapsed < plan.duration + recovery {
            if !active.tailStopped {
                active.tail.stop()
                active.tailStopped = true
                isAutoMixing = false
                mix.active = active
            }
            player.volume = Float(Crossfade.recoveryGain((elapsed - plan.duration) / max(recovery, 0.01), fromDB: plan.incomingTrimDB))
        } else {
            mixLog(String(format: "automix: finished “%@” → “%@” (%.1fs)", active.outgoingTitle, active.incomingTitle,
                          Date().timeIntervalSince(active.firedAt)))
            endAutoMix()
        }
    }

    private func endAutoMix() {
        guard let active = mix.active else { return }
        active.timer?.invalidate()
        if !active.tailStopped { active.tail.stop() }
        mix.active = nil
        player.volume = 1
        isAutoMixing = false
    }

    private func pauseTransition() {
        guard var active = mix.active, !active.paused else { return }
        if active.audible { active.elapsedBefore += Date().timeIntervalSince(active.resumedAt) }
        active.paused = true
        if !active.tailStopped { active.tail.pause() }
        mix.active = active
    }

    private func resumeTransition() {
        guard var active = mix.active, active.paused else { return }
        active.paused = false
        active.resumedAt = Date()
        if !active.tailStopped { active.tail.resume() }
        mix.active = active
    }

    /// Drops the armed (not yet started) transition of the current song.
    private func cancelAutoMixArm() {
        mix.preparedTail?.stop()
        mix.preparedTail = nil
        if let item = mix.preSeekedItem, item === preloadedItem, item.status == .readyToPlay {
            item.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        }
        mix.preSeekedItem = nil
        mix.tailWaitStarted = nil
        mix.armed = false
        mix.plan = nil
        mix.plannedItem = nil
        mix.planQuality = -1
    }

    /// Stops any transition at once (skip, seek, new queue, stop).
    func abortAutoMix(reason: String?) {
        let wasActive = mix.active != nil
        let wasArmed = mix.armed
        endAutoMix()
        cancelAutoMixArm()
        mix.skippedItem = nil
        mix.lastTickTime = nil
        if let reason, wasActive || wasArmed {
            mixLog("automix: \(wasActive ? "transition interrupted" : "armed transition cancelled") (\(reason))")
        }
    }

    /// The song ended by itself while AutoMix holds the queue (actionAtItemEnd = .pause).
    /// Returns `true` when it handled the advance.
    func autoMixHandleNaturalEnd() -> Bool {
        guard player.actionAtItemEnd == .pause else { return false }
        if mix.active == nil {
            let at = String(format: "%.1fs", playbackTime())
            mixLog("automix: skipped because the song ended before the transition started (at \(at), armed=\(mix.armed), next=\(preloadedItem == nil ? "none" : "queued")) “\(currentTrack?.title ?? "")”")
        }
        cancelAutoMixArm()
        if preloadedItem != nil {
            player.advanceToNextItem()
            if isPlaying { player.play() }
            return true
        }
        return false
    }

    /// 设置 → AutoMix → 试听过渡: jumps to ~15 s before the end of the current song.
    /// Returns a message for the user.
    func previewAutoMixTransition() -> String {
        guard autoMixSettings.enabled else { return "请先开启 AutoMix" }
        guard currentItem != nil, let total = autoMixDuration else { return "当前没有正在播放的歌曲" }
        if let reason = AutoMixGate.blockReason(autoMixGateInput(duration: total)) {
            mixLog("automix: preview requested but skipped because \(reason)")
            if !autoMixGateInput(duration: total).hasNextInQueue { return "播放队列里没有下一首，无法过渡" }
            if repeatMode == .one { return "单曲循环时不会过渡" }
            return "当前队列不满足 AutoMix 条件"
        }
        guard total > 20 else { return "歌曲太短，无法试听过渡" }
        let target = total - 15
        mixLog(String(format: "automix: preview — jumped to %.1fs of %.1fs “%@”", target, total, currentTrack?.title ?? ""))
        seek(to: target)
        if !isPlaying { play() }
        return "已跳到结尾前 15 秒，稍后即可听到过渡"
    }

    // MARK: - Listening sessions (听歌报告)

    private func beginListening(_ track: Track) {
        var session = ListeningSession(track: track)
        session.length = track.duration
        listenSession = session
    }

    private func tickListening() {
        guard var s = listenSession else { return }
        let now = Date()
        if isPlaying, player.rate > 0, let last = s.lastTick {
            s.played += min(max(0, now.timeIntervalSince(last)), 1)
        }
        s.lastTick = isPlaying ? now : nil
        s.maxPosition = max(s.maxPosition, currentTime)
        if duration > 0 { s.length = duration }
        if s.played - s.lastCheckpoint >= 30 {
            s.lastCheckpoint = s.played
            ListeningStatsStore.shared.record(s.event(completed: false))
        }
        listenSession = s
    }

    private func finishListening(completed: Bool) {
        guard let s = listenSession else { return }
        listenSession = nil
        guard s.played >= 5 else { return }
        ListeningStatsStore.shared.record(s.event(completed: completed))
    }

    /// Saves the play in progress (app going to the background).
    func checkpointListening() {
        guard let s = listenSession, s.played >= 5 else { return }
        ListeningStatsStore.shared.record(s.event(completed: false))
    }
}
