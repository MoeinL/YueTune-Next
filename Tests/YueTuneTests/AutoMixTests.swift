import XCTest
// AutoMixCore is compiled straight into the test target (see project.yml).

final class AutoMixAnalysisTests: XCTestCase {
    private let sr = AutoMixAnalyzer.preferredSampleRate

    /// Click track: short decaying noise bursts on every beat over a quiet sine bed.
    private func clickTrack(bpm: Double, seconds: Double, offset: Double = 0, amplitude: Float = 0.8,
                            leadingSilence: Double = 0, trailingSilence: Double = 0) -> [Float] {
        let total = Int((leadingSilence + seconds + trailingSilence) * sr)
        var out = [Float](repeating: 0, count: total)
        var rng = SystemRandomNumberGenerator()
        let period = 60 / bpm
        let start = Int(leadingSilence * sr), end = Int((leadingSilence + seconds) * sr)
        for i in start..<end {
            out[i] = 0.05 * Float(sin(2 * .pi * 220 * Double(i) / sr))
        }
        var t = leadingSilence + offset
        while t < leadingSilence + seconds {
            let s = Int(t * sr)
            for j in 0..<Int(0.03 * sr) where s + j < end {
                let env = Float(exp(-Double(j) / (0.006 * sr)))
                out[s + j] += amplitude * env * Float.random(in: -1...1, using: &rng)
            }
            t += period
        }
        return out
    }

    private func sine(amplitude: Float, seconds: Double, freq: Double = 440) -> [Float] {
        (0..<Int(seconds * sr)).map { amplitude * Float(sin(2 * .pi * freq * Double($0) / sr)) }
    }

    func testLoudnessOfSineMatchesRMS() {
        let a = AutoMixAnalyzer.analyze(samples: sine(amplitude: 0.5, seconds: 8), sampleRate: sr)
        // RMS of a sine = A/√2 → 20·log10(0.3536) = -9.03 dBFS.
        XCTAssertEqual(a.loudnessDB, -9.03, accuracy: 0.3)
        XCTAssertEqual(a.peakDB, 20 * log10(0.5), accuracy: 0.2)
        let quiet = AutoMixAnalyzer.analyze(samples: sine(amplitude: 0.05, seconds: 8), sampleRate: sr)
        XCTAssertEqual(a.loudnessDB - quiet.loudnessDB, 20, accuracy: 0.5)
    }

    func testGatingIgnoresSilence() {
        // Half silence, half tone: gated loudness is the tone's.
        let samples = [Float](repeating: 0, count: Int(6 * sr)) + sine(amplitude: 0.5, seconds: 6)
        let a = AutoMixAnalyzer.analyze(samples: samples, sampleRate: sr)
        XCTAssertEqual(a.loudnessDB, -9.03, accuracy: 0.5)
    }

    func testBPMOfClickTracks() {
        for bpm in [90.0, 120.0, 128.0, 140.0] {
            let a = AutoMixAnalyzer.analyze(samples: clickTrack(bpm: bpm, seconds: 30), sampleRate: sr)
            guard let found = a.bpm else { return XCTFail("no tempo for \(bpm)") }
            XCTAssertEqual(found, bpm, accuracy: bpm * 0.015, "tempo \(bpm)")
            XCTAssertTrue(a.hasReliableBeat, "confidence \(a.bpmConfidence) for \(bpm)")
        }
    }

    func testBeatPhase() {
        let a = AutoMixAnalyzer.analyze(samples: clickTrack(bpm: 120, seconds: 30, offset: 0.2), sampleRate: sr)
        guard let p = a.beatPeriod else { return XCTFail("no tempo") }
        // Distance of the detected grid to the true one (mod one period).
        var d = (a.beatOffset - 0.2).truncatingRemainder(dividingBy: p)
        if d < 0 { d += p }
        XCTAssertLessThan(min(d, p - d), 0.03)
    }

