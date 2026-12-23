import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - 运行日志

@MainActor
struct RunLogView: View {
    @State private var log = AppLog.shared
    @State private var category: String = RunLogView.allTag
    @State private var problemsOnly = false
    @State private var confirmClear = false
    @State private var exportDocument: LogTextDocument?
    @State private var isExporting = false
    @State private var isPreparingExport = false
    @State private var isRefreshing = false

    static let allTag = "全部"

    private var filter: LogFilter {
        LogFilter(category: category == Self.allTag ? nil : category, problemsOnly: problemsOnly)
    }

    private var visible: [LogEntry] { filter.apply(log.entries).reversed() }

    var body: some View {
        List {
            Section {
                Button { copy() } label: {
                    SettingsRowLabel(title: "复制到剪贴板", systemImage: "doc.on.doc", tinted: true)
                }
                .disabled(log.entries.isEmpty)
                Button { export() } label: {
                    HStack {
                        SettingsRowLabel(title: "导出到文件…", systemImage: "square.and.arrow.up", tinted: true)
                        if isPreparingExport { ProgressView() }
                    }
                }
                .disabled(log.entries.isEmpty || isPreparingExport)
                Button(role: .destructive) { confirmClear = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "trash")
                            .font(.system(size: 20))
                            .frame(width: 30)
                        Text("清空日志")
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.red)
                    .contentShape(Rectangle())
                }
                .disabled(log.entries.isEmpty)
            } footer: {
                Text("记录启动、账号、播放与音源、下载、缓存清理、设置更改、同步、更新和界面提示等操作，不记录 Cookie、登录令牌或搜索词。日志保存在本机，反馈问题时可附上。")
            }

            Section {
                Picker("分类", selection: $category) {
                    Text(Self.allTag).tag(Self.allTag)
                    ForEach(LogCategory.choices(for: log.entries), id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.menu)
                Toggle("仅显示警告与错误", isOn: $problemsOnly)
            }

            Section {
                if visible.isEmpty {
                    Text(log.entries.isEmpty ? "暂无日志" : "没有符合条件的日志")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 8)
                } else {
                    ForEach(visible) { entry in
                        LogEntryRow(entry: entry, showCategory: true)
                    }
                }
            } header: {
                HStack {
                    Text("最近 \(log.entries.count.formatted()) 条（共 \(max(log.totalCount, log.entries.count).formatted()) 条）")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                    Spacer()
                    Button {
                        Task {
                            isRefreshing = true
                            await log.reload()
                            isRefreshing = false
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                            .animation(isRefreshing ? .linear(duration: 0.6).repeatForever(autoreverses: false) : .default, value: isRefreshing)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新")
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationTitle("运行日志")
        .confirmationDialog("清空运行日志？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) { log.clear() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机保存的全部运行日志都会被删除。")
        }
        .fileExporter(isPresented: $isExporting, document: exportDocument, contentType: .plainText,
                      defaultFilename: Self.exportFileName()) { result in
            if case .failure(let error) = result {
                AppLog.shared.add(.warn, LogCategory.interface, "导出运行日志失败：\(error.localizedDescription)")
            }
            exportDocument = nil
        }
    }

    static func exportFileName() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "YueTune-运行日志-\(f.string(from: Date())).txt"
    }

    private func copy() {
        let text = LogFormatter.text(filter.apply(log.entries), header: DiagnosticsInfo.header)
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
        PluginUI.shared.toast("已复制到剪贴板")
    }

    private func export() {
        isPreparingExport = true
        Task {
            let all = await log.exportAll()
            exportDocument = LogTextDocument(text: LogFormatter.text(all, header: DiagnosticsInfo.header))
            isPreparingExport = false
            isExporting = true
        }
    }
}

struct LogTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        text = configuration.file.regularFileContents.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct LogEntryRow: View {
    let entry: LogEntry
    var showCategory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(LogFormatter.timestamp(entry.date))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if showCategory {
                    Text(entry.category)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                if let tag = entry.level.tag {
                    Text(tag)
                        .font(.caption)
                        .foregroundStyle(entry.level == .error ? Color.red : Color.orange)
                }
                Spacer(minLength: 0)
            }
            Text(entry.message)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
    }
}

/// App / device line at the top of copied and exported logs.
enum DiagnosticsInfo {
    @MainActor static var header: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info["CFBundleVersion"] as? String ?? "1"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        return "YueTune \(version)（build-\(build)）· \(deviceModel) · \(osName) \(os)"
    }

    static var osName: String {
        #if os(iOS)
        return "iOS"
        #else
        return "macOS"
        #endif
    }

    static var deviceModel: String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var machine = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &machine, &size, nil, 0)
        let model = String(cString: machine)
        #if os(macOS)
        var msize = 0
        sysctlbyname("hw.model", nil, &msize, nil, 0)
        if msize > 0 {
            var m = [CChar](repeating: 0, count: msize)
            sysctlbyname("hw.model", &m, &msize, nil, 0)
            return String(cString: m)
        }
        #endif
        return model
    }
}
