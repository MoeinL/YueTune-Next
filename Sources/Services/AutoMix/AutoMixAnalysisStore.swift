import Foundation
import AVFoundation
import Observation

/// AutoMix settings (设置 → AutoMix), persisted as JSON in UserDefaults.
@MainActor
@Observable
final class AutoMixPreferences {
    static let shared = AutoMixPreferences()
    private static let key = "automix.settings"

    var settings: AutoMixSettings {
        didSet {
            guard settings != oldValue else { return }
            if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: Self.key) }
            if settings.cacheLimitMB != oldValue.cacheLimitMB { AutoMixAnalysisStore.shared.enforceLimit() }
            if settings.enabled != oldValue.enabled {
                AppLog.shared.add(.info, LogCategory.playback, "AutoMix \(settings.enabled ? "已开启" : "已关闭")")
            }
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(AutoMixSettings.self, from: data) {
            settings = decoded
        } else {
            settings = AutoMixSettings()
        }
    }
}

/// Decodes an audio file to mono samples at roughly 11 kHz for analysis.
enum AudioAnalysisDecoder {
    /// Longest audio analysed (longer files: DJ sets, audiobooks).
    static let maxSeconds: Double = 20 * 60

    static func decode(_ url: URL) throws -> (samples: [Float], sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let rate = format.sampleRate
        guard rate > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let factor = max(1, Int((rate / AutoMixAnalyzer.preferredSampleRate).rounded()))
        let outRate = rate / Double(factor)
        let totalFrames = min(file.length, AVAudioFramePosition(maxSeconds * rate))
        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw CocoaError(.fileReadUnknown)
        }
        var out: [Float] = []
        out.reserveCapacity(Int(totalFrames) / factor + 1)
        var acc: Float = 0
        var accCount = 0
        let channels = Int(format.channelCount)
        var read: AVAudioFramePosition = 0
        while read < totalFrames {
            let want = AVAudioFrameCount(min(AVAudioFramePosition(chunk), totalFrames - read))
            try file.read(into: buffer, frameCount: want)
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            read += AVAudioFramePosition(n)
            guard let data = buffer.floatChannelData else { throw CocoaError(.fileReadUnknown) }
            let scale = 1 / Float(max(1, channels))
            for i in 0..<n {
                var v: Float = 0
                for c in 0..<channels { v += data[c][i] }
                acc += v * scale
                accCount += 1
                if accCount == factor {
                    out.append(acc / Float(factor))
                    acc = 0
                    accCount = 0
                }
            }
        }
        return (out, outRate)
    }
}

/// On-device AutoMix analysis, run in the background and cached per track
/// (Caches/AutoMixAnalysis, size-capped LRU).
@MainActor
final class AutoMixAnalysisStore {
    static let shared = AutoMixAnalysisStore()

    private var memory: [String: TrackAnalysis] = [:]
    private var index: [String: AnalysisCacheEntry] = [:]
    private var running: [String: Task<TrackAnalysis?, Never>] = [:]
    /// Files that could not be analysed (unsupported format), not retried this session.
    private var failed: Set<String> = []
    private var saveTask: Task<Void, Never>?

    static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("AutoMixAnalysis", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var indexURL: URL { Self.directory.appendingPathComponent("index.json") }

    private init() {
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([AnalysisCacheEntry].self, from: data) {
            index = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// Analysis cache key of a track (device-independent song key).
    nonisolated static func key(for track: Track) -> String { LibraryStore.syncKey(for: track) }

    var usage: (bytes: Int64, count: Int) {
        (index.values.reduce(Int64(0)) { $0 + $1.size }, index.count)
    }

    func isAnalyzing(_ key: String) -> Bool { running[key] != nil }

    /// Cached analysis, from memory or disk.
    func cached(_ key: String) -> TrackAnalysis? {
        if let a = memory[key] { return a }
        guard index[key] != nil else { return nil }
        let url = Self.directory.appendingPathComponent(AnalysisCachePolicy.fileName(for: key))
        guard let data = try? Data(contentsOf: url),
              let a = try? JSONDecoder().decode(TrackAnalysis.self, from: data),
              a.version == TrackAnalysis.currentVersion else {
            index[key] = nil
            return nil
        }
        memory[key] = a
        index[key]?.lastAccess = Date()
        scheduleSave()
        return a
    }

    /// Analyses `url` (a local, playable file) in the background unless cached.
    @discardableResult
    func analyze(key: String, url: URL, title: String) -> Task<TrackAnalysis?, Never>? {
        guard url.isFileURL else { return nil }
        if let existing = running[key] { return existing }
        if cached(key) != nil || failed.contains(key) { return nil }
        let task = Task<TrackAnalysis?, Never> { [weak self] in
            let started = Date()
            let result: Result<TrackAnalysis, Error> = await Task.detached(priority: .utility) { () -> Result<TrackAnalysis, Error> in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do {
                    let decoded = try AudioAnalysisDecoder.decode(url)
                    return .success(AutoMixAnalyzer.analyze(samples: decoded.samples, sampleRate: decoded.sampleRate))
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self else { return nil }
            self.running[key] = nil
            switch result {
            case .success(let analysis):
                self.store(analysis, key: key)
                let bpm = analysis.bpm.map { String(format: "%.1f BPM（置信度 %.2f）", $0, analysis.bpmConfidence) } ?? "无稳定节拍"
                AppLog.shared.add(.info, LogCategory.playback, String(
                    format: "AutoMix 分析完成 “%@”：%.1f dB，%@，有声 %.1f–%.1fs，前奏至 %.1fs，尾奏自 %.1fs（%.1fs）",
                    title, analysis.loudnessDB, bpm, analysis.audioStart, analysis.audioEnd, analysis.introEnd,
                    analysis.outroStart, Date().timeIntervalSince(started)))
                return analysis
            case .failure(let error):
                self.failed.insert(key)
                AppLog.shared.add(.warn, LogCategory.playback, "AutoMix 无法分析 “\(title)”：\(error.localizedDescription)")
                return nil
            }
        }
        running[key] = task
        return task
    }

    private func store(_ analysis: TrackAnalysis, key: String) {
        memory[key] = analysis
        guard let data = try? JSONEncoder().encode(analysis) else { return }
        let url = Self.directory.appendingPathComponent(AnalysisCachePolicy.fileName(for: key))
        try? data.write(to: url, options: .atomic)
        index[key] = AnalysisCacheEntry(key: key, size: Int64(data.count), lastAccess: Date())
        enforceLimit()
        scheduleSave()
    }

    func enforceLimit() {
        let limit = Int64(AutoMixPreferences.shared.settings.cacheLimitMB) * 1024 * 1024
        let evict = AnalysisCachePolicy.evictions(Array(index.values), limit: limit)
        guard !evict.isEmpty else { return }
        for key in evict {
            index[key] = nil
            memory[key] = nil
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(AnalysisCachePolicy.fileName(for: key)))
        }
        AppLog.shared.add(.info, LogCategory.cache, "AutoMix 分析缓存清理 \(evict.count) 条")
        scheduleSave()
    }

    func clear() {
        for task in running.values { task.cancel() }
        running = [:]
        memory = [:]
        index = [:]
        failed = []
        try? FileManager.default.removeItem(at: Self.directory)
        _ = Self.directory
        AppLog.shared.add(.info, LogCategory.cache, "已清除 AutoMix 分析缓存")
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let list = Array(index.values)
        let url = indexURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let data = try? JSONEncoder().encode(list) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}
