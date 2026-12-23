import Foundation
import Observation
import SwiftUI
import WebKit
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// A sign-in / verification page opened by `coda.ui.openWebSession`.
@MainActor
final class WebSessionState: NSObject, Identifiable, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    let id = UUID()
    let title: String
    let webView: WKWebView
    let finishCookies: [String]
    let finishPrefixes: [String]
    let finishButton: String?
    private var continuation: CheckedContinuation<JSONValue, Error>?
    private var cookieTimer: Timer?

    init(options: JSONValue) {
        title = options["title"]?.nonEmptyString ?? "登录"
        let finish = options["finish"] ?? .null
        func list(_ v: JSONValue?) -> [String] {
            if let s = v?.stringValue { return [s] }
            return v?.arrayValue?.compactMap(\.stringValue) ?? []
        }
        finishCookies = list(finish["cookie"])
        finishPrefixes = list(finish["urlPrefix"])
        finishButton = finish["button"]?.nonEmptyString
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: config)
        if let ua = options["userAgent"]?.nonEmptyString { webView.customUserAgent = ua }
        super.init()
        webView.navigationDelegate = self
        config.websiteDataStore.httpCookieStore.add(self)
    }

    func start(options: JSONValue) async throws -> JSONValue {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for raw in options["cookies"]?.arrayValue ?? [] {
            if let cookie = StoredCookie(json: raw)?.httpCookie { await store.setCookie(cookie) }
        }
        guard let urlText = options["url"]?.stringValue, let url = URL(string: urlText) else {
            throw PluginError("invalid-argument", "openWebSession 需要 url")
        }
        return try await withCheckedThrowingContinuation { cont in
            continuation = cont
            webView.load(URLRequest(url: url))
            cookieTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.checkCookies() }
            }
        }
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in checkCookies() }
    }

    private func checkCookies() {
        guard continuation != nil, !finishCookies.isEmpty else { return }
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            Task { @MainActor in
                guard let self else { return }
                if cookies.contains(where: { self.finishCookies.contains($0.name) && !$0.value.isEmpty }) {
                    self.finish(url: self.webView.url?.absoluteString ?? "")
                }
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url?.absoluteString,
           finishPrefixes.contains(where: { url.hasPrefix($0) }) {
            decisionHandler(.cancel)
            finish(url: url)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { checkCookies() }

    func finish(url: String) {
        guard let cont = continuation else { return }
        continuation = nil
        cookieTimer?.invalidate()
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let list = cookies.map { StoredCookie($0).json }
            cont.resume(returning: .object(["url": .string(url), "cookies": .array(list)]))
            Task { @MainActor in PluginUI.shared.endWebSession(self) }
        }
    }

    func finishByButton() { finish(url: webView.url?.absoluteString ?? "") }

    func cancel() {
        guard let cont = continuation else { return }
        continuation = nil
        cookieTimer?.invalidate()
        cont.resume(throwing: PluginError.cancelled)
        PluginUI.shared.endWebSession(self)
    }
}

/// A background page opened by `coda.ui.openPage`.
@MainActor
final class PluginWebPage: NSObject, Identifiable, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    let id: String
    let url: URL
    let fetchHosts: [String]
    let webView: WKWebView
    weak var runtime: PluginRuntime?
    var title: String = ""
    private(set) var lost = false
    private var loadContinuation: CheckedContinuation<Void, Never>?
    private let session: URLSession

    init(url: URL, userAgent: String?, fetchHosts: [String], runtime: PluginRuntime) {
        id = UUID().uuidString
        self.url = url
        self.fetchHosts = fetchHosts.map { $0.lowercased() }
        self.runtime = runtime
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        if let userAgent { webView.customUserAgent = userAgent }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.httpCookieAcceptPolicy = .never
        session = URLSession(configuration: sessionConfig, delegate: NoRedirectDelegate(), delegateQueue: nil)
        super.init()
        webView.navigationDelegate = self
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "codaFetch")
    }

    func load() async {
        lost = false
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            loadContinuation?.resume()
            loadContinuation = cont
            webView.load(URLRequest(url: url))
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                self?.loadContinuation?.resume()
                self?.loadContinuation = nil
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        lost = true
    }

    /// The main frame stays on the page's own origin.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame ?? false, let target = navigationAction.request.url,
           target.scheme?.hasPrefix("http") == true, target.host?.lowercased() != url.host?.lowercased() {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private func checkAlive() throws {
        if lost { throw PluginError("page-lost", "网页进程已被系统结束，请重新载入") }
    }

    func evaluate(_ script: String, args: JSONValue) async throws -> JSONValue {
        try checkAlive()
        let arguments = (args.objectValue ?? [:]).mapValues(\.foundationValue)
        do {
            let result = try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
            return JSONValue(any: result)
        } catch {
            if lost { throw PluginError("page-lost", "网页进程已被系统结束") }
            let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            throw PluginError("page-script", message)
        }
    }

    func runScript(_ source: String) async throws {
        try checkAlive()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            webView.evaluateJavaScript(source + "\n;0;", in: nil, in: .page) { result in
                switch result {
                case .success: cont.resume()
                case .failure(let error):
                    let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                    cont.resume(throwing: PluginError("page-script", message))
                }
            }
        }
    }

    func cookies() async -> JSONValue {
        let all = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        return .array(all.map { StoredCookie($0).json })
    }

    func close() {
        webView.stopLoading()
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.removeFromSuperview()
    }

    func dispatchDismiss() {
        webView.evaluateJavaScript("window.dispatchEvent(new Event('coda:dismiss'));0;", completionHandler: nil)
    }

    // MARK: codaFetch bridge

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let request = JSONValue(any: message.body)
        Task { @MainActor in
            do {
                let reply = try await self.bridgeFetch(request)
                replyHandler(reply.foundationValue, nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    private func bridgeFetch(_ request: JSONValue) async throws -> JSONValue {
        guard let text = request["url"]?.stringValue, let target = URL(string: text) else {
            throw PluginError("invalid-argument", "无效的网址")
        }
        let allowed = fetchHosts + [url.host?.lowercased() ?? ""]
        guard HostPattern.allows(target.host, patterns: allowed) else {
            throw PluginError("permission-denied", "fetchHosts 没有列出 \(target.host ?? "")")
        }
        var urlRequest = URLRequest(url: target)
        urlRequest.httpMethod = request["method"]?.stringValue ?? "GET"
        for (k, v) in request["headers"]?.objectValue ?? [:] {
            if let value = v.stringValue { urlRequest.setValue(value, forHTTPHeaderField: k) }
        }
        if let ua = request["userAgent"]?.nonEmptyString, urlRequest.value(forHTTPHeaderField: "User-Agent") == nil {
            urlRequest.setValue(ua, forHTTPHeaderField: "User-Agent")
        }
        if let body = request["body"]?.stringValue { urlRequest.httpBody = Data(body.utf8) }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let cookies = await store.allCookies().map(StoredCookie.init).filter { $0.matches(target) && !$0.isExpired }
        if !cookies.isEmpty {
            urlRequest.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw PluginError("network", "无效的响应") }
        var headers: [String: JSONValue] = [:]
        var plain: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let key = k as? String {
                headers[key.lowercased()] = .string("\(v)")
                plain[key] = "\(v)"
            }
        }
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: plain, for: http.url ?? target) {
            await store.setCookie(cookie)
        }
        return .object([
            "status": .number(Double(http.statusCode)),
            "headers": .object(headers),
            "body": .string(String(decoding: data, as: UTF8.self)),
            "url": .string((http.url ?? target).absoluteString),
        ])
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

struct FilePickRequest: Identifiable {
    let id = UUID()
    let types: [UTType]
    let title: String
}

/// Everything plugins show on screen: web sessions, background pages, file
/// pickers and toasts. Views opt in with `.pluginUIPresenter(level:)`; the
/// highest registered level presents, so sheets appear above login sheets.
@MainActor
@Observable
final class PluginUI {
    static let shared = PluginUI()

    var webSession: WebSessionState?
    var shownPage: PluginWebPage?
    var filePick: FilePickRequest?
    var toastMessage: String?

    private(set) var presenterLevels: [Int] = []
    @ObservationIgnored private var pages: [String: PluginWebPage] = [:]
    @ObservationIgnored private var fileContinuation: CheckedContinuation<URL?, Error>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    var topPresenter: Int { presenterLevels.max() ?? 0 }

    func registerPresenter(_ level: Int) { presenterLevels.append(level) }
    func unregisterPresenter(_ level: Int) {
        if let i = presenterLevels.lastIndex(of: level) { presenterLevels.remove(at: i) }
    }

    // MARK: Operations from scripts

    func perform(_ operation: String, options: JSONValue, runtime: PluginRuntime) async throws -> JSONValue {
        switch operation {
        case "openWebSession":
            if let existing = webSession { existing.cancel() }
            let state = WebSessionState(options: options)
            webSession = state
            return try await state.start(options: options)
        case "openPage":
            guard let text = options["url"]?.stringValue, let url = URL(string: text) else {
                throw PluginError("invalid-argument", "openPage 需要 url")
            }
            guard HostPattern.allows(url.host, patterns: runtime.manifest.hosts) else {
                throw PluginError("permission-denied", "plugin.json 的 hosts 没有列出 \(url.host ?? text)")
            }
            let fetchHosts = options["fetchHosts"]?.arrayValue?.compactMap(\.stringValue) ?? []
            for host in fetchHosts where !HostPattern.allows(host, patterns: runtime.manifest.hosts) {
                throw PluginError("permission-denied", "fetchHosts 中的 \(host) 不在 hosts 里")
            }
            let page = PluginWebPage(url: url, userAgent: options["userAgent"]?.nonEmptyString, fetchHosts: fetchHosts, runtime: runtime)
            pages[page.id] = page
            HiddenWebHost.attach(page.webView)
            await page.load()
            return .string(page.id)
        case "openExternal":
            guard let text = options["url"]?.stringValue, let url = URL(string: text) else { return .null }
            #if canImport(UIKit)
            _ = await UIApplication.shared.open(url)
            #elseif canImport(AppKit)
            _ = NSWorkspace.shared.open(url)
            #endif
            return .null
        default:
            throw PluginError("unsupported", "不支持的界面操作 \(operation)")
        }
    }

    func pageOperation(_ id: String, _ operation: String, options: JSONValue, runtime: PluginRuntime) async throws -> JSONValue {
        guard let page = pages[id] else { throw PluginError("cancelled", "网页已关闭") }
        switch operation {
        case "load":
            await page.load()
            return .null
        case "evaluate":
            return try await page.evaluate(options["script"]?.stringValue ?? "", args: options["args"] ?? .object([:]))
        case "runScript":
            let source = try runtime.packageFile(options["path"]?.stringValue ?? "")
            try await page.runScript(source)
            return .null
        case "cookies":
            return await page.cookies()
        case "show":
            page.title = options["title"]?.nonEmptyString ?? runtime.manifest.displayName
            shownPage = page
            return .null
        case "hide":
            if shownPage === page { shownPage = nil }
            HiddenWebHost.attach(page.webView)
            return .null
        case "close":
            if shownPage === page { shownPage = nil }
            page.close()
            pages[id] = nil
            return .null
        default:
            throw PluginError("unsupported", "不支持的网页操作 \(operation)")
        }
    }

    func endWebSession(_ state: WebSessionState) {
        if webSession === state { webSession = nil }
    }

    /// The user closed a shown page.
    func dismissShownPage() {
        guard let page = shownPage else { return }
        shownPage = nil
        HiddenWebHost.attach(page.webView)
        page.dispatchDismiss()
    }

    /// Closes everything a plugin left open (on stop / uninstall).
    func closeAll(for runtime: PluginRuntime) {
        for (id, page) in pages where page.runtime === runtime || page.runtime == nil {
            if shownPage === page { shownPage = nil }
            page.close()
            pages[id] = nil
        }
    }

    // MARK: Files

    func pickFile(types: [String], pluginName: String) async throws -> URL? {
        if let pending = fileContinuation { pending.resume(returning: nil) }
        let utTypes = types.compactMap { UTType(filenameExtension: $0.trimmingCharacters(in: CharacterSet(charactersIn: "."))) }
        return try await withCheckedThrowingContinuation { cont in
            fileContinuation = cont
            filePick = FilePickRequest(types: utTypes.isEmpty ? [.item] : utTypes, title: pluginName)
        }
    }

    func completeFilePick(_ result: Result<URL, Error>?) {
        filePick = nil
        guard let cont = fileContinuation else { return }
        fileContinuation = nil
        switch result {
        case .success(let url)?:
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = PluginPaths.picks.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                cont.resume(returning: dest)
            } catch {
                cont.resume(throwing: PluginError("file", "无法读取所选文件"))
            }
        case .failure(let error)?:
            cont.resume(throwing: PluginError("file", error.localizedDescription))
        case nil:
            cont.resume(returning: nil)
        }
    }

    // MARK: Toast

    func toast(_ message: String) {
        toastMessage = message
        AppLog.shared.add(.info, LogCategory.interface, "提示：\(message)")
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}

/// Keeps background pages in the view hierarchy (WebKit throttles detached
/// views on iOS) without showing them.
@MainActor
enum HiddenWebHost {
    static func attach(_ webView: WKWebView) {
        #if canImport(UIKit)
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first
        webView.removeFromSuperview()
        webView.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        if let window {
            window.insertSubview(webView, at: 0)
        }
        #else
        webView.removeFromSuperview()
        #endif
    }
}

// MARK: - SwiftUI presentation

#if canImport(UIKit)
struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        attach(to: container)
        return container
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        if webView.superview !== uiView { attach(to: uiView) }
    }
    private func attach(to container: UIView) {
        webView.removeFromSuperview()
        webView.alpha = 1
        webView.isUserInteractionEnabled = true
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}
#else
struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        if webView.superview !== nsView { attach(to: nsView) }
    }
    private func attach(to container: NSView) {
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }
}
#endif

