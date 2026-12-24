import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// 设置 (presented as a sheet), modeled on the original YueTune settings.
@MainActor
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var plugins = PluginManager.shared
    @State private var accounts = AccountStore.shared
    @State private var addAccount: AddAccountTarget?
    @State private var updates = AccountUpdateTracker()
    @State private var refreshingAccounts: Set<UUID> = []
    @State private var notice: String?
    @State private var isImporting = false
    @State private var deepLink: SettingsDeepLink?
    @State private var visibility = PlatformVisibilityStore.shared
    @Environment(UIState.self) private var ui

    /// Platforms that get a card: every platform that can sign in.
    private var loginablePlatforms: [PlatformSource] {
        plugins.platformSources.filter { $0.canLogin && $0.mode != .disabled }
    }

    /// The account a platform's card shows: its active one, else its newest.
    private func cardAccount(_ platformID: String) -> PluginAccount? {
        accounts.activeAccount(for: platformID) ?? accounts.accounts(for: platformID).last
    }

    private var cards: [AccountCardEntry] {
        var map: [String: String] = [:]
        for account in accounts.accounts {
            if let a = cardAccount(account.sourceID) { map[account.sourceID] = a.id.uuidString }
        }
        return AccountCardRules.cards(platforms: loginablePlatforms.map(\.id), accounts: map,
                                      visibility: visibility.visibility)
    }

    @ViewBuilder
    private func accountMenu(_ entry: AccountCardEntry) -> some View {
        let name = plugins.platform(entry.platformID)?.name ?? entry.platformID
        Button(entry.shown ? "不在推荐和音乐库中显示" : "在推荐和音乐库中显示",
               systemImage: entry.shown ? "minus.circle" : "checkmark.circle") { toggle(entry) }
        if let account = cardAccount(entry.platformID) {
            let others = accounts.accounts(for: entry.platformID).filter { $0.id != account.id }
            if !account.isActive {
                Button("使用这个账号", systemImage: "checkmark") { Task { await accounts.activate(account.id) } }
            }
            ForEach(others) { other in
                Button("切换到 \(other.nickname)", systemImage: "arrow.left.arrow.right") {
                    Task { await accounts.activate(other.id) }
                }
            }
            Button("登录其他账号", systemImage: "person.crop.circle.badge.plus") {
                addAccount = AddAccountTarget(sourceID: entry.platformID)
            }
            Button("刷新会员状态", systemImage: "arrow.clockwise") { refresh(account.id) }
            Button("退出登录", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                Task { await accounts.logout(account.id) }
            }
        } else if plugins.platform(entry.platformID)?.canLogin == true {
            Button("登录\(name)", systemImage: "person.crop.circle.badge.plus") {
                addAccount = AddAccountTarget(sourceID: entry.platformID)
            }
        }
    }

    /// Tapping a card only selects (✓) or deselects (—) the platform, like the
    /// original. Then 「正在更新账号…」 shows briefly while the selected
    /// account's membership is looked up again.
    private func toggle(_ entry: AccountCardEntry) {
        withAnimation(.easeOut(duration: 0.2)) { visibility.toggle(entry.platformID) }
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
        let account = visibility.isShown(entry.platformID) ? accounts.activeAccount(for: entry.platformID) : nil
        let started = Date().timeIntervalSince1970
        let token = withAnimation(.easeOut(duration: 0.2)) { updates.begin() }
        Task {
            if let account {
                refreshingAccounts.insert(account.id)
                await accounts.refreshMembership(account.id)
                refreshingAccounts.remove(account.id)
            }
            let wait = AccountUpdateTracker.remainingDelay(started: started, now: Date().timeIntervalSince1970)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            withAnimation(.easeOut(duration: 0.25)) { updates.end(token) }
        }
    }

    private func refresh(_ accountID: UUID) {
        refreshingAccounts.insert(accountID)
        Task {
            await accounts.refreshMembership(accountID)
            refreshingAccounts.remove(accountID)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                let list = cards
                if !list.isEmpty {
                    Section {
                        ForEach(list) { entry in
                            let account = cardAccount(entry.platformID)
                            AccountCardView(account: account, source: plugins.platform(entry.platformID),
                                            shown: entry.shown,
                                            refreshing: account.map { refreshingAccounts.contains($0.id) } ?? false)
                                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                                .onTapGesture { toggle(entry) }
                                .contextMenu { accountMenu(entry) }
                        }
                    } header: {
                        Text("账号管理")
                    }
                }

                Section {
                    let busy = updates.isUpdating
                    Button { addAccount = AddAccountTarget(sourceID: nil) } label: {
                        SettingsRowLabel(title: "登录账号", systemImage: "person.crop.circle.badge.plus", tinted: !busy)
                    }
                    Button { exportAccounts() } label: {
                        SettingsRowLabel(title: "导出登录数据到剪贴板", systemImage: "square.and.arrow.up", tinted: !busy)
                    }
                    .disabled(accounts.accounts.isEmpty)
                    Button { importAccounts() } label: {
                        SettingsRowLabel(title: "从剪贴板导入登录数据", systemImage: "square.and.arrow.down", tinted: !busy)
                    }
                    .disabled(isImporting)
                    if busy {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在更新账号…").font(.footnote).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .transition(.opacity)
                    }
                }

                Section {
                    NavigationLink { GeneralSettingsView() } label: {
                        SettingsRowLabel(title: "通用", systemImage: "gearshape")
                    }
                    NavigationLink { AutoMixSettingsView() } label: {
                        SettingsRowLabel(title: "AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                                         value: AutoMixPreferences.shared.settings.enabled ? "已开启" : "未开启")
                    }
                }

                Section {
                    NavigationLink { CustomSourcesView() } label: {
                        SettingsRowLabel(title: "自定义源管理", systemImage: "waveform.badge.plus",
                                         value: LXSourceManager.shared.items.isEmpty ? nil : "\(LXSourceManager.shared.enabledCount)")
                    }
                    NavigationLink { PluginsView() } label: {
                        SettingsRowLabel(title: "插件", systemImage: "puzzlepiece.extension", value: "\(plugins.installedCount)")
                    }
                }

                Section {
                    NavigationLink { StorageSettingsView() } label: {
                        SettingsRowLabel(title: "存储空间", systemImage: "externaldrive")
                    }
                    NavigationLink { SyncSettingsView() } label: {
                        SettingsRowLabel(title: "iCloud 同步", systemImage: "icloud",
                                         value: SyncManager.shared.backend == .off ? "已关闭" : SyncManager.shared.backend.title)
                    }
                }

                Section {
                    NavigationLink { RunLogView() } label: {
                        SettingsRowLabel(title: "运行日志", systemImage: "list.bullet.rectangle")
                    }
                    NavigationLink { AboutView() } label: {
                        SettingsRowLabel(title: "关于", systemImage: "info.circle")
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .background { Color.clear.pluginInstallFlow() }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { ToolbarRoundLabel(text: "完成") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("完成")
                }
            }
            .sheet(item: $addAccount) { target in
                AddAccountSheet(initialSourceID: target.sourceID)
            }
            .navigationDestination(item: $deepLink) { link in
                switch link {
                case .pluginSources: PluginSourcesView()
                case .plugins: PluginsView()
                }
            }
            .onAppear {
                if let link = ui.settingsDeepLink {
                    ui.settingsDeepLink = nil
                    deepLink = link
                }
            }
            .alert("提示", isPresented: Binding(get: { notice != nil || accounts.lastError != nil },
                                              set: { if !$0 { notice = nil; accounts.lastError = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(notice ?? accounts.lastError ?? "")
            }
        }
        .tint(Color.accentColor)
        .pluginUIPresenter(level: 1)
    }

    private func exportAccounts() {
        let text = accounts.exportText()
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        notice = "已复制 \(accounts.accounts.count) 个账号的登录数据。其中包含登录凭证，请勿分享给他人。"
    }

    private func importAccounts() {
        #if canImport(UIKit)
        let text = UIPasteboard.general.string ?? ""
        #else
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        #endif
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                let count = try await accounts.importText(text)
                if accounts.lastError == nil { notice = "已导入 \(count) 个账号" }
            } catch {
                notice = error.localizedDescription
            }
        }
    }
}

/// Opens 添加音乐平台账号, optionally on one platform.
struct AddAccountTarget: Identifiable {
    let sourceID: String?
    var id: String { sourceID ?? "-" }
}

// MARK: - Source modes (plugin detail)

@MainActor
struct SourceModeRow: View {
    let source: PlatformSource
    @State private var plugins = PluginManager.shared

    var body: some View {
        Picker(selection: Binding(get: { source.mode }, set: { plugins.setMode($0, for: source.id) })) {
            ForEach(SourceMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
        } label: {
            HStack(spacing: 10) {
                SourceMarkView(source: source, size: 20, color: PlatformStyle.colors(for: source)[0])
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.name)
                    Text(capabilitySummary).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var capabilitySummary: String {
        var parts: [String] = []
        if source.canSearch { parts.append("搜索") }
        if source.canPlay { parts.append(source.acceptsForeignSongs ? "音源（换源）" : "播放") }
        if source.descriptor?.has("lyrics@1") == true { parts.append("歌词") }
        if source.canLogin { parts.append("登录") }
        if source.descriptor == nil { return "插件未运行" }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

// MARK: - 存储空间

@MainActor
struct StorageSettingsView: View {
    @Environment(LibraryStore.self) private var library
    @State private var plugins = PluginManager.shared
    @State private var downloads = DownloadManager.shared
    @State private var usage = StorageUsage()
    @State private var cacheEnabled = AudioCache.shared.isEnabled
    @State private var cacheLimit = AudioCache.shared.limitMB
    @State private var confirmDeleteDownloads = false
    @State private var confirmClearArtwork = false

    struct StorageUsage {
        var cache: Int64 = 0
        var cacheCount = 0
        var downloads: Int64 = 0
        var artwork: Int64 = 0
        var lyrics: Int64 = 0
        var plugins: Int64 = 0
        var pluginData: Int64 = 0
        var loaded = false

        var total: Int64 { cache + downloads + artwork + lyrics + plugins + pluginData }
    }

    var body: some View {
        Form {
            Section {
                StorageBar(usage: usage)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                usageRow("在线音频缓存", usage.cache, detail: usage.cacheCount > 0 ? "\(usage.cacheCount) 首" : nil, color: .pink)
                usageRow("已下载歌曲", usage.downloads, detail: "\(downloads.completed.count) 首", color: .purple)
                usageRow("封面缓存", usage.artwork, color: .orange)
                usageRow("歌词", usage.lyrics, color: .teal)
                usageRow("已安装插件", usage.plugins, color: .blue)
                usageRow("插件数据", usage.pluginData, color: .gray)
            } header: {
                Text("占用 · 共 \(usage.total.byteText)")
            }

            Section {
                Toggle("边听边缓存", isOn: $cacheEnabled)
                    .onChange(of: cacheEnabled) { _, on in
                        AudioCache.shared.isEnabled = on
                        AppLog.shared.add(.info, LogCategory.settings, "边听边缓存：\(on ? "开启" : "关闭")")
                        refresh()
                    }
                Picker("缓存上限", selection: $cacheLimit) {
                    ForEach(CacheLimits.choices, id: \.self) { Text(CacheLimits.title($0)).tag($0) }
                }
                .disabled(!cacheEnabled)
                .onChange(of: cacheLimit) { _, mb in
                    AudioCache.shared.limitMB = mb
                    AppLog.shared.add(.info, LogCategory.settings, "缓存上限：\(CacheLimits.title(mb))")
                    refresh()
                }
                Button("清除在线音频缓存", role: .destructive) {
                    let freed = usage.cache
                    plugins.clearAudioCache()
                    AppLog.shared.add(.info, LogCategory.cache, "已清除在线音频缓存（\(freed.byteText)）")
                    refresh()
                }
                .disabled(usage.cache == 0)
            } header: {
                Text("缓存")
            } footer: {
                Text("播放过的在线歌曲会保存在本机（加密音频保存解密后的文件），再次播放时不用联网。超过上限时，最久没有播放的歌曲会先被清理。正在播放的歌曲不会被清理。")
            }

            Section {
                NavigationLink { DownloadsView() } label: {
                    HStack {
                        Text("下载管理")
                        Spacer()
                        if downloads.activeCount > 0 {
                            Text("\(downloads.activeCount) 首进行中").foregroundStyle(.secondary)
                        }
                    }
                }
                Picker("默认下载音质", selection: $downloads.quality) {
                    ForEach(DownloadQualities.tiers, id: \.self) { Text(DownloadQualities.title($0)).tag($0) }
                }
                Button("删除全部下载…", role: .destructive) { confirmDeleteDownloads = true }
                    .disabled(downloads.records.isEmpty)
            } header: {
                Text("下载")
            }

            Section {
                Button("清除封面缓存", role: .destructive) { confirmClearArtwork = true }
                    .disabled(usage.artwork == 0)
            } footer: {
                Text("只清除在线歌曲的封面，之后会重新下载。本地歌曲和已下载歌曲的封面会保留。")
            }
        }
        .navigationTitle("存储空间")
        .onAppear(perform: refresh)
        .confirmationDialog("删除全部下载？", isPresented: $confirmDeleteDownloads, titleVisibility: .visible) {
            Button("删除全部", role: .destructive) {
                let count = downloads.records.count
                downloads.deleteAll()
                AppLog.shared.add(.info, LogCategory.download, "已删除全部下载（\(count) 首）")
                refresh()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已下载的歌曲、封面和歌词都会从本机删除。")
        }
        .confirmationDialog("清除封面缓存？", isPresented: $confirmClearArtwork, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                let freed = usage.artwork
                clearArtwork()
                AppLog.shared.add(.info, LogCategory.cache, "已清除封面缓存（\(freed.byteText)）")
                refresh()
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func usageRow(_ title: String, _ bytes: Int64, detail: String? = nil, color: Color) -> some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(title)
            Spacer()
            if let detail { Text(detail).foregroundStyle(.tertiary) }
            Text(usage.loaded ? bytes.byteText : "…").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func refresh() {
        let cache = AudioCache.shared.usage
        let pluginUsage = plugins.storageUsage
        Task {
            let sizes = await Task.detached(priority: .userInitiated) {
                (PluginPaths.directorySize(DownloadManager.directory),
                 PluginPaths.directorySize(AppPaths.artworkDirectory),
                 PluginPaths.directorySize(AppPaths.lyricsDirectory))
            }.value
            usage = StorageUsage(cache: cache.bytes, cacheCount: cache.count, downloads: sizes.0, artwork: sizes.1,
                                 lyrics: sizes.2, plugins: pluginUsage.plugins, pluginData: pluginUsage.data, loaded: true)
        }
    }

    /// Removes online songs' covers; local files' covers can't be re-read
    /// from the original file, so they stay. Downloaded covers are restored.
    private func clearArtwork() {
        let keep = Set(library.tracks.map { $0.id.uuidString + ".jpg" })
        let dir = AppPaths.artworkDirectory
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in files where !keep.contains(name) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
        ArtworkCache.shared.purgeMemory()
        for record in downloads.completed { downloads.restoreArtworkIfNeeded(record.id) }
    }
}

/// Stacked usage bar for 存储空间.
@MainActor
struct StorageBar: View {
    let usage: StorageSettingsView.StorageUsage

    var body: some View {
        let parts: [(Int64, Color)] = [(usage.cache, .pink), (usage.downloads, .purple), (usage.artwork, .orange),
                                       (usage.lyrics, .teal), (usage.plugins, .blue), (usage.pluginData, .gray)]
        let total = max(usage.total, 1)
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    if part.0 > 0 {
                        part.1.frame(width: max(2, geo.size.width * CGFloat(Double(part.0) / Double(total))))
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 10)
        .background(Color.secondary.opacity(0.15))
        .clipShape(Capsule())
    }
}

// MARK: - 关于

@MainActor
struct AboutView: View {
    @State private var updates = UpdateChecker.shared
    private var marketingVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("版本", value: marketingVersion)
                LabeledContent("构建", value: buildNumber == "1" ? "本地构建" : "build-\(buildNumber)")
                LabeledContent("插件兼容", value: ".codaplugin（格式 \(CodaCompat.formatVersion)）")
                LabeledContent("插件接口版本", value: CodaCompat.hostVersion)
            }
            Section {
                Button {
                    Task { await updates.check(manual: true) }
                } label: {
                    HStack {
                        Text("检查更新")
                        Spacer()
                        if updates.isChecking {
                            ProgressView()
                        } else if let available = updates.available {
                            Text("有新版本 \(available.tag)").foregroundStyle(Color.accentColor)
                        } else if updates.lastChecked != nil {
                            Text("已是最新").foregroundStyle(.secondary)
                        }
                    }
                }
                if let available = updates.available {
                    Link("下载 \(available.tag)", destination: available.url)
                }
                if let error = updates.lastError {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                Link("GitHub · MoeinL/YueTune-Next", destination: URL(string: "https://github.com/MoeinL/YueTune-Next")!)
            } footer: {
                Text("YueTune 不内置任何音乐平台。在线功能全部由你自行安装的第三方插件提供。")
            }
        }
        .navigationTitle("关于")
    }
}
