import Foundation
import Observation

/// Cross-screen UI state (sheets, prompts, the Now Playing overlay).
@MainActor
@Observable
final class UIState {
    var showNowPlaying = false
    var isImporterPresented = false
    var showSettings = false

    /// Presents the sign-in sheet for a platform (from 主页, detail pages, settings).
    var loginSourceID: String?
    /// Presents 登录账号 (choose a platform, then sign in).
    var showLoginPicker = false

    /// Opens sign-in: straight to the platform when only one can sign in, else the picker.
    func openLogin() {
        let loginable = PluginManager.shared.platformSources.filter { $0.canLogin && $0.mode != .disabled }
        if PluginManager.shared.installedCount == 0 {
            openPluginSources()
        } else if loginable.count == 1 {
            loginSourceID = loginable[0].id
        } else {
            showLoginPicker = true
        }
    }
    /// Songs waiting for the 收藏到歌单 sheet.
    var collectTracks: [Track]?
    /// Song whose comments are shown.
    var commentsTrack: Track?
    /// Page to open when 设置 appears.
    var settingsDeepLink: SettingsDeepLink?

    func openPluginSources() {
        settingsDeepLink = .pluginSources
        showSettings = true
    }

    func openPlugins() {
        settingsDeepLink = .plugins
        showSettings = true
    }

    /// Songs waiting for the download quality choice.
    var downloadRequest: [Track]?
    /// Page to push on the visible navigation stack (from the player menu).
    var routeRequest: AppRouteRequest?

    /// Downloads online songs, asking for the quality first when 下载前选择音质 is on.
    func requestDownload(_ tracks: [Track]) {
        let online = tracks.filter(\.isRemote)
        guard !online.isEmpty else {
            PluginUI.shared.toast("本地歌曲无需下载")
            return
        }
        let downloads = DownloadManager.shared
        if downloads.askQuality {
            downloadRequest = online
        } else {
            let added = downloads.enqueue(online)
            PluginUI.shared.toast(added > 0 ? "已加入下载：\(added) 首" : "已经下载过了")
        }
    }

    /// Closes the player and opens a page in the visible tab / column.
    func open(_ route: AppRoute) {
        showNowPlaying = false
        routeRequest = AppRouteRequest(route: route)
    }

    /// Pending "new playlist" / "rename playlist" prompt.
    var playlistPrompt: PlaylistPrompt?
    var playlistPromptName = ""

    /// Tracks waiting for delete confirmation.
    var pendingDeletion: Set<UUID>?

    func promptNewPlaylist(adding trackIDs: [UUID] = []) {
        playlistPromptName = ""
        playlistPrompt = .create(trackIDs: trackIDs)
    }

    func promptRename(_ playlist: Playlist) {
        playlistPromptName = playlist.name
        playlistPrompt = .rename(playlist.id)
    }
}

enum SettingsDeepLink: Hashable {
    case pluginSources
    case plugins
}

enum PlaylistPrompt: Equatable {
    case create(trackIDs: [UUID])
    case rename(UUID)

    var title: String {
        switch self {
        case .create: return "新建歌单"
        case .rename: return "重命名歌单"
        }
    }
}

/// Navigation values used inside the library `NavigationStack`s.
struct AlbumRoute: Hashable { let id: String }
struct ArtistRoute: Hashable { let name: String }
struct PlaylistRoute: Hashable { let id: UUID }

/// Any page the app can push from outside a navigation stack.
enum AppRoute: Hashable {
    case online(OnlineRoute)
    case album(AlbumRoute)
    case artist(ArtistRoute)
    case downloads
    case downloaded
}

struct AppRouteRequest: Equatable {
    let id = UUID()
    let route: AppRoute
}

enum SidebarItem: Hashable {
    case home
    case library
    case songs
    case albums
    case artists
    case playlists
    case search
    case downloaded
    case downloads
    case recent
    case report
    case playlist(UUID)
}
