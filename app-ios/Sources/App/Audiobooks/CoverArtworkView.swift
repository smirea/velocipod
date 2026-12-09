import SwiftUI
import UIKit

/// Downsampled cover art for books (`coverKey` in R2) and podcasts (`artworkUrl`), served from
/// `DownloadCenter`'s disk cache with a synchronous in-memory hit path and ordered fallback keys
/// (e.g. episode artwork -> podcast show artwork) so scrolling never stalls main and offline playback
/// never falls back to a blank placeholder when show artwork is cached.
struct CoverArtworkView: View {
    let keys: [String]
    let downloadCenter: DownloadCenter
    var cornerRadius: CGFloat = Theme.smallCornerRadius
    var placeholderSymbol: String = "book.closed.fill"
    var tint: Color = Theme.audiobookAccent
    var targetPixels: Int = 240

    @State private var loadedKey: String?
    @State private var loadedPixels = 0
    @State private var loadedImage: UIImage?

    init(
        keys: [String],
        downloadCenter: DownloadCenter,
        cornerRadius: CGFloat = Theme.smallCornerRadius,
        placeholderSymbol: String = "book.closed.fill",
        tint: Color = Theme.audiobookAccent,
        targetPixels: Int = 240
    ) {
        self.keys = ArtworkKeys.ordered(keys)
        self.downloadCenter = downloadCenter
        self.cornerRadius = cornerRadius
        self.placeholderSymbol = placeholderSymbol
        self.tint = tint
        self.targetPixels = targetPixels
    }

    init(
        key: String?,
        fallbackKey: String? = nil,
        downloadCenter: DownloadCenter,
        cornerRadius: CGFloat = Theme.smallCornerRadius,
        placeholderSymbol: String = "book.closed.fill",
        tint: Color = Theme.audiobookAccent,
        targetPixels: Int = 240
    ) {
        self.init(
            keys: ArtworkKeys.ordered([key, fallbackKey]),
            downloadCenter: downloadCenter,
            cornerRadius: cornerRadius,
            placeholderSymbol: placeholderSymbol,
            tint: tint,
            targetPixels: targetPixels
        )
    }

    private struct LoadIdentity: Hashable {
        let keys: [String]
        let targetPixels: Int
        let isOnline: Bool
    }

    private func memoryCacheKey(for key: String) -> String {
        "\(key)#\(targetPixels)"
    }

    private var resolvedImage: UIImage? {
        guard !keys.isEmpty else { return nil }
        if let loadedKey, keys.contains(loadedKey), loadedPixels == targetPixels, let loadedImage {
            if let primary = keys.first, loadedKey != primary,
               let primaryImage = CoverMemoryCache.shared.image(for: memoryCacheKey(for: primary)) {
                return primaryImage
            }
            return loadedImage
        }
        for key in keys {
            if let cached = CoverMemoryCache.shared.image(for: memoryCacheKey(for: key)) {
                return cached
            }
        }
        return nil
    }

