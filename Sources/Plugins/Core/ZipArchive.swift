import Foundation

/// Minimal ZIP reader for `.codaplugin` packages (stored and deflated
/// entries, ZIP64 sizes). Reads the central directory, so archives written
/// with data descriptors work too.
struct ZipArchive {
    struct Entry {
        var path: String
        var method: UInt16
        var compressedSize: Int
        var uncompressedSize: Int
        var localHeaderOffset: Int
        var crc32: UInt32
        var isDirectory: Bool { path.hasSuffix("/") }
    }

    enum ZipError: LocalizedError {
        case notZip
        case corrupt(String)
        case unsupported(String)

        var errorDescription: String? {
            switch self {
            case .notZip: return "不是有效的插件包（.codaplugin 应为 zip 格式）"
            case .corrupt(let m): return "插件包已损坏：\(m)"
            case .unsupported(let m): return "插件包使用了不支持的压缩方式：\(m)"
            }
        }
    }

    let data: Data
    private(set) var entries: [Entry] = []

    init(data: Data) throws {
        self.data = data
        try readCentralDirectory()
    }

    private func u16(_ at: Int) -> Int {
        guard at + 2 <= data.count else { return 0 }
        let s = data.startIndex + at
        return Int(data[s]) | Int(data[s + 1]) << 8
    }

    private func u32(_ at: Int) -> Int {
        guard at + 4 <= data.count else { return 0 }
        let s = data.startIndex + at
        var v = Int(data[s + 3]) << 24
        v |= Int(data[s + 2]) << 16
        v |= Int(data[s + 1]) << 8
        v |= Int(data[s])
        return v
    }

    private func u64(_ at: Int) -> Int {
        let low = UInt64(u32(at))
        let high = UInt64(u32(at + 4)) << 32
        return Int(truncatingIfNeeded: low | high)
    }

    private mutating func readCentralDirectory() throws {
        guard data.count >= 22 else { throw ZipError.notZip }
        // Find the end-of-central-directory record (it may be followed by a comment).
        var eocd = -1
        let lowest = max(0, data.count - 22 - 65535)
        var i = data.count - 22
        while i >= lowest {
            if u32(i) == 0x06054B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notZip }
        var count = u16(eocd + 10)
        var cdOffset = u32(eocd + 16)

        // ZIP64 end of central directory locator.
        if (cdOffset == 0xFFFFFFFF || count == 0xFFFF), eocd >= 20, u32(eocd - 20) == 0x07064B50 {
            let z64 = u64(eocd - 20 + 8)
            if u32(z64) == 0x06064B50 {
                count = u64(z64 + 32)
                cdOffset = u64(z64 + 48)
            }
        }

        var pos = cdOffset
        var result: [Entry] = []
        for _ in 0..<count {
            guard u32(pos) == 0x02014B50 else { throw ZipError.corrupt("中央目录") }
            let flags = u16(pos + 8)
            let method = UInt16(u16(pos + 10))
            let crc = UInt32(truncatingIfNeeded: u32(pos + 16))
            var compressed = u32(pos + 20)
            var uncompressed = u32(pos + 24)
            let nameLen = u16(pos + 28)
            let extraLen = u16(pos + 30)
            let commentLen = u16(pos + 32)
            var localOffset = u32(pos + 42)
            guard pos + 46 + nameLen <= data.count else { throw ZipError.corrupt("文件名") }
            let nameData = data.subdata(in: (data.startIndex + pos + 46)..<(data.startIndex + pos + 46 + nameLen))
            let name: String
            if flags & 0x800 != 0 {
                name = String(decoding: nameData, as: UTF8.self)
            } else {
                name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            }
            // ZIP64 extra field.
            var extra = pos + 46 + nameLen
            let extraEnd = extra + extraLen
            while extra + 4 <= extraEnd {
                let id = u16(extra)
                let size = u16(extra + 2)
                if id == 0x0001 {
                    var p = extra + 4
                    if uncompressed == 0xFFFFFFFF { uncompressed = u64(p); p += 8 }
                    if compressed == 0xFFFFFFFF { compressed = u64(p); p += 8 }
                    if localOffset == 0xFFFFFFFF { localOffset = u64(p) }
                }
                extra += 4 + size
            }
            if flags & 0x1 != 0 { throw ZipError.unsupported("加密的 zip") }
            result.append(Entry(path: name.replacingOccurrences(of: "\\", with: "/"), method: method,
                                compressedSize: compressed, uncompressedSize: uncompressed,
                                localHeaderOffset: localOffset, crc32: crc))
            pos += 46 + nameLen + extraLen + commentLen
        }
        entries = result
    }

    func extract(_ entry: Entry) throws -> Data {
        let header = entry.localHeaderOffset
        guard u32(header) == 0x04034B50 else { throw ZipError.corrupt("本地文件头") }
        let start = header + 30 + u16(header + 26) + u16(header + 28)
        guard start + entry.compressedSize <= data.count else { throw ZipError.corrupt("数据越界") }
        let payload = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + entry.compressedSize))
        let output: Data
        switch entry.method {
        case 0: output = payload
        case 8: output = try Deflate.inflate(payload, format: .raw)
        default: throw ZipError.unsupported("方法 \(entry.method)")
        }
        if Deflate.crc32(output) != entry.crc32 { throw ZipError.corrupt("\(entry.path) 校验失败") }
        return output
    }

    /// Entries that belong in an extracted plugin: no directories, no hidden
    /// files, no macOS resource forks, no absolute or `..` paths.
    var fileEntries: [Entry] {
        entries.filter { e in
            guard !e.isDirectory, !e.path.hasPrefix("/") else { return false }
            let parts = e.path.split(separator: "/")
            if parts.contains("..") { return false }
            if parts.contains(where: { $0.hasPrefix(".") }) { return false }
            if parts.first == "__MACOSX" { return false }
            return true
        }
    }

    /// Extracts all plugin files into `directory`. A single wrapping folder
    /// (zip of the folder instead of its contents) is stripped.
    func extractAll(to directory: URL) throws {
        let files = fileEntries
        var prefix = ""
        if !files.contains(where: { $0.path == "plugin.json" }) {
            let roots = Set(files.compactMap { $0.path.split(separator: "/").first.map(String.init) })
            if roots.count == 1, let root = roots.first, files.contains(where: { $0.path == root + "/plugin.json" }) {
                prefix = root + "/"
            }
        }
        let fm = FileManager.default
        for entry in files {
            guard entry.path.hasPrefix(prefix) else { continue }
            let relative = String(entry.path.dropFirst(prefix.count))
            guard !relative.isEmpty else { continue }
            let target = directory.appendingPathComponent(relative)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try extract(entry).write(to: target)
        }
    }
}
