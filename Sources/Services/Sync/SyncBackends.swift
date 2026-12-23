import Foundation
import CloudKit

/// What a backend returned on pull: the stored bundle (nil when nothing was
/// uploaded yet) and whatever it needs to detect concurrent writes on push.
struct RemoteSnapshot {
    var bundle: SyncBundle?
    var etag: String?
    var records: [SyncCategory: CKRecord] = [:]
}

@MainActor
protocol SyncRemote: AnyObject {
    var name: String { get }
    func pull(_ categories: Set<SyncCategory>) async throws -> RemoteSnapshot
    /// Uploads `bundle`; throws `SyncError.conflict` when another device wrote first.
    func push(_ bundle: SyncBundle, changed: Set<SyncCategory>, over snapshot: RemoteSnapshot) async throws
}

// MARK: - iCloud (CloudKit private database)

/// Availability of iCloud for this install.
enum CloudStatus: Equatable {
    case unknown
    case checking
    case available(container: String)
    /// The signature has no iCloud entitlements (unsigned / sideloaded builds).
    case noEntitlement
    case noAccount
    case restricted
    case temporarilyUnavailable
    case failed(String)

    var isAvailable: Bool { if case .available = self { return true } else { return false } }

    var title: String {
        switch self {
        case .unknown, .checking: return "正在检查…"
        case .available: return "可用"
        case .noEntitlement: return "此安装不支持"
        case .noAccount: return "未登录 iCloud"
        case .restricted: return "受限制"
        case .temporarilyUnavailable: return "暂时不可用"
        case .failed: return "出错"
        }
    }

    var explanation: String {
        switch self {
        case .unknown, .checking: return ""
        case .available(let container): return "使用 iCloud 私有数据库（\(container)）。数据只保存在你自己的 iCloud 账号里。"
        case .noEntitlement:
            return "当前安装包没有 iCloud 权限。YueTune 以未签名 IPA 发布，用 AltStore / SideStore 等工具侧载时会用你自己的 Apple ID 重新签名，免费开发者账号无法使用 iCloud（CloudKit），签名时 iCloud 权限会被去掉，所以这台设备无法使用 iCloud 同步。\n\n可以改用下面的 WebDAV 同步（如坚果云、Nextcloud、群晖），或者导出同步包，用“文件”App、AirDrop 传到其他设备再导入。"
        case .noAccount: return "这台设备没有登录 iCloud，或者在系统设置中关闭了 iCloud Drive。登录后再试。"
        case .restricted: return "iCloud 被家长控制或设备管理限制。"
        case .temporarilyUnavailable: return "iCloud 账号暂时不可用（可能需要在系统设置中重新验证 Apple ID）。"
        case .failed(let m): return m
        }
    }
}

@MainActor
final class CloudKitRemote: SyncRemote {
    let name = "iCloud"
    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }
    static let recordType = "YueTuneSyncDocument"

    /// Only call after `CloudKitRemote.checkStatus()` returned `.available`:
    /// creating a container without the entitlement crashes the app.
    init(containerID: String) {
        container = CKContainer(identifier: containerID)
    }

    /// Checks the code signature first and touches CloudKit only when the
    /// iCloud entitlement is present.
    static func checkStatus() async -> CloudStatus {
        let found: String? = await Task.detached(priority: .utility) {
            EntitlementsReader.cloudKitContainer(in: EntitlementsReader.current())
        }.value
        guard let containerID = found else { return .noEntitlement }
        do {
            switch try await CKContainer(identifier: containerID).accountStatus() {
            case .available: return .available(container: containerID)
            case .noAccount: return .noAccount
            case .restricted: return .restricted
            case .temporarilyUnavailable: return .temporarilyUnavailable
            case .couldNotDetermine: return .failed("无法确定 iCloud 账号状态")
            @unknown default: return .failed("无法确定 iCloud 账号状态")
            }
        } catch {
            return .failed(Self.describe(error))
        }
    }

    private static func recordID(_ category: SyncCategory) -> CKRecord.ID {
        CKRecord.ID(recordName: "sync-\(category.rawValue)")
    }

    func pull(_ categories: Set<SyncCategory>) async throws -> RemoteSnapshot {
        let ids = categories.map(Self.recordID)
        let results: [CKRecord.ID: Result<CKRecord, Error>]
        do {
            results = try await database.records(for: ids)
        } catch {
            throw SyncError.message(Self.describe(error))
        }
        var snapshot = RemoteSnapshot()
        var docs: [SyncCategory: SyncDocument] = [:]
        var device = ""
        var created = Date.distantPast
        for category in categories {
            guard let result = results[Self.recordID(category)] else { continue }
            switch result {
            case .success(let record):
                snapshot.records[category] = record
                if let asset = record["payload"] as? CKAsset, let url = asset.fileURL,
                   let data = try? Data(contentsOf: url),
                   let doc = try? SyncBundle.decoder.decode(SyncDocument.self, from: data) {
                    docs[category] = doc
                }
                if let d = record["device"] as? String { device = d }
                if let m = record["modifiedAt"] as? Date, m > created { created = m }
            case .failure(let error):
                if (error as? CKError)?.code == .unknownItem { continue }
                throw SyncError.message(Self.describe(error))
            }
        }
        if !docs.isEmpty {
            snapshot.bundle = SyncBundle(device: device, createdAt: created == .distantPast ? Date() : created, categories: docs)
        }
        return snapshot
    }

    func push(_ bundle: SyncBundle, changed: Set<SyncCategory>, over snapshot: RemoteSnapshot) async throws {
        guard !changed.isEmpty else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var records: [CKRecord] = []
        for category in changed {
            let record = snapshot.records[category] ?? CKRecord(recordType: Self.recordType, recordID: Self.recordID(category))
            let file = dir.appendingPathComponent("\(category.rawValue)-\(UUID().uuidString).json")
            try SyncBundle.encoder().encode(bundle.document(category)).write(to: file, options: .atomic)
            record["payload"] = CKAsset(fileURL: file)
            record["modifiedAt"] = Date() as NSDate
            record["device"] = bundle.device as NSString
            record["format"] = NSNumber(value: SyncBundle.currentVersion)
            records.append(record)
        }
        let result: (saveResults: [CKRecord.ID: Result<CKRecord, Error>], deleteResults: [CKRecord.ID: Result<Void, Error>])
        do {
            result = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
        } catch {
            if (error as? CKError)?.code == .serverRecordChanged { throw SyncError.conflict }
            throw SyncError.message(Self.describe(error))
        }
        for (_, r) in result.saveResults {
            if case .failure(let error) = r {
                if (error as? CKError)?.code == .serverRecordChanged { throw SyncError.conflict }
                throw SyncError.message(Self.describe(error))
            }
        }
    }

    static func describe(_ error: Error) -> String {
        guard let ck = error as? CKError else { return error.localizedDescription }
        switch ck.code {
        case .notAuthenticated: return "未登录 iCloud"
        case .networkUnavailable, .networkFailure: return "网络不可用，请检查网络连接"
        case .quotaExceeded: return "iCloud 存储空间已满"
        case .badContainer, .missingEntitlement: return "iCloud 容器配置不正确（\(ck.code.rawValue)）"
        case .permissionFailure: return "没有访问 iCloud 的权限"
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return "iCloud 服务繁忙，请稍后重试"
        case .accountTemporarilyUnavailable: return "iCloud 账号暂时不可用"
        default: return "iCloud 错误：\(ck.localizedDescription)"
        }
    }
}

