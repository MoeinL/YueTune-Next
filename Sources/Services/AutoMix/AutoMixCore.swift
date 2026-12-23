import Foundation

// AutoMix: platform-neutral analysis + transition math. No AVFoundation and
// no app types here, so it is compiled straight into the unit tests
// (Linux + macOS). The audio side lives in AutoMixEngine.swift.

// MARK: - Analysis result

/// What AutoMix knows about one track. Cached per track as JSON.
struct TrackAnalysis: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int = TrackAnalysis.currentVersion
    /// Length of the analysed audio (seconds).
    var duration: Double
    /// Gated RMS loudness in dBFS ("LUFS-ish": BS.1770-style gating, no K-weighting).
    var loudnessDB: Double
    var peakDB: Double
    /// Tempo, when a beat was found.
    var bpm: Double?
    /// 0…1, how clearly the tempo stood out.
    var bpmConfidence: Double = 0
    /// Time of the first beat of the grid (seconds, < one beat period).
    var beatOffset: Double = 0
    /// First / last non-silent moment (leading / trailing silence trimmed).
    var audioStart: Double
    var audioEnd: Double
    /// End of the quiet intro / start of the fading outro (energy regions).
    var introEnd: Double
    var outroStart: Double

    var beatPeriod: Double? { bpm.map { 60 / $0 } }

    /// `true` when the beat grid is good enough for beat-aligned transitions.
    var hasReliableBeat: Bool {
        guard let bpm else { return false }
        return bpmConfidence >= AutoMixAnalyzer.minimumConfidence && bpm >= 60 && bpm <= 200
    }

    /// Latest beat at or before `time` (or `time` when there is no grid).
    func beat(atOrBefore time: Double) -> Double {
        guard let p = beatPeriod, p > 0 else { return time }
        let k = ((time - beatOffset) / p + 1e-9).rounded(.down)
        return beatOffset + max(0, k) * p
    }

    /// First beat at or after `time` (or `time` when there is no grid).
    func beat(atOrAfter time: Double) -> Double {
        guard let p = beatPeriod, p > 0 else { return time }
        let k = ((time - beatOffset) / p - 1e-9).rounded(.up)
        return beatOffset + max(0, k) * p
    }
}

// MARK: - Analyzer

/// Loudness, tempo / beat grid and intro / outro detection on mono samples.
enum AutoMixAnalyzer {
    /// Sample rate the decoder feeds the analyzer with (plenty for energy + onsets).
    static let preferredSampleRate: Double = 11_025
    static let silenceFloorDB: Double = -60
    static let minimumConfidence: Double = 0.25

    static func analyze(samples: [Float], sampleRate: Double) -> TrackAnalysis {
        let sr = sampleRate > 0 ? sampleRate : preferredSampleRate
        let duration = Double(samples.count) / sr
        guard samples.count > Int(sr * 0.5) else {
            return TrackAnalysis(duration: duration, loudnessDB: silenceFloorDB, peakDB: silenceFloorDB,
                                 audioStart: 0, audioEnd: duration, introEnd: 0, outroStart: duration)
        }

        // Energy frames (~46 ms) for loudness and regions.
        let hop = max(1, Int((sr * 0.046).rounded()))
        let frameCount = samples.count / hop
        var ms = [Double](repeating: 0, count: frameCount)
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buf in
            for f in 0..<frameCount {
                var sum: Double = 0
                let base = f * hop
                for i in base..<(base + hop) {
                    let v = buf[i]
                    sum += Double(v * v)
                    let a = abs(v)
                    if a > peak { peak = a }
                }
                ms[f] = sum / Double(hop)
            }
        }
        let frameTime = Double(hop) / sr
        let loudness = gatedLoudness(ms)
        let peakDB = peak > 0 ? max(silenceFloorDB, 20 * log10(Double(peak))) : silenceFloorDB

        // Silence trimming: threshold relative to the track, never above -45 dBFS.
        let silenceDB = min(-45, max(silenceFloorDB, loudness - 35))
        let silenceMS = pow(10, silenceDB / 10)
        let firstLoud = ms.firstIndex { $0 > silenceMS } ?? 0
        let lastLoud = ms.lastIndex { $0 > silenceMS } ?? (frameCount - 1)
        let audioStart = Double(firstLoud) * frameTime
        let audioEnd = min(duration, Double(lastLoud + 1) * frameTime)

