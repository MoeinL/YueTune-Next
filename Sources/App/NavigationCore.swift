import Foundation

// Pure logic behind the 推荐 / 探索 / 音乐库 pages (no SwiftUI, unit tested).

/// The greeting on top of 推荐.
enum Greeting {
    /// 早上好 05:00–10:59, 中午好 11:00–12:59, 下午好 13:00–17:59, 晚上好 otherwise.
    static func text(forHour hour: Int) -> String {
        let h = ((hour % 24) + 24) % 24
        switch h {
        case 5..<11: return "早上好"
        case 11..<13: return "中午好"
        case 13..<18: return "下午好"
        default: return "晚上好"
        }
    }

    static func text(for date: Date, calendar: Calendar = .current) -> String {
        text(forHour: calendar.component(.hour, from: date))
    }

    static let subtitle = "YueTune · 今天想听什么？"
}

/// Recent search terms (探索 chips): newest first, no duplicates
/// (case- and width-insensitive), trimmed, capped.
struct RecentSearches: Equatable, Codable {
    static let defaultLimit = 20

    private(set) var terms: [String]
    var limit: Int

    init(terms: [String] = [], limit: Int = RecentSearches.defaultLimit) {
        self.limit = max(1, limit)
        self.terms = []
        for term in terms.reversed() { add(term) }
    }

    static func key(_ term: String) -> String {
        term.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Moves (or inserts) the term to the front. Blank terms are ignored.
    mutating func add(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let k = Self.key(trimmed)
        terms.removeAll { Self.key($0) == k }
        terms.insert(trimmed, at: 0)
        if terms.count > limit { terms.removeLast(terms.count - limit) }
    }

    mutating func remove(_ term: String) {
        let k = Self.key(term)
        terms.removeAll { Self.key($0) == k }
    }

    mutating func clear() { terms.removeAll() }
}

/// Sorting of the 音乐库 playlist grid.
enum LibraryPlaylistSort: String, CaseIterable, Identifiable, Codable {
    case `default`, name, count, platform

    var id: String { rawValue }

    var title: String {
        switch self {
        case .default: return "默认"
        case .name: return "名称"
        case .count: return "歌曲数量"
        case .platform: return "平台"
        }
    }

    /// One grid entry, reduced to what sorting needs.
    struct Item: Equatable {
        var id: String
        var title: String
        /// Platform id; empty for YueTune's local playlists.
        var platform: String
        var count: Int?
        var isLiked: Bool
        /// Position in the order the sources returned (local first, then platforms).
        var order: Int
    }

    /// 默认: liked lists first, then the original order. Ties keep the original order.
    func sorted(_ items: [Item], platformOrder: [String] = []) -> [Item] {
        func platformRank(_ p: String) -> Int {
            if p.isEmpty { return -1 }
            return platformOrder.firstIndex(of: p) ?? platformOrder.count
        }
        return items.sorted { a, b in
            if a.isLiked != b.isLiked { return a.isLiked }
            switch self {
            case .default:
                break
            case .name:
                let r = a.title.localizedStandardCompare(b.title)
                if r != .orderedSame { return r == .orderedAscending }
            case .count:
                let ca = a.count ?? -1, cb = b.count ?? -1
                if ca != cb { return ca > cb }
            case .platform:
                let ra = platformRank(a.platform), rb = platformRank(b.platform)
                if ra != rb { return ra < rb }
            }
            return a.order < b.order
        }
    }
}

/// Symbol and colors of a 听歌模式 / 场景 tile, picked from its title.
enum SceneStyle {
    private static let rules: [([String], String)] = [
        (["dj"], "headphones"),
        (["chill", "放松", "轻松"], "leaf.fill"),
        (["怀旧", "老歌", "经典"], "radio.fill"),
        (["熟悉", "最爱", "喜欢"], "heart.fill"),
        (["电音", "电子", "edm"], "waveform"),
        (["专注", "学习", "工作", "阅读"], "book.fill"),
        (["说唱", "rap", "嘻哈", "hip"], "music.mic"),
        (["新鲜", "新歌", "发现"], "sparkles"),
        (["健身", "运动", "跑步"], "figure.run"),
        (["ktv", "k歌", "合唱"], "music.mic.circle.fill"),
        (["快乐", "开心", "欢乐"], "face.smiling"),
        (["睡", "助眠", "夜"], "moon.stars.fill"),
        (["车", "驾", "通勤"], "car.fill"),
        (["治愈", "温柔"], "cloud.sun.fill"),
        (["伤感", "emo", "难过"], "cloud.rain.fill"),
        (["摇滚", "rock"], "guitars.fill"),
        (["古典", "钢琴", "纯音"], "pianokeys"),
    ]

    static func symbol(for title: String) -> String {
        let t = title.lowercased()
        for (keys, symbol) in rules where keys.contains(where: { t.contains($0) }) { return symbol }
        return "music.note"
    }

    /// Two gradient hex colors per tile, cycling.
    static let palettes: [(String, String)] = [
        ("#7B4DFF", "#3FA2FF"), ("#2FAF6B", "#7FD36A"), ("#B4553A", "#7A3F2A"), ("#E35D8A", "#F59AB5"),
        ("#5B3BE0", "#B03CC8"), ("#1F6FA8", "#47B9D6"), ("#E5483A", "#F08A3C"), ("#2BA59A", "#5BD1A1"),
    ]

    static func palette(at index: Int) -> (String, String) {
        palettes[((index % palettes.count) + palettes.count) % palettes.count]
    }
}

/// What the four round buttons and the 「…」 menu of 音乐库 open.
enum LibraryDestination: String, CaseIterable, Identifiable, Hashable {
    case sync, recent, downloaded, downloads, songs, albums, artists, localPlaylists, report

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sync: return "同步"
        case .recent: return "最近播放"
        case .downloaded: return "已下载"
        case .downloads: return "下载管理"
        case .songs: return "本地歌曲"
        case .albums: return "专辑"
        case .artists: return "艺人"
        case .localPlaylists: return "本地歌单"
        case .report: return "听歌报告"
        }
    }

    var symbol: String {
        switch self {
        case .sync: return "icloud"
        case .recent: return "clock"
        case .downloaded: return "arrow.down"
        case .downloads: return "arrow.down.to.line.circle"
        case .songs: return "music.note"
        case .albums: return "square.stack"
        case .artists: return "music.mic"
        case .localPlaylists: return "music.note.list"
        case .report: return "chart.bar.xaxis"
        }
    }

    /// The four round buttons under the profile, in order (the fourth is 「…」).
    static let roundButtons: [LibraryDestination] = [.sync, .recent, .downloaded]
    /// Entries of the 「…」 menu.
    static let moreMenu: [LibraryDestination] = [.songs, .albums, .artists, .localPlaylists, .report, .downloads]
}
