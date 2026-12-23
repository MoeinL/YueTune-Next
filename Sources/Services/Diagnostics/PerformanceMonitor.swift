import Foundation
import Darwin
#if canImport(UIKit)
import UIKit
import QuartzCore
#endif

/// Samples CPU, memory, thermal state, battery, frame pacing and main-thread
/// hangs while the app is in the foreground, and writes a 性能 summary to the
/// run log when it goes to the background (and every 15 minutes in long
/// foreground sessions).
@MainActor
final class PerformanceMonitor {
    static let shared = PerformanceMonitor()

    /// Whether music is playing (sampled for the 播放 share).
    var isPlaying: () -> Bool = { false }

    private var foregroundSince: Date?
    private var cpuSamples: [Double] = []
    private var memoryPeak: UInt64 = 0
    private var playingSamples = 0
    private var sampleTimer: Timer?
    private var periodicTimer: Timer?
    private let watchdog = HangWatchdog()
    #if os(iOS)
    private var frames = FrameCounter()
    private var displayLink: CADisplayLink?
    #endif

    // MARK: Lifecycle

    func enterForeground() {
        guard foregroundSince == nil else { return }
        foregroundSince = Date()
        cpuSamples = []
        memoryPeak = 0
        playingSamples = 0
        watchdog.reset()
        watchdog.start()
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        frames = FrameCounter()
        let link = CADisplayLink(target: DisplayLinkTarget.shared, selector: #selector(DisplayLinkTarget.tick(_:)))
        DisplayLinkTarget.shared.onTick = { [weak self] link in self?.frames.record(link) }
        link.add(to: .main, forMode: .common)
        displayLink = link
        #endif
        sample()
        sampleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.sample() }
        }
        periodicTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.logSummary(reason: "定期") ; PerformanceMonitor.shared.restartWindow() }
        }
    }

    func enterBackground() {
        guard foregroundSince != nil else { return }
        logSummary(reason: "进入后台")
        stop()
    }

    private func stop() {
        foregroundSince = nil
        sampleTimer?.invalidate(); sampleTimer = nil
        periodicTimer?.invalidate(); periodicTimer = nil
        watchdog.stop()
        #if os(iOS)
        displayLink?.invalidate()
        displayLink = nil
        DisplayLinkTarget.shared.onTick = nil
        #endif
    }

    /// Starts a new measuring window without leaving the foreground.
    private func restartWindow() {
        foregroundSince = Date()
        cpuSamples = []
        memoryPeak = 0
        playingSamples = 0
        watchdog.reset()
        #if os(iOS)
        frames = FrameCounter()
        #endif
    }

    private func sample() {
        if let cpu = Self.cpuUsage() { cpuSamples.append(cpu) }
        memoryPeak = max(memoryPeak, Self.memoryFootprint())
        if isPlaying() { playingSamples += 1 }
    }

    // MARK: Summary

    private func logSummary(reason: String) {
        guard let since = foregroundSince else { return }
        sample()
        let seconds = Date().timeIntervalSince(since)
        guard seconds >= 2 else { return }
        var parts: [String] = ["摘要 前台 \(Self.duration(seconds))（\(reason)）"]
        if !cpuSamples.isEmpty {
            let avg = cpuSamples.reduce(0, +) / Double(cpuSamples.count)
            parts.append(String(format: "CPU 平均 %.0f%% 峰值 %.0f%%", avg, cpuSamples.max() ?? avg))
        }
        let memory = Self.memoryFootprint()
        parts.append("内存 \(memory / 1_048_576) MB" + (memoryPeak > memory + 8_388_608 ? "（峰值 \(memoryPeak / 1_048_576) MB）" : ""))
        let thermal = ProcessInfo.processInfo.thermalState
        parts.append("温度 \(Self.thermalTitle(thermal))")
        #if os(iOS)
        let device = UIDevice.current
        if device.batteryLevel >= 0 {
            var battery = "电量 \(Int((device.batteryLevel * 100).rounded()))%"
            switch device.batteryState {
            case .charging: battery += " 充电中"
            case .full: battery += " 已充满"
            default: break
            }
            parts.append(battery)
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { parts.append("低电量模式") }
        #endif
        let samples = max(cpuSamples.count, 1)
        parts.append("播放 \(Int((Double(playingSamples) / Double(samples) * 100).rounded()))%")
        #if os(iOS)
        if let f = frames.summary() { parts.append(f) }
        #endif
        let hangs = watchdog.snapshot()
        parts.append("主线程卡顿 \(hangs.count) 次（≥500ms \(hangs.severe) 次）最长 \(Int(hangs.longest * 1000)) ms")

        let avg = cpuSamples.isEmpty ? 0 : cpuSamples.reduce(0, +) / Double(cpuSamples.count)
        let level: LogEntry.Level = (hangs.severe > 0 || avg > 80 || thermal == .serious || thermal == .critical) ? .warn : .info
        AppLog.shared.add(level, LogCategory.performance, parts.joined(separator: " · "))
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)秒" }
        if s < 3600 { return "\(s / 60)分\(s % 60)秒" }
        return "\(s / 3600)小时\(s % 3600 / 60)分"
    }

    static func thermalTitle(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "过热"
        case .critical: return "严重过热"
        @unknown default: return "未知"
        }
    }

    // MARK: Mach probes

    /// Process CPU usage in percent of one core (sum of all threads).
    nonisolated static func cpuUsage() -> Double? {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: threads)), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var total = 0.0
        for i in 0..<Int(count) {
            var info = thread_basic_info()
            var infoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) {
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &infoCount)
                }
            }
            guard result == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 else { continue }
            total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
        }
        return total
    }

    /// Physical footprint in bytes (what jetsam counts).
    nonisolated static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }
}