        // Intro / outro: where the ~2 s energy envelope crosses loudness - 6 dB.
        let smooth = movingAverage(ms, radius: max(1, Int(1.0 / frameTime)))
        let bodyMS = pow(10, (loudness - 6) / 10)
        let span = max(audioEnd - audioStart, frameTime)
        var introEnd = audioStart
        if let i = smooth.indices.first(where: { smooth[$0] >= bodyMS && Double($0) * frameTime >= audioStart }) {
            introEnd = Double(i) * frameTime
        }
        introEnd = min(max(introEnd, audioStart), audioStart + span * 0.45)
        var outroStart = audioEnd
        if let i = smooth.indices.last(where: { smooth[$0] >= bodyMS && Double($0) * frameTime <= audioEnd }) {
            outroStart = Double(i + 1) * frameTime
        }
        outroStart = max(min(outroStart, audioEnd), audioEnd - span * 0.45)

        let tempo = estimateTempo(samples: samples, sampleRate: sr)

        return TrackAnalysis(duration: duration, loudnessDB: loudness, peakDB: peakDB,
                             bpm: tempo?.bpm, bpmConfidence: tempo?.confidence ?? 0, beatOffset: tempo?.offset ?? 0,
                             audioStart: audioStart, audioEnd: audioEnd, introEnd: introEnd, outroStart: outroStart)
    }

    /// BS.1770-style gating over mean-square frames: absolute gate -70 dB,
    /// relative gate 10 dB below the absolute-gated mean.
    static func gatedLoudness(_ ms: [Double]) -> Double {
        let absGate = pow(10, -70.0 / 10)
        let first = ms.filter { $0 > absGate }
        guard !first.isEmpty else { return silenceFloorDB }
        let mean1 = first.reduce(0, +) / Double(first.count)
        let relGate = mean1 * pow(10, -10.0 / 10)
        let second = first.filter { $0 > relGate }
        let mean2 = second.isEmpty ? mean1 : second.reduce(0, +) / Double(second.count)
        return max(silenceFloorDB, 10 * log10(mean2))
    }

    static func movingAverage(_ x: [Double], radius: Int) -> [Double] {
        guard !x.isEmpty, radius > 0 else { return x }
        var prefix = [Double](repeating: 0, count: x.count + 1)
        for i in 0..<x.count { prefix[i + 1] = prefix[i] + x[i] }
        return (0..<x.count).map { i in
            let lo = max(0, i - radius), hi = min(x.count, i + radius + 1)
            return (prefix[hi] - prefix[lo]) / Double(hi - lo)
        }
    }

    // MARK: Tempo

    struct Tempo: Equatable, Sendable {
        var bpm: Double
        var confidence: Double
        var offset: Double
    }

    /// Onset-strength autocorrelation tempo estimate (60–200 BPM, log-normal
    /// prior around 120 BPM to settle octave errors) plus the beat phase.
    static func estimateTempo(samples: [Float], sampleRate sr: Double) -> Tempo? {
        // Onset envelope: log energy of ~5.8 ms blocks, rectified first difference.
        let hop = max(1, Int((sr * 0.0058).rounded()))
        let n = samples.count / hop
        guard n > 64 else { return nil }
        let hopTime = Double(hop) / sr
        var logE = [Double](repeating: 0, count: n)
        samples.withUnsafeBufferPointer { buf in
            for f in 0..<n {
                var sum: Float = 0
                let base = f * hop
                for i in base..<(base + hop) { sum += buf[i] * buf[i] }
                logE[f] = log(1e-10 + Double(sum) / Double(hop))
            }
        }
        var onset = [Double](repeating: 0, count: n)
        for f in 1..<n { onset[f] = max(0, logE[f] - logE[f - 1]) }
        // Remove the slowly varying part (~0.4 s).
        let local = movingAverage(onset, radius: max(1, Int(0.2 / hopTime)))
        for f in 0..<n { onset[f] = max(0, onset[f] - local[f]) }
        // Steady material (pads, tones) has no real onsets: a beat needs
        // energy jumps of at least ~2.5 dB somewhere.
        guard (onset.max() ?? 0) >= 0.6 else { return nil }

        let minLag = max(2, Int((60.0 / 200.0 / hopTime).rounded(.down)))
        let maxLag = min(n / 2, Int((60.0 / 60.0 / hopTime).rounded(.up)))
        guard maxLag > minLag + 2 else { return nil }
        var acf = [Double](repeating: 0, count: maxLag + 2)
        onset.withUnsafeBufferPointer { o in
            for lag in max(1, minLag - 1)...(maxLag + 1) where lag < n {
                var s: Double = 0
                var i = 0
                let limit = n - lag
                while i < limit { s += o[i] * o[i + lag]; i += 1 }
                acf[lag] = s / Double(limit)
            }
        }
        var best = -1, bestScore = -Double.infinity
        for lag in minLag...maxLag {
            let bpm = 60 / (Double(lag) * hopTime)
            let prior = exp(-0.5 * pow(log2(bpm / 120) / 0.9, 2))
            // Also reward lags whose double is strong (metric support).
            let support = 2 * lag <= maxLag + 1 ? 0.5 * acf[2 * lag] : 0
            let score = (acf[lag] + support) * prior
            if score > bestScore { bestScore = score; best = lag }
        }
        guard best > 0 else { return nil }
        // Parabolic interpolation of the ACF peak.
        var lag = Double(best)
        if best > 1, best + 1 < acf.count {
            let a = acf[best - 1], b = acf[best], c = acf[best + 1]
            let denom = a - 2 * b + c
            if abs(denom) > 1e-12 {
                let delta = 0.5 * (a - c) / denom
                if abs(delta) < 1 { lag += delta }
            }
        }
        let period = lag * hopTime
        let bpm = 60 / period

        let mean = acf[minLag...maxLag].reduce(0, +) / Double(maxLag - minLag + 1)
        let zero = onset.reduce(0) { $0 + $1 * $1 } / Double(n)
        let peakValue = acf[best]
        let confidence = zero > 0 ? max(0, min(1, (peakValue - mean) / zero)) : 0

        // Beat phase: comb over the onset envelope.
        let periodFrames = lag
        let steps = max(1, Int(periodFrames.rounded()))
        var bestPhase = 0, bestSum = -1.0
        for phase in 0..<steps {
            var s = 0.0
            var pos = Double(phase)
            while Int(pos.rounded()) < n {
                let i = Int(pos.rounded())
                s += onset[i] + 0.5 * ((i > 0 ? onset[i - 1] : 0) + (i + 1 < n ? onset[i + 1] : 0))
                pos += periodFrames
            }
            if s > bestSum { bestSum = s; bestPhase = phase }
        }
        let offset = Double(bestPhase) * hopTime
        return Tempo(bpm: bpm, confidence: confidence, offset: offset)
    }
}