    func testNoTempoInSteadyTone() {
        let a = AutoMixAnalyzer.analyze(samples: sine(amplitude: 0.3, seconds: 10), sampleRate: sr)
        XCTAssertFalse(a.hasReliableBeat)
    }

    func testSilenceTrimmingAndRegions() {
        let samples = clickTrack(bpm: 120, seconds: 40, leadingSilence: 2, trailingSilence: 3)
        let a = AutoMixAnalyzer.analyze(samples: samples, sampleRate: sr)
        XCTAssertEqual(a.audioStart, 2, accuracy: 0.1)
        XCTAssertEqual(a.audioEnd, 42, accuracy: 0.15)
        XCTAssertEqual(a.duration, 45, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(a.introEnd, a.audioStart)
        XCTAssertLessThanOrEqual(a.outroStart, a.audioEnd)
    }

    func testFadeOutroDetected() {
        // 30 s at full level, then a 10 s linear fade.
        var s = sine(amplitude: 0.5, seconds: 40)
        let fadeStart = Int(30 * sr)
        for i in fadeStart..<s.count { s[i] *= Float(1 - Double(i - fadeStart) / Double(s.count - fadeStart)) }
        let a = AutoMixAnalyzer.analyze(samples: s, sampleRate: sr)
        // -6 dB is reached halfway through the fade (amplitude 0.5).
        XCTAssertEqual(a.outroStart, 35, accuracy: 1.5)
    }

    func testFadeInIntroDetected() {
        var s = sine(amplitude: 0.5, seconds: 40)
        let fade = Int(8 * sr)
        for i in 0..<fade { s[i] *= Float(Double(i) / Double(fade)) }
        let a = AutoMixAnalyzer.analyze(samples: s, sampleRate: sr)
        XCTAssertEqual(a.introEnd, 4, accuracy: 1.5)
    }
}

final class CrossfadeMathTests: XCTestCase {
    func testEqualPowerKeepsConstantPower() {
        for i in 0...20 {
            let x = Double(i) / 20
            let g = Crossfade.equalPower(x)
            XCTAssertEqual(g.out * g.out + g.in * g.in, 1, accuracy: 1e-9)
        }
        XCTAssertEqual(Crossfade.equalPower(0).out, 1, accuracy: 1e-12)
        XCTAssertEqual(Crossfade.equalPower(1).in, 1, accuracy: 1e-12)
        XCTAssertEqual(Crossfade.equalPower(0.5).out, sqrt(0.5), accuracy: 1e-9)
        // Clamped outside 0…1.
        XCTAssertEqual(Crossfade.equalPower(-1).out, 1, accuracy: 1e-12)
        XCTAssertEqual(Crossfade.equalPower(2).in, 1, accuracy: 1e-12)
    }

    func testTrimsAndDecibels() {
        XCTAssertEqual(Crossfade.dbToLinear(-6), 0.501, accuracy: 0.001)
        XCTAssertEqual(Crossfade.linearToDB(0.5), -6.02, accuracy: 0.01)
        XCTAssertEqual(Crossfade.outgoingGain(0, trimDB: -6), 1, accuracy: 1e-9)
        XCTAssertEqual(Crossfade.outgoingGain(1, trimDB: -6), 0, accuracy: 1e-9)
        XCTAssertEqual(Crossfade.incomingGain(1, trimDB: -6), 0.501, accuracy: 0.001)
        XCTAssertEqual(Crossfade.recoveryGain(0, fromDB: -6), 0.501, accuracy: 0.001)
        XCTAssertEqual(Crossfade.recoveryGain(1, fromDB: -6), 1, accuracy: 1e-9)
    }

    func testSweepIsMonotonic() {
        var last = 0.0
        for i in 0...10 {
            let f = Crossfade.sweepCutoff(Double(i) / 10)
            XCTAssertGreaterThan(f, last)
            last = f
        }
        XCTAssertEqual(Crossfade.sweepCutoff(0), 20, accuracy: 1e-9)
        XCTAssertEqual(Crossfade.sweepCutoff(1), 1200, accuracy: 1e-6)
    }

