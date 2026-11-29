import Foundation
import GRDB

/// One episode with its show, synced user state, and device download state, observed together.
struct EpisodeEntry: Identifiable, Hashable, Sendable {
    var episode: Episode
    var podcast: Podcast?
    var state: MediaState?
    var local: LocalMedia?
    var localPosition: LocalPlaybackPosition?

    var id: String { episode.id }
    var isFinished: Bool { state?.isFinished ?? false }
    var isDownloaded: Bool { local?.state == .downloaded }

    /// Whichever cursor was written last wins, as in `PlayerSession.loadAndStart`, so a rewind or a lower
    /// position synced from another device isn't hidden by an older, higher one.
    var positionSeconds: Double {
        guard !isFinished else { return 0 }
        guard let localPosition else { return state?.positionSeconds ?? 0 }
        guard let state else { return localPosition.positionSeconds }
        return localPosition.updatedAt >= state.updatedAt ? localPosition.positionSeconds : state.positionSeconds
    }

    var isInProgress: Bool { !isFinished && positionSeconds > 5 }

    /// The downloaded file's measured length beats the feed's, which misses dynamically inserted ads.
    var durationSeconds: Double { local?.trueDurationSeconds ?? episode.durationSeconds }

    func playableItem(settings: AppSettings) -> PlayableItem {
        .make(episode: episode, podcast: podcast, state: state, local: local, settings: settings)
    }

    static func byId(_ id: String) -> DatabaseQuery<EpisodeEntry?> {
        DatabaseQuery(nil) { db in
            guard let episode = try Episode.fetchOne(db, key: id) else { return nil }
            return EpisodeEntry(
                episode: episode,
                podcast: try Podcast.fetchOne(db, key: episode.podcastId),
                state: try MediaState.fetchOne(db, key: id),
                local: try LocalMedia.fetchOne(db, key: id),
                localPosition: try LocalPlaybackPosition.fetchOne(db, key: id)
            )
        }
    }
}

@MainActor
enum MediaActions {
    /// Marking played also drops the item from the Queue, so Up Next never offers something already heard.
    static func setPlayed(_ played: Bool, id: String, kind: MediaKind, store: LocalStore) {
        store.updateMediaState(id: id, kind: kind) { state in
            state.isFinished = played
            state.finishedAt = played ? .now : nil
            if played { state.positionSeconds = 0 }
        }
        guard played else { return }
        store.modify(Playlist.self, id: Playlist.queueID) { queue in
            queue.itemIds.removeAll { $0 == id }
            queue.updatedAt = .now
        }
        store.write { db in
            try db.execute(sql: "DELETE FROM local_playback_position WHERE media_id = ?", arguments: [id])
        }
    }
}
