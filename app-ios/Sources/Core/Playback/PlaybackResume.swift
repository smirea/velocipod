import Foundation

struct ResumeCandidate: Equatable, Sendable {
    let mediaId: String
    let heardAt: Date
}

enum PlaybackResume {
    /// The item a relaunch shows paused: the unfinished one heard most recently, unless it was removed from Listen.
    /// The device-local cursor (written every 5 s while playing) wins over the synced `lastHeardAt` (written on pause,
    /// backgrounding, and every 60 s), and the synced value still restores the item after a reinstall.
    static func lastPlayed(states: [MediaState], localPositions: [LocalPlaybackPosition]) -> ResumeCandidate? {
        let statesById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var heardAt: [String: Date] = [:]
        for state in states {
            if let date = state.lastHeardAt { heardAt[state.id] = date }
        }
        for position in localPositions {
            heardAt[position.mediaId] = max(heardAt[position.mediaId] ?? .distantPast, position.updatedAt)
        }
        return heardAt
            .filter { statesById[$0.key]?.isFinished != true && statesById[$0.key]?.isArchived != true }
            .max { ($0.value, $0.key) < ($1.value, $1.key) }
            .map { ResumeCandidate(mediaId: $0.key, heardAt: $0.value) }
    }
}

enum RemoteTrackAction: Equatable, Sendable {
    case chapter
    case skip
}

extension PlayableItem {
    /// What headphone next/previous (AirPods double/triple press, car steering-wheel buttons) does.
    /// Audiobook chapters are the natural "tracks"; podcast chapters are sparse or missing, so podcasts skip.
    var remoteTrackAction: RemoteTrackAction {
        mediaKind == .audiobook && !chapters.isEmpty ? .chapter : .skip
    }
}
