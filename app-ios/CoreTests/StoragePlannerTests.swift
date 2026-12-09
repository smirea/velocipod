import Foundation
import Testing
@testable import Core

private let GB: Int64 = 1 << 30
private let MB: Int64 = 1 << 20
private let epoch = Date(timeIntervalSinceReferenceDate: 800_000_000)

private func book(_ id: String, bytes: Int64, addedDaysAgo: Double = 0) -> Audiobook {
    Audiobook(
        id: id, title: id, audioKey: "audiobooks/\(id)/hash.m4b", audioSizeBytes: bytes,
        createdAt: epoch.addingTimeInterval(-addedDaysAgo * 86400)
    )
}

private func episode(_ id: String, podcast: String, bytes: Int64, daysAgo: Double = 0) -> Episode {
    Episode(
        id: id, podcastId: podcast, guid: id, title: id,
        publishedAt: epoch.addingTimeInterval(-daysAgo * 86400),
        audioUrl: "https://example.com/\(id).mp3", audioSizeBytes: bytes
    )
}

private func downloaded(_ id: String, _ kind: MediaKind = .audiobook, bytes: Int64, pinned: Bool = false) -> LocalMedia {
    LocalMedia(mediaId: id, mediaKind: kind, sizeBytes: bytes, state: .downloaded, isPinned: pinned, downloadedAt: epoch)
}

private func inProgress(_ id: String, heardDaysAgo: Double = 0) -> MediaState {
    MediaState(id: id, mediaKind: .audiobook, positionSeconds: 600, lastHeardAt: epoch.addingTimeInterval(-heardDaysAgo * 86400))
}

private func finished(_ id: String, daysAgo: Double = 1) -> MediaState {
    MediaState(id: id, mediaKind: .audiobook, isFinished: true, finishedAt: epoch.addingTimeInterval(-daysAgo * 86400))
}

/// Applies a plan the way DownloadCenter does, so a second pass can be checked for oscillation.
private func apply(_ plan: StoragePlan, to input: StoragePlannerInput) -> StoragePlannerInput {
    var next = input
    var freed: Int64 = 0
    for eviction in plan.toEvict {
        next.localMedia[eviction.mediaId] = nil
        freed += eviction.sizeBytes
    }
    var used: Int64 = 0
    for candidate in plan.toDownload {
        next.localMedia[candidate.mediaId] = LocalMedia(
            mediaId: candidate.mediaId, mediaKind: candidate.mediaKind, sizeBytes: candidate.sizeBytes, state: .downloaded,
            isManualDownload: input.localMedia[candidate.mediaId]?.isManualDownload ?? false
        )
        used += candidate.sizeBytes
    }
    next.availableDiskBytes += freed - used
    return next
}

@Suite("StoragePlanner")
struct StoragePlannerTests {
    @Test("Unlimited budget still never downloads past the 2 GB free-space floor")
    func unlimitedRespectsFreeSpaceFloor() {
        let show = Podcast(id: "p", feedUrl: "https://p", title: "P")
        let eps = ["q0", "q1", "q2"].map { episode($0, podcast: "p", bytes: 600 * MB) }
        let input = StoragePlannerInput(
            podcasts: [show],
            episodes: eps,
            queueItemIds: ["q0", "q1", "q2"],
            availableDiskBytes: 3 * GB,
            onWiFi: true
        )
        let plan = StoragePlanner.plan(input)

        #expect(input.settings.budgetBytes == nil)
        #expect(plan.effectiveBudgetBytes == 1 * GB)
        #expect(plan.toDownload.map(\.mediaId) == ["q0"])
        #expect(plan.toEvict.isEmpty)
    }

