import SwiftUI

/// 听歌报告: weekly / monthly / yearly listening statistics.
@MainActor
struct ListeningReportView: View {
    @Environment(LibraryStore.self) private var library
    @State private var stats = ListeningStatsStore.shared
    @State private var kind: ReportKind = .week
    @State private var anchor = Date()
    @State private var report: ListeningReport?
    @State private var shareImage: Image?
    @State private var confirmClear = false

    private let calendar = ListeningReportBuilder.calendar()

    private var isCurrentPeriod: Bool { report?.interval.contains(Date()) ?? true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("报告", selection: $kind) {
                    ForEach(ReportKind.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)

                periodHeader

                if let report, !report.isEmpty {
                    summaryGrid(report)
                    dailyCard(report)
                    rankedCard("最常听的歌曲", "music.note", report.topSongs, showsArtwork: true)
                    rankedCard("最常听的艺人", "music.mic", report.topArtists, showsArtwork: false)
                    if !report.topAlbums.isEmpty { rankedCard("最常听的专辑", "square.stack", report.topAlbums, showsArtwork: false) }
                    platformCard(report)
                    heatmapCard(report)
                    discoveriesCard(report)
                } else {
                    ContentUnavailableView {
                        Label("这段时间还没有听歌记录", systemImage: "chart.bar")
                    } description: {
                        Text("播放超过 5 秒的歌曲会被计入听歌报告。开启同步后，其他设备上的播放也会汇总到这里。")
                    }
                    .padding(.top, 40)
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("听歌报告")
        .toolbar {
            ToolbarItem {
                if let shareImage, report?.isEmpty == false {
                    ShareLink(item: shareImage, preview: SharePreview("YueTune 听歌报告", image: shareImage)) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
            ToolbarItem {
                Menu {
                    Button("清空听歌统计", systemImage: "trash", role: .destructive) { confirmClear = true }
                        .disabled(stats.events.isEmpty)
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("清空听歌统计？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { stats.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所有周报、月报、年报数据都会被删除；开启同步时，其他设备上的统计也会被清空。最近播放列表不受影响。")
        }
        .onAppear(perform: rebuild)
        .onChange(of: kind) { _, _ in rebuild() }
        .onChange(of: anchor) { _, _ in rebuild() }
        .onChange(of: stats.revision) { _, _ in rebuild() }
    }

    private func rebuild() {
        let r = ListeningReportBuilder.build(events: stats.events, kind: kind, containing: anchor, now: Date(), calendar: calendar)
        report = r
        shareImage = r.isEmpty ? nil : renderShareImage(r)
    }

    // MARK: Header

    private var periodHeader: some View {
        HStack {
            Button {
                anchor = ListeningReportBuilder.shift(anchor, kind: kind, by: -1, calendar: calendar)
            } label: {
                Image(systemName: "chevron.left").frame(width: 36, height: 36)
            }
            Spacer()
            VStack(spacing: 2) {
                Text(report.map { ReportText.title($0, calendar: calendar) } ?? "").font(.title3.bold())
                if let report, kind == .week {
                    Text(ReportText.range(report.interval, calendar: calendar)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                anchor = ListeningReportBuilder.shift(anchor, kind: kind, by: 1, calendar: calendar)
            } label: {
                Image(systemName: "chevron.right").frame(width: 36, height: 36)
            }
            .disabled(isCurrentPeriod)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 16)
    }

    // MARK: Summary

    private func summaryGrid(_ r: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("听歌时长").font(.subheadline).foregroundStyle(.secondary)
                Text(ListeningReportBuilder.formatDuration(r.totalSeconds))
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.accentColor)
                if let change = r.changeFromPrevious {
                    Text(ReportText.change(change, kind: kind))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                statTile("播放", "\(r.plays) 次")
                statTile("歌曲", "\(r.uniqueSongs) 首")
                statTile("艺人", "\(r.uniqueArtists) 位")
                statTile("活跃", "\(r.activeDays) 天")
                statTile("连续听歌", "\(r.currentStreak) 天")
                statTile("最长连续", "\(r.longestStreak) 天")
            }
        }
        .reportCard()
    }

    private func statTile(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(value).font(.headline.monospacedDigit())
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Daily

    private func dailyCard(_ r: ListeningReport) -> some View {
        let bars = ReportText.bars(r, calendar: calendar)
        let maxValue = max(bars.map(\.seconds).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 10) {
            cardTitle(kind == .year ? "每月听歌时长" : "每日听歌时长", "chart.bar.fill")
            HStack(alignment: .bottom, spacing: bars.count > 20 ? 2 : 6) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, bar in
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(bar.seconds > 0 ? Color.accentColor.gradient : Color.secondary.opacity(0.15).gradient)
                            .frame(height: max(3, 110 * bar.seconds / maxValue))
                        if !bar.label.isEmpty {
                            Text(bar.label).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 130, alignment: .bottom)
            if r.daily.count > 0 {
                Text("平均每天 \(ListeningReportBuilder.formatDuration(r.totalSeconds / Double(max(1, ReportText.elapsedDays(r, calendar: calendar)))))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .reportCard()
    }

    // MARK: Rankings

    private func rankedCard(_ title: String, _ symbol: String, _ items: [RankedItem], showsArtwork: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            cardTitle(title, symbol)
            ForEach(Array(items.prefix(10).enumerated()), id: \.element.id) { index, item in
                HStack(spacing: 12) {
                    Text("\(index + 1)")
                        .font(.callout.monospacedDigit().weight(index < 3 ? .bold : .regular))
                        .foregroundStyle(index < 3 ? Color.accentColor : .secondary)
                        .frame(width: 24)
                    if showsArtwork {
                        ArtworkView(trackID: artworkID(for: item.key), cornerRadius: 5, pixelSize: 100)
                            .frame(width: 40, height: 40)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).lineLimit(1)
                        if !item.subtitle.isEmpty {
                            Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(item.plays) 次").font(.callout.monospacedDigit())
                        Text(ListeningReportBuilder.formatDuration(item.seconds)).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .reportCard()
    }

    private func artworkID(for key: String) -> UUID? {
        if SyncKeys.isRemote(key) { return StableID.uuid(for: String(key.dropFirst(2))) }
        return library.localTracksBySyncKey()[key]?.id
    }

    // MARK: Platforms

    private func platformCard(_ r: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            cardTitle("平台占比", "chart.pie.fill")
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(r.platforms) { p in
                        Rectangle()
                            .fill(ReportText.color(for: p.source))
                            .frame(width: max(2, (geo.size.width - CGFloat(r.platforms.count - 1) * 2) * p.fraction))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 14)
            ForEach(r.platforms) { p in
                HStack {
                    Circle().fill(ReportText.color(for: p.source)).frame(width: 10, height: 10)
                    Text(ReportText.platformName(p.source))
                    Spacer()
                    Text("\(Int((p.fraction * 100).rounded()))%").monospacedDigit()
                    Text(ListeningReportBuilder.formatDuration(p.seconds)).font(.caption).foregroundStyle(.secondary)
                        .frame(minWidth: 70, alignment: .trailing)
                }
                .font(.callout)
            }
        }
        .reportCard()
    }

    // MARK: Heatmap

    private func heatmapCard(_ r: ListeningReport) -> some View {
        let maxCell = max(r.heatmap.flatMap { $0 }.max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 10) {
            cardTitle("听歌时段", "square.grid.4x3.fill")
            VStack(spacing: 3) {
                ForEach(0..<7, id: \.self) { day in
                    HStack(spacing: 3) {
                        Text(ListeningReportBuilder.weekdayNames[day]).font(.system(size: 10)).foregroundStyle(.secondary)
                            .frame(width: 28, alignment: .leading)
                        ForEach(0..<24, id: \.self) { hour in
                            let v = r.heatmap[day][hour]
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(v > 0 ? Color.accentColor.opacity(0.15 + 0.85 * v / maxCell) : Color.secondary.opacity(0.1))
                                .aspectRatio(1, contentMode: .fit)
                        }
                    }
                }
                HStack(spacing: 3) {
                    Spacer().frame(width: 28)
                    ForEach(0..<24, id: \.self) { hour in
                        Text(hour % 6 == 0 ? "\(hour)" : "").font(.system(size: 9)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            if let hour = r.busiestHour, let day = r.busiestWeekday {
                Text("最常在\(ListeningReportBuilder.weekdayNames[day])、\(ReportText.hourName(hour))听歌")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .reportCard()
    }

    // MARK: Discoveries

    private func discoveriesCard(_ r: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            cardTitle("新发现", "sparkles")
            Text(r.discoveryCount > 0 ? "这段时间第一次听了 \(r.discoveryCount) 首歌" : "这段时间听的都是老歌")
                .font(.callout)
            ForEach(r.discoveries.prefix(5)) { item in
                HStack(spacing: 12) {
                    ArtworkView(trackID: artworkID(for: item.key), cornerRadius: 5, pixelSize: 100)
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).lineLimit(1)
                        Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text("\(item.plays) 次").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .reportCard()
    }

    private func cardTitle(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(.primary)
            .labelStyle(TintedIconLabelStyle())
    }

    // MARK: Share

    private func renderShareImage(_ r: ListeningReport) -> Image? {
        let card = ReportShareCard(report: r, title: ReportText.title(r, calendar: calendar),
                                   range: ReportText.range(r.interval, calendar: calendar))
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        guard let cg = renderer.cgImage else { return nil }
        return Image(decorative: cg, scale: 3)
    }
}

private struct TintedIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon.foregroundStyle(Color.accentColor)
            configuration.title
        }
    }
}

private extension View {
    func reportCard() -> some View {
        self
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 16)
    }
}

// MARK: - Text helpers

@MainActor
enum ReportText {
    static func title(_ r: ListeningReport, calendar: Calendar) -> String {
        let start = r.interval.start
        let year = calendar.component(.yearForWeekOfYear, from: start)
        switch r.kind {
        case .week: return "\(year) 年第 \(calendar.component(.weekOfYear, from: start)) 周"
        case .month: return "\(calendar.component(.year, from: start)) 年 \(calendar.component(.month, from: start)) 月"
        case .year: return "\(calendar.component(.year, from: start)) 年"
        }
    }

    static func range(_ interval: DateInterval, calendar: Calendar) -> String {
        let end = interval.end.addingTimeInterval(-1)
        func md(_ d: Date) -> String { "\(calendar.component(.month, from: d))月\(calendar.component(.day, from: d))日" }
        return "\(md(interval.start)) – \(md(end))"
    }

    static func change(_ change: Double, kind: ReportKind) -> String {
        let unit = kind == .week ? "上周" : kind == .month ? "上月" : "去年"
        let pct = Int((abs(change) * 100).rounded())
        if pct == 0 { return "与\(unit)持平" }
        return change > 0 ? "比\(unit)多 \(pct)%" : "比\(unit)少 \(pct)%"
    }

    static func hourName(_ hour: Int) -> String {
        switch hour {
        case 0..<5: return "凌晨 \(hour) 点"
        case 5..<12: return "上午 \(hour) 点"
        case 12..<13: return "中午 12 点"
        case 13..<18: return "下午 \(hour - 12) 点"
        default: return "晚上 \(hour - 12) 点"
        }
    }

    static func platformName(_ id: String) -> String {
        if id == "local" { return "本地" }
        return PluginManager.shared.platform(id)?.shortName ?? id
    }

    static func color(for id: String) -> Color {
        if id == "local" { return .gray }
        return PlatformStyle.colors(for: PluginManager.shared.platform(id))[0]
    }

    struct Bar { var label: String; var seconds: Double }

    /// Days of a week / month, months of a year.
    static func bars(_ r: ListeningReport, calendar: Calendar) -> [Bar] {
        switch r.kind {
        case .week:
            return r.daily.enumerated().map { i, d in Bar(label: ListeningReportBuilder.weekdayNames[i % 7].replacingOccurrences(of: "周", with: ""), seconds: d.seconds) }
        case .month:
            return r.daily.map { d in
                let day = calendar.component(.day, from: d.day)
                return Bar(label: day == 1 || day % 5 == 0 ? "\(day)" : "", seconds: d.seconds)
            }
        case .year:
            var months = Array(repeating: 0.0, count: 12)
            for d in r.daily { months[calendar.component(.month, from: d.day) - 1] += d.seconds }
            return months.enumerated().map { Bar(label: "\($0.offset + 1)", seconds: $0.element) }
        }
    }

    /// Days of the period up to today (for the daily average).
    static func elapsedDays(_ r: ListeningReport, calendar: Calendar) -> Int {
        guard r.interval.contains(Date()) else { return r.daily.count }
        let today = calendar.startOfDay(for: Date())
        return r.daily.filter { $0.day <= today }.count
    }
}

// MARK: - Share card

/// Summary card rendered to an image for the share sheet.
@MainActor
struct ReportShareCard: View {
    let report: ListeningReport
    let title: String
    let range: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("YueTune \(report.kind.title)").font(.system(size: 15, weight: .semibold)).opacity(0.85)
                    Text(title).font(.system(size: 24, weight: .bold))
                    Text(range).font(.system(size: 12)).opacity(0.75)
                }
                Spacer()
                Image(systemName: "waveform").font(.system(size: 30, weight: .bold)).opacity(0.85)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("听歌时长").font(.system(size: 13)).opacity(0.8)
                Text(ListeningReportBuilder.formatDuration(report.totalSeconds))
                    .font(.system(size: 40, weight: .heavy, design: .rounded))
            }
            HStack(spacing: 0) {
                stat("\(report.plays)", "次播放")
                stat("\(report.uniqueSongs)", "首歌曲")
                stat("\(report.uniqueArtists)", "位艺人")
                stat("\(report.discoveryCount)", "首新歌")
            }
            if !report.topSongs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("最常听").font(.system(size: 13, weight: .semibold)).opacity(0.8)
                    ForEach(Array(report.topSongs.prefix(5).enumerated()), id: \.offset) { i, song in
                        HStack(spacing: 8) {
                            Text("\(i + 1)").font(.system(size: 14, weight: .bold, design: .rounded)).frame(width: 18)
                            Text(song.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text(song.subtitle).font(.system(size: 12)).opacity(0.75).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            if let artist = report.topArtists.first {
                HStack {
                    Text("最爱艺人").font(.system(size: 13)).opacity(0.8)
                    Text(artist.title).font(.system(size: 15, weight: .bold))
                    Spacer()
                    if report.longestStreak > 1 {
                        Text("最长连续 \(report.longestStreak) 天").font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.white.opacity(0.2), in: Capsule())
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(width: 360)
        .background(
            LinearGradient(colors: [Color(red: 0.93, green: 0.36, blue: 0.56), Color(red: 0.62, green: 0.24, blue: 0.62)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private func stat(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.system(size: 20, weight: .bold, design: .rounded))
            Text(title).font(.system(size: 11)).opacity(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
