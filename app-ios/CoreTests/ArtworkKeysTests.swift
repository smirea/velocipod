import Foundation
import Testing
@testable import Core

@Suite("Artwork resolution and fallback")
struct ArtworkKeysTests {
    private let episodeURL = "https://cdn.example.com/episodes/42.jpg"
    private let podcastURL = "https://cdn.example.com/shows/allin.jpg"

    private func makeEpisodeItem(episodeArt: String?, podcastArt: String?) -> PlayableItem {
        let podcast = Podcast(
            id: "show-1",
            feedUrl: "https://example.com/feed.xml",
            title: "All-In",
            artworkUrl: podcastArt
        )
        let episode = Episode(
            id: "ep-42",
            podcastId: podcast.id,
            guid: "ep-42",
            title: "Episode 42",
            audioUrl: "https://cdn.example.com/ep42.mp3",
            artworkUrl: episodeArt
        )
        return .make(episode: episode, podcast: podcast, state: nil, local: nil, settings: AppSettings())
    }

    @Test("Episode artwork keeps the podcast show artwork as a fallback and drops invalid or duplicate URLs")
    func episodeArtworkPreservesPodcastFallback() {
        let both = makeEpisodeItem(episodeArt: episodeURL, podcastArt: podcastURL)
        #expect(both.artworkKeys == [episodeURL, podcastURL])

        let missingEpisode = makeEpisodeItem(episodeArt: nil, podcastArt: podcastURL)
        #expect(missingEpisode.artworkKeys == [podcastURL])

        let blankEpisode = makeEpisodeItem(episodeArt: "   ", podcastArt: podcastURL)
        #expect(blankEpisode.artworkKeys == [podcastURL])

        let malformedEpisode = makeEpisodeItem(episodeArt: "not-a-url", podcastArt: podcastURL)
        #expect(malformedEpisode.artworkKeys == [podcastURL])

        let duplicate = makeEpisodeItem(episodeArt: " \(podcastURL) ", podcastArt: podcastURL)
        #expect(duplicate.artworkKeys == [podcastURL])
    }

    @Test("Offline resolution picks the highest-priority cached artwork and never schedules network fetches")
    func offlineResolutionUsesCacheAndFallsBackToPodcast() {
        let keys = [episodeURL, podcastURL]

        let episodeCached = ArtworkKeys.resolve(keys: keys, isOnline: false) { $0 == episodeURL || $0 == podcastURL }
        #expect(episodeCached == .init(immediateKey: episodeURL, networkKeys: []))

        let onlyPodcastCached = ArtworkKeys.resolve(keys: keys, isOnline: false) { $0 == podcastURL }
        #expect(onlyPodcastCached == .init(immediateKey: podcastURL, networkKeys: []))

        let noneCached = ArtworkKeys.resolve(keys: keys, isOnline: false) { _ in false }
        #expect(noneCached == .init(immediateKey: nil, networkKeys: []))
    }

    @Test("Online resolution shows cached fallback immediately while upgrading to episode artwork, or fetches in priority order")
    func onlineResolutionUpgradesFallbackAndOrdersFetches() {
        let keys = [episodeURL, podcastURL]

        let primaryCached = ArtworkKeys.resolve(keys: keys, isOnline: true) { $0 == episodeURL }
        #expect(primaryCached == .init(immediateKey: episodeURL, networkKeys: []))

        let fallbackCached = ArtworkKeys.resolve(keys: keys, isOnline: true) { $0 == podcastURL }
        #expect(fallbackCached == .init(immediateKey: podcastURL, networkKeys: [episodeURL]))

        let noneCached = ArtworkKeys.resolve(keys: keys, isOnline: true) { _ in false }
        #expect(noneCached == .init(immediateKey: nil, networkKeys: [episodeURL, podcastURL]))
    }
}
