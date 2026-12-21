import SwiftUI

/// Square artwork for a track, loaded asynchronously from the artwork cache.
@MainActor
struct ArtworkView: View {
    let trackID: UUID?
    var cornerRadius: CGFloat = 6
    /// Decode size in pixels; pick roughly 2–3× the displayed point size.
    var pixelSize: Int = 160

    @State private var image: PlatformImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(platformImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholder
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: TaskKey(trackID: trackID, pixelSize: pixelSize)) {
                await load()
            }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [Color.gray.opacity(0.35), Color.gray.opacity(0.15)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .resizable()
                .scaledToFit()
                .padding(28)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 120, maxHeight: 120)
        }
    }

    private func load() async {
        guard let trackID else {
            image = nil
            return
        }
        if let cached = ArtworkCache.shared.cachedImage(for: trackID, maxPixelSize: pixelSize) {
            image = cached
            return
        }
        image = nil
        if let loaded = await ArtworkCache.shared.image(for: trackID, maxPixelSize: pixelSize) {
            image = loaded
            return
        }
        // Online songs: fetch the plugin's cover into the cache first.
        if RemoteArtwork.url(for: trackID) != nil, await RemoteArtwork.ensure(trackID, url: nil) {
            image = await ArtworkCache.shared.image(for: trackID, maxPixelSize: pixelSize)
        }
    }

    private struct TaskKey: Equatable {
        let trackID: UUID?
        let pixelSize: Int
    }
}
