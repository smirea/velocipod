import Foundation
import Testing
@testable import Core

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private func minute(_ n: Double) -> Date { epoch.addingTimeInterval(n * 60) }

private func state(_ id: String, heard: Double?, finished: Bool = false, archived: Bool = false) -> MediaState {
    MediaState(id: id, mediaKind: .episode, isFinished: finished, lastHeardAt: heard.map(minute), isArchived: archived)
}

private func cursor(_ id: String, at n: Double) -> LocalPlaybackPosition {
    LocalPlaybackPosition(mediaId: id, positionSeconds: 100, updatedAt: minute(n))
}

@Suite("Playback resume")
struct PlaybackResumeTests {
    @Test("A relaunch restores the unfinished, unremoved item heard most recently, by the newer of the local cursor and the synced lastHeardAt")
    func restoresMostRecentUnfinished() {
        let states = [
            state("synced-only", heard: 30),
            state("local-newer", heard: 10),
            state("just-finished", heard: 50, finished: true),
            state("removed", heard: 70, archived: true),
        ]
        let cursors = [cursor("local-newer", at: 40), cursor("just-finished", at: 60)]

        #expect(PlaybackResume.lastPlayed(states: states, localPositions: cursors) == ResumeCandidate(mediaId: "local-newer", heardAt: minute(40)))
        #expect(PlaybackResume.lastPlayed(states: states, localPositions: []) == ResumeCandidate(mediaId: "synced-only", heardAt: minute(30)))
        #expect(PlaybackResume.lastPlayed(states: [state("done", heard: 5, finished: true)], localPositions: [cursor("done", at: 6)]) == nil)
    }
}
