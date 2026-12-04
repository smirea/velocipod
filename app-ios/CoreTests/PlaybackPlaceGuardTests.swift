import Foundation
import Testing
@testable import Core

@Suite("Playback place guard & archive state")
struct PlaybackPlaceGuardTests {
    @Test("Jumping within an in-progress item confirms only when moving at least 30 seconds from saved progress")
    func confirmsLargeJumpsOnly() {
        #expect(PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 0, isFinished: false))
        #expect(PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 3630, isFinished: false))
        #expect(PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 3570, isFinished: false))
        #expect(!PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 3629, isFinished: false))
        #expect(!PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 3571, isFinished: false))
    }

    @Test("Unstarted, finished, and archived items jump to any position without confirmation")
    func skipsConfirmationWhenNoActivePlace() {
        #expect(!PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 0, targetSeconds: 600, isFinished: false))
        #expect(!PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 5, targetSeconds: 600, isFinished: false))
        #expect(!PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 0, isFinished: true))
        #expect(!PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: 3600, targetSeconds: 0, isFinished: false, isArchived: true))
    }

    @Test("Archiving an in-progress item clears isInProgress without marking it finished and lets retention clean it up")
    func archivedItemIsNotInProgressOrProtected() {
        let archived = MediaState(id: "ep1", mediaKind: .episode, positionSeconds: 900, isFinished: false, isArchived: true)
        #expect(!archived.isInProgress)
        #expect(!archived.isFinished)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let show = Podcast(id: "p", feedUrl: "https://example.com/feed.xml", title: "Show", createdAt: now.addingTimeInterval(-86_400))
        let ep = Episode(id: "ep1", podcastId: "p", guid: "ep1", title: "Ep 1", publishedAt: now, audioUrl: "https://example.com/ep1.mp3")
        let local = LocalMedia(mediaId: "ep1", mediaKind: .episode, state: .downloaded)
        let settings = PodcastGlobalSettings(autoDownloadNewEpisodes: false, defaultAutoDelete: .immediately)

        let plan = PodcastRetentionPlanner.plan(
            podcasts: [show],
            episodes: [ep],
            states: ["ep1": archived],
            localMedia: ["ep1": local],
            settings: settings,
            now: now
        )
        #expect(plan.deletions == ["ep1"])
    }
}
