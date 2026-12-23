import Foundation
import Observation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

extension UTType {
    /// `.yuetunebackup`: a JSON `SyncBundle` (declared in Info.plist).
    static let yuetuneBackup = UTType(exportedAs: "com.moeinl.yuetune.backup", conformingTo: .json)
}

/// A plugin that another device has installed and this one has not.
struct SyncedPluginInfo: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let installURL: String?
    let indexURL: String?
}

/// What was last synced and what this device could not store locally.
private struct SyncState: Codable {
    var ledger: [String: SyncDocument] = [:]
    /// Synced values this device has no place for (songs of playlists /
    /// lyric choices whose local file is not here, plugins not installed),
    /// kept so they are not mistaken for deletions.
    var unapplied: [String: [String: JSONValue]] = [:]
    /// Local songs of synced playlists missing on this device: placeholder id → song key.
    var ghosts: [String: String] = [:]
    /// Accounts already imported once (key → credentials digest).
    var importedAccounts: [String: String] = [:]
    var lastSync: Date?
}

/// iCloud 同步: playlists, likes, history, settings, plugins, lyric-source
/// choices and (opt-in) logins between devices, through iCloud (CloudKit),
/// WebDAV or a `.yuetunebackup` file.
@MainActor
@Observable
final class SyncManager {
    static let shared = SyncManager()

    enum Backend: String, CaseIterable, Identifiable, Sendable {
        case off, iCloud, webDAV
        var id: String { rawValue }
        var title: String {
            switch self {
            case .off: return "关闭"
            case .iCloud: return "iCloud"
            case .webDAV: return "WebDAV"
            }
        }
    }

    private enum Key {
        static let backend = "sync.backend"
        static let categories = "sync.categories"
        static let auto = "sync.auto"
        static let davURL = "sync.webdav.url"
        static let davUser = "sync.webdav.user"
    }

    private static let keychainService = "com.moeinl.yuetune.webdav"

    /// Settings that follow the user between devices (device-specific ones such
    /// as the cache size or cellular downloads stay local).
    static let syncedSettingKeys = ["plugins.quality", "downloads.quality", "downloads.askQuality",
                                    "lyrics.showTranslation", "lyrics.showRomanization", "lyrics.showRuby", "home.platform",
                                    "general.theme", "general.keepScreenOnInPlayer", "general.animatedArtwork"]

    var backend: Backend { didSet { UserDefaults.standard.set(backend.rawValue, forKey: Key.backend) } }
    var enabledCategories: Set<SyncCategory> {
        didSet { UserDefaults.standard.set(enabledCategories.map(\.rawValue).sorted(), forKey: Key.categories) }
    }
    var autoSync: Bool { didSet { UserDefaults.standard.set(autoSync, forKey: Key.auto) } }
    var webDAVURL: String { didSet { UserDefaults.standard.set(webDAVURL, forKey: Key.davURL) } }
    var webDAVUser: String { didSet { UserDefaults.standard.set(webDAVUser, forKey: Key.davUser) } }
    private(set) var hasWebDAVPassword: Bool

    private(set) var cloudStatus: CloudStatus = .unknown
    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    private(set) var lastError: String?
    private(set) var lastSummary: String?
    private(set) var pendingPlugins: [SyncedPluginInfo] = []

    @ObservationIgnored private weak var library: LibraryStore?
    @ObservationIgnored private var state = SyncState()
    @ObservationIgnored private let stateURL = AppPaths.root.appendingPathComponent("sync-state.json")

    private init() {
        let d = UserDefaults.standard
        backend = Backend(rawValue: d.string(forKey: Key.backend) ?? "") ?? .off
        if let list = d.stringArray(forKey: Key.categories) {
            enabledCategories = Set(list.compactMap(SyncCategory.init(rawValue:)))
        } else {
            enabledCategories = Set(SyncCategory.allCases.filter(\.enabledByDefault))
        }
        autoSync = d.object(forKey: Key.auto) as? Bool ?? true
        webDAVURL = d.string(forKey: Key.davURL) ?? ""
        webDAVUser = d.string(forKey: Key.davUser) ?? ""
        hasWebDAVPassword = Keychain.get(service: Self.keychainService, account: "password") != nil
        if let data = try? Data(contentsOf: stateURL),
           let decoded = try? SyncBundle.decoder.decode(SyncState.self, from: data) {
            state = decoded
        }
        lastSync = state.lastSync
        pendingPlugins = Self.pendingList(from: state.unapplied[SyncCategory.plugins.rawValue] ?? [:])
    }

