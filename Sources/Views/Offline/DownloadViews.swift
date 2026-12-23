import SwiftUI

/// Navigation values for the offline pages.
enum OfflineRoute: Hashable {
    case downloads
    case downloaded
}

enum DownloadQualities {
    static let tiers = ["standard", "higher", "exhigh", "lossless", "hires", "jymaster"]

    static func title(_ tier: String?) -> String {
        guard let tier else { return "" }
        return PluginPlaybackResolver.qualityTitles[tier] ?? tier
    }
}

// MARK: - 已下载

/// Songs downloaded for offline playback (资料库 → 已下载).
@MainActor
struct DownloadedSongsView: View {
    @Environment(PlayerService.self) private var player
    @State private var downloads = DownloadManager.shared
    @State private var query = ""

    private var tracks: [Track] {
        let all = downloads.downloadedTracks
        return query.isEmpty ? all : all.filter { $0.matches(query) }
    }

    var body: some View {
        Group {
            if downloads.completed.isEmpty {
                ContentUnavailableView {
                    Label("还没有下载的歌曲", systemImage: "arrow.down.circle")
                } description: {
                    Text("在歌曲、专辑或歌单的菜单里选择“下载”，下载后可以离线播放。")
                }
            } else {
                List {
                    Section {
                        PlayShuffleButtons(tracks: tracks)
                            .listRowSeparator(.hidden)
                    } footer: {
                        Text("\(downloads.completed.count) 首 · \(downloads.usageBytes.byteText)")
                    }
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        TrackRow(track: track)
                            .onTapGesture { player.play(tracks, startAt: index) }
                            .contextMenu { TrackContextMenu(track: track) }
                            .swipeActions {
                                Button("删除", systemImage: "trash", role: .destructive) {
                                    if let id = track.remoteSong?.id { downloads.delete(id) }
                                }
                            }
                    }
                }
                .searchable(text: $query, prompt: "搜索已下载")
            }
        }
        .navigationTitle("已下载")
        .toolbar {
            ToolbarItem {
                NavigationLink { DownloadsView() } label: {
                    Label("下载管理", systemImage: "arrow.down.to.line.circle")
                }
            }
        }
    }
}

// MARK: - 下载管理

@MainActor
struct DownloadsView: View {
    @State private var downloads = DownloadManager.shared
    @State private var confirmDeleteAll = false

