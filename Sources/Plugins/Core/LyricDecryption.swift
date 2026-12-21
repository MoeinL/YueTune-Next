import Foundation

/// `coda.decrypt` lyric schemes: QQ Music QRC (hex → QQ's DES variant in
/// 3DES-EDE → zlib), Kugou KRC (base64 → `krc1` → XOR → zlib), and the Kuwo
/// `lrcx` word-timing transform. Also converts word-timed formats to LRC
/// lines for the player.
enum LyricDecryption {

    enum LyricError: LocalizedError {
        case invalid(String)
        var errorDescription: String? {
            switch self { case .invalid(let m): return "歌词解密失败：\(m)" }
        }
    }

    // MARK: QRC

    static let qrcKey = Array("!@#)(*$%123ZXC!@!@#)(NHL".utf8)

    static func decryptQRC(hex: String) throws -> String {
        guard let bytes = Hex.decode(hex.trimmingCharacters(in: .whitespacesAndNewlines)), !bytes.isEmpty else {
            throw LyricError.invalid("QRC 不是十六进制文本")
        }
        return try decryptQRC(bytes: bytes)
    }

    static func decryptQRC(bytes: [UInt8]) throws -> String {
        let schedule = QQDES.tripleKeySchedule(qrcKey, decrypt: true)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count)
        var i = 0
        while i + 8 <= bytes.count {
            out += QQDES.tripleCrypt(Array(bytes[i..<(i + 8)]), schedule)
            i += 8
        }
        let inflated = try Deflate.inflate(Data(out), format: .auto)
        var text = String(decoding: inflated, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    // MARK: KRC

    static let krcKey: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47, 0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69]

    static func decryptKRC(base64: String) throws -> String {
        guard var bytes = Base64.decode(base64) else { throw LyricError.invalid("KRC 不是 base64 文本") }
        if bytes.count >= 4, Array(bytes[0..<4]) == Array("krc1".utf8) { bytes.removeFirst(4) }
        for i in bytes.indices { bytes[i] ^= krcKey[i % krcKey.count] }
        let inflated = try Deflate.inflate(Data(bytes), format: .auto)
        var text = String(decoding: inflated, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    // MARK: lrcx (Kuwo / Bodian word timing)

    /// The `[kuwo:NNN]` tag (octal) gives two factors that map each word's
    /// `<a,b>` pair to start and duration in milliseconds.
    static func lrcxFactors(_ text: String) -> (Int, Int)? {
        guard let range = text.range(of: "[kuwo:") else { return nil }
        let rest = text[range.upperBound...]
        guard let close = rest.firstIndex(of: "]") else { return nil }
        let value = rest[..<close].trimmingCharacters(in: .whitespaces)
        guard let kuwo = Int(value, radix: 8) else { return nil }
        let offset = kuwo / 10
        let offset2 = kuwo % 10
        guard offset != 0, offset2 != 0 else { return nil }
        return (offset, offset2)
    }

    static func lrcxTiming(a: Int, b: Int, factors: (Int, Int)) -> (start: Int, duration: Int) {
        let start = abs((a + b) / (factors.0 * 2))
        let duration = abs((a - b) / (factors.1 * 2))
        return (start, duration)
    }

    // MARK: Word-timed → LRC lines

    /// Converts the main lyric of a plugin `Lyrics` object to LRC text.
    static func lrc(fromWordTimed text: String, format: String) -> String? {
        switch format {
        case "yrc", "krc": return lrcFromBracketMilliseconds(text)
        case "qrc": return lrcFromQRC(text)
        case "lrcx": return lrcFromLRCX(text)
        default: return nil
        }
    }

    static func timestamp(_ ms: Int) -> String {
        let total = max(0, ms)
        let minutes = total / 60000
        let seconds = (total % 60000) / 1000
        let centis = (total % 1000) / 10
        return String(format: "[%02d:%02d.%02d]", minutes, seconds, centis)
    }

    /// `[lineStart,lineDuration]` lines with word markers like `(s,d,0)` or `<o,d,0>`.
    static func lrcFromBracketMilliseconds(_ text: String) -> String {
        var lines: [String] = []
        let wordMarker = try! NSRegularExpression(pattern: "[(<]\\d+,\\d+(,\\d+)?[)>]")
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else {
                // Keep ID tags like [ti:...].
                if line.hasPrefix("[") { lines.append(line) }
                continue
            }
            let head = line[line.index(after: line.startIndex)..<close]
            let parts = head.split(separator: ",")
            guard parts.count >= 2, let start = Int(parts[0].trimmingCharacters(in: .whitespaces)) else {
                lines.append(line)
                continue
            }
            var body = String(line[line.index(after: close)...])
            body = wordMarker.stringByReplacingMatches(in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "")
            lines.append(timestamp(start) + body)
        }
        return lines.joined(separator: "\n")
    }

    /// QRC XML (`<Lyric_1 LyricType="1" LyricContent="…"/>`) or bare QRC text.
    static func lrcFromQRC(_ text: String) -> String {
        var content = text
        if let attr = text.range(of: "LyricContent=\"") {
            let rest = text[attr.upperBound...]
            if let end = rest.range(of: "\"/>") ?? rest.range(of: "\" />") ?? rest.range(of: "\">") {
                content = String(rest[..<end.lowerBound])
            }
            content = xmlUnescape(content)
        }
        return lrcFromBracketMilliseconds(content)
    }

    static func lrcFromLRCX(_ text: String) -> String {
        let marker = try! NSRegularExpression(pattern: "<-?\\d+,-?\\d+>")
        return text.components(separatedBy: .newlines).map { line in
            marker.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "")
        }.joined(separator: "\n")
    }

