import Feedback
import SwiftUI
import UIKit

/// Downsampled cover art for books (`coverKey` in R2) and podcasts (`artworkUrl`), served from
/// `DownloadCenter`'s disk cache with a small in-memory layer so scrolling never decodes twice.
struct CoverArtworkView: View {
    let key: String?
    let downloadCenter: DownloadCenter
    var cornerRadius: CGFloat = Theme.smallCornerRadius
    var placeholderSymbol: String = "book.closed.fill"
    var tint: Color = Theme.audiobookAccent

    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .transition(.opacity)
                } else {
                    placeholder
                }
            }
            .clipShape(.rect(cornerRadius: cornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(Theme.separator, lineWidth: 0.5)
            }
            .task(id: key) { await load() }
            .accessibilityHidden(true)
            .feedback(self)
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: [tint.opacity(0.35), tint.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: placeholderSymbol)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private func load() async {
        guard let key, !key.isEmpty else {
            image = nil
            return
        }
        if let cached = CoverMemoryCache.shared.image(for: key) {
            image = cached
            return
        }
        image = nil
        let url: URL? = if let cached = downloadCenter.cachedCoverURL(for: key) {
            cached
        } else {
            await downloadCenter.fetchCoverIfNeeded(key: key)
        }
        guard let url, !Task.isCancelled else { return }
        let decoded = await Task.detached(priority: .userInitiated) {
            UIImage(contentsOfFile: url.path)?.preparingForDisplay()
        }.value
        guard let decoded, !Task.isCancelled else { return }
        CoverMemoryCache.shared.insert(decoded, for: key)
        withAnimation(.easeOut(duration: 0.15)) { image = decoded }
    }
}

extension CoverArtworkView {
    init(audiobook: Audiobook, downloadCenter: DownloadCenter, cornerRadius: CGFloat = Theme.smallCornerRadius) {
        self.init(key: audiobook.coverKey, downloadCenter: downloadCenter, cornerRadius: cornerRadius)
    }

    init(podcastArtworkUrl: String?, downloadCenter: DownloadCenter, cornerRadius: CGFloat = Theme.smallCornerRadius) {
        self.init(
            key: podcastArtworkUrl, downloadCenter: downloadCenter, cornerRadius: cornerRadius,
            placeholderSymbol: "dot.radiowaves.left.and.right", tint: Theme.podcastAccent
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