    var body: some View {
        List {
            Section {
                NavigationLink { DownloadedSongsView() } label: {
                    HStack {
                        Label("已下载", systemImage: "arrow.down.circle")
                        Spacer()
                        Text("\(downloads.completed.count) 首 · \(downloads.usageBytes.byteText)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            let pending = downloads.pending
            if pending.isEmpty {
                Section {
                    Text("没有进行中的下载").foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(pending) { record in
                        DownloadRow(record: record)
                            .swipeActions {
                                Button("删除", systemImage: "trash", role: .destructive) { downloads.delete(record.id) }
                            }
                            .contextMenu { DownloadRowActions(record: record) }
                    }
                } header: {
                    Text("下载队列（\(pending.count)）")
                } footer: {
                    Text("同时下载 \(DownloadManager.maxConcurrent) 首。加密音频下载完成后会自动解密，封面和歌词一起保存。")
                }
            }
            Section {
                Picker("默认下载音质", selection: $downloads.quality) {
                    ForEach(DownloadQualities.tiers, id: \.self) { Text(DownloadQualities.title($0)).tag($0) }
                }
                Toggle("下载前选择音质", isOn: $downloads.askQuality)
                Toggle("允许使用蜂窝网络", isOn: $downloads.allowsCellular)
            } header: {
                Text("设置")
            } footer: {
                Text("平台没有所选音质时，自动使用它能提供的最高一档。")
            }
        }
        .navigationTitle("下载管理")
        .toolbar {
            ToolbarItem {
                Menu {
                    Button("全部开始", systemImage: "play.circle") { downloads.resumeAll() }
                    Button("全部暂停", systemImage: "pause.circle") { downloads.pauseAll() }
                    Button("清除失败的任务", systemImage: "xmark.circle") { downloads.clearFailed() }
                    Divider()
                    Button("删除全部下载…", systemImage: "trash", role: .destructive) { confirmDeleteAll = true }
                } label: {
                    Label("更多", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("删除全部下载？", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("删除全部", role: .destructive) { downloads.deleteAll() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已下载的歌曲、封面和歌词都会从本机删除。")
        }
    }
}

@MainActor
struct DownloadRow: View {
    let record: DownloadRecord
    @State private var downloads = DownloadManager.shared

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(trackID: record.track.id, cornerRadius: 5, pixelSize: 120)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.track.title).lineLimit(1)
                Text("\(record.track.artist) · \(DownloadQualities.title(record.servedQuality ?? record.quality))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if record.state == .downloading || record.state == .paused {
                    ProgressView(value: record.progress)
                        .tint(record.state == .paused ? Color.secondary : Color.accentColor)
                }
                Text(statusText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(record.state == .failed ? Color.red : Color.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            actionButton
        }
        .padding(.vertical, 2)
    }

    private var statusText: String {
        switch record.state {
        case .queued: return "等待中"
        case .downloading:
            if record.totalBytes > 0 {
                return "\(record.receivedBytes.byteText) / \(record.totalBytes.byteText)"
            }
            return record.receivedBytes > 0 ? record.receivedBytes.byteText : "正在获取下载地址…"
        case .processing: return "正在解密并保存封面、歌词…"
        case .paused: return "已暂停" + (record.totalBytes > 0 ? " · \(Int(record.progress * 100))%" : "")
        case .failed: return "失败：\(record.error ?? "未知错误")"
        case .completed: return "已完成"
        }
    }

    @ViewBuilder
    private var actionButton: some View {
        switch record.state {
        case .queued, .downloading:
            Button { downloads.pause(record.id) } label: {
                Image(systemName: "pause.circle").font(.title2)
            }
            .buttonStyle(.borderless)
            .help("暂停")
        case .paused:
            Button { downloads.resume(record.id) } label: {
                Image(systemName: "play.circle").font(.title2)
            }
            .buttonStyle(.borderless)
            .help("继续")
        case .failed:
            Button { downloads.retry(record.id) } label: {
                Image(systemName: "arrow.clockwise.circle").font(.title2)
            }
            .buttonStyle(.borderless)
            .help("重试")
        case .processing:
            ProgressView().controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
        }
    }
}

@MainActor
struct DownloadRowActions: View {
    let record: DownloadRecord
    @State private var downloads = DownloadManager.shared

    var body: some View {
        switch record.state {
        case .queued, .downloading:
            Button("暂停", systemImage: "pause") { downloads.pause(record.id) }
        case .paused:
            Button("继续", systemImage: "play") { downloads.resume(record.id) }
        case .failed:
            Button("重试", systemImage: "arrow.clockwise") { downloads.retry(record.id) }
        default:
            EmptyView()
        }
        Button("删除", systemImage: "trash", role: .destructive) { downloads.delete(record.id) }
    }
}

// MARK: - Menus

/// 下载 / 删除下载 entry for a song menu (online songs only).
@MainActor
struct DownloadMenuItems: View {
    let track: Track
    @Environment(UIState.self) private var ui
    @State private var downloads = DownloadManager.shared

    var body: some View {
        if let song = track.remoteSong {
            if let record = downloads.record(for: song.id) {
                switch record.state {
                case .completed:
                    Button("删除下载", systemImage: "trash") { downloads.delete(song.id) }
                case .failed, .paused:
                    Button("继续下载", systemImage: "arrow.down.circle") { downloads.resume(song.id) }
                    Button("取消下载", systemImage: "xmark.circle") { downloads.delete(song.id) }
                default:
                    Button("取消下载", systemImage: "xmark.circle") { downloads.delete(song.id) }
                }
            } else {
                Button("下载", systemImage: "arrow.down.circle") { ui.requestDownload([track]) }
            }
        }
    }
}

/// Small "downloaded" mark shown next to song titles.
@MainActor
struct DownloadedMark: View {
    let songKey: String?

    var body: some View {
        if let songKey, DownloadManager.shared.isDownloaded(songKey) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption2)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("已下载")
        }
    }
}

// MARK: - Quality choice

/// Presents the quality choice for `UIState.downloadRequest`.
@MainActor
struct DownloadQualityDialog: ViewModifier {
    @Environment(UIState.self) private var ui
    @State private var downloads = DownloadManager.shared

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: binding, titleVisibility: .visible) {
            ForEach(DownloadQualities.tiers, id: \.self) { tier in
                Button(DownloadQualities.title(tier) + (tier == downloads.quality ? "（默认）" : "")) {
                    start(tier)
                }
            }
            Button("取消", role: .cancel) { ui.downloadRequest = nil }
        } message: {
            Text("平台没有所选音质时，自动使用它能提供的最高一档。")
        }
    }

    private var title: String {
        let count = ui.downloadRequest?.count ?? 0
        return count == 1 ? "下载“\(ui.downloadRequest?.first?.title ?? "")”" : "下载 \(count) 首歌曲"
    }

    private var binding: Binding<Bool> {
        Binding(get: { ui.downloadRequest != nil }, set: { if !$0 { ui.downloadRequest = nil } })
    }

    private func start(_ tier: String) {
        guard let tracks = ui.downloadRequest else { return }
        ui.downloadRequest = nil
        let added = downloads.enqueue(tracks, quality: tier)
        PluginUI.shared.toast(added > 0 ? "已加入下载：\(added) 首" : "这些歌曲已经下载过了")
    }
}

extension View {
    func downloadQualityDialog() -> some View { modifier(DownloadQualityDialog()) }
}