    static func xmlUnescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#10;", with: "\n").replacingOccurrences(of: "&#13;", with: "")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// QQ Music's DES: Brad Conte's DES with QQ's modified S-boxes and byte
/// order (ported from the MIT-licensed reference used by QRC decoders).
enum QQDES {
    typealias Schedule = [[UInt8]] // 16 × 6

    private static let sbox: [[UInt8]] = [
        [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
         4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0, 15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 15, 12, 0, 1, 10, 6, 9, 11, 5,
         0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15, 13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
         13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7, 1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
         10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4, 3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
         4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14, 11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
         9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6, 4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
         1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2, 6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
         7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8, 2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
    ]

    @inline(__always)
    private static func bitnum(_ a: [UInt8], _ b: Int, _ c: Int) -> UInt32 {
        UInt32((a[(b / 32) * 4 + 3 - (b % 32) / 8] >> (7 - UInt8(b % 8))) & 0x01) << UInt32(c)
    }

    @inline(__always)
    private static func bitnumIntR(_ a: UInt32, _ b: Int, _ c: Int) -> UInt32 {
        ((a >> UInt32(31 - b)) & 0x1) << UInt32(c)
    }

    @inline(__always)
    private static func bitnumIntL(_ a: UInt32, _ b: Int, _ c: Int) -> UInt32 {
        ((a << UInt32(b)) & 0x8000_0000) >> UInt32(c)
    }

    @inline(__always)
    private static func sboxBit(_ a: UInt8) -> Int {
        let high: UInt8 = a & 0x20
        let middle: UInt8 = (a & 0x1F) >> 1
        let low: UInt8 = (a & 0x01) << 4
        return Int(high | middle | low)
    }

    private static let ip0: [Int] = [57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
                                     61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7]
    private static let ip1: [Int] = [56, 48, 40, 32, 24, 16, 8, 0, 58, 50, 42, 34, 26, 18, 10, 2,
                                     60, 52, 44, 36, 28, 20, 12, 4, 62, 54, 46, 38, 30, 22, 14, 6]

    private static func initialPermutation(_ input: [UInt8]) -> (UInt32, UInt32) {
        var s0: UInt32 = 0, s1: UInt32 = 0
        for i in 0..<32 {
            s0 |= bitnum(input, ip0[i], 31 - i)
            s1 |= bitnum(input, ip1[i], 31 - i)
        }
        return (s0, s1)
    }

    private static func inverseIP(_ s0: UInt32, _ s1: UInt32) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 8)
        // out[3] uses bits 7,15,23,31; out[2] 6,14,22,30 … out[4] 0,8,16,24.
        let order: [(index: Int, base: Int)] = [(3, 7), (2, 6), (1, 5), (0, 4), (7, 3), (6, 2), (5, 1), (4, 0)]
        for (index, base) in order {
            var v = bitnumIntR(s1, base, 7)
            v |= bitnumIntR(s0, base, 6)
            v |= bitnumIntR(s1, base + 8, 5)
            v |= bitnumIntR(s0, base + 8, 4)
            v |= bitnumIntR(s1, base + 16, 3)
            v |= bitnumIntR(s0, base + 16, 2)
            v |= bitnumIntR(s1, base + 24, 1)
            v |= bitnumIntR(s0, base + 24, 0)
            out[index] = UInt8(truncatingIfNeeded: v)
        }
        return out
    }

