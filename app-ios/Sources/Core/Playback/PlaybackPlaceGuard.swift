import Foundation

/// Guard against accidentally losing your place when jumping to a chapter, bookmark, or transcript line.
enum PlaybackPlaceGuard {
    static let minimumSavedProgressSeconds: Double = 5
    static let minimumJumpDistanceSeconds: Double = 30

    /// True when jumping to `targetSeconds` would overwrite meaningful saved progress in an active item.
    static func requiresConfirmation(
        currentPositionSeconds: Double,
        targetSeconds: Double,
        isFinished: Bool,
        isArchived: Bool = false
    ) -> Bool {
        guard !isFinished, !isArchived else { return false }
        guard currentPositionSeconds > minimumSavedProgressSeconds else { return false }
        return abs(targetSeconds - currentPositionSeconds) >= minimumJumpDistanceSeconds
    }
}
