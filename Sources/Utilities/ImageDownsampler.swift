import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// ImageIO based helpers that work identically on iOS and macOS.
enum ImageDownsampler {

    /// Decodes `data` into a `CGImage` whose longest side is at most `maxPixelSize`.
    static func cgImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as [CFString: Any] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }

    static func cgImage(contentsOf url: URL, maxPixelSize: Int) -> CGImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return cgImage(from: data, maxPixelSize: maxPixelSize)
    }

    /// Re-encodes `data` as a JPEG no larger than `maxPixelSize` on its longest side.
    static func jpegData(from data: Data, maxPixelSize: Int, quality: Double = 0.85) -> Data? {
        guard let image = cgImage(from: data, maxPixelSize: maxPixelSize) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let props = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, props)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
