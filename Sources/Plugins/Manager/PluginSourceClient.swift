import Foundation

/// Typed access to one registered source of a running plugin. Each member
/// maps to a capability member of plugin format 1 (`coda.d.ts`); members the
/// plugin did not register report `unsupported`, so callers check `supports`.
struct PluginSourceClient: Sendable {
    let runtime: PluginRuntime
    let sourceID: String

    var descriptor: SourceDescriptor? { runtime.descriptors[sourceID] }

    func supports(_ capability: String, _ member: String) -> Bool {
        descriptor?.has(capability, member) ?? false
    }

    func constant(_ capability: String, _ key: String) -> JSONValue? {
        descriptor?.constant(capability, key)
    }

    // MARK: Timeouts (GUIDE §4)

    static let defaultTimeout: TimeInterval = 20
    static let loginTimeout: TimeInterval = 600
    static let uploadTimeout: TimeInterval = 1800

    var audioTimeout: TimeInterval {
        if let ms = constant("playback.audio@1", "timeoutMs")?.doubleValue, ms > 0 { return min(ms, 60_000) / 1000 }
        return 30
    }

    var fetchesWholeFile: Bool { constant("playback.audio@1", "wholeFile")?.boolValue ?? false }
    var acceptsForeignSongs: Bool { constant("playback.audio@1", "foreignSongs")?.boolValue ?? false }

    // MARK: Generic

    func call(_ capability: String?, _ member: String, _ args: [JSONValue] = [], timeout: TimeInterval = defaultTimeout) async throws -> JSONValue {
        try await runtime.invoke(source: sourceID, capability: capability, member: member, args: args, timeout: timeout)
    }

    private func songs(_ value: JSONValue) -> [RemoteSong] {
        (value.arrayValue ?? value["items"]?.arrayValue ?? []).compactMap { item in
            RemoteSong(sourceID: sourceID, json: item["song"] ?? item)
        }
    }

    private func collections(_ value: JSONValue, _ kind: RemoteCollection.Kind) -> [RemoteCollection] {
        (value.arrayValue ?? value["items"]?.arrayValue ?? []).compactMap { item in
            guard item["id"]?.stringValue?.isEmpty == false else { return nil }
            return RemoteCollection(sourceID: sourceID, kind: kind, json: item)
        }
    }

    private func page<T>(_ value: JSONValue, _ items: [T], limit: Int) -> RemotePage<T> {
        let total = value["total"]?.intValue
        let hasMore = value["hasMore"]?.boolValue ?? (items.count >= limit)
        return RemotePage(items: items, total: total, hasMore: hasMore)
    }

    // MARK: search@1

    func searchSongs(_ keyword: String, limit: Int = 30, offset: Int = 0) async throws -> RemotePage<RemoteSong> {
        let v = try await call("search@1", "searchSongs", [.string(keyword), .number(Double(limit)), .number(Double(offset))])
        return page(v, songs(v), limit: limit)
    }

    func searchCollections(_ kind: RemoteCollection.Kind, _ keyword: String, limit: Int = 30, offset: Int = 0) async throws -> RemotePage<RemoteCollection> {
        let member: String
        switch kind {
        case .album: member = "searchAlbums"
        case .artist: member = "searchArtists"
        case .playlist: member = "searchPlaylists"
        }
        let v = try await call("search@1", member, [.string(keyword), .number(Double(limit)), .number(Double(offset))])
        return page(v, collections(v, kind), limit: limit)
    }

    func suggestions(_ keyword: String, limit: Int = 10) async throws -> [String] {
        let v = try await call("search@1", "suggestions", [.string(keyword), .number(Double(limit))])
        return v.arrayValue?.compactMap(\.stringValue) ?? []
    }

    // MARK: songs@1

    func getSongs(_ songs: [JSONValue]) async throws -> [RemoteSong] {
        self.songs(try await call("songs@1", "getSongs", [.array(songs)]))
    }

    // MARK: playback.audio@1

