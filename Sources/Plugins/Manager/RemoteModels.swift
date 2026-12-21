import Foundation

/// A song as a plugin describes it. The raw object (including `data`) is
/// kept verbatim so it can be handed back to the plugin later.
struct RemoteSong: Identifiable, Hashable, Sendable {
    let sourceID: String
    let json: JSONValue

    var songID: String { json["id"]?.stringValue ?? "" }
    var id: String { "\(sourceID):\(songID)" }
    var title: String { json["title"]?.stringValue ?? json["name"]?.stringValue ?? "未知歌曲" }

    typealias Credit = (id: String?, name: String)

    var artists: [Credit] {
        if let list = json["artists"]?.arrayValue {
            return list.compactMap { (a: JSONValue) -> Credit? in
                if let s = a.stringValue { return (id: nil, name: s) }
                guard let name = a["name"]?.stringValue else { return nil }
                return (id: a["id"]?.stringValue, name: name)
            }
        }
        if let s = json["artists"]?.stringValue {
            return s.split(whereSeparator: { "/、,&".contains($0) })
                .map { (part: Substring) -> Credit in (id: nil, name: part.trimmingCharacters(in: .whitespaces)) }
        }
        return []
    }

    var artistText: String {
        let names = artists.map(\.name).filter { !$0.isEmpty }
        return names.isEmpty ? Track.unknownArtist : names.joined(separator: " / ")
    }

    var albumName: String {
        if let s = json["album"]?.stringValue { return s }
        return json["album"]?["name"]?.stringValue ?? ""
    }

    var albumID: String? { json["album"]?["id"]?.stringValue }
    var durationMs: Double? { json["durationMs"]?.doubleValue }
    var duration: TimeInterval { (durationMs ?? 0) / 1000 }
    var coverURL: URL? { json["coverUrl"]?.nonEmptyString.flatMap(URL.init(string:)) }
    var needsMembership: Bool { json["fee"]?.intValue == 1 }

    init?(sourceID: String, json: JSONValue) {
        guard case .object = json, json["id"]?.stringValue?.isEmpty == false else { return nil }
        self.sourceID = sourceID
        self.json = json
    }

    /// The song as handed back to its own plugin: unchanged, plus `data._artists` / `data._album`.
    var pluginShape: JSONValue {
        var data = json["data"]?.objectValue ?? [:]
        if data["_artists"] == nil, let a = json["artists"], a.arrayValue != nil { data["_artists"] = a }
        if data["_album"] == nil, let al = json["album"] { data["_album"] = al }
        return json.setting("data", .object(data))
    }

    /// `ForeignSong` for source-only plugins (`foreignSongs: true`).
    var foreignShape: JSONValue {
        var o: [String: JSONValue] = [
            "source": .string(sourceID),
            "id": .string(songID),
            "title": .string(title),
            "artists": .array(artists.map { .string($0.name) }),
            "album": .string(albumName),
            "durationMs": .number(durationMs ?? 0),
            "data": json["data"] ?? .object([:]),
        ]
        if let numeric = Int(songID) { o["songId"] = .number(Double(numeric)) }
        return .object(o)
    }

    func toTrack() -> Track {
        Track.remote(self)
    }
}

/// Reference stored on a `Track` that plays through a plugin.
struct RemoteSongRef: Codable, Hashable, Sendable {
    var sourceID: String
    var song: JSONValue
}

extension Track {
    var isRemote: Bool { remote != nil }

    var remoteSong: RemoteSong? {
        guard let remote else { return nil }
        return RemoteSong(sourceID: remote.sourceID, json: remote.song)
    }

    static func remote(_ song: RemoteSong) -> Track {
        Track(id: StableID.uuid(for: song.id),
              bookmark: Data(),
              originalPath: "plugin://\(song.sourceID)/\(song.songID)",
              fileName: song.title,
              title: song.title,
              artist: song.artistText,
              album: song.albumName.isEmpty ? Track.unknownAlbum : song.albumName,
              albumArtist: nil,
              trackNumber: nil,
              duration: song.duration,
              hasArtwork: song.coverURL != nil,
              dateAdded: Date(),
              sourceID: song.sourceID,
              remote: RemoteSongRef(sourceID: song.sourceID, song: song.json))
    }
}

/// Deterministic UUIDs for remote songs, so the same song keeps its artwork cache.
enum StableID {
    static func uuid(for text: String) -> UUID {
        func fnv(_ seed: UInt64) -> UInt64 {
            var h: UInt64 = seed
            for b in text.utf8 { h = (h ^ UInt64(b)) &* 0x100000001B3 }
            return h
        }
        let a = fnv(0xCBF29CE484222325), b = fnv(0x84222325CBF29CE4)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (UInt64(i) * 8))
            bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (UInt64(i) * 8))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5-style marker
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

struct RemoteCollection: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case playlist, album, artist }
    let sourceID: String
    let kind: Kind
    let json: JSONValue

    var itemID: String { json["id"]?.stringValue ?? "" }
    var id: String { "\(sourceID):\(kind.rawValue):\(itemID)" }
    var title: String { json["title"]?.stringValue ?? json["name"]?.stringValue ?? "" }
    var subtitle: String {
        switch kind {
        case .playlist:
            if let c = json["creatorName"]?.stringValue { return c }
            if let n = json["trackCount"]?.intValue { return "\(n) 首" }
            return ""
        case .album:
            if let list = json["artists"]?.arrayValue { return list.compactMap { $0.stringValue ?? $0["name"]?.stringValue }.joined(separator: " / ") }
            return json["artists"]?.stringValue ?? ""
        case .artist:
            return json["aliases"]?.arrayValue?.compactMap(\.stringValue).joined(separator: " / ") ?? ""
        }
    }
    var coverURL: URL? { json["coverUrl"]?.nonEmptyString.flatMap(URL.init(string:)) }
}

struct RemotePage<Item: Sendable>: Sendable {
    var items: [Item]
    var total: Int?
    var hasMore: Bool
}

/// Profile and membership of a signed-in account.
struct RemoteProfile: Codable, Hashable, Sendable {
    var userId: String
    var nickname: String?
    var avatarUrl: String?
    var vipType: Int?

    init(json: JSONValue) {
        userId = json["userId"]?.stringValue ?? json["userid"]?.stringValue ?? ""
        nickname = json["nickname"]?.stringValue
        avatarUrl = json["avatarUrl"]?.nonEmptyString
        vipType = json["vipType"]?.intValue
    }
}

enum Membership {
    /// Names Coda recognises; anything else shows as 会员状态未知.
    static let knownNames: Set<String> = ["汽水会员", "波点会员", "波点大会员", "音乐包", "黑胶VIP", "黑胶SVIP", "绿钻",
                                          "豪华绿钻", "超级会员", "VIP会员", "豪华VIP", "超级VIP", "非会员", "会员状态未知"]

    static func displayName(name: String?, isMember: Bool?) -> String {
        if let name, knownNames.contains(name) { return name }
        if isMember == false { return "非会员" }
        return "会员状态未知"
    }
}
