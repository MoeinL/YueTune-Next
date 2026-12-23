import Foundation
import Observation

/// Checks GitHub Releases of MoeinL/YueTune-Next for a newer CI build.
@MainActor
@Observable
final class UpdateChecker {
    static let shared = UpdateChecker()

    static let repository = "MoeinL/YueTune-Next"
    static let releasesPage = URL(string: "https://github.com/\(repository)/releases")!

    struct Available: Equatable, Sendable {
        var tag: String
        var build: Int
        var url: URL
    }

    enum UpdateError: LocalizedError {
        case http(Int), noReleases, rateLimited

        var errorDescription: String? {
            switch self {
            case .http(let code): return "GitHub 返回 HTTP \(code)"
            case .noReleases: return "YueTune 暂无已发布版本，请稍后再检查更新。"
            case .rateLimited: return "GitHub 接口访问次数已达上限，请稍后再检查更新。"
            }
        }
    }

    private(set) var available: Available?
    private(set) var isChecking = false
    private(set) var lastChecked: Date?
    private(set) var lastError: String?

    private let lastCheckKey = "update.lastCheck"

    var currentBuild: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    /// At most every 6 hours, on launch / foreground. Local builds (build 1) skip it.
    func checkIfDue() async {
        guard currentBuild > 1 else { return }
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        guard Date().timeIntervalSince1970 - last > 6 * 3600 else { return }
        await check(manual: false)
    }

    func check(manual: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases?per_page=10")!)
            request.timeoutInterval = 15
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("YueTune", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            if status == 403 || status == 429 { throw UpdateError.rateLimited }
            guard status < 400 else { throw UpdateError.http(status) }
            let releases = try JSONValue.parse(data).arrayValue ?? []
            guard let newest = ReleaseVersion.newest(in: releases) else { throw UpdateError.noReleases }
            lastChecked = Date()
            lastError = nil
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckKey)
            if newest.build > currentBuild {
                let url = newest.url.flatMap(URL.init(string:)) ?? Self.releasesPage
                available = Available(tag: newest.tag, build: newest.build, url: url)
                AppLog.shared.add(.info, LogCategory.update, "发现新版本 \(newest.tag)（当前 build-\(currentBuild)）")
            } else {
                available = nil
                if manual { AppLog.shared.add(.info, LogCategory.update, "已是最新版本（build-\(currentBuild)）") }
            }
        } catch {
            lastError = error.localizedDescription
            AppLog.shared.add(.warn, LogCategory.update, "检查更新失败：\(error.localizedDescription)")
        }
    }
}