    @Test("Audiobooks never auto-download from library, progress, or queue; only podcasts auto-download")
    func onlyPodcastsAutoDownload() {
        let show = Podcast(id: "p", feedUrl: "https://p", title: "P", createdAt: epoch.addingTimeInterval(-10 * 86400))
        let input = StoragePlannerInput(
            audiobooks: [
                book("bookUnstarted", bytes: 200 * MB),
                book("bookInProgress", bytes: 200 * MB),
                book("bookQueued", bytes: 200 * MB),
                book("bookRequested", bytes: 200 * MB),
                book("bookPinned", bytes: 200 * MB),
                book("bookPlaying", bytes: 200 * MB),
            ],
            podcasts: [show],
            episodes: [
                episode("epAuto", podcast: "p", bytes: 50 * MB, daysAgo: 0),
                episode("epQueued", podcast: "p", bytes: 50 * MB, daysAgo: 5),
                episode("epInProgress", podcast: "p", bytes: 50 * MB, daysAgo: 6),
            ],
            states: [
                "bookInProgress": inProgress("bookInProgress"),
                "epInProgress": MediaState(id: "epInProgress", mediaKind: .episode, positionSeconds: 120, lastHeardAt: epoch),
            ],
            localMedia: [
                "bookRequested": LocalMedia(mediaId: "bookRequested", mediaKind: .audiobook, state: .queued, isManualDownload: true),
                "bookPinned": LocalMedia(mediaId: "bookPinned", mediaKind: .audiobook, state: .removed, isPinned: true),
            ],
            queueItemIds: ["bookQueued", "epQueued"],
            activeMediaId: "bookPlaying",
            availableDiskBytes: 100 * GB,
            onWiFi: true,
            now: epoch
        )

        let plan = StoragePlanner.plan(input)
        let downloadedIds = Set(plan.toDownload.map(\.mediaId))

        #expect(!downloadedIds.contains("bookUnstarted"))
        #expect(!downloadedIds.contains("bookInProgress"))
        #expect(!downloadedIds.contains("bookQueued"))
        #expect(downloadedIds == ["bookRequested", "bookPinned", "bookPlaying", "epAuto", "epQueued", "epInProgress"])
    }

    @Test("Over budget evicts finished, then unstarted low priority, then unstarted furthest from the queue, then in-progress")
    func budgetEvictionOrder() {
        var settings = StorageSettings()
        settings.budgetBytes = 1 * GB
        var lowPriority = MediaState(id: "low", mediaKind: .audiobook)
        lowPriority.overrides.priority = .low
        let ids = ["done", "low", "queueFar", "queueNear", "reading", "readingStale"]
        let input = StoragePlannerInput(
            settings: settings,
            audiobooks: ids.map { book($0, bytes: 1 * GB) },
            states: [
                "done": finished("done"),
                "low": lowPriority,
                "reading": inProgress("reading", heardDaysAgo: 0),
                "readingStale": inProgress("readingStale", heardDaysAgo: 30),
            ],
            localMedia: Dictionary(uniqueKeysWithValues: ids.map { ($0, downloaded($0, bytes: 1 * GB)) }),
            queueItemIds: ["queueNear", "other", "queueFar"],
            availableDiskBytes: 100 * GB,
            onWiFi: true
        )
        let plan = StoragePlanner.plan(input)

        #expect(plan.toEvict.map(\.mediaId) == ["done", "low", "queueFar", "queueNear", "readingStale"])
        #expect(plan.toEvict.allSatisfy { $0.reason == .overBudget })
        #expect(!plan.pinnedExceedsBudget)
    }

    @Test("Pinned and playing items are never evicted; when they alone exceed the budget the plan warns instead")
    func protectedItemsNeverEvicted() {
        var settings = StorageSettings()
        settings.budgetBytes = 1 * GB
        let input = StoragePlannerInput(
            settings: settings,
            audiobooks: [book("pinned", bytes: 2 * GB), book("playing", bytes: 1 * GB), book("done", bytes: 1 * GB)],
            states: ["done": finished("done"), "playing": finished("playing")],
            localMedia: [
                "pinned": downloaded("pinned", bytes: 2 * GB, pinned: true),
                "playing": downloaded("playing", bytes: 1 * GB),
                "done": downloaded("done", bytes: 1 * GB),
            ],
            activeMediaId: "playing",
            availableDiskBytes: 100 * GB,
            onWiFi: true
        )
        let plan = StoragePlanner.plan(input)

        #expect(plan.toEvict.map(\.mediaId) == ["done"])
        #expect(plan.pinnedExceedsBudget)
    }

    @Test("Never downloads an item ranked at or below something evicted for space, so repeated passes settle")
    func antiThrashing() {
        var settings = StorageSettings()
        settings.budgetBytes = 2 * GB
        let input = StoragePlannerInput(
            settings: settings,
            audiobooks: [
                book("reading", bytes: 1536 * MB),
                book("evicted", bytes: 1 * GB, addedDaysAgo: 1),
                book("olderRequest", bytes: 100 * MB, addedDaysAgo: 5),
                book("queued", bytes: 100 * MB),
            ],
            states: ["reading": inProgress("reading")],
            localMedia: [
                "reading": downloaded("reading", bytes: 1536 * MB),
                "evicted": downloaded("evicted", bytes: 1 * GB),
                "olderRequest": LocalMedia(mediaId: "olderRequest", mediaKind: .audiobook, state: .queued),
                "queued": LocalMedia(mediaId: "queued", mediaKind: .audiobook, state: .queued),
            ],
            queueItemIds: ["queued"],
            availableDiskBytes: 100 * GB,
            onWiFi: true
        )
        let plan = StoragePlanner.plan(input)

        #expect(plan.toEvict.map(\.mediaId) == ["evicted"])
        #expect(plan.toDownload.map(\.mediaId) == ["queued"])

        let second = StoragePlanner.plan(apply(plan, to: input))
        #expect(second.toEvict.isEmpty)
        #expect(!second.toDownload.contains { $0.mediaId == "evicted" })
    }

