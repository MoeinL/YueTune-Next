import SwiftUI
import UniformTypeIdentifiers

/// 设置 → 插件: installed plugins, install from file / URL / plugin sources.
@MainActor
struct PluginsView: View {
    @State private var plugins = PluginManager.shared
    @State private var showFileImporter = false
    @State private var showURLPrompt = false
    @State private var urlText = ""

    static var packageTypes: [UTType] {
        var types: [UTType] = []
        if let t = UTType("com.moeinl.yuetune.codaplugin") { types.append(t) }
        if let t = UTType(filenameExtension: "codaplugin") { types.append(t) }
        types.append(.zip)
        types.append(.data)
        return types
    }

    var body: some View {
        List {
            if !plugins.updates.isEmpty {
                Section("可更新") {
                    ForEach(plugins.installedList.filter { plugins.updates[$0.id] != nil }) { record in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(plugins.displayName(record.id))
                                Text("\(record.version) → \(plugins.updates[record.id]?.version ?? "")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("更新") { Task { await plugins.installUpdate(record.id) } }
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }

            Section("已安装") {
                if plugins.installedList.isEmpty {
                    Text("还没有安装插件。YueTune 不内置任何平台，可以从插件源、文件或网址安装。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(plugins.installedList) { record in
                    NavigationLink {
                        PluginDetailView(pluginID: record.id)
                    } label: {
                        InstalledPluginRow(record: record)
                    }
                }
            }

            Section("安装插件") {
                Button { showFileImporter = true } label: {
                    SettingsRowLabel(title: "从文件安装…", systemImage: "doc.badge.plus", tinted: true)
                }
                Button { urlText = ""; showURLPrompt = true } label: {
                    SettingsRowLabel(title: "从网址安装…", systemImage: "link.badge.plus", tinted: true)
                }
                NavigationLink { PluginSourcesView() } label: {
                    SettingsRowLabel(title: "插件源", systemImage: "tray")
                }
            }
        }
        .navigationTitle("插件")
        .overlay {
            if let message = plugins.busyMessage {
                ProgressView(message)
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: Self.packageTypes) { result in
            if case .success(let url) = result { Task { await plugins.stageFile(url) } }
        }
        .alert("从网址安装", isPresented: $showURLPrompt) {
            TextField("https://…/plugin.codaplugin", text: $urlText)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
            Button("取消", role: .cancel) {}
            Button("安装") { Task { await plugins.stageURL(urlText) } }
        }
        .task { await plugins.checkUpdates() }
    }
}

@MainActor
struct InstalledPluginRow: View {
    let record: InstalledPluginRecord
    @State private var plugins = PluginManager.shared

    var body: some View {
        HStack(spacing: 12) {
            StatusDot(state: plugins.states[record.id])
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(plugins.displayName(record.id)).font(.body)
                    Text(record.version).font(.caption).foregroundStyle(.secondary)
                    if plugins.devPluginIDs.contains(record.id) {
                        Text("开发").font(.caption2.weight(.semibold)).padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2), in: Capsule()).foregroundStyle(.orange)
                    }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var subtitle: String {
        let sources = plugins.manifests[record.id]?.sources ?? []
        let names = sources.map { s in
            "\(s.displayName) · \((record.sourceModes[s.id] ?? .enabled).title)"
        }
        if case .failed(let message)? = plugins.states[record.id] { return message }
        if plugins.states[record.id] == .disabled { return "已停用" }
        return names.joined(separator: "，")
    }
}

// MARK: - Install confirmation

@MainActor
private struct PluginInstallFlow: ViewModifier {
    @State private var plugins = PluginManager.shared

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { plugins.pendingInstall }, set: { if $0 == nil { plugins.cancelPendingInstall() } })) { staged in
                PluginInstallConfirmView(staged: staged)
            }
            .alert("无法安装", isPresented: Binding(get: { plugins.lastError != nil }, set: { if !$0 { plugins.lastError = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(plugins.lastError ?? "")
            }
    }
}

extension View {
    func pluginInstallFlow() -> some View { modifier(PluginInstallFlow()) }
}

/// Lists what a plugin will be able to do before it is installed and enabled.
@MainActor
struct PluginInstallConfirmView: View {
    let staged: StagedPlugin
    @State private var plugins = PluginManager.shared

    private var manifest: PluginManifest { staged.manifest }
    private var isUpdate: Bool { plugins.isInstalled(manifest.id) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(manifest.displayName).font(.title2.weight(.semibold))
                        Text("版本 \(manifest.version)\(manifest.author.map { " · \($0)" } ?? "")")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if let d = manifest.description?.resolved, !d.isEmpty {
                            Text(d).font(.footnote).foregroundStyle(.secondary).padding(.top, 2)
                        }
                    }
                }
                if let warning = staged.checksumWarning {
                    Section {
                        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } footer: {
                        Text("插件源记录的校验值与下载的文件不一致，可能是插件源或 CDN 缓存尚未更新，也可能文件被替换。请确认来源可信再安装。")
                    }
                }
                if let warning = staged.hostWarning {
                    Section { Label(warning, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
                }
                Section("提供的平台") {
                    ForEach(manifest.sources) { source in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.displayName)
                            Text(source.requires.map(Self.capabilityName).joined(separator: "、"))
                                .font(.caption).foregroundStyle(.secondary)
                            if let notice = source.enableNotice?.resolved, !notice.isEmpty {
                                Text(notice).font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
                Section("权限") {
                    if manifest.permissions.isEmpty { Text("无").foregroundStyle(.secondary) }
                    ForEach(manifest.permissions, id: \.self) { p in Text(Self.permissionName(p)) }
                }
                Section {
                    if manifest.hosts.isEmpty { Text("不访问网络").foregroundStyle(.secondary) }
                    if manifest.allowsAnyHost {
                        Label("可访问任意网站", systemImage: "globe").foregroundStyle(.orange)
                    }
                    ForEach(manifest.hosts.filter { $0 != "*" }, id: \.self) { Text($0).font(.callout.monospaced()) }
                } header: {
                    Text("可访问的网站")
                }
                if !manifest.legacy.isEmpty {
                    Section {
                        Text("插件声明要承接旧版 \(manifest.legacy.keys.sorted().joined(separator: "、")) 的登录。YueTune 没有旧版 Coda 的钥匙串数据，插件将以空会话启动。")
                            .font(.footnote)
                    }
                }
                Section {
                    LabeledContent("签名", value: staged.signature.title)
                    LabeledContent("来源", value: staged.origin.title)
                } footer: {
                    Text("插件不是沙盒：它可以以你的身份访问上面列出的网站。签名只说明更新来自同一作者，不代表插件安全。")
                }
            }
            .navigationTitle(isUpdate ? "更新插件" : "安装插件")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { plugins.cancelPendingInstall() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(staged.checksumWarning != nil ? "仍然安装" : (isUpdate ? "更新" : "安装并启用")) {
                        Task { await plugins.confirmPendingInstall() }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        #endif
    }

    static func permissionName(_ p: String) -> String {
        switch p {
        case "net": return "网络请求（coda.net）"
        case "storage": return "本地存储（coda.storage）"
        case "secrets": return "钥匙串（coda.secrets）"
        case "ui.web": return "网页登录与验证（coda.ui）"
        case "files.pick": return "选择文件（coda.files）"
        default: return p
        }
    }

    static func capabilityName(_ id: String) -> String {
        let names: [String: String] = [
            "search@1": "搜索", "songs@1": "歌曲信息", "playback.audio@1": "播放", "reports@1": "听歌上报",
            "lyrics@1": "歌词", "auth@1": "登录", "library@1": "我的音乐", "catalog@1": "歌单/专辑/歌手",
            "recommendations@1": "推荐", "explore@1": "探索", "mutations@1": "收藏与编辑", "covers@1": "封面",
            "coda.home@1": "首页", "coda.charts@1": "排行榜", "coda.browse@1": "浏览", "coda.comments@1": "评论",
            "coda.cloud@1": "云盘", "coda.stats@1": "听歌统计", "coda.settingsSync@1": "设置同步",
        ]
        return names[id] ?? id
    }
}

// MARK: - Detail

@MainActor
struct PluginDetailView: View {
    let pluginID: String
    @State private var plugins = PluginManager.shared
    @State private var log = AppLog.shared
    @State private var confirmUninstall = false
    @State private var confirmClear = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let manifest = plugins.manifests[pluginID], let record = plugins.records[pluginID] {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            StatusDot(state: plugins.states[pluginID])
                            Text(manifest.displayName).font(.title3.weight(.semibold))
                            Text(manifest.version).foregroundStyle(.secondary)
                        }
                        if let author = manifest.author { Text(author).font(.subheadline).foregroundStyle(.secondary) }
                        if let d = manifest.description?.resolved, !d.isEmpty {
                            Text(d).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("启用", isOn: Binding(get: { record.enabled }, set: { v in Task { await plugins.setEnabled(pluginID, v) } }))
                    LabeledContent("状态", value: plugins.states[pluginID]?.title ?? "—")
                    if case .failed(let message)? = plugins.states[pluginID] {
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                    if record.enabled {
                        Button("重新启动") { Task { await plugins.restart(pluginID) } }
                    }
                    if let update = plugins.updates[pluginID] {
                        Button("更新到 \(update.version)") { Task { await plugins.installUpdate(pluginID) } }
                    }
                }

                Section("平台") {
                    ForEach(plugins.platformSources.filter { $0.pluginID == pluginID }) { source in
                        SourceModeRow(source: source)
                    }
                }

                Section("权限与网站") {
                    ForEach(manifest.permissions, id: \.self) { Text(PluginInstallConfirmView.permissionName($0)) }
                    if manifest.allowsAnyHost { Label("可访问任意网站", systemImage: "globe").foregroundStyle(.orange) }
                    ForEach(manifest.hosts.filter { $0 != "*" }, id: \.self) { Text($0).font(.callout.monospaced()) }
                }

                Section("信息") {
                    LabeledContent("插件 id", value: manifest.id)
                    LabeledContent("来源", value: record.origin.title)
                    LabeledContent("签名", value: record.signature.title)
                    LabeledContent("安装时间", value: record.installedAt.formatted(date: .abbreviated, time: .shortened))
                    if let repo = manifest.repository, let url = URL(string: repo) { Link("项目主页", destination: url) }
                    if let bugs = manifest.bugs, let url = URL(string: bugs) { Link("反馈问题", destination: url) }
                }

                Section {
                    let entries = log.pluginEntries[pluginID] ?? []
                    if entries.isEmpty { Text("暂无日志").foregroundStyle(.secondary) }
                    ForEach(entries.suffix(150).reversed()) { entry in
                        LogEntryRow(entry: entry)
                    }
                } header: {
                    HStack {
                        Text("日志")
                        Spacer()
                        Button("清空") { log.clearPlugin(pluginID) }.font(.caption)
                    }
                }

                Section {
                    Button("清除插件数据") { confirmClear = true }
                    Button("卸载", role: .destructive) { confirmUninstall = true }
                }
            }
            .navigationTitle(manifest.displayName)
            .confirmationDialog("卸载“\(manifest.displayName)”？", isPresented: $confirmUninstall, titleVisibility: .visible) {
                Button("卸载", role: .destructive) {
                    plugins.uninstall(pluginID)
                    dismiss()
                }
            } message: {
                Text("插件的数据会保留，重新安装后可继续使用；登录的账号也会保留。")
            }
            .confirmationDialog("清除插件数据？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清除", role: .destructive) { Task { await plugins.clearData(pluginID) } }
            } message: {
                Text("会清空这个插件的存储、Cookie 和钥匙串槽位。")
            }
        } else {
            ContentUnavailableView("插件已卸载", systemImage: "puzzlepiece.extension")
        }
    }
}

// MARK: - Plugin sources

@MainActor
struct PluginSourcesView: View {
    @State private var plugins = PluginManager.shared
    @State private var showAdd = false
    @State private var newURL = ""

    var body: some View {
        List {
            if plugins.indexes.isEmpty {
                Section {
                    Text("插件源是一个列出插件的网址（类似 AltStore 的源）。YueTune 不预置任何插件源。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button {
                        Task { await plugins.addIndex(PluginManager.suggestedIndex) }
                    } label: {
                        Label("添加 GJY1026/coda-plugins 插件源", systemImage: "plus.circle")
                    }
                }
            }
            ForEach(plugins.indexes) { state in
                Section {
                    if state.isLoading && state.index == nil {
                        HStack { ProgressView(); Text("正在载入…").foregroundStyle(.secondary) }
                    }
                    if let error = state.error {
                        Text("载入失败：\(error)").font(.footnote).foregroundStyle(.red)
                    }
                    ForEach(state.index?.plugins ?? []) { entry in
                        IndexEntryRow(entry: entry, indexURL: state.url)
                    }
                } header: {
                    Text(state.index?.name ?? "插件源")
                } footer: {
                    Text(state.url).textSelection(.enabled)
                }
                .swipeActions {
                    Button("删除", role: .destructive) { plugins.removeIndex(state.url) }
                }
                .contextMenu {
                    Button("刷新", systemImage: "arrow.clockwise") { Task { await plugins.refreshIndex(state.url) } }
                    Button("删除插件源", systemImage: "trash", role: .destructive) { plugins.removeIndex(state.url) }
                }
            }
            Section {
                Button { newURL = ""; showAdd = true } label: {
                    Label("添加插件源…", systemImage: "plus")
                }
            }
        }
        .navigationTitle("插件源")
        .refreshable { await plugins.refreshIndexes() }
        .task { await plugins.refreshIndexes() }
        .alert("添加插件源", isPresented: $showAdd) {
            TextField("https://…/index.json", text: $newURL)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
            Button("取消", role: .cancel) {}
            Button("添加") { Task { await plugins.addIndex(newURL) } }
        }
        .overlay {
            if let message = plugins.busyMessage {
                ProgressView(message)
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }
}

@MainActor
struct IndexEntryRow: View {
    let entry: PluginIndex.Entry
    let indexURL: String
    @State private var plugins = PluginManager.shared

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(entry.name) \(entry.version)").font(.body)
                if let d = entry.description, !d.isEmpty {
                    Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            switch plugins.indexStatus(for: entry) {
            case .installed:
                Text("已安装").foregroundStyle(.secondary)
            case .updateAvailable:
                Button("更新") { Task { await plugins.stageIndexEntry(entry, indexURL: indexURL) } }
                    .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
            case .notInstalled:
                Button("安装") { Task { await plugins.stageIndexEntry(entry, indexURL: indexURL) } }
                    .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
            }
        }
        .padding(.vertical, 2)
    }
}
