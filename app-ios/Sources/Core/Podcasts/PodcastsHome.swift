import Foundation

/// Selection, partitioning, and read-state rules for the Podcasts tab and show pages.
enum PodcastsHome {
    static let pinnedEpisodeLimit = 3

    struct ShowSummary: Identifiable, Equatable, Sendable {
        let podcast: Podcast
        let recentUnplayed: [Episode]
        let previewEpisodes: [Episode]
        let latestRecentPublishedAt: Date?
        let hasUnread: Bool

        var id: String { podcast.id }
        var recentCount: Int { recentUnplayed.count }
    }

    struct Partition<Item>: Equatable where Item: Equatable {
        let recent: [Item]
        let older: [Item]
    }

    static func isUnfinished(_ episodeId: String, states: [String: MediaState]) -> Bool {
        let state = states[episodeId]
        return state?.isFinished != true && state?.isArchived != true
    }

    /// Summarizes one show for the Podcasts tab using only unfinished episodes inside `window`.
    static func summary(
        for podcast: Podcast,
        episodes: [Episode],
        states: [String: MediaState],
        window: RecentEpisodeWindow,
        now: Date,
        calendar: Calendar = .current
    ) -> ShowSummary {
        let cutoff = window.cutoff(from: now, calendar: calendar)
        let recentUnfinished = episodes.filter {
            $0.podcastId == podcast.id && $0.publishedAt >= cutoff && isUnfinished($0.id, states: states)
        }
        let ordered = sortItems(recentUnfinished, publishedAt: \.publishedAt, id: \.id, order: podcast.overrides.sortOrder)
        let latest = recentUnfinished.map(\.publishedAt).max()
        let hasUnread = if let latest {
            podcast.lastViewedAt.map { latest > $0 } ?? true
        } else {
            false
        }
        return ShowSummary(
            podcast: podcast,
            recentUnplayed: ordered,
            previewEpisodes: podcast.isPinned ? Array(ordered.prefix(pinnedEpisodeLimit)) : [],
            latestRecentPublishedAt: latest,
            hasUnread: hasUnread
        )
    }

    /// Splits a show's episodes into recent (at or after the window cutoff) and older (strictly before it),
    /// keeping the show's sort order inside each section so older items never appear above the separator.
    static func partition<Item>(
        _ items: [Item],
        publishedAt: (Item) -> Date?,
        id: (Item) -> String,
        window: RecentEpisodeWindow,
        sortOrder: PodcastSortOrder,
        now: Date,
        calendar: Calendar = .current
    ) -> Partition<Item> {
        let cutoff = window.cutoff(from: now, calendar: calendar)
        var recent: [Item] = []
        var older: [Item] = []
        for item in items {
            if let date = publishedAt(item), date >= cutoff {
                recent.append(item)
            } else {
                older.append(item)
            }
        }
        return Partition(
            recent: sortItems(recent, publishedAt: publishedAt, id: id, order: sortOrder),
            older: sortItems(older, publishedAt: publishedAt, id: id, order: sortOrder)
        )
    }

    /// The `lastViewedAt` timestamp to record when the user opens a show's page, or `nil` when the
    /// stored value already covers every stored episode (avoiding redundant sync writes).
    static func viewedTimestamp(
        for podcast: Podcast,
        episodes: [Episode],
        now: Date
    ) -> Date? {
        let latest = episodes.filter { $0.podcastId == podcast.id }.map(\.publishedAt).max()
        let target = max(now, latest ?? .distantPast)
        if let existing = podcast.lastViewedAt {
            guard let latest, latest > existing else { return nil }
            return target
        }
        return target
    }

    private static func sortItems<Item>(
        _ items: [Item],
        publishedAt: (Item) -> Date?,
        id: (Item) -> String,
        order: PodcastSortOrder
    ) -> [Item] {
        items.sorted { lhs, rhs in
            let lDate = publishedAt(lhs) ?? .distantPast
            let rDate = publishedAt(rhs) ?? .distantPast
            if lDate != rDate {
                return order == .oldestFirst ? lDate < rDate : lDate > rDate
            }
            return id(lhs) < id(rhs)
        }
    }
}