@MainActor
struct WebSessionSheet: View {
    let state: WebSessionState

    var body: some View {
        NavigationStack {
            WebViewHost(webView: state.webView)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(state.title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { state.cancel() }
                    }
                    if let button = state.finishButton {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(button) { state.finishByButton() }
                        }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 640)
        #endif
    }
}

@MainActor
struct WebPageSheet: View {
    let page: PluginWebPage

    var body: some View {
        NavigationStack {
            WebViewHost(webView: page.webView)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(page.title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { PluginUI.shared.dismissShownPage() }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 640)
        #endif
    }
}

@MainActor
private struct PluginUIPresenter: ViewModifier {
    let level: Int
    @State private var ui = PluginUI.shared

    private var isTop: Bool { ui.topPresenter == level }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { isTop ? ui.webSession : nil },
                set: { if $0 == nil, let s = ui.webSession { s.cancel() } }
            )) { state in
                WebSessionSheet(state: state)
            }
            .background {
                Color.clear
                    .sheet(item: Binding(
                        get: { isTop ? ui.shownPage : nil },
                        set: { if $0 == nil, ui.shownPage != nil { ui.dismissShownPage() } }
                    )) { page in
                        WebPageSheet(page: page)
                    }
            }
            .fileImporter(
                isPresented: Binding(
                    get: { isTop && ui.filePick != nil },
                    set: { if !$0, ui.filePick != nil { ui.completeFilePick(nil) } }
                ),
                allowedContentTypes: ui.filePick?.types ?? [.item]
            ) { result in
                ui.completeFilePick(result)
            }
            .onAppear { ui.registerPresenter(level) }
            .onDisappear { ui.unregisterPresenter(level) }
    }
}

@MainActor
struct PluginToastOverlay: View {
    @State private var ui = PluginUI.shared

    var body: some View {
        VStack {
            if let message = ui.toastMessage {
                Text(message)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 6, y: 2)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .animation(.easeInOut(duration: 0.25), value: ui.toastMessage)
        .allowsHitTesting(false)
    }
}

extension View {
    /// Lets plugin sheets (web sign-in, verification pages, file pickers) present from this view.
    func pluginUIPresenter(level: Int) -> some View {
        modifier(PluginUIPresenter(level: level))
    }
}
