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

enum SidebarItem: Hashable {
    case home
    case songs
    case albums
    case artists
    case playlists
    case search
    case playlist(UUID)
}
