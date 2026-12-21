import XCTest
// Compiled together with Sources/Plugins/Core/*.swift (see project.yml).

final class PluginCoreTests: XCTestCase {

    // MARK: Deflate

    func testInflateZlibFromPython() throws {
        let b64 = "eNp7snfB06V73+/pcc5PSVR41j/pye5tCk9GBUcFRwVHtmBiUnJKalp6RmbWKIsQCwB+4fgV"
        let data = Data(base64Encoded: b64)!
        let out = try Deflate.inflate(data, format: .zlib)
        let expected = String(repeating: "你好，Coda 插件 ", count: 50) + String(repeating: "abcdefghij", count: 30)
        XCTAssertEqual(String(decoding: out, as: UTF8.self), expected)
        // auto-detects zlib too
        XCTAssertEqual(try Deflate.inflate(data, format: .auto), out)
    }

    func testDeflateRoundTrip() throws {
        let input = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 * 7 % 251) })
        for format in [Deflate.Format.zlib, .gzip, .raw] {
            let packed = Deflate.deflate(input, format: format)
            XCTAssertEqual(try Deflate.inflate(packed, format: format), input, "format \(format)")
        }
        XCTAssertEqual(try Deflate.inflate(Deflate.deflate(input, format: .gzip), format: .auto), input)
    }

    func testCRCAndAdler() {
        XCTAssertEqual(Deflate.crc32(Data("123456789".utf8)), 0xCBF43926)
        XCTAssertEqual(Deflate.adler32(Data("Wikipedia".utf8)), 0x11E60398)
    }

    // MARK: Zip

    func testZipStoredAndDeflated() throws {
        // A zip with plugin.json (stored) and index.js (deflated), built in code.
        let files: [(String, Data, Bool)] = [
            ("plugin.json", Data(#"{"coda":1}"#.utf8), false),
            ("index.js", Data(String(repeating: "module.exports.activate=function(){};\n", count: 40).utf8), true),
            (".hidden", Data("x".utf8), false),
        ]
        let zip = TestZip.make(files)
        let archive = try ZipArchive(data: zip)
        XCTAssertEqual(archive.fileEntries.map(\.path).sorted(), ["index.js", "plugin.json"])
        let js = try archive.extract(archive.fileEntries.first { $0.path == "index.js" }!)
        XCTAssertEqual(js, files[1].1)
    }

    // MARK: Manifest

    func testManifestValidation() throws {
        let json = """
        {"coda":1,"id":"hello-music","name":{"zh-Hans":"你好音乐","en":"Hello"},"version":"1.0.0","main":"index.js",
         "permissions":["net"],"hosts":["itunes.apple.com","*.example.com"],
         "sources":[{"id":"hello-music","name":"你好音乐","requires":["search@1","playback.audio@1","x.custom@1"],
                     "mark":{"glyph":"试","palette":["#FF0000","#00FF00","#0000FF","#FFFFFF"]}}]}
        """
        let m = try PluginManifest.parse(Data(json.utf8))
        XCTAssertEqual(m.id, "hello-music")
        XCTAssertEqual(m.sources.first?.requires.count, 3)
        XCTAssertEqual(m.sources.first?.mark?.palette.count, 4)
        XCTAssertTrue(HostPattern.allows("itunes.apple.com", patterns: m.hosts))
        XCTAssertTrue(HostPattern.allows("a.b.example.com", patterns: m.hosts))
        XCTAssertTrue(HostPattern.allows("example.com", patterns: m.hosts))
        XCTAssertFalse(HostPattern.allows("evil.com", patterns: m.hosts))
        XCTAssertFalse(HostPattern.allows("apple.com", patterns: m.hosts))

        XCTAssertThrowsError(try PluginManifest.parse(Data(json.replacingOccurrences(of: "\"search@1\"", with: "\"bogus@9\"").utf8)))
        XCTAssertThrowsError(try PluginManifest.parse(Data(json.replacingOccurrences(of: "index.js", with: "../x.js").utf8)))
        XCTAssertThrowsError(try PluginManifest.parse(Data(json.replacingOccurrences(of: "hello-music\",\"name\":{", with: "Hello_Music\",\"name\":{").utf8)))
    }

    func testVersionsAndHostRanges() {
        XCTAssertTrue(SemanticVersion.isNewer("1.20.6", than: "1.9.9"))
        XCTAssertFalse(SemanticVersion.isNewer("1.0.0-beta", than: "1.0.0"))
        XCTAssertTrue(PluginManifest.hostRange(">=0.1.0 <1", admits: "0.2.0"))
        XCTAssertTrue(PluginManifest.hostRange(">=0.1.7", admits: "0.2.0"))
        XCTAssertFalse(PluginManifest.hostRange(">=0.3.0", admits: "0.2.0"))
        XCTAssertFalse(PluginManifest.hostRange("<0.2", admits: "0.2.0"))
    }

    func testPluginIndex() throws {
        let json = #"{"name":"源","plugins":[{"id":"a","name":"A","version":"1.0.0","url":"https://x/a.codaplugin","sha256":"AB"},{"name":"bad"}]}"#
        let index = try PluginIndex.parse(Data(json.utf8))
        XCTAssertEqual(index.plugins.count, 1)
        XCTAssertEqual(index.plugins[0].sha256, "ab")
    }

    func testLocalizedLookup() {
        let table = ["zh-Hans": "中文", "en": "English"]
        XCTAssertEqual(LocalizedText.lookup(table, languages: ["zh-Hans-CN"]), "中文")
        XCTAssertEqual(LocalizedText.lookup(table, languages: ["zh-Hant-TW"]), "中文")
        XCTAssertEqual(LocalizedText.lookup(table, languages: ["fr"]), "English")
    }

    // MARK: JSON

    func testJSONValueRoundTrip() throws {
        let text = #"{"a":[1,2.5,"x",true,null],"b":{"c":"\n\u2028"},"id":"12345678901234567"}"#
        let v = try JSONValue.parse(text)
        XCTAssertEqual(try JSONValue.parse(v.jsonString), v)
        XCTAssertEqual(v["a"]?[0]?.stringValue, "1")
        XCTAssertEqual(v["id"]?.stringValue, "12345678901234567")
        XCTAssertEqual(JSONValue.number(42).jsonString, "42")
    }

    // MARK: Lyrics

    func testQRCDecryption() throws {
        let hex = "9FD341D70ACF96D59FB0C7DBB4D6DC3597BDB2000DB276840C98E56C039C7200698E953BBA404B8F7B04CF1342633627F64E04CEF5B16748696B9A64B3987B174943C1CE7EFB04A0725C8833D4ED3DA19E2B2B2EAE76F5365BE4571E7EA46C44"
        let text = try LyricDecryption.decryptQRC(hex: hex)
        XCTAssertTrue(text.hasPrefix("[0,2000]Hello(0,600) (600,400)World(1000,1000)"), text)
        let lrc = LyricDecryption.lrcFromQRC(text)
        XCTAssertEqual(lrc.components(separatedBy: "\n").first, "[00:00.00]Hello World")
        XCTAssertEqual(lrc.components(separatedBy: "\n")[1], "[00:03.00]Second line")
    }

    func testQQDESRoundTrip() {
        let enc = QQDES.tripleKeySchedule(LyricDecryption.qrcKey, decrypt: false)
        let dec = QQDES.tripleKeySchedule(LyricDecryption.qrcKey, decrypt: true)
        let block: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        XCTAssertEqual(QQDES.tripleCrypt(QQDES.tripleCrypt(block, enc), dec), block)
    }

    func testKRCDecryption() throws {
        let original = "[0,1000]<0,500,0>你<500,500,0>好"
        var bytes = [UInt8](Deflate.deflate(Data(original.utf8), format: .zlib))
        for i in bytes.indices { bytes[i] ^= LyricDecryption.krcKey[i % 16] }
        let payload = Base64.encode(Array("krc1".utf8) + bytes)
        XCTAssertEqual(try LyricDecryption.decryptKRC(base64: payload), original)
        XCTAssertEqual(LyricDecryption.lrcFromBracketMilliseconds(original), "[00:00.00]你好")
    }

    func testYRCToLRC() {
        let yrc = "[1000,2000](1000,500,0)第(1500,500,0)一(2000,1000,0)句\n[65230,1000](65230,1000,0)二"
        XCTAssertEqual(LyricDecryption.lrc(fromWordTimed: yrc, format: "yrc"), "[00:01.00]第一句\n[01:05.23]二")
    }

    // MARK: QMC / TEA

    func testTencentTEARoundTrip() throws {
        let key: [UInt8] = Array("0123456789abcdef".utf8)
        let plain: [UInt8] = Array("QQ music ekey payload!".utf8)
        let cipher = TestTEA.encrypt(plain, key: key)
        XCTAssertEqual(try TencentTEA.decrypt(cipher, key: key), plain)
    }

    func testQMCSimpleKey() {
        XCTAssertEqual(QMCDecryptor.simpleKey(salt: 106, length: 8), [0x69, 0x56, 0x46, 0x38, 0x2B, 0x20, 0x15, 0x0B])
    }

    func testQMCMapCipherIsInvolution() {
        let key = (0..<128).map { UInt8($0 * 3 % 256) }
        let cipher = QMCMapCipher(key: key)
        let original = (0..<70000).map { UInt8($0 % 251) }
        var buf = original
        cipher.decrypt(&buf, offset: 0)
        XCTAssertNotEqual(buf, original)
        cipher.decrypt(&buf, offset: 0)
        XCTAssertEqual(buf, original)
    }

    func testQMCRC4ChunkingIsConsistent() {
        let key = (0..<512).map { UInt8(33 + $0 % 90) }
        let cipher = QMCRC4Cipher(key: key)
        let original = (0..<20000).map { UInt8($0 % 241) }
        var whole = original
        cipher.decrypt(&whole, offset: 0)
        var pieces: [UInt8] = []
        var offset = 0
        for size in [100, 28, 5000, 7, 9000, 5865] {
            var part = Array(original[offset..<(offset + size)])
            cipher.decrypt(&part, offset: offset)
            pieces += part
            offset += size
        }
        XCTAssertEqual(pieces, whole)
    }

    func testQMCTrailer() {
        var tail = [UInt8](repeating: 0, count: 100)
        let key = Array("QUJDREVGR0hJSktMTU5PUA==".utf8)
        tail += key
        let n = UInt32(key.count)
        tail += [UInt8(n & 0xFF), UInt8(n >> 8 & 0xFF), 0, 0]
        let layout = QMCDecryptor.layout(fileLength: 10_000, tail: tail)
        XCTAssertEqual(layout.audioLength, 10_000 - 4 - key.count)
        XCTAssertEqual(layout.embeddedKey, String(decoding: key, as: UTF8.self))
        XCTAssertEqual(QMCDecryptor.detectExtension(Array("fLaC\0\0".utf8)), "flac")
    }

    // MARK: Qishui

    func testSpadeInnerAndBase36() {
        XCTAssertEqual(QishuiDecryptor.base36(UInt8(ascii: "z")), 35)
        XCTAssertEqual(QishuiDecryptor.base36(UInt8(ascii: "5")), 5)
        XCTAssertEqual(QishuiDecryptor.base36(UInt8(ascii: "A")), 0xFF)
        // Index 0: (0x10 ^ 0xFA) - popcount(0) - 21 = 234 - 21 = 213
        XCTAssertEqual(QishuiDecryptor.spadeInner([0x10]), [213])
        XCTAssertEqual(try QishuiDecryptor.key(fromPlayAuth: "00112233445566778899aabbccddeeff"),
                       Hex.decode("00112233445566778899aabbccddeeff"))
    }

    // MARK: RSA

    func testRSARawMatchesPython() throws {
        let pem = """
        -----BEGIN PUBLIC KEY-----
        MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCr0/p0qT6U5hlYzgA97EFDjKvm
        9ELmo84kkxxnJGZPtDXUluMCMvy3ow/7tx2JMgTJ2KwLFwSlBZSUPMA3audMmFrr
        1ncOF7clFZh1Uoae0VGE+TtPvAwtLr1lI3TG7po3TegN7AfvU75uFxb+ud6RK8hy
        ylnhUadghiSfrAaZsQIDAQAB
        -----END PUBLIC KEY-----
        """
        let expected = "1c47f5c140ff56342655d9768c50acb2bf7d3f3583dc525de9f8844278f81fc2827f6019a81dfede625d3fed76ed01ec02a07fdf572cfe2a02157afe3027898dec14dd614b96850d34261ddffac62e0e737517524f60ac0d13e0e293ef17fb4413f138052a57d2f872924e6883e7b4554a5f9b2cb287afb227df0f1529b941a2"
        let key = try RSAEncryptor.parseKey(pem)
        XCTAssertEqual(key.byteLength, 128)
        let out = try RSAEncryptor.encrypt(Array("hello coda rsa".utf8), key: key, padding: "none",
                                           sha1: { _ in [] }, sha256: { _ in [] }, random: { [UInt8](repeating: 1, count: $0) })
        XCTAssertEqual(Hex.encode(out), expected)
        // Same key as a hex modulus.
        let modulus = "ABD3FA74A93E94E61958CE003DEC41438CABE6F442E6A3CE24931C6724664FB435D496E30232FCB7A30FFBB71D893204C9D8AC0B1704A50594943CC0376AE74C985AEBD6770E17B72515987552869ED15184F93B4FBC0C2D2EBD652374C6EE9A374DE80DEC07EF53BE6E1716FEB9DE912BC872CA59E151A76086249FAC0699B1"
        let hexKey = try RSAEncryptor.parseKey(modulus)
        XCTAssertEqual(hexKey.modulus, key.modulus)
        let pkcs1 = try RSAEncryptor.encrypt(Array("x".utf8), key: key, padding: "pkcs1",
                                             sha1: { _ in [] }, sha256: { _ in [] }, random: { (0..<$0).map { UInt8(1 + $0 % 200) } })
        XCTAssertEqual(pkcs1.count, 128)
    }
}

// MARK: - Test helpers

enum TestZip {
    /// Builds a zip archive; `deflate` entries use stored DEFLATE blocks.
    static func make(_ files: [(String, Data, Bool)]) -> Data {
        var out = [UInt8]()
        var central = [UInt8]()
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)] }
        for (name, data, deflate) in files {
            let payload = deflate ? Deflate.storedBlocks([UInt8](data)) : [UInt8](data)
            let crc = Int(Deflate.crc32(data))
            let offset = out.count
            let nameBytes = Array(name.utf8)
            let method = deflate ? 8 : 0
            out += le32(0x04034B50) + le16(20) + le16(0x800) + le16(method) + le16(0) + le16(0)
            out += le32(crc) + le32(payload.count) + le32(data.count) + le16(nameBytes.count) + le16(0)
            out += nameBytes + payload
            central += le32(0x02014B50) + le16(20) + le16(20) + le16(0x800) + le16(method) + le16(0) + le16(0)
            central += le32(crc) + le32(payload.count) + le32(data.count) + le16(nameBytes.count) + le16(0) + le16(0)
            central += le16(0) + le16(0) + le32(0) + le32(offset) + nameBytes
        }
        let cdOffset = out.count
        out += central
        out += le32(0x06054B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
        out += le32(central.count) + le32(cdOffset) + le16(0)
        return Data(out)
    }
}

enum TestTEA {
    /// QQ TEA encryption counterpart of `TencentTEA.decrypt`.
    static func encrypt(_ plain: [UInt8], key: [UInt8]) -> [UInt8] {
        let k = TencentTEA.words(key)
        let padLength = (8 - (plain.count + 10) % 8) % 8
        var data = [UInt8(0xF8 | padLength)] + [UInt8](repeating: 0xAA, count: padLength) + [0x11, 0x22] + plain
        data += [UInt8](repeating: 0, count: 7)
        var out = [UInt8]()
        var prevCipher = [UInt8](repeating: 0, count: 8)
        var prevPlainXor = [UInt8](repeating: 0, count: 8)
        var i = 0
        while i < data.count {
            let p = Array(data[i..<(i + 8)])
            var x = [UInt8](repeating: 0, count: 8)
            for j in 0..<8 { x[j] = p[j] ^ prevCipher[j] }
            let e = TencentTEA.encryptBlock(x, key: k)
            var c = [UInt8](repeating: 0, count: 8)
            for j in 0..<8 { c[j] = e[j] ^ prevPlainXor[j] }
            out += c
            prevCipher = c
            prevPlainXor = x
            i += 8
        }
        return out
    }
}
