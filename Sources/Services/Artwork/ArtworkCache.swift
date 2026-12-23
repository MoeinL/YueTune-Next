import Foundation
import CoreGraphics
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Loads cached artwork thumbnails from disk with an in-memory cache.
final class ArtworkCache: @unchecked Sendable {
    static let shared = ArtworkCache()

    /// Longest side of the JPEG stored at import time.
    static let storedPixelSize = 800

    private let cache = NSCache<NSString, PlatformImage>()

    private init() {
        cache.countLimit = 300
    }

    /// Stores artwork for `trackID`, downscaled. Returns `true` on success.
    @discardableResult
    func store(_ data: Data, for trackID: UUID) -> Bool {
        let jpeg = ImageDownsampler.jpegData(from: data, maxPixelSize: Self.storedPixelSize) ?? data
        do {
            try jpeg.write(to: AppPaths.artworkURL(for: trackID), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Drops every decoded image (after the files were cleared).
    func purgeMemory() {
        cache.removeAllObjects()
    }

    func remove(for trackID: UUID) {
        try? FileManager.default.removeItem(at: AppPaths.artworkURL(for: trackID))
        for size in [64, 200, 400, Self.storedPixelSize] {
            cache.removeObject(forKey: key(trackID, size))
        }
    }

    /// Returns a decoded image of at most `maxPixelSize`, decoding off the main thread.
    func image(for trackID: UUID, maxPixelSize: Int) async -> PlatformImage? {
        let cacheKey = key(trackID, maxPixelSize)
        if let cached = cache.object(forKey: cacheKey) { return cached }
        // Nonisolated async function: runs off the main actor.
        let url = AppPaths.artworkURL(for: trackID)
        guard let cgImage = ImageDownsampler.cgImage(contentsOf: url, maxPixelSize: maxPixelSize) else { return nil }
        let image = PlatformImage.make(cgImage: cgImage)
        cache.setObject(image, forKey: cacheKey)
        return image
    }

    func cachedImage(for trackID: UUID, maxPixelSize: Int) -> PlatformImage? {
        cache.object(forKey: key(trackID, maxPixelSize))
    }

    /// Raw `CGImage` for color analysis (synchronous; call off the main actor).
    func cgImage(for trackID: UUID, maxPixelSize: Int) -> CGImage? {
        ImageDownsampler.cgImage(contentsOf: AppPaths.artworkURL(for: trackID), maxPixelSize: maxPixelSize)
    }

    private func key(_ id: UUID, _ size: Int) -> NSString {
        "\(id.uuidString)-\(size)" as NSString
    }
}