    func testRateGlideAndSourceAdvance() {
        XCTAssertEqual(Crossfade.rate(elapsed: 0, ramp: 2, target: 1.04), 1, accuracy: 1e-12)
        XCTAssertEqual(Crossfade.rate(elapsed: 1, ramp: 2, target: 1.04), 1.02, accuracy: 1e-12)
        XCTAssertEqual(Crossfade.rate(elapsed: 5, ramp: 2, target: 1.04), 1.04, accuracy: 1e-12)
        // Numeric integral of the rate equals the closed form.
        var sum = 0.0
        let dt = 0.0005
        var t = 0.0
        while t < 6 - 1e-9 { sum += Crossfade.rate(elapsed: t + dt / 2, ramp: 2, target: 1.04) * dt; t += dt }
        XCTAssertEqual(Crossfade.sourceAdvance(elapsed: 6, ramp: 2, target: 1.04), sum, accuracy: 1e-6)
        XCTAssertEqual(Crossfade.sourceAdvance(elapsed: 1, ramp: 2, target: 1.04), 1.01, accuracy: 1e-9)
    }
}

final class TransitionPlannerTests: XCTestCase {
    private func analysis(duration: Double = 200, loudness: Double = -10, bpm: Double? = 120, offset: Double = 0,
                          start: Double = 0, end: Double? = nil, introEnd: Double = 10, outroStart: Double? = nil) -> TrackAnalysis {
        TrackAnalysis(duration: duration, loudnessDB: loudness, peakDB: -1, bpm: bpm, bpmConfidence: bpm == nil ? 0 : 0.8,
                      beatOffset: offset, audioStart: start, audioEnd: end ?? duration, introEnd: introEnd,
                      outroStart: outroStart ?? (end ?? duration) - 10)
    }

