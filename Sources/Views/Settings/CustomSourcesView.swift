import SwiftUI
import UniformTypeIdentifiers

// MARK: - 自定义源管理

/// Imports and manages LX Music (洛雪音乐) custom source scripts.
@MainActor
struct CustomSourcesView: View {
    @State private var manager = LXSourceManager.shared
    @State private var showFileImporter = false
    @State private var showOnlinePrompt = false
    @State private var onlineAddress = ""
    @State private var isImporting = false
    @State private var notice: String?
    @State private var pendingDelete: LXCustomSource?

    var body: some View {
        List {
            Section {
                Button { showFileImporter = true } label: {
                    SettingsRowLabel(title: "本地导入", systemImage: "doc.badge.plus", tinted: true)
                }
                Button {
                    onlineAddress = ""
                    showOnlinePrompt = true
                } label: {
                    SettingsRowLabel(title: "在线导入", systemImage: "link.badge.plus", tinted: true)
                }
            }
            .disabled(isImporting)

            if isImporting {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在导入并初始化…").foregroundStyle(.secondary)
                    }
                }
            }

            if !manager.items.isEmpty {
                Section {
                    ForEach(manager.items) { item in
                        CustomSourceRow(item: item,
                                        state: manager.states[item.id] ?? .stopped,
                                        alert: manager.updateAlerts[item.id],
                                        onUpdate: { update(item) },
                                        onDelete: { pendingDelete = item })
                    }
                    .onMove { manager.move(fromOffsets: $0, toOffset: $1) }
                } header: {
                    Text("已导入的自定义源")
                } footer: {
                    Text("兼容洛雪音乐（LX Music）自定义源脚本。平台插件无法播放网易云、QQ 音乐、酷狗、酷我或咪咕的歌曲时，会按列表顺序向已启用的自定义源获取播放地址。脚本由第三方提供，请只导入你信任的来源。")
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle("自定义源管理")
        .task { await manager.bootstrap() }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [UTType.javaScript, .plainText, .sourceCode, .data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                run { try await manager.importLocal(url) }
            case .failure(let error):
                notice = error.localizedDescription
            }
        }
        .alert("在线导入", isPresented: $showOnlinePrompt) {
            TextField("https://…", text: $onlineAddress)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            Button("导入") {
                let address = onlineAddress
                run { try await manager.importOnline(address) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("输入洛雪音乐自定义源脚本（.js）的网址")
        }
        .confirmationDialog(pendingDelete.map { "删除“\($0.info.name)”？" } ?? "", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let item = pendingDelete { manager.delete(item.id) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        }
        .alert("提示", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> LXCustomSource) {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                let item = try await work()
                switch manager.states[item.id] {
                case .failed(let message)?:
                    notice = "已导入“\(item.info.name)”，但初始化失败：\(message)"
                default:
                    PluginUI.shared.toast("已导入“\(item.info.name)”")
                }
            } catch {
                notice = error.localizedDescription
                AppLog.shared.add(.warn, LogCategory.plugin, "导入自定义源失败：\(error.localizedDescription)")
            }
        }
    }

    private func update(_ item: LXCustomSource) {
        isImporting = true
        Task {
            defer { isImporting = false }
            do {
                try await manager.update(item.id)
                PluginUI.shared.toast("已更新“\(item.info.name)”")
            } catch {
                notice = error.localizedDescription
            }
        }
    }
}

@MainActor
struct CustomSourceRow: View {
    let item: LXCustomSource
    let state: LXSourceState
    let alert: LXRuntime.UpdateAlert?
    let onUpdate: () -> Void
    let onDelete: () -> Void
    @State private var manager = LXSourceManager.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.info.name).font(.body.weight(.medium)).lineLimit(1)
                        if !item.info.version.isEmpty {
                            Text(item.info.version).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !item.info.description.isEmpty || !item.info.author.isEmpty {
                        Text([item.info.description, item.info.author.isEmpty ? "" : "作者 \(item.info.author)"]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { item.enabled }, set: { manager.setEnabled(item.id, $0) }))
                    .labelsHidden()
            }
            if !item.sourceKeys.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.sourceKeys, id: \.self) { key in
                        Text(key.title)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    if let best = bestQuality {
                        Text(best).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            statusLine
            if let alert {
                VStack(alignment: .leading, spacing: 4) {
                    Label("有新版本", systemImage: "arrow.down.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    if !alert.log.isEmpty {
                        Text(alert.log).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                    }
                    if let link = alert.updateURL, let url = URL(string: link) {
                        Button("打开更新地址") { openURL(url) }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
        .contextMenu { menuItems }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive, action: onDelete) { Label("删除", systemImage: "trash") }
            if item.sourceURL != nil {
                Button(action: onUpdate) { Label("更新", systemImage: "arrow.triangle.2.circlepath") }
                    .tint(.blue)
            }
        }
    }

    @ViewBuilder
    private var menuItems: some View {
        if item.sourceURL != nil {
            Button("更新", systemImage: "arrow.triangle.2.circlepath", action: onUpdate)
        }
        if item.enabled {
            Button("重新加载", systemImage: "arrow.clockwise") { Task { await manager.restart(item.id) } }
        }
        if let link = item.info.homepage.isEmpty ? nil : URL(string: item.info.homepage) {
            Button("打开主页", systemImage: "safari") { openURL(link) }
        }
        Button("删除", systemImage: "trash", role: .destructive, action: onDelete)
    }

    private var bestQuality: String? {
        let all = Set(item.sources.values.flatMap(\.qualitys))
        return LXQuality.order.last(where: all.contains).map { "最高 \($0)" }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch state {
        case .failed(let message):
            Text("\(state.title)：\(message)").font(.caption).foregroundStyle(.red).lineLimit(3)
        case .starting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(state.title).font(.caption).foregroundStyle(.secondary)
            }
        case .running:
            Text(item.sourceURL == nil ? "运行中 · 本地导入" : "运行中 · 在线导入").font(.caption).foregroundStyle(.secondary)
        case .stopped:
            Text(state.title).font(.caption).foregroundStyle(.secondary)
        }
    }
}
