import Foundation
import Testing
@testable import Core

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private func day(_ n: Double) -> Date { epoch.addingTimeInterval(n * 86_400) }

private func podcast(_ id: String, subscribed: Bool = true, overrides: PodcastOverrides = PodcastOverrides(), since: Date = day(0)) -> Podcast {
    Podcast(id: id, feedUrl: "https://example.com/\(id).xml", title: id, isSubscribed: subscribed, overrides: overrides, createdAt: since)
}

private func episode(_ id: String, of podcastId: String, day n: Double, duration: Double = 1800) -> Episode {
    Episode(id: id, podcastId: podcastId, guid: id, title: id, publishedAt: day(n), durationSeconds: duration, audioUrl: "https://example.com/\(id).mp3")
}

private func downloaded(_ id: String, manual: Bool = false, pinned: Bool = false) -> LocalMedia {
    LocalMedia(mediaId: id, mediaKind: .episode, state: .downloaded, isPinned: pinned, isManualDownload: manual)
}

private func finished(_ id: String, at date: Date) -> MediaState {
    MediaState(id: id, mediaKind: .episode, isFinished: true, finishedAt: date, updatedAt: date)
}

private func byId<T: Identifiable>(_ items: [T]) -> [T.ID: T] {
    Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
}

@Suite("Smart playlists")
struct SmartPlaylistResolverTests {
    let podcasts = [podcast("a"), podcast("b"), podcast("c"), podcast("gone", subscribed: false)]
    let episodes = [
        episode("a1", of: "a", day: 1, duration: 600),
        episode("a2", of: "a", day: 5, duration: 3600),
        episode("b1", of: "b", day: 2, duration: 1200),
        episode("b2", of: "b", day: 6, duration: 300),
        episode("c1", of: "c", day: 4, duration: 2400),
        episode("g1", of: "gone", day: 7),
    ]

    func resolve(_ playlist: Playlist, states: [MediaState] = [], local: [LocalMedia] = []) -> [String] {
        SmartPlaylistResolver.resolve(
            playlist: playlist,
            podcasts: podcasts,
            episodes: episodes,
            audiobooks: [],
            states: byId(states),
            localMedia: byId(local)
        ).map(\.id)
    }

    @Test("Priority podcasts are pinned above other shows in their listed order, with sortOrder inside each group")
    func priorityPinning() {
        let playlist = Playlist(name: "All", sortOrder: .newest, rules: PlaylistRules(priorityPodcastIds: ["c", "a"]))
        #expect(resolve(playlist) == ["c1", "a2", "a1", "b2", "b1"])
    }

    @Test("A smart playlist takes the listed podcasts (or every subscribed one), minus excluded, played, archived, and undownloaded items when asked")
    func filtering() {
        let all = Playlist(name: "All", rules: PlaylistRules(excludedPodcastIds: ["b"]))
        let states = [finished("a2", at: day(5)), MediaState(id: "c1", mediaKind: .episode, isArchived: true)]
        #expect(resolve(all, states: states) == ["a1"])

        let listed = Playlist(name: "Only gone", rules: PlaylistRules(includedPodcastIds: ["gone"]))
        #expect(resolve(listed) == ["g1"])

        let offline = Playlist(name: "Offline", rules: PlaylistRules(downloadedOnly: true, unplayedOnly: false))
        #expect(resolve(offline, states: states, local: [downloaded("a2"), downloaded("b1")]) == ["a2", "b1"])
    }

    @Test("Sort orders arrange by publish date or episode duration")
    func sortOrders() {
        #expect(resolve(Playlist(name: "Old", sortOrder: .oldest)) == ["a1", "b1", "c1", "a2", "b2"])
        #expect(resolve(Playlist(name: "Short", sortOrder: .shortest)) == ["b2", "a1", "b1", "c1", "a2"])
        #expect(resolve(Playlist(name: "Long", sortOrder: .longest)) == ["a2", "c1", "b1", "a1", "b2"])
    }

