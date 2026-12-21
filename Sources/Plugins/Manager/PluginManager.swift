import Foundation
import Observation

enum PluginRunState: Equatable, Sendable {
    case disabled
    case starting
    case running
    case failed(String)

    var title: String {
        switch self {
        case .disabled: return "已停用"
        case .starting: return "启动中"
        case .running: return "运行中"
        case .failed: return "出错"
        }
    }
}

/// One platform (a plugin `source`) as the app sees it.
struct PlatformSource: Identifiable, Hashable, Sendable {
    let id: String
    let pluginID: String
    let manifest: PluginSourceManifest
    let descriptor: SourceDescriptor?
    let mode: SourceMode

    var name: String { manifest.displayName }
    var shortName: String { manifest.displayShortName }
    var palette: [String] { manifest.mark?.palette.count == 4 ? manifest.mark!.palette : [] }
    var canSearch: Bool { descriptor?.has("search@1", "searchSongs") ?? false }
    var canPlay: Bool { descriptor?.has("playback.audio@1", "getAudioSource") ?? false }
    var acceptsForeignSongs: Bool { descriptor?.constant("playback.audio@1", "foreignSongs")?.boolValue ?? false }
    var canLogin: Bool {
        guard let d = descriptor else { return false }
        return (d.has("auth@1", "createQr") && d.has("auth@1", "checkLogin"))
            || (d.has("auth@1", "sendSmsCode") && d.has("auth@1", "smsLogin"))
            || d.has("auth@1", "webLogin")
    }
    /// Shown as a platform (search tabs, accounts), not only used for matching.
    var isPlatform: Bool { mode == .enabled && !(acceptsForeignSongs && !canSearch) }
}

struct PluginUpdate: Hashable, Sendable {
    var version: String
    var url: String
    var sha256: String?
    var origin: PluginOrigin
}

struct PluginIndexState: Identifiable, Hashable, Sendable {
    var id: String { url }
    var url: String
    var index: PluginIndex?
    var error: String?
    var isLoading = false
}

/// Installs, starts and manages plugins (设置 → 插件).
@MainActor
@Observable
final class PluginManager {
    static let shared = PluginManager()

    private(set) var records: [String: InstalledPluginRecord] = [:]
    private(set) var manifests: [String: PluginManifest] = [:]
    private(set) var directories: [String: URL] = [:]
    private(set) var states: [String: PluginRunState] = [:]
    private(set) var platformSources: [PlatformSource] = []
    private(set) var indexes: [PluginIndexState] = []
    private(set) var updates: [String: PluginUpdate] = [:]
    private(set) var devPluginIDs: Set<String> = []

    /// A validated package waiting for the user to confirm permissions.
    var pendingInstall: StagedPlugin?
    var lastError: String?
    var busyMessage: String?

    var quality: String {
        didSet { UserDefaults.standard.set(quality, forKey: "plugins.quality") }
    }

    /// Called after a plugin starts, so saved accounts can be restored.
    @ObservationIgnored var pluginDidStart: ((String) -> Void)?

    @ObservationIgnored private var runtimes: [String: PluginRuntime] = [:]
    @ObservationIgnored private var didBootstrap = false
    private static let startingKey = "plugins.startingPlugin"

    static let suggestedIndex = "https://cdn.jsdelivr.net/gh/GJY1026/coda-plugins@main/index.json"

    private init() {
        quality = UserDefaults.standard.string(forKey: "plugins.quality") ?? "exhigh"
    }

    // MARK: Queries

    var installedList: [InstalledPluginRecord] {
        records.values.sorted { (manifests[$0.id]?.displayName ?? $0.id).localizedStandardCompare(manifests[$1.id]?.displayName ?? $1.id) == .orderedAscending }
    }

    var installedCount: Int { records.count }

    func runtime(for pluginID: String) -> PluginRuntime? { runtimes[pluginID] }

    func platform(_ sourceID: String) -> PlatformSource? { platformSources.first { $0.id == sourceID } }

    /// A client for a source whose plugin is running and not disabled.
    func client(for sourceID: String) -> PluginSourceClient? {
        guard let source = platform(sourceID), source.mode != .disabled, let runtime = runtimes[source.pluginID],
              runtime.isRunning else { return nil }
        return PluginSourceClient(runtime: runtime, sourceID: sourceID)
    }

    var searchablePlatforms: [PlatformSource] {
        platformSources.filter { $0.mode == .enabled && $0.canSearch }
    }

    func mode(for sourceID: String) -> SourceMode {
        for record in records.values { if let m = record.sourceModes[sourceID] { return m } }
        return .enabled
    }

    func setMode(_ mode: SourceMode, for sourceID: String) {
        guard let pluginID = platformSources.first(where: { $0.id == sourceID })?.pluginID
                ?? manifests.first(where: { $0.value.sources.contains { $0.id == sourceID } })?.key,
              var record = records[pluginID] else { return }
        record.sourceModes[sourceID] = mode
        records[pluginID] = record
        saveRegistry()
        rebuildPlatforms()
    }

