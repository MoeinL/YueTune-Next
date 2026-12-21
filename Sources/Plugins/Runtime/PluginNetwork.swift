import Foundation

/// One cookie in a plugin's own jar (`coda.net.cookies`).
struct StoredCookie: Codable, Hashable, Sendable {
    var name: String
    var value: String
    var domain: String
    var path: String
    /// Seconds since 1970; `nil` for session cookies (kept until cleared).
    var expires: Double?
    var secure: Bool
    var hostOnly: Bool

    var isExpired: Bool {
        guard let expires else { return false }
        return expires < Date().timeIntervalSince1970
    }

    func matches(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let d = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if hostOnly {
            guard host == d else { return false }
        } else {
            guard host == d || host.hasSuffix("." + d) else { return false }
        }
        if secure && url.scheme?.lowercased() != "https" { return false }
        let requestPath = url.path.isEmpty ? "/" : url.path
        let p = path.isEmpty ? "/" : path
        if requestPath == p { return true }
        guard requestPath.hasPrefix(p) else { return false }
        return p.hasSuffix("/") || requestPath.dropFirst(p.count).hasPrefix("/")
    }

    /// The shape scripts see: `{ name, value, domain, path, expires }` (expires in ms).
    var json: JSONValue {
        var o: [String: JSONValue] = ["name": .string(name), "value": .string(value),
                                      "domain": .string(domain), "path": .string(path)]
        if let expires { o["expires"] = .number((expires * 1000).rounded()) }
        return .object(o)
    }

    init(name: String, value: String, domain: String, path: String, expires: Double?, secure: Bool, hostOnly: Bool) {
        self.name = name; self.value = value; self.domain = domain; self.path = path
        self.expires = expires; self.secure = secure; self.hostOnly = hostOnly
    }

    init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path
        expires = cookie.expiresDate?.timeIntervalSince1970
        secure = cookie.isSecure
        hostOnly = !cookie.domain.hasPrefix(".")
    }

    /// From a script's cookie object; `expires` may be ms or seconds.
    init?(json: JSONValue) {
        guard let name = json["name"]?.stringValue, let domain = json["domain"]?.stringValue else { return nil }
        self.name = name
        value = json["value"]?.stringValue ?? ""
        self.domain = domain
        path = json["path"]?.stringValue ?? "/"
        if let e = json["expires"]?.doubleValue, e > 0 {
            expires = e > 100_000_000_000 ? e / 1000 : e
        } else {
            expires = nil
        }
        secure = json["secure"]?.boolValue ?? false
        hostOnly = !domain.hasPrefix(".")
    }

    var httpCookie: HTTPCookie? {
        var props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires { props[.expires] = Date(timeIntervalSince1970: expires) }
        if secure { props[.secure] = "TRUE" }
        return HTTPCookie(properties: props)
    }
}

/// Persistent per-plugin cookie jar.
final class PluginCookieJar: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var cookies: [StoredCookie] = []

    init(pluginID: String) {
        url = PluginPaths.dataDirectory(for: pluginID).appendingPathComponent("cookies.json")
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([StoredCookie].self, from: data) {
            cookies = decoded.filter { !$0.isExpired }
        }
    }

    func cookies(for url: URL) -> [StoredCookie] {
        lock.lock(); defer { lock.unlock() }
        return cookies.filter { !$0.isExpired && $0.matches(url) }
            .sorted { $0.path.count > $1.path.count }
    }

    func headerValue(for url: URL) -> String? {
        let list = cookies(for: url)
        guard !list.isEmpty else { return nil }
        return list.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// Stores the response's `Set-Cookie` headers; returns their `name=value` parts.
    @discardableResult
    func store(from response: HTTPURLResponse, url: URL, persist: Bool = true) -> [String] {
        let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, pair in
            if let k = pair.key as? String, let v = pair.value as? String { result[k] = v }
        }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url)
        guard persist else { return parsed.map { "\($0.name)=\($0.value)" } }
        for cookie in parsed { set(StoredCookie(cookie)) }
        return parsed.map { "\($0.name)=\($0.value)" }
    }

    func set(_ cookie: StoredCookie) {
        lock.lock()
        cookies.removeAll { $0.name == cookie.name && $0.domain.lowercased() == cookie.domain.lowercased() && $0.path == cookie.path }
        if !cookie.isExpired { cookies.append(cookie) }
        lock.unlock()
        save()
    }

    func list(domain: String?) -> [StoredCookie] {
        lock.lock(); defer { lock.unlock() }
        guard let domain = domain?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")), !domain.isEmpty else {
            return cookies.filter { !$0.isExpired }
        }
        return cookies.filter { c in
            let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return !c.isExpired && (d == domain || d.hasSuffix("." + domain) || domain.hasSuffix("." + d))
        }
    }

    func remove(name: String?, domain: String?) {
        lock.lock()
        let d = domain?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        cookies.removeAll { c in
            let cd = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let nameMatches = name == nil || c.name == name
            let domainMatches = d == nil || d!.isEmpty || cd == d || cd.hasSuffix("." + d!)
            return nameMatches && domainMatches
        }
        lock.unlock()
        save()
    }

    func clear() {
        lock.lock(); cookies.removeAll(); lock.unlock()
        save()
    }

    private func save() {
        lock.lock()
        let snapshot = cookies.filter { !$0.isExpired }
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
    }
}

