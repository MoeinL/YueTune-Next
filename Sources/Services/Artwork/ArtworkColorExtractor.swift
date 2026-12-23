import Foundation
import CoreGraphics
import SwiftUI

/// An RGB color in 0...1, Sendable and cheap to compare.
struct RGBColor: Hashable, Sendable {
    var r: Double
    var g: Double
    var b: Double

    var color: Color { Color(red: r, green: g, blue: b) }

    /// Relative luminance (sRGB approximation).
    var luminance: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    var saturation: Double {
        let maxC = max(r, g, b), minC = min(r, g, b)
        return maxC == 0 ? 0 : (maxC - minC) / maxC
    }

    func distanceSquared(to other: RGBColor) -> Double {
        let dr = r - other.r, dg = g - other.g, db = b - other.b
        return dr * dr + dg * dg + db * db
    }

    /// Scales brightness so text on top stays readable.
    func clampedBrightness(min lower: Double, max upper: Double) -> RGBColor {
        let l = luminance
        guard l > 0 else { return RGBColor(r: lower, g: lower, b: lower) }
        let target = Swift.min(Swift.max(l, lower), upper)
        let k = target / l
        return RGBColor(r: Swift.min(r * k, 1), g: Swift.min(g * k, 1), b: Swift.min(b * k, 1))
    }

    static let fallbackPalette: [RGBColor] = [
        RGBColor(r: 0.20, g: 0.18, b: 0.35),
        RGBColor(r: 0.35, g: 0.20, b: 0.40),
        RGBColor(r: 0.15, g: 0.28, b: 0.40),
        RGBColor(r: 0.28, g: 0.15, b: 0.25)
    ]
}

/// Extracts dominant colors from artwork with k-means on a downscaled bitmap.
enum ArtworkColorExtractor {

    private static let cache = PaletteCache()

    /// Dominant colors for the artwork of `trackID`, most common first. Always
    /// returns `count` colors (falls back to a neutral palette).
    static func palette(for trackID: UUID, count: Int = 4) async -> [RGBColor] {
        if let cached = await cache.get(trackID) { return cached }
        // Nonisolated async function: decoding and clustering run off the main actor.
        guard let image = ArtworkCache.shared.cgImage(for: trackID, maxPixelSize: 48) else {
            return RGBColor.fallbackPalette
        }
        let colors = dominantColors(in: image, count: count)
        await cache.set(colors, for: trackID)
        return colors
    }

    /// k-means (k = `count`) over the pixels of `image`, which should already be small.
    static func dominantColors(in image: CGImage, count: Int) -> [RGBColor] {
        let pixels = samplePixels(image)
        guard pixels.count >= count else { return RGBColor.fallbackPalette }

        // Deterministic initialisation: pick evenly spaced pixels after
        // sorting by luminance so the seeds span dark-to-bright.
        let sorted = pixels.sorted { $0.luminance < $1.luminance }
        var centroids: [RGBColor] = []
        let total: Int = sorted.count
        for i in 0..<count {
            let index: Int = (i * 2 + 1) * total / (count * 2)
            centroids.append(sorted[min(total - 1, index)])
        }
        var assignments = [Int](repeating: 0, count: pixels.count)

        for _ in 0..<12 {
            var changed = false
            for (p, pixel) in pixels.enumerated() {
                var best = 0
                var bestDistance = Double.greatestFiniteMagnitude
                for (c, centroid) in centroids.enumerated() {
                    let d = pixel.distanceSquared(to: centroid)
                    if d < bestDistance { bestDistance = d; best = c }
                }
                if assignments[p] != best { assignments[p] = best; changed = true }
            }
            var sums = [RGBColor](repeating: RGBColor(r: 0, g: 0, b: 0), count: count)
            var counts = [Int](repeating: 0, count: count)
            for (p, pixel) in pixels.enumerated() {
                let c = assignments[p]
                sums[c].r += pixel.r; sums[c].g += pixel.g; sums[c].b += pixel.b
                counts[c] += 1
            }
            for c in 0..<count where counts[c] > 0 {
                let n = Double(counts[c])
                centroids[c] = RGBColor(r: sums[c].r / n, g: sums[c].g / n, b: sums[c].b / n)
            }
            if !changed { break }
        }

        var counts = [Int](repeating: 0, count: count)
        for a in assignments { counts[a] += 1 }

        // Rank by population, nudging vivid colors up so the background is not
        // dominated by a flat black or white border.
        let ranked = (0..<count)
            .map { c -> (RGBColor, Double) in
                let color = centroids[c]
                let weight = Double(counts[c]) * (0.6 + color.saturation)
                return (color, weight)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0.clampedBrightness(min: 0.12, max: 0.6) }

        return ranked
    }

    private static func samplePixels(_ image: CGImage) -> [RGBColor] {
        let width = min(image.width, 48)
        let height = min(image.height, 48)
        guard width > 0, height > 0 else { return [] }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }

        var pixels: [RGBColor] = []
        pixels.reserveCapacity(width * height)
        for i in stride(from: 0, to: buffer.count, by: 4) {
            let a = Double(buffer[i + 3]) / 255
            guard a > 0.5 else { continue }
            pixels.append(RGBColor(r: Double(buffer[i]) / 255 / a,
                                   g: Double(buffer[i + 1]) / 255 / a,
                                   b: Double(buffer[i + 2]) / 255 / a))
        }
        return pixels
    }
}

private actor PaletteCache {
    private var storage: [UUID: [RGBColor]] = [:]
    func get(_ id: UUID) -> [RGBColor]? { storage[id] }
    func set(_ colors: [RGBColor], for id: UUID) {
        if storage.count > 200 { storage.removeAll() }
        storage[id] = colors
    }
}