// MARK: - WebDAV

/// One JSON file (`<base>/YueTune/yuetune-sync.json`) on any WebDAV server
/// (坚果云, Nextcloud, 群晖, …). Concurrent writes are caught with ETags.
@MainActor
final class WebDAVRemote: SyncRemote {
    let name = "WebDAV"
    private let fileURL: URL
    private let folderURL: URL
    private let auth: String
    private let session: URLSession

    init(base: String, user: String, password: String) throws {
        guard let file = WebDAVPaths.fileURL(base: base), let folder = WebDAVPaths.folderURL(base: base) else {
            throw SyncError.message("WebDAV 地址无效")
        }
        fileURL = file
        folderURL = folder
        auth = WebDAVPaths.basicAuth(user: user, password: password)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    private func request(_ url: URL, method: String) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue(auth, forHTTPHeaderField: "Authorization")
        return r
    }

    private func send(_ request: URLRequest, body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        do {
            let result: (Data, URLResponse)
            if let body {
                result = try await session.upload(for: request, from: body)
            } else {
                result = try await session.data(for: request)
            }
            let (data, response) = result
            guard let http = response as? HTTPURLResponse else { throw SyncError.message("WebDAV 服务器没有响应") }
            if http.statusCode == 401 { throw SyncError.message("WebDAV 用户名或密码错误") }
            return (data, http)
        } catch let error as SyncError {
            throw error
        } catch {
            throw SyncError.message("无法连接 WebDAV 服务器：\(error.localizedDescription)")
        }
    }

    /// Checks the address and login (used by 「测试连接」).
    func test() async throws {
        var r = request(folderURL.deletingLastPathComponent(), method: "PROPFIND")
        r.setValue("0", forHTTPHeaderField: "Depth")
        let (_, http) = try await send(r)
        guard (200..<300).contains(http.statusCode) || http.statusCode == 207 else {
            throw SyncError.http(http.statusCode, http.statusCode == 404 ? "地址不存在" : "")
        }
    }

    func pull(_ categories: Set<SyncCategory>) async throws -> RemoteSnapshot {
        let (data, http) = try await send(request(fileURL, method: "GET"))
        if http.statusCode == 404 { return RemoteSnapshot() }
        guard (200..<300).contains(http.statusCode) else { throw SyncError.http(http.statusCode, "") }
        let etag = http.value(forHTTPHeaderField: "ETag")
        return RemoteSnapshot(bundle: try SyncBundle.decode(data), etag: etag)
    }

    func push(_ bundle: SyncBundle, changed: Set<SyncCategory>, over snapshot: RemoteSnapshot) async throws {
        guard !changed.isEmpty else { return }
        if snapshot.bundle == nil {
            // First upload: create the folder (405 means it exists already).
            let (_, mk) = try await send(request(folderURL, method: "MKCOL"))
            if !(200..<300).contains(mk.statusCode) && ![301, 405].contains(mk.statusCode) {
                throw SyncError.http(mk.statusCode, "无法创建 YueTune 文件夹")
            }
        }
        var r = request(fileURL, method: "PUT")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let etag = snapshot.etag {
            r.setValue(etag, forHTTPHeaderField: "If-Match")
        } else if snapshot.bundle == nil {
            r.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        let (_, http) = try await send(r, body: try bundle.encoded())
        if http.statusCode == 412 { throw SyncError.conflict }
        guard (200..<300).contains(http.statusCode) else { throw SyncError.http(http.statusCode, "上传失败") }
    }
}
