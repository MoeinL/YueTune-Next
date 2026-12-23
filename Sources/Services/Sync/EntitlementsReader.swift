import Foundation

/// Reads the entitlements the running app was signed with, straight from the
/// code signature in its executable. Needed because CloudKit raises an
/// uncatchable exception when the app lacks the iCloud entitlements, which is
/// the normal case for unsigned / sideloaded builds (AltStore and SideStore
/// re-sign without iCloud). Pure Foundation, unit-tested on Linux.
enum EntitlementsReader {
    private static let fatMagic: UInt32 = 0xCAFEBABE
    private static let fatMagic64: UInt32 = 0xCAFEBABF
    private static let machMagic64: UInt32 = 0xFEEDFACF
    private static let machMagic32: UInt32 = 0xFEEDFACE
    private static let lcCodeSignature: UInt32 = 0x1D
    private static let superBlobMagic: UInt32 = 0xFADE0CC0
    private static let entitlementsMagic: UInt32 = 0xFADE7171

    /// Entitlements of the running executable, or `nil` when it is unsigned
    /// or the signature has no entitlements.
    static func current() -> [String: Any]? {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return entitlements(fromExecutable: data)
    }

    static func entitlements(fromExecutable data: Data) -> [String: Any]? {
        guard let xml = entitlementsXML(fromExecutable: data),
              let plist = try? PropertyListSerialization.propertyList(from: xml, options: [], format: nil) else { return nil }
        return plist as? [String: Any]
    }

    /// The XML entitlements blob of the first slice that has one.
    static func entitlementsXML(fromExecutable data: Data) -> Data? {
        let bytes = [UInt8](data.prefix(8))
        guard bytes.count >= 8 else { return nil }
        let magicBE = be32(data, 0)
        if magicBE == fatMagic || magicBE == fatMagic64 {
            let count = Int(be32(data, 4))
            guard count > 0, count < 64 else { return nil }
            let stride = magicBE == fatMagic64 ? 32 : 20
            for i in 0..<count {
                let base = 8 + i * stride
                let offset: Int, size: Int
                if magicBE == fatMagic64 {
                    offset = Int(clamping: be64(data, base + 8)); size = Int(clamping: be64(data, base + 16))
                } else {
                    offset = Int(be32(data, base + 8)); size = Int(be32(data, base + 12))
                }
                guard offset >= 0, size > 0, offset + size <= data.count else { continue }
                if let xml = thinEntitlements(data, start: offset, size: size) { return xml }
            }
            return nil
        }
        return thinEntitlements(data, start: 0, size: data.count)
    }

    private static func thinEntitlements(_ data: Data, start: Int, size: Int) -> Data? {
        guard size >= 32, start + 32 <= data.count else { return nil }
        let magic = le32(data, start)
        let headerSize: Int
        switch magic {
        case machMagic64: headerSize = 32
        case machMagic32: headerSize = 28
        default: return nil
        }
        let ncmds = Int(le32(data, start + 16))
        let sizeofcmds = Int(le32(data, start + 20))
        guard ncmds < 10_000, start + headerSize + sizeofcmds <= data.count else { return nil }
        var cursor = start + headerSize
        for _ in 0..<ncmds {
            guard cursor + 8 <= data.count else { return nil }
            let cmd = le32(data, cursor)
            let cmdsize = Int(le32(data, cursor + 4))
            guard cmdsize >= 8 else { return nil }
            if cmd == lcCodeSignature, cursor + 16 <= data.count {
                let dataoff = Int(le32(data, cursor + 8))
                let datasize = Int(le32(data, cursor + 12))
                let sigStart = start + dataoff
                guard dataoff > 0, datasize > 12, sigStart + datasize <= data.count, dataoff + datasize <= size else { return nil }
                return entitlementsFromSuperBlob(data, start: sigStart, size: datasize)
            }
            cursor += cmdsize
        }
        return nil
    }

    private static func entitlementsFromSuperBlob(_ data: Data, start: Int, size: Int) -> Data? {
        guard be32(data, start) == superBlobMagic else { return nil }
        let count = Int(be32(data, start + 8))
        guard count < 1000, 12 + count * 8 <= size else { return nil }
        for i in 0..<count {
            let offset = Int(be32(data, start + 12 + i * 8 + 4))
            let blob = start + offset
            guard offset + 8 <= size, be32(data, blob) == entitlementsMagic else { continue }
            let length = Int(be32(data, blob + 4))
            guard length > 8, offset + length <= size else { continue }
            return data.subdata(in: (data.startIndex + blob + 8)..<(data.startIndex + blob + length))
        }
        return nil
    }

    private static func byte(_ data: Data, _ i: Int) -> UInt32 {
        guard i >= 0, i < data.count else { return 0 }
        return UInt32(data[data.startIndex + i])
    }

    static func be32(_ data: Data, _ i: Int) -> UInt32 {
        byte(data, i) << 24 | byte(data, i + 1) << 16 | byte(data, i + 2) << 8 | byte(data, i + 3)
    }

    static func le32(_ data: Data, _ i: Int) -> UInt32 {
        byte(data, i) | byte(data, i + 1) << 8 | byte(data, i + 2) << 16 | byte(data, i + 3) << 24
    }

    private static func be64(_ data: Data, _ i: Int) -> UInt64 {
        UInt64(be32(data, i)) << 32 | UInt64(be32(data, i + 4))
    }

    // MARK: iCloud

    static let defaultContainer = "iCloud.com.moeinl.yuetune"

    /// The CloudKit container the signature allows, preferring ours; `nil`
    /// when CloudKit is not entitled (touching CloudKit then would crash).
    static func cloudKitContainer(in entitlements: [String: Any]?, preferred: String = defaultContainer) -> String? {
        guard let entitlements else { return nil }
        let services = entitlements["com.apple.developer.icloud-services"]
        let hasCloudKit: Bool
        if let list = services as? [String] {
            hasCloudKit = list.contains { $0 == "CloudKit" || $0 == "CloudKit-Anonymous" }
        } else if let text = services as? String {
            hasCloudKit = text == "*" || text.contains("CloudKit")
        } else {
            hasCloudKit = false
        }
        guard hasCloudKit,
              let containers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String],
              !containers.isEmpty else { return nil }
        return containers.contains(preferred) ? preferred : containers[0]
    }
}