/// A request as built by the script-side `coda.net.fetch`.
struct PluginFetchRequest {
    var url: String
    var method: String
    var headers: [(String, String)]
    var body: Data?
    var timeoutMs: Double
    var redirect: String
    var useCookies: Bool
    var userAgent: String?
}

struct PluginFetchResponse {
    var status: Int
    var statusText: String
    var url: String
    var redirected: Bool
    var headers: [(String, String)]
    var setCookies: [String]
    var body: Data
    var charset: String?

    var json: JSONValue {
        .object([
            "status": .number(Double(status)),
            "statusText": .string(statusText),
            "url": .string(url),
            "redirected": .bool(redirected),
            "headers": .array(headers.map { .array([.string($0.0), .string($0.1)]) }),
            "setCookies": .array(setCookies.map { .string($0) }),
            "charset": charset.map { .string($0) } ?? .null,
        ])
    }
}

/// `coda.net` for one plugin: host allow-list, cookie jar, redirects.
final class PluginNetwork: @unchecked Sendable {
    static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

    let hosts: [String]
    let jar: PluginCookieJar
    private let session: URLSession

    init(pluginID: String, hosts: [String]) {
        self.hosts = hosts
        jar = PluginCookieJar(pluginID: pluginID)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 30 * 60
        session = URLSession(configuration: config)
    }

