import Foundation
import AVFoundation

/// Wraps `AVAudioSession` (iOS) for background playback, interruptions and
/// route changes. On macOS there is no audio session and this is a no-op.
@MainActor
final class AudioSessionManager {

    /// Another app/call took the audio session.
    var onInterruptionBegan: (() -> Void)?
    /// The interruption ended; the flag says whether the system suggests resuming.
    var onInterruptionEnded: ((_ shouldResume: Bool) -> Void)?
    /// Headphones were unplugged / Bluetooth disconnected.
    var onOutputDeviceLost: (() -> Void)?

    private var observers: [NSObjectProtocol] = []
    private var isConfigured = false

    init() {
        #if os(iOS)
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleInterruption(typeValue: typeValue, optionsValue: optionsValue)
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                self?.handleRouteChange(reasonValue: reasonValue)
            }
        })
        #endif
    }

    /// Sets the playback category. Safe to call repeatedly.
    func configure() {
        #if os(iOS)
        guard !isConfigured else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
            isConfigured = true
        } catch {
            print("[AudioSession] setCategory failed: \(error)")
        }
        #endif
    }

    func activate() {
        #if os(iOS)
        configure()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("[AudioSession] setActive failed: \(error)")
        }
        #endif
    }

    #if os(iOS)
    private func handleInterruption(typeValue: UInt?, optionsValue: UInt?) {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            onInterruptionBegan?()
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue ?? 0)
            onInterruptionEnded?(options.contains(.shouldResume))
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonValue: UInt?) {
        guard let reasonValue, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
        if reason == .oldDeviceUnavailable {
            onOutputDeviceLost?()
        }
    }
    #endif
}
