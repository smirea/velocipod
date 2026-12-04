import Foundation
import Testing
@testable import Core

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
    utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

private func episode(_ id: String, of podcastId: String, publishedAt: Date) -> Episode {
    Episode(id: id, podcastId: podcastId, guid: id, title: id, publishedAt: publishedAt, audioUrl: "https://example.com/\(id).mp3")
}

private func podcast(
    _ id: String,
    pinned: Bool = false,
    lastViewedAt: Date? = nil,
    sortOrder: PodcastSortOrder = .newestFirst
) -> Podcast {
    Podcast(
        id: id,
        feedUrl: "https://example.com/\(id).xml",
        title: id,
        isPinned: pinned,
        lastViewedAt: lastViewedAt,
        overrides: PodcastOverrides(sortOrder: sortOrder)
    )
}

@Suite("Podcasts home")
struct PodcastsHomeTests {
    @Test("Only unfinished episodes inside the recent window count, and pinned shows preview up to three in their sort order")
    func recentWindowAndPinnedPreviewLimit() {
        let now = date(2026, 12, 3)
        let episodes = [
            episode("ep-1", of: "show", publishedAt: date(2026, 12, 2)),
            episode("ep-2", of: "show", publishedAt: date(2026, 11, 20)),
            episode("ep-3", of: "show", publishedAt: date(2026, 10, 15)),
            episode("ep-4", of: "show", publishedAt: date(2026, 9, 10)),
            episode("ep-finished", of: "show", publishedAt: date(2026, 12, 1)),
            episode("ep-archived", of: "show", publishedAt: date(2026, 11, 25)),
            episode("ep-old", of: "show", publishedAt: date(2026, 9, 2)),
            episode("other", of: "other-show", publishedAt: date(2026, 12, 2)),
        ]
        let states = [
            "ep-2": MediaState(id: "ep-2", mediaKind: .episode, positionSeconds: 180),
            "ep-finished": MediaState(id: "ep-finished", mediaKind: .episode, isFinished: true),
            "ep-archived": MediaState(id: "ep-archived", mediaKind: .episode, isArchived: true),
        ]

        let pinned = PodcastsHome.summary(
            for: podcast("show", pinned: true),
            episodes: episodes,
            states: states,
            window: .threeMonths,
            now: now,
            calendar: utc
        )
        #expect(pinned.recentCount == 4)
        #expect(pinned.previewEpisodes.map(\.id) == ["ep-1", "ep-2", "ep-3"])

        let oldestFirst = PodcastsHome.summary(
            for: podcast("show", pinned: true, sortOrder: .oldestFirst),
            episodes: episodes,
            states: states,
            window: .threeMonths,
            now: now,
            calendar: utc
        )
        #expect(oldestFirst.previewEpisodes.map(\.id) == ["ep-4", "ep-3", "ep-2"])

        let unpinned = PodcastsHome.summary(
            for: podcast("show", pinned: false),
            episodes: episodes,
            states: states,
            window: .threeMonths,
            now: now,
            calendar: utc
        )
        #expect(unpinned.recentCount == 4)
        #expect(unpinned.previewEpisodes.isEmpty)
    }

    @Test("Opening a show clears its unread highlight until a newer recent unfinished episode exists")
    func unreadStateClearsOnOpenAndReturnsOnNewEpisode() {
        let now = date(2026, 12, 3, hour: 12)
        let first = episode("ep-1", of: "show", publishedAt: date(2026, 12, 1, hour: 10))
        let futureDated = episode("ep-future", of: "show", publishedAt: date(2026, 12, 3, hour: 15))
        let unseen = podcast("show", lastViewedAt: nil)

        let beforeOpen = PodcastsHome.summary(for: unseen, episodes: [first, futureDated], states: [:], window: .threeMonths, now: now, calendar: utc)
        #expect(beforeOpen.recentCount == 2)
        #expect(beforeOpen.hasUnread == true)

        let mark = PodcastsHome.viewedTimestamp(for: unseen, episodes: [first, futureDated], now: now)
        #expect(mark == futureDated.publishedAt)

        let viewed = podcast("show", lastViewedAt: mark)
        let afterOpen = PodcastsHome.summary(for: viewed, episodes: [first, futureDated], states: [:], window: .threeMonths, now: now, calendar: utc)
        #expect(afterOpen.recentCount == 2)
        #expect(afterOpen.hasUnread == false)
        #expect(PodcastsHome.viewedTimestamp(for: viewed, episodes: [first, futureDated], now: now) == nil)

        let newer = episode("ep-new", of: "show", publishedAt: date(2026, 12, 4, hour: 9))
        let withNewer = PodcastsHome.summary(for: viewed, episodes: [first, futureDated, newer], states: [:], window: .threeMonths, now: date(2026, 12, 4, hour: 10), calendar: utc)
        #expect(withNewer.recentCount == 3)
        #expect(withNewer.hasUnread == true)

        // Finishing the only episode published after lastViewedAt returns the badge to read.
        let finishedNewer = ["ep-new": MediaState(id: "ep-new", mediaKind: .episode, isFinished: true)]
        let afterFinishingNewer = PodcastsHome.summary(for: viewed, episodes: [first, futureDated, newer], states: finishedNewer, window: .threeMonths, now: date(2026, 12, 4, hour: 10), calendar: utc)
        #expect(afterFinishingNewer.recentCount == 2)
        #expect(afterFinishingNewer.hasUnread == false)
    }

    @Test("A show page partitions episodes at the recent window cutoff and preserves sort order inside each half")
    func partitionSplitsRecentAndOlder() {
        let now = date(2026, 12, 3, hour: 12)
        let exactCutoff = date(2026, 9, 3, hour: 12)
        let items = [
            episode("newest", of: "s", publishedAt: date(2026, 12, 1)),
            episode("at-cutoff", of: "s", publishedAt: exactCutoff),
            episode("just-before", of: "s", publishedAt: exactCutoff.addingTimeInterval(-1)),
            episode("ancient", of: "s", publishedAt: date(2025, 1, 1)),
        ]

        let newest = PodcastsHome.partition(items, publishedAt: \.publishedAt, id: \.id, window: .threeMonths, sortOrder: .newestFirst, now: now, calendar: utc)
        #expect(newest.recent.map(\.id) == ["newest", "at-cutoff"])
        #expect(newest.older.map(\.id) == ["just-before", "ancient"])

        let oldest = PodcastsHome.partition(items, publishedAt: \.publishedAt, id: \.id, window: .threeMonths, sortOrder: .oldestFirst, now: now, calendar: utc)
        #expect(oldest.recent.map(\.id) == ["at-cutoff", "newest"])
        #expect(oldest.older.map(\.id) == ["ancient", "just-before"])
    }
}
