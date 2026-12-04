import Foundation
import GRDB

/// One episode with its show, synced user state, and device download state, observed together.
struct EpisodeEntry: Identifiable, Hashable, Sendable {
    var episode: Episode
    var podcast: Podcast?
    var state: MediaState?
    var local: LocalMedia?
    var localPosition: LocalPlaybackPosition?
    var mirror: EpisodeMirror? = nil

    var id: String { episode.id }
    var isFinished: Bool { state?.isFinished ?? false }
    var isArchived: Bool { state?.isArchived ?? false }
    var isDownloaded: Bool { local?.state == .downloaded }

    /// Whichever cursor was written last wins, as in `PlayerSession.loadAndStart`, so a rewind or a lower
    /// position synced from another device isn't hidden by an older, higher one.
    var positionSeconds: Double {
        guard !isFinished else { return 0 }
        guard let localPosition else { return state?.positionSeconds ?? 0 }
        guard let state else { return localPosition.positionSeconds }
        return localPosition.updatedAt >= state.updatedAt ? localPosition.positionSeconds : state.positionSeconds
    }

    var isInProgress: Bool { !isFinished && !isArchived && positionSeconds > 5 }

    /// The downloaded file's measured length beats the feed's, which misses dynamically inserted ads.
    var durationSeconds: Double { local?.trueDurationSeconds ?? episode.durationSeconds }

    func playableItem(settings: AppSettings) -> PlayableItem {
        .make(episode: episode, podcast: podcast, state: state, local: local, mirror: mirror, settings: settings)
    }

    static func byId(_ id: String) -> DatabaseQuery<EpisodeEntry?> {
        DatabaseQuery(nil) { db in
            guard let episode = try Episode.fetchOne(db, key: id) else { return nil }
            return EpisodeEntry(
                episode: episode,
                podcast: try Podcast.fetchOne(db, key: episode.podcastId),
                state: try MediaState.fetchOne(db, key: id),
                local: try LocalMedia.fetchOne(db, key: id),
                localPosition: try LocalPlaybackPosition.fetchOne(db, key: id),
                mirror: try EpisodeMirror.fetchOne(db, key: id)
            )
        }
    }
}
