import SwiftUI

/// Slowly flowing gradient made from the artwork's dominant colors.
/// Uses `MeshGradient` on iOS 18 / macOS 15 and animated blurred blobs before.
@MainActor
struct FlowingBackground: View {
    var colors: [Color]

    private var palette: [Color] {
        colors.isEmpty ? RGBColor.fallbackPalette.map(\.color) : colors
    }

    var body: some View {
        Group {
            #if compiler(>=6.0)
            if #available(iOS 18.0, macOS 15.0, *) {
                MeshFlowingBackground(colors: palette)
            } else {
                BlobFlowingBackground(colors: palette)
            }
            #else
            BlobFlowingBackground(colors: palette)
            #endif
        }
        .animation(.easeInOut(duration: 1.2), value: colors)
    }
}

#if compiler(>=6.0)
@available(iOS 18.0, macOS 15.0, *)
@MainActor
private struct MeshFlowingBackground: View {
    var colors: [Color]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let t = Float(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
            MeshGradient(
                width: 3,
                height: 3,
                points: Self.points(at: t),
                colors: Self.meshColors(colors),
                smoothsColors: true
            )
        }
        .ignoresSafeArea()
    }

    /// Corners stay fixed; edge midpoints and the centre drift on slow sine waves.
    static func points(at t: Float) -> [SIMD2<Float>] {
        let a: Float = 0.12
        let b: Float = a * 1.4
        let topX: Float = 0.5 + a * sin(t * 0.21)
        let leftY: Float = 0.5 + a * cos(t * 0.17)
        let centerX: Float = 0.5 + b * sin(t * 0.29)
        let centerY: Float = 0.5 + b * cos(t * 0.23)
        let rightY: Float = 0.5 + a * sin(t * 0.19)
        let bottomX: Float = 0.5 + a * cos(t * 0.25)
        return [
            SIMD2<Float>(0, 0), SIMD2<Float>(topX, 0), SIMD2<Float>(1, 0),
            SIMD2<Float>(0, leftY), SIMD2<Float>(centerX, centerY), SIMD2<Float>(1, rightY),
            SIMD2<Float>(0, 1), SIMD2<Float>(bottomX, 1), SIMD2<Float>(1, 1)
        ]
    }

    /// Spreads the palette over the 9 mesh vertices, dominant color in the centre.
    static func meshColors(_ palette: [Color]) -> [Color] {
        let layout = [1, 2, 3, 3, 0, 1, 2, 1, 0]
        return layout.map { palette[$0 % palette.count] }
    }
}
#endif

/// Fallback for iOS 17 / macOS 14: big blurred circles orbiting slowly.
@MainActor
private struct BlobFlowingBackground: View {
    var colors: [Color]

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let size = max(geo.size.width, geo.size.height)
                ZStack {
                    colors[0]
                    ForEach(0..<4, id: \.self) { i in
                        let phase: Double = Double(i) * Double.pi / 2
                        let speed: Double = 0.05 + Double(i) * 0.013
                        let dx: CGFloat = CGFloat(cos(t * speed + phase)) * geo.size.width * 0.28
                        let dy: CGFloat = CGFloat(sin(t * speed * 1.3 + phase)) * geo.size.height * 0.28
                        Circle()
                            .fill(colors[(i + 1) % colors.count])
                            .frame(width: size * 0.75, height: size * 0.75)
                            .offset(x: dx, y: dy)
                            .opacity(0.85)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .blur(radius: size * 0.12)
                .clipped()
            }
        }
        .ignoresSafeArea()
    }
}