    func testFallbackWithoutAnalysis() throws {
        let plan = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: nil, incoming: nil,
                                                        incomingDuration: 180, settings: AutoMixSettings()))
        XCTAssertEqual(plan.duration, TransitionPlanner.defaultDuration)
        XCTAssertEqual(plan.outgoingStart, 194, accuracy: 1e-9)
        XCTAssertEqual(plan.incomingStart, 0)
        XCTAssertFalse(plan.beatAligned)
        XCTAssertEqual(plan.outgoingRate, 1)
    }

    func testFixedDurationAndShortTracks() throws {
        var s = AutoMixSettings()
        s.durationMode = .fixed
        s.fixedSeconds = 10
        let plan = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: nil, incoming: nil, incomingDuration: nil, settings: s))
        XCTAssertEqual(plan.duration, 10)
        // Never more than a quarter of the outgoing song.
        let short = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 20, outgoing: nil, incoming: nil, incomingDuration: nil, settings: s))
        XCTAssertEqual(short.duration, 5, accuracy: 1e-9)
        XCTAssertNil(TransitionPlanner.plan(outgoingDuration: 3, outgoing: nil, incoming: nil, incomingDuration: nil, settings: s))
    }

    func testSkipsSilence() throws {
        var s = AutoMixSettings()
        s.beatAlign = false
        let out = analysis(duration: 200, bpm: nil, end: 195, outroStart: 187)
        let inc = analysis(duration: 180, bpm: nil, start: 1.5, introEnd: 9.5)
        let plan = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: out, incoming: inc, incomingDuration: 180, settings: s))
        XCTAssertEqual(plan.outgoingStart + plan.duration, 195, accuracy: 1e-9)
        XCTAssertEqual(plan.incomingStart, 1.5)
        s.skipSilence = false
        let raw = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: out, incoming: inc, incomingDuration: 180, settings: s))
        XCTAssertEqual(raw.outgoingStart + raw.duration, 200, accuracy: 1e-9)
        XCTAssertEqual(raw.incomingStart, 0)
    }

    func testAutomaticDurationFollowsOutroAndIntro() throws {
        var s = AutoMixSettings()
        s.beatAlign = false
        let out = analysis(bpm: nil, outroStart: 190) // 10 s outro
        let inc = analysis(bpm: nil, introEnd: 6)     // 6 s intro
        let plan = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: out, incoming: inc, incomingDuration: 200, settings: s))
        XCTAssertEqual(plan.duration, 8, accuracy: 1e-9)
    }

    func testVolumeMatchAttenuatesLouderSide() throws {
        var s = AutoMixSettings()
        s.beatAlign = false
        let quietOut = analysis(loudness: -14, bpm: nil)
        let loudIn = analysis(loudness: -8, bpm: nil)
        let p1 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: quietOut, incoming: loudIn, incomingDuration: 200, settings: s))
        XCTAssertEqual(p1.incomingTrimDB, -6, accuracy: 1e-9)
        XCTAssertEqual(p1.outgoingTrimDB, 0)
        let p2 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: loudIn, incoming: quietOut, incomingDuration: 200, settings: s))
        XCTAssertEqual(p2.outgoingTrimDB, -6, accuracy: 1e-9)
        XCTAssertEqual(p2.incomingTrimDB, 0)
        // Clamped.
        let p3 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: analysis(loudness: -30, bpm: nil),
                                                      incoming: analysis(loudness: -5, bpm: nil), incomingDuration: 200, settings: s))
        XCTAssertEqual(p3.incomingTrimDB, -TransitionPlanner.maxTrimDB)
        s.volumeMatch = false
        let p4 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: quietOut, incoming: loudIn, incomingDuration: 200, settings: s))
        XCTAssertEqual(p4.incomingTrimDB, 0)
    }

    func testBeatAlignedPlanLinesUpBeats() throws {
        let out = analysis(bpm: 124, offset: 0.13)
        let inc = analysis(duration: 210, bpm: 128, offset: 0.31, start: 0.2)
        let plan = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: out, incoming: inc, incomingDuration: 210, settings: AutoMixSettings()))
        XCTAssertTrue(plan.beatAligned)
        XCTAssertEqual(plan.outgoingRate, 128.0 / 124.0, accuracy: 1e-9)
        // Starts on an outgoing beat.
        let pa = 60.0 / 124
        let k = (plan.outgoingStart - 0.13) / pa
        XCTAssertEqual(k, k.rounded(), accuracy: 1e-6)
        // Whole bars of the incoming grid.
        let bar = 4 * 60.0 / 128
        XCTAssertEqual(plan.duration / bar, (plan.duration / bar).rounded(), accuracy: 1e-9)
        XCTAssertLessThanOrEqual(plan.outgoingStart + plan.duration, 200 + 1e-9)
        // After the tempo glide the two grids stay in phase until the end.
        for elapsed in [plan.rateRamp, plan.rateRamp + 1.3, plan.duration] {
            let po = try XCTUnwrap(TransitionPlanner.outgoingPhase(plan: plan, analysis: out, elapsed: elapsed))
            let pi = TransitionPlanner.incomingPhase(plan: plan, offset: 0.31, period: 60.0 / 128, elapsed: elapsed)
            var d = abs(po - pi)
            d = min(d, 1 - d)
            XCTAssertLessThan(d, 1e-6, "phase at \(elapsed)")
        }
    }

    func testBeatAlignSkippedWhenTemposFarApartOrUnreliable() throws {
        let p1 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: analysis(bpm: 100), incoming: analysis(bpm: 120),
                                                      incomingDuration: 200, settings: AutoMixSettings()))
        XCTAssertFalse(p1.beatAligned)
        XCTAssertEqual(p1.outgoingRate, 1)
        var weak = analysis(bpm: 121)
        weak.bpmConfidence = 0.05
        let p2 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: analysis(bpm: 120), incoming: weak,
                                                      incomingDuration: 200, settings: AutoMixSettings()))
        XCTAssertFalse(p2.beatAligned)
        // Half / double time folds onto the same grid.
        let p3 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: analysis(bpm: 70), incoming: analysis(bpm: 142),
                                                      incomingDuration: 200, settings: AutoMixSettings()))
        XCTAssertTrue(p3.beatAligned)
        XCTAssertEqual(p3.outgoingRate, 71.0 / 70.0, accuracy: 1e-9)
        // No stretching available (stream fallback): no alignment.
        let p4 = try XCTUnwrap(TransitionPlanner.plan(outgoingDuration: 200, outgoing: analysis(bpm: 120), incoming: analysis(bpm: 122),
                                                      incomingDuration: 200, settings: AutoMixSettings(), canStretch: false))
        XCTAssertFalse(p4.beatAligned)
        XCTAssertFalse(p4.filterSweep)
    }

    func testBeatGridHelpers() {
        let a = analysis(bpm: 120, offset: 0.1)
        XCTAssertEqual(a.beat(atOrBefore: 1.0), 0.6, accuracy: 1e-9)
        XCTAssertEqual(a.beat(atOrAfter: 1.0), 1.1, accuracy: 1e-9)
        XCTAssertEqual(a.beat(atOrBefore: 1.1), 1.1, accuracy: 1e-9)
        XCTAssertEqual(a.beat(atOrAfter: 0), 0.1, accuracy: 1e-9)
    }

    func testCacheEvictionIsLRU() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            AnalysisCacheEntry(key: "a", size: 400, lastAccess: base.addingTimeInterval(30)),
            AnalysisCacheEntry(key: "b", size: 400, lastAccess: base.addingTimeInterval(10)),
            AnalysisCacheEntry(key: "c", size: 400, lastAccess: base.addingTimeInterval(20)),
        ]
        XCTAssertEqual(AnalysisCachePolicy.evictions(entries, limit: 1000), ["b"])
        XCTAssertEqual(AnalysisCachePolicy.evictions(entries, limit: 500), ["b", "c"])
        XCTAssertEqual(AnalysisCachePolicy.evictions(entries, limit: 2000), [])
        XCTAssertNotEqual(AnalysisCachePolicy.fileName(for: "r:wy:1"), AnalysisCachePolicy.fileName(for: "r:wy_1"))
        XCTAssertTrue(AnalysisCachePolicy.fileName(for: "l:歌|人|专辑").hasSuffix(".json"))
    }
}