// MARK: - Settings

struct AutoMixSettings: Codable, Equatable, Sendable {
    enum DurationMode: String, Codable, CaseIterable, Sendable {
        case automatic, fixed
        var title: String { self == .automatic ? "自动" : "固定" }
    }

    var enabled = false
    var durationMode: DurationMode = .automatic
    var fixedSeconds: Double = 8
    var beatAlign = true
    var volumeMatch = true
    var skipSilence = true
    var filterSweep = true
    var onlyInCollections = false
    var cacheLimitMB = 50

    static let fixedRange: ClosedRange<Double> = 2...16
    static let cacheChoicesMB = [10, 20, 50, 100, 200]
}

// MARK: - Curves

enum Crossfade {
    /// Equal-power gains at progress `x` (0…1): out² + in² = 1.
    static func equalPower(_ x: Double) -> (out: Double, in: Double) {
        let t = min(max(x, 0), 1)
        return (cos(t * .pi / 2), sin(t * .pi / 2))
    }

    static func dbToLinear(_ db: Double) -> Double { pow(10, db / 20) }
    static func linearToDB(_ g: Double) -> Double { g > 0 ? 20 * log10(g) : -120 }

    /// Outgoing gain: equal-power fade with the volume-match trim eased in.
    static func outgoingGain(_ x: Double, trimDB: Double) -> Double {
        let t = min(max(x, 0), 1)
        return equalPower(t).out * dbToLinear(trimDB * t)
    }