    // MARK: Setup

    /// Called once the library is loaded and plugins have started.
    func attach(library: LibraryStore) {
        self.library = library
    }

    func setWebDAVPassword(_ password: String) {
        let trimmed = password.isEmpty ? nil : password
        Keychain.set(trimmed, service: Self.keychainService, account: "password")
        hasWebDAVPassword = trimmed != nil
    }

    private var webDAVPassword: String { Keychain.get(service: Self.keychainService, account: "password") ?? "" }

    func setEnabled(_ category: SyncCategory, _ on: Bool) {
        if on { enabledCategories.insert(category) } else { enabledCategories.remove(category) }
    }

    @discardableResult
    func refreshCloudStatus() async -> CloudStatus {
        cloudStatus = .checking
        let status = await CloudKitRemote.checkStatus()
        cloudStatus = status
        return status
    }

    static var deviceName: String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    // MARK: Sync

    func autoSyncIfNeeded() async {
        guard backend != .off, autoSync, !isSyncing, library != nil else { return }
        if let lastSync, Date().timeIntervalSince(lastSync) < 120 { return }
        await syncNow()
    }

    /// 立即同步.
    func syncNow() async {
        guard !isSyncing else { return }
        guard library != nil else {
            lastError = "资料库尚未加载，请稍后再试"
            return
        }
        isSyncing = true
        lastError = nil
        defer { isSyncing = false }
        do {
            let remote = try await makeRemote()
            let categories = enabledCategories
            guard !categories.isEmpty else { throw SyncError.message("没有选择要同步的内容") }
            var done = false
            var summary = ""
            for _ in 0..<4 where !done {
                let snapshot = try await remote.pull(categories)
                let local = localBundle(categories)
                var merged = local.merged(with: snapshot.bundle ?? local, only: categories)
                merged = Self.pruned(merged)
                summary = await apply(merged, categories)
                commit(merged, categories)

                var upload = snapshot.bundle ?? SyncBundle(device: Self.deviceName, categories: [:])
                upload.device = Self.deviceName
                upload.createdAt = SyncMerge.rounded(Date())
                var changed = Set<SyncCategory>()
                for category in categories {
                    let doc = merged.document(category)
                    if snapshot.bundle?.categories[category.rawValue] != doc { changed.insert(category) }
                    upload.categories[category.rawValue] = doc
                }
                do {
                    try await remote.push(upload, changed: changed, over: snapshot)
                    done = true
                } catch SyncError.conflict {
                    continue
                }
            }
            guard done else { throw SyncError.conflict }
            lastSync = Date()
            state.lastSync = lastSync
            saveState()
            lastSummary = summary
            AppLog.shared.add(.info, "同步", "\(remote.name) 同步完成：\(summary)")
        } catch {
            lastError = error.localizedDescription
            AppLog.shared.add(.error, "同步", error.localizedDescription)
        }
    }

    private func makeRemote() async throws -> SyncRemote {
        switch backend {
        case .off:
            throw SyncError.message("请先选择同步方式")
        case .iCloud:
            let status = await refreshCloudStatus()
            guard case .available(let container) = status else {
                throw SyncError.unavailable("iCloud \(status.title)。\(status == .noEntitlement ? "请改用 WebDAV 或同步包。" : status.explanation)")
            }
            return CloudKitRemote(containerID: container)
        case .webDAV:
            guard !webDAVURL.trimmingCharacters(in: .whitespaces).isEmpty else { throw SyncError.message("请填写 WebDAV 地址") }
            return try WebDAVRemote(base: webDAVURL, user: webDAVUser, password: webDAVPassword)
        }
    }

