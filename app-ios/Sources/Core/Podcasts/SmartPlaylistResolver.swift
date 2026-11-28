import Foundation

/// Resolves a playlist row into the ordered items it plays, Overcast-style.
///
/// - Queue: exactly the hand-ordered `itemIds`, minus what the rules filter out.
/// - Smart: episodes of the included podcasts (all subscribed podcasts when none are listed) minus the
///   excluded ones, optionally with audiobooks, filtered by unplayed/downloaded, then ordered with priority
///   podcasts pinned to the top in their listed order and `sortOrder` applied within each group.
/// - Archived items never appear.
enum SmartPlaylistResolver {
    static func resolve(
        playlist: Playlist,
        podcasts: [Podcast],
        episodes: [Episode],
        audiobooks: [Audiobook],
        states: [String: MediaState],
        localMedia: [String: LocalMedia],
        settings: AppSettings = AppSettings()
    ) -> [PlayableItem] {
        let rules = playlist.rules
        let podcastById = Dictionary(podcasts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        func passes(_ id: String) -> Bool {
            let state = states[id]
            if state?.isArchived == true { return false }
            if rules.unplayedOnly, state?.isFinished == true { return false }
            if rules.downloadedOnly, localMedia[id]?.state != .downloaded { return false }
            return true
        }

        func item(episode: Episode) -> PlayableItem {
            .make(
                episode: episode,
                podcast: podcastById[episode.podcastId],
                state: states[episode.id],
                local: localMedia[episode.id],
                settings: settings
            )
        }

        func item(audiobook: Audiobook) -> PlayableItem {
            .make(audiobook: audiobook, state: states[audiobook.id], local: localMedia[audiobook.id], settings: settings)
        }

        if playlist.kind == .queue {
            let episodeById = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let bookById = Dictionary(audiobooks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<String>()
            return playlist.itemIds.compactMap { id in
                guard seen.insert(id).inserted, passes(id) else { return nil }
                if let episode = episodeById[id] { return item(episode: episode) }
                if let book = bookById[id] { return item(audiobook: book) }
                return nil
            }
        }

        let included = Set(rules.includedPodcastIds)
        let excluded = Set(rules.excludedPodcastIds)
        let eligible = Set(podcasts.filter { podcast in
            (included.isEmpty ? podcast.isSubscribed : included.contains(podcast.id)) && !excluded.contains(podcast.id)
        }.map(\.id))
        let priorityRank = Dictionary(
            rules.priorityPodcastIds.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        let manualRank = Dictionary(
            playlist.itemIds.enumerated().map { ($0.element, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )

        struct Candidate {
            let item: PlayableItem
            let date: Date
            let priority: Int
            let manual: Int
        }

        var candidates: [Candidate] = episodes.compactMap { episode in
            guard eligible.contains(episode.podcastId), passes(episode.id) else { return nil }
            return Candidate(
                item: item(episode: episode),
                date: episode.publishedAt,
                priority: priorityRank[episode.podcastId] ?? .max,
                manual: manualRank[episode.id] ?? .max
            )
        }
        if rules.includeAudiobooks {
            candidates += audiobooks.compactMap { book in
                guard passes(book.id) else { return nil }
                return Candidate(
                    item: item(audiobook: book),
                    date: states[book.id]?.lastHeardAt ?? book.createdAt,
                    priority: .max,
                    manual: manualRank[book.id] ?? .max
                )
            }
        }

        let sortOrder = playlist.sortOrder
        return candidates.sorted { a, b in
            if a.priority != b.priority { return a.priority < b.priority }
            switch sortOrder {
            case .newest:
                if a.date != b.date { return a.date > b.date }
            case .oldest:
                if a.date != b.date { return a.date < b.date }
            case .shortest:
                if a.item.durationSeconds != b.item.durationSeconds { return a.item.durationSeconds < b.item.durationSeconds }
            case .longest:
                if a.item.durationSeconds != b.item.durationSeconds { return a.item.durationSeconds > b.item.durationSeconds }
            case .manual:
                if a.manual != b.manual { return a.manual < b.manual }
                if a.date != b.date { return a.date > b.date }
            }
            return a.item.id < b.item.id
        }.map(\.item)
    }
}
