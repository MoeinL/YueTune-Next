import Foundation
import JavaScriptCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Runs one LX Music custom source script in its own JavaScriptCore VM.
/// Every touch of the context happens on `queue`.
final class LXRuntime: @unchecked Sendable {
    struct LXError: Error, LocalizedError, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct UpdateAlert: Sendable, Equatable {
        var log: String
        var updateURL: String?
    }

    let script: String
    let info: LXScriptInfo
    let queue: DispatchQueue

    /// (level, message) from `console.*` and runtime errors. Any thread.
    var onLog: (@Sendable (LogEntry.Level, String) -> Void)?
    /// `lx.send(EVENT_NAMES.updateAlert, …)` (at most once per run). Any thread.
    var onUpdateAlert: (@Sendable (UpdateAlert) -> Void)?

    private var vm: JSVirtualMachine?
    private var context: JSContext?
    private var lastException: String?
    private var initContinuation: CheckedContinuation<[LXSourceKey: LXSourceCapability], Error>?
    private var initGate: LXOnce?
    private var calls: [Int: (Bool, String) -> Void] = [:]
    private var callSeq = 0
    private var tasks: [Int: URLSessionDataTask] = [:]
    private var timers: [Int: DispatchSourceTimer] = [:]
    private var updateAlertSent = false

    private let lock = NSLock()
    private var sourcesStore: [LXSourceKey: LXSourceCapability] = [:]
    private var running = false

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    init(script: String, info: LXScriptInfo? = nil, label: String = "lx") {
        self.script = script
        self.info = info ?? LXScriptInfo.parse(script)
        queue = DispatchQueue(label: "lx.\(label)", qos: .userInitiated)
    }

