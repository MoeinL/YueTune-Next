import Foundation
import SwiftUI
import Observation
import CoreGraphics

// MARK: - Routes

/// Song lists that are loaded by a plugin call rather than a collection.
enum RemoteSongListKind: String, Hashable, Sendable {
    case daily, liked, recent, recommended, fm
}

/// Paged grids of collections.
enum RemoteGridKind: Hashable, Sendable {
    case charts
    case newAlbums
    case topArtists
    case recommended
    case radar
    case dailyCollections
    case shelf(String)
    case highQuality
    case userPlaylists
    case userAlbums
    case followedArtists
}

/// Navigation values for the online pages (inside any `NavigationStack`).
enum OnlineRoute: Hashable {
    /// Playlist, album or artist page.
    case collection(RemoteCollection)
    case songs(sourceID: String, kind: RemoteSongListKind, title: String)
    case grid(sourceID: String, kind: RemoteGridKind, title: String)
    /// The signed-in account's page (我的).
    case profile(sourceID: String)
    /// Songs already loaded (a 推荐 block's 「更多」).
    case songList(title: String, songs: [RemoteSong])
}

extension RemoteCollection {
    /// A playlist/album/artist value built from a song's credits.
    static func album(of song: RemoteSong) -> RemoteCollection? {
        guard let id = song.albumID, !id.isEmpty else { return nil }
        return RemoteCollection(sourceID: song.sourceID, kind: .album,
                                json: .object(["id": .string(id), "title": .string(song.albumName), "name": .string(song.albumName)]))
    }

    static func artist(sourceID: String, id: String, name: String) -> RemoteCollection {
        RemoteCollection(sourceID: sourceID, kind: .artist, json: .object(["id": .string(id), "name": .string(name)]))
    }

    var isChart: Bool { json["type"]?.stringValue == "chart" }
    var isRadio: Bool { json["type"]?.stringValue == "radio" }
    var isLikedList: Bool { json["isLiked"]?.boolValue ?? false }
    var trackCount: Int? { json["trackCount"]?.intValue.flatMap { $0 > 0 ? $0 : nil } }
    var playCount: Double? { json["playCount"]?.doubleValue }
    var descriptionText: String? { json["description"]?.nonEmptyString ?? json["copywriter"]?.nonEmptyString }
    var creatorName: String? { json["creatorName"]?.nonEmptyString }
    var updateNote: String? { json["data"]?["updateFrequency"]?.nonEmptyString ?? json["subtitle"]?.nonEmptyString }
    var releaseDate: Date? { json["releaseDate"]?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) } }
    var isOwned: Bool? { json["isOwned"]?.boolValue }
    var ownerID: String? { json["ownerId"]?.stringValue }

    func with(json newJSON: JSONValue) -> RemoteCollection {
        RemoteCollection(sourceID: sourceID, kind: kind, json: newJSON)
    }
}

enum OnlineFormat {
    static func count(_ value: Double) -> String {
        if value >= 100_000_000 { return String(format: "%.1f亿", value / 100_000_000) }
        if value >= 10_000 { return String(format: "%.1f万", value / 10_000) }
        return String(Int(value))
    }

    static func date(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    static func commentTime(_ ms: Double) -> String {
        let date = Date(timeIntervalSince1970: ms / 1000)
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) 小时前" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return f.string(from: date)
    }
}

// MARK: - Load state

enum OnlineLoadState: Equatable {
    case idle
    case loading
    case loaded
    case authRequired(String)
    case failed(String)

    var isLoading: Bool { self == .loading || self == .idle }
    var needsLogin: Bool { if case .authRequired = self { return true } else { return false } }
}

extension Error {
    /// `auth-required` from a plugin (GUIDE error codes).
    var isAuthRequired: Bool { (self as? PluginError)?.code == "auth-required" }
    var isCancellation: Bool { self is CancellationError || (self as? PluginError)?.code == "cancelled" }

