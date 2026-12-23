import SwiftUI
import Observation
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum AppTheme: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

extension Notification.Name {
    /// The audio session options (允许与其他应用同时播放) changed.
    static let audioSessionPreferencesChanged = Notification.Name("yuetune.audioSessionPreferencesChanged")
    /// The device was shaken (iOS).
    static let deviceDidShake = Notification.Name("yuetune.deviceDidShake")
}

/// 设置 → 通用.
@MainActor
@Observable
final class AppPreferences {
    static let shared = AppPreferences()

    enum Key {
        static let theme = "general.theme"
        static let keepAwake = "general.keepScreenOnInPlayer"
        static let mixWithOthers = "general.mixWithOthers"
        static let shakeToRotate = "general.shakeToRotate"
        static let animatedArtwork = "general.animatedArtwork"
        static let all = [theme, keepAwake, mixWithOthers, shakeToRotate, animatedArtwork]
    }

    var theme: AppTheme {
        didSet {
            guard theme != oldValue else { return }
            UserDefaults.standard.set(theme.rawValue, forKey: Key.theme)
            log("主题", theme.title)
            applyTheme()
        }
    }

    var keepScreenOnInPlayer: Bool {
        didSet {
            guard keepScreenOnInPlayer != oldValue else { return }
            UserDefaults.standard.set(keepScreenOnInPlayer, forKey: Key.keepAwake)
            log("播放页常亮", keepScreenOnInPlayer)
            IdleTimer.refresh()
        }
    }

    var mixWithOthers: Bool {
        didSet {
            guard mixWithOthers != oldValue else { return }
            UserDefaults.standard.set(mixWithOthers, forKey: Key.mixWithOthers)
            log("允许与其他应用同时播放", mixWithOthers)
            NotificationCenter.default.post(name: .audioSessionPreferencesChanged, object: nil)
        }
    }

    var shakeToRotate: Bool {
        didSet {
            guard shakeToRotate != oldValue else { return }
            UserDefaults.standard.set(shakeToRotate, forKey: Key.shakeToRotate)
            log("摇一摇切换横竖屏", shakeToRotate)
            #if os(iOS)
            if !shakeToRotate { OrientationController.shared.release() }
            #endif
        }
    }

    var animatedArtwork: Bool {
        didSet {
            guard animatedArtwork != oldValue else { return }
            UserDefaults.standard.set(animatedArtwork, forKey: Key.animatedArtwork)
            log("动态封面", animatedArtwork)
        }
    }

    private init() {
        let d = UserDefaults.standard
        theme = AppTheme(rawValue: d.string(forKey: Key.theme) ?? "") ?? .system
        keepScreenOnInPlayer = d.bool(forKey: Key.keepAwake)
        mixWithOthers = d.bool(forKey: Key.mixWithOthers)
        shakeToRotate = d.bool(forKey: Key.shakeToRotate)
        animatedArtwork = d.bool(forKey: Key.animatedArtwork)
    }

    /// Re-reads values written by sync.
    func reloadFromDefaults() {
        let d = UserDefaults.standard
        theme = AppTheme(rawValue: d.string(forKey: Key.theme) ?? "") ?? .system
        keepScreenOnInPlayer = d.bool(forKey: Key.keepAwake)
        mixWithOthers = d.bool(forKey: Key.mixWithOthers)
        shakeToRotate = d.bool(forKey: Key.shakeToRotate)
        animatedArtwork = d.bool(forKey: Key.animatedArtwork)
    }

    private func log(_ name: String, _ value: Bool) { log(name, value ? "开启" : "关闭") }

    private func log(_ name: String, _ value: String) {
        AppLog.shared.add(.info, LogCategory.settings, "\(name)：\(value)")
    }

    /// Applies 主题 to every window (sheets included).
    func applyTheme() {
        #if canImport(UIKit)
        let style: UIUserInterfaceStyle = theme == .light ? .light : theme == .dark ? .dark : .unspecified
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows { window.overrideUserInterfaceStyle = style }
        }
        #elseif canImport(AppKit)
        switch theme {
        case .system: NSApp?.appearance = nil
        case .light: NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
        #endif
    }
}

// MARK: - 播放页常亮

@MainActor
enum IdleTimer {
    /// Whether the player page is on screen.
    static var playerVisible = false {
        didSet { refresh() }
    }

    static func refresh() {
        #if os(iOS)
        let disable = playerVisible && AppPreferences.shared.keepScreenOnInPlayer
        if UIApplication.shared.isIdleTimerDisabled != disable {
            UIApplication.shared.isIdleTimerDisabled = disable
        }
        #endif
    }
}

// MARK: - 摇一摇切换横竖屏

#if os(iOS)
extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: .deviceDidShake, object: nil)
        }
        super.motionEnded(motion, with: event)
    }
}

/// Forces portrait / landscape on shake, also when the system orientation lock is on.
@MainActor
final class OrientationController {
    static let shared = OrientationController()

    /// Orientation the app is held in (nil = whatever the device allows).
    private(set) var forcedMask: UIInterfaceOrientationMask?
    private var observer: NSObjectProtocol?
    private var lastShake = Date.distantPast

    var supportedMask: UIInterfaceOrientationMask {
        if let forcedMask { return forcedMask }
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .deviceDidShake, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { OrientationController.shared.handleShake() }
        }
    }

    private var activeScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    private func handleShake() {
        guard AppPreferences.shared.shakeToRotate, let scene = activeScene else { return }
        guard Date().timeIntervalSince(lastShake) > 1.0 else { return }
        lastShake = Date()
        let toLandscape = !scene.interfaceOrientation.isLandscape
        let target: UIInterfaceOrientationMask = toLandscape ? .landscapeRight : .portrait
        forcedMask = target
        update(scene, to: target)
        AppLog.shared.add(.info, LogCategory.interface, "摇一摇切换到\(toLandscape ? "横屏" : "竖屏")")
    }

    func release() {
        guard forcedMask != nil else { return }
        forcedMask = nil
        if let scene = activeScene {
            scene.windows.first { $0.isKeyWindow }?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private func update(_ scene: UIWindowScene, to mask: UIInterfaceOrientationMask) {
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            AppLog.log(.warn, LogCategory.interface, "切换横竖屏失败：\(error.localizedDescription)")
        }
    }
}
#endif