    func displayName(_ pluginID: String) -> String { manifests[pluginID]?.displayName ?? pluginID }

    func isInstalled(_ pluginID: String) -> Bool { records[pluginID] != nil }

    // MARK: Bootstrap

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        loadRegistry()
        loadIndexes()
        let crashed = UserDefaults.standard.string(forKey: Self.startingKey)
        UserDefaults.standard.removeObject(forKey: Self.startingKey)
        #if DEBUG
        loadDevelopmentPlugins()
        #endif
        for record in installedList where record.enabled {
            if record.id == crashed {
                states[record.id] = .failed("上次启动这个插件时应用意外退出，已暂停。可在详情页重新启动。")
                continue
            }
            await start(record.id)
        }
        rebuildPlatforms()
        Task { await checkUpdates() }
    }

    private func loadRegistry() {
        guard let data = try? Data(contentsOf: PluginPaths.registryFile),
              let list = try? JSONDecoder().decode([InstalledPluginRecord].self, from: data) else { return }
        for record in list {
            let dir = PluginPaths.installed.appendingPathComponent(record.id, isDirectory: true)
            guard let mdata = try? Data(contentsOf: dir.appendingPathComponent("plugin.json")),
                  let manifest = try? PluginManifest.parse(mdata) else {
                AppLog.shared.add(.error, "插件", "无法读取已安装插件 \(record.id) 的清单")
                continue
            }
            records[record.id] = record
            manifests[record.id] = manifest
            directories[record.id] = dir
            states[record.id] = record.enabled ? .starting : .disabled
        }
    }

    private func saveRegistry() {
        let list = records.values.filter { !devPluginIDs.contains($0.id) }.sorted { $0.id < $1.id }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: PluginPaths.registryFile, options: .atomic) }
    }

    #if DEBUG
    /// `CODA_PLUGIN_DEV_DIR` (or `YUETUNE_PLUGIN_DEV_DIR`): a plugin folder, or a
    /// folder of plugin folders, loaded without packaging and enabled.
    private func loadDevelopmentPlugins() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CODA_PLUGIN_DEV_DIR"] ?? env["YUETUNE_PLUGIN_DEV_DIR"], !path.isEmpty else { return }
        let root = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        var folders: [URL] = []
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("plugin.json").path) {
            folders = [root]
        } else if let children = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            folders = children.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("plugin.json").path) }
        }
        for folder in folders {
            do {
                let staged = try PluginInstaller.validate(directory: folder, origin: .development(folder.path), packageSHA256: "")
                let id = staged.manifest.id
                devPluginIDs.insert(id)
                records[id] = InstalledPluginRecord(
                    id: id, version: staged.manifest.version, origin: .development(folder.path), enabled: true,
                    installedAt: Date(), contentDigest: staged.contentDigest, packageSHA256: nil, pinnedKey: nil,
                    signature: staged.signature, sourceModes: records[id]?.sourceModes ?? [:], confirmedDigest: staged.contentDigest)
                manifests[id] = staged.manifest
                directories[id] = folder
                states[id] = .starting
                AppLog.shared.add(.info, "插件", "已从开发目录加载 \(id)")
            } catch {
                AppLog.shared.add(.error, "插件", "开发目录 \(folder.lastPathComponent)：\(error.localizedDescription)")
            }
        }
    }
    #endif

    // MARK: Running

    func start(_ pluginID: String) async {
        guard let manifest = manifests[pluginID], let dir = directories[pluginID] else { return }
        runtimes[pluginID]?.stop()
        let runtime = PluginRuntime(manifest: manifest, directory: dir)
        runtime.onSourcesChanged = { [weak self] in
            Task { @MainActor in self?.rebuildPlatforms() }
        }
        runtimes[pluginID] = runtime
        states[pluginID] = .starting
        UserDefaults.standard.set(pluginID, forKey: Self.startingKey)
        do {
            try await runtime.start()
            UserDefaults.standard.removeObject(forKey: Self.startingKey)
            guard runtimes[pluginID] === runtime else { return }
            states[pluginID] = .running
            AppLog.shared.add(.info, "插件", "\(manifest.displayName) \(manifest.version) 已启动")
            rebuildPlatforms()
            pluginDidStart?(pluginID)
        } catch {
            UserDefaults.standard.removeObject(forKey: Self.startingKey)
            runtime.stop()
            if runtimes[pluginID] === runtime { runtimes[pluginID] = nil }
            states[pluginID] = .failed(error.localizedDescription)
            AppLog.shared.add(.error, "插件", "\(manifest.displayName) 启动失败：\(error.localizedDescription)")
            rebuildPlatforms()
        }
    }

    func stop(_ pluginID: String) {
        if let runtime = runtimes.removeValue(forKey: pluginID) {
            PluginUI.shared.closeAll(for: runtime)
            runtime.stop()
        }
        states[pluginID] = records[pluginID]?.enabled == true ? .failed("已停止") : .disabled
        rebuildPlatforms()
    }

    func restart(_ pluginID: String) async {
        stop(pluginID)
        await start(pluginID)
    }

    func setEnabled(_ pluginID: String, _ enabled: Bool) async {
        guard var record = records[pluginID] else { return }
        record.enabled = enabled
        records[pluginID] = record
        saveRegistry()
        if enabled {
            await start(pluginID)
        } else {
            stop(pluginID)
            states[pluginID] = .disabled
        }
    }

    func rebuildPlatforms() {
        var list: [PlatformSource] = []
        for record in installedList {
            guard let manifest = manifests[record.id] else { continue }
            let runtime = runtimes[record.id]
            let descriptors = runtime?.isRunning == true ? runtime!.descriptors : [:]
            for source in manifest.sources {
                list.append(PlatformSource(id: source.id, pluginID: record.id, manifest: source,
                                           descriptor: descriptors[source.id],
                                           mode: record.sourceModes[source.id] ?? .enabled))
            }
        }
        if list != platformSources { platformSources = list }
    }

    // MARK: Installing

    func stageFile(_ url: URL) async {
        busyMessage = "正在读取插件包…"
        defer { busyMessage = nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            try await present(PluginInstaller.stage(data, origin: .file, expectedSHA256: nil))
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stageURL(_ text: String, expectedSHA256: String? = nil, origin: PluginOrigin? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            lastError = "请输入有效的 https 网址"
            return
        }
        busyMessage = "正在下载插件…"
        defer { busyMessage = nil }
        do {
            let data = try await PluginInstaller.download(url)
            try await present(PluginInstaller.stage(data, origin: origin ?? .url(trimmed), expectedSHA256: expectedSHA256))
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stageIndexEntry(_ entry: PluginIndex.Entry, indexURL: String) async {
        await stageURL(entry.url, expectedSHA256: entry.sha256, origin: .index(indexURL: indexURL))
    }

    private func present(_ staged: StagedPlugin) async throws {
        // Source ids belong to one installed plugin at a time.
        for (otherID, manifest) in manifests where otherID != staged.manifest.id {
            if let clash = staged.manifest.sources.first(where: { s in manifest.sources.contains { $0.id == s.id } }) {
                PluginInstaller.discard(staged)
                throw PluginInstallError.conflict("平台 \(clash.id) 已由插件“\(manifest.displayName)”提供，请先卸载它")
            }
        }
        if let pinned = records[staged.manifest.id]?.pinnedKey, staged.signerKey != pinned {
            PluginInstaller.discard(staged)
            throw PluginInstallError.signatureMismatch
        }
        if let old = pendingInstall { PluginInstaller.discard(old) }
        pendingInstall = staged
    }

    func cancelPendingInstall() {
        if let staged = pendingInstall { PluginInstaller.discard(staged) }
        pendingInstall = nil
    }

    /// Installs the confirmed package and starts it.
    func confirmPendingInstall() async {
        guard let staged = pendingInstall else { return }
        pendingInstall = nil
        let id = staged.manifest.id
        if devPluginIDs.contains(id) {
            lastError = "开发目录中已加载同名插件 \(id)"
            PluginInstaller.discard(staged)
            return
        }
        stop(id)
        do {
            let dir = try PluginInstaller.commit(staged)
            let previous = records[id]
            records[id] = InstalledPluginRecord(
                id: id, version: staged.manifest.version, origin: staged.origin, enabled: true,
                installedAt: Date(), contentDigest: staged.contentDigest, packageSHA256: staged.packageSHA256,
                pinnedKey: previous?.pinnedKey ?? staged.signerKey, signature: staged.signature,
                sourceModes: previous?.sourceModes ?? [:], confirmedDigest: staged.contentDigest)
            manifests[id] = staged.manifest
            directories[id] = dir
            updates[id] = nil
            saveRegistry()
            AppLog.shared.add(.info, "插件", "已安装 \(staged.manifest.displayName) \(staged.manifest.version)")
            await start(id)
        } catch {
            lastError = "安装失败：\(error.localizedDescription)"
            PluginInstaller.discard(staged)
        }
    }

    func uninstall(_ pluginID: String) {
        stop(pluginID)
        if !devPluginIDs.contains(pluginID) {
            try? FileManager.default.removeItem(at: PluginPaths.installed.appendingPathComponent(pluginID, isDirectory: true))
        }
        devPluginIDs.remove(pluginID)
        records[pluginID] = nil
        manifests[pluginID] = nil
        directories[pluginID] = nil
        states[pluginID] = nil
        updates[pluginID] = nil
        AppLog.shared.clearPlugin(pluginID)
        saveRegistry()
        rebuildPlatforms()
    }

    /// 清除插件数据: storage, cookies and keychain slots.
    func clearData(_ pluginID: String) async {
        let wasRunning = runtimes[pluginID] != nil
        stop(pluginID)
        try? FileManager.default.removeItem(at: PluginPaths.dataDirectory(for: pluginID))
        if let manifest = manifests[pluginID] {
            PluginSecrets(pluginID: pluginID, slots: manifest.secrets).clear()
        }
        if wasRunning || records[pluginID]?.enabled == true { await start(pluginID) }
    }

    // MARK: Plugin sources

    private func loadIndexes() {
        guard let data = try? Data(contentsOf: PluginPaths.sourcesFile),
              let urls = try? JSONDecoder().decode([String].self, from: data) else { return }
        indexes = urls.map { PluginIndexState(url: $0) }
    }

    private func saveIndexes() {
        if let data = try? JSONEncoder().encode(indexes.map(\.url)) { try? data.write(to: PluginPaths.sourcesFile, options: .atomic) }
    }

    func addIndex(_ text: String) async {
        let url = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: url), parsed.scheme?.lowercased().hasPrefix("http") == true else {
            lastError = "请输入有效的插件源网址"
            return
        }
        guard !indexes.contains(where: { $0.url == url }) else { await refreshIndex(url); return }
        indexes.append(PluginIndexState(url: url))
        saveIndexes()
        await refreshIndex(url)
    }

    func removeIndex(_ url: String) {
        indexes.removeAll { $0.url == url }
        saveIndexes()
    }

    func refreshIndexes() async {
        await withTaskGroup(of: Void.self) { group in
            for state in indexes { group.addTask { await self.refreshIndex(state.url) } }
        }
    }

    func refreshIndex(_ url: String) async {
        guard let i = indexes.firstIndex(where: { $0.url == url }), let parsed = URL(string: url) else { return }
        indexes[i].isLoading = true
        do {
            var request = URLRequest(url: parsed)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 30
            let (data, _) = try await URLSession.shared.data(for: request)
            let index = try PluginIndex.parse(data)
            if let j = indexes.firstIndex(where: { $0.url == url }) {
                indexes[j].index = index
                indexes[j].error = nil
                indexes[j].isLoading = false
            }
        } catch {
            if let j = indexes.firstIndex(where: { $0.url == url }) {
                indexes[j].error = error.localizedDescription
                indexes[j].isLoading = false
            }
        }
    }

    // MARK: Updates

    func checkUpdates() async {
        await refreshIndexes()
        var found: [String: PluginUpdate] = [:]
        for record in records.values where !devPluginIDs.contains(record.id) {
            for state in indexes {
                guard let entry = state.index?.plugins.first(where: { $0.id == record.id }),
                      SemanticVersion.isNewer(entry.version, than: record.version) else { continue }
                if let existing = found[record.id], !SemanticVersion.isNewer(entry.version, than: existing.version) { continue }
                found[record.id] = PluginUpdate(version: entry.version, url: entry.url, sha256: entry.sha256, origin: .index(indexURL: state.url))
            }
            if let updateURL = manifests[record.id]?.updateURL, let url = URL(string: updateURL) {
                if let result = try? await URLSession.shared.data(from: url), let json = try? JSONValue.parse(result.0),
                   let version = json["version"]?.stringValue, let link = json["url"]?.stringValue,
                   SemanticVersion.isNewer(version, than: record.version) {
                    if let existing = found[record.id], !SemanticVersion.isNewer(version, than: existing.version) { continue }
                    found[record.id] = PluginUpdate(version: version, url: link, sha256: json["sha256"]?.stringValue, origin: .url(link))
                }
            }
        }
        updates = found
    }

    func installUpdate(_ pluginID: String) async {
        guard let update = updates[pluginID] else { return }
        await stageURL(update.url, expectedSHA256: update.sha256, origin: update.origin)
    }

    /// Installed version / update state for a plugin-source entry.
    func indexStatus(for entry: PluginIndex.Entry) -> IndexEntryStatus {
        guard let record = records[entry.id] else { return .notInstalled }
        return SemanticVersion.isNewer(entry.version, than: record.version) ? .updateAvailable : .installed
    }

    enum IndexEntryStatus { case notInstalled, installed, updateAvailable }

    // MARK: Storage

    var storageUsage: (plugins: Int64, data: Int64, cache: Int64) {
        (PluginPaths.directorySize(PluginPaths.installed), PluginPaths.directorySize(PluginPaths.data),
         PluginPaths.directorySize(PluginPaths.cache))
    }

    func clearAudioCache() {
        try? FileManager.default.removeItem(at: PluginPaths.cache)
    }
}
