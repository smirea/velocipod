import Foundation
import Testing
@testable import Core

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
private func minute(_ n: Double) -> Date { epoch.addingTimeInterval(n * 60) }
private func day(_ n: Double) -> Date { epoch.addingTimeInterval(n * 86_400) }

private func started(_ id: String, _ kind: MediaKind = .episode, heard: Double, finished: Bool = false, archived: Bool = false) -> MediaState {
    MediaState(id: id, mediaKind: kind, positionSeconds: 600, isFinished: finished, lastHeardAt: minute(heard), isArchived: archived)
}

private func episode(_ id: String, of podcastId: String, day n: Double) -> Episode {
    Episode(id: id, podcastId: podcastId, guid: id, title: id, publishedAt: day(n), audioUrl: "https://example.com/\(id).mp3")
}

private func podcast(_ id: String, subscribed: Bool = true) -> Podcast {
    Podcast(id: id, feedUrl: "https://example.com/\(id).xml", title: id, isSubscribed: subscribed)
}

private func ref(_ id: String, _ kind: MediaKind = .episode) -> MediaRef { MediaRef(id: id, kind: kind) }

@Suite("Listen home")
struct ListenHomeTests {
    @Test("The newest unfinished book and episode get the big cards, and Previously holds up to 10 of the rest, newest first")
    func resumeSplitsCardsFromPreviously() {
        var states = [
            started("book-old", .audiobook, heard: 1),
            started("book-new", .audiobook, heard: 5),
            started("ep-new", heard: 9),
            started("ep-old", heard: 3),
            started("done", heard: 20, finished: true),
            started("removed", heard: 30, archived: true),
            MediaState(id: "barely", mediaKind: .episode, positionSeconds: 2, lastHeardAt: minute(40)),
        ]
        states += (0..<12).map { started("filler-\($0)", heard: -Double($0) - 1) }

        let resume = ListenHome.resume(ListenHome.unfinished(states: states))

        #expect(resume.book == ref("book-new", .audiobook))
        #expect(resume.episode == ref("ep-new"))
        #expect(resume.previously.count == ListenHome.previouslyLimit)
        #expect(Array(resume.previously.prefix(3)) == [ref("ep-old"), ref("book-old", .audiobook), ref("filler-0")])
    }

    @Test("The loaded item leads before its first save, and a newer local cursor reorders the rest")
    func loadedItemAndLocalCursorLead() {
        let states = [started("a", heard: 10), started("b", heard: 5)]
        let cursor = LocalPlaybackPosition(mediaId: "b", positionSeconds: 700, updatedAt: minute(20))

        #expect(ListenHome.unfinished(states: states, localPositions: [cursor]) == [ref("b"), ref("a")])
        #expect(ListenHome.unfinished(states: states, loaded: ref("fresh")) == [ref("fresh"), ref("a"), ref("b")])
    }

    @Test("New lists followed shows whose latest episode is from this week and untouched, newest first; a started latest clears its show")
    func newEpisodesOnePerFollowedShow() {
        let episodes = [
            episode("a-latest", of: "a", day: -1),
            episode("a-older", of: "a", day: -3),
            episode("b-started", of: "b", day: -0.5),
            episode("b-prev", of: "b", day: -2),
            episode("c-stale", of: "c", day: -8),
            episode("d-finished", of: "d", day: -1),
            episode("gone-new", of: "gone", day: -0.1),
        ]
        let states = [
            "b-started": started("b-started", heard: 1),
            "d-finished": started("d-finished", heard: 1, finished: true),
        ]
        let shows = [podcast("a"), podcast("b"), podcast("c"), podcast("d"), podcast("gone", subscribed: false)]

        let fresh = ListenHome.newEpisodes(episodes: episodes, podcasts: shows, states: states, now: day(0))

        #expect(fresh.map(\.id) == ["a-latest"])
    }

    @Test("After an episode, Next offers the oldest unfinished one released after it, else the show's newest unfinished one")
    func nextEpisodeContinuesInOrder() {
        let show = [
            episode("e1", of: "s", day: 1),
            episode("e2", of: "s", day: 2),
            episode("e3", of: "s", day: 3),
            episode("e4", of: "s", day: 4),
        ]
        let states = ["e2": started("e2", heard: 1, finished: true)]

        #expect(ListenHome.nextEpisode(after: show[0], showEpisodes: show, states: states)?.id == "e3")
        #expect(ListenHome.nextEpisode(after: show[3], showEpisodes: show, states: states)?.id == "e3")
        #expect(ListenHome.nextEpisode(after: show[0], showEpisodes: [show[0]], states: [:]) == nil)
    }

    @Test("Back to offers the most recently heard unfinished item that can start, never the one that just finished")
    func backSkipsFinishedAndUnplayable() {
        let stack = [ref("finished"), ref("streamed"), ref("on-disk", .audiobook)]
        let local = ["on-disk": LocalMedia(mediaId: "on-disk", mediaKind: .audiobook, state: .downloaded)]

        #expect(ListenHome.back(from: stack, after: "finished", localMedia: local, isOnline: true) == ref("streamed"))
        #expect(ListenHome.back(from: stack, after: "finished", localMedia: local, isOnline: false) == ref("on-disk", .audiobook))
    }
}
