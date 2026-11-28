import SwiftUI
import UIKit

/// Downsampled cover art for books (`coverKey` in R2) and podcasts (`artworkUrl`), served from
/// `DownloadCenter`'s disk cache with a synchronous in-memory hit path so scrolling never stalls main.
struct CoverArtworkView: View {
    let key: String?
    let downloadCenter: DownloadCenter
    var cornerRadius: CGFloat = Theme.smallCornerRadius
    var placeholderSymbol: String = "book.closed.fill"
    var tint: Color = Theme.audiobookAccent
    var targetPixels: Int = 240

    @State private var loadedKey: String?
    @State private var loadedImage: UIImage?

    private var cacheKey: String? {
        guard let key, !key.isEmpty else { return nil }
        return "\(key)#\(targetPixels)"
    }

    var body: some View {
        let resolved: UIImage? = if let cacheKey {
            loadedKey == cacheKey ? loadedImage : CoverMemoryCache.shared.image(for: cacheKey)
        } else {
            nil
        }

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
            .task(id: cacheKey) { await loadIfNeeded() }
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
        guard let key, !key.isEmpty, let cacheKey else {
            loadedKey = nil
            loadedImage = nil
            return
        }
        if let cached = CoverMemoryCache.shared.image(for: cacheKey) {
            if loadedKey != cacheKey || loadedImage !== cached {
                loadedKey = cacheKey
                loadedImage = cached
            }
            return
        }

        // Check disk cache and decode off the main thread so fast scrolling never performs filesystem I/O on main.
        let maxPixels = targetPixels
        if let decoded = await Task.detached(priority: .userInitiated, operation: { () -> UIImage? in
            guard let url = DownloadCenter.cachedCoverURLNonisolated(for: key) else { return nil }
            return Self.decodeThumbnail(at: url, maxPixels: maxPixels)
        }).value {
            guard !Task.isCancelled else { return }
            CoverMemoryCache.shared.insert(decoded, for: cacheKey)
            loadedKey = cacheKey
            loadedImage = decoded
            return
        }

        guard !Task.isCancelled else { return }
        guard let url = await downloadCenter.fetchCoverIfNeeded(key: key), !Task.isCancelled else { return }
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decodeThumbnail(at: url, maxPixels: maxPixels)
        }.value
        guard let decoded, !Task.isCancelled else { return }
        CoverMemoryCache.shared.insert(decoded, for: cacheKey)
        loadedKey = cacheKey
        loadedImage = decoded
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
        self.init(key: audiobook.coverKey, downloadCenter: downloadCenter, cornerRadius: cornerRadius, targetPixels: targetPixels)
    }

    init(podcastArtworkUrl: String?, downloadCenter: DownloadCenter, cornerRadius: CGFloat = Theme.smallCornerRadius, targetPixels: Int = 240) {
        self.init(
            key: podcastArtworkUrl, downloadCenter: downloadCenter, cornerRadius: cornerRadius,
            placeholderSymbol: "dot.radiowaves.left.and.right", tint: Theme.podcastAccent, targetPixels: targetPixels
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
