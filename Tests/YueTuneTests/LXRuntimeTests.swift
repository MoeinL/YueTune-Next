#if canImport(JavaScriptCore)
import XCTest
// LXRuntime, LXPrelude and HostCrypto are compiled straight into the test
// target (see project.yml). These run on macOS only (JavaScriptCore).

final class LXRuntimeTests: XCTestCase {

    private let script = """
    /**
     * @name 单元测试源
     * @version 2.1.0
     * @author tests
     */
    const { EVENT_NAMES, request, on, send, utils } = globalThis.lx
    const qualitys = { kw: { '128k': '128', '320k': '320', flac: 'flac' }, wy: { '128k': 'standard' } }
    on(EVENT_NAMES.request, ({ source, action, info }) => {
      if (action !== 'musicUrl') return Promise.reject(new Error('action not support'))
      if (source === 'wy') return Promise.reject(new Error('wy failed on purpose'))
      const q = qualitys[source][info.type]
      return new Promise((resolve) => setTimeout(() => resolve('https://cdn.example.com/' + source + '/' + info.musicInfo.songmid + '.' + q + '?md5=' + utils.crypto.md5('abc')), 10))
    })
    send(EVENT_NAMES.inited, {
      openDevTools: false,
      sources: {
        kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
        wy: { name: '网易云', type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
      },
    })
    send(EVENT_NAMES.updateAlert, { log: '有新版本', updateUrl: 'https://example.com/update' })
    """

    func testInitAndMusicURL() async throws {
        let runtime = LXRuntime(script: script)
        let alerts = AlertBox()
        runtime.onUpdateAlert = { alerts.set($0) }
        let sources = try await runtime.start(timeout: 5)
        XCTAssertEqual(Set(sources.keys), [.kw, .wy])
        XCTAssertEqual(sources[.kw]?.qualitys, ["128k", "320k", "flac"])
        XCTAssertEqual(runtime.info.name, "单元测试源")

        let info: JSONValue = ["songmid": "123", "name": "晴天"]
        let url = try await runtime.musicURL(source: .kw, type: "320k", musicInfo: info, timeout: 5)
        XCTAssertEqual(url.absoluteString, "https://cdn.example.com/kw/123.320?md5=900150983cd24fb0d6963f7d28e17f72")

        do {
            _ = try await runtime.musicURL(source: .wy, type: "128k", musicInfo: info, timeout: 5)
            XCTFail("expected failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("wy failed on purpose"))
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(alerts.value?.log, "有新版本")
        XCTAssertEqual(alerts.value?.updateURL, "https://example.com/update")
        runtime.stop()
    }

    func testBufferAndUtils() async throws {
        let runtime = LXRuntime(script: """
        const { EVENT_NAMES, on, send, utils } = lx
        on(EVENT_NAMES.request, () => {
          const b = Buffer.from('你好, LX')
          const hex = b.toString('hex')
          const back = Buffer.from(hex, 'hex').toString()
          const b64 = utils.buffer.bufToString(utils.buffer.from('hello'), 'base64')
          const enc = utils.crypto.aesEncrypt(Buffer.from('0123456789abcdef'), 'aes-128-ecb', Buffer.from('0CoJUm6Qyw8W8jud'), '')
          return utils.zlib.deflate(Buffer.from('inflate me')).then(d => utils.zlib.inflate(d)).then(r =>
            'https://ok.example/?' + [back, b64, enc.length, r.toString(), typeof utils.crypto.randomBytes(8)].join('|'))
        })
        send(EVENT_NAMES.inited, { sources: { kg: { name: 'kg', type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """)
        try await runtime.start(timeout: 5)
        let value = try await runtime.dispatch(source: .kg, action: "musicUrl", info: ["type": "128k", "musicInfo": [:]], timeout: 5)
        let text = value.stringValue?.removingPercentEncoding ?? value.stringValue ?? ""
        XCTAssertEqual(text, "https://ok.example/?你好, LX|aGVsbG8=|32|inflate me|string")
        runtime.stop()
    }

    func testScriptErrorBeforeInitFails() async {
        let runtime = LXRuntime(script: "throw new Error('boom')")
        do {
            try await runtime.start(timeout: 3)
            XCTFail("expected failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("boom"))
        }
    }

    func testMissingInitTimesOut() async {
        let runtime = LXRuntime(script: "lx.on(lx.EVENT_NAMES.request, () => Promise.resolve(''))")
        do {
            try await runtime.start(timeout: 1)
            XCTFail("expected timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("inited"))
        }
        runtime.stop()
    }

    func testEmptySourcesRejected() async {
        let runtime = LXRuntime(script: "lx.send(lx.EVENT_NAMES.inited, { sources: {} })")
        do {
            try await runtime.start(timeout: 3)
            XCTFail("expected failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("sources"))
        }
    }
}

private final class AlertBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: LXRuntime.UpdateAlert?
    var value: LXRuntime.UpdateAlert? { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ v: LXRuntime.UpdateAlert) { lock.lock(); stored = v; lock.unlock() }
}
#endif
