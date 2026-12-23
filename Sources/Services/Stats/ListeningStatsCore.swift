import Foundation

// 听歌报告: listening events and report aggregation. Platform-neutral (no
// app types), compiled straight into the unit tests (Linux + macOS).

/// One play of one song.
struct ListeningEvent: Codable, Hashable, Sendable, Identifiable {
    /// Unique per play (merge key across devices).
    var id: String
    /// Device-independent song key (`r:<platform song id>` / `l:<title|artist|album>`).
    var songKey: String
    var title: String
    var artist: String
    var album: String
    /// `local` or the platform (plugin source) id.
    var source: String
    var startedAt: Date
    /// Seconds actually listened.
    var played: Double
    /// Song length (seconds, 0 when unknown).
    var length: Double
    /// Reached the end (or close to it).
    var completed: Bool

    var endedAt: Date { startedAt.addingTimeInterval(played) }

    /// Counts as a play in reports: ≥ 30 s, half the song, or finished.
    var isQualifiedPlay: Bool {
        completed || played >= 30 || (length > 0 && played >= length * 0.5)
    }

    /// `true` when `position` of `length` counts as finished.
    static func isCompletion(position: Double, length: Double) -> Bool {
        length > 0 && position >= length * 0.85
    }

    // MARK: JSON (sync)

    var json: JSONValue {
        [
            "k": .string(songKey), "t": .string(title), "a": .string(artist), "al": .string(album),
            "s": .string(source), "at": .number((startedAt.timeIntervalSince1970 * 1000).rounded()),
            "p": .number((played * 10).rounded() / 10), "l": .number((length * 10).rounded() / 10), "c": .bool(completed),
        ]
    }

    init(id: String, songKey: String, title: String, artist: String, album: String, source: String,
         startedAt: Date, played: Double, length: Double, completed: Bool) {
        self.id = id; self.songKey = songKey; self.title = title; self.artist = artist; self.album = album
        self.source = source; self.startedAt = startedAt; self.played = played; self.length = length; self.completed = completed
    }

    init?(id: String, json: JSONValue) {
        guard let key = json["k"]?.stringValue, let at = json["at"]?.doubleValue else { return nil }
        self.init(id: id, songKey: key, title: json["t"]?.stringValue ?? "", artist: json["a"]?.stringValue ?? "",
                  album: json["al"]?.stringValue ?? "", source: json["s"]?.stringValue ?? "local",
                  startedAt: Date(timeIntervalSince1970: at / 1000), played: json["p"]?.doubleValue ?? 0,
                  length: json["l"]?.doubleValue ?? 0, completed: json["c"]?.boolValue ?? false)
    }
}

// MARK: - Sync

/// Listening statistics sync: one entry per event (key = event id, written
/// at the play's end time, so a longer checkpoint of the same play wins).
/// 「清空统计」 is a marker entry, like the play history.
enum SyncListening {
    static let clearedKey = "__cleared"

    static func document(events: [ListeningEvent], clearedAt: Date?, device: String? = nil) -> SyncDocument {
        var entries: [String: SyncEntry] = [:]
        for e in events {
            entries[e.id] = SyncEntry(modified: SyncMerge.rounded(e.endedAt), value: e.json, device: device)
        }
        if let clearedAt {
            entries[clearedKey] = SyncEntry(modified: SyncMerge.rounded(clearedAt), value: .bool(true), device: device)
        }
        return SyncDocument(entries: entries)
    }

    static func clearedAt(_ doc: SyncDocument) -> Date? { doc.entries[clearedKey]?.modified }

    /// Drops events that started before the last clear.
    static func normalize(_ doc: SyncDocument) -> SyncDocument {
        guard let cleared = clearedAt(doc) else { return doc }
        var out = doc.entries.filter { key, entry in
            guard key != clearedKey, !entry.deleted, let value = entry.value,
                  let event = ListeningEvent(id: key, json: value) else { return false }
            return event.startedAt > cleared
        }
        out[clearedKey] = doc.entries[clearedKey]
        return SyncDocument(entries: out)
    }

    /// Events, oldest first.
    static func events(_ doc: SyncDocument) -> [ListeningEvent] {
        normalize(doc).entries.compactMap { key, entry -> ListeningEvent? in
            guard key != clearedKey, !entry.deleted, let value = entry.value else { return nil }
            return ListeningEvent(id: key, json: value)
        }
        .sorted { $0.startedAt != $1.startedAt ? $0.startedAt < $1.startedAt : $0.id < $1.id }
    }

    /// Union of two local event lists, keeping the longer copy of the same play.
    static func merge(_ a: [ListeningEvent], _ b: [ListeningEvent]) -> [ListeningEvent] {
        var byID: [String: ListeningEvent] = [:]
        for e in a + b {
            if let old = byID[e.id], old.played >= e.played { continue }
            byID[e.id] = e
        }
        return byID.values.sorted { $0.startedAt != $1.startedAt ? $0.startedAt < $1.startedAt : $0.id < $1.id }
    }
}