    /// Incoming gain: equal-power fade at the matched level.
    static func incomingGain(_ x: Double, trimDB: Double) -> Double {
        equalPower(x).in * dbToLinear(trimDB)
    }

    /// High-pass cutoff on the outgoing track ("bass swap" sweep), exponential in frequency.
    static func sweepCutoff(_ x: Double, from: Double = 20, to: Double = 1_200) -> Double {
        let t = min(max(x, 0), 1)
        return from * pow(to / from, pow(t, 1.5))
    }

    /// Time-stretch rate of the outgoing track: glides from 1 to `target` over `ramp` seconds.
    static func rate(elapsed: Double, ramp: Double, target: Double) -> Double {
        guard ramp > 0 else { return target }
        let t = min(max(elapsed / ramp, 0), 1)
        return 1 + (target - 1) * t
    }

    /// Source time advanced by the outgoing track after `elapsed` wall seconds.
    static func sourceAdvance(elapsed: Double, ramp: Double, target: Double) -> Double {
        guard ramp > 0 else { return elapsed * target }
        if elapsed <= ramp {
            return elapsed + (target - 1) * elapsed * elapsed / (2 * ramp)
        }
        return ramp * (1 + target) / 2 + (elapsed - ramp) * target
    }

    /// Incoming trim easing back to unity after the transition (`x` 0…1).
    static func recoveryGain(_ x: Double, fromDB: Double) -> Double {
        let t = min(max(x, 0), 1)
        let eased = t * t * (3 - 2 * t)
        return dbToLinear(fromDB * (1 - eased))
    }
}

// MARK: - Transition planning

struct TransitionPlan: Equatable, Sendable {
    /// Outgoing position where the overlap starts.
    var outgoingStart: Double
    /// Overlap length (wall seconds).
    var duration: Double
    /// Incoming position to start from.
    var incomingStart: Double
    /// Target time-stretch rate of the outgoing track (1 = none).
    var outgoingRate: Double = 1
    /// Seconds over which the rate glides from 1 to `outgoingRate`.
    var rateRamp: Double = 0
    var outgoingTrimDB: Double = 0
    var incomingTrimDB: Double = 0
    var beatAligned = false
    var filterSweep = false
    /// Why the plan looks the way it does (run log).
    var reason: String = ""
}

enum TransitionPlanner {
    static let maxStretch = 0.06
    static let maxTrimDB = 12.0
    static let defaultDuration = 6.0

