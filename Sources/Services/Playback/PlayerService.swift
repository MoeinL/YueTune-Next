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
        preloadNext()
        loadLyrics(for: entry.track)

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
                self.preloadNext()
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
            guard let url = try? await resolver.playableURL(for: track), !Task.isCancelled, let self else { return }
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
    }

    // MARK: - Observation

    private func observePlayer() {
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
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
        // An online song that was not resolved in time: advance and resolve now.
        if preloadedItem == nil, let index = currentIndex, let next = naturalNextIndex(after: index),
           queue[next].track.isRemote {
            currentIndex = next
            loadCurrent(autoplay: true)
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
        var resumedAt: Date
        var elapsedBefore: Double = 0
        var paused = false
        var tailStopped = false
        var timer: Timer?
        var token: UUID
    }

    /// Item the plan / analyses belong to.
    var plannedItem: ObjectIdentifier?
    var plan: TransitionPlan?
    /// How many of the two analyses the plan used (re-planned when more arrive).
    var planQuality = -1
    var armed = false
    var preparedTail: OutgoingTail?
    var preSeekedItem: AVPlayerItem?
    var triggerToken: UUID?
    var skippedItem: ObjectIdentifier?
    var analysisRequested: Set<String> = []
    var lateRequestItem: ObjectIdentifier?
    var active: Active?
}

extension PlayerService {
    private var autoMixSettings: AutoMixSettings { AutoMixPreferences.shared.settings }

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

    func autoMixTick() {
        let settings = autoMixSettings
        guard settings.enabled, mix.active == nil, isPlaying, repeatMode != .one,
              let item = currentItem, let track = currentTrack, duration > 8 else { return }
        if settings.onlyInCollections && queueContext != .collection { return }
        let id = ObjectIdentifier(item)
        if mix.skippedItem == id { return }
        let remaining = duration - currentTime
        if mix.plannedItem != id && mix.lateRequestItem != id && remaining < 40 {
            // Streams may have finished caching by now.
            mix.lateRequestItem = id
            requestAutoMixAnalyses()
        }
        guard let next = preloadedItem, next.status == .readyToPlay, let nextEntry = preloadedEntry else { return }

        let store = AutoMixAnalysisStore.shared
        if !mix.armed && remaining < 30 {
            let outA = store.cached(AutoMixAnalysisStore.key(for: track))
            let inA = store.cached(AutoMixAnalysisStore.key(for: nextEntry.track))
            let quality = (outA != nil ? 1 : 0) + (inA != nil ? 1 : 0)
            if mix.plannedItem != id || quality > mix.planQuality {
                let nextLength: Double? = {
                    let d = next.duration.seconds
                    if d.isFinite, d > 0 { return d }
                    return nextEntry.track.duration > 0 ? nextEntry.track.duration : nil
                }()
                mix.plan = TransitionPlanner.plan(outgoingDuration: duration, outgoing: outA, incoming: inA,
                                                  incomingDuration: nextLength, settings: settings,
                                                  canStretch: outgoingFileURL() != nil)
                mix.plannedItem = id
                mix.planQuality = quality
            }
        }
        guard !mix.armed, mix.plannedItem == id, let plan = mix.plan else { return }
        let lead = plan.outgoingStart - currentTime
        guard lead <= 3 else { return }
        if lead < -0.5 {
            // Seeked past the transition point: let gapless playback finish this song.
            mix.skippedItem = id
            AppLog.shared.add(.info, LogCategory.playback, "AutoMix 跳过 “\(track.title)”：已越过过渡起点")
            return
        }
        armAutoMix(plan, next: next, itemID: id)
    }