/// Detects main-thread stalls: a background timer pings the main queue every
/// 100 ms and measures how long the ping waits.
final class HangWatchdog: @unchecked Sendable {
    struct Snapshot { var count: Int; var severe: Int; var longest: TimeInterval }

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var count = 0
    private var severe = 0
    private var longest: TimeInterval = 0
    private let threshold: TimeInterval = 0.25

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.ping() }
        timer = t
        t.resume()
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        timer?.cancel()
        timer = nil
        pending = false
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        count = 0; severe = 0; longest = 0
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(count: count, severe: severe, longest: longest)
    }

    private func ping() {
        lock.lock()
        if pending { lock.unlock(); return }
        pending = true
        lock.unlock()
        let sent = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let waited = CFAbsoluteTimeGetCurrent() - sent
            self.lock.lock()
            self.pending = false
            if waited >= self.threshold {
                self.count += 1
                if waited >= 0.5 { self.severe += 1 }
                self.longest = max(self.longest, waited)
            }
            self.lock.unlock()
        }
    }
}

#if os(iOS)
/// CADisplayLink retains its target; this one forwards to the monitor.
@MainActor
final class DisplayLinkTarget: NSObject {
    static let shared = DisplayLinkTarget()
    var onTick: (@MainActor (CADisplayLink) -> Void)?

    @objc func tick(_ link: CADisplayLink) { onTick?(link) }
}

/// Frame pacing from display link timestamps.
struct FrameCounter {
    private var last: CFTimeInterval?
    private var frames = 0
    private var expectedFrames = 0.0
    private var dropped = 0
    private var hitches = 0
    private var longest: CFTimeInterval = 0
    private var activeTime: CFTimeInterval = 0
    private var target = 60

    mutating func record(_ link: CADisplayLink) {
        let now = link.timestamp
        let interval = link.targetTimestamp - link.timestamp
        let expected = interval > 0 ? interval : 1.0 / 60
        target = max(target, Int((1 / expected).rounded()))
        defer { last = now }
        guard let last else { return }
        let delta = now - last
        // Gaps over 250 ms are idle periods (the run loop wasn't drawing), not drops.
        guard delta < 0.25 else { return }
        frames += 1
        activeTime += delta
        let slots = max(1, Int((delta / expected).rounded()))
        expectedFrames += Double(slots)
        if slots > 1 { dropped += slots - 1 }
        if delta > expected * 2.5 {
            hitches += 1
        }
        longest = max(longest, delta)
    }

    func summary() -> String? {
        guard frames > 30, activeTime > 0 else { return nil }
        let fps = Double(frames) / activeTime
        let dropRate = expectedFrames > 0 ? Double(dropped) / expectedFrames * 100 : 0
        return String(format: "帧率 %.0ffps（目标 %d） 掉帧 %.1f%% 卡帧 %d 次 最长 %.0fms", fps, target, dropRate, hitches, longest * 1000)
    }
}
#endif
