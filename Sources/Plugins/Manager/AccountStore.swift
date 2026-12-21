import Foundation
import Observation

/// A signed-in platform account. Credentials live in the keychain.
struct PluginAccount: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var sourceID: String
    var userId: String
    var nickname: String
    var avatarURL: String?
    var membershipName: String?
    var isMember: Bool?
    var isActive: Bool
    var addedAt: Date

    var membershipTitle: String { Membership.displayName(name: membershipName, isMember: isMember) }
}

/// Accounts for every platform (设置 → 账号管理). The host keeps credentials
/// and switches accounts; plugins only talk to their platform (GUIDE §8).
@MainActor
@Observable
final class AccountStore {
    static let shared = AccountStore()

    private(set) var accounts: [PluginAccount] = []
    var lastError: String?

    @ObservationIgnored private var refreshTasks: [String: Task<Void, Never>] = [:]
    private let keychainService = "com.moeinl.yuetune.accounts"

    private init() {
        if let data = try? Data(contentsOf: PluginPaths.accountsFile),
           let list = try? JSONDecoder().decode([PluginAccount].self, from: data) {
            accounts = list
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(accounts) { try? data.write(to: PluginPaths.accountsFile, options: .atomic) }
    }

    func credentials(for account: PluginAccount) -> [String: String]? {
        guard let text = Keychain.get(service: keychainService, account: account.id.uuidString),
              let json = try? JSONValue.parse(text) else { return nil }
        return json.objectValue?.compactMapValues(\.stringValue)
    }

    private func storeCredentials(_ credentials: [String: String], for id: UUID) {
        let json = JSONValue.object(credentials.mapValues { .string($0) })
        Keychain.set(json.jsonString, service: keychainService, account: id.uuidString)
    }

    func activeAccount(for sourceID: String) -> PluginAccount? {
        accounts.first { $0.sourceID == sourceID && $0.isActive }
    }

    func accounts(for sourceID: String) -> [PluginAccount] { accounts.filter { $0.sourceID == sourceID } }

    /// Accounts sorted for the settings cards (platform order of the plugin list).
    var sortedAccounts: [PluginAccount] {
        accounts.sorted { a, b in
            if a.isActive != b.isActive { return a.isActive }
            return a.addedAt < b.addedAt
        }
    }

    // MARK: Signing in

    /// Finishes any sign-in method: confirm with `getProfile`, save, then `restoreSession`.
    @discardableResult
    func completeLogin(sourceID: String, credentials raw: [String: String], nickname: String?) async throws -> PluginAccount {
        guard let client = PluginManager.shared.client(for: sourceID) else {
            throw PluginError("unsupported", "平台插件没有运行")
        }
        var credentials = raw
        var profile: RemoteProfile?
        if client.supports("auth@1", "getProfile") {
            profile = try await client.getProfile(credentials)
        }
        let userID = profile?.userId.isEmpty == false ? profile!.userId : (credentials["userid"] ?? "")
        guard !userID.isEmpty else { throw PluginError("invalid-argument", "插件返回的登录凭证缺少 userid") }
        if credentials["userid"] == nil { credentials["userid"] = userID }

        let existing = accounts.first { $0.sourceID == sourceID && $0.userId == userID }
        var account = existing ?? PluginAccount(id: UUID(), sourceID: sourceID, userId: userID, nickname: "",
                                                avatarURL: nil, membershipName: nil, isMember: nil, isActive: true, addedAt: Date())
        account.nickname = profile?.nickname ?? nickname ?? account.nickname
        if account.nickname.isEmpty { account.nickname = userID }
        account.avatarURL = profile?.avatarUrl ?? account.avatarURL
        storeCredentials(credentials, for: account.id)
        for i in accounts.indices where accounts[i].sourceID == sourceID { accounts[i].isActive = false }
        account.isActive = true
        if let i = accounts.firstIndex(where: { $0.id == account.id }) { accounts[i] = account } else { accounts.append(account) }
        save()
        try? await client.restoreSession(credentials)
        AppLog.shared.add(.info, "账号", "\(PluginManager.shared.platform(sourceID)?.name ?? sourceID) 已登录：\(account.nickname)")
        await refreshMembership(account.id)
        scheduleRefresh(sourceID: sourceID)
        return account
    }

    func activate(_ accountID: UUID) async {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        for i in accounts.indices where accounts[i].sourceID == account.sourceID {
            accounts[i].isActive = accounts[i].id == accountID
        }
        save()
        if let client = PluginManager.shared.client(for: account.sourceID), let creds = credentials(for: account) {
            do { try await client.restoreSession(creds) } catch { lastError = error.localizedDescription }
        }
        scheduleRefresh(sourceID: account.sourceID)
    }

    func logout(_ accountID: UUID) async {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        let creds = credentials(for: account)
        if account.isActive, let client = PluginManager.shared.client(for: account.sourceID) {
            await client.logout()
            if let creds { await client.revoke(creds) }
        }
        Keychain.set(nil, service: keychainService, account: account.id.uuidString)
        accounts.removeAll { $0.id == accountID }
        // Another saved account of the same platform takes over.
        if account.isActive, let next = accounts.firstIndex(where: { $0.sourceID == account.sourceID }) {
            accounts[next].isActive = true
            save()
            await activate(accounts[next].id)
        } else {
            refreshTasks[account.sourceID]?.cancel()
            save()
        }
    }

    // MARK: Restoring and refreshing

    /// Called when a plugin starts: puts each platform's active account in use.
    func restoreSessions(pluginID: String) async {
        guard let manifest = PluginManager.shared.manifests[pluginID] else { return }
        for source in manifest.sources {
            guard let account = activeAccount(for: source.id), let creds = credentials(for: account),
                  let client = PluginManager.shared.client(for: source.id),
                  client.supports("auth@1", "restoreSession") else { continue }
            do {
                try await client.restoreSession(creds)
            } catch {
                AppLog.shared.add(.warn, "账号", "\(source.displayName) 恢复登录失败：\(error.localizedDescription)")
            }
            await refreshMembership(account.id)
            scheduleRefresh(sourceID: source.id)
        }
    }

    func refreshMembership(_ accountID: UUID) async {
        guard let account = accounts.first(where: { $0.id == accountID }), let creds = credentials(for: account),
              let client = PluginManager.shared.client(for: account.sourceID) else { return }
        if client.supports("auth@1", "getMembership"), let info = try? await client.getMembership(creds) {
            guard let i = accounts.firstIndex(where: { $0.id == accountID }) else { return }
            accounts[i].membershipName = info["name"]?.stringValue
            accounts[i].isMember = info["isMember"]?.boolValue
            if let profile = info["profile"], profile.objectValue != nil {
                let p = RemoteProfile(json: profile)
                if let n = p.nickname, !n.isEmpty { accounts[i].nickname = n }
                if let a = p.avatarUrl { accounts[i].avatarURL = a }
            }
            save()
        } else if client.supports("auth@1", "getProfile"), let profile = try? await client.getProfile(creds) {
            guard let i = accounts.firstIndex(where: { $0.id == accountID }) else { return }
            if let n = profile.nickname, !n.isEmpty { accounts[i].nickname = n }
            if let a = profile.avatarUrl { accounts[i].avatarURL = a }
            save()
        }
    }

    /// `refreshSession`: renews expiring sessions, next check in 60–3600 s.
    private func scheduleRefresh(sourceID: String, after seconds: Double = 5) {
        refreshTasks[sourceID]?.cancel()
        guard let client = PluginManager.shared.client(for: sourceID), client.supports("auth@1", "refreshSession") else { return }
        refreshTasks[sourceID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.runRefresh(sourceID: sourceID)
        }
    }

    private func runRefresh(sourceID: String) async {
        guard let account = activeAccount(for: sourceID), let creds = credentials(for: account),
              let client = PluginManager.shared.client(for: sourceID) else { return }
        do {
            let result = try await client.refreshSession(creds)
            if let newCreds = result["credentials"]?.objectValue?.compactMapValues(\.stringValue), !newCreds.isEmpty {
                var merged = newCreds
                if merged["userid"] == nil { merged["userid"] = account.userId }
                storeCredentials(merged, for: account.id)
                try? await client.restoreSession(merged)
            }
            if let next = result["nextCheckSeconds"]?.doubleValue {
                scheduleRefresh(sourceID: sourceID, after: min(max(next, 60), 3600))
            }
        } catch {
            AppLog.shared.add(.warn, "账号", "\(sourceID) 续期失败：\(error.localizedDescription)")
            scheduleRefresh(sourceID: sourceID, after: 600)
        }
    }

    // MARK: Export / import (剪贴板)

    func exportText() -> String {
        let list: [JSONValue] = accounts.compactMap { account in
            guard let creds = credentials(for: account) else { return nil }
            var o: [String: JSONValue] = [
                "source": .string(account.sourceID),
                "userId": .string(account.userId),
                "nickname": .string(account.nickname),
                "credentials": .object(creds.mapValues { .string($0) }),
                "active": .bool(account.isActive),
            ]
            if let a = account.avatarURL { o["avatarUrl"] = .string(a) }
            return .object(o)
        }
        let json = JSONValue.object(["format": "yuetune.accounts", "version": 1, "accounts": .array(list)])
        return "yuetune-accounts:" + Base64.encode(Array(json.jsonString.utf8))
    }

    /// Accepts the exported text (or the raw JSON). Returns how many accounts were imported.
    func importText(_ text: String) async throws -> Int {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("yuetune-accounts:") { body.removeFirst("yuetune-accounts:".count) }
        var json: JSONValue?
        if let parsed = try? JSONValue.parse(body) { json = parsed }
        else if let bytes = Base64.decode(body), let parsed = try? JSONValue.parse(Data(bytes)) { json = parsed }
        guard let list = json?["accounts"]?.arrayValue ?? json?.arrayValue else {
            throw PluginError("invalid-argument", "剪贴板里没有可识别的登录数据")
        }
        var imported = 0
        var failures: [String] = []
        for item in list {
            guard let source = item["source"]?.stringValue ?? item["sourceID"]?.stringValue ?? item["platform"]?.stringValue,
                  let creds = item["credentials"]?.objectValue?.compactMapValues(\.stringValue), !creds.isEmpty else { continue }
            guard PluginManager.shared.client(for: source) != nil else {
                failures.append(source)
                continue
            }
            do {
                try await completeLogin(sourceID: source, credentials: creds, nickname: item["nickname"]?.stringValue)
                imported += 1
            } catch {
                failures.append("\(source)（\(error.localizedDescription)）")
            }
        }
        if !failures.isEmpty {
            lastError = "以下账号未导入：\(failures.joined(separator: "、"))。请先安装并启用对应平台的插件。"
        }
        return imported
    }
}
