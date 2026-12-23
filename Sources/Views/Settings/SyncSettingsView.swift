import SwiftUI
import UniformTypeIdentifiers

/// 设置 → iCloud 同步.
@MainActor
struct SyncSettingsView: View {
    @State private var sync = SyncManager.shared
    @State private var password = ""
    @State private var testResult: String?
    @State private var isTesting = false
    @State private var exportDocument: SyncBackupDocument?
    @State private var exportName = "YueTune-同步包"
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var shareURL: URL?
    @State private var notice: String?
    @State private var isImporting = false

    var body: some View {
        Form {
            statusSection

            Section {
                Picker("同步方式", selection: $sync.backend) {
                    ForEach(SyncManager.Backend.allCases) { Text($0.title).tag($0) }
                }
                if sync.backend != .off {
                    Toggle("打开 App 时自动同步", isOn: $sync.autoSync)
                }
                Button {
                    Task { await sync.syncNow() }
                } label: {
                    HStack {
                        Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if sync.isSyncing { ProgressView() }
                    }
                }
                .disabled(sync.isSyncing || sync.backend == .off || (sync.backend == .iCloud && !sync.cloudStatus.isAvailable))
            } footer: {
                Text("同步时两边的数据会合并：同一条记录以最后一次修改为准，喜欢的歌曲、播放记录等按条目合并，不会整份覆盖。")
            }

            if sync.backend == .iCloud { iCloudSection }
            if sync.backend == .webDAV { webDAVSection }

            Section {
                ForEach(SyncCategory.allCases, id: \.self) { category in
                    Toggle(isOn: Binding(get: { sync.enabledCategories.contains(category) },
                                         set: { sync.setEnabled(category, $0) })) {
                        Label(category.title, systemImage: category.systemImage)
                    }
                }
            } header: {
                Text("同步内容")
            } footer: {
                Text("“登录数据”包含各平台的登录凭证，默认不同步；开启后会保存在你的 iCloud、WebDAV 服务器或同步包里，请勿把同步包分享给他人。本地导入的音乐文件不会上传，其他设备会按歌名、歌手和专辑匹配自己资料库里的同一首歌。")
            }

            if !sync.pendingPlugins.isEmpty {
                Section {
                    ForEach(sync.pendingPlugins) { info in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(info.name)
                                Text(info.id).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("安装") { Task { await sync.installPending(info) } }
                                .buttonStyle(.bordered)
                        }
                        .swipeActions {
                            Button("忽略", role: .destructive) { sync.dismissPending(info) }
                        }
                    }
                } header: {
                    Text("其他设备上的插件")
                } footer: {
                    Text("这些插件安装在你的其他设备上。安装前仍会显示插件需要的权限。左滑可以忽略。")
                }
            }

            Section {
                Button { exportBackup() } label: {
                    Label("导出同步包…", systemImage: "square.and.arrow.up.on.square")
                }
                Button { showImporter = true } label: {
                    HStack {
                        Label("导入同步包…", systemImage: "square.and.arrow.down.on.square")
                        Spacer()
                        if isImporting { ProgressView() }
                    }
                }
                .disabled(isImporting)
                if let shareURL {
                    ShareLink(item: shareURL) {
                        Label("分享刚导出的同步包", systemImage: "square.and.arrow.up")
                    }
                }
            } header: {
                Text("同步包（不需要 iCloud）")
            } footer: {
                Text("同步包是一个 .\(SyncBundle.fileExtension) 文件，包含上面开启的内容。可以存到“文件”App、用 AirDrop 或微信发到其他设备，在那台设备的这里导入后会与现有数据合并。")
            }
        }
        .navigationTitle("iCloud 同步")
        .task {
            if sync.cloudStatus == .unknown { await sync.refreshCloudStatus() }
        }
        .onChange(of: sync.backend) { _, backend in
            if backend == .iCloud { Task { await sync.refreshCloudStatus() } }
        }
        .fileExporter(isPresented: $showExporter, document: exportDocument, contentType: .yuetuneBackup,
                      defaultFilename: exportName) { result in
            if case .failure(let error) = result { notice = "导出失败：\(error.localizedDescription)" }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.yuetuneBackup, .json, .data]) { result in
            switch result {
            case .success(let url):
                isImporting = true
                Task {
                    notice = await sync.importBackup(from: url)
                    isImporting = false
                }
            case .failure(let error):
                notice = "无法打开文件：\(error.localizedDescription)"
            }
        }
        .alert("提示", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    // MARK: Sections

    private var statusSection: some View {
        Section {
            LabeledContent("上次同步") {
                if let date = sync.lastSync {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                } else {
                    Text("从未同步")
                }
            }
            if sync.isSyncing {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在同步…").foregroundStyle(.secondary)
                }
            } else if let error = sync.lastError {
                Label {
                    Text(error).font(.footnote)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } else if let summary = sync.lastSummary {
                Label {
                    Text(summary).font(.footnote)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            }
        } header: {
            Text("状态")
        }
    }

    private var iCloudSection: some View {
        Section {
            LabeledContent("iCloud") {
                if sync.cloudStatus == .checking {
                    ProgressView()
                } else {
                    Text(sync.cloudStatus.title)
                        .foregroundStyle(sync.cloudStatus.isAvailable ? Color.green : Color.orange)
                }
            }
            if !sync.cloudStatus.explanation.isEmpty {
                Text(sync.cloudStatus.explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !sync.cloudStatus.isAvailable && sync.cloudStatus != .checking {
                Button("改用 WebDAV 同步") { sync.backend = .webDAV }
                Button("重新检查") { Task { await sync.refreshCloudStatus() } }
            }
        } header: {
            Text("iCloud")
        }
    }

    private var webDAVSection: some View {
        Section {
            TextField("服务器地址", text: $sync.webDAVURL, prompt: Text("https://dav.jianguoyun.com/dav/"))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            TextField("用户名", text: $sync.webDAVUser)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            SecureField(sync.hasWebDAVPassword ? "密码（已保存，输入以更换）" : "密码", text: $password)
                .onSubmit(savePassword)
            if !password.isEmpty {
                Button("保存密码", action: savePassword)
            }
            Button {
                savePassword()
                isTesting = true
                testResult = nil
                Task {
                    testResult = await sync.testWebDAV()
                    isTesting = false
                }
            } label: {
                HStack {
                    Text("测试连接")
                    Spacer()
                    if isTesting {
                        ProgressView()
                    } else if let testResult {
                        Text(testResult).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    }
                }
            }
            .disabled(sync.webDAVURL.isEmpty || isTesting)
        } header: {
            Text("WebDAV")
        } footer: {
            Text("数据保存在服务器上的 YueTune/yuetune-sync.json。密码只保存在本机钥匙串中。坚果云请在网页版“安全选项”里生成第三方应用密码。")
        }
    }

    // MARK: Actions

    private func savePassword() {
        guard !password.isEmpty else { return }
        sync.setWebDAVPassword(password)
        password = ""
    }

    private func exportBackup() {
        do {
            let url = try sync.makeBackupFile()
            exportDocument = SyncBackupDocument(data: try Data(contentsOf: url))
            exportName = url.deletingPathExtension().lastPathComponent
            shareURL = url
            showExporter = true
        } catch {
            notice = "导出失败：\(error.localizedDescription)"
        }
    }
}

/// The `.yuetunebackup` file for `fileExporter`.
struct SyncBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.yuetuneBackup, .json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
