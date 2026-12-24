import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

extension Color {
    /// `#RRGGBB` / `RRGGBB`.
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

enum PlatformStyle {
    /// Palettes Coda draws for its former built-in platforms when a plugin gives none.
    static let builtIn: [String: [String]] = [
        "netease": ["#FF2600", "#FF8A7A", "#D4142A", "#FFB3AE"],
        "qq": ["#12B86E", "#F5CC1B", "#0B8F72", "#8ED65A"],
        "kugou": ["#1E88FF", "#5AB0FF", "#0B5ED7", "#A8D4FF"],
        "qishui": ["#18A83A", "#9AD03A", "#0B2A1C", "#22B3A0"],
        "bodian": ["#FF4D4F", "#FF7A45", "#FFA940", "#FFC069"],
    ]

    static func colors(for source: PlatformSource?) -> [Color] {
        let hexes = (source?.palette.isEmpty == false ? source!.palette : nil)
            ?? builtIn[source?.id ?? ""]
            ?? ["#E06A93", "#F29BB7", "#B84A73", "#F7C6D6"]
        let colors = hexes.compactMap(Color.init(hex:))
        return colors.count >= 3 ? colors : [.pink, .pink.opacity(0.7), .pink.opacity(0.5)]
    }

    static func cardGradient(for source: PlatformSource?) -> LinearGradient {
        let c = colors(for: source)
        return LinearGradient(colors: [c[1].opacity(0.95), c[0], c[2]], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// A platform's mark: the manifest glyph (SwiftUI `Path` description on a
/// 24×24 grid, or one character), else the short name's first character.
@MainActor
struct SourceMarkView: View {
    let source: PlatformSource?
    var size: CGFloat = 18
    var color: Color = .primary

    var body: some View {
        if let glyph = source?.manifest.mark?.glyph, glyph.count > 2, let path = Path(glyph) {
            path
                .applying(CGAffineTransform(scaleX: size / 24, y: size / 24))
                .fill(color)
                .frame(width: size, height: size)
        } else if source?.manifest.mark?.glyph == nil, source?.id == "netease" {
            NeteaseMark(color: color).frame(width: size, height: size)
        } else if source?.manifest.mark?.glyph == nil, source?.id == "qishui" {
            Image(systemName: "music.note")
                .font(.system(size: size * 0.82, weight: .heavy))
                .foregroundStyle(color)
                .frame(width: size, height: size)
        } else {
            let text = source?.manifest.mark?.glyph.flatMap { $0.count <= 2 ? $0 : nil }
                ?? String(source?.shortName.prefix(1) ?? "?")
            ZStack {
                Circle().stroke(color, lineWidth: max(1, size / 12))
                Text(text)
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(color)
            }
            .frame(width: size, height: size)
        }
    }
}

/// Line mark drawn for 网易云 (its plugin gives no glyph): an open ring with a
/// small inner loop and stem, like a note curled into a circle. Drawn here, not an asset.
struct NeteaseMark: View {
    var color: Color

    var body: some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height)
            let line = max(1.2, s / 11)
            ZStack {
                Circle()
                    .trim(from: 0.12, to: 0.9)
                    .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-60))
                    .padding(line / 2)
                Circle()
                    .stroke(color, lineWidth: line)
                    .frame(width: s * 0.34, height: s * 0.34)
                    .offset(x: -s * 0.02, y: s * 0.06)
                Path { p in
                    p.move(to: CGPoint(x: s * 0.62, y: s * 0.56))
                    p.addCurve(to: CGPoint(x: s * 0.5, y: s * 0.2),
                               control1: CGPoint(x: s * 0.7, y: s * 0.36),
                               control2: CGPoint(x: s * 0.58, y: s * 0.22))
                }
                .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
            }
            .frame(width: s, height: s)
        }
    }
}

/// Round avatar from a URL, with the nickname's first character as fallback.
@MainActor
struct AvatarView: View {
    let url: String?
    let name: String
    var size: CGFloat = 52

    var body: some View {
        ZStack {
            Circle().fill(.white.opacity(0.25))
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.white)
            if let url, let u = URL(string: url) {
                AsyncImage(url: u) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    }
                }
                .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().stroke(.white.opacity(0.7), lineWidth: 2))
    }
}

/// The colored account card of 设置 → 账号管理.
@MainActor
struct AccountCardView: View {
    let account: PluginAccount
    let source: PlatformSource?
    /// For the active account: whether the platform shows in 推荐 / 探索 / 音乐库 (✓) or not (—).
    var shown: Bool? = nil

    var body: some View {
        let hidden = shown == false
        HStack(spacing: 14) {
            AvatarView(url: account.avatarURL, name: account.nickname)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    SourceMarkView(source: source, size: 17, color: .white)
                    Text(source?.name ?? account.sourceID)
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                HStack(spacing: 6) {
                    Circle()
                        .strokeBorder(.white, lineWidth: account.isMember == true ? 0 : 2.5)
                        .background(Circle().fill(account.isMember == true ? Color.green : .clear))
                        .frame(width: 13, height: 13)
                    Text("\(account.nickname) · \(account.membershipTitle)")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let shown {
                ZStack {
                    Circle().fill(.white.opacity(shown ? 1 : 0.22))
                    Image(systemName: shown ? "checkmark" : "minus")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(shown ? Color.accentColor : .white)
                }
                .frame(width: 28, height: 28)
                .accessibilityLabel(shown ? "已显示" : "已隐藏")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous).fill(PlatformStyle.cardGradient(for: source))
                    .saturation(hidden ? 0.25 : 1)
                if hidden {
                    RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.black.opacity(0.35))
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(.white.opacity(0.25), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 3)
        .accessibilityElement(children: .combine)
        .accessibilityHint(shown == nil ? "" : "点按切换是否在推荐和音乐库中显示")
    }
}

/// Status dot for plugin rows.
struct StatusDot: View {
    let state: PluginRunState?
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
    }
    private var color: Color {
        switch state {
        case .running?: return .green
        case .starting?: return .yellow
        case .failed?: return .red
        default: return .gray.opacity(0.5)
        }
    }
}

enum QRCode {
    static func image(for text: String) -> Image? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return Image(decorative: cg, scale: 1).interpolation(.none)
    }

    static func image(base64: String) -> Image? {
        var s = base64
        if let comma = s.firstIndex(of: ","), s.hasPrefix("data:") { s = String(s[s.index(after: comma)...]) }
        guard let bytes = Base64.decode(s) else { return nil }
        #if canImport(UIKit)
        guard let ui = UIImage(data: Data(bytes)) else { return nil }
        return Image(uiImage: ui)
        #else
        guard let ns = NSImage(data: Data(bytes)) else { return nil }
        return Image(nsImage: ns)
        #endif
    }
}

/// Settings-style row with a pink icon.
struct SettingsRowLabel: View {
    let title: String
    let systemImage: String
    var value: String?
    var tinted = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30)
            Text(title)
                .foregroundStyle(tinted ? Color.accentColor : Color.primary)
            Spacer(minLength: 8)
            if let value {
                Text(value).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

extension Int64 {
    var byteText: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) }
}
