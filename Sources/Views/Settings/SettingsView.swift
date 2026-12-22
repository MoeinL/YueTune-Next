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
    @State private var selectedAccount: PluginAccount?
    @State private var showLogin = false
    @State private var notice: String?
    @State private var isImporting = false
    @State private var loginSource: String?
    @State private var deepLink: SettingsDeepLink?
    @Environment(UIState.self) private var ui

    /// Platforms that can sign in but have no saved account yet.
    private var signedOutPlatforms: [PlatformSource] {
        plugins.platformSources.filter { $0.canLogin && $0.mode != .disabled && accounts.accounts(for: $0.id).isEmpty }
    }

    var body: some View {
        NavigationStack {
            List {
                if !accounts.accounts.isEmpty || !signedOutPlatforms.isEmpty {
                    Section {
                        ForEach(accounts.sortedAccounts) { account in
                            AccountCardView(account: account, source: plugins.platform(account.sourceID))
                                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .contentShape(Rectangle())
                                .onTapGesture { selectedAccount = account }
                        }
                        ForEach(signedOutPlatforms) { source in
                            SignedOutCardView(source: source)
                                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                                .contentShape(Rectangle())
                                .onTapGesture { loginSource = source.id }
                        }
                    } header: {
                        Text("账号管理")
                    }
                }

                Section {
                    Button { showLogin = true } label: {
                        SettingsRowLabel(title: "登录账号", systemImage: "person.crop.circle.badge.plus", tinted: true)
                    }
                    Button { exportAccounts() } label: {
                        SettingsRowLabel(title: "导出登录数据到剪贴板", systemImage: "square.and.arrow.up", tinted: true)
                    }
                    .disabled(accounts.accounts.isEmpty)
                    Button { importAccounts() } label: {
                        SettingsRowLabel(title: "从剪贴板导入登录数据", systemImage: "square.and.arrow.down", tinted: true)
                    }
                    .disabled(isImporting)
                }

                Section {
                    NavigationLink { GeneralSettingsView() } label: {
                        SettingsRowLabel(title: "通用", systemImage: "gearshape")
                    }
                    NavigationLink { AutoMixPlaceholderView() } label: {
                        SettingsRowLabel(title: "AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath", value: "未开启")
                    }
                }

                Section {
                    NavigationLink { CustomSourcesView() } label: {
                        SettingsRowLabel(title: "自定义源管理", systemImage: "waveform.badge.plus")
                    }
                    NavigationLink { PluginsView() } label: {
                        SettingsRowLabel(title: "插件", systemImage: "puzzlepiece.extension", value: "\(plugins.installedCount)")
                    }
                }

                Section {
                    NavigationLink { StorageSettingsView() } label: {
                        SettingsRowLabel(title: "存储空间", systemImage: "externaldrive")
                    }
                    NavigationLink { ICloudPlaceholderView() } label: {
                        SettingsRowLabel(title: "iCloud 同步", systemImage: "icloud", value: "已关闭")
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
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showLogin) {
                LoginPlatformPicker()
            }
            .sheet(item: Binding(get: { loginSource.map(SettingsLoginTarget.init) }, set: { loginSource = $0?.id })) { target in
                NavigationStack {
                    LoginView(sourceID: target.id, onFinished: { loginSource = nil })
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("关闭") { loginSource = nil } }
                        }
                }
                .pluginUIPresenter(level: 2)
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 540)
                #endif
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
            .confirmationDialog(selectedAccount.map { "\($0.nickname)" } ?? "", isPresented: Binding(
                get: { selectedAccount != nil }, set: { if !$0 { selectedAccount = nil } }
            ), titleVisibility: .visible) {
                if let account = selectedAccount {
                    if !account.isActive {
                        Button("切换到这个账号") { Task { await accounts.activate(account.id) } }
                    }
                    Button("登录其他账号") { loginSource = account.sourceID }
                    Button("刷新会员状态") { Task { await accounts.refreshMembership(account.id) } }
                    Button("退出登录", role: .destructive) { Task { await accounts.logout(account.id) } }
                }
                Button("取消", role: .cancel) {}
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

private struct SettingsLoginTarget: Identifiable {
    let id: String
}

/// Card for a platform that can sign in but has no account yet.
@MainActor
struct SignedOutCardView: View {
    let source: PlatformSource

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(.white.opacity(0.25))
                Image(systemName: "person.fill").font(.system(size: 22)).foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)
            .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    SourceMarkView(source: source, size: 17, color: .white)
                    Text(source.name).font(.headline).foregroundStyle(.white)
                }
                Text("未登录 · 点按登录")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.9))
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(PlatformStyle.cardGradient(for: source))
                .opacity(0.75)
        }
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.25), lineWidth: 1))
    }
}

// MARK: - 通用

@MainActor
struct GeneralSettingsView: View {
    @State private var plugins = PluginManager.shared