    /// 测试连接 for WebDAV.
    func testWebDAV() async -> String {
        do {
            let remote = try WebDAVRemote(base: webDAVURL, user: webDAVUser, password: webDAVPassword)
            try await remote.test()
            return "连接成功"
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Backup file

    /// Writes a `.yuetunebackup` file with the enabled categories.
    func makeBackupFile() throws -> URL {
        guard library != nil else { throw SyncError.message("资料库尚未加载") }
        let bundle = localBundle(enabledCategories)
        let data = try bundle.encoded(pretty: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Backup", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("YueTune-同步包-\(formatter.string(from: Date())).\(SyncBundle.fileExtension)")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Merges a `.yuetunebackup` file into this device. Returns a message.
    func importBackup(from url: URL) async -> String {
        guard library != nil else { return "资料库尚未加载" }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let bundle = try SyncBundle.decode(try Data(contentsOf: url))
            let categories = Set(bundle.includedCategories).intersection(enabledCategories)
            guard !categories.isEmpty else { return "同步包里没有已开启同步的内容" }
            let merged = Self.pruned(localBundle(categories).merged(with: bundle, only: categories))
            let summary = await apply(merged, categories)
            commit(merged, categories)
            saveState()
            AppLog.shared.add(.info, "同步", "已导入同步包（来自 \(bundle.device)）：\(summary)")
            return "已导入来自“\(bundle.device)”的同步包：\(summary)"
        } catch {
            return "导入失败：\(error.localizedDescription)"
        }
    }

    // MARK: Plugins from other devices

    func installPending(_ info: SyncedPluginInfo) async {
        let plugins = PluginManager.shared
        if let indexURL = info.indexURL {
            if !plugins.indexes.contains(where: { $0.url == indexURL }) {
                await plugins.addIndex(indexURL)
            } else if plugins.indexes.first(where: { $0.url == indexURL })?.index == nil {
                await plugins.refreshIndex(indexURL)
            }
            if let entry = plugins.indexes.first(where: { $0.url == indexURL })?.index?.plugins.first(where: { $0.id == info.id }) {
                await plugins.stageIndexEntry(entry, indexURL: indexURL)
                return
            }
        }
        if let url = info.installURL {
            await plugins.stageURL(url)
            return
        }
        plugins.lastError = "“\(info.name)”是在其他设备上从文件安装的，请在这台设备上手动安装。"
    }

    /// Removes a plugin from the synced list on every device that does not have it installed.
    func dismissPending(_ info: SyncedPluginInfo) {
        var unapplied = state.unapplied[SyncCategory.plugins.rawValue] ?? [:]
        unapplied["plugin:" + info.id] = nil
        state.unapplied[SyncCategory.plugins.rawValue] = unapplied
        pendingPlugins.removeAll { $0.id == info.id }
        saveState()
    }

    // MARK: - Local values

    private func localBundle(_ categories: Set<SyncCategory>) -> SyncBundle {
        resolveGhosts()
        var docs: [SyncCategory: SyncDocument] = [:]
        let now = Date()
        let device = Self.deviceName
        for category in categories {
            if category == .history {
                docs[category] = historyDocument()
                continue
            }
            if category == .listening {
                let stats = ListeningStatsStore.shared
                docs[category] = SyncListening.document(events: stats.events, clearedAt: stats.clearedAt, device: device)
                continue
            }
            let previous = state.ledger[category.rawValue] ?? SyncDocument()
            // The first sync of settings lets the values already in the cloud win.
            let stampDate = category == .settings && previous.isEmpty ? Date(timeIntervalSince1970: 0) : now
            docs[category] = SyncMerge.stamp(current: currentValues(category), previous: previous, now: stampDate,
                                             device: device, tracksDeletions: category.tracksDeletions)
        }
        return SyncBundle(device: device, createdAt: now, categories: docs)
    }

    private func currentValues(_ category: SyncCategory) -> [String: JSONValue] {
        guard let library else { return [:] }
        var out: [String: JSONValue] = [:]
        switch category {
        case .playlists:
            for playlist in library.playlists where playlist.isFavorites != true {
                var items: [JSONValue] = []
                var tracks: [String: JSONValue] = [:]
                for id in playlist.trackIDs {
                    guard let key = songKey(id) else { continue }
                    items.append(.string(key))
                    if let remote = library.track(withID: id)?.remote { tracks[key] = Self.remoteJSON(remote) }
                }
                out[playlist.id.uuidString] = [
                    "name": .string(playlist.name),
                    "created": .number((playlist.dateCreated.timeIntervalSince1970 * 1000).rounded()),
                    "items": .array(items),
                    "tracks": .object(tracks),
                ]
            }
        case .likes:
            for id in library.favoritesPlaylist?.trackIDs ?? [] {
                guard let key = songKey(id) else { continue }
                out[key] = library.track(withID: id)?.remote.map(Self.remoteJSON) ?? .bool(true)
            }
        case .history, .listening:
            break
        case .settings:
            for key in Self.syncedSettingKeys {
                if let value = UserDefaults.standard.object(forKey: key) { out[key] = JSONValue(any: value) }
            }
        case .plugins:
            let plugins = PluginManager.shared
            for record in plugins.installedList where !plugins.devPluginIDs.contains(record.id) {
                out["plugin:" + record.id] = [
                    "name": .string(plugins.displayName(record.id)),
                    "enabled": .bool(record.enabled),
                    "modes": .object(record.sourceModes.mapValues { .string($0.rawValue) }),
                    "origin": Self.originJSON(record.origin),
                ]
            }
            for index in plugins.indexes { out["index:" + index.url] = .bool(true) }
        case .lyricSources:
            let local = Dictionary(library.tracks.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
            for (id, choice) in LyricsSourceStore.savedChoices {
                let key = local[id].map(LibraryStore.syncKey(for:)) ?? "u:" + id
                out[key] = .string(choice)
            }
        case .accounts:
            let store = AccountStore.shared
            for account in store.accounts {
                guard let credentials = store.credentials(for: account) else { continue }
                var o: [String: JSONValue] = [
                    "source": .string(account.sourceID),
                    "userId": .string(account.userId),
                    "nickname": .string(account.nickname),
                    "credentials": .object(credentials.mapValues { .string($0) }),
                ]
                if let avatar = account.avatarURL { o["avatarUrl"] = .string(avatar) }
                out["\(account.sourceID):\(account.userId)"] = .object(o)
            }
        }
        for (key, value) in state.unapplied[category.rawValue] ?? [:] where out[key] == nil {
            out[key] = value
        }
        return out
    }

    /// Key of a playlist / favorites entry, including placeholders of songs missing here.
    private func songKey(_ id: UUID) -> String? {
        if let track = library?.track(withID: id) { return LibraryStore.syncKey(for: track) }
        return state.ghosts[id.uuidString]
    }

    private func historyDocument() -> SyncDocument {
        let history = PlayHistoryStore.shared
        let items = history.entries.map { entry in
            SyncHistory.Item(key: LibraryStore.syncKey(for: entry.track), playedAt: entry.playedAt,
                             value: Self.historyValue(entry.track))
        }
        return SyncHistory.document(items: items, clearedAt: history.clearedAt, device: Self.deviceName)
    }

    // MARK: - Applying

    /// Applies merged values to the local stores. Returns a summary.
    private func apply(_ merged: SyncBundle, _ categories: Set<SyncCategory>) async -> String {
        guard let library else { return "" }
        var parts: [String] = []
        let localByKey = library.localTracksBySyncKey()
        var newRemote: [Track] = []
        var syncedPlaylists: [Playlist]?
        var syncedFavorites: [UUID]?

        func describe(_ category: SyncCategory, _ c: (added: Int, updated: Int, removed: Int)) {
            var bits: [String] = []
            if c.added > 0 { bits.append("新增 \(c.added)") }
            if c.updated > 0 { bits.append("更新 \(c.updated)") }
            if c.removed > 0 { bits.append("移除 \(c.removed)") }
            if !bits.isEmpty { parts.append("\(category.title)\(bits.joined(separator: "、"))") }
        }

        func resolve(_ key: String, remoteJSON: JSONValue?) -> UUID? {
            if SyncKeys.isRemote(key) {
                guard let json = remoteJSON, let track = Self.track(fromRemoteJSON: json) else { return nil }
                newRemote.append(track)
                return track.id
            }
            if let local = localByKey[key] { return local.id }
            guard SyncKeys.isLocal(key) else { return nil }
            let ghost = StableID.uuid(for: key)
            state.ghosts[ghost.uuidString] = key
            return ghost
        }

        for category in SyncCategory.allCases where categories.contains(category) {
            let doc = merged.document(category)
            switch category {
            case .playlists:
                let current = currentValues(.playlists)
                let change = SyncMerge.changes(from: current, to: doc)
                guard change.added + change.updated + change.removed > 0 else { continue }
                describe(category, change)
                var list: [Playlist] = []
                for (id, value) in doc.liveValues {
                    let tracks = value["tracks"]?.objectValue ?? [:]
                    let ids = (value["items"]?.arrayValue ?? []).compactMap { item -> UUID? in
                        guard let key = item.stringValue else { return nil }
                        return resolve(key, remoteJSON: tracks[key])
                    }
                    let created = value["created"]?.doubleValue.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
                    list.append(Playlist(id: UUID(uuidString: id) ?? StableID.uuid(for: id),
                                         name: value["name"]?.stringValue ?? "歌单", trackIDs: ids, dateCreated: created))
                }
                syncedPlaylists = list.sorted { $0.dateCreated != $1.dateCreated ? $0.dateCreated < $1.dateCreated : $0.id.uuidString < $1.id.uuidString }

            case .likes:
                let current = currentValues(.likes)
                let change = SyncMerge.changes(from: current, to: doc)
                guard change.added + change.updated + change.removed > 0 else { continue }
                describe(category, change)
                let ordered = doc.entries.filter { !$0.value.deleted }
                    .sorted { $0.value.modified != $1.value.modified ? $0.value.modified > $1.value.modified : $0.key < $1.key }
                syncedFavorites = ordered.compactMap { key, entry in resolve(key, remoteJSON: entry.value) }

            case .history:
                let history = PlayHistoryStore.shared
                var entries: [PlayHistoryStore.Entry] = []
                for item in SyncHistory.items(doc) {
                    if SyncKeys.isRemote(item.key), let track = Self.track(fromRemoteJSON: item.value) {
                        entries.append(.init(track: track, playedAt: item.playedAt))
                    } else if let local = localByKey[item.key] {
                        entries.append(.init(track: local, playedAt: item.playedAt))
                    }
                }
                let before = history.entries.map { "\($0.track.id)@\(SyncMerge.rounded($0.playedAt).timeIntervalSince1970)" }
                let after = entries.map { "\($0.track.id)@\($0.playedAt.timeIntervalSince1970)" }
                if before != after || history.clearedAt.map(SyncMerge.rounded) != SyncHistory.clearedAt(doc) {
                    let added = Set(after).subtracting(before).count
                    if added > 0 { parts.append("播放记录新增 \(added)") }
                    history.replace(with: entries, clearedAt: SyncHistory.clearedAt(doc))
                }

            case .listening:
                let stats = ListeningStatsStore.shared
                let synced = SyncListening.events(doc)
                let cleared = SyncListening.clearedAt(doc)
                let local = stats.events
                // Plays recorded while the sync ran stay (longer copy of a play wins).
                let kept = local.filter { e in cleared.map { e.startedAt > $0 } ?? true }
                let merged = SyncListening.merge(synced, kept)
                let before = Set(local.map { "\($0.id)@\($0.played)" })
                let after = Set(merged.map { "\($0.id)@\($0.played)" })
                if before != after || stats.clearedAt.map(SyncMerge.rounded) != cleared {
                    let added = Set(merged.map(\.id)).subtracting(local.map(\.id)).count
                    if added > 0 { parts.append("听歌统计新增 \(added)") }
                    stats.replace(with: merged, clearedAt: cleared ?? stats.clearedAt)
                }

            case .settings:
                var changed = 0
                for (key, value) in doc.liveValues where Self.syncedSettingKeys.contains(key) {
                    let current = UserDefaults.standard.object(forKey: key).map { JSONValue(any: $0) }
                    guard current != value else { continue }
                    changed += 1
                    switch key {
                    case "plugins.quality":
                        if let s = value.stringValue { PluginManager.shared.quality = s }
                    case "downloads.quality":
                        if let s = value.stringValue { DownloadManager.shared.quality = s }
                    case "downloads.askQuality":
                        if let b = value.boolValue { DownloadManager.shared.askQuality = b }
                    default:
                        UserDefaults.standard.set(value.foundationValue, forKey: key)
                    }
                }
                if changed > 0 {
                    parts.append("设置更新 \(changed)")
                    AppPreferences.shared.reloadFromDefaults()
                }

            case .plugins:
                parts += await applyPlugins(doc)

            case .lyricSources:
                var choices: [String: String] = [:]
                var unapplied: [String: JSONValue] = [:]
                for (key, value) in doc.liveValues {
                    guard let choice = value.stringValue else { continue }
                    if key.hasPrefix("u:") {
                        choices[String(key.dropFirst(2))] = choice
                    } else if let local = localByKey[key] {
                        choices[local.id.uuidString] = choice
                    } else {
                        unapplied[key] = value
                    }
                }
                state.unapplied[category.rawValue] = unapplied
                let saved = LyricsSourceStore.savedChoices
                if saved != choices {
                    let diff = Set(choices.map { "\($0.key)=\($0.value)" }).symmetricDifference(Set(saved.map { "\($0.key)=\($0.value)" })).count
                    LyricsSourceStore.savedChoices = choices
                    parts.append("歌词源选择更新 \(max(1, diff / 2))")
                }

            case .accounts:
                parts += await applyAccounts(doc)
            }
        }

        if syncedPlaylists != nil || syncedFavorites != nil {
            library.applySynced(playlists: syncedPlaylists, favorites: syncedFavorites, remoteTracks: newRemote)
        }
        return parts.isEmpty ? "没有变化" : parts.joined(separator: "，")
    }

    private func applyPlugins(_ doc: SyncDocument) async -> [String] {
        var parts: [String] = []
        let plugins = PluginManager.shared
        let target = doc.liveValues
        for key in target.keys.sorted() where key.hasPrefix("index:") {
            let url = String(key.dropFirst("index:".count))
            if !plugins.indexes.contains(where: { $0.url == url }) {
                await plugins.addIndex(url)
                parts.append("已添加插件源")
            }
        }
        for (key, entry) in doc.entries where entry.deleted && key.hasPrefix("index:") {
            let url = String(key.dropFirst("index:".count))
            if plugins.indexes.contains(where: { $0.url == url }) { plugins.removeIndex(url) }
        }
        var unapplied: [String: JSONValue] = [:]
        var changed = 0
        for (key, value) in target where key.hasPrefix("plugin:") {
            let id = String(key.dropFirst("plugin:".count))
            guard let record = plugins.records[id], !plugins.devPluginIDs.contains(id) else {
                if plugins.records[id] == nil { unapplied[key] = value }
                continue
            }
            if let modes = value["modes"]?.objectValue {
                for (sourceID, raw) in modes {
                    guard let mode = SourceMode(rawValue: raw.stringValue ?? ""), record.sourceModes[sourceID] != mode else { continue }
                    plugins.setMode(mode, for: sourceID)
                    changed += 1
                }
            }
            if let enabled = value["enabled"]?.boolValue, enabled != record.enabled {
                await plugins.setEnabled(id, enabled)
                changed += 1
            }
        }
        if changed > 0 { parts.append("插件设置更新 \(changed)") }
        state.unapplied[SyncCategory.plugins.rawValue] = unapplied
        let pending = Self.pendingList(from: unapplied)
        if Set(pending.map(\.id)).subtracting(pendingPlugins.map(\.id)).count > 0 {
            parts.append("其他设备有 \(pending.count) 个插件未安装")
        }
        pendingPlugins = pending
        return parts
    }

    private func applyAccounts(_ doc: SyncDocument) async -> [String] {
        var parts: [String] = []
        let store = AccountStore.shared
        var toImport: [JSONValue] = []
        var keys: [(String, String)] = []
        for (key, value) in doc.liveValues {
            guard let source = value["source"]?.stringValue, let userId = value["userId"]?.stringValue else { continue }
            if store.accounts.contains(where: { $0.sourceID == source && $0.userId == userId }) { continue }
            let digest = value["credentials"]?.jsonString ?? ""
            if state.importedAccounts[key] == digest { continue }
            guard PluginManager.shared.client(for: source) != nil else { continue }
            toImport.append(value)
            keys.append((key, digest))
        }
        guard !toImport.isEmpty else { return parts }
        let previousError = store.lastError
        let payload = JSONValue.object(["format": "yuetune.accounts", "version": 1, "accounts": .array(toImport)])
        let count = (try? await store.importText(payload.jsonString)) ?? 0
        for (key, digest) in keys { state.importedAccounts[key] = digest }
        if count > 0 { parts.append("导入账号 \(count) 个") }
        if store.lastError != previousError {
            if let message = store.lastError { AppLog.shared.add(.warn, "同步", message) }
            store.lastError = previousError
        }
        return parts
    }

    /// Swaps placeholders for local files that have since been imported here.
    private func resolveGhosts() {
        guard let library, !state.ghosts.isEmpty else { return }
        let localByKey = library.localTracksBySyncKey()
        var replacements: [UUID: UUID] = [:]
        for (ghost, key) in state.ghosts {
            if let local = localByKey[key], let ghostID = UUID(uuidString: ghost) { replacements[ghostID] = local.id }
        }
        // Forget placeholders no playlist uses any more.
        let used = Set(library.playlists.flatMap(\.trackIDs).map(\.uuidString))
        state.ghosts = state.ghosts.filter { used.contains($0.key) }
        guard !replacements.isEmpty else { return }
        let lists = library.playlists.map { playlist -> Playlist in
            var p = playlist
            p.trackIDs = p.trackIDs.map { replacements[$0] ?? $0 }
            return p
        }
        let favorites = lists.first { $0.isFavorites == true }?.trackIDs
        library.applySynced(playlists: lists.filter { $0.isFavorites != true }, favorites: favorites, remoteTracks: [])
        for ghost in replacements.keys { state.ghosts[ghost.uuidString] = nil }
    }

    private func commit(_ merged: SyncBundle, _ categories: Set<SyncCategory>) {
        for category in categories {
            state.ledger[category.rawValue] = merged.document(category)
        }
        saveState()
    }

    private func saveState() {
        guard let data = try? SyncBundle.encoder().encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    private static func pruned(_ bundle: SyncBundle) -> SyncBundle {
        var out = bundle
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        for (key, doc) in bundle.categories { out.categories[key] = SyncMerge.pruneTombstones(doc, olderThan: cutoff) }
        return out
    }

    // MARK: - Encoding helpers

    private static func remoteJSON(_ remote: RemoteSongRef) -> JSONValue {
        ["s": .string(remote.sourceID), "song": remote.song]
    }

    private static func track(fromRemoteJSON json: JSONValue) -> Track? {
        guard let source = json["s"]?.stringValue, let song = json["song"], song["id"] != nil,
              let remote = RemoteSong(sourceID: source, json: song) else { return nil }
        return Track.remote(remote)
    }

    private static func historyValue(_ track: Track) -> JSONValue {
        if let remote = track.remote { return remoteJSON(remote) }
        return ["title": .string(track.title), "artist": .string(track.artist), "album": .string(track.album)]
    }

    private static func originJSON(_ origin: PluginOrigin) -> JSONValue {
        switch origin {
        case .file: return ["type": "file"]
        case .url(let u): return ["type": "url", "url": .string(u)]
        case .index(let indexURL): return ["type": "index", "url": .string(indexURL)]
        case .development(let path): return ["type": "development", "url": .string(path)]
        }
    }

    private static func pendingList(from unapplied: [String: JSONValue]) -> [SyncedPluginInfo] {
        unapplied.compactMap { key, value -> SyncedPluginInfo? in
            guard key.hasPrefix("plugin:") else { return nil }
            let id = String(key.dropFirst("plugin:".count))
            let type = value["origin"]?["type"]?.stringValue
            let url = value["origin"]?["url"]?.stringValue
            return SyncedPluginInfo(id: id, name: value["name"]?.stringValue ?? id,
                                    installURL: type == "url" ? url : nil,
                                    indexURL: type == "index" ? url : nil)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
