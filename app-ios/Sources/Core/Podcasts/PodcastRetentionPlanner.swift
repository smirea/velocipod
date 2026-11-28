import Foundation

struct PodcastRetentionPlan: Equatable, Sendable {
    /// Episode ids to auto-download, highest podcast priority first, then newest first.
    var downloads: [String] = []
    /// Downloaded episode ids whose files should be removed.
    var deletions: [String] = []
}

/// Decides which episode files each podcast keeps on device, from the global podcast settings and each
/// show's overrides:
///
/// - The keep window is the newest `keepLimit` unplayed episodes of a subscribed show (`.all` keeps every
///   unplayed one). With auto-download on, window episodes released since subscribing, plus the show's
///   newest episode, are downloaded.
/// - Played (or archived) downloads go per `autoDeletePlayed`: immediately, 24 hours after finishing, or
///   never. Unplayed downloads that fall out of the window, or belong to an unsubscribed show, go too.
/// - Manual downloads, pinned files, in-progress episodes and `protectedIds` (now playing, queued) are
///   never deleted. Downloads whose episode left the catalog are deleted unless protected.
enum PodcastRetentionPlanner {
    static let playedGracePeriod: TimeInterval = 24 * 60 * 60

    static func plan(
        podcasts: [Podcast],
        episodes: [Episode],
        states: [String: MediaState],
        localMedia: [String: LocalMedia],
        settings: PodcastGlobalSettings,
        protectedIds: Set<String> = [],
        now: Date
    ) -> PodcastRetentionPlan {
        let byPodcast = Dictionary(grouping: episodes, by: \.podcastId)
        var downloads: [(id: String, priority: DownloadPriority, date: Date)] = []
        var deletions: [String] = []

        func isProtected(_ id: String) -> Bool {
            if protectedIds.contains(id) { return true }
            if let local = localMedia[id], local.isManualDownload || local.isPinned { return true }
            return states[id]?.isInProgress == true
        }

        for podcast in podcasts {
            let showEpisodes = (byPodcast[podcast.id] ?? []).sorted {
                $0.publishedAt != $1.publishedAt ? $0.publishedAt > $1.publishedAt : $0.id < $1.id
            }
            guard !showEpisodes.isEmpty else { continue }
            let overrides = podcast.overrides
            let keepLimit = overrides.keepLimit ?? settings.defaultKeepLimit
            let deletePolicy = overrides.autoDeletePlayed ?? settings.defaultAutoDelete
            let autoDownload = podcast.isSubscribed && (overrides.autoDownload ?? settings.autoDownloadNewEpisodes)

            func isPlayed(_ episode: Episode) -> Bool {
                let state = states[episode.id]
                return state?.isFinished == true || state?.isArchived == true
            }

            let unplayed = showEpisodes.filter { !isPlayed($0) }
            let window: [Episode] = podcast.isSubscribed
                ? (keepLimit == .all ? unplayed : Array(unplayed.prefix(keepLimit.rawValue)))
                : []
            let windowIds = Set(window.map(\.id))

            if autoDownload {
                let newestId = showEpisodes.first?.id
                for episode in window where episode.publishedAt >= podcast.createdAt || episode.id == newestId {
                    let local = localMedia[episode.id]
                    if local?.userRemoved == true { continue }
                    switch local?.state {
                    case .downloaded, .downloading, .queued:
                        continue
                    case .failed:
                        if let local, local.retryCount >= StoragePlanner.maxAutoRetries { continue }
                        if let nextRetry = local?.nextRetryAt, nextRetry > now { continue }
                        downloads.append((episode.id, overrides.priority, episode.publishedAt))
                    case .removed, nil:
                        downloads.append((episode.id, overrides.priority, episode.publishedAt))
                    }
                }
            }

            for episode in showEpisodes {
                guard localMedia[episode.id]?.state == .downloaded, !isProtected(episode.id) else { continue }
                if isPlayed(episode) {
                    switch deletePolicy {
                    case .immediately:
                        deletions.append(episode.id)
                    case .after24Hours:
                        let state = states[episode.id]
                        let finished = state?.finishedAt ?? state?.updatedAt ?? now
                        if now.timeIntervalSince(finished) >= playedGracePeriod { deletions.append(episode.id) }
                    case .manual:
                        break
                    }
                } else if !windowIds.contains(episode.id), !podcast.isSubscribed || keepLimit != .all {
                    deletions.append(episode.id)
                }
            }
        }

        let knownEpisodes = Set(episodes.map(\.id))
        let orphans = localMedia.values
            .filter { $0.mediaKind == .episode && $0.state == .downloaded && !knownEpisodes.contains($0.mediaId) }
            .map(\.mediaId)
            .filter { !isProtected($0) }
            .sorted()
        deletions += orphans

        let orderedDownloads = downloads.sorted { a, b in
            a.priority != b.priority ? a.priority > b.priority : a.date != b.date ? a.date > b.date : a.id < b.id
        }.map(\.id)
        return PodcastRetentionPlan(downloads: orderedDownloads, deletions: deletions)
    }
}
