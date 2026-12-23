import Foundation
import Observation

/// 下载管理: downloads online songs (single songs, albums, playlists) with a
/// chosen quality, decrypts them with the same pipeline as playback, and
/// saves cover art and lyrics next to the audio so they play offline.
///
/// Transfers run on a background `URLSession` on iOS (they continue while
/// the app is suspended); decryption happens when the app is running.
@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    private(set) var records: [DownloadRecord] = []

    /// 下载前选择音质.
    var askQuality: Bool {
        didSet { UserDefaults.standard.set(askQuality, forKey: Key.ask) }
    }
    /// Default download quality tier.
    var quality: String {
        didSet { UserDefaults.standard.set(quality, forKey: Key.quality) }
    }
    /// 允许使用蜂窝网络下载.
    var allowsCellular: Bool {
        didSet { UserDefaults.standard.set(allowsCellular, forKey: Key.cellular) }
    }

    nonisolated static let maxConcurrent = 3

    @ObservationIgnored private var byID: [String: Int] = [:]
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var resolving: Set<String> = []
    @ObservationIgnored private var restartedFresh: Set<String> = []
    @ObservationIgnored private var saveScheduled = false
    @ObservationIgnored private var didReconnect = false
    @ObservationIgnored private var transport: DownloadTransport!

    private enum Key {
        static let ask = "downloads.askQuality"
        static let quality = "downloads.quality"
        static let cellular = "downloads.allowsCellular"
    }

    // MARK: Paths

    nonisolated static var directory: URL {
        let url = AppPaths.root.appendingPathComponent("Downloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var copy = url
            try? copy.setResourceValues(values)
        }
        return url
    }

    nonisolated static var staging: URL { PluginPaths.ensure(directory.appendingPathComponent(".staging", isDirectory: true)) }
    nonisolated private static var indexFile: URL { AppPaths.root.appendingPathComponent("downloads.json") }

    func folderURL(_ record: DownloadRecord) -> URL {
        PluginPaths.ensure(Self.directory.appendingPathComponent(record.folder, isDirectory: true))
    }

    nonisolated private static func resumeDataURL(_ id: String) -> URL {
        staging.appendingPathComponent(CacheIndex.safeName(id) + ".resume")
    }

    // MARK: Init

    private init() {
        let d = UserDefaults.standard
        askQuality = d.object(forKey: Key.ask) as? Bool ?? true
        quality = d.string(forKey: Key.quality) ?? (d.string(forKey: "plugins.quality") ?? "exhigh")
        allowsCellular = d.object(forKey: Key.cellular) as? Bool ?? true
        if let data = try? Data(contentsOf: Self.indexFile),
           let decoded = try? JSONDecoder().decode([DownloadRecord].self, from: data) {
            records = decoded
        }
        reindex()
        transport = DownloadTransport(manager: self)
    }

    /// Reattaches transfers that ran while the app was closed, restores
    /// covers and continues the queue. Called once at launch.
    func bootstrap() {
        guard !didReconnect else { return }
        didReconnect = true
        for record in records where record.state == .completed && record.hasCover {
            restoreArtworkIfNeeded(record.id)
        }
        transport.allTasks { [weak self] live in
            Task { @MainActor in self?.reconnect(live) }
        }
    }

    private func reconnect(_ live: [URLSessionDownloadTask]) {
        for task in live {
            guard let id = task.taskDescription, let i = byID[id], records[i].state == .downloading else {
                task.cancel()
                continue
            }
            tasks[id] = task
        }
        // Transfers that died with the app go back to the queue.
        for i in records.indices where (records[i].state == .downloading && tasks[records[i].id] == nil)
            || records[i].state == .processing {
            records[i].state = .queued
        }
        scheduleSave()
        pump()
    }

    // MARK: Queries

    func record(for id: String) -> DownloadRecord? { byID[id].map { records[$0] } }

    func isDownloaded(_ id: String) -> Bool { record(for: id)?.state == .completed }

    var completed: [DownloadRecord] {
        records.filter { $0.state == .completed }.sorted { ($0.dateCompleted ?? $0.dateAdded) > ($1.dateCompleted ?? $1.dateAdded) }
    }

    var pending: [DownloadRecord] {
        records.filter { $0.state != .completed }.sorted { $0.dateAdded < $1.dateAdded }
    }

    var downloadedTracks: [Track] { completed.map(\.track) }

    var activeCount: Int { records.filter { $0.state.isActive }.count }

    var usageBytes: Int64 { records.reduce(0) { $0 + ($1.state == .completed ? $1.fileSize : 0) } }

    /// Playable file of a downloaded song.
    func localAudioURL(for id: String) -> URL? {
        guard let record = record(for: id), record.state == .completed, let name = record.audioFile else { return nil }
        let url = Self.directory.appendingPathComponent(record.folder).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Lyrics saved with the download.
    func savedLyrics(for id: String) async -> Lyrics? {
        guard let record = record(for: id), record.state == .completed, let name = record.lyricsFile else { return nil }
        let url = Self.directory.appendingPathComponent(record.folder).appendingPathComponent(name)
        let lyrics: Lyrics = await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: url) else { return Lyrics.empty }
            if url.pathExtension == "json", let value = try? JSONValue.parse(data) {
                return LyricsDecoder.decode(plugin: value)
            }
            guard let text = LyricsService.decodeText(data) else { return Lyrics.empty }
            return LyricsDecoder.decode(text: text)
        }.value
        return lyrics.isEmpty ? nil : lyrics
    }

    /// Puts the saved cover back into the artwork cache (after 清除封面缓存).
    func restoreArtworkIfNeeded(_ id: String) {
        guard let record = record(for: id), record.hasCover, !RemoteArtwork.isCached(record.track.id) else { return }
        let url = Self.directory.appendingPathComponent(record.folder).appendingPathComponent("cover.jpg")
        if let data = try? Data(contentsOf: url) {
            ArtworkCache.shared.store(data, for: record.track.id)
        }
    }

    // MARK: Actions

    /// Queues online songs (local files and finished downloads are skipped).
    /// - Returns: how many songs were added.
    @discardableResult
    func enqueue(_ tracks: [Track], quality: String? = nil) -> Int {
        let tier = quality ?? self.quality
        var added = 0
        for track in tracks {
            guard let song = track.remoteSong else { continue }
            if let i = byID[song.id] {
                switch records[i].state {
                case .failed, .paused:
                    records[i].quality = tier
                    records[i].state = .queued
                    records[i].error = nil
                    added += 1
                default: break
                }
                continue
            }
            RemoteArtwork.register(track)
            records.append(DownloadRecord(id: song.id, track: track, quality: tier, state: .queued,
                                          dateAdded: Date(), folder: DownloadRecord.folderName(for: song.id)))
            added += 1
        }
        reindex()
        scheduleSave()
        pump()
        if added > 0 {
            AppLog.shared.add(.info, LogCategory.download, "加入下载 \(added) 首（\(DownloadQualities.title(tier))）")
        }
        return added
    }

    func pause(_ id: String) {
        guard let i = byID[id], records[i].state == .queued || records[i].state == .downloading else { return }
        records[i].state = .paused
        if let task = tasks.removeValue(forKey: id) {
            task.cancel(byProducingResumeData: { data in
                guard let data else { return }
                try? data.write(to: Self.resumeDataURL(id))
            })
        }
        scheduleSave()
        pump()
    }

    func resume(_ id: String) {
        guard let i = byID[id], records[i].state == .paused || records[i].state == .failed else { return }
        records[i].state = .queued
        records[i].error = nil
        scheduleSave()
        pump()
    }

    /// 重试: starts over with a freshly resolved address.
    func retry(_ id: String) {
        guard let i = byID[id] else { return }
        try? FileManager.default.removeItem(at: Self.resumeDataURL(id))
        records[i].sourceURL = nil
        records[i].receivedBytes = 0
        records[i].state = .queued
        records[i].error = nil
        scheduleSave()
        pump()
    }

    func pauseAll() {
        for record in records where record.state == .queued || record.state == .downloading { pause(record.id) }
    }

    func resumeAll() {
        for record in records where record.state == .paused || record.state == .failed { resume(record.id) }
    }

    func delete(_ id: String) {
        guard let i = byID[id] else { return }
        let record = records[i]
        tasks.removeValue(forKey: id)?.cancel()
        try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(record.folder))
        try? FileManager.default.removeItem(at: Self.resumeDataURL(id))
        records.remove(at: i)
        reindex()
        scheduleSave()
        pump()
    }

    func deleteAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        records.removeAll()
        reindex()
        try? FileManager.default.removeItem(at: Self.directory)
        saveNow()
    }

    func clearFailed() {
        for record in records where record.state == .failed { delete(record.id) }
    }

    // MARK: Scheduling

    private func pump() {
        let running = records.filter { $0.state == .downloading || $0.state == .processing }.count
        var slots = Self.maxConcurrent - running
        guard slots > 0 else { return }
        for record in records where record.state == .queued && slots > 0 {
            slots -= 1
            start(record.id)
        }
    }

    private func start(_ id: String) {
        guard let i = byID[id], !resolving.contains(id) else { return }
        records[i].state = .downloading
        records[i].error = nil
        let resumeURL = Self.resumeDataURL(id)
        if let data = try? Data(contentsOf: resumeURL), records[i].sourceURL != nil {
            try? FileManager.default.removeItem(at: resumeURL)
            let task = transport.task(resumeData: data, id: id)
            tasks[id] = task
            task.resume()
            return
        }
        resolving.insert(id)
        let record = records[i]
        Task { [weak self] in
            await self?.resolveAndStart(record)
        }
    }

    private func resolveAndStart(_ record: DownloadRecord) async {
        let id = record.id
        defer { resolving.remove(id) }
        guard let song = record.track.remoteSong else { fail(id, "不是在线歌曲"); return }
        do {
            let resolved = try await PluginPlaybackResolver.shared.audioSource(for: song, preferredQuality: record.quality)
            guard let i = byID[id], records[i].state == .downloading else { return }
            let source = resolved.source
            guard let text = source["url"]?.nonEmptyString, let url = URL(string: text) else {
                throw PluginError("no-stream", "插件没有返回下载地址")
            }
            records[i].sourceURL = text
            records[i].servedQuality = resolved.quality
            records[i].encryptionScheme = source["encryption"]?["scheme"]?.stringValue
            records[i].encryptionKey = source["encryption"]?["key"]?.stringValue
            records[i].format = source["format"]?.stringValue
            records[i].receivedBytes = 0
            records[i].totalBytes = 0
            scheduleSave()
            if url.isFileURL {
                let staged = Self.staging.appendingPathComponent(CacheIndex.safeName(id) + ".part")
                try? FileManager.default.removeItem(at: staged)
                try FileManager.default.copyItem(at: url, to: staged)
                await process(id, staged: staged)
                return
            }
            var request = URLRequest(url: url)
            request.setValue(PluginNetwork.defaultUserAgent, forHTTPHeaderField: "User-Agent")
            request.allowsCellularAccess = allowsCellular
            let task = transport.task(request: request, id: id)
            tasks[id] = task
            task.resume()
        } catch {
            fail(id, (error as? PluginError)?.message ?? error.localizedDescription)
        }
    }

    // MARK: Transport callbacks

    func transferProgress(_ id: String, received: Int64, expected: Int64) {
        guard let i = byID[id], records[i].state == .downloading else { return }
        records[i].receivedBytes = received
        if expected > 0 { records[i].totalBytes = expected }
    }

    func transferFinished(_ id: String, staged: URL?, status: Int) {
        tasks[id] = nil
        guard let i = byID[id], records[i].state == .downloading else {
            if let staged { try? FileManager.default.removeItem(at: staged) }
            return
        }
        guard let staged, (200..<300).contains(status) || status == 0 else {
            if let staged { try? FileManager.default.removeItem(at: staged) }
            fail(id, "下载失败（HTTP \(status)）")
            return
        }
        Task { await process(id, staged: staged) }
    }

    func transferFailed(_ id: String, error: Error, resumeData: Data?) {
        tasks[id] = nil
        guard let i = byID[id] else { return }
        if records[i].state == .paused {
            if let resumeData { try? resumeData.write(to: Self.resumeDataURL(id)) }
            return
        }
        guard records[i].state == .downloading else { return }
        if let resumeData { try? resumeData.write(to: Self.resumeDataURL(id)) }
        // A stale resume / expired address: start once more from scratch.
        if !restartedFresh.contains(id) {
            restartedFresh.insert(id)
            try? FileManager.default.removeItem(at: Self.resumeDataURL(id))
            records[i].sourceURL = nil
            records[i].state = .queued
            pump()
            return
        }
        fail(id, PluginNetwork.describe(error))
    }

    private func fail(_ id: String, _ message: String) {
        guard let i = byID[id] else { return }
        records[i].state = .failed
        records[i].error = message
        AppLog.shared.add(.warn, "下载", "“\(records[i].track.title)” 下载失败：\(message)")
        scheduleSave()
        pump()
    }

    // MARK: Post-processing

    /// Decrypts the transfer and saves cover + lyrics next to it.
    private func process(_ id: String, staged: URL) async {
        guard let i = byID[id] else { try? FileManager.default.removeItem(at: staged); return }
        records[i].state = .processing
        let record = records[i]
        let folder = folderURL(record)
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            let remote = record.sourceURL.flatMap(URL.init(string:)) ?? staged
            // Earlier attempt's audio file, if any.
            if let old = record.audioFile { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
            let output = try await EncryptedAudio.prepare(staged, scheme: record.encryptionScheme, key: record.encryptionKey,
                                                          format: record.format, remoteURL: remote,
                                                          outputBase: folder.appendingPathComponent("audio"))
            let size = Int64((try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let hasCover = await saveCover(record, folder: folder)
            let lyricsFile = await saveLyrics(record, folder: folder)
            try? JSONEncoder().encode(record.track).write(to: folder.appendingPathComponent("track.json"))
            guard let j = byID[id] else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            records[j].audioFile = output.lastPathComponent
            records[j].fileSize = size
            records[j].hasCover = hasCover
            records[j].lyricsFile = lyricsFile
            records[j].state = .completed
            records[j].dateCompleted = Date()
            records[j].receivedBytes = max(records[j].receivedBytes, size)
            records[j].encryptionKey = nil
            records[j].sourceURL = nil
            restartedFresh.remove(id)
            AppLog.shared.add(.info, LogCategory.download, "下载完成 “\(record.track.title)”（\(size.byteText)）")
            // A cached copy is no longer needed.
            AudioCache.shared.remove(id)
            scheduleSave()
            pump()
        } catch {
            fail(id, (error as? PluginError)?.message ?? error.localizedDescription)
        }
    }

    private func saveCover(_ record: DownloadRecord, folder: URL) async -> Bool {
        let target = folder.appendingPathComponent("cover.jpg")
        let trackID = record.track.id
        if !RemoteArtwork.isCached(trackID) {
            await RemoteArtwork.ensure(trackID, url: record.track.remoteSong?.coverURL)
        }
        if let data = try? Data(contentsOf: AppPaths.artworkURL(for: trackID)) {
            return (try? data.write(to: target, options: .atomic)) != nil
        }
        return false
    }

    /// The song's own platform lyrics (raw plugin payload, keeps word timing
    /// and translations), else LRCLIB as LRC.
    private func saveLyrics(_ record: DownloadRecord, folder: URL) async -> String? {
        guard let song = record.track.remoteSong else { return nil }
        if let client = PluginManager.shared.client(for: song.sourceID), client.supports("lyrics@1", "getLyrics"),
           let value = try? await client.getLyrics(song.pluginShape), !LyricsDecoder.decode(plugin: value).isEmpty,
           let data = try? JSONEncoder().encode(value) {
            let name = "lyrics.json"
            if (try? data.write(to: folder.appendingPathComponent(name), options: .atomic)) != nil { return name }
        }
        if let lrclib = await LRCLIBClient.find(title: record.track.title, artist: record.track.artist,
                                               album: record.track.album, duration: record.track.duration),
           let text = LRCLIB.lrcText(from: lrclib) {
            let name = "lyrics.lrc"
            if (try? text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)) != nil { return name }
        }
        return nil
    }

    // MARK: Persistence

    private func reindex() {
        byID = Dictionary(records.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            self?.saveNow()
        }
    }

    private func saveNow() {
        saveScheduled = false
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: Self.indexFile, options: .atomic)
    }

    // MARK: Background session events (iOS)

    @ObservationIgnored var backgroundCompletion: (() -> Void)?

    func backgroundEventsFinished() {
        saveNow()
        backgroundCompletion?()
        backgroundCompletion = nil
    }
}

