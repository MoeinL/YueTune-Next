import Foundation
import JavaScriptCore
import AVFoundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// What a registered source exposes: capability ids with their function
/// members and constants, read from the script after `register` / `changed()`.
struct CapabilityDescriptor: Sendable, Hashable {
    var functions: Set<String>
    var constants: [String: JSONValue]
}

struct SourceDescriptor: Sendable, Hashable {
    var id: String
    var capabilities: [String: CapabilityDescriptor]
    var hasAvailability: Bool

    func has(_ capability: String) -> Bool { capabilities[capability] != nil }
    func has(_ capability: String, _ member: String) -> Bool { capabilities[capability]?.functions.contains(member) ?? false }
    func constant(_ capability: String, _ key: String) -> JSONValue? { capabilities[capability]?.constants[key] }

    static func parse(_ id: String, json: JSONValue) -> SourceDescriptor {
        var caps: [String: CapabilityDescriptor] = [:]
        for (cap, value) in json["caps"]?.objectValue ?? [:] {
            let fns = Set(value["functions"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            caps[cap] = CapabilityDescriptor(functions: fns, constants: value["constants"]?.objectValue ?? [:])
        }
        return SourceDescriptor(id: id, capabilities: caps, hasAvailability: json["hasAvailability"]?.boolValue ?? false)
    }
}

/// Resolves exactly once (timeouts race with script callbacks).
final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// One plugin's JavaScriptCore environment: its own VM, context and serial
/// queue. Every touch of the context happens on `queue`.
final class PluginRuntime: @unchecked Sendable {
    let manifest: PluginManifest
    let directory: URL
    let queue: DispatchQueue
    let network: PluginNetwork
    let storage: PluginStorage
    let secrets: PluginSecrets

    /// Called (on any thread) when a source registers or calls `changed()`.
    var onSourcesChanged: (@Sendable () -> Void)?

    private var vm: JSVirtualMachine?
    private var context: JSContext?
    private var lastException: String?
    private var localeTables: [(String, [String: String])] = []
    private var pickedFiles: [String: URL] = [:]
    private var registeredIDs: [String] = []

    private let lock = NSLock()
    private var descriptorStore: [String: SourceDescriptor] = [:]
    private var running = false
    private var generation = 0

    init(manifest: PluginManifest, directory: URL) {
        self.manifest = manifest
        self.directory = directory
        queue = DispatchQueue(label: "plugin.\(manifest.id)", qos: .userInitiated)
        network = PluginNetwork(pluginID: manifest.id, hosts: manifest.hosts)
        storage = PluginStorage(pluginID: manifest.id)
        secrets = PluginSecrets(pluginID: manifest.id, slots: manifest.secrets)
    }

    var descriptors: [String: SourceDescriptor] {
        lock.lock(); defer { lock.unlock() }
        return descriptorStore
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func log(_ level: LogEntry.Level, _ message: String) {
        AppLog.pluginLog(manifest.id, level, message)
    }

    // MARK: - Lifecycle

    /// Loads the entry script and runs `activate(coda)` (5 s limit).
    func start() async throws {
        let gen: Int = {
            lock.lock(); defer { lock.unlock() }
            generation += 1
            return generation
        }()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = OnceGate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                if gate.claim() { cont.resume(throwing: PluginError("timeout", "插件启动超过 5 秒")) }
            }
            queue.async { [self] in
                do {
                    try self.setUp()
                } catch {
                    if gate.claim() { cont.resume(throwing: error) }
                    return
                }
                guard let ctx = self.context else { return }
                let done: @convention(block) (JSValue, JSValue) -> Void = { [weak self] ok, payload in
                    guard let self else { return }
                    if ok.toBool() {
                        self.refreshDescriptors()
                        self.lock.lock()
                        if self.generation == gen { self.running = true }
                        self.lock.unlock()
                        let missing = self.manifest.sources.map(\.id).filter { !self.registeredIDs.contains($0) }
                        if !missing.isEmpty { self.log(.warn, "以下平台没有注册：\(missing.joined(separator: ", "))") }
                        if gate.claim() { cont.resume() }
                    } else {
                        let error = PluginError(json: (try? JSONValue.parse(payload.toString() ?? "")) ?? .null)
                        self.log(.error, "启动失败：\(error.localizedDescription)")
                        if gate.claim() { cont.resume(throwing: error) }
                    }
                }
                ctx.objectForKeyedSubscript("__coda_activate")?.call(withArguments: [JSValue(object: done, in: ctx) as Any])
            }
        }
    }

    func stop() {
        lock.lock()
        running = false
        generation += 1
        descriptorStore = [:]
        lock.unlock()
        queue.async { [self] in
            if let ctx = context {
                ctx.objectForKeyedSubscript("__coda_stop")?.call(withArguments: [])
            }
            context = nil
            vm = nil
            registeredIDs = []
            storage.flush()
        }
    }

    private func setUp() throws {
        let entry = directory.appendingPathComponent(manifest.main)
        guard let script = try? String(contentsOf: entry, encoding: .utf8) else {
            throw PluginError("script", "找不到入口脚本 \(manifest.main)")
        }
        loadLocales()
        guard let vm = JSVirtualMachine(), let ctx = JSContext(virtualMachine: vm) else {
            throw PluginError("script", "无法创建 JavaScript 环境")
        }
        ctx.name = "YueTune Plugin · \(manifest.id)"
        ctx.exceptionHandler = { [weak self] _, exception in
            let text = exception?.toString() ?? "未知错误"
            let line = exception?.forProperty("line")?.toString() ?? ""
            self?.lastException = line.isEmpty || line == "undefined" ? text : "\(text)（第 \(line) 行）"
        }
        self.vm = vm
        self.context = ctx
        registeredIDs = []

        let native = JSValue(newObjectIn: ctx)!
        installNative(native, ctx)
        ctx.setObject(native, forKeyedSubscript: "__native" as NSString)

        lastException = nil
        ctx.evaluateScript(PluginPrelude.source, withSourceURL: URL(string: "yuetune://prelude.js"))
        if let e = lastException { throw PluginError("script", "运行环境初始化失败：\(e)") }

        ctx.evaluateScript(script, withSourceURL: entry)
        if let e = lastException { throw PluginError("script", "脚本错误：\(e)") }
        ctx.evaluateScript(PluginPrelude.postlude)
    }

    private func loadLocales() {
        localeTables = []
        guard let folder = manifest.locales else { return }
        let dir = directory.appendingPathComponent(folder, isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        var tables: [String: [String: String]] = [:]
        for file in files where file.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)),
                  let json = try? JSONValue.parse(data) else { continue }
            var flat: [String: String] = [:]
            func walk(_ v: JSONValue, _ prefix: String) {
                if let o = v.objectValue {
                    for (k, child) in o { walk(child, prefix.isEmpty ? k : prefix + "." + k) }
                } else if let s = v.stringValue {
                    flat[prefix] = s
                }
            }
            walk(json, "")
            tables[String(file.dropLast(5))] = flat
        }
        // Order: most specific system language first, then broader, then en.
        var order: [String] = []
        for language in Locale.preferredLanguages + ["en"] {
            var parts = language.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
            while !parts.isEmpty {
                let key = parts.joined(separator: "-")
                if let match = tables.keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }), !order.contains(match) {
                    order.append(match)
                }
                parts.removeLast()
            }
            let base = language.split(separator: "-").first.map(String.init) ?? language
            for k in tables.keys.sorted() where k.hasPrefix(base + "-") && !order.contains(k) { order.append(k) }
        }
        localeTables = order.compactMap { k in tables[k].map { (k, $0) } }
    }

    private func refreshDescriptors() {
        guard let ctx = context else { return }
        var result: [String: SourceDescriptor] = [:]
        for id in registeredIDs {
            guard let text = ctx.objectForKeyedSubscript("__coda_describe")?.call(withArguments: [id])?.toString(),
                  text != "null", text != "undefined",
                  let json = try? JSONValue.parse(text) else { continue }
            result[id] = SourceDescriptor.parse(id, json: json)
        }
        lock.lock()
        descriptorStore = result
        lock.unlock()
        onSourcesChanged?()
    }

    // MARK: - Invoking capabilities

    /// Calls a capability member (or a source-level function when `capability`
    /// is nil) and bridges its promise. The call fails at `timeout`; a late
    /// result from the script is discarded.
    func invoke(source: String, capability: String?, member: String, args: [JSONValue], timeout: TimeInterval) async throws -> JSONValue {
        guard isRunning else { throw PluginError("unsupported", "插件“\(manifest.displayName)”没有运行") }
        let argsJSON = JSONValue.array(args).jsonString
        let started = Date()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValue, Error>) in
            let gate = OnceGate()
            let label = (capability.map { $0 + "." } ?? "") + member
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                if gate.claim() {
                    self?.log(.warn, "\(label) 超时（\(Int(timeout)) 秒）")
                    cont.resume(throwing: PluginError("timeout", "插件响应超时"))
                }
            }
            queue.async { [weak self] in
                guard let self, let ctx = self.context else {
                    if gate.claim() { cont.resume(throwing: PluginError("unsupported", "插件没有运行")) }
                    return
                }
                let done: @convention(block) (JSValue, JSValue) -> Void = { [weak self] ok, payload in
                    guard gate.claim() else { return }
                    let text = payload.toString() ?? "null"
                    if ok.toBool() {
                        cont.resume(returning: (try? JSONValue.parse(text)) ?? .null)
                    } else {
                        let error = PluginError(json: (try? JSONValue.parse(text)) ?? .null)
                        let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                        self?.log(error.code == "script" ? .error : .info, "\(label) 失败（\(elapsed)s）：[\(error.code)] \(error.localizedDescription)")
                        cont.resume(throwing: error)
                    }
                }
                let capArg: Any = capability ?? NSNull()
                self.lastException = nil
                ctx.objectForKeyedSubscript("__coda_invoke")?.call(withArguments: [source, capArg, member, argsJSON, JSValue(object: done, in: ctx) as Any])
                if let e = self.lastException, gate.claim() {
                    cont.resume(throwing: PluginError("script", e))
                }
            }
        }
    }

    // MARK: - JS helpers

    private func undefined(_ ctx: JSContext) -> JSValue { JSValue(undefinedIn: ctx) }

    /// Throws `error` into the calling script.
    private func raise(_ ctx: JSContext, _ error: Error) -> JSValue {
        let pe = error as? PluginError ?? PluginError("crypto", error.localizedDescription)
        if let mk = ctx.objectForKeyedSubscript("__coda_mkErr"), let err = mk.call(withArguments: [pe.code, pe.message]) {
            ctx.exception = err
        } else {
            ctx.exception = JSValue(newErrorFromMessage: pe.localizedDescription, in: ctx)
        }
        return undefined(ctx)
    }

    private func errorValue(_ ctx: JSContext, _ error: Error) -> JSValue {
        let pe = error as? PluginError ?? PluginError("script", error.localizedDescription)
        return JSValue(object: pe.json.foundationValue, in: ctx)
    }

    private func jsValue(_ json: JSONValue, _ ctx: JSContext) -> JSValue {
        switch json {
        case .null: return JSValue(nullIn: ctx)
        case .bool(let b): return JSValue(bool: b, in: ctx)
        case .number(let n): return JSValue(double: n, in: ctx)
        case .string(let s): return JSValue(object: s, in: ctx)
        default: return JSValue(object: json.foundationValue, in: ctx)
        }
    }

    private func makeBytes(_ bytes: [UInt8], _ ctx: JSContext) -> JSValue {
        let ref = ctx.jsGlobalContextRef
        var exception: JSValueRef?
        guard let obj = JSObjectMakeTypedArray(ref, kJSTypedArrayTypeUint8Array, bytes.count, &exception) else {
            return undefined(ctx)
        }
        if !bytes.isEmpty, let ptr = JSObjectGetTypedArrayBytesPtr(ref, obj, &exception) {
            let offset = JSObjectGetTypedArrayByteOffset(ref, obj, &exception)
            bytes.withUnsafeBytes { src in
                (ptr + offset).copyMemory(from: src.baseAddress!, byteCount: bytes.count)
            }
        }
        return JSValue(jsValueRef: obj, in: ctx)
    }

    private func makeBytes(_ data: Data, _ ctx: JSContext) -> JSValue { makeBytes([UInt8](data), ctx) }

    /// `BytesLike`: Uint8Array (any typed array / DataView), ArrayBuffer,
    /// string (UTF-8), number[], `{ base64 }` or `{ hex }`.
    private func bytes(_ value: JSValue?, _ ctx: JSContext) throws -> [UInt8] {
        guard let value, !value.isUndefined, !value.isNull else { return [] }
        if value.isString { return Array((value.toString() ?? "").utf8) }
        let ref = ctx.jsGlobalContextRef
        var exception: JSValueRef?
        let type = JSValueGetTypedArrayType(ref, value.jsValueRef, &exception)
        if type == kJSTypedArrayTypeArrayBuffer {
            guard let obj = JSValueToObject(ref, value.jsValueRef, &exception) else { return [] }
            let length = JSObjectGetArrayBufferByteLength(ref, obj, &exception)
            guard length > 0, let ptr = JSObjectGetArrayBufferBytesPtr(ref, obj, &exception) else { return [] }
            return Array(UnsafeRawBufferPointer(start: ptr, count: length))
        }
        if type != kJSTypedArrayTypeNone {
            guard let obj = JSValueToObject(ref, value.jsValueRef, &exception) else { return [] }
            let length = JSObjectGetTypedArrayByteLength(ref, obj, &exception)
            let offset = JSObjectGetTypedArrayByteOffset(ref, obj, &exception)
            guard length > 0, let ptr = JSObjectGetTypedArrayBytesPtr(ref, obj, &exception) else { return [] }
            return Array(UnsafeRawBufferPointer(start: ptr + offset, count: length))
        }
        if value.isArray {
            let count = Int(value.forProperty("length")?.toInt32() ?? 0)
            return (0..<count).map { UInt8(truncatingIfNeeded: Int(value.atIndex($0)?.toInt32() ?? 0)) }
        }
        if value.isObject {
            if let b64 = value.forProperty("base64"), b64.isString {
                guard let decoded = Base64.decode(b64.toString() ?? "") else { throw PluginError("invalid-argument", "base64 无效") }
                return decoded
            }
            if let hex = value.forProperty("hex"), hex.isString {
                guard let decoded = Hex.decode(hex.toString() ?? "") else { throw PluginError("invalid-argument", "hex 无效") }
                return decoded
            }
            // DataView
            if let buffer = value.forProperty("buffer"), !buffer.isUndefined,
               let byteOffset = value.forProperty("byteOffset")?.toInt32(), let byteLength = value.forProperty("byteLength")?.toInt32() {
                let all = try bytes(buffer, ctx)
                let start = Int(byteOffset), end = min(all.count, start + Int(byteLength))
                return start < end ? Array(all[start..<end]) : []
            }
        }
        if value.isNumber { return [UInt8(truncatingIfNeeded: Int(value.toInt32()))] }
        throw PluginError("invalid-argument", "无法识别的字节数据")
    }

    private func optionalString(_ value: JSValue?) -> String? {
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }

    private func output(_ bytes: [UInt8], _ encoding: String?, _ ctx: JSContext) -> JSValue {
        switch (encoding ?? "bytes").lowercased() {
        case "hex": return JSValue(object: Hex.encode(bytes), in: ctx)
        case "base64": return JSValue(object: Base64.encode(bytes), in: ctx)
        case "utf8", "utf-8", "text": return JSValue(object: String(decoding: bytes, as: UTF8.self), in: ctx)
        default: return makeBytes(bytes, ctx)
        }
    }

    static func decodeText(_ bytes: [UInt8], label: String, fatal: Bool) throws -> String {
        let l = label.lowercased().trimmingCharacters(in: .whitespaces)
        var data = Data(bytes)
        switch l {
        case "", "utf-8", "utf8", "unicode-1-1-utf-8":
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
            if let s = String(data: data, encoding: .utf8) { return s }
            if fatal { throw PluginError("invalid-argument", "不是合法的 UTF-8") }
            return String(decoding: data, as: UTF8.self)
        case "utf-16le", "utf-16":
            return String(data: data, encoding: .utf16LittleEndian) ?? ""
        case "utf-16be":
            return String(data: data, encoding: .utf16BigEndian) ?? ""
        case "latin1", "iso-8859-1", "ascii", "us-ascii":
            return String(data: data, encoding: .isoLatin1) ?? ""
        default:
            let name = ["gbk": "GB18030", "gb2312": "GB18030", "gb18030": "GB18030", "x-gbk": "GB18030"][l] ?? l
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: data, encoding: encoding) { return s }
            }
            if fatal { throw PluginError("invalid-argument", "无法按 \(label) 解码") }
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - Native bridge

    private func set(_ object: JSValue, _ name: String, _ block: Any) {
        object.setObject(block, forKeyedSubscript: name as NSString)
    }

    // swiftlint:disable:next function_body_length
    private func installNative(_ n: JSValue, _ ctx: JSContext) {
        let info: JSONValue = [
            "hostVersion": .string(CodaCompat.hostVersion),
            "platform": .string(Self.platform),
            "osVersion": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "appVersion": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"),
            "language": .string(Locale.preferredLanguages.first ?? "zh-Hans"),
            "deviceId": .string(storage.deviceID()),
        ]
        var manifestForScript = manifest.raw.objectValue ?? [:]
        manifestForScript["permissions"] = .array(manifest.permissions.map { .string($0) })
        manifestForScript["sources"] = .array(manifest.sources.map { s in
            .object(["id": .string(s.id), "requires": .array(s.requires.map { .string($0) })])
        })
        n.setObject(JSONValue.object(manifestForScript).jsonString, forKeyedSubscript: "manifestJSON" as NSString)
        n.setObject(info.jsonString, forKeyedSubscript: "infoJSON" as NSString)

        // Logs and timers
        let logBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] level, text in
            let l = LogEntry.Level(rawValue: level.toString() ?? "info") ?? .info
            self?.log(l, text.toString() ?? "")
        }
        set(n, "log", logBlock)

        let timer: @convention(block) (JSValue, JSValue) -> Void = { [weak self] id, ms in
            guard let self else { return }
            let timerID = id.toInt32()
            let delay = max(0, ms.toDouble()) / 1000
            let gen = self.currentGeneration
            self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.currentGeneration == gen, let ctx = self.context else { return }
                ctx.objectForKeyedSubscript("__coda_fire")?.call(withArguments: [timerID])
            }
        }
        set(n, "timer", timer)

        // Text and bytes
        let utf8Encode: @convention(block) (JSValue) -> JSValue = { [unowned self] text in
            self.makeBytes(Array((text.toString() ?? "").utf8), JSContext.current())
        }
        set(n, "utf8Encode", utf8Encode)

        let decodeText: @convention(block) (JSValue, JSValue, JSValue) -> JSValue = { [unowned self] data, label, fatal in
            let ctx = JSContext.current()!
            do {
                let b = try self.bytes(data, ctx)
                return JSValue(object: try Self.decodeText(b, label: label.toString() ?? "utf-8", fatal: fatal.toBool()), in: ctx)
            } catch { return self.raise(ctx, error) }
        }
        set(n, "decodeText", decodeText)

        let toBytes: @convention(block) (JSValue) -> JSValue = { [unowned self] value in
            let ctx = JSContext.current()!
            do { return self.makeBytes(try self.bytes(value, ctx), ctx) } catch { return self.raise(ctx, error) }
        }
        set(n, "toBytes", toBytes)

        let base64Encode: @convention(block) (JSValue, JSValue) -> JSValue = { [unowned self] data, url in
            let ctx = JSContext.current()!
            do { return JSValue(object: Base64.encode(try self.bytes(data, ctx), url: url.toBool()), in: ctx) } catch { return self.raise(ctx, error) }
        }
        set(n, "base64Encode", base64Encode)

        let base64Decode: @convention(block) (JSValue) -> JSValue = { [unowned self] text in
            let ctx = JSContext.current()!
            guard let decoded = Base64.decode(text.toString() ?? "") else {
                return self.raise(ctx, PluginError("invalid-argument", "base64 文本无效"))
            }
            return self.makeBytes(decoded, ctx)
        }
        set(n, "base64Decode", base64Decode)

        let hexEncode: @convention(block) (JSValue) -> JSValue = { [unowned self] data in
            let ctx = JSContext.current()!
            do { return JSValue(object: Hex.encode(try self.bytes(data, ctx)), in: ctx) } catch { return self.raise(ctx, error) }
        }
        set(n, "hexEncode", hexEncode)

        let hexDecode: @convention(block) (JSValue) -> JSValue = { [unowned self] text in
            let ctx = JSContext.current()!
            var s = (text.toString() ?? "").filter { !$0.isWhitespace }
            if s.hasPrefix("0x") { s.removeFirst(2) }
            if s.count % 2 == 1 { s = "0" + s }
            guard let decoded = Hex.decode(s) else { return self.raise(ctx, PluginError("invalid-argument", "hex 文本无效")) }
            return self.makeBytes(decoded, ctx)
        }
        set(n, "hexDecode", hexDecode)

        let latin1Encode: @convention(block) (JSValue) -> JSValue = { [unowned self] text in
            let ctx = JSContext.current()!
            let scalars = (text.toString() ?? "").utf16.map { UInt8(truncatingIfNeeded: $0) }
            return self.makeBytes(scalars, ctx)
        }
        set(n, "latin1Encode", latin1Encode)

        let latin1Decode: @convention(block) (JSValue) -> JSValue = { [unowned self] data in
            let ctx = JSContext.current()!
            do {
                let b = try self.bytes(data, ctx)
                var s = String.UnicodeScalarView()
                s.append(contentsOf: b.map { Unicode.Scalar($0) })
                return JSValue(object: String(s), in: ctx)
            } catch { return self.raise(ctx, error) }
        }
        set(n, "latin1Decode", latin1Decode)

        let zlib: @convention(block) (JSValue, JSValue, JSValue) -> JSValue = { [unowned self] op, data, format in
            let ctx = JSContext.current()!
            do {
                let input = Data(try self.bytes(data, ctx))
                let fmt = Deflate.Format(rawValue: format.toString() ?? "auto") ?? .auto
                if op.toString() == "deflate" {
                    return self.makeBytes(Deflate.deflate(input, format: fmt == .auto ? .zlib : fmt), ctx)
                }
                return self.makeBytes(try Deflate.inflate(input, format: fmt), ctx)
            } catch { return self.raise(ctx, PluginError("crypto", error.localizedDescription)) }
        }
        set(n, "zlib", zlib)

        let concat: @convention(block) (JSValue) -> JSValue = { [unowned self] parts in
            let ctx = JSContext.current()!
            do {
                var out = [UInt8]()
                let count = Int(parts.forProperty("length")?.toInt32() ?? 0)
                for i in 0..<count { out += try self.bytes(parts.atIndex(i), ctx) }
                return self.makeBytes(out, ctx)
            } catch { return self.raise(ctx, error) }
        }
        set(n, "concat", concat)

        // Crypto
        let hash: @convention(block) (JSValue, JSValue, JSValue) -> JSValue = { [unowned self] alg, data, encoding in
            let ctx = JSContext.current()!
            do {
                let digest = try HostCrypto.hash(alg.toString() ?? "", try self.bytes(data, ctx))
                return self.output(digest, encoding.toString(), ctx)
            } catch { return self.raise(ctx, PluginError("crypto", error.localizedDescription)) }
        }
        set(n, "hash", hash)

        let hmac: @convention(block) (JSValue, JSValue, JSValue, JSValue) -> JSValue = { [unowned self] alg, key, data, encoding in
            let ctx = JSContext.current()!
            do {
                let mac = try HostCrypto.hmac(alg.toString() ?? "", key: try self.bytes(key, ctx), data: try self.bytes(data, ctx))
                return self.output(mac, encoding.toString(), ctx)
            } catch { return self.raise(ctx, PluginError("crypto", error.localizedDescription)) }
        }
        set(n, "hmac", hmac)

        let cipher: @convention(block) (JSValue, JSValue, JSValue, JSValue, JSValue) -> JSValue = { [unowned self] kind, encrypt, data, key, options in
            let ctx = JSContext.current()!
            do {
                var opts = HostCrypto.CipherOptions()
                opts.mode = self.optionalString(options.forProperty("mode")) ?? "cbc"
                if let iv = options.forProperty("iv"), !iv.isUndefined, !iv.isNull { opts.iv = try self.bytes(iv, ctx) }
                if let aad = options.forProperty("aad"), !aad.isUndefined, !aad.isNull { opts.aad = try self.bytes(aad, ctx) }
                if let tag = options.forProperty("tag"), !tag.isUndefined, !tag.isNull { opts.tag = try self.bytes(tag, ctx) }
                if let padding = options.forProperty("padding"), !padding.isUndefined, !padding.isNull {
                    opts.padding = padding.isString ? (padding.toString() != "none") : padding.toBool()
                }
                let which: HostCrypto.Cipher
                switch kind.toString() ?? "aes" {
                case "des": which = .des
                case "3des": which = .tripleDes
                default: which = .aes
                }
                let result = try HostCrypto.crypt(which, encrypt: encrypt.toBool(), data: try self.bytes(data, ctx),
                                                  key: try self.bytes(key, ctx), options: opts)
                return self.output(result, self.optionalString(options.forProperty("output")), ctx)
            } catch { return self.raise(ctx, PluginError("crypto", error.localizedDescription)) }
        }
        set(n, "cipher", cipher)

        let rsa: @convention(block) (JSValue, JSValue, JSValue, JSValue) -> JSValue = { [unowned self] data, key, padding, outputEncoding in
            let ctx = JSContext.current()!
            do {
                let result = try HostCrypto.rsaEncrypt(try self.bytes(data, ctx), key: key.toString() ?? "", padding: padding.toString() ?? "pkcs1")
                return self.output(result, outputEncoding.toString(), ctx)
            } catch { return self.raise(ctx, PluginError("crypto", error.localizedDescription)) }
        }
        set(n, "rsa", rsa)

        let randomBytes: @convention(block) (JSValue) -> JSValue = { [unowned self] count in
            self.makeBytes(HostCrypto.randomBytes(Int(min(max(count.toInt32(), 0), 1 << 20))), JSContext.current())
        }
        set(n, "randomBytes", randomBytes)

        let uuid: @convention(block) () -> JSValue = {
            JSValue(object: UUID().uuidString.lowercased(), in: JSContext.current())
        }
        set(n, "uuid", uuid)

        let decryptLyrics: @convention(block) (JSValue, JSValue) -> JSValue = { [unowned self] scheme, payload in
            let ctx = JSContext.current()!
            do {
                let text: String
                switch scheme.toString() ?? "" {
                case "qrc": text = try LyricDecryption.decryptQRC(hex: payload.toString() ?? "")
                case "krc": text = try LyricDecryption.decryptKRC(base64: payload.toString() ?? "")
                default: throw PluginError("decrypt", "不支持的歌词加密方式")
                }
                return JSValue(object: text, in: ctx)
            } catch { return self.raise(ctx, PluginError("decrypt", error.localizedDescription)) }
        }
        set(n, "decryptLyrics", decryptLyrics)

        let lrcxFactors: @convention(block) (JSValue) -> JSValue = { text in
            let ctx = JSContext.current()!
            guard let f = LyricDecryption.lrcxFactors(text.toString() ?? "") else { return JSValue(nullIn: ctx) }
            return JSValue(object: [f.0, f.1], in: ctx)
        }
        set(n, "lrcxFactors", lrcxFactors)

        // Storage and secrets
        let storageGet: @convention(block) (JSValue) -> JSValue = { [unowned self] key in
            let ctx = JSContext.current()!
            guard let v = self.storage.get(key.toString() ?? "") else { return self.undefined(ctx) }
            return JSValue(object: v, in: ctx)
        }
        set(n, "storageGet", storageGet)

        let storageSet: @convention(block) (JSValue, JSValue) -> JSValue = { [unowned self] key, json in
            let ctx = JSContext.current()!
            do { try self.storage.set(key.toString() ?? "", json: json.toString() ?? "null") } catch { return self.raise(ctx, error) }
            return self.undefined(ctx)
        }
        set(n, "storageSet", storageSet)

        let storageRemove: @convention(block) (JSValue) -> Void = { [unowned self] key in
            self.storage.remove(key.toString() ?? "")
        }
        set(n, "storageRemove", storageRemove)

        let storageKeys: @convention(block) () -> JSValue = { [unowned self] in
            JSValue(object: self.storage.keys(), in: JSContext.current())
        }
        set(n, "storageKeys", storageKeys)

        let secretGet: @convention(block) (JSValue) -> JSValue = { [unowned self] slot in
            let ctx = JSContext.current()!
            do {
                guard let v = try self.secrets.get(slot.toString() ?? "") else { return JSValue(nullIn: ctx) }
                return JSValue(object: v, in: ctx)
            } catch { return self.raise(ctx, error) }
        }
        set(n, "secretGet", secretGet)

        let secretSet: @convention(block) (JSValue, JSValue) -> JSValue = { [unowned self] slot, value in
            let ctx = JSContext.current()!
            do { try self.secrets.set(slot.toString() ?? "", self.optionalString(value)) } catch { return self.raise(ctx, error) }
            return self.undefined(ctx)
        }
        set(n, "secretSet", secretSet)

        let secretLegacy: @convention(block) (JSValue) -> JSValue = { [unowned self] _ in
            self.raise(JSContext.current(), PluginError("secrets", "没有可承接的旧版登录数据"))
        }
        set(n, "secretLegacy", secretLegacy)

        let i18nText: @convention(block) (JSValue) -> JSValue = { [unowned self] key in
            let ctx = JSContext.current()!
            let k = key.toString() ?? ""
            for (_, table) in self.localeTables { if let v = table[k] { return JSValue(object: v, in: ctx) } }
            return JSValue(nullIn: ctx)
        }
        set(n, "i18nText", i18nText)

        // Cookies
        let cookiesList: @convention(block) (JSValue) -> JSValue = { [unowned self] domain in
            let ctx = JSContext.current()!
            let list = self.network.jar.list(domain: self.optionalString(domain)).map(\.json)
            return JSValue(object: JSONValue.array(list).foundationValue, in: ctx)
        }
        set(n, "cookiesList", cookiesList)

        let cookiesSet: @convention(block) (JSValue) -> JSValue = { [unowned self] cookie in
            let ctx = JSContext.current()!
            guard let cookie = StoredCookie(json: JSONValue(any: cookie.toObject())) else {
                return self.raise(ctx, PluginError("invalid-argument", "Cookie 需要 name 和 domain"))
            }
            self.network.jar.set(cookie)
            return self.undefined(ctx)
        }
        set(n, "cookiesSet", cookiesSet)

        let cookiesRemove: @convention(block) (JSValue, JSValue) -> Void = { [unowned self] name, domain in
            self.network.jar.remove(name: self.optionalString(name), domain: self.optionalString(domain))
        }
        set(n, "cookiesRemove", cookiesRemove)

        let cookiesClear: @convention(block) () -> Void = { [unowned self] in self.network.jar.clear() }
        set(n, "cookiesClear", cookiesClear)

        let multipart: @convention(block) (JSValue) -> JSValue = { [unowned self] fields in
            let ctx = JSContext.current()!
            do {
                var list: [Multipart.Field] = []
                let count = Int(fields.forProperty("length")?.toInt32() ?? 0)
                for i in 0..<count {
                    guard let f = fields.atIndex(i) else { continue }
                    list.append(Multipart.Field(name: f.forProperty("name")?.toString() ?? "",
                                                value: try self.bytes(f.forProperty("value"), ctx),
                                                filename: self.optionalString(f.forProperty("filename")),
                                                contentType: self.optionalString(f.forProperty("contentType"))))
                }
                let encoded = Multipart.encode(list)
                let obj = JSValue(newObjectIn: ctx)!
                obj.setObject(encoded.contentType, forKeyedSubscript: "contentType" as NSString)
                obj.setObject(self.makeBytes(encoded.body, ctx), forKeyedSubscript: "body" as NSString)
                return obj
            } catch { return self.raise(ctx, error) }
        }
        set(n, "multipart", multipart)

        // Network (async)
        let fetch: @convention(block) (JSValue, JSValue, JSValue, JSValue) -> Void = { [unowned self] req, body, resolve, reject in
            let ctx = JSContext.current()!
            let r = JSONValue(any: req.toObject())
            var bodyBytes: Data?
            do {
                if !body.isNull && !body.isUndefined { bodyBytes = Data(try self.bytes(body, ctx)) }
            } catch {
                reject.call(withArguments: [self.errorValue(ctx, error)])
                return
            }
            let headers: [(String, String)] = (r["headers"]?.arrayValue ?? []).compactMap { pair in
                guard let k = pair[0]?.stringValue, let v = pair[1]?.stringValue else { return nil }
                return (k, v)
            }
            let request = PluginFetchRequest(
                url: r["url"]?.stringValue ?? "", method: r["method"]?.stringValue ?? "GET", headers: headers,
                body: bodyBytes, timeoutMs: r["timeout"]?.doubleValue ?? 20000,
                redirect: r["redirect"]?.stringValue ?? "follow", useCookies: r["cookies"]?.boolValue ?? true,
                userAgent: r["userAgent"]?.nonEmptyString)
            Task { [weak self] in
                guard let self else { return }
                do {
                    let response = try await self.network.fetch(request)
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        let obj = self.jsValue(response.json, ctx)
                        obj.setObject(self.makeBytes(response.body, ctx), forKeyedSubscript: "body" as NSString)
                        resolve.call(withArguments: [obj])
                    }
                } catch {
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        reject.call(withArguments: [self.errorValue(ctx, error)])
                    }
                }
            }
        }
        set(n, "fetch", fetch)

        let upload: @convention(block) (JSValue, JSValue, JSValue, JSValue) -> Void = { [unowned self] req, onProgress, resolve, reject in
            let ctx = JSContext.current()!
            let r = JSONValue(any: req.toObject())
            guard let handle = r["file"]?.stringValue, let file = self.pickedFiles[handle] else {
                reject.call(withArguments: [self.errorValue(ctx, PluginError("file", "无效的文件句柄"))])
                return
            }
            let headers: [(String, String)] = (r["headers"]?.arrayValue ?? []).compactMap { pair in
                guard let k = pair[0]?.stringValue, let v = pair[1]?.stringValue else { return nil }
                return (k, v)
            }
            let progress: @Sendable (Int64, Int64) -> Void = { [weak self] sent, total in
                self?.queue.async { onProgress.call(withArguments: [Double(sent), Double(total)]) }
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let response = try await self.network.upload(
                        url: r["url"]?.stringValue ?? "", file: file, method: r["method"]?.stringValue ?? "PUT",
                        headers: headers, offset: r["offset"]?.intValue, length: r["length"]?.intValue,
                        timeoutMs: r["timeout"]?.doubleValue, useCookies: r["cookies"]?.boolValue ?? true, progress: progress)
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        let obj = self.jsValue(response.json, ctx)
                        obj.setObject(self.makeBytes(response.body, ctx), forKeyedSubscript: "body" as NSString)
                        resolve.call(withArguments: [obj])
                    }
                } catch {
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        reject.call(withArguments: [self.errorValue(ctx, error)])
                    }
                }
            }
        }
        set(n, "upload", upload)

        // Files
        let filesPick: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [unowned self] types, resolve, reject in
            let list = (types.toArray() ?? []).compactMap { $0 as? String }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let url = try await PluginUI.shared.pickFile(types: list, pluginName: self.manifest.displayName)
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        guard let url else { resolve.call(withArguments: [JSValue(nullIn: ctx) as Any]); return }
                        let handle = UUID().uuidString
                        self.pickedFiles[handle] = url
                        resolve.call(withArguments: [handle])
                    }
                } catch {
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        reject.call(withArguments: [self.errorValue(ctx, error)])
                    }
                }
            }
        }
        set(n, "filesPick", filesPick)

        let filesDescribe: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [unowned self] handle, resolve, reject in
            let ctx = JSContext.current()!
            guard let url = self.pickedFiles[handle.toString() ?? ""] else {
                reject.call(withArguments: [self.errorValue(ctx, PluginError("file", "无效的文件句柄"))])
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let described = try await Self.describeFile(url)
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        resolve.call(withArguments: [self.jsValue(described, ctx)])
                    }
                } catch {
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        reject.call(withArguments: [self.errorValue(ctx, error)])
                    }
                }
            }
        }
        set(n, "filesDescribe", filesDescribe)

        let filesRead: @convention(block) (JSValue, JSValue, JSValue, JSValue, JSValue) -> Void = { [unowned self] handle, offset, length, resolve, reject in
            let ctx = JSContext.current()!
            guard let url = self.pickedFiles[handle.toString() ?? ""], let fh = try? FileHandle(forReadingFrom: url) else {
                reject.call(withArguments: [self.errorValue(ctx, PluginError("file", "无效的文件句柄"))])
                return
            }
            defer { try? fh.close() }
            let requested = Int(length.toInt32())
            let count = min(requested < 0 ? 4 * 1024 * 1024 : requested, 16 * 1024 * 1024)
            do {
                try fh.seek(toOffset: UInt64(max(0, offset.toDouble())))
                resolve.call(withArguments: [self.makeBytes(fh.readData(ofLength: count), ctx)])
            } catch {
                reject.call(withArguments: [self.errorValue(ctx, PluginError("file", error.localizedDescription))])
            }
        }
        set(n, "filesRead", filesRead)

        // UI
        let ui: @convention(block) (JSValue, JSValue, JSValue, JSValue) -> Void = { [unowned self] op, args, resolve, reject in
            let operation = op.toString() ?? ""
            let options = JSONValue(any: args.toObject())
            Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await PluginUI.shared.perform(operation, options: options, runtime: self)
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        resolve.call(withArguments: [self.jsValue(result, ctx)])
                    }
                } catch {
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        reject.call(withArguments: [self.errorValue(ctx, error)])
                    }
                }
            }
        }
        set(n, "ui", ui)

        let page: @convention(block) (JSValue, JSValue, JSValue, JSValue, JSValue) -> Void = { [unowned self] id, op, args, resolve, reject in
            let pageID = id.toString() ?? ""
            let operation = op.toString() ?? ""
            let options = args.isNull || args.isUndefined ? JSONValue.null : JSONValue(any: args.toObject())
            Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await PluginUI.shared.pageOperation(pageID, operation, options: options, runtime: self)
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        resolve.call(withArguments: [self.jsValue(result, ctx)])
                    }
                } catch {
                    self.queue.async {
                        guard let ctx = self.context else { return }
                        reject.call(withArguments: [self.errorValue(ctx, error)])
                    }
                }
            }
        }
        set(n, "page", page)

        let toast: @convention(block) (JSValue) -> Void = { [unowned self] text in
            let message = text.toString() ?? ""
            let name = self.manifest.displayName
            Task { @MainActor in PluginUI.shared.toast("\(name)：\(message)") }
        }
        set(n, "toast", toast)

        // Sources
        let sourceRegistered: @convention(block) (JSValue) -> Void = { [unowned self] id in
            if let s = id.toString(), !self.registeredIDs.contains(s) { self.registeredIDs.append(s) }
        }
        set(n, "sourceRegistered", sourceRegistered)

        let sourceChanged: @convention(block) (JSValue) -> Void = { [unowned self] _ in
            // Re-read after the current turn so the script finishes its edits first.
            self.queue.async { [weak self] in self?.refreshDescriptors() }
        }
        set(n, "sourceChanged", sourceChanged)
    }

    private var currentGeneration: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    static var platform: String {
        #if os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }

    /// Reads a file of the plugin package (for `WebPage.runScript`).
    func packageFile(_ relative: String) throws -> String {
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else {
            throw PluginError("invalid-argument", "路径无效")
        }
        let url = directory.appendingPathComponent(relative)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw PluginError("file", "插件包里没有 \(relative)")
        }
        return text
    }

    static func describeFile(_ url: URL) async throws -> JSONValue {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        let ext = url.pathExtension.lowercased()
        let md5 = try HostCrypto.md5Hex(of: url)
        let isAudio = UTType(filenameExtension: ext)?.conforms(to: .audio) ?? false
        var o: [String: JSONValue] = [
            "name": .string(url.lastPathComponent), "extension": .string(ext), "size": .number(Double(size)),
            "md5": .string(md5), "isAudio": .bool(isAudio),
        ]
        if isAudio {
            let asset = AVURLAsset(url: url)
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite {
                o["durationMs"] = .number((duration.seconds * 1000).rounded())
            }
            if let items = try? await asset.load(.commonMetadata) {
                for item in items {
                    guard let key = item.commonKey, let value = try? await item.load(.stringValue) else { continue }
                    switch key {
                    case .commonKeyTitle: o["title"] = .string(value)
                    case .commonKeyArtist: o["artist"] = .string(value)
                    case .commonKeyAlbumName: o["album"] = .string(value)
                    default: break
                    }
                }
            }
        }
        return .object(o)
    }
}