    /// Plans the overlap of `outgoing` (length `outgoingDuration`) into the next track.
    /// Either analysis may be missing; then it falls back to a plain crossfade.
    static func plan(outgoingDuration: Double, outgoing: TrackAnalysis?, incoming: TrackAnalysis?,
                     incomingDuration: Double?, settings: AutoMixSettings, canStretch: Bool = true) -> TransitionPlan? {
        guard outgoingDuration > 4 else { return nil }
        var notes: [String] = []
        let outEnd: Double = {
            if settings.skipSilence, let a = outgoing { return min(outgoingDuration, max(a.audioEnd, 1)) }
            return outgoingDuration
        }()
        var inStart: Double = {
            if settings.skipSilence, let b = incoming { return max(0, b.audioStart) }
            return 0
        }()
        let inLength = incomingDuration ?? incoming?.duration

        // Length of the overlap.
        var duration: Double
        switch settings.durationMode {
        case .fixed:
            duration = min(max(settings.fixedSeconds, AutoMixSettings.fixedRange.lowerBound), AutoMixSettings.fixedRange.upperBound)
        case .automatic:
            if let a = outgoing {
                let outro = max(0, outEnd - a.outroStart)
                var d = min(max(outro, 4), 12)
                if let b = incoming {
                    let intro = max(0, b.introEnd - inStart)
                    d = min(max((d + min(max(intro, 4), 12)) / 2, 4), 12)
                }
                duration = d
            } else {
                duration = defaultDuration
            }
        }
        duration = min(duration, outgoingDuration * 0.25, max(1, outEnd - 1))
        if let inLength { duration = min(duration, inLength * 0.3) }
        guard duration >= 1 else { return nil }

        var plan = TransitionPlan(outgoingStart: max(0, outEnd - duration), duration: duration, incomingStart: inStart)

        // Volume matching.
        if settings.volumeMatch, let a = outgoing, let b = incoming {
            let diff = a.loudnessDB - b.loudnessDB
            if diff < 0 {
                plan.incomingTrimDB = max(-maxTrimDB, diff)
            } else {
                plan.outgoingTrimDB = max(-maxTrimDB, -diff)
            }
            notes.append(String(format: "音量 %.1f→%.1f dB", a.loudnessDB, b.loudnessDB))
        }

        // Beat alignment.
        if settings.beatAlign, canStretch, let a = outgoing, let b = incoming,
           a.hasReliableBeat, b.hasReliableBeat, let bpmA = a.bpm, var bpmB = b.bpm {
            var periodB = 60 / bpmB
            let ratio = bpmB / bpmA
            if ratio > 1.88, ratio < 2.12 { bpmB /= 2; periodB *= 2 }
            if ratio > 0.47, ratio < 0.53 { bpmB *= 2; periodB /= 2 }
            let r = bpmB / bpmA
            if abs(r - 1) <= maxStretch {
                // Whole bars (4 beats of the incoming grid), at least two.
                let bar = 4 * periodB
                let bars = max(2, (duration / bar).rounded())
                var d = bars * bar
                while d > duration * 1.5 + 0.01, d - bar >= 2 * bar { d -= bar }
                let periodA = 60 / bpmA
                let ramp = d * 0.25
                var start = a.beat(atOrBefore: max(0, outEnd - d))
                if start + d > outgoingDuration { start = a.beat(atOrBefore: outgoingDuration - d) }
                let firstBeatB = b.beat(atOrAfter: inStart)
                let shift = alignedPhaseShift(ramp: ramp, rate: r, outgoingPeriod: periodA)
                plan.outgoingStart = max(0, start)
                plan.duration = d
                plan.incomingStart = firstBeatB + periodB * shift
                plan.outgoingRate = r
                plan.rateRamp = ramp
                plan.beatAligned = true
                inStart = plan.incomingStart
                notes.append(String(format: "节拍对齐 %.1f→%.1f BPM（×%.3f）", bpmA, bpmB, r))
            } else {
                notes.append(String(format: "BPM 相差过大 %.1f/%.1f，不对齐", bpmA, bpmB))
            }
        }

        plan.filterSweep = settings.filterSweep && canStretch
        if outgoing == nil || incoming == nil { notes.append("分析不可用，普通交叉淡入淡出") }
        plan.reason = notes.joined(separator: "，")
        return plan
    }

    /// Fraction of an incoming beat to start late so the beats line up once
    /// the outgoing tempo glide (1 → `rate` over `ramp` s) has finished.
    /// Derivation: outgoing beat phase after the ramp advances by
    /// ramp·(1+rate)/(2·Pa), the incoming one by ramp/Pb = ramp·rate/Pa.
    static func alignedPhaseShift(ramp: Double, rate: Double, outgoingPeriod: Double) -> Double {
        guard outgoingPeriod > 0 else { return 0 }
        let x = ramp * (1 - rate) / (2 * outgoingPeriod)
        let frac = x - x.rounded(.down)
        return frac
    }

    /// Beat phase (0…1) of the outgoing track at `elapsed` wall seconds into the transition.
    static func outgoingPhase(plan: TransitionPlan, analysis: TrackAnalysis, elapsed: Double) -> Double? {
        guard let p = analysis.beatPeriod else { return nil }
        let pos = plan.outgoingStart + Crossfade.sourceAdvance(elapsed: elapsed, ramp: plan.rateRamp, target: plan.outgoingRate)
        let x = (pos - analysis.beatOffset) / p
        return x - x.rounded(.down)
    }

    /// Beat phase (0…1) of the incoming track at `elapsed` wall seconds into the transition
    /// (`period` is the incoming grid as used by the plan).
    static func incomingPhase(plan: TransitionPlan, offset: Double, period: Double, elapsed: Double) -> Double {
        let x = (plan.incomingStart + elapsed - offset) / period
        return x - x.rounded(.down)
    }
}

// MARK: - Analysis cache bookkeeping

