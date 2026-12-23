import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
// LXScriptCore is compiled straight into the test target (see project.yml).

final class LXScriptCoreTests: XCTestCase {

    func testHeaderParsing() {
        let script = """
        /**
         * @name 测试音乐源
         * @description 我只是一个测试音乐源哦
         * @version 1.0.0
         * @author xxx
         * @homepage http://example.com
         */
        const { EVENT_NAMES, request, on, send } = globalThis.lx
        """
        let info = LXScriptInfo.parse(script)
        XCTAssertEqual(info.name, "测试音乐源")
        XCTAssertEqual(info.description, "我只是一个测试音乐源哦")
        XCTAssertEqual(info.version, "1.0.0")
        XCTAssertEqual(info.author, "xxx")
        XCTAssertEqual(info.homepage, "http://example.com")
    }

    func testHeaderMissing() {
        XCTAssertEqual(LXScriptInfo.parse("lx.send('inited', {})").name, "未命名自定义源")
    }

    func testPlatformMapping() {
        XCTAssertEqual(LXSourceKey.forPlatform(id: "netease", name: "网易云音乐"), .wy)
        XCTAssertEqual(LXSourceKey.forPlatform(id: "x", name: "网易云音乐"), .wy)
        XCTAssertEqual(LXSourceKey.forPlatform(id: "qqmusic", name: "QQ音乐"), .tx)
        XCTAssertEqual(LXSourceKey.forPlatform(id: "kugou", name: "酷狗"), .kg)
        XCTAssertEqual(LXSourceKey.forPlatform(id: "kuwo", name: "酷我音乐"), .kw)
        XCTAssertEqual(LXSourceKey.forPlatform(id: "migu", name: "咪咕音乐"), .mg)
        XCTAssertNil(LXSourceKey.forPlatform(id: "spotify", name: "Spotify"))
        XCTAssertNil(LXSourceKey.forPlatform(id: "qishui", name: "汽水音乐"))
    }

    func testQualityChoice() {
        XCTAssertEqual(LXQuality.type(forTier: "lossless"), "flac")
        XCTAssertEqual(LXQuality.type(forTier: "exhigh"), "320k")
        XCTAssertEqual(LXQuality.best(wanted: "flac24bit", offered: ["128k", "320k", "flac"]), "flac")
        XCTAssertEqual(LXQuality.best(wanted: "320k", offered: ["128k", "320k", "flac"]), "320k")
        XCTAssertEqual(LXQuality.best(wanted: "128k", offered: ["320k", "flac"]), "320k")
        XCTAssertEqual(LXQuality.best(wanted: "320k", offered: []), "320k")
    }

    func testInitPayload() throws {
        let value = try JSONValue.parse("""
        {"openDevTools":false,"sources":{
          "kw":{"name":"酷我音乐","type":"music","actions":["musicUrl"],"qualitys":["128k","320k","flac","bogus"]},
          "wy":{"name":"网易","type":"music","actions":["musicUrl"],"qualitys":["128k"]},
          "xx":{"name":"?","type":"music","actions":["musicUrl"],"qualitys":[]}
        }}
        """)
        let sources = LXInitPayload.parse(value)
        XCTAssertEqual(Set(sources.keys), [.kw, .wy])
        XCTAssertEqual(sources[.kw]?.qualitys, ["128k", "320k", "flac"])
        XCTAssertEqual(sources[.kw]?.actions, ["musicUrl"])
    }

    func testMusicInfo() throws {
        let song = try JSONValue.parse("""
        {"id":"186016","title":"晴天","artists":[{"id":"6452","name":"周杰伦"}],
         "album":{"id":"18905","name":"叶惠美"},"durationMs":269000,"coverUrl":"https://p.example/c.jpg"}
        """)
        let info = LXMusicInfo.make(song: song, key: .wy)
        XCTAssertEqual(info["songmid"]?.stringValue, "186016")
        XCTAssertEqual(info["name"]?.stringValue, "晴天")
        XCTAssertEqual(info["singer"]?.stringValue, "周杰伦")
        XCTAssertEqual(info["albumName"]?.stringValue, "叶惠美")
        XCTAssertEqual(info["interval"]?.stringValue, "04:29")
        XCTAssertEqual(info["source"]?.stringValue, "wy")
        XCTAssertEqual(info["meta"]?["songId"]?.stringValue, "186016")

        let kg = LXMusicInfo.make(song: try JSONValue.parse(#"{"id":"1","title":"t","hash":"ABCDEF"}"#), key: .kg)
        XCTAssertEqual(kg["hash"]?.stringValue, "ABCDEF")
        let tx = LXMusicInfo.make(song: try JSONValue.parse(#"{"id":"97773","mid":"0039MnYb0qxYhV","title":"t"}"#), key: .tx)
        XCTAssertEqual(tx["songmid"]?.stringValue, "0039MnYb0qxYhV")
        XCTAssertEqual(tx["strMediaMid"]?.stringValue, "0039MnYb0qxYhV")
        let mg = LXMusicInfo.make(song: try JSONValue.parse(#"{"id":"600902000006889366","title":"t"}"#), key: .mg)
        XCTAssertEqual(mg["copyrightId"]?.stringValue, "600902000006889366")
    }

    func testRequestBuilderFormAndHeaders() throws {
        let options = try JSONValue.parse(#"{"method":"post","headers":{"Referer":"https://music.example","X-N":5},"form":{"b":"2 3","a":"中"},"timeout":5000}"#)
        let request = try LXRequestBuilder.make(url: "https://api.example.com/x", options: options)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://music.example")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-N"), "5")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertEqual(String(data: request.httpBody ?? Data(), encoding: .utf8), "a=%E4%B8%AD&b=2%203")
        XCTAssertEqual(request.timeoutInterval, 5, accuracy: 0.01)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "User-Agent"))
    }

    func testRequestBuilderJSONBody() throws {
        let request = try LXRequestBuilder.make(url: "http://a.example/y", options: try JSONValue.parse(#"{"body":{"k":1}}"#))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(try JSONValue.parse(request.httpBody ?? Data())["k"]?.intValue, 1)
        let get = try LXRequestBuilder.make(url: "http://a.example/y", options: .object([:]))
        XCTAssertEqual(get.httpMethod, "GET")
        XCTAssertEqual(get.timeoutInterval, LXRequestBuilder.defaultTimeout)
    }

    func testRequestBuilderRejectsBadURLs() {
        XCTAssertThrowsError(try LXRequestBuilder.make(url: "file:///etc/passwd", options: .object([:])))
        XCTAssertThrowsError(try LXRequestBuilder.make(url: "", options: .object([:])))
    }

    func testResponseBodyAndURLs() {
        XCTAssertEqual(LXResponse.body(Data(#"{"code":200,"url":"https://a/b.mp3"}"#.utf8))["code"]?.intValue, 200)
        XCTAssertEqual(LXResponse.body(Data("plain".utf8)).stringValue, "plain")
        XCTAssertEqual(LXResponse.musicURL(.string("https://a.example/b.flac"))?.absoluteString, "https://a.example/b.flac")
        XCTAssertEqual(LXResponse.musicURL(["url": "http://a.example/c.mp3"])?.absoluteString, "http://a.example/c.mp3")
        XCTAssertNil(LXResponse.musicURL(.string("not a url")))
        XCTAssertNil(LXResponse.musicURL(.null))
    }
}
