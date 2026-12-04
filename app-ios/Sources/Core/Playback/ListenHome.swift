import Foundation

struct MediaRef: Hashable, Sendable {
    let id: String
    let kind: MediaKind
}

/// What the Listen tab leads with: resume what was started, or catch a new episode from a followed show.
/// Removing an item from Previously archives it (`media_state.is_archived`); hearing it again un-archives it.
enum ListenHome {
    static let previouslyLimit = 10
    static let newEpisodeLimit = 8
    static let newEpisodeWindow: TimeInterval = 7 * 86_400

    struct Resume: Equatable, Sendable {
        var book: MediaRef?
        var episode: MediaRef?
        /// The reverse queue: the rest of what was started and not finished, most recently heard first.
        var previously: [MediaRef]
    }

    /// Started, unfinished, not removed items, most recently heard first. The loaded item leads even before its
    /// first save makes it count as started. The device-local cursor wins over the synced `lastHeardAt` when newer.
    static func unfinished(
        states: [MediaState],
        localPositions: [LocalPlaybackPosition] = [],
        loaded: MediaRef? = nil
    ) -> [MediaRef] {
        var heardAt: [String: Date] = [:]
        for state in states {
            heardAt[state.id] = state.lastHeardAt ?? state.updatedAt
        }
        for position in localPositions where heardAt[position.mediaId] != nil {
            heardAt[position.mediaId] = max(heardAt[position.mediaId] ?? .distantPast, position.updatedAt)
        }
        var refs = states
            .filter { $0.isInProgress && !$0.isArchived && $0.id != loaded?.id }
            .sorted { (heardAt[$0.id] ?? .distantPast, $0.id) > (heardAt[$1.id] ?? .distantPast, $1.id) }
            .map { MediaRef(id: $0.id, kind: $0.mediaKind) }
        if let loaded { refs.insert(loaded, at: 0) }
        return refs
    }

    /// The newest book and the newest episode get the big cards; Previously holds the rest.
    static func resume(_ unfinished: [MediaRef]) -> Resume {
        let book = unfinished.first { $0.kind == .audiobook }
        let episode = unfinished.first { $0.kind == .episode }
        let previously = unfinished.filter { $0 != book && $0 != episode }
        return Resume(book: book, episode: episode, previously: Array(previously.prefix(previouslyLimit)))
    }

    /// Followed shows whose latest episode came out this week and hasn't been started, finished, or removed, newest
    /// first. Only the latest counts: starting it clears the show rather than surfacing its back catalog.
    static func newEpisodes(
        episodes: [Episode],
        podcasts: [Podcast],
        states: [String: MediaState],
        excluding: Set<String> = [],
        now: Date
    ) -> [Episode] {
        let followed = Set(podcasts.filter(\.isSubscribed).map(\.id))
        let cutoff = now.addingTimeInterval(-newEpisodeWindow)
        var newestByShow: [String: Episode] = [:]
        for episode in episodes where followed.contains(episode.podcastId) {
            if let current = newestByShow[episode.podcastId], (current.publishedAt, current.id) >= (episode.publishedAt, episode.id) { continue }
            newestByShow[episode.podcastId] = episode
        }
        return Array(
            newestByShow.values
                .filter { $0.publishedAt >= cutoff && !excluding.contains($0.id) && isUntouched(states[$0.id]) }
                .sorted { ($0.publishedAt, $0.id) > ($1.publishedAt, $1.id) }
                .prefix(newEpisodeLimit)
        )
    }

    /// The show's episode to offer after `finished` ends: the oldest unfinished one released after it, else the
    /// newest unfinished one, so a show heard in order continues in order and a news show offers its latest.
    static func nextEpisode(after finished: Episode, showEpisodes: [Episode], states: [String: MediaState]) -> Episode? {
        let candidates = showEpisodes.filter { episode in
            guard episode.podcastId == finished.podcastId, episode.id != finished.id else { return false }
            let state = states[episode.id]
            return state?.isFinished != true && state?.isArchived != true
        }
        if let following = candidates.filter({ $0.publishedAt > finished.publishedAt }).min(by: { $0.publishedAt < $1.publishedAt }) {
            return following
        }
        return candidates.max { $0.publishedAt < $1.publishedAt }
    }

    /// "Back to" after `finishedId` ends: the reverse queue's top, skipping what can't start right now.
    static func back(
        from unfinished: [MediaRef],
        after finishedId: String,
        localMedia: [String: LocalMedia],
        isOnline: Bool
    ) -> MediaRef? {
        unfinished.first { $0.id != finishedId && PlaybackAvailability.canStart(localMedia[$0.id], isOnline: isOnline) }
    }

    private static func isUntouched(_ state: MediaState?) -> Bool {
        guard let state else { return true }
        return !state.isFinished && !state.isArchived && !state.isInProgress
    }
}