struct AnalysisCacheEntry: Codable, Hashable, Sendable {
    var key: String
    var size: Int64
    var lastAccess: Date
}

enum AnalysisCachePolicy {
    /// Keys to delete (least recently used first) so the total fits `limit` bytes.
    static func evictions(_ entries: [AnalysisCacheEntry], limit: Int64) -> [String] {
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > limit else { return [] }
        var out: [String] = []
        for e in entries.sorted(by: { $0.lastAccess < $1.lastAccess }) {
            guard total > limit else { break }
            total -= e.size
            out.append(e.key)
        }
        return out
    }

    /// File-system safe name for a track key.
    static func fileName(for key: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { hash = (hash ^ UInt64(b)) &* 0x100000001b3 }
        let safe = key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        return String(safe.prefix(40)) + "-" + String(hash, radix: 16) + ".json"
    }
}

// MARK: - Scheduling (when a transition is armed / fired)

/// How the outgoing tail is played during a transition.
enum AutoMixMode: String, Equatable, Sendable {
    /// AVAudioEngine on a local file: beat alignment, filter sweep, volume matching.
    case full
    /// Second AVPlayer (streams that are not on disk yet): volume crossfade only.
    case crossfade
}

/// Everything that decides whether AutoMix may run for the current song.
struct AutoMixGateInput: Equatable, Sendable {
    var enabled: Bool
    var onlyInCollections: Bool
    var isCollection: Bool
    var repeatOne: Bool
    /// A song follows this one when it ends naturally (queue / repeat all).
    var hasNextInQueue: Bool
    /// Best known length of the current song (seconds), nil when unknown.
    var duration: Double?
}

enum AutoMixGate {
    /// Shortest song AutoMix transitions out of.
    static let minimumDuration: Double = 8

    /// `nil` when AutoMix may run; otherwise why not (run log, English).
    static func blockReason(_ i: AutoMixGateInput) -> String? {
        if !i.enabled { return "AutoMix is off" }
        if i.repeatOne { return "repeat-one is on" }
        if i.onlyInCollections && !i.isCollection { return "queue is not a playlist/album (只在歌单/专辑连续播放时启用 is on)" }
        if !i.hasNextInQueue { return "no next song in the queue (end of queue, repeat off)" }
        guard let d = i.duration, d.isFinite, d > 0 else { return "song duration unknown" }
        if d <= minimumDuration { return String(format: "song too short (%.1fs)", d) }
        return nil
    }
}

enum AutoMixTiming {
    /// Seconds before the trigger point the transition is prepared
    /// (tail created and, for streams, pre-buffered at the trigger point).
    static let armLead: Double = 12
    /// Seconds before the end of the song a plan is first made.
    static let planWindow: Double = 60
    /// Shortest overlap still worth playing (a late trigger shortens the overlap).
    static let minimumOverlap: Double = 1
    /// How early (s) the periodic observer may fire the trigger.
    static let fireTolerance: Double = 0.05

    /// Best known song length: the player item's when it is finite, else the
    /// metadata / plugin one. Plugin durations that look like milliseconds
    /// (> 10 h) are converted.
    static func resolvedDuration(item: Double?, metadata: Double?) -> Double? {
        if let item, item.isFinite, item > 0 { return item }
        guard let m = metadata, m.isFinite, m > 0 else { return nil }
        return m > 36_000 ? m / 1000 : m
    }

    enum Decision: Equatable, Sendable {
        /// Nothing to do yet.
        case wait
        /// Prepare the transition now.
        case arm
        /// Start the overlap now; `overlap` is the (possibly shortened) length.
        case fire(overlap: Double)
        /// Too close to the end for any overlap.
        case missed
    }

    /// What to do at `currentTime` for a plan starting at `triggerAt` with length `planned`.
    static func decide(currentTime: Double, triggerAt: Double, planned: Double, duration: Double, armed: Bool) -> Decision {
        let remaining = duration - currentTime
        if currentTime >= triggerAt - fireTolerance {
            let overlap = min(planned, remaining)
            if overlap < minimumOverlap { return .missed }
            return armed ? .fire(overlap: overlap) : .arm
        }
        if !armed && triggerAt - currentTime <= armLead { return .arm }
        return .wait
    }
}
