import Foundation

/// 汽水音乐 encrypted streams: the `encryption: { scheme: 'qishui', key: play_auth }`
/// scheme. The file is an MP4 with Common Encryption (`enca` sample entry,
/// `senc` per-sample IVs, AES-128-CTR); `play_auth` (a.k.a. `spade_a`)
/// decodes to the 16-byte AES key.
enum QishuiError: LocalizedError {
    case invalidPlayAuth
    case notMP4(String)
    var errorDescription: String? {
        switch self {
        case .invalidPlayAuth: return "汽水音乐的播放密钥无效"
        case .notMP4(let m): return "汽水音乐音频格式无法识别（\(m)）"
        }
    }
}

enum QishuiDecryptor {

    /// AES-128-CTR (big-endian 128-bit counter) over `data`.
    typealias CTR = (_ key: [UInt8], _ iv: [UInt8], _ data: [UInt8]) throws -> [UInt8]

    // MARK: play_auth → key

    static func key(fromPlayAuth playAuth: String) throws -> [UInt8] {
        let trimmed = playAuth.trimmingCharacters(in: .whitespacesAndNewlines)
        // Already a hex key.
        if trimmed.count == 32, let hex = Hex.decode(trimmed) { return hex }
        guard let bytes = Base64.decode(trimmed), bytes.count >= 3 else { throw QishuiError.invalidPlayAuth }
        let padding = Int(bytes[0] ^ bytes[1] ^ bytes[2]) - 48
        guard padding >= 0, bytes.count >= padding + 2 else { throw QishuiError.invalidPlayAuth }
        let inner = Array(bytes[1..<(bytes.count - padding)])
        let decoded = spadeInner(inner)
        guard !decoded.isEmpty else { throw QishuiError.invalidPlayAuth }
        let skip = Int(base36(decoded[0]))
        let end = 1 + (bytes.count - padding - 2) - skip
        guard end >= 1, end <= decoded.count else { throw QishuiError.invalidPlayAuth }
        let text = String(decoding: decoded[1..<end], as: UTF8.self)
        guard text.count == 32, let key = Hex.decode(text) else { throw QishuiError.invalidPlayAuth }
        return key
    }

    static func spadeInner(_ bytes: [UInt8]) -> [UInt8] {
        let buff: [UInt8] = [0xFA, 0x55] + bytes
        return bytes.indices.map { i in
            var v = Int(bytes[i] ^ buff[i]) - (i.nonzeroBitCount) - 21
            while v < 0 { v += 255 }
            return UInt8(truncatingIfNeeded: v)
        }
    }

    static func base36(_ c: UInt8) -> UInt8 {
        switch c {
        case 48...57: return c - 48
        case 97...122: return c - 97 + 10
        default: return 0xFF
        }
    }

    // MARK: MP4 parsing

    struct Box {
        var type: String
        var start: Int
        var header: Int
        var size: Int
        var contentStart: Int { start + header }
        var end: Int { start + size }
    }

    static func boxes(_ d: [UInt8], from: Int, to: Int) -> [Box] {
        var result: [Box] = []
        var pos = from
        while pos + 8 <= to {
            var size = Int(be32(d, pos))
            var header = 8
            if size == 1 {
                guard pos + 16 <= to else { break }
                size = Int(truncatingIfNeeded: UInt64(be32(d, pos + 8)) << 32 | UInt64(be32(d, pos + 12)))
                header = 16
            } else if size == 0 {
                size = to - pos
            }
            guard size >= header, pos + size <= to else { break }
            let type = String(decoding: d[(pos + 4)..<(pos + 8)], as: UTF8.self)
            result.append(Box(type: type, start: pos, header: header, size: size))
            pos += size
        }
        return result
    }

    static func child(_ d: [UInt8], _ box: Box, _ type: String, skip: Int = 0) -> Box? {
        boxes(d, from: box.contentStart + skip, to: box.end).first { $0.type == type }
    }

    /// Depth-first search through container boxes, including sample entries.
    static func findDeep(_ d: [UInt8], _ type: String, in box: Box) -> Box? {
        let skip: Int
        switch box.type {
        case "stsd": skip = 8
        case "enca", "mp4a", "fLaC", "alac", "Opus", "ec-3", "ac-3": skip = 28
        case "encv", "avc1", "hvc1": skip = 78
        case "senc", "tenc", "stsz", "stco", "co64", "stsc", "mdat", "frma", "schm", "saio", "saiz": return nil
        default: skip = 0
        }
        for c in boxes(d, from: box.contentStart + skip, to: box.end) {
            if c.type == type { return c }
            if let found = findDeep(d, type, in: c) { return found }
        }
        return nil
    }

