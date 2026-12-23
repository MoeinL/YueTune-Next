import Foundation
import Observation
import SwiftUI

/// An imported LX Music custom source script.
struct LXCustomSource: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var info: LXScriptInfo
    var enabled: Bool
    /// Where 在线导入 fetched it (used by 更新).
    var sourceURL: String?
    var importedAt: Date
    var updatedAt: Date
    /// Sources from the last successful `inited`, keyed by LX source key.
    var sources: [String: LXSourceCapability]

    var sourceKeys: [LXSourceKey] {
        LXSourceKey.allCases.filter { sources[$0.rawValue] != nil }
    }
}

enum LXSourceState: Equatable, Sendable {
    case stopped, starting, running
    case failed(String)

    var title: String {
        switch self {
        case .stopped: return "已停用"
        case .starting: return "正在初始化…"
        case .running: return "运行中"
        case .failed: return "初始化失败"
        }
    }
}

/// 自定义源管理: imports, stores and runs LX custom source scripts, and
/// resolves play URLs through them when a platform plugin can't.
@MainActor
@Observable
final class LXSourceManager {
    static let shared = LXSourceManager()

    private(set) var items: [LXCustomSource] = []
    private(set) var states: [String: LXSourceState] = [:]
    private(set) var updateAlerts: [String: LXRuntime.UpdateAlert] = [:]

    @ObservationIgnored private var runtimes: [String: LXRuntime] = [:]
    @ObservationIgnored private var bootstrapped = false

    static let maxScriptBytes = 6 * 1024 * 1024

    nonisolated static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CustomSources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var indexURL: URL { Self.directory.appendingPathComponent("index.json") }
    private func scriptURL(_ id: String) -> URL { Self.directory.appendingPathComponent("\(id).js") }

    var enabledCount: Int { items.filter(\.enabled).count }

    // MARK: Lifecycle

    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        if let data = try? Data(contentsOf: indexURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            items = (try? decoder.decode([LXCustomSource].self, from: data)) ?? []
        }
        for item in items {
            states[item.id] = item.enabled ? .starting : .stopped
        }
        await withTaskGroup(of: Void.self) { group in
            for item in items where item.enabled {
                group.addTask { await self.start(item.id) }
            }
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(items) { try? data.write(to: indexURL, options: .atomic) }
    }

    private func index(_ id: String) -> Int? { items.firstIndex { $0.id == id } }

    private func logTag(_ item: LXCustomSource) -> String { "[自定义源 · \(item.info.name)]" }

    private func start(_ id: String) async {
        guard let i = index(id) else { return }
        let item = items[i]
        runtimes[id]?.stop()
        runtimes[id] = nil
        guard let script = try? String(contentsOf: scriptURL(id), encoding: .utf8) else {
            states[id] = .failed("找不到脚本文件，请重新导入")
            return
        }
        states[id] = .starting
        let runtime = LXRuntime(script: script, info: item.info, label: id)
        let tag = logTag(item)
        runtime.onLog = { level, message in
            guard level == .warn || level == .error else { return }
            AppLog.log(level, LogCategory.plugin, "\(tag) \(message)")
        }
        runtime.onUpdateAlert = { alert in
            Task { @MainActor in
                LXSourceManager.shared.updateAlerts[id] = alert
                AppLog.shared.add(.info, LogCategory.plugin, "\(tag) 提示有新版本：\(alert.log.prefix(200))")
            }
        }
        runtimes[id] = runtime
        do {
            let sources = try await runtime.start()
            guard runtimes[id] === runtime, let j = index(id) else { runtime.stop(); return }
            items[j].sources = Dictionary(uniqueKeysWithValues: sources.map { ($0.key.rawValue, $0.value) })
            save()
            states[id] = .running
            let names = LXSourceKey.allCases.filter { sources[$0] != nil }.map(\.title).joined(separator: "、")
            AppLog.shared.add(.info, LogCategory.plugin, "\(tag) 已初始化：\(names)")
        } catch {
            guard runtimes[id] === runtime else { return }
            runtime.stop()
            runtimes[id] = nil
            states[id] = .failed(error.localizedDescription)
            AppLog.shared.add(.error, LogCategory.plugin, "\(tag) 初始化失败：\(error.localizedDescription)")
        }
    }

    private func stop(_ id: String) {
        runtimes[id]?.stop()
        runtimes[id] = nil
        states[id] = .stopped
    }

    // MARK: Import / manage

