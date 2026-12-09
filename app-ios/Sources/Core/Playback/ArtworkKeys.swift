import Foundation

/// Pure artwork key normalization and cache-first fallback resolution shared by SwiftUI views,
/// `PlayerSession` (Lock Screen / Control Center / Watch), and `DownloadCenter` prefetching.
enum ArtworkKeys {
    /// Decides which artwork key to display immediately from local cache and which keys to fetch online.
    struct Resolution: Equatable, Sendable {
        let immediateKey: String?
        let networkKeys: [String]
    }

    static func validRemoteURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Resolves primary and fallback URLs for an episode, promoting the podcast's artwork when the
    /// episode has none (or an invalid URL) and dropping duplicates.
    static func episodeArtworkURLs(
        episodeArtworkUrl: String?,
        podcastArtworkUrl: String?
    ) -> (primary: URL?, fallback: URL?) {
        let episode = validRemoteURL(episodeArtworkUrl)
        let podcast = validRemoteURL(podcastArtworkUrl)
        guard let episode else { return (podcast, nil) }
        if let podcast, podcast.absoluteString != episode.absoluteString {
            return (episode, podcast)
        }
        return (episode, nil)
    }

    static func forEpisode(episodeArtworkUrl: String?, podcastArtworkUrl: String?) -> [String] {
        let (primary, fallback) = episodeArtworkURLs(
            episodeArtworkUrl: episodeArtworkUrl,
            podcastArtworkUrl: podcastArtworkUrl
        )
        return [primary?.absoluteString, fallback?.absoluteString].compactMap(\.self)
    }

    static func forAudiobook(coverKey: String?) -> [String] {
        ordered([coverKey])
    }

    static func ordered(_ rawKeys: [String?]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for raw in rawKeys {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    static func resolve(
        keys: [String],
        isOnline: Bool,
        isCached: (String) -> Bool
    ) -> Resolution {
        guard !keys.isEmpty else { return Resolution(immediateKey: nil, networkKeys: []) }
        if let index = keys.firstIndex(where: isCached) {
            let upgrades = isOnline && index > 0 ? Array(keys[..<index]) : []
            return Resolution(immediateKey: keys[index], networkKeys: upgrades)
        }
        return Resolution(immediateKey: nil, networkKeys: isOnline ? keys : [])
    }
}
