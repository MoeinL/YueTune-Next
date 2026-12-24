import SwiftUI

/// Chooses the library layout, hosts the Now Playing overlay and global
/// sheets/alerts (import, playlist naming, delete confirmation, errors).
@MainActor
struct RootView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerService.self) private var player
    @Environment(UIState.self) private var ui
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        @Bindable var ui = ui
        ZStack {
            libraryLayout
                .overlay(alignment: .top) { ImportProgressBanner() }
                .pluginUIPresenter(level: 0)

            if ui.showNowPlaying {
                NowPlayingView()
                    .transition(.move(edge: .bottom))
                    .zIndex(1)
            }
        }
        .overlay { PluginToastOverlay() }
        .animation(.spring(response: 0.45, dampingFraction: 0.9), value: ui.showNowPlaying)
        .downloadQualityDialog()
        .sheet(isPresented: $ui.showSettings) {
            SettingsView()
                .environment(library)
                .environment(player)
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 640)
                #endif
        }
        .sheet(item: Binding(get: { ui.loginSourceID.map(LoginTarget.init) }, set: { ui.loginSourceID = $0?.id })) { target in
            NavigationStack {
                LoginView(sourceID: target.id, onFinished: { ui.loginSourceID = nil })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { ui.loginSourceID = nil } }
                    }
            }
            .pluginUIPresenter(level: 1)
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 540)
            #endif
        }
        .sheet(isPresented: $ui.showLoginPicker) {
            LoginPlatformPicker()
        }
        .sheet(item: Binding(get: { ui.collectTracks.map(CollectTarget.init) }, set: { ui.collectTracks = $0?.tracks })) { target in
            CollectSheet(tracks: target.tracks)
                .environment(library)
        }
        .sheet(item: Binding(get: { ui.commentsTrack }, set: { ui.commentsTrack = $0 })) { track in
            CommentsView(track: track)
                .environment(ui)
                .environment(player)
                .environment(library)
        }
        .task {
            DownloadManager.shared.bootstrap()
            await PluginManager.shared.bootstrap()
            await LXSourceManager.shared.bootstrap()
            SyncManager.shared.attach(library: library)
            await SyncManager.shared.autoSyncIfNeeded()
            await UpdateChecker.shared.checkIfDue()
        }
        .onChange(of: scenePhase) { old, phase in
            switch phase {
            case .active:
                if AppLifecycle.wasBackground {
                    AppLifecycle.wasBackground = false
                    AppLog.shared.add(.info, LogCategory.playback, "app foreground \(player.stateSummary)")
                }
                PerformanceMonitor.shared.enterForeground()
                AppPreferences.shared.applyTheme()
                Task {
                    await SyncManager.shared.autoSyncIfNeeded()
                    await UpdateChecker.shared.checkIfDue()
                }
            case .background:
                AppLifecycle.wasBackground = true
                player.checkpointListening()
                player.saveSession()
                PerformanceMonitor.shared.enterBackground()
                AppLog.shared.add(.info, LogCategory.playback, "app background \(player.stateSummary)")
                AppLog.shared.flush()
            default:
                break
            }
        }
        .onChange(of: player.errorMessage) { _, message in
            if let message { AppLog.shared.add(.info, LogCategory.interface, "提示：\(message)") }
        }
        .onChange(of: library.lastError) { _, message in
            if let message { AppLog.shared.add(.warn, LogCategory.interface, "提示：\(message)") }
        }
        .fileImporter(
            isPresented: $ui.isImporterPresented,
            allowedContentTypes: LibraryStore.importableTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await library.importItems(at: urls) }
            case .failure(let error):
                library.lastError = error.localizedDescription
            }
        }
        .alert(ui.playlistPrompt?.title ?? "", isPresented: playlistPromptBinding) {
            TextField("歌单名称", text: $ui.playlistPromptName)
            Button("取消", role: .cancel) { ui.playlistPrompt = nil }
            Button("好") { commitPlaylistPrompt() }
        }
        .confirmationDialog("从资料库中删除？", isPresented: deletionBinding, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let ids = ui.pendingDeletion {
                    player.handleRemovedTracks(ids)
                    library.removeTracks(ids)
                }
                ui.pendingDeletion = nil
            }
            Button("取消", role: .cancel) { ui.pendingDeletion = nil }
        } message: {
            Text("只会从 YueTune 中移除，不会删除原始文件。")
        }
        .alert("提示", isPresented: errorBinding) {
            Button("好", role: .cancel) {
                library.lastError = nil
                player.errorMessage = nil
            }
        } message: {
            Text(library.lastError ?? player.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var libraryLayout: some View {
        #if os(iOS)
        if horizontalSizeClass == .compact {
            PhoneShell()
        } else {
            SplitLibraryView()
        }
        #else
        SplitLibraryView()
        #endif
    }

    // MARK: - Bindings

    private var playlistPromptBinding: Binding<Bool> {
        Binding(
            get: { ui.playlistPrompt != nil },
            set: { if !$0 { ui.playlistPrompt = nil } }
        )
    }

    private var deletionBinding: Binding<Bool> {
        Binding(
            get: { ui.pendingDeletion != nil },
            set: { if !$0 { ui.pendingDeletion = nil } }
        )
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { library.lastError != nil || player.errorMessage != nil },
            set: { if !$0 { library.lastError = nil; player.errorMessage = nil } }
        )
    }

    private func commitPlaylistPrompt() {
        guard let prompt = ui.playlistPrompt else { return }
        switch prompt {
        case .create(let trackIDs):
            library.createPlaylist(named: ui.playlistPromptName, trackIDs: trackIDs)
        case .rename(let id):
            library.renamePlaylist(id, to: ui.playlistPromptName)
        }
        ui.playlistPrompt = nil
    }
}

private struct LoginTarget: Identifiable {
    let id: String
}

private struct CollectTarget: Identifiable {
    let tracks: [Track]
    var id: String { tracks.map(\.id.uuidString).joined(separator: ",") }
}

/// Small banner shown while files are being imported.
@MainActor
struct ImportProgressBanner: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        if library.isImporting {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(library.importTotal > 0
                     ? "正在导入 \(library.importCompleted)/\(library.importTotal)"
                     : "正在扫描文件…")
                    .font(.footnote.weight(.medium))
                    .monospacedDigit()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 6, y: 2)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

@MainActor
enum AppLifecycle {
    /// True until the first activation and after every trip to the background.
    static var wasBackground = true
}