    private static func f(_ state: UInt32, _ key: [UInt8]) -> UInt32 {
        var t1 = bitnumIntL(state, 31, 0)
        t1 |= (state & 0xF000_0000) >> 1
        t1 |= bitnumIntL(state, 4, 5)
        t1 |= bitnumIntL(state, 3, 6)
        t1 |= (state & 0x0F00_0000) >> 3
        t1 |= bitnumIntL(state, 8, 11)
        t1 |= bitnumIntL(state, 7, 12)
        t1 |= (state & 0x00F0_0000) >> 5
        t1 |= bitnumIntL(state, 12, 17)
        t1 |= bitnumIntL(state, 11, 18)
        t1 |= (state & 0x000F_0000) >> 7
        t1 |= bitnumIntL(state, 16, 23)
        var t2 = bitnumIntL(state, 15, 0)
        t2 |= (state & 0x0000_F000) << 15
        t2 |= bitnumIntL(state, 20, 5)
        t2 |= bitnumIntL(state, 19, 6)
        t2 |= (state & 0x0000_0F00) << 13
        t2 |= bitnumIntL(state, 24, 11)
        t2 |= bitnumIntL(state, 23, 12)
        t2 |= (state & 0x0000_00F0) << 11
        t2 |= bitnumIntL(state, 28, 17)
        t2 |= bitnumIntL(state, 27, 18)
        t2 |= (state & 0x0000_000F) << 9
        t2 |= bitnumIntL(state, 0, 23)
        var l = [UInt8](repeating: 0, count: 6)
        l[0] = UInt8(truncatingIfNeeded: t1 >> 24)
        l[1] = UInt8(truncatingIfNeeded: t1 >> 16)
        l[2] = UInt8(truncatingIfNeeded: t1 >> 8)
        l[3] = UInt8(truncatingIfNeeded: t2 >> 24)
        l[4] = UInt8(truncatingIfNeeded: t2 >> 16)
        l[5] = UInt8(truncatingIfNeeded: t2 >> 8)
        for i in 0..<6 { l[i] ^= key[i] }
        var s: UInt32 = UInt32(sbox[0][sboxBit(l[0] >> 2)]) << 28
        s |= UInt32(sbox[1][sboxBit(((l[0] & 0x03) << 4) | (l[1] >> 4))]) << 24
        s |= UInt32(sbox[2][sboxBit(((l[1] & 0x0F) << 2) | (l[2] >> 6))]) << 20
        s |= UInt32(sbox[3][sboxBit(l[2] & 0x3F)]) << 16
        s |= UInt32(sbox[4][sboxBit(l[3] >> 2)]) << 12
        s |= UInt32(sbox[5][sboxBit(((l[3] & 0x03) << 4) | (l[4] >> 4))]) << 8
        s |= UInt32(sbox[6][sboxBit(((l[4] & 0x0F) << 2) | (l[5] >> 6))]) << 4
        s |= UInt32(sbox[7][sboxBit(l[5] & 0x3F)])
        let p: [Int] = [15, 6, 19, 20, 28, 11, 27, 16, 0, 14, 22, 25, 4, 17, 30, 9,
                        1, 7, 23, 13, 31, 26, 2, 8, 18, 12, 29, 5, 21, 10, 3, 24]
        var out: UInt32 = 0
        for (i, b) in p.enumerated() { out |= bitnumIntL(s, b, i) }
        return out
    }

    static func keySchedule(_ key: [UInt8], decrypt: Bool) -> Schedule {
        let shifts: [UInt32] = [1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1]
        let permC: [Int] = [56, 48, 40, 32, 24, 16, 8, 0, 57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35]
        let permD: [Int] = [62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 60, 52, 44, 36, 28, 20, 12, 4, 27, 19, 11, 3]
        let compression: [Int] = [13, 16, 10, 23, 0, 4, 2, 27, 14, 5, 20, 9, 22, 18, 11, 3, 25, 7, 15, 6, 26, 19, 12, 1,
                                  40, 51, 30, 36, 46, 54, 29, 39, 50, 44, 32, 47, 43, 48, 38, 55, 33, 52, 45, 41, 49, 35, 28, 31]
        var c: UInt32 = 0, d: UInt32 = 0
        for i in 0..<28 {
            c |= bitnum(key, permC[i], 31 - i)
            d |= bitnum(key, permD[i], 31 - i)
        }
        var schedule = Schedule(repeating: [UInt8](repeating: 0, count: 6), count: 16)
        for i in 0..<16 {
            c = ((c << shifts[i]) | (c >> (28 - shifts[i]))) & 0xFFFF_FFF0
            d = ((d << shifts[i]) | (d >> (28 - shifts[i]))) & 0xFFFF_FFF0
            let target = decrypt ? 15 - i : i
            var sub = [UInt8](repeating: 0, count: 6)
            for j in 0..<24 { sub[j / 8] |= UInt8(truncatingIfNeeded: bitnumIntR(c, compression[j], 7 - (j % 8))) }
            for j in 24..<48 { sub[j / 8] |= UInt8(truncatingIfNeeded: bitnumIntR(d, compression[j] - 27, 7 - (j % 8))) }
            schedule[target] = sub
        }
        return schedule
    }

    static func crypt(_ input: [UInt8], _ key: Schedule) -> [UInt8] {
        var (s0, s1) = initialPermutation(input)
        for idx in 0..<15 {
            let t = s1
            s1 = f(s1, key[idx]) ^ s0
            s0 = t
        }
        s0 = f(s1, key[15]) ^ s0
        return inverseIP(s0, s1)
    }

    static func tripleKeySchedule(_ key: [UInt8], decrypt: Bool) -> [Schedule] {
        if decrypt {
            return [keySchedule(Array(key[16..<24]), decrypt: true),
                    keySchedule(Array(key[8..<16]), decrypt: false),
                    keySchedule(Array(key[0..<8]), decrypt: true)]
        }
        return [keySchedule(Array(key[0..<8]), decrypt: false),
                keySchedule(Array(key[8..<16]), decrypt: true),
                keySchedule(Array(key[16..<24]), decrypt: false)]
    }

    static func tripleCrypt(_ block: [UInt8], _ schedules: [Schedule]) -> [UInt8] {
        crypt(crypt(crypt(block, schedules[0]), schedules[1]), schedules[2])
    }
}
