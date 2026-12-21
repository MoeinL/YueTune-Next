import Foundation

/// DEFLATE (RFC 1951) decoding plus zlib (RFC 1950) and gzip (RFC 1952)
/// framing, in pure Swift so it runs identically on every platform and in
/// unit tests. Compression (`deflate`) uses Apple's Compression framework
/// when available and falls back to stored blocks elsewhere.
enum DeflateError: Error, LocalizedError {
    case corrupt(String)
    var errorDescription: String? {
        switch self { case .corrupt(let m): return "压缩数据损坏：\(m)" }
    }
}

enum Deflate {

    enum Format: String { case zlib, gzip, raw, auto }

    // MARK: Public API

    static func inflate(_ data: Data, format: Format = .auto) throws -> Data {
        let bytes = [UInt8](data)
        #if canImport(Compression)
        if let fast = AppleCompression.inflate(bytes, format: format) { return Data(fast) }
        #endif
        switch format {
        case .raw: return Data(try inflateRaw(bytes, start: 0).output)
        case .zlib: return Data(try unwrapZlib(bytes))
        case .gzip: return Data(try unwrapGzip(bytes))
        case .auto:
            if bytes.count >= 2, bytes[0] == 0x1F, bytes[1] == 0x8B { return Data(try unwrapGzip(bytes)) }
            if bytes.count >= 2, bytes[0] & 0x0F == 8, (UInt16(bytes[0]) << 8 | UInt16(bytes[1])) % 31 == 0 {
                if let z = try? unwrapZlib(bytes) { return Data(z) }
            }
            return Data(try inflateRaw(bytes, start: 0).output)
        }
    }

    static func deflate(_ data: Data, format: Format = .zlib) -> Data {
        let raw = deflateRaw([UInt8](data))
        switch format {
        case .raw, .auto: return Data(raw)
        case .zlib:
            var out: [UInt8] = [0x78, 0x9C]
            out += raw
            out += bigEndian(adler32(data))
            return Data(out)
        case .gzip:
            var out: [UInt8] = [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF]
            out += raw
            out += littleEndian(crc32(data))
            out += littleEndian(UInt32(truncatingIfNeeded: data.count))
            return Data(out)
        }
    }

    static func bigEndian(_ v: UInt32) -> [UInt8] {
        (0..<4).map { i -> UInt8 in UInt8(truncatingIfNeeded: v >> UInt32(24 - 8 * i)) }
    }

    static func littleEndian(_ v: UInt32) -> [UInt8] {
        (0..<4).map { i -> UInt8 in UInt8(truncatingIfNeeded: v >> UInt32(8 * i)) }
    }

    // MARK: Checksums

    private static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crc32(_ data: Data, seed: UInt32 = 0) -> UInt32 {
        var c = seed ^ 0xFFFFFFFF
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for b in buf { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFFFFFF
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            var i = 0
            let n = buf.count
            while i < n {
                let end = min(i + 5552, n)
                while i < end { a &+= UInt32(buf[i]); b &+= a; i += 1 }
                a %= 65521; b %= 65521
            }
        }
        return (b << 16) | a
    }

    // MARK: Framing

    private static func unwrapZlib(_ bytes: [UInt8]) throws -> [UInt8] {
        guard bytes.count >= 2, bytes[0] & 0x0F == 8 else { throw DeflateError.corrupt("zlib 头") }
        var start = 2
        if bytes[1] & 0x20 != 0 { start += 4 } // preset dictionary id (unsupported dictionary, best effort)
        return try inflateRaw(bytes, start: start).output
    }

    private static func unwrapGzip(_ bytes: [UInt8]) throws -> [UInt8] {
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { throw DeflateError.corrupt("gzip 头") }
        let flags = bytes[3]
        var pos = 10
        if flags & 0x04 != 0 {
            guard pos + 2 <= bytes.count else { throw DeflateError.corrupt("gzip extra") }
            pos += 2 + Int(bytes[pos]) + Int(bytes[pos + 1]) << 8
        }
        if flags & 0x08 != 0 { while pos < bytes.count, bytes[pos] != 0 { pos += 1 }; pos += 1 }
        if flags & 0x10 != 0 { while pos < bytes.count, bytes[pos] != 0 { pos += 1 }; pos += 1 }
        if flags & 0x02 != 0 { pos += 2 }
        guard pos < bytes.count else { throw DeflateError.corrupt("gzip 头") }
        var output: [UInt8] = []
        // Concatenated members are decoded one after another.
        while pos < bytes.count {
            let result = try inflateRaw(bytes, start: pos)
            output += result.output
            pos = result.end + 8
            guard pos + 10 <= bytes.count, bytes[pos] == 0x1F, bytes[pos + 1] == 0x8B else { break }
            var next = pos + 10
            let f = bytes[pos + 3]
            if f & 0x04 != 0 { next += 2 + Int(bytes[next]) + Int(bytes[next + 1]) << 8 }
            if f & 0x08 != 0 { while next < bytes.count, bytes[next] != 0 { next += 1 }; next += 1 }
            if f & 0x10 != 0 { while next < bytes.count, bytes[next] != 0 { next += 1 }; next += 1 }
            if f & 0x02 != 0 { next += 2 }
            pos = next
        }
        return output
    }