    var qualities: [String] {
        constant("playback.audio@1", "qualities")?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    func getAudioSource(_ song: JSONValue, quality: String, timeout: TimeInterval? = nil) async throws -> JSONValue {
        try await call("playback.audio@1", "getAudioSource", [song, .string(quality)], timeout: timeout ?? audioTimeout)
    }

    func qualityOptions(_ song: JSONValue) async throws -> JSONValue {
        try await call("playback.audio@1", "qualityOptions", [song])
    }

    // MARK: lyrics@1

    func getLyrics(_ song: JSONValue) async throws -> JSONValue {
        try await call("lyrics@1", "getLyrics", [song])
    }

    // MARK: reports@1

    func reportPlayback(_ event: JSONValue) async { _ = try? await call("reports@1", "reportPlayback", [event]) }
    func recentPlay(_ song: JSONValue) async { _ = try? await call("reports@1", "recentPlay", [song]) }

    // MARK: auth@1

    var qrChannels: [JSONValue] { constant("auth@1", "qrChannels")?.arrayValue ?? [] }
    var supportsQR: Bool { supports("auth@1", "createQr") && supports("auth@1", "checkLogin") }
    var supportsSMS: Bool { supports("auth@1", "sendSmsCode") && supports("auth@1", "smsLogin") }
    var supportsWebLogin: Bool { supports("auth@1", "webLogin") }
    var supportsLogin: Bool { supportsQR || supportsSMS || supportsWebLogin }

    func createQr(channel: String?) async throws -> JSONValue {
        try await call("auth@1", "createQr", channel.map { [.string($0)] } ?? [])
    }
    func checkLogin(_ key: String) async throws -> JSONValue { try await call("auth@1", "checkLogin", [.string(key)]) }
    func cancelQr(_ key: String) async { _ = try? await call("auth@1", "cancelQr", [.string(key)]) }
    func sendSmsCode(phone: String, countryCode: String) async throws -> JSONValue {
        try await call("auth@1", "sendSmsCode", [["phone": .string(phone), "countryCode": .string(countryCode)]], timeout: Self.loginTimeout)
    }
    func smsLogin(phone: String, countryCode: String, code: String) async throws -> JSONValue {
        try await call("auth@1", "smsLogin", [["phone": .string(phone), "countryCode": .string(countryCode), "code": .string(code)]], timeout: Self.loginTimeout)
    }
    func webLogin() async throws -> JSONValue { try await call("auth@1", "webLogin", [], timeout: Self.loginTimeout) }
    func cancelLogin() async { _ = try? await call("auth@1", "cancelLogin") }
    func restoreSession(_ credentials: [String: String]) async throws {
        _ = try await call("auth@1", "restoreSession", [credentialsJSON(credentials)])
    }
    func refreshSession(_ credentials: [String: String]) async throws -> JSONValue {
        try await call("auth@1", "refreshSession", [credentialsJSON(credentials)])
    }
    func logout() async { _ = try? await call("auth@1", "logout") }
    func revoke(_ credentials: [String: String]) async { _ = try? await call("auth@1", "revoke", [credentialsJSON(credentials)]) }
    func getProfile(_ credentials: [String: String]) async throws -> RemoteProfile {
        RemoteProfile(json: try await call("auth@1", "getProfile", [credentialsJSON(credentials)]))
    }
    func validate(_ credentials: [String: String]) async throws -> String {
        try await call("auth@1", "validate", [credentialsJSON(credentials)]).stringValue ?? "unknown"
    }
    func getMembership(_ credentials: [String: String]) async throws -> JSONValue {
        try await call("auth@1", "getMembership", [credentialsJSON(credentials)])
    }

    private func credentialsJSON(_ c: [String: String]) -> JSONValue { .object(c.mapValues { .string($0) }) }

    // MARK: library@1

    func userPlaylists() async throws -> [RemoteCollection] { collections(try await call("library@1", "getUserPlaylists"), .playlist) }
    func likedSongs() async throws -> [RemoteSong] { songs(try await call("library@1", "getLikedSongs")) }
    func userAlbums() async throws -> [RemoteCollection] { collections(try await call("library@1", "getUserAlbums"), .album) }
    func followedArtists() async throws -> [RemoteCollection] { collections(try await call("library@1", "getFollowedArtists"), .artist) }
    func recentSongs(limit: Int = 100) async throws -> [RemoteSong] { songs(try await call("library@1", "getRecentSongs", [.number(Double(limit))])) }

    // MARK: catalog@1

    func playlistDetail(_ playlist: JSONValue) async throws -> (JSONValue, [RemoteSong]) {
        let v = try await call("catalog@1", "getPlaylistDetail", [playlist])
        return (v["playlist"] ?? playlist, songs(v["songs"] ?? .array([])))
    }
    func albumDetail(_ album: JSONValue) async throws -> (JSONValue, [RemoteSong]) {
        let v = try await call("catalog@1", "getAlbumDetail", [album])
        return (v["album"] ?? album, songs(v["songs"] ?? .array([])))
    }
    func artistDetail(_ artist: JSONValue) async throws -> (JSONValue, [RemoteSong]) {
        let v = try await call("catalog@1", "getArtistDetail", [artist])
        return (v["artist"] ?? artist, songs(v["songs"] ?? .array([])))
    }
    func artistAlbums(_ artist: JSONValue, limit: Int = 30, offset: Int = 0) async throws -> RemotePage<RemoteCollection> {
        let v = try await call("catalog@1", "getArtistAlbums", [artist, .number(Double(limit)), .number(Double(offset))])
        return page(v, collections(v, .album), limit: limit)
    }
    func artistTracks(_ artist: JSONValue, limit: Int = 50, offset: Int = 0) async throws -> RemotePage<RemoteSong> {
        let v = try await call("catalog@1", "getArtistTracks", [artist, .number(Double(limit)), .number(Double(offset))])
        return page(v, songs(v), limit: limit)
    }
    func similarArtists(_ artist: JSONValue) async throws -> [RemoteCollection] { collections(try await call("catalog@1", "getSimilarArtists", [artist]), .artist) }
    func similarSongs(_ song: JSONValue, limit: Int = 30) async throws -> [RemoteSong] { songs(try await call("catalog@1", "getSimilarSongs", [song, .number(Double(limit))])) }
    func artistAliases(_ artist: JSONValue) async throws -> [String] { try await call("catalog@1", "getArtistAliases", [artist]).arrayValue?.compactMap(\.stringValue) ?? [] }
    func playlistCover(_ playlist: JSONValue) async throws -> String? { try await call("catalog@1", "getPlaylistCover", [playlist]).stringValue }

    // MARK: recommendations@1

    func dailySongs() async throws -> [RemoteSong] { songs(try await call("recommendations@1", "getDailySongs")) }
    func recommendedSongs() async throws -> [RemoteSong] { songs(try await call("recommendations@1", "getRecommendedSongs")) }
    func personalFM() async throws -> [RemoteSong] { songs(try await call("recommendations@1", "getPersonalFm")) }
    func recommendedCollections(limit: Int = 30) async throws -> [RemoteCollection] {
        collections(try await call("recommendations@1", "getRecommendedCollections", [.number(Double(limit))]), .playlist)
    }
    func dislikeSong(_ song: JSONValue, from: String) async throws -> RemoteSong? {
        RemoteSong(sourceID: sourceID, json: try await call("recommendations@1", "dislikeSong", [song, .string(from)]))
    }
    func intelligenceList(_ song: JSONValue, playlist: JSONValue?) async throws -> [RemoteSong] {
        songs(try await call("recommendations@1", "getIntelligenceList", [song, playlist ?? .null]))
    }

    // MARK: explore@1

    func shelves() async throws -> [JSONValue] {
        if supports("explore@1", "getShelves") { return try await call("explore@1", "getShelves").arrayValue ?? [] }
        return constant("explore@1", "shelves")?.arrayValue ?? []
    }
    func sectionItems(_ id: String, offset: Int = 0, limit: Int = 30) async throws -> RemotePage<RemoteCollection> {
        let v = try await call("explore@1", "getSectionItems", [.string(id), .number(Double(offset)), .number(Double(limit))])
        return page(v, collections(v, .playlist), limit: limit)
    }

    // MARK: mutations@1

    func likeSong(_ song: JSONValue, liked: Bool) async throws { _ = try await call("mutations@1", "likeSong", [song, .bool(liked)]) }
    func createPlaylist(name: String, isPrivate: Bool) async throws -> JSONValue { try await call("mutations@1", "createPlaylist", [.string(name), .bool(isPrivate)]) }
    func deletePlaylist(_ playlist: JSONValue) async throws { _ = try await call("mutations@1", "deletePlaylist", [playlist]) }
    func renamePlaylist(_ playlist: JSONValue, name: String) async throws -> String { try await call("mutations@1", "renamePlaylist", [playlist, .string(name)]).stringValue ?? name }
    func updatePlaylistTracks(_ playlist: JSONValue, songs: [JSONValue], adding: Bool) async throws {
        _ = try await call("mutations@1", "updatePlaylistTracks", [playlist, .array(songs), .bool(adding)])
    }
    func subscribePlaylist(_ playlist: JSONValue, _ subscribed: Bool) async throws { _ = try await call("mutations@1", "subscribePlaylist", [playlist, .bool(subscribed)]) }
    func subscribeAlbum(_ album: JSONValue, _ saved: Bool) async throws { _ = try await call("mutations@1", "subscribeAlbum", [album, .bool(saved)]) }
    func isAlbumSubscribed(_ album: JSONValue) async throws -> Bool? { try await call("mutations@1", "isAlbumSubscribed", [album]).boolValue }
    func followArtist(_ artist: JSONValue, _ followed: Bool) async throws { _ = try await call("mutations@1", "followArtist", [artist, .bool(followed)]) }
    func isArtistFollowed(_ artist: JSONValue) async throws -> Bool { try await call("mutations@1", "isArtistFollowed", [artist]).boolValue ?? false }

    // MARK: coda.home@1 / charts / browse

    var homeBlocks: [JSONValue] { constant("coda.home@1", "blocks")?.arrayValue ?? [] }
    func homeFeed(refresh: Bool = false) async throws -> JSONValue { try await call("coda.home@1", "getHomeFeed", [.bool(refresh)]) }
    func homeSongs(area: Int) async throws -> [RemoteSong] { songs(try await call("coda.home@1", "getHomeSongs", [.number(Double(area))])) }
    func listeningScenes() async throws -> [JSONValue] { try await call("coda.home@1", "getListeningScenes").arrayValue ?? [] }
    func sceneFeed(_ request: JSONValue) async throws -> JSONValue { try await call("coda.home@1", "getSceneFeed", [request]) }

    func toplists() async throws -> [RemoteCollection] { collections(try await call("coda.charts@1", "getToplists"), .playlist) }
    func toplistPreview(_ chart: JSONValue) async throws -> [RemoteSong] { songs(try await call("coda.charts@1", "getToplistPreview", [chart])) }

    func newAlbums(limit: Int = 30, offset: Int = 0) async throws -> [RemoteCollection] {
        collections(try await call("coda.browse@1", "getNewAlbums", [.number(Double(limit)), .number(Double(offset))]), .album)
    }
    func topArtists(limit: Int = 30) async throws -> [RemoteCollection] { collections(try await call("coda.browse@1", "getTopArtists", [.number(Double(limit))]), .artist) }
    func categoryPlaylists(_ category: String, order: String = "hot", limit: Int = 30, offset: Int = 0) async throws -> RemotePage<RemoteCollection> {
        let v = try await call("coda.browse@1", "getCategoryPlaylists", [.string(category), .string(order), .number(Double(limit)), .number(Double(offset))])
        return page(v, collections(v, .playlist), limit: limit)
    }
    func highQualityPlaylists(_ category: String, limit: Int = 30, before: Int = 0) async throws -> JSONValue {
        try await call("coda.browse@1", "getHighQualityPlaylists", [.string(category), .number(Double(limit)), .number(Double(before))])
    }
    func dailyCollections() async throws -> [RemoteCollection] { collections(try await call("coda.browse@1", "getDailyCollections"), .playlist) }
    func radarPlaylists() async throws -> [RemoteCollection] { collections(try await call("coda.browse@1", "getRadarPlaylists"), .playlist) }

    // MARK: coda.comments@1

    func comments(_ song: JSONValue, sort: String = "hot", offset: Int = 0, limit: Int = 30, before: Double? = nil) async throws -> JSONValue {
        var args: [JSONValue] = [song, .string(sort), .number(Double(offset)), .number(Double(limit))]
        if let before { args.append(.number(before)) }
        return try await call("coda.comments@1", "getComments", args)
    }
    func postComment(_ song: JSONValue, content: String, replyTo: String?) async throws {
        _ = try await call("coda.comments@1", "postComment", [song, .string(content), replyTo.map { .string($0) } ?? .null])
    }
    func likeComment(_ song: JSONValue, id: String, liked: Bool) async throws { _ = try await call("coda.comments@1", "likeComment", [song, .string(id), .bool(liked)]) }
    func deleteComment(_ song: JSONValue, id: String) async throws { _ = try await call("coda.comments@1", "deleteComment", [song, .string(id)]) }

    // MARK: coda.cloud@1

    func cloudTracks() async throws -> JSONValue { try await call("coda.cloud@1", "getCloudTracks") }
    func uploadCloudFile(handle: String) async throws { _ = try await call("coda.cloud@1", "uploadCloudFile", [.string(handle)], timeout: Self.uploadTimeout) }
    func deleteCloudTrack(_ song: JSONValue, cloudId: JSONValue?) async throws { _ = try await call("coda.cloud@1", "deleteCloudTrack", [song, cloudId ?? .null]) }

    // MARK: coda.stats@1

    func playRanking(userID: String?, week: Bool) async throws -> [RemoteSong] {
        songs(try await call("coda.stats@1", "getPlayRanking", [userID.map { .string($0) } ?? .null, .bool(week)]))
    }
    func listeningRank(period: Int) async throws -> [RemoteSong] { songs(try await call("coda.stats@1", "getListeningRank", [.number(Double(period))])) }
    func profileStatistics(userID: String) async throws -> JSONValue { try await call("coda.stats@1", "getProfileStatistics", [.string(userID)]) }

    // MARK: Source-level

    func availability() async throws -> JSONValue { try await call(nil, "getAvailability") }
}