    @Test("A download only evicts strictly lower-ranked items; it is skipped rather than displacing higher ones")
    func evictsOnlyLowerRanked() {
        var settings = StorageSettings()
        settings.budgetBytes = 2 * GB
        let input = StoragePlannerInput(
            settings: settings,
            audiobooks: [book("reading", bytes: 2 * GB), book("queued", bytes: 1 * GB)],
            states: ["reading": inProgress("reading")],
            localMedia: [
                "reading": downloaded("reading", bytes: 2 * GB),
                "queued": LocalMedia(mediaId: "queued", mediaKind: .audiobook, state: .queued),
            ],
            queueItemIds: ["queued"],
            availableDiskBytes: 100 * GB,
            onWiFi: true
        )
        let plan = StoragePlanner.plan(input)

        #expect(plan.toDownload.isEmpty)
        #expect(plan.toEvict.isEmpty)
    }

    @Test("On cellular with global Wi-Fi only, a show's or book's Allow Cellular override still downloads")
    func cellularOverrides() {
        let cellularShow = Podcast(id: "cell", feedUrl: "https://a", title: "A", overrides: PodcastOverrides(cellularOverride: .allow))
        let wifiShow = Podcast(id: "wifi", feedUrl: "https://b", title: "B")
        var cellularBook = inProgress("bookAllow")
        cellularBook.overrides.cellularOverride = .allow
        let input = StoragePlannerInput(
            audiobooks: [book("bookAllow", bytes: 100 * MB), book("bookInherit", bytes: 100 * MB)],
            podcasts: [cellularShow, wifiShow],
            episodes: [episode("cellEp", podcast: "cell", bytes: 50 * MB), episode("wifiEp", podcast: "wifi", bytes: 50 * MB)],
            states: ["bookAllow": cellularBook, "bookInherit": inProgress("bookInherit")],
            localMedia: [
                "bookAllow": LocalMedia(mediaId: "bookAllow", mediaKind: .audiobook, state: .queued, isManualDownload: true),
                "bookInherit": LocalMedia(mediaId: "bookInherit", mediaKind: .audiobook, state: .queued, isManualDownload: true),
            ],
            availableDiskBytes: 100 * GB,
            onWiFi: false
        )
        #expect(input.settings.allowCellularDownloads == false)

        let plan = StoragePlanner.plan(input)
        #expect(Set(plan.toDownload.map(\.mediaId)) == ["bookAllow", "cellEp"])
        #expect(plan.toDownload.allSatisfy { $0.allowsCellular })

        var onWiFi = input
        onWiFi.onWiFi = true
        #expect(Set(StoragePlanner.plan(onWiFi).toDownload.map(\.mediaId)) == ["bookAllow", "bookInherit", "cellEp", "wifiEp"])
    }

    @Test("In-flight received bytes are not double-counted against free space")
    func inFlightBytesNotDoubleCounted() {
        let input = StoragePlannerInput(
            audiobooks: [book("existing", bytes: 500 * MB), book("downloading", bytes: 1 * GB)],
            states: ["existing": inProgress("existing"), "downloading": inProgress("downloading")],
            localMedia: [
                "existing": downloaded("existing", bytes: 500 * MB),
                "downloading": LocalMedia(mediaId: "downloading", mediaKind: .audiobook, sizeBytes: 1 * GB, state: .downloading),
            ],
            availableDiskBytes: 2 * GB + 300 * MB,
            inFlightReceivedBytes: ["downloading": 800 * MB],
            onWiFi: true
        )
        let plan = StoragePlanner.plan(input)
        // Remaining for "downloading" is 200 MB, which fits in the 300 MB above the 2 GB floor -> zero evictions.
        #expect(plan.toEvict.isEmpty)
    }

