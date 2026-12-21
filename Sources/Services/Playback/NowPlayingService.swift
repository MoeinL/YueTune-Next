import Foundation
import MediaPlayer
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Lock screen / Control Center / macOS Now Playing integration:
/// `MPNowPlayingInfoCenter` for metadata and `MPRemoteCommandCenter` for controls.
@MainActor
final class NowPlayingService {

    struct Commands: Sendable {
        var play: @MainActor @Sendable () -> Void
        var pause: @MainActor @Sendable () -> Void
        var togglePlayPause: @MainActor @Sendable () -> Void
        var next: @MainActor @Sendable () -> Void
        var previous: @MainActor @Sendable () -> Void
        var seek: @MainActor @Sendable (TimeInterval) -> Void
        var setRepeatMode: @MainActor @Sendable (RepeatMode) -> Void
        var setShuffle: @MainActor @Sendable (Bool) -> Void
    }

    private var registered: [(MPRemoteCommand, Any)] = []
    private var artworkTrackID: UUID?
    private var artwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?

    func registerCommands(_ commands: Commands) {
        unregisterCommands()
        let center = MPRemoteCommandCenter.shared()

        add(center.playCommand) { _ in
            Task { @MainActor in commands.play() }
            return .success
        }
        add(center.pauseCommand) { _ in
            Task { @MainActor in commands.pause() }
            return .success
        }
        add(center.togglePlayPauseCommand) { _ in
            Task { @MainActor in commands.togglePlayPause() }
            return .success
        }
        add(center.nextTrackCommand) { _ in
            Task { @MainActor in commands.next() }
            return .success
        }
        add(center.previousTrackCommand) { _ in
            Task { @MainActor in commands.previous() }
            return .success
        }
        add(center.changePlaybackPositionCommand) { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in commands.seek(position) }
            return .success
        }
        add(center.changeRepeatModeCommand) { event in
            guard let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            let mode: RepeatMode
            switch event.repeatType {
            case .one: mode = .one
            case .all: mode = .all
            default: mode = .off
            }
            Task { @MainActor in commands.setRepeatMode(mode) }
            return .success
        }
        add(center.changeShuffleModeCommand) { event in
            guard let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let enabled = event.shuffleType != .off
            Task { @MainActor in commands.setShuffle(enabled) }
            return .success
        }

        // Not supported in v1.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.seekForwardCommand.isEnabled = false
        center.seekBackwardCommand.isEnabled = false
    }

    func unregisterCommands() {
        for (command, target) in registered {
            command.removeTarget(target)
        }
        registered.removeAll()
    }

    private func add(_ command: MPRemoteCommand,
                     handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        command.isEnabled = true
        let target = command.addTarget(handler: handler)
        registered.append((command, target))
    }

    /// Publishes the current state. Call on track change, play/pause and seek;
    /// the system extrapolates elapsed time from the playback rate.
    func update(track: Track?, elapsed: TimeInterval, duration: TimeInterval,
                isPlaying: Bool, repeatMode: RepeatMode, shuffle: Bool) {
        let infoCenter = MPNowPlayingInfoCenter.default()
        guard let track else {
            clear()
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]

        if artworkTrackID == track.id, let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        } else if artworkTrackID != track.id {
            loadArtwork(for: track)
        }

        infoCenter.nowPlayingInfo = info
        #if os(macOS)
        infoCenter.playbackState = isPlaying ? .playing : .paused
        #endif

        let center = MPRemoteCommandCenter.shared()
        switch repeatMode {
        case .off: center.changeRepeatModeCommand.currentRepeatType = .off
        case .all: center.changeRepeatModeCommand.currentRepeatType = .all
        case .one: center.changeRepeatModeCommand.currentRepeatType = .one
        }
        center.changeShuffleModeCommand.currentShuffleType = shuffle ? .items : .off
    }

    func clear() {
        artworkTask?.cancel()
        artworkTrackID = nil
        artwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    private func loadArtwork(for track: Track) {
        artworkTask?.cancel()
        artworkTrackID = track.id
        artwork = nil
        guard track.hasArtwork else { return }
        let trackID = track.id
        artworkTask = Task { [weak self] in
            guard let image = await ArtworkCache.shared.image(for: trackID, maxPixelSize: ArtworkCache.storedPixelSize),
                  !Task.isCancelled,
                  let self, self.artworkTrackID == trackID else { return }
            let artwork = Self.makeArtwork(image)
            self.artwork = artwork
            let center = MPNowPlayingInfoCenter.default()
            if var info = center.nowPlayingInfo {
                info[MPMediaItemPropertyArtwork] = artwork
                center.nowPlayingInfo = info
            }
        }
    }

    /// `nonisolated` so the request handler is not inferred to be main-actor
    /// isolated: MediaPlayer calls it on a background queue.
    private nonisolated static func makeArtwork(_ image: PlatformImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