// MARK: - Report

enum ReportKind: String, CaseIterable, Identifiable, Sendable {
    case week, month, year
    var id: String { rawValue }
    var title: String {
        switch self {
        case .week: return "周报"
        case .month: return "月报"
        case .year: return "年报"
        }
    }
    var component: Calendar.Component {
        switch self {
        case .week: return .weekOfYear
        case .month: return .month
        case .year: return .year
        }
    }
}

struct RankedItem: Hashable, Sendable, Identifiable {
    var key: String
    var title: String
    var subtitle: String
    var plays: Int
    var seconds: Double
    var source: String?
    var id: String { key }
}

struct PlatformShare: Hashable, Sendable, Identifiable {
    var source: String
    var seconds: Double
    var plays: Int
    var fraction: Double
    var id: String { source }
}

struct ListeningReport: Sendable {
    var kind: ReportKind
    var interval: DateInterval
    var totalSeconds: Double = 0
    var plays: Int = 0
    var uniqueSongs: Int = 0
    var uniqueArtists: Int = 0
    var completedPlays: Int = 0
    var topSongs: [RankedItem] = []
    var topArtists: [RankedItem] = []
    var topAlbums: [RankedItem] = []
    var platforms: [PlatformShare] = []
    /// 7 rows (Monday first) × 24 hours of listening seconds.
    var heatmap: [[Double]] = Array(repeating: Array(repeating: 0, count: 24), count: 7)
    var hourTotals: [Double] = Array(repeating: 0, count: 24)
    var weekdayTotals: [Double] = Array(repeating: 0, count: 7)
    /// Listening seconds per day (start of day → seconds), days of the period in order.
    var daily: [(day: Date, seconds: Double)] = []
    /// Songs first heard in this period.
    var discoveries: [RankedItem] = []
    var discoveryCount: Int = 0
    var activeDays: Int = 0
    var longestStreak: Int = 0
    /// Days in a row ending at the period's last listened day (or today when it is in the period).
    var currentStreak: Int = 0
    var previousTotalSeconds: Double = 0

    var isEmpty: Bool { totalSeconds <= 0 }

    var busiestHour: Int? {
        guard let m = hourTotals.max(), m > 0 else { return nil }
        return hourTotals.firstIndex(of: m)
    }

    /// 0 = Monday.
    var busiestWeekday: Int? {
        guard let m = weekdayTotals.max(), m > 0 else { return nil }
        return weekdayTotals.firstIndex(of: m)
    }

    /// Change against the previous period of the same kind (nil without data).
    var changeFromPrevious: Double? {
        guard previousTotalSeconds > 0 else { return nil }
        return (totalSeconds - previousTotalSeconds) / previousTotalSeconds
    }
}