    static func be32(_ d: [UInt8], _ p: Int) -> UInt32 {
        UInt32(d[p]) << 24 | UInt32(d[p + 1]) << 16 | UInt32(d[p + 2]) << 8 | UInt32(d[p + 3])
    }

    static func be64(_ d: [UInt8], _ p: Int) -> UInt64 {
        UInt64(be32(d, p)) << 32 | UInt64(be32(d, p + 4))
    }

    struct SencSample {
        var iv: [UInt8]
        var subsamples: [(clear: Int, encrypted: Int)]
    }

    static func parseSenc(_ d: [UInt8], _ box: Box, ivSize: Int) -> [SencSample] {
        let p0 = box.contentStart
        guard box.end - p0 >= 8 else { return [] }
        let flags = be32(d, p0) & 0x00FF_FFFF
        let hasSub = flags & 0x2 != 0
        let count = Int(be32(d, p0 + 4))
        var p = p0 + 8
        var out: [SencSample] = []
        out.reserveCapacity(min(count, 1 << 20))
        for _ in 0..<count {
            guard p + ivSize <= box.end else { break }
            var sample = SencSample(iv: Array(d[p..<(p + ivSize)]), subsamples: [])
            p += ivSize
            if hasSub {
                guard p + 2 <= box.end else { break }
                let n = Int(d[p]) << 8 | Int(d[p + 1])
                p += 2
                guard p + n * 6 <= box.end else { break }
                for _ in 0..<n {
                    let clear = Int(d[p]) << 8 | Int(d[p + 1])
                    let enc = Int(be32(d, p + 2))
                    sample.subsamples.append((clear, enc))
                    p += 6
                }
            }
            out.append(sample)
        }
        return out
    }

    static func sampleSizes(_ d: [UInt8], _ stsz: Box) -> [Int] {
        let p = stsz.contentStart
        let fixed = Int(be32(d, p + 4))
        let count = Int(be32(d, p + 8))
        if fixed != 0 { return Array(repeating: fixed, count: min(count, 1 << 22)) }
        let available = (stsz.end - p - 12) / 4
        return (0..<min(count, available)).map { Int(be32(d, p + 12 + $0 * 4)) }
    }

    /// Absolute file offsets of each sample from `stsc` + `stco`/`co64`.
    static func sampleOffsets(_ d: [UInt8], stbl: Box, sizes: [Int]) -> [Int]? {
        guard let stsc = child(d, stbl, "stsc") else { return nil }
        var chunkOffsets: [Int] = []
        if let stco = child(d, stbl, "stco") {
            let n = Int(be32(d, stco.contentStart + 4))
            chunkOffsets = (0..<n).compactMap { i in
                let p = stco.contentStart + 8 + i * 4
                return p + 4 <= stco.end ? Int(be32(d, p)) : nil
            }
        } else if let co64 = child(d, stbl, "co64") {
            let n = Int(be32(d, co64.contentStart + 4))
            chunkOffsets = (0..<n).compactMap { i in
                let p = co64.contentStart + 8 + i * 8
                return p + 8 <= co64.end ? Int(truncatingIfNeeded: be64(d, p)) : nil
            }
        } else {
            return nil
        }
        let entryCount = Int(be32(d, stsc.contentStart + 4))
        var entries: [(first: Int, perChunk: Int)] = []
        for i in 0..<entryCount {
            let p = stsc.contentStart + 8 + i * 12
            guard p + 12 <= stsc.end else { break }
            entries.append((Int(be32(d, p)), Int(be32(d, p + 4))))
        }
        guard !entries.isEmpty else { return nil }
        var offsets: [Int] = []
        offsets.reserveCapacity(sizes.count)
        var sample = 0
        for (chunkIndex, chunkStart) in chunkOffsets.enumerated() {
            let chunkNumber = chunkIndex + 1
            let entry = entries.last { $0.first <= chunkNumber } ?? entries[0]
            var pos = chunkStart
            for _ in 0..<entry.perChunk where sample < sizes.count {
                offsets.append(pos)
                pos += sizes[sample]
                sample += 1
            }
            if sample >= sizes.count { break }
        }
        return offsets.count == sizes.count ? offsets : nil
    }

    // MARK: Decryption

