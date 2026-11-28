import Foundation
import GRDB

/// One episode with its show, synced user state, and device download state, observed together.
struct EpisodeEntry: Identifiable, Hashable, Sendable {
    var episode: Episode
    var podcast: Podcast?
    var state: MediaState?
    var local: LocalMedia?
    var localPositionSeconds: Double?

    var id: String { episode.id }
    var isFinished: Bool { state?.isFinished ?? false }
    var isDownloaded: Bool { local?.state == .downloaded }

    /// The player's high-frequency local cursor runs ahead of the synced position between flushes.
    var positionSeconds: Double {
        guard !isFinished else { return 0 }
        return max(state?.positionSeconds ?? 0, localPositionSeconds ?? 0)
    }

    var isInProgress: Bool { !isFinished && positionSeconds > 5 }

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
                localPositionSeconds: try LocalPlaybackPosition.fetchOne(db, key: id)?.positionSeconds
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