    @Test("The Queue plays its hand-ordered items exactly, dropping played and unknown ids")
    func queueOrder() {
        let queue = Playlist(id: Playlist.queueID, name: "Queue", kind: .queue, sortOrder: .manual, itemIds: ["b1", "missing", "a2", "c1", "b1"])
        #expect(resolve(queue, states: [finished("a2", at: day(6))]) == ["b1", "c1"])
    }
}

@Suite("Podcast retention")
struct PodcastRetentionPlannerTests {
    let now = day(30)

    func plan(
        podcasts: [Podcast],
        episodes: [Episode],
        states: [MediaState] = [],
        local: [LocalMedia] = [],
        settings: PodcastGlobalSettings = PodcastGlobalSettings(),
        protected: Set<String> = []
    ) -> PodcastRetentionPlan {
        PodcastRetentionPlanner.plan(
            podcasts: podcasts,
            episodes: episodes,
            states: byId(states),
            localMedia: byId(local),
            settings: settings,
            protectedIds: protected,
            now: now
        )
    }

    @Test("Auto-download fetches the newest keep-limit unplayed episodes released since subscribing and evicts older auto-downloads")
    func keepLimit() {
        let show = podcast("a", overrides: PodcastOverrides(keepLimit: .two), since: day(10))
        let episodes = (1...6).map { episode("a\($0)", of: "a", day: Double($0) * 4) }
        let result = plan(
            podcasts: [show],
            episodes: episodes,
            states: [finished("a6", at: now)],
            local: [downloaded("a1"), downloaded("a2"), downloaded("a4")]
        )
        #expect(result.downloads == ["a5"])
        #expect(Set(result.deletions) == ["a1", "a2"])
    }

    @Test("A show subscribed after its newest episode still auto-downloads that one episode, never its back catalog")
    func newestOnSubscribe() {
        let show = podcast("a", overrides: PodcastOverrides(keepLimit: .five), since: day(100))
        let episodes = (1...4).map { episode("a\($0)", of: "a", day: Double($0)) }
        #expect(plan(podcasts: [show], episodes: episodes).downloads == ["a4"])
    }

    @Test("Played downloads are deleted immediately, 24 hours after finishing, or never, per the show's policy")
    func playedPolicies() {
        let episodes = [episode("x", of: "now", day: 1), episode("y", of: "later", day: 1), episode("z", of: "later", day: 2), episode("m", of: "manual", day: 1)]
        let shows = [
            podcast("now", overrides: PodcastOverrides(keepLimit: .all, autoDeletePlayed: .immediately)),
            podcast("later", overrides: PodcastOverrides(keepLimit: .all, autoDeletePlayed: .after24Hours)),
            podcast("manual", overrides: PodcastOverrides(keepLimit: .all, autoDeletePlayed: .manual)),
        ]
        let result = plan(
            podcasts: shows,
            episodes: episodes,
            states: [
                finished("x", at: now),
                finished("y", at: now.addingTimeInterval(-25 * 3600)),
                finished("z", at: now.addingTimeInterval(-23 * 3600)),
                finished("m", at: day(1)),
            ],
            local: episodes.map { downloaded($0.id) }
        )
        #expect(Set(result.deletions) == ["x", "y"])
    }

    @Test("Manual downloads, pinned files, in-progress, and protected episodes are never deleted")
    func protection() {
        let show = podcast("a", subscribed: false, overrides: PodcastOverrides(autoDeletePlayed: .immediately))
        let episodes = (1...5).map { episode("a\($0)", of: "a", day: Double($0)) }
        let result = plan(
            podcasts: [show],
            episodes: episodes,
            states: [
                finished("a1", at: day(1)),
                MediaState(id: "a2", mediaKind: .episode, positionSeconds: 600),
                finished("a3", at: day(3)),
                finished("a4", at: day(4)),
            ],
            local: [downloaded("a1", manual: true), downloaded("a2"), downloaded("a3", pinned: true), downloaded("a4"), downloaded("a5"), downloaded("orphan")],
            protected: ["a4"]
        )
        #expect(Set(result.deletions) == ["a5", "orphan"])
        #expect(result.downloads.isEmpty)
    }
}
