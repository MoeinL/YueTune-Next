import SwiftUI
#if os(iOS)
import UIKit

/// Receives background `URLSession` events (downloads that finished while
/// the app was suspended or closed).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadTransport.identifier else {
            completionHandler()
            return
        }
        DownloadManager.shared.backgroundCompletion = completionHandler
        DownloadManager.shared.bootstrap()
    }

    /// 摇一摇切换横竖屏 holds the app in one orientation.
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { OrientationController.shared.supportedMask }
    }
}
#endif

@main
struct YueTuneApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif
    @State private var library: LibraryStore
    @State private var player: PlayerService
    @State private var ui = UIState()

    init() {
        let library = LibraryStore()
        let player = PlayerService(resolver: library)
        _library = State(initialValue: library)
        _player = State(initialValue: player)
        // Online songs resolve through plugins; saved accounts are restored as plugins start.
        player.remoteResolver = PluginPlaybackResolver.shared
        player.onTrackStarted = { track in PlayHistoryStore.shared.record(track) }
        PluginManager.shared.pluginDidStart = { pluginID in
            Task { await AccountStore.shared.restoreSessions(pluginID: pluginID) }
        }
        PerformanceMonitor.shared.isPlaying = { [weak player] in player?.isPlaying ?? false }
        AppLog.shared.add(.info, LogCategory.launch, "启动 \(DiagnosticsInfo.header)")
        #if os(iOS)
        OrientationController.shared.start()
        #endif
    }

    @State private var prefs = AppPreferences.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .environment(player)
                .environment(ui)
                .preferredColorScheme(prefs.theme.colorScheme)
                .onAppear { prefs.applyTheme() }
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        #endif
        .commands {
            PlaybackCommands(player: player, ui: ui)
        }
    }
}

/// Menu bar commands (macOS) / hardware keyboard shortcuts (iPad).
@MainActor
struct PlaybackCommands: Commands {
    let player: PlayerService
    let ui: UIState

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("导入音乐…") { ui.isImporterPresented = true }
                .keyboardShortcut("o", modifiers: .command)
        }
        CommandGroup(replacing: .appSettings) {
            Button("设置…") { ui.showSettings = true }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("播放") {
            Button(player.isPlaying ? "暂停" : "播放") { player.togglePlayPause() }
                .keyboardShortcut(.return, modifiers: .command)
            Button("下一首") { player.next() }
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Button("上一首") { player.previous() }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            Divider()
            Button(player.shuffleEnabled ? "关闭随机播放" : "随机播放") { player.toggleShuffle() }
                .keyboardShortcut("s", modifiers: [.command, .option])
            Button("切换重复模式") { player.cycleRepeatMode() }
                .keyboardShortcut("r", modifiers: [.command, .option])
            Divider()
            Button(ui.showNowPlaying ? "关闭正在播放" : "显示正在播放") { ui.showNowPlaying.toggle() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(player.currentTrack == nil && !ui.showNowPlaying)
        }
    }
}