final class AutoMixSchedulingTests: XCTestCase {
    private func gate(enabled: Bool = true, only: Bool = false, collection: Bool = false, repeatOne: Bool = false,
                      next: Bool = true, duration: Double? = 200) -> String? {
        AutoMixGate.blockReason(AutoMixGateInput(enabled: enabled, onlyInCollections: only, isCollection: collection,
                                                 repeatOne: repeatOne, hasNextInQueue: next, duration: duration))
    }

    func testGateAllowsOrdinaryQueues() {
        XCTAssertNil(gate())
        // 只在歌单/专辑 off: search results / single songs still mix.
        XCTAssertNil(gate(only: false, collection: false))
        XCTAssertNil(gate(only: true, collection: true))
    }

    func testGateBlocksWithReasons() {
        XCTAssertNotNil(gate(enabled: false))
        XCTAssertNotNil(gate(repeatOne: true))
        XCTAssertNotNil(gate(only: true, collection: false))
        XCTAssertNotNil(gate(next: false))
        XCTAssertNotNil(gate(duration: nil))
        XCTAssertNotNil(gate(duration: .nan))
        XCTAssertNotNil(gate(duration: 6))
    }

    func testResolvedDurationPrefersFiniteItemDuration() {
        XCTAssertEqual(AutoMixTiming.resolvedDuration(item: 241.5, metadata: 240), 241.5)
        // Streams: indefinite / NaN item duration falls back to metadata.
        XCTAssertEqual(AutoMixTiming.resolvedDuration(item: .nan, metadata: 240), 240)
        XCTAssertEqual(AutoMixTiming.resolvedDuration(item: .infinity, metadata: 240), 240)
        XCTAssertEqual(AutoMixTiming.resolvedDuration(item: nil, metadata: 240), 240)
        // Millisecond plugin durations are converted.
        XCTAssertEqual(AutoMixTiming.resolvedDuration(item: nil, metadata: 240_000), 240)
        XCTAssertNil(AutoMixTiming.resolvedDuration(item: 0, metadata: 0))
        XCTAssertNil(AutoMixTiming.resolvedDuration(item: nil, metadata: nil))
    }

