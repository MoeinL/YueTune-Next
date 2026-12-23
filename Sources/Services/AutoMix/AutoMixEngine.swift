import Foundation
import AVFoundation

/// The end of the outgoing song during an AutoMix transition. The main
/// `AVQueuePlayer` moves on to the incoming song; the outgoing tail keeps
/// playing here until the overlap is over.
@MainActor
protocol OutgoingTail: AnyObject {
    /// `true` when tempo / filter changes take effect (AVAudioEngine path).
    var supportsEffects: Bool { get }
    /// `true` once the tail can start without buffering.
    var isReady: Bool { get }
    /// Starts at `position` of the outgoing song. Returns false when it could not start.
    func start(at position: Double) -> Bool
    func pause()
    func resume()
    func stop()
    func apply(gain: Double, rate: Double, cutoff: Double?)
}

/// AVAudioEngine tail for local / cached / decrypted files:
/// player node → time-pitch (beat alignment) → high-pass EQ (filter sweep) → main mixer.
@MainActor
final class EngineTail: OutgoingTail {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: 1)
    private let file: AVAudioFile
    private let url: URL
    private let maxSeconds: Double
    private var scoped = false

    var supportsEffects: Bool { true }
    var isReady: Bool { true }

    /// Opens `url` and prepares the graph (engine started, silent).
    init?(url: URL, maxSeconds: Double) {
        guard url.isFileURL else { return nil }
        self.url = url
        self.maxSeconds = maxSeconds
        let didScope = url.startAccessingSecurityScopedResource()
        guard let file = try? AVAudioFile(forReading: url) else {
            if didScope { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        self.file = file
        scoped = didScope
        let format = file.processingFormat
        engine.attach(node)
        engine.attach(timePitch)
        engine.attach(eq)
        let band = eq.bands[0]
        band.filterType = .highPass
        band.frequency = 20
        band.bandwidth = 0.5
        band.bypass = false
        eq.globalGain = 0
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        node.volume = 1
        engine.prepare()
        do {
            try engine.start()
        } catch {
            AppLog.shared.add(.warn, LogCategory.playback, "AutoMix 音频引擎启动失败：\(error.localizedDescription)")
            if scoped { url.stopAccessingSecurityScopedResource() }
            return nil
        }
    }

    func start(at position: Double) -> Bool {
        let sr = file.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition(max(0, position) * sr)
        guard startFrame < file.length else { return false }
        let frames = min(file.length - startFrame, AVAudioFramePosition((maxSeconds + 2) * sr))
        guard frames > 0 else { return false }
        if !engine.isRunning { try? engine.start() }
        node.scheduleSegment(file, startingFrame: startFrame, frameCount: AVAudioFrameCount(frames), at: nil)
        node.play()
        return true
    }

    func pause() { node.pause() }
    func resume() {
        if !engine.isRunning { try? engine.start() }
        node.play()
    }

    func stop() {
        node.stop()
        engine.stop()
        if scoped {
            url.stopAccessingSecurityScopedResource()
            scoped = false
        }
    }

    func apply(gain: Double, rate: Double, cutoff: Double?) {
        node.volume = Float(min(max(gain, 0), 1))
        let r = Float(min(max(rate, 1 - TransitionPlanner.maxStretch), 1 + TransitionPlanner.maxStretch))
        if abs(timePitch.rate - r) > 0.0005 { timePitch.rate = r }
        if let cutoff {
            eq.bands[0].bypass = false
            eq.bands[0].frequency = Float(cutoff)
        } else {
            eq.bands[0].bypass = true
        }
    }
}

/// Plain-crossfade tail for streams that are not cached yet: a second
/// AVPlayer on the same URL, volume only. Created ~12 s before the trigger
/// and pre-buffered at the trigger point so it starts at once.
@MainActor
final class PlayerTail: OutgoingTail {
    private let player: AVPlayer
    private let item: AVPlayerItem
    private var seekDone = false
    var supportsEffects: Bool { false }
    var isReady: Bool { seekDone && item.status == .readyToPlay }
    var failed: Bool { item.status == .failed }

    init(url: URL, preparedAt position: Double) {
        item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.audioTimePitchAlgorithm = .timeDomain
        item.preferredForwardBufferDuration = 30
        player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.volume = 0
        // Buffer around the start point ahead of time (AVPlayer.seek is safe before readyToPlay).
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.seekDone = true
            }
        }
    }

    func start(at position: Double) -> Bool {
        guard item.status != .failed else { return false }
        let current = player.currentTime().seconds
        if !current.isFinite || abs(current - position) > 0.35 {
            player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.volume = 1
        player.play()
        return true
    }

    func pause() { player.pause() }
    func resume() { player.play() }
    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func apply(gain: Double, rate: Double, cutoff: Double?) {
        player.volume = Float(min(max(gain, 0), 1))
    }
}

/// Where the main player and an AutoMix transition decided to go.
enum QueueContext: String, Sendable {
    /// Playing a playlist or an album straight through.
    case collection
    /// Anything else (search results, single songs, radios, history…).
    case other
}