    // MARK: Raw deflate encoder

    private static func deflateRaw(_ bytes: [UInt8]) -> [UInt8] {
        #if canImport(Compression)
        if let compressed = AppleCompression.deflate(bytes) { return compressed }
        #endif
        return storedBlocks(bytes)
    }

    /// Valid DEFLATE made of uncompressed blocks.
    static func storedBlocks(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + bytes.count / 65535 * 5 + 5)
        var pos = 0
        repeat {
            let len = min(65535, bytes.count - pos)
            let final: UInt8 = pos + len >= bytes.count ? 1 : 0
            out.append(final)
            let inverted = ~len
            out.append(UInt8(truncatingIfNeeded: len))
            out.append(UInt8(truncatingIfNeeded: len >> 8))
            out.append(UInt8(truncatingIfNeeded: inverted))
            out.append(UInt8(truncatingIfNeeded: inverted >> 8))
            out += bytes[pos..<(pos + len)]
            pos += len
        } while pos < bytes.count
        return out
    }

    // MARK: Raw deflate decoder

    private struct Huffman {
        var counts = [UInt16](repeating: 0, count: 16)
        var symbols: [UInt16]

        init(lengths: [UInt8]) {
            symbols = [UInt16](repeating: 0, count: lengths.count)
            for l in lengths { counts[Int(l)] += 1 }
            counts[0] = 0
            var offs = [UInt16](repeating: 0, count: 16)
            for i in 1..<16 { offs[i] = offs[i - 1] + counts[i - 1] }
            for (sym, l) in lengths.enumerated() where l != 0 {
                symbols[Int(offs[Int(l)])] = UInt16(sym)
                offs[Int(l)] += 1
            }
        }
    }

    private static let lengthBase: [Int] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra: [Int] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase: [Int] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577]
    private static let distExtra: [Int] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let codeLengthOrder: [Int] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    private static let fixedLit: Huffman = {
        var l = [UInt8](repeating: 8, count: 288)
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        return Huffman(lengths: l)
    }()
    private static let fixedDist = Huffman(lengths: [UInt8](repeating: 5, count: 30))

    private struct BitReader {
        let bytes: UnsafeBufferPointer<UInt8>
        var pos: Int
        var bitBuf: UInt32 = 0
        var bitCount: Int = 0

        mutating func need(_ n: Int) throws {
            while bitCount < n {
                guard pos < bytes.count else { throw DeflateError.corrupt("数据提前结束") }
                bitBuf |= UInt32(bytes[pos]) << UInt32(bitCount)
                pos += 1
                bitCount += 8
            }
        }

        mutating func bits(_ n: Int) throws -> Int {
            if n == 0 { return 0 }
            try need(n)
            let v = Int(bitBuf & ((1 << UInt32(n)) - 1))
            bitBuf >>= UInt32(n)
            bitCount -= n
            return v
        }

        mutating func alignToByte() {
            bitBuf = 0
            bitCount = 0
        }

        mutating func decode(_ h: Huffman) throws -> Int {
            var code = 0, first = 0, index = 0
            for len in 1..<16 {
                code |= try bits(1)
                let count = Int(h.counts[len])
                if code - count < first { return Int(h.symbols[index + (code - first)]) }
                index += count
                first += count
                first <<= 1
                code <<= 1
            }
            throw DeflateError.corrupt("哈夫曼编码无效")
        }
    }

    /// Decodes a raw DEFLATE stream starting at `start`; returns the output and the
    /// index just past the last consumed byte.
    static func inflateRaw(_ bytes: [UInt8], start: Int) throws -> (output: [UInt8], end: Int) {
        var out: [UInt8] = []
        out.reserveCapacity(max(bytes.count * 4, 1024))
        let end: Int = try bytes.withUnsafeBufferPointer { buf in
            var r = BitReader(bytes: buf, pos: start)
            var final = 0
            repeat {
                final = try r.bits(1)
                let type = try r.bits(2)
                switch type {
                case 0:
                    // Unused bits of the current byte are dropped; whole bytes
                    // still in the bit buffer are given back.
                    r.pos -= r.bitCount / 8
                    r.alignToByte()
                    guard r.pos + 4 <= buf.count else { throw DeflateError.corrupt("存储块头") }
                    let len = Int(buf[r.pos]) | Int(buf[r.pos + 1]) << 8
                    r.pos += 4
                    guard r.pos + len <= buf.count else { throw DeflateError.corrupt("存储块长度") }
                    out.append(contentsOf: UnsafeBufferPointer(rebasing: buf[r.pos..<(r.pos + len)]))
                    r.pos += len
                case 1:
                    try inflateBlock(&r, &out, lit: fixedLit, dist: fixedDist)
                case 2:
                    let hlit = try r.bits(5) + 257
                    let hdist = try r.bits(5) + 1
                    let hclen = try r.bits(4) + 4
                    var clLengths = [UInt8](repeating: 0, count: 19)
                    for i in 0..<hclen { clLengths[codeLengthOrder[i]] = UInt8(try r.bits(3)) }
                    let clHuff = Huffman(lengths: clLengths)
                    var lengths = [UInt8](repeating: 0, count: hlit + hdist)
                    var i = 0
                    while i < hlit + hdist {
                        let sym = try r.decode(clHuff)
                        if sym < 16 {
                            lengths[i] = UInt8(sym); i += 1
                        } else {
                            var repeatValue: UInt8 = 0
                            var count = 0
                            if sym == 16 {
                                guard i > 0 else { throw DeflateError.corrupt("重复长度") }
                                repeatValue = lengths[i - 1]
                                count = 3 + (try r.bits(2))
                            } else if sym == 17 {
                                count = 3 + (try r.bits(3))
                            } else {
                                count = 11 + (try r.bits(7))
                            }
                            guard i + count <= hlit + hdist else { throw DeflateError.corrupt("长度表溢出") }
                            for _ in 0..<count { lengths[i] = repeatValue; i += 1 }
                        }
                    }
                    let lit = Huffman(lengths: Array(lengths[0..<hlit]))
                    let dist = Huffman(lengths: Array(lengths[hlit...]))
                    try inflateBlock(&r, &out, lit: lit, dist: dist)
                default:
                    throw DeflateError.corrupt("块类型无效")
                }
            } while final == 0
            return r.pos - r.bitCount / 8
        }
        return (out, end)
    }

    private static func inflateBlock(_ r: inout BitReader, _ out: inout [UInt8], lit: Huffman, dist: Huffman) throws {
        while true {
            let sym = try r.decode(lit)
            if sym < 256 {
                out.append(UInt8(sym))
            } else if sym == 256 {
                return
            } else {
                let li = sym - 257
                guard li < 29 else { throw DeflateError.corrupt("长度符号") }
                let length = lengthBase[li] + (try r.bits(lengthExtra[li]))
                let di = try r.decode(dist)
                guard di < 30 else { throw DeflateError.corrupt("距离符号") }
                let distance = distBase[di] + (try r.bits(distExtra[di]))
                guard distance <= out.count else { throw DeflateError.corrupt("距离越界") }
                let from = out.count - distance
                if distance >= length {
                    out.append(contentsOf: out[from..<(from + length)])
                } else {
                    for k in 0..<length { out.append(out[from + k]) }
                }
            }
        }
    }
}