    @Test("User-removed items, failed retries under backoff, and space-evicted items with small catalog estimates do not thrash")
    func tombstonesAndRetryBackoff() {
        var settings = StorageSettings()
        settings.budgetBytes = 100 * MB
        let show = Podcast(id: "p", feedUrl: "https://p", title: "P", createdAt: epoch.addingTimeInterval(-10 * 86400))
        let removedEp = episode("removed", podcast: "p", bytes: 20 * MB, daysAgo: 0)
        let failedBackoff = episode("backoff", podcast: "p", bytes: 20 * MB, daysAgo: 1)
        let evictedRealBig = episode("big", podcast: "p", bytes: 10 * MB, daysAgo: 2)
        let input = StoragePlannerInput(
            settings: settings,
            podcasts: [show],
            episodes: [removedEp, failedBackoff, evictedRealBig],
            localMedia: [
                "removed": LocalMedia(mediaId: "removed", mediaKind: .episode, state: .removed, userRemoved: true),
                "backoff": LocalMedia(
                    mediaId: "backoff", mediaKind: .episode, state: .failed, retryCount: 2,
                    nextRetryAt: epoch.addingTimeInterval(600)
                ),
                "big": LocalMedia(
                    mediaId: "big", mediaKind: .episode, sizeBytes: 110 * MB, state: .removed,
                    evictedForSpaceBytes: 110 * MB
                ),
            ],
            availableDiskBytes: 100 * GB,
            onWiFi: true,
            now: epoch
        )
        let plan = StoragePlanner.plan(input)
        #expect(plan.toDownload.isEmpty)
    }

    @Test("Per-podcast ad skip overrides route disabled shows directly to RSS and enabled shows to the Mac mirror regardless of global default")
    func perPodcastAdSkipRouting() {
        let host = HostStatus(
            endpointUrl: "https://mac.local:6165",
            hostName: "mac",
            driveName: "Archive",
            driveMounted: true
        )
        let showInherit = Podcast(id: "inherit", feedUrl: "https://a", title: "Inherit", createdAt: epoch.addingTimeInterval(-86400))
        let showOff = Podcast(id: "off", feedUrl: "https://b", title: "Off", overrides: PodcastOverrides(adSkipping: false), createdAt: epoch.addingTimeInterval(-86400))
        let showOn = Podcast(id: "on", feedUrl: "https://c", title: "On", overrides: PodcastOverrides(adSkipping: true), createdAt: epoch.addingTimeInterval(-86400))
        let epInherit = episode("ep-inherit", podcast: "inherit", bytes: 20 * MB, daysAgo: 0)
        let epOff = episode("ep-off", podcast: "off", bytes: 20 * MB, daysAgo: 0)
        let epOn = episode("ep-on", podcast: "on", bytes: 20 * MB, daysAgo: 0)
        let mirrors = [
            "ep-inherit": EpisodeMirror(id: "ep-inherit", status: .ready, audioSizeBytes: 20 * MB, audioHash: "h1"),
            "ep-off": EpisodeMirror(id: "ep-off", status: .ready, audioSizeBytes: 20 * MB, audioHash: "h2"),
            "ep-on": EpisodeMirror(id: "ep-on", status: .ready, audioSizeBytes: 20 * MB, audioHash: "h3"),
        ]

        var hostOn = HostSettings()
        hostOn.adSkippingEnabled = true
        let planGlobalOn = StoragePlanner.plan(StoragePlannerInput(
            hostSettings: hostOn,
            hostStatus: host,
            hostReachable: true,
            mirrors: mirrors,
            podcasts: [showInherit, showOff, showOn],
            episodes: [epInherit, epOff, epOn],
            availableDiskBytes: 100 * GB,
            onWiFi: true,
            now: epoch
        ))
        let sourcesGlobalOn = Dictionary(uniqueKeysWithValues: planGlobalOn.toDownload.map { ($0.mediaId, $0.source) })
        if case .mirror = sourcesGlobalOn["ep-inherit"] {} else { Issue.record("Expected mirror for ep-inherit") }
        #expect(sourcesGlobalOn["ep-off"] == .url(epOff.audioUrl))
        if case .mirror = sourcesGlobalOn["ep-on"] {} else { Issue.record("Expected mirror for ep-on") }

        var hostOff = HostSettings()
        hostOff.adSkippingEnabled = false
        let planGlobalOff = StoragePlanner.plan(StoragePlannerInput(
            hostSettings: hostOff,
            hostStatus: host,
            hostReachable: true,
            mirrors: mirrors,
            podcasts: [showInherit, showOff, showOn],
            episodes: [epInherit, epOff, epOn],
            availableDiskBytes: 100 * GB,
            onWiFi: true,
            now: epoch
        ))
        let sourcesGlobalOff = Dictionary(uniqueKeysWithValues: planGlobalOff.toDownload.map { ($0.mediaId, $0.source) })
        #expect(sourcesGlobalOff["ep-inherit"] == .url(epInherit.audioUrl))
        #expect(sourcesGlobalOff["ep-off"] == .url(epOff.audioUrl))
        if case .mirror = sourcesGlobalOff["ep-on"] {} else { Issue.record("Expected mirror for ep-on when overridden on") }
    }
}