    var onlineState: OnlineLoadState {
        if isAuthRequired {
            let message = (self as? PluginError)?.message ?? ""
            return .authRequired(message.isEmpty ? "需要登录" : message)
        }
        return .failed(localizedDescription)
    }
}

// MARK: - Remote images

/// Downloads and downsamples remote covers, kept in memory and in a disk URL cache.
final class RemoteImageCache: @unchecked Sendable {
    static let shared = RemoteImageCache()

    private let memory = NSCache<NSString, CGImageBox>()
    private let session: URLSession

    final class CGImageBox {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private init() {
        memory.countLimit = 400
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 200 << 20,
                                   directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                                    .appendingPathComponent("RemoteCovers", isDirectory: true))
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    /// Platforms that resize on the server get a smaller file.
    static func sized(_ url: URL, pixels: Int) -> URL {
        guard let host = url.host?.lowercased() else { return url }
        if host.hasSuffix("music.126.net"), url.query == nil,
           var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let side = pixels <= 200 ? 200 : (pixels <= 400 ? 400 : 800)
            c.queryItems = [URLQueryItem(name: "param", value: "\(side)y\(side)")]
            return c.url ?? url
        }
        return url
    }

    func cached(_ url: URL, pixels: Int) -> CGImage? {
        memory.object(forKey: key(url, pixels))?.image
    }

    func image(_ url: URL, pixels: Int) async -> CGImage? {
        let k = key(url, pixels)
        if let hit = memory.object(forKey: k) { return hit.image }
        let target = Self.sized(url, pixels: pixels)
        var request = URLRequest(url: target)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              ((response as? HTTPURLResponse)?.statusCode ?? 200) < 400,
              let cg = ImageDownsampler.cgImage(from: data, maxPixelSize: pixels) else { return nil }
        memory.setObject(CGImageBox(cg), forKey: k)
        return cg
    }

    /// Dominant colors of a cover, for page backgrounds.
    func palette(_ url: URL) async -> [RGBColor] {
        guard let cg = await image(url, pixels: 48) else { return RGBColor.fallbackPalette }
        return await Task.detached(priority: .utility) {
            ArtworkColorExtractor.dominantColors(in: cg, count: 4)
        }.value
    }

    private func key(_ url: URL, _ pixels: Int) -> NSString { "\(pixels)|\(url.absoluteString)" as NSString }
}

/// A cover from a plugin URL with a soft placeholder.
@MainActor
struct RemoteCoverImage: View {
    let url: URL?
    var cornerRadius: CGFloat = 8
    var pixels: Int = 300
    var placeholderSymbol = "music.note"