    func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        return HostPattern.allows(url.host, patterns: hosts)
    }

    func validatedURL(_ text: String) throws -> URL {
        guard let url = URL(string: text) ?? URL(string: text.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "") else {
            throw PluginError("invalid-argument", "无效的网址")
        }
        guard isAllowed(url) else {
            throw PluginError("permission-denied", "plugin.json 的 hosts 没有列出 \(url.host ?? text)")
        }
        return url
    }

    func fetch(_ request: PluginFetchRequest) async throws -> PluginFetchResponse {
        let url = try validatedURL(request.url)
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = min(max(request.timeoutMs, 1000), 60_000) / 1000
        var hasCookieHeader = false
        var hasUserAgent = false
        for (name, value) in request.headers {
            let lower = name.lowercased()
            if lower == "cookie" { hasCookieHeader = true }
            if lower == "user-agent" { hasUserAgent = true }
            if lower == "content-length" || lower == "host" || lower == "connection" { continue }
            urlRequest.addValue(value, forHTTPHeaderField: name)
        }
        if !hasUserAgent { urlRequest.setValue(request.userAgent ?? Self.defaultUserAgent, forHTTPHeaderField: "User-Agent") }
        let useJar = request.useCookies && !hasCookieHeader
        if useJar, let cookie = jar.headerValue(for: url) { urlRequest.setValue(cookie, forHTTPHeaderField: "Cookie") }
        urlRequest.httpBody = request.body

        let delegate = RedirectDelegate(network: self, mode: request.redirect, useJar: useJar)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest, delegate: delegate)
        } catch {
            if let blocked = delegate.failure { throw blocked }
            throw PluginError("network", Self.describe(error))
        }
        if let blocked = delegate.failure { throw blocked }
        guard let http = response as? HTTPURLResponse else { throw PluginError("network", "无效的响应") }
        let finalURL = http.url ?? url
        let setCookies = jar.store(from: http, url: finalURL, persist: request.useCookies)
        var headers: [(String, String)] = []
        for (key, value) in http.allHeaderFields {
            guard let k = key as? String else { continue }
            headers.append((k.lowercased(), "\(value)"))
        }
        return PluginFetchResponse(
            status: http.statusCode,
            statusText: HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
            url: finalURL.absoluteString,
            redirected: delegate.redirected,
            headers: headers,
            setCookies: setCookies,
            body: data,
            charset: http.textEncodingName)
    }

    /// `coda.net.upload`: streams a picked file (or a slice of it).
    func upload(url text: String, file: URL, method: String, headers: [(String, String)], offset: Int?, length: Int?,
                timeoutMs: Double?, useCookies: Bool, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> PluginFetchResponse {
        let url = try validatedURL(text)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = min(max(timeoutMs ?? 30 * 60_000, 1000), 30 * 60_000) / 1000
        var hasCookie = false
        for (k, v) in headers {
            if k.lowercased() == "cookie" { hasCookie = true }
            if k.lowercased() == "content-length" { continue }
            request.addValue(v, forHTTPHeaderField: k)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if useCookies && !hasCookie, let cookie = jar.headerValue(for: url) { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let delegate = UploadDelegate(progress: progress)
        let data: Data
        let response: URLResponse
        do {
            if offset != nil || length != nil {
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(offset ?? 0))
                let slice = length.map { handle.readData(ofLength: $0) } ?? handle.readDataToEndOfFile()
                (data, response) = try await session.upload(for: request, from: slice, delegate: delegate)
            } else {
                (data, response) = try await session.upload(for: request, fromFile: file, delegate: delegate)
            }
        } catch {
            throw PluginError("network", Self.describe(error))
        }
        guard let http = response as? HTTPURLResponse else { throw PluginError("network", "无效的响应") }
        let setCookies = jar.store(from: http, url: http.url ?? url, persist: useCookies && !hasCookie)
        var outHeaders: [(String, String)] = []
        for (key, value) in http.allHeaderFields {
            if let k = key as? String { outHeaders.append((k.lowercased(), "\(value)")) }
        }
        return PluginFetchResponse(status: http.statusCode,
                                   statusText: HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                                   url: (http.url ?? url).absoluteString, redirected: false,
                                   headers: outHeaders, setCookies: setCookies, body: data, charset: http.textEncodingName)
    }

    static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "网络请求超时"
            case .notConnectedToInternet: return "没有网络连接"
            case .cannotFindHost, .dnsLookupFailed: return "找不到服务器"
            case .secureConnectionFailed, .serverCertificateUntrusted: return "安全连接失败"
            case .cancelled: return "请求已取消"
            default: return "网络错误（\(urlError.code.rawValue)）"
            }
        }
        return error.localizedDescription
    }

    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let network: PluginNetwork
        let mode: String
        let useJar: Bool
        var redirected = false
        var failure: PluginError?

        init(network: PluginNetwork, mode: String, useJar: Bool) {
            self.network = network
            self.mode = mode
            self.useJar = useJar
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if useJar, let from = response.url { network.jar.store(from: response, url: from) }
            switch mode {
            case "manual":
                completionHandler(nil)
                return
            case "error":
                failure = PluginError("network", "请求被重定向")
                task.cancel()
                completionHandler(nil)
                return
            default:
                break
            }
            guard let target = request.url, network.isAllowed(target) else {
                // Redirects to hosts outside the allow-list are not followed.
                completionHandler(nil)
                return
            }
            redirected = true
            var next = request
            if useJar {
                next.setValue(network.jar.headerValue(for: target), forHTTPHeaderField: "Cookie")
            }
            completionHandler(next)
        }
    }

    private final class UploadDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let progress: @Sendable (Int64, Int64) -> Void
        init(progress: @escaping @Sendable (Int64, Int64) -> Void) { self.progress = progress }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            progress(totalBytesSent, totalBytesExpectedToSend)
        }
    }
}

/// Multipart form bodies for `coda.net.multipart`.
enum Multipart {
    struct Field {
        var name: String
        var value: [UInt8]
        var filename: String?
        var contentType: String?
    }

    static func encode(_ fields: [Field]) -> (contentType: String, body: Data) {
        let boundary = "----CodaFormBoundary" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var body = Data()
        for field in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            var disposition = "Content-Disposition: form-data; name=\"\(field.name)\""
            if let filename = field.filename { disposition += "; filename=\"\(filename)\"" }
            body.append(Data((disposition + "\r\n").utf8))
            if let type = field.contentType ?? (field.filename != nil ? "application/octet-stream" : nil) {
                body.append(Data("Content-Type: \(type)\r\n".utf8))
            }
            body.append(Data("\r\n".utf8))
            body.append(Data(field.value))
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return ("multipart/form-data; boundary=\(boundary)", body)
    }
}