    private let tiers = ["standard", "higher", "exhigh", "lossless", "hires", "jymaster"]

    var body: some View {
        Form {
            Section {
                Picker("在线播放音质", selection: $plugins.quality) {
                    ForEach(tiers, id: \.self) { tier in
                        Text(PluginPlaybackResolver.qualityTitles[tier] ?? tier).tag(tier)
                    }
                }
            } footer: {
                Text("平台没有所选音质时，自动使用它能提供的最高一档。部分无损音质是 Ogg 格式，系统播放器不支持时请改选“极高”。")
            }
        }
        .navigationTitle("通用")
    }
}

// MARK: - Placeholders

@MainActor
struct AutoMixPlaceholderView: View {
    var body: some View {
        ContentUnavailableView {
            Label("AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
        } description: {
            Text("歌曲之间自动混音过渡将在后续版本提供。")
        }
        .navigationTitle("AutoMix")
    }
}

@MainActor
struct ICloudPlaceholderView: View {
    var body: some View {
        ContentUnavailableView {
            Label("iCloud 同步", systemImage: "icloud")
        } description: {
            Text("歌单、播放记录、插件与设置的 iCloud 同步将在后续版本提供。")
        }
        .navigationTitle("iCloud 同步")
    }
}

// MARK: - 自定义源管理

/// Per-source mode (启用 / 只用于匹配 / 停用) for every plugin platform.
@MainActor
struct CustomSourcesView: View {
    @State private var plugins = PluginManager.shared

    var body: some View {
        List {
            if plugins.platformSources.isEmpty {
                ContentUnavailableView {
                    Label("没有音源", systemImage: "waveform.badge.plus")
                } description: {
                    Text("在 设置 → 插件 安装平台或音源插件后，可以在这里选择每个来源的用途。")
                }
                .listRowBackground(Color.clear)
            } else {
                Section {
                    ForEach(plugins.platformSources) { source in
                        SourceModeRow(source: source)
                    }
                } footer: {
                    Text("“只用于匹配”的来源不作为平台显示，只在其他平台没有音源或歌词时用来换源。洛雪音源脚本兼容会在后续版本加入。")
                }
            }
        }
        .navigationTitle("自定义源管理")
    }
}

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
    @State private var plugins = PluginManager.shared
    @State private var usage: (plugins: Int64, data: Int64, cache: Int64, artwork: Int64) = (0, 0, 0, 0)

    var body: some View {
        Form {
            Section("占用") {
                LabeledContent("已安装插件", value: usage.plugins.byteText)
                LabeledContent("插件数据", value: usage.data.byteText)
                LabeledContent("在线音频缓存", value: usage.cache.byteText)
                LabeledContent("封面缓存", value: usage.artwork.byteText)
            }
            Section {
                Button("清除在线音频缓存") {
                    plugins.clearAudioCache()
                    refresh()
                }
            } footer: {
                Text("加密音频解密后的文件只保留最近几首，用于重播。")
            }
        }
        .navigationTitle("存储空间")
        .onAppear(perform: refresh)
    }

    private func refresh() {
        let u = plugins.storageUsage
        usage = (u.plugins, u.data, u.cache, PluginPaths.directorySize(AppPaths.artworkDirectory))
    }
}

// MARK: - 运行日志

@MainActor
struct RunLogView: View {
    @State private var log = AppLog.shared

    var body: some View {
        List {
            if log.entries.isEmpty {
                Text("暂无日志").foregroundStyle(.secondary)
            }
            ForEach(log.entries.reversed()) { entry in
                LogEntryRow(entry: entry, showCategory: true)
            }
        }
        .navigationTitle("运行日志")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("复制全部", systemImage: "doc.on.doc") { copy() }
                    Button("清空", systemImage: "trash", role: .destructive) { log.clear() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    private func copy() {
        let formatter = ISO8601DateFormatter()
        let text = log.entries.map { "\(formatter.string(from: $0.date)) [\($0.level.rawValue)] \($0.category): \($0.message)" }
            .joined(separator: "\n")
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

struct LogEntryRow: View {
    let entry: LogEntry
    var showCategory = false

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.level.rawValue.uppercased())
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(color)
                if showCategory {
                    Text(entry.category).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text(Self.formatter.string(from: entry.date)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(entry.message)
                .font(.footnote)
                .textSelection(.enabled)
        }
    }

    private var color: Color {
        switch entry.level {
        case .error: return .red
        case .warn: return .orange
        case .info: return .blue
        case .debug: return .secondary
        }
    }
}

// MARK: - 关于

@MainActor
struct AboutView: View {
    private var version: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("版本", value: version)
                LabeledContent("插件格式", value: "Coda 插件格式 \(CodaCompat.formatVersion)")
                LabeledContent("兼容宿主版本", value: "Coda \(CodaCompat.hostVersion)")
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