    @State private var image: CGImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else {
                    ZStack {
                        LinearGradient(colors: [Color.gray.opacity(0.28), Color.gray.opacity(0.14)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                        Image(systemName: placeholderSymbol)
                            .font(.system(size: 22))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: url) {
                guard let url else { image = nil; return }
                if let hit = RemoteImageCache.shared.cached(url, pixels: pixels) { image = hit; return }
                image = nil
                let loaded = await RemoteImageCache.shared.image(url, pixels: pixels)
                withAnimation(.easeOut(duration: 0.2)) { image = loaded }
            }
    }
}

// MARK: - Playing remote songs

@MainActor
extension PlayerService {
    func playRemote(_ songs: [RemoteSong], startAt index: Int = 0, shuffled: Bool? = nil, context: QueueContext = .other) {
        guard !songs.isEmpty else { return }
        let tracks = songs.map { $0.toTrack() }
        tracks.forEach(RemoteArtwork.register)
        play(tracks, startAt: min(max(index, 0), tracks.count - 1), shuffled: shuffled, context: context)
    }

    func shufflePlayRemote(_ songs: [RemoteSong], context: QueueContext = .other) {
        guard !songs.isEmpty else { return }
        let tracks = songs.map { $0.toTrack() }
        tracks.forEach(RemoteArtwork.register)
        shufflePlay(tracks, context: context)
    }

    func appendRemote(_ songs: [RemoteSong]) {
        let tracks = songs.map { $0.toTrack() }
        tracks.forEach(RemoteArtwork.register)
        addToQueue(tracks)
    }
}

// MARK: - Matching a song on another platform

enum CrossPlatformMatcher {
    private static func normalize(_ s: String) -> String {
        var t = s.lowercased()
        for (open, close) in [("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")] {
            while let a = t.range(of: open), let b = t.range(of: close, range: a.upperBound..<t.endIndex) {
                t.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        return t.filter { $0.isLetter || $0.isNumber }
    }

    static func score(_ candidate: RemoteSong, title: String, artists: [String], duration: TimeInterval) -> Double {
        var score = 0.0
        let ct = normalize(candidate.title), tt = normalize(title)
        if ct == tt { score += 3 } else if !tt.isEmpty, ct.contains(tt) || tt.contains(ct) { score += 1.5 } else { return 0 }
        let mine = Set(artists.map(normalize).filter { !$0.isEmpty })
        let theirs = Set(candidate.artists.map { normalize($0.name) }.filter { !$0.isEmpty })
        if !mine.isEmpty, !theirs.isEmpty {
            if !mine.isDisjoint(with: theirs) { score += 2 }
            else if mine.contains(where: { m in theirs.contains { $0.contains(m) || m.contains($0) } }) { score += 1 }
            else { score -= 1 }
        }
        if duration > 0, candidate.duration > 0 {
            let diff = abs(candidate.duration - duration)
            if diff < 3 { score += 1 } else if diff > 20 { score -= 1 }
        }
        return score
    }

    /// The same song on `sourceID`, found by searching title and artist.
    @MainActor
    static func match(_ track: Track, on sourceID: String) async throws -> RemoteSong? {
        if let song = track.remoteSong, song.sourceID == sourceID { return song }
        guard let client = PluginManager.shared.client(for: sourceID) else {
            throw PluginError("unsupported", "平台插件没有运行")
        }
        let artists = track.remoteSong.map { $0.artists.map(\.name) }
            ?? track.artist.split(whereSeparator: { "/、,&".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }
        let artistPart = artists.first.map { $0 == Track.unknownArtist ? "" : " \($0)" } ?? ""
        let page = try await client.searchSongs(track.title + artistPart, limit: 10, offset: 0)
        let ranked = page.items
            .map { ($0, score($0, title: track.title, artists: artists, duration: track.duration)) }
            .filter { $0.1 >= 3 }
            .sorted { $0.1 > $1.1 }
        return ranked.first?.0
    }
}

// MARK: - Likes and collecting

/// 喜欢 / 收藏: platform likes through `mutations@1`, local likes in the
/// library's 「我喜欢的音乐」 playlist.
@MainActor
@Observable
final class LikeStore {
    static let shared = LikeStore()

    private(set) var likedIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var loadedFor: [String: UUID] = [:]

    func canLikeOnPlatform(_ sourceID: String) -> Bool {
        guard AccountStore.shared.activeAccount(for: sourceID) != nil,
              let client = PluginManager.shared.client(for: sourceID) else { return false }
        return client.supports("mutations@1", "likeSong")
    }

    /// Loads the liked songs of the active account once per account.
    func ensureLoaded(_ sourceID: String) async {
        guard let account = AccountStore.shared.activeAccount(for: sourceID) else {
            likedIDs[sourceID] = nil
            loadedFor[sourceID] = nil
            return
        }
        guard loadedFor[sourceID] != account.id,
              let client = PluginManager.shared.client(for: sourceID),
              client.supports("library@1", "getLikedSongs") else { return }
        loadedFor[sourceID] = account.id
        if let songs = try? await client.likedSongs() {
            likedIDs[sourceID] = Set(songs.map(\.songID))
        } else {
            loadedFor[sourceID] = nil
        }
    }

    func isLiked(_ track: Track, library: LibraryStore) -> Bool {
        if let song = track.remoteSong, canLikeOnPlatform(song.sourceID) {
            return likedIDs[song.sourceID]?.contains(song.songID) ?? false
        }
        return library.isFavorite(track.id)
    }

    func toggle(_ track: Track, library: LibraryStore) async {
        let liked = !isLiked(track, library: library)
        if let song = track.remoteSong, canLikeOnPlatform(song.sourceID),
           let client = PluginManager.shared.client(for: song.sourceID) {
            var set = likedIDs[song.sourceID] ?? []
            if liked { set.insert(song.songID) } else { set.remove(song.songID) }
            likedIDs[song.sourceID] = set
            do {
                try await client.likeSong(song.pluginShape, liked: liked)
                PluginUI.shared.toast(liked ? "已添加到 \(platformName(song.sourceID)) 我喜欢" : "已取消喜欢")
            } catch {
                var revert = likedIDs[song.sourceID] ?? []
                if liked { revert.remove(song.songID) } else { revert.insert(song.songID) }
                likedIDs[song.sourceID] = revert
                PluginUI.shared.toast("操作失败：\(error.localizedDescription)")
            }
        } else {
            library.setFavorite(track, liked)
            PluginUI.shared.toast(liked ? "已添加到 我喜欢的音乐" : "已从 我喜欢的音乐 移除")
        }
    }

    func platformName(_ sourceID: String) -> String { PluginManager.shared.platform(sourceID)?.name ?? sourceID }
}

/// Adds songs to playlists of any platform (matching them there first) or of the library.
@MainActor
enum CollectService {
    /// Platforms where the signed-in account can add songs to its playlists.
    static var collectPlatforms: [PlatformSource] {
        PluginManager.shared.platformSources.filter { source in
            source.mode != .disabled
                && source.descriptor?.has("mutations@1", "updatePlaylistTracks") == true
                && AccountStore.shared.activeAccount(for: source.id) != nil
        }
    }

    /// The account's own playlists on a platform (lists it can edit).
    static func ownPlaylists(_ sourceID: String) async throws -> [RemoteCollection] {
        guard let client = PluginManager.shared.client(for: sourceID) else { throw PluginError("unsupported", "平台插件没有运行") }
        let userID = AccountStore.shared.activeAccount(for: sourceID)?.userId
        let lists = try await client.userPlaylists()
        return lists.filter { list in
            if list.isRadio || list.isChart { return false }
            if let owned = list.isOwned { return owned }
            if let owner = list.ownerID, let userID { return owner == userID }
            return list.json["isSubscribed"]?.boolValue != true
        }
    }

    /// Returns a message for the toast.
    static func add(_ tracks: [Track], to playlist: RemoteCollection) async -> String {
        guard let client = PluginManager.shared.client(for: playlist.sourceID) else { return "平台插件没有运行" }
        var songs: [JSONValue] = []
        var missing: [String] = []
        for track in tracks {
            if let match = try? await CrossPlatformMatcher.match(track, on: playlist.sourceID) {
                songs.append(match.pluginShape)
            } else {
                missing.append(track.title)
            }
        }
        let platform = PluginManager.shared.platform(playlist.sourceID)?.name ?? playlist.sourceID
        guard !songs.isEmpty else { return "在\(platform)没有找到“\(missing.first ?? "")”" }
        do {
            try await client.updatePlaylistTracks(playlist.json, songs: songs, adding: true)
            if missing.isEmpty { return "已收藏到 \(platform)「\(playlist.title)」" }
            return "已收藏 \(songs.count) 首，\(missing.count) 首在\(platform)没有找到"
        } catch {
            return "收藏失败：\(error.localizedDescription)"
        }
    }

    static func createPlaylist(on sourceID: String, name: String) async throws -> RemoteCollection? {
        guard let client = PluginManager.shared.client(for: sourceID) else { throw PluginError("unsupported", "平台插件没有运行") }
        let json = try await client.createPlaylist(name: name, isPrivate: false)
        guard json["id"]?.stringValue?.isEmpty == false else { return nil }
        return RemoteCollection(sourceID: sourceID, kind: .playlist, json: json)
    }
}