    func testStreamWithoutAnalysisGetsPlainCrossfadeBeforeTheEnd() {
        var s = AutoMixSettings()
        s.enabled = true
        let plan = TransitionPlanner.plan(outgoingDuration: 200, outgoing: nil, incoming: nil,
                                          incomingDuration: nil, settings: s, canStretch: false)
        XCTAssertNotNil(plan)
        XCTAssertEqual(plan!.duration, TransitionPlanner.defaultDuration, accuracy: 0.001)
        XCTAssertEqual(plan!.outgoingStart, 200 - TransitionPlanner.defaultDuration, accuracy: 0.001)
        XCTAssertFalse(plan!.filterSweep)
        XCTAssertFalse(plan!.beatAligned)
        s.durationMode = .fixed
        s.fixedSeconds = 10
        let fixed = TransitionPlanner.plan(outgoingDuration: 200, outgoing: nil, incoming: nil,
                                           incomingDuration: 180, settings: s, canStretch: false)!
        XCTAssertEqual(fixed.outgoingStart, 190, accuracy: 0.001)
        XCTAssertEqual(fixed.duration, 10, accuracy: 0.001)
    }

    func testTriggerDecisions() {
        // 200 s song, trigger at 194 s, 6 s overlap.
        func d(_ t: Double, armed: Bool) -> AutoMixTiming.Decision {
            AutoMixTiming.decide(currentTime: t, triggerAt: 194, planned: 6, duration: 200, armed: armed)
        }
        XCTAssertEqual(d(100, armed: false), .wait)
        XCTAssertEqual(d(194 - AutoMixTiming.armLead - 0.5, armed: false), .wait)
        XCTAssertEqual(d(194 - AutoMixTiming.armLead + 0.5, armed: false), .arm)
        XCTAssertEqual(d(190, armed: true), .wait)
        XCTAssertEqual(d(193.97, armed: true), .fire(overlap: 6))
        if case .fire(let overlap) = d(194.1, armed: true) {
            XCTAssertEqual(overlap, 5.9, accuracy: 0.001)
        } else {
            XCTFail("expected fire just after the trigger")
        }
        // Not armed yet at the trigger (e.g. preview seek): arm first, fire on the next tick.
        XCTAssertEqual(d(195, armed: false), .arm)
        // Late trigger shortens the overlap.
        XCTAssertEqual(d(197, armed: true), .fire(overlap: 3))
        // Too late for any overlap.
        XCTAssertEqual(d(199.5, armed: true), .missed)
        XCTAssertEqual(d(199.5, armed: false), .missed)
    }

    func testPreviewJumpLandsBeforeTrigger() {
        // 试听过渡 jumps to end − 15 s: the default plan must still be ahead, and armed at once.
        var s = AutoMixSettings()
        s.enabled = true
        for total in [30.0, 95.0, 240.0, 600.0] {
            let plan = TransitionPlanner.plan(outgoingDuration: total, outgoing: nil, incoming: nil,
                                              incomingDuration: 200, settings: s, canStretch: false)!
            let at = total - 15
            XCTAssertLessThan(at, plan.outgoingStart, "total \(total)")
            XCTAssertEqual(AutoMixTiming.decide(currentTime: at, triggerAt: plan.outgoingStart, planned: plan.duration,
                                                duration: total, armed: false), .arm, "total \(total)")
        }
    }
}