    private func armAutoMix(_ plan: TransitionPlan, next: AVPlayerItem, itemID: ObjectIdentifier) {
        mix.armed = true
        var plan = plan
        let tail: OutgoingTail
        if let file = outgoingFileURL(), let engineTail = EngineTail(url: file, maxSeconds: plan.duration * 1.1 + 1) {
            tail = engineTail
        } else if let item = currentItem, let url = itemPlayableURLs[ObjectIdentifier(item)] {
            tail = PlayerTail(url: url, preparedAt: plan.outgoingStart)
            plan.outgoingRate = 1
            plan.rateRamp = 0
            plan.filterSweep = false
            if plan.beatAligned {
                plan.beatAligned = false
                plan.incomingStart = autoMixSettings.skipSilence ? max(0, plan.incomingStart) : 0
            }
        } else {
            mix.skippedItem = itemID
            return
        }
        mix.plan = plan
        mix.preparedTail = tail
        if plan.incomingStart > 0.02 {
            next.seek(to: CMTime(seconds: plan.incomingStart, preferredTimescale: 44_100),
                      toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            mix.preSeekedItem = next
        }
        scheduleAutoMixTrigger()
    }

    private func scheduleAutoMixTrigger() {
        guard let plan = mix.plan else { return }
        let token = UUID()
        mix.triggerToken = token
        let delay = max(0, plan.outgoingStart - playbackTime())
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.fireAutoMix(token) }
        }
    }

    private func fireAutoMix(_ token: UUID) {
        guard mix.triggerToken == token, mix.active == nil, let plan = mix.plan, let tail = mix.preparedTail,
              let outgoing = currentItem, ObjectIdentifier(outgoing) == mix.plannedItem,
              let next = preloadedItem, let nextEntry = preloadedEntry else { return }
        let pos = playbackTime()
        if !isPlaying || pos < plan.outgoingStart - 0.03 {
            // Paused (or the clock drifted): try again shortly.
            let token = UUID()
            mix.triggerToken = token
            let wait = isPlaying ? max(0.02, plan.outgoingStart - pos) : 0.5
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                MainActor.assumeIsolated { self?.fireAutoMix(token) }
            }
            return
        }
        guard tail.start(at: pos) else {
            AppLog.shared.add(.warn, LogCategory.playback, "AutoMix 无法开始过渡，改为普通切换")
            cancelAutoMixArm()
            mix.skippedItem = ObjectIdentifier(outgoing)
            return
        }
        let outgoingTitle = currentTrack?.title ?? ""
        finishListening(completed: false)
        tail.apply(gain: Crossfade.outgoingGain(0, trimDB: plan.outgoingTrimDB), rate: 1,
                   cutoff: plan.filterSweep ? Crossfade.sweepCutoff(0) : nil)
        player.volume = 0
        mix.preparedTail = nil
        mix.preSeekedItem = nil
        let activeToken = UUID()
        mix.active = AutoMixState.Active(plan: plan, tail: tail, resumedAt: Date(), token: activeToken)
        isAutoMixing = true
        _ = next
        player.advanceToNextItem()
        player.play()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoMixRampTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        mix.active?.timer = timer
        let kind = tail.supportsEffects ? "引擎" : "流媒体淡入淡出"
        var details = String(format: "%.1fs，出 %.1fs → 入 %.1fs", plan.duration, pos, plan.incomingStart)
        if plan.outgoingTrimDB != 0 || plan.incomingTrimDB != 0 {
            details += String(format: "，增益 %.1f/%.1f dB", plan.outgoingTrimDB, plan.incomingTrimDB)
        }
        if plan.filterSweep { details += "，滤波扫频" }
        if !plan.reason.isEmpty { details += "，" + plan.reason }
        AppLog.shared.add(.info, LogCategory.playback, "AutoMix 过渡 “\(outgoingTitle)” → “\(nextEntry.track.title)”（\(kind)）：\(details)")
    }

    private func autoMixRampTick() {
        guard var active = mix.active else { return }
        guard !active.paused else { return }
        let plan = active.plan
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
        active.elapsedBefore += Date().timeIntervalSince(active.resumedAt)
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
        mix.triggerToken = nil
        mix.preparedTail?.stop()
        mix.preparedTail = nil
        if let item = mix.preSeekedItem, item === preloadedItem {
            item.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        }
        mix.preSeekedItem = nil
        mix.armed = false
        mix.plan = nil
        mix.plannedItem = nil
        mix.planQuality = -1
    }

    /// Stops any transition at once (skip, seek, new queue, stop).
    func abortAutoMix(reason: String?) {
        let wasActive = mix.active != nil
        endAutoMix()
        cancelAutoMixArm()
        mix.skippedItem = nil
        if wasActive, let reason {
            AppLog.shared.add(.info, LogCategory.playback, "AutoMix 过渡中断：\(reason)")
        }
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