    /// Decrypts every encrypted track of the MP4 in `data` in place and
    /// rewrites the protection boxes so the file plays as plain MP4.
    static func decrypt(_ input: [UInt8], key: [UInt8], ctr: CTR) throws -> [UInt8] {
        var d = input
        let top = boxes(d, from: 0, to: d.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw QishuiError.notMP4("缺少 moov") }
        let mdat = top.first(where: { $0.type == "mdat" })
        var decryptedAny = false

        for trak in boxes(d, from: moov.contentStart, to: moov.end) where trak.type == "trak" {
            guard let mdia = child(d, trak, "mdia"), let minf = child(d, mdia, "minf"),
                  let stbl = child(d, minf, "stbl"), let stsz = child(d, stbl, "stsz") else { continue }
            guard let senc = findDeep(d, "senc", in: stbl) ?? findDeep(d, "senc", in: trak) else { continue }
            var ivSize = 8
            if let tenc = findDeep(d, "tenc", in: stbl), tenc.end - tenc.contentStart >= 8 {
                let s = Int(d[tenc.contentStart + 7])
                if s == 8 || s == 16 { ivSize = s }
            }
            let samples = parseSenc(d, senc, ivSize: ivSize)
            let sizes = sampleSizes(d, stsz)
            var offsets = sampleOffsets(d, stbl: stbl, sizes: sizes)
            if offsets == nil, let mdat {
                // Single-track files: samples lie back to back in mdat.
                var pos = mdat.contentStart
                offsets = sizes.map { size in defer { pos += size }; return pos }
            }
            guard let offsets else { continue }

            for (index, size) in sizes.enumerated() where index < samples.count {
                let start = offsets[index]
                guard start >= 0, start + size <= d.count else { break }
                let sample = samples[index]
                var iv = [UInt8](repeating: 0, count: 16)
                for (i, b) in sample.iv.prefix(16).enumerated() { iv[i] = b }
                if sample.subsamples.isEmpty {
                    let plain = try ctr(key, iv, Array(d[start..<(start + size)]))
                    d.replaceSubrange(start..<(start + size), with: plain)
                } else {
                    // The keystream runs on across the encrypted ranges of one sample.
                    var ranges: [Range<Int>] = []
                    var pos = start
                    let end = start + size
                    for sub in sample.subsamples {
                        pos = min(end, pos + sub.clear)
                        let e = min(end, pos + sub.encrypted)
                        if e > pos { ranges.append(pos..<e) }
                        pos = e
                        if pos >= end { break }
                    }
                    var joined: [UInt8] = []
                    for r in ranges { joined += d[r] }
                    let plain = try ctr(key, iv, joined)
                    var cursor = 0
                    for r in ranges {
                        d.replaceSubrange(r, with: plain[cursor..<(cursor + r.count)])
                        cursor += r.count
                    }
                }
            }
            decryptedAny = true
            unprotect(&d, stbl: stbl)
        }
        guard decryptedAny else { throw QishuiError.notMP4("没有找到加密信息") }
        return d
    }

    /// `enca` → original format (from `frma`), and protection boxes → `free`.
    static func unprotect(_ d: inout [UInt8], stbl: Box) {
        guard let stsd = boxes(d, from: stbl.contentStart, to: stbl.end).first(where: { $0.type == "stsd" }) else { return }
        for entry in boxes(d, from: stsd.contentStart + 8, to: stsd.end) where entry.type == "enca" || entry.type == "encv" {
            var original: [UInt8] = entry.type == "enca" ? Array("mp4a".utf8) : Array("avc1".utf8)
            let skip = entry.type == "enca" ? 28 : 78
            for c in boxes(d, from: entry.contentStart + skip, to: entry.end) where c.type == "sinf" {
                if let frma = boxes(d, from: c.contentStart, to: c.end).first(where: { $0.type == "frma" }),
                   frma.end - frma.contentStart >= 4 {
                    original = Array(d[frma.contentStart..<(frma.contentStart + 4)])
                }
                rename(&d, c, "free")
            }
            d.replaceSubrange((entry.start + 4)..<(entry.start + 8), with: original)
        }
        for c in boxes(d, from: stbl.contentStart, to: stbl.end) where ["senc", "saio", "saiz", "sbgp", "sgpd"].contains(c.type) {
            if c.type == "sbgp" || c.type == "sgpd" {
                // Only the CENC sample groups ('seig').
                guard c.end - c.contentStart >= 8,
                      String(decoding: d[(c.contentStart + 4)..<(c.contentStart + 8)], as: UTF8.self) == "seig" else { continue }
            }
            rename(&d, c, "free")
        }
    }

    private static func rename(_ d: inout [UInt8], _ box: Box, _ type: String) {
        d.replaceSubrange((box.start + 4)..<(box.start + 8), with: Array(type.utf8))
    }

    /// Picks the file extension of the decrypted stream.
    static func fileExtension(of d: [UInt8]) -> String {
        if let moov = boxes(d, from: 0, to: d.count).first(where: { $0.type == "moov" }),
           findDeep(d, "fLaC", in: moov) != nil { return "m4a" }
        return "m4a"
    }
}

enum Hex {
    static func decode(_ text: String) -> [UInt8]? {
        let chars = Array(text.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    static func encode(_ bytes: [UInt8], uppercase: Bool = false) -> String {
        let digits = Array((uppercase ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0xF)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
