import Foundation
import Testing
@testable import Core

private func item(_ id: String) -> PlayableItem {
    let episode = Episode(id: id, podcastId: "show", guid: id, title: id, publishedAt: .distantPast, durationSeconds: 1800, audioUrl: "https://example.com/\(id).mp3")
    return .make(episode: episode, podcast: nil, state: nil, local: nil, settings: AppSettings())
}

private func local(_ id: String, _ state: LocalDownloadState) -> (String, LocalMedia) {
    (id, LocalMedia(mediaId: id, mediaKind: .episode, state: state))
}

@Suite("Playback availability")
struct PlaybackAvailabilityTests {
    let queue = ["a", "b", "c", "d"].map(item)
    let locals = Dictionary(uniqueKeysWithValues: [local("a", .downloaded), local("b", .downloading), local("c", .downloaded)])

    @Test("Offline, Queue auto-advance skips items that aren't downloaded and starts the next downloaded one")
    func offlineAdvanceSkipsUndownloaded() {
        #expect(PlaybackAvailability.nextInQueue(queue, after: "a", localMedia: locals, isOnline: false)?.id == "c")
        #expect(PlaybackAvailability.nextInQueue(queue, after: "c", localMedia: locals, isOnline: false)?.id == "a")
        #expect(PlaybackAvailability.nextInQueue(["a", "b", "d"].map(item), after: "a", localMedia: locals, isOnline: false) == nil)
    }

    @Test("Online, Queue auto-advance starts the next item whether or not it is downloaded")
    func onlineAdvanceTakesNext() {
        #expect(PlaybackAvailability.nextInQueue(queue, after: "a", localMedia: locals, isOnline: true)?.id == "b")
    }
}