    enum ImportError: LocalizedError {
        case tooLarge, empty, notScript, download(String)

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "脚本超过 6 MB，无法导入"
            case .empty: return "脚本内容为空"
            case .notScript: return "这不是洛雪音乐自定义源脚本（没有使用 lx API）"
            case .download(let m): return "下载失败：\(m)"
            }
        }
    }

    /// Imports (or, for the same online address / name, replaces) a script.
    @discardableResult
    func importScript(_ text: String, sourceURL: String?) async throws -> LXCustomSource {
        let script = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        guard !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ImportError.empty }
        guard script.utf8.count <= Self.maxScriptBytes else { throw ImportError.tooLarge }
        guard script.contains("lx") else { throw ImportError.notScript }
        let info = LXScriptInfo.parse(script)
        let now = Date()
        var item: LXCustomSource
        if let i = items.firstIndex(where: { ($0.sourceURL != nil && $0.sourceURL == sourceURL) || ($0.info.name == info.name && $0.info.author == info.author) }) {
            item = items[i]
            item.info = info
            item.updatedAt = now
            if let sourceURL { item.sourceURL = sourceURL }
            items[i] = item
        } else {
            item = LXCustomSource(id: UUID().uuidString.lowercased(), info: info, enabled: true, sourceURL: sourceURL,
                                  importedAt: now, updatedAt: now, sources: [:])
            items.append(item)
        }
        try Data(script.utf8).write(to: scriptURL(item.id), options: .atomic)
        updateAlerts[item.id] = nil
        save()
        AppLog.shared.add(.info, LogCategory.plugin, "已导入自定义源“\(info.name)”\(info.version.isEmpty ? "" : " \(info.version)")")
        if item.enabled { await start(item.id) }
        return items.first { $0.id == item.id } ?? item
    }

    func importLocal(_ url: URL) async throws -> LXCustomSource {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxScriptBytes else { throw ImportError.tooLarge }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return try await importScript(text, sourceURL: nil)
    }

    func importOnline(_ address: String) async throws -> LXCustomSource {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ImportError.download("请输入以 http:// 或 https:// 开头的地址")
        }
        let text = try await Self.download(url)
        return try await importScript(text, sourceURL: trimmed)
    }

    private static func download(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            guard status < 400 else { throw ImportError.download("HTTP \(status)") }
            guard data.count <= maxScriptBytes else { throw ImportError.tooLarge }
            return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.download(error.localizedDescription)
        }
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let i = index(id) else { return }
        items[i].enabled = enabled
        save()
        AppLog.shared.add(.info, LogCategory.settings, "自定义源“\(items[i].info.name)”已\(enabled ? "启用" : "停用")")
        if enabled {
            Task { await start(id) }
        } else {
            stop(id)
        }
    }

    func restart(_ id: String) async {
        guard let i = index(id), items[i].enabled else { return }
        await start(id)
    }

    func delete(_ id: String) {
        guard let i = index(id) else { return }
        let name = items[i].info.name
        stop(id)
        items.remove(at: i)
        states[id] = nil
        updateAlerts[id] = nil
        try? FileManager.default.removeItem(at: scriptURL(id))
        save()
        AppLog.shared.add(.info, LogCategory.plugin, "已删除自定义源“\(name)”")
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        save()
    }

    /// Re-downloads an online-imported script.
    func update(_ id: String) async throws {
        guard let i = index(id), let address = items[i].sourceURL, let url = URL(string: address) else {
            throw ImportError.download("这个自定义源是本地导入的，请重新导入新版本文件")
        }
        let text = try await Self.download(url)
        _ = try await importScript(text, sourceURL: address)
    }

    // MARK: Resolving

    /// Platforms custom sources can serve for a plugin song.
    func lxKey(forSourceID sourceID: String) -> LXSourceKey? {
        LXSourceKey.forPlatform(id: sourceID, name: PluginManager.shared.platform(sourceID)?.name ?? "")
    }

    func canResolve(_ song: RemoteSong) -> Bool {
        guard let key = lxKey(forSourceID: song.sourceID) else { return false }
        return items.contains { $0.enabled && states[$0.id] == .running && $0.sources[key.rawValue]?.actions.contains("musicUrl") != false && $0.sources[key.rawValue] != nil }
    }

    /// Asks enabled custom sources (in list order) for a play URL.
    func resolve(_ song: RemoteSong, tier: String) async throws -> (url: URL, tier: String, via: String) {
        guard let key = lxKey(forSourceID: song.sourceID) else {
            throw LXRuntime.LXError("自定义源不支持这个平台")
        }
        let candidates = items.filter { item in
            item.enabled && states[item.id] == .running && runtimes[item.id] != nil
                && (item.sources[key.rawValue].map { $0.actions.contains("musicUrl") } ?? false)
        }
        guard !candidates.isEmpty else { throw LXRuntime.LXError("没有支持\(key.title)的自定义源") }
        let musicInfo = LXMusicInfo.make(song: song.json, key: key)
        let wanted = LXQuality.type(forTier: tier)
        var lastError: Error?
        for item in candidates {
            guard let runtime = runtimes[item.id] else { continue }
            let type = LXQuality.best(wanted: wanted, offered: item.sources[key.rawValue]?.qualitys ?? [])
            do {
                let url = try await runtime.musicURL(source: key, type: type, musicInfo: musicInfo, timeout: 15)
                AppLog.shared.add(.info, LogCategory.playback, "自定义源“\(item.info.name)”提供了\(key.title)歌曲的播放地址（\(type)）")
                return (url, LXQuality.tier(forType: type), "自定义源 · \(item.info.name)")
            } catch {
                lastError = error
                AppLog.shared.add(.warn, LogCategory.playback, "自定义源“\(item.info.name)”获取\(key.title)播放地址失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? LXRuntime.LXError("自定义源没有返回播放地址")
    }
}
