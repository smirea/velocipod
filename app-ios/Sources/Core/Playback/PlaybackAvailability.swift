import Foundation

/// What can start playing right now. Every entry point (rows, details, Play All, Queue auto-advance) asks here,
/// so offline never starts a stream that has no network to come from.
enum PlaybackAvailability {
    static func canStart(_ local: LocalMedia?, isOnline: Bool) -> Bool {
        isOnline || local?.state == .downloaded
    }

    /// The Queue item that starts when `finishedId` ends. Offline it skips what isn't downloaded and leaves it
    /// queued for later; nil means playback stops.
    static func nextInQueue(
        _ queue: [PlayableItem],
        after finishedId: String,
        localMedia: [String: LocalMedia],
        isOnline: Bool
    ) -> PlayableItem? {
        queue.first { $0.id != finishedId && canStart(localMedia[$0.id], isOnline: isOnline) }
    }
}