    var sources: [LXSourceKey: LXSourceCapability] {
        lock.lock(); defer { lock.unlock() }
        return sourcesStore
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func log(_ level: LogEntry.Level, _ message: String) { onLog?(level, message) }

    // MARK: Lifecycle

    /// Runs the script and waits for its `inited` event.
    @discardableResult
    func start(timeout: TimeInterval = 15) async throws -> [LXSourceKey: LXSourceCapability] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[LXSourceKey: LXSourceCapability], Error>) in
            let gate = LXOnce()
            queue.async { [self] in
                initContinuation = cont
                initGate = gate
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.queue.async {
                        guard let self, gate.claim() else { return }
                        self.initContinuation = nil
                        cont.resume(throwing: LXError("脚本在 \(Int(timeout)) 秒内没有完成初始化（没有发送 inited 事件）"))
                    }
                }
                do {
                    try setUp()
                } catch {
                    if gate.claim() {
                        initContinuation = nil
                        cont.resume(throwing: error)
                    }
                }
            }
        }
    }

    func stop() {
        lock.lock(); running = false; sourcesStore = [:]; lock.unlock()
        queue.async { [self] in
            for (_, t) in tasks { t.cancel() }
            tasks = [:]
            for (_, t) in timers { t.cancel() }
            timers = [:]
            for (_, call) in calls { call(false, "自定义源已停止") }
            calls = [:]
            context = nil
            vm = nil
        }
    }

    private func setUp() throws {
        guard let vm = JSVirtualMachine(), let ctx = JSContext(virtualMachine: vm) else {
            throw LXError("无法创建 JavaScript 环境")
        }
        ctx.name = "YueTune LX · \(info.name)"
        ctx.exceptionHandler = { [weak self] _, exception in
            let text = exception?.toString() ?? "未知错误"
            let line = exception?.forProperty("line")?.toString() ?? ""
            self?.lastException = line.isEmpty || line == "undefined" ? text : "\(text)（第 \(line) 行）"
        }
        self.vm = vm
        self.context = ctx
        let native = JSValue(newObjectIn: ctx)!
        installNative(native)
        ctx.setObject(native, forKeyedSubscript: "__lxNative" as NSString)

        lastException = nil
        ctx.evaluateScript(LXPrelude.source, withSourceURL: URL(string: "yuetune://lx-prelude.js"))
        if let e = lastException { throw LXError("运行环境初始化失败：\(e)") }
        ctx.evaluateScript("delete globalThis.__lxNative;")
        // The prelude captured __lxNative in a closure; scripts don't see it.

        ctx.evaluateScript(script, withSourceURL: URL(string: "yuetune://custom-source.js"))
        if let e = lastException, initGate?.isClaimed == false {
            throw LXError("脚本错误：\(e)")
        }
    }

    // MARK: Native bridge

    private func installNative(_ native: JSValue) {
        let infoJSON: String = {
            var dict = info.foundationValue
            dict["rawScript"] = script
            let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }()
        let scriptInfo: @convention(block) () -> String = { infoJSON }
        native.setObject(scriptInfo, forKeyedSubscript: "scriptInfo" as NSString)

        let logBlock: @convention(block) (String, String) -> Void = { [weak self] level, message in
            self?.log(LogEntry.Level(rawValue: level) ?? .info, String(message.prefix(2000)))
        }
        native.setObject(logBlock, forKeyedSubscript: "log" as NSString)

        let send: @convention(block) (String, String) -> String = { [weak self] name, payload in
            self?.handleSend(name, payload) ?? ""
        }
        native.setObject(send, forKeyedSubscript: "send" as NSString)

        let done: @convention(block) (Int, Bool, String) -> Void = { [weak self] id, ok, payload in
            guard let self, let call = self.calls.removeValue(forKey: id) else { return }
            call(ok, payload)
        }
        native.setObject(done, forKeyedSubscript: "done" as NSString)

        let request: @convention(block) (Int, String, String) -> Void = { [weak self] id, url, options in
            self?.performRequest(id: id, url: url, optionsJSON: options)
        }
        native.setObject(request, forKeyedSubscript: "request" as NSString)

        let cancel: @convention(block) (Int) -> Void = { [weak self] id in
            self?.tasks.removeValue(forKey: id)?.cancel()
        }
        native.setObject(cancel, forKeyedSubscript: "cancel" as NSString)

        let setTimer: @convention(block) (Int, Double, Bool) -> Void = { [weak self] id, ms, repeats in
            self?.schedule(timer: id, ms: ms, repeats: repeats)
        }
        native.setObject(setTimer, forKeyedSubscript: "setTimer" as NSString)

        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)?.cancel()
        }
        native.setObject(clearTimer, forKeyedSubscript: "clearTimer" as NSString)

        let md5: @convention(block) (String) -> String = { b64 in
            let bytes = [UInt8](Data(base64Encoded: b64) ?? Data())
            return (try? Hex.encode(HostCrypto.hash("md5", bytes))) ?? ""
        }
        native.setObject(md5, forKeyedSubscript: "md5" as NSString)

        let aes: @convention(block) (String, String, String, String) -> String = { [weak self] dataB64, mode, keyB64, ivB64 in
            let data = [UInt8](Data(base64Encoded: dataB64) ?? Data())
            let key = [UInt8](Data(base64Encoded: keyB64) ?? Data())
            let iv = [UInt8](Data(base64Encoded: ivB64) ?? Data())
            let m = mode.lowercased()
            let cipherMode = m.contains("ecb") ? "ecb" : m.contains("ctr") ? "ctr" : "cbc"
            do {
                let out = try HostCrypto.crypt(.aes, encrypt: true, data: data, key: key,
                                               options: .init(mode: cipherMode, iv: iv.isEmpty ? nil : iv, padding: true))
                return Data(out).base64EncodedString()
            } catch {
                self?.log(.error, "aesEncrypt 失败：\(error.localizedDescription)")
                return ""
            }
        }
        native.setObject(aes, forKeyedSubscript: "aes" as NSString)

        let rsa: @convention(block) (String, String) -> String = { [weak self] dataB64, key in
            let data = [UInt8](Data(base64Encoded: dataB64) ?? Data())
            do {
                return Data(try HostCrypto.rsaEncrypt(data, key: key, padding: "none")).base64EncodedString()
            } catch {
                self?.log(.error, "rsaEncrypt 失败：\(error.localizedDescription)")
                return ""
            }
        }
        native.setObject(rsa, forKeyedSubscript: "rsa" as NSString)

        let randomHex: @convention(block) (Int) -> String = { size in
            Hex.encode(HostCrypto.randomBytes(min(max(size, 0), 4096)))
        }
        native.setObject(randomHex, forKeyedSubscript: "randomHex" as NSString)

        let inflate: @convention(block) (String) -> Any = { b64 in
            guard let data = Data(base64Encoded: b64), let out = try? Deflate.inflate(data) else { return NSNull() }
            return out.base64EncodedString()
        }
        native.setObject(inflate, forKeyedSubscript: "inflate" as NSString)

        let deflate: @convention(block) (String) -> Any = { b64 in
            guard let data = Data(base64Encoded: b64) else { return NSNull() }
            return Deflate.deflate(data).base64EncodedString()
        }
        native.setObject(deflate, forKeyedSubscript: "deflate" as NSString)
    }

    private func handleSend(_ name: String, _ payload: String) -> String {
        let value = (try? JSONValue.parse(payload)) ?? .null
        switch name {
        case "inited":
            let sources = LXInitPayload.parse(value)
            guard let gate = initGate, gate.claim(), let cont = initContinuation else {
                return "inited 事件只能发送一次"
            }
            initContinuation = nil
            if sources.isEmpty {
                cont.resume(throwing: LXError("脚本没有提供任何可用的音源（inited.sources 为空）"))
                return ""
            }
            lock.lock(); sourcesStore = sources; running = true; lock.unlock()
            cont.resume(returning: sources)
            return ""
        case "updateAlert":
            guard !updateAlertSent else { return "updateAlert 每次运行只能发送一次" }
            updateAlertSent = true
            let text = String((value["log"]?.stringValue ?? "").prefix(1024))
            var url = value["updateUrl"]?.stringValue.map { String($0.prefix(1024)) }
            if let u = url, !(u.lowercased().hasPrefix("http://") || u.lowercased().hasPrefix("https://")) { url = nil }
            onUpdateAlert?(UpdateAlert(log: text, updateURL: url))
            return ""
        default:
            return "不支持的事件：\(name)"
        }
    }

    private func schedule(timer id: Int, ms: Double, repeats: Bool) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.milliseconds(Int(max(0, ms)))
        if repeats {
            t.schedule(deadline: .now() + interval, repeating: interval)
        } else {
            t.schedule(deadline: .now() + interval)
        }
        t.setEventHandler { [weak self] in
            guard let self, let ctx = self.context else { return }
            if !repeats { self.timers.removeValue(forKey: id) }
            ctx.objectForKeyedSubscript("__lx_timer")?.call(withArguments: [id])
        }
        timers[id] = t
        t.resume()
    }

    private func performRequest(id: Int, url: String, optionsJSON: String) {
        let options = (try? JSONValue.parse(optionsJSON)) ?? .object([:])
        let request: URLRequest
        do {
            request = try LXRequestBuilder.make(url: url, options: options)
        } catch {
            respond(id: id, error: error.localizedDescription, response: nil, raw: nil)
            return
        }
        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            self.queue.async {
                guard self.tasks.removeValue(forKey: id) != nil else { return } // cancelled
                if let error {
                    self.respond(id: id, error: error.localizedDescription, response: nil, raw: nil)
                    return
                }
                let http = response as? HTTPURLResponse
                var headers: [String: JSONValue] = [:]
                for (k, v) in http?.allHeaderFields ?? [:] {
                    headers[String(describing: k).lowercased()] = .string(String(describing: v))
                }
                let body = data ?? Data()
                let status = http?.statusCode ?? 200
                let json: JSONValue = [
                    "statusCode": .number(Double(status)),
                    "statusMessage": .string(HTTPURLResponse.localizedString(forStatusCode: status)),
                    "headers": .object(headers),
                    "body": LXResponse.body(body),
                ]
                self.respond(id: id, error: nil, response: json, raw: body)
            }
        }
        tasks[id] = task
        task.resume()
    }

    private func respond(id: Int, error: String?, response: JSONValue?, raw: Data?) {
        guard let ctx = context else { return }
        ctx.objectForKeyedSubscript("__lx_response")?.call(withArguments: [
            id, error.map { $0 as Any } ?? NSNull(), response.map { $0.jsonString as Any } ?? NSNull(),
            raw?.base64EncodedString() ?? "",
        ])
    }

    // MARK: Requests from the app

    /// Sends a `request` event (`{ source, action, info }`) and awaits the handler's promise.
    func dispatch(source: LXSourceKey, action: String, info: JSONValue, timeout: TimeInterval = 15) async throws -> JSONValue {
        guard isRunning else { throw LXError("自定义源“\(info["musicInfo"]?["name"]?.stringValue ?? self.info.name)”没有运行") }
        let payload: JSONValue = ["source": .string(source.rawValue), "action": .string(action), "info": info]
        let text = payload.jsonString
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValue, Error>) in
            let gate = LXOnce()
            queue.async { [self] in
                guard let ctx = context else {
                    if gate.claim() { cont.resume(throwing: LXError("自定义源没有运行")) }
                    return
                }
                callSeq += 1
                let id = callSeq
                calls[id] = { ok, payload in
                    guard gate.claim() else { return }
                    if ok {
                        cont.resume(returning: (try? JSONValue.parse(payload)) ?? .string(payload))
                    } else {
                        cont.resume(throwing: LXError(payload))
                    }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.queue.async { _ = self?.calls.removeValue(forKey: id) }
                    if gate.claim() { cont.resume(throwing: LXError("自定义源响应超时（\(Int(timeout)) 秒）")) }
                }
                lastException = nil
                ctx.objectForKeyedSubscript("__lx_dispatch")?.call(withArguments: [id, text])
                if let e = lastException, let call = calls.removeValue(forKey: id) {
                    call(false, "脚本错误：\(e)")
                }
            }
        }
    }

    /// `musicUrl` for a song of `source` at LX quality `type`.
    func musicURL(source: LXSourceKey, type: String?, musicInfo: JSONValue, timeout: TimeInterval = 15) async throws -> URL {
        let info: JSONValue = ["type": type.map { .string($0) } ?? .null, "musicInfo": musicInfo]
        let value = try await dispatch(source: source, action: "musicUrl", info: info, timeout: timeout)
        guard let url = LXResponse.musicURL(value) else {
            throw LXError("自定义源没有返回有效的播放地址")
        }
        return url
    }
}

/// Resolves exactly once.
final class LXOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }

    var isClaimed: Bool {
        lock.lock(); defer { lock.unlock() }
        return done
    }
}