enum ListeningReportBuilder {
    static let weekdayNames = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]

    /// Monday-first Gregorian calendar in `timeZone`.
    static func calendar(timeZone: TimeZone = .current) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.firstWeekday = 2
        c.minimumDaysInFirstWeek = 4
        c.timeZone = timeZone
        return c
    }

    static func interval(_ kind: ReportKind, containing date: Date, calendar: Calendar) -> DateInterval {
        calendar.dateInterval(of: kind.component, for: date) ?? DateInterval(start: date, duration: 1)
    }

    /// Shifts `date` by `offset` periods of `kind`.
    static func shift(_ date: Date, kind: ReportKind, by offset: Int, calendar: Calendar) -> Date {
        calendar.date(byAdding: kind.component, value: offset, to: date) ?? date
    }

    /// Splits "A / B、C" style artist strings.
    static func artists(_ text: String) -> [String] {
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "/、;；，,|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [text.isEmpty ? "未知艺人" : text] : parts
    }

    /// Monday = 0 … Sunday = 6.
    static func weekdayIndex(_ date: Date, calendar: Calendar) -> Int {
        (calendar.component(.weekday, from: date) + 5) % 7
    }

    static func build(events: [ListeningEvent], kind: ReportKind, containing date: Date,
                      now: Date = Date(), calendar: Calendar = calendar(), top: Int = 10) -> ListeningReport {
        let interval = interval(kind, containing: date, calendar: calendar)
        var report = ListeningReport(kind: kind, interval: interval)
        let inPeriod = events.filter { $0.startedAt >= interval.start && $0.startedAt < interval.end && $0.played > 0 }

        let prevInterval = Self.interval(kind, containing: interval.start.addingTimeInterval(-1), calendar: calendar)
        report.previousTotalSeconds = events
            .filter { $0.startedAt >= prevInterval.start && $0.startedAt < prevInterval.end }
            .reduce(0) { $0 + $1.played }

        var songs: [String: RankedItem] = [:]
        var artistMap: [String: RankedItem] = [:]
        var albums: [String: RankedItem] = [:]
        var platforms: [String: (Double, Int)] = [:]
        var dayTotals: [Date: Double] = [:]

        for e in inPeriod {
            report.totalSeconds += e.played
            let counted = e.isQualifiedPlay
            if counted { report.plays += 1 }
            if e.completed { report.completedPlays += 1 }
            let n = counted ? 1 : 0

            var s = songs[e.songKey] ?? RankedItem(key: e.songKey, title: e.title, subtitle: e.artist, plays: 0, seconds: 0, source: e.source)
            s.plays += n; s.seconds += e.played
            songs[e.songKey] = s

            let names = Self.artists(e.artist)
            for name in names {
                let key = SyncKeys.normalize(name)
                var a = artistMap[key] ?? RankedItem(key: "artist:" + key, title: name, subtitle: "", plays: 0, seconds: 0)
                a.plays += n; a.seconds += e.played / Double(names.count)
                artistMap[key] = a
            }

            if !e.album.isEmpty {
                let key = SyncKeys.normalize(e.album) + "|" + SyncKeys.normalize(names.first ?? "")
                var al = albums[key] ?? RankedItem(key: "album:" + key, title: e.album, subtitle: names.first ?? "", plays: 0, seconds: 0, source: e.source)
                al.plays += n; al.seconds += e.played
                albums[key] = al
            }

            let p = platforms[e.source] ?? (0, 0)
            platforms[e.source] = (p.0 + e.played, p.1 + n)

            // Heatmap: spread the play over the hours it covered.
            var t = e.startedAt
            var remaining = e.played
            while remaining > 0.01 {
                let hourStart = calendar.dateInterval(of: .hour, for: t)?.start ?? t
                let hourEnd = hourStart.addingTimeInterval(3600)
                let chunk = min(remaining, hourEnd.timeIntervalSince(t))
                let wd = weekdayIndex(t, calendar: calendar)
                let h = calendar.component(.hour, from: t)
                report.heatmap[wd][h] += chunk
                report.hourTotals[h] += chunk
                report.weekdayTotals[wd] += chunk
                dayTotals[calendar.startOfDay(for: t), default: 0] += chunk
                remaining -= chunk
                t = hourEnd
                if chunk <= 0 { break }
            }
        }

        func ranked(_ d: [String: RankedItem]) -> [RankedItem] {
            d.values.sorted {
                if $0.plays != $1.plays { return $0.plays > $1.plays }
                if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
                return $0.title < $1.title
            }
        }
        report.uniqueSongs = songs.count
        report.uniqueArtists = artistMap.count
        report.topSongs = Array(ranked(songs).prefix(top))
        report.topArtists = Array(ranked(artistMap).prefix(top))
        report.topAlbums = Array(ranked(albums).prefix(top))
        let total = report.totalSeconds
        report.platforms = platforms.map { PlatformShare(source: $0.key, seconds: $0.value.0, plays: $0.value.1,
                                                         fraction: total > 0 ? $0.value.0 / total : 0) }
            .sorted { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.source < $1.source }

        // Days of the period.
        var days: [(Date, Double)] = []
        var day = calendar.startOfDay(for: interval.start)
        while day < interval.end {
            days.append((day, dayTotals[day] ?? 0))
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        report.daily = days.map { (day: $0.0, seconds: $0.1) }
        report.activeDays = days.filter { $0.1 > 0 }.count

        // Streaks (within the period).
        var run = 0
        for (_, secs) in days {
            if secs > 0 { run += 1; report.longestStreak = max(report.longestStreak, run) } else { run = 0 }
        }
        let lastDay = interval.contains(now) ? calendar.startOfDay(for: now) : days.last?.0
        if let lastDay {
            var streak = 0
            var cursor = lastDay
            // Today may not have listening yet: count from yesterday then.
            if (dayTotals[cursor] ?? 0) <= 0, interval.contains(now),
               let y = calendar.date(byAdding: .day, value: -1, to: cursor) { cursor = y }
            while cursor >= interval.start, (dayTotals[cursor] ?? 0) > 0 {
                streak += 1
                guard let prev = calendar.date(byAdding: .day, value: -1, to: cursor) else { break }
                cursor = prev
            }
            report.currentStreak = streak
        }

        // New discoveries: songs whose first-ever play falls in the period.
        var firstPlay: [String: Date] = [:]
        for e in events where e.played > 0 {
            if let f = firstPlay[e.songKey], f <= e.startedAt { continue }
            firstPlay[e.songKey] = e.startedAt
        }
        let discovered = songs.values.filter { item in
            guard let f = firstPlay[item.key] else { return false }
            return f >= interval.start && f < interval.end
        }
        report.discoveryCount = discovered.count
        report.discoveries = Array(ranked(Dictionary(uniqueKeysWithValues: discovered.map { ($0.key, $0) })).prefix(top))
        return report
    }

    /// "12 小时 5 分" / "38 分钟".
    static func formatDuration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes >= 60 {
            let h = minutes / 60, m = minutes % 60
            return m == 0 ? "\(h) 小时" : "\(h) 小时 \(m) 分"
        }
        return "\(minutes) 分钟"
    }
}