#if canImport(Compression)
import Compression

enum AppleCompression {
    /// Raw DEFLATE via `COMPRESSION_ZLIB` (which is headerless DEFLATE).
    static func deflate(_ bytes: [UInt8]) -> [UInt8]? {
        if bytes.isEmpty { return Deflate.storedBlocks(bytes) }
        let capacity = bytes.count + bytes.count / 2 + 1024
        var dst = [UInt8](repeating: 0, count: capacity)
        let n = bytes.withUnsafeBufferPointer { src in
            dst.withUnsafeMutableBufferPointer { d in
                compression_encode_buffer(d.baseAddress!, capacity, src.baseAddress!, bytes.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return nil }
        return Array(dst[0..<n])
    }

    /// Fast path for inflating with the system decoder. Returns `nil` (so the
    /// pure-Swift decoder runs) for anything unusual.
    static func inflate(_ bytes: [UInt8], format: Deflate.Format) -> [UInt8]? {
        var start = 0
        var effective = format
        if effective == .auto {
            if bytes.count >= 2, bytes[0] == 0x1F, bytes[1] == 0x8B { effective = .gzip }
            else if bytes.count >= 2, bytes[0] & 0x0F == 8, (UInt16(bytes[0]) << 8 | UInt16(bytes[1])) % 31 == 0 { effective = .zlib }
            else { effective = .raw }
        }
        switch effective {
        case .zlib:
            guard bytes.count > 2, bytes[1] & 0x20 == 0 else { return nil }
            start = 2
        case .gzip:
            guard bytes.count > 18, bytes[3] == 0 else { return nil } // only plain headers
            start = 10
        default:
            start = 0
        }
        guard start < bytes.count else { return nil }
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(streamPointer) }
        let chunk = 64 * 1024
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { dst.deallocate() }
        var output = [UInt8]()
        output.reserveCapacity(bytes.count * 4)
        let ok: Bool = bytes.withUnsafeBufferPointer { src -> Bool in
            streamPointer.pointee.src_ptr = src.baseAddress! + start
            streamPointer.pointee.src_size = bytes.count - start
            while true {
                streamPointer.pointee.dst_ptr = dst
                streamPointer.pointee.dst_size = chunk
                let status = compression_stream_process(streamPointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - streamPointer.pointee.dst_size
                if produced > 0 { output.append(contentsOf: UnsafeBufferPointer(start: dst, count: produced)) }
                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && streamPointer.pointee.src_size == 0 { return false }
                    continue
                case COMPRESSION_STATUS_END: return true
                default: return false
                }
            }
        }
        return ok ? output : nil
    }
}
#endif