    var body: some View {
        let resolved = resolvedImage

        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let resolved {
                    Image(uiImage: resolved)
                        .resizable()
                        .scaledToFill()
                } else {
                    placeholder
                }
            }
            .clipShape(.rect(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Theme.separator, lineWidth: 0.5)
            }
            .task(id: LoadIdentity(keys: keys, targetPixels: targetPixels, isOnline: downloadCenter.isOnline)) {
                await loadIfNeeded()
            }
            .accessibilityHidden(true)
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [tint.opacity(0.35), tint.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: placeholderSymbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private func loadIfNeeded() async {
        guard let primaryKey = keys.first else {
            loadedKey = nil
            loadedPixels = 0
            loadedImage = nil
            return
        }

        if let cachedPrimary = CoverMemoryCache.shared.image(for: memoryCacheKey(for: primaryKey)) {
            if loadedKey != primaryKey || loadedPixels != targetPixels || loadedImage !== cachedPrimary {
                loadedKey = primaryKey
                loadedPixels = targetPixels
                loadedImage = cachedPrimary
            }
            return
        }

        // Check disk cache and decode off the main thread in priority order (e.g. episode art, then podcast art).
        let candidateKeys = keys
        let maxPixels = targetPixels
        let diskHit: (key: String, image: UIImage)? = await Task.detached(priority: .userInitiated) {
            for key in candidateKeys {
                guard !Task.isCancelled else { return nil }
                guard let url = DownloadCenter.cachedCoverURLNonisolated(for: key),
                      let decoded = Self.decodeThumbnail(at: url, maxPixels: maxPixels) else { continue }
                return (key, decoded)
            }
            return nil
        }.value

        guard !Task.isCancelled else { return }

        if let diskHit {
            CoverMemoryCache.shared.insert(diskHit.image, for: memoryCacheKey(for: diskHit.key))
            loadedKey = diskHit.key
            loadedPixels = targetPixels
            loadedImage = diskHit.image
        }

        let resolution = ArtworkKeys.resolve(keys: candidateKeys, isOnline: downloadCenter.isOnline) { key in
            key == diskHit?.key
        }

        for key in resolution.networkKeys {
            guard !Task.isCancelled else { return }
            guard let url = await downloadCenter.fetchCoverIfNeeded(key: key), !Task.isCancelled else { continue }
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodeThumbnail(at: url, maxPixels: maxPixels)
            }.value
            guard let decoded, !Task.isCancelled else { continue }
            CoverMemoryCache.shared.insert(decoded, for: memoryCacheKey(for: key))
            loadedKey = key
            loadedPixels = targetPixels
            loadedImage = decoded
            return
        }

        if diskHit == nil, let current = loadedKey, !candidateKeys.contains(current) {
            loadedKey = nil
            loadedPixels = 0
            loadedImage = nil
        }
    }

    nonisolated private static func decodeThumbnail(at url: URL, maxPixels: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

extension CoverArtworkView {
    init(audiobook: Audiobook, downloadCenter: DownloadCenter, cornerRadius: CGFloat = Theme.smallCornerRadius, targetPixels: Int = 240) {
        self.init(
            keys: ArtworkKeys.forAudiobook(coverKey: audiobook.coverKey),
            downloadCenter: downloadCenter,
            cornerRadius: cornerRadius,
            targetPixels: targetPixels
        )
    }

    init(
        podcastArtworkUrl: String?,
        fallbackArtworkUrl: String? = nil,
        downloadCenter: DownloadCenter,
        cornerRadius: CGFloat = Theme.smallCornerRadius,
        targetPixels: Int = 240
    ) {
        self.init(
            keys: ArtworkKeys.forEpisode(episodeArtworkUrl: podcastArtworkUrl, podcastArtworkUrl: fallbackArtworkUrl),
            downloadCenter: downloadCenter,
            cornerRadius: cornerRadius,
            placeholderSymbol: "dot.radiowaves.left.and.right",
            tint: Theme.podcastAccent,
            targetPixels: targetPixels
        )
    }

    init(
        item: PlayableItem,
        downloadCenter: DownloadCenter,
        cornerRadius: CGFloat = Theme.smallCornerRadius,
        placeholderSymbol: String? = nil,
        targetPixels: Int = 240
    ) {
        let isBook = item.mediaKind == .audiobook
        self.init(
            keys: item.artworkKeys,
            downloadCenter: downloadCenter,
            cornerRadius: cornerRadius,
            placeholderSymbol: placeholderSymbol ?? (isBook ? "book.closed.fill" : "dot.radiowaves.left.and.right"),
            tint: isBook ? Theme.audiobookAccent : Theme.podcastAccent,
            targetPixels: targetPixels
        )
    }
}

@MainActor
private final class CoverMemoryCache {
    static let shared = CoverMemoryCache()
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        return cache
    }()

    func image(for key: String) -> UIImage? { cache.object(forKey: key as NSString) }
    func insert(_ image: UIImage, for key: String) { cache.setObject(image, forKey: key as NSString) }
}