/// URLSession wrapper: a background session on iOS (transfers continue while
/// the app is suspended or closed), a default session on macOS.
final class DownloadTransport: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let identifier = "com.moeinl.yuetune.downloads"

    private weak var manager: DownloadManager?
    private let lock = NSLock()
    private var lastReport: [Int: (Date, Int64)] = [:]
    private lazy var session: URLSession = {
        #if os(iOS)
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        #else
        let config = URLSessionConfiguration.default
        #endif
        config.timeoutIntervalForRequest = 60
        config.httpMaximumConnectionsPerHost = 4
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()

    @MainActor
    init(manager: DownloadManager) {
        self.manager = manager
        super.init()
    }

    func task(request: URLRequest, id: String) -> URLSessionDownloadTask {
        let task = session.downloadTask(with: request)
        task.taskDescription = id
        return task
    }

    func task(resumeData: Data, id: String) -> URLSessionDownloadTask {
        let task = session.downloadTask(withResumeData: resumeData)
        task.taskDescription = id
        return task
    }

    func allTasks(_ completion: @escaping @Sendable ([URLSessionDownloadTask]) -> Void) {
        session.getTasksWithCompletionHandler { _, _, downloads in completion(downloads) }
    }

    // MARK: Delegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        let now = Date()
        lock.lock()
        let last = lastReport[downloadTask.taskIdentifier]
        let due = last == nil || now.timeIntervalSince(last!.0) > 0.4 || totalBytesWritten == totalBytesExpectedToWrite
        if due { lastReport[downloadTask.taskIdentifier] = (now, totalBytesWritten) }
        lock.unlock()
        guard due else { return }
        let expected = totalBytesExpectedToWrite
        let manager = self.manager
        Task { @MainActor in
            manager?.transferProgress(id, received: totalBytesWritten, expected: expected)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        // The system deletes `location` when this method returns.
        let suffix = String(UUID().uuidString.prefix(6))
        let staged = DownloadManager.staging.appendingPathComponent("\(CacheIndex.safeName(id))-\(suffix).part")
        var kept: URL?
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            kept = staged
        } catch {
            kept = nil
        }
        lock.lock(); lastReport[downloadTask.taskIdentifier] = nil; lock.unlock()
        let manager = self.manager
        Task { @MainActor in
            manager?.transferFinished(id, staged: kept, status: kept == nil ? -1 : status)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = task.taskDescription else { return }
        let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        lock.lock(); lastReport[task.taskIdentifier] = nil; lock.unlock()
        let manager = self.manager
        Task { @MainActor in
            manager?.transferFailed(id, error: error, resumeData: resumeData)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let manager = self.manager
        Task { @MainActor in
            manager?.backgroundEventsFinished()
        }
    }
}
