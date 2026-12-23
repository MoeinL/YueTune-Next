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
    func play(_ tracks: [Track], startAt index: Int = 0, shuffled: Bool? = nil) {
        guard !tracks.isEmpty else { return }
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
    func shufflePlay(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        play(tracks, startAt: Int.random(in: 0..<tracks.count), shuffled: true)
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
        publishNowPlaying()
    }

    func pause() {
        player.pause()
        isPlaying = false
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
        player.pause()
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
                self.player.insert(item, after: current)
                self.preloadedItem = item
                self.preloadedEntryID = entryID
            }
        }
    }

    private func makeItem(for track: Track) -> AVPlayerItem? {
        guard !track.isRemote else { return nil }
        guard let url = resolver?.resolveURL(for: track) else { return nil }
        scopes.retain(url)
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        itemURLs[ObjectIdentifier(item)] = url
        return item
    }

    private func releaseItem(_ item: AVPlayerItem?) {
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
    }

    private func handleCurrentItemChange() {
        let item = player.currentItem
        if item === currentItem { return }

        if let item, item === preloadedItem {
            // Natural advance to the preloaded item.
            releaseItem(currentItem)
            currentItem = item
            preloadedItem = nil
            if let id = preloadedEntryID, let index = queue.firstIndex(where: { $0.id == id }) {
                currentIndex = index
            }
            preloadedEntryID = nil
            currentTime = 0
            duration = currentTrack?.duration ?? 0
            if let track = currentTrack {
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
