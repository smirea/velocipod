import Foundation
import Testing
@testable import Core

@Suite("Host mirror & ad skip decisions")
struct HostDownloadDecisionTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeHost(mounted: Bool = true, error: String? = nil) -> HostStatus {
        HostStatus(
            endpointUrl: "https://stefans-mini.tailff2195.ts.net:6165",
            hostName: "stefans-mini",
            driveName: "Sparrow HDD",
            driveMounted: mounted,
            driveTotalBytes: 4_000_000_000_000,
            driveFreeBytes: 2_000_000_000_000,
            lastError: error
        )
    }

    private func makeEpisode(id: String = "ep-1", ageSeconds: TimeInterval = 3600) -> Episode {
        Episode(
            id: id,
            podcastId: "show-1",
            guid: id,
            title: "Episode \(id)",
            publishedAt: now.addingTimeInterval(-ageSeconds),
            durationSeconds: 1800,
            audioUrl: "https://rss.example.com/\(id).mp3",
            audioSizeBytes: 30_000_000
        )
    }

    private func makeMirror(id: String = "ep-1", status: MirrorStatus = .ready, hash: String = "abc123") -> EpisodeMirror {
        EpisodeMirror(
            id: id,
            status: status,
            audioSizeBytes: 30_000_000,
            audioHash: hash,
            durationSeconds: 1800,
            skipSegments: [SkipSegment(startSeconds: 60, endSeconds: 120, kind: .ad, label: "Sponsor")],
            hasTranscript: true,
            processedWith: "grok/grok-4.7/medium"
        )
    }

    @Test("Ad skip segments apply only when local audio came from the mirror or matches its SHA-256 hash")
    func daiSafetyInvariant() {
        let settings = AppSettings()
        let mirror = makeMirror(hash: "canonical-sha")

        let mirrorLocal = LocalMedia(mediaId: "ep-1", mediaKind: .episode, state: .downloaded, audioSource: .mirror, audioHash: "canonical-sha")
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: mirrorLocal, settings: settings).count == 1)

        let staticOriginLocal = LocalMedia(mediaId: "ep-1", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "canonical-sha")
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: staticOriginLocal, settings: settings).count == 1)

        let daiOriginLocal = LocalMedia(mediaId: "ep-1", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "different-dai-sha")
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: daiOriginLocal, settings: settings).isEmpty)

        var disabled = AppSettings()
        disabled.host.adSkippingEnabled = false
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: mirrorLocal, settings: disabled).isEmpty)
    }

    @Test("Background auto-downloads wait for a reachable host on fresh episodes while immediate play falls back to RSS")
    func waitVsImmediateFallback() {
        let host = makeHost()
        let fresh = makeEpisode(ageSeconds: 120)

        let bgRoute = HostDownloadDecision.resolveEpisodeSource(
            episode: fresh, mirror: nil, host: host, hostReachable: true, adSkippingEnabled: true, isImmediate: false, now: now
        )
        #expect(bgRoute == .waitForHost)

        let immediateRoute = HostDownloadDecision.resolveEpisodeSource(
            episode: fresh, mirror: nil, host: host, hostReachable: true, adSkippingEnabled: true, isImmediate: true, now: now
        )
        if case .originFallback(let url, _) = immediateRoute {
            #expect(url == fresh.audioUrl)
        } else {
            Issue.record("Expected originFallback for immediate playback, got \(immediateRoute)")
        }

        let offlineRoute = HostDownloadDecision.resolveEpisodeSource(
            episode: fresh, mirror: makeMirror(), host: host, hostReachable: false, adSkippingEnabled: true, isImmediate: false, now: now
        )
        if case .originFallback(let url, _) = offlineRoute {
            #expect(url == fresh.audioUrl)
        } else {
            Issue.record("Expected originFallback when host unreachable, got \(offlineRoute)")
        }
    }

    @Test("Transparent mirror upgrades swap unstarted RSS fallbacks and hash-matched files without swapping in-progress DAI audio")
    func transparentUpgradesPreserveInProgressDAI() {
        let host = makeHost()
        let mirrors = [
            "ep-unstarted": makeMirror(id: "ep-unstarted", hash: "hash-a"),
            "ep-static": makeMirror(id: "ep-static", hash: "hash-b"),
            "ep-dai-listening": makeMirror(id: "ep-dai-listening", hash: "hash-c"),
        ]
        let locals = [
            "ep-unstarted": LocalMedia(mediaId: "ep-unstarted", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "other-a"),
            "ep-static": LocalMedia(mediaId: "ep-static", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "hash-b"),
            "ep-dai-listening": LocalMedia(mediaId: "ep-dai-listening", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "other-c"),
        ]
        let states = [
            "ep-static": MediaState(id: "ep-static", mediaKind: .episode, positionSeconds: 180),
            "ep-dai-listening": MediaState(id: "ep-dai-listening", mediaKind: .episode, positionSeconds: 180),
        ]

        let actions = HostDownloadDecision.upgradeCandidates(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            host: host,
            hostReachable: true,
            activeMediaId: nil,
            adSkippingEnabled: true
        )

        #expect(actions == [
            .markAsMirror(mediaId: "ep-static"),
            .redownloadFromMirror(
                mediaId: "ep-unstarted",
                url: "https://stefans-mini.tailff2195.ts.net:6165/episodes/ep-unstarted/audio"
            ),
        ])
    }

    @Test("Settings notice activates for unmounted drive or fallback episodes and clears once upgraded")
    func settingsNoticeState() {
        let settings = AppSettings()
        let fallbackLocal = [
            "ep-1": LocalMedia(mediaId: "ep-1", mediaKind: .episode, state: .downloaded, audioSource: .origin),
        ]

        let disconnected = HostNoticeState.evaluate(
            host: makeHost(mounted: false),
            localMedia: [:],
            states: [:],
            mirrors: [:],
            settings: settings,
            hostReachable: true,
            lastHostError: nil
        )
        #expect(disconnected.hasWarning)
        #expect(disconnected.badgeText == "!")

        let withFallback = HostNoticeState.evaluate(
            host: makeHost(mounted: true),
            localMedia: fallbackLocal,
            states: [:],
            mirrors: [:],
            settings: settings,
            hostReachable: false,
            lastHostError: "Timed out"
        )
        #expect(withFallback.hasWarning)
        #expect(withFallback.badgeText == "1")
        #expect(withFallback.fallbackEpisodeIds == ["ep-1"])

        let upgradedLocal = [
            "ep-1": LocalMedia(mediaId: "ep-1", mediaKind: .episode, state: .downloaded, audioSource: .mirror),
        ]
        let clean = HostNoticeState.evaluate(
            host: makeHost(mounted: true),
            localMedia: upgradedLocal,
            states: [:],
            mirrors: ["ep-1": makeMirror()],
            settings: settings,
            hostReachable: true,
            lastHostError: nil
        )
        #expect(!clean.hasWarning)
        #expect(clean.badgeText == nil)
    }

    @Test("Pre-host RSS downloads missing a local SHA-256 hash are flagged for backfill when a ready mirror exists, and hash-matched files promote even when the host is unreachable")
    func missingHashBackfillAndOfflineStaticPromotion() {
        let host = makeHost()
        let mirrors = [
            "ep-unhashed-inprogress": makeMirror(id: "ep-unhashed-inprogress", hash: "sha-static"),
            "ep-unhashed-unstarted": makeMirror(id: "ep-unhashed-unstarted", hash: "sha-b"),
            "ep-already-hashed": makeMirror(id: "ep-already-hashed", hash: "sha-c"),
            "ep-pending-mirror": makeMirror(id: "ep-pending-mirror", status: .pending, hash: ""),
            "ep-finished": makeMirror(id: "ep-finished", hash: "sha-done"),
        ]
        let locals = [
            "ep-unhashed-inprogress": LocalMedia(mediaId: "ep-unhashed-inprogress", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
            "ep-unhashed-unstarted": LocalMedia(mediaId: "ep-unhashed-unstarted", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: ""),
            "ep-already-hashed": LocalMedia(mediaId: "ep-already-hashed", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "sha-c"),
            "ep-pending-mirror": LocalMedia(mediaId: "ep-pending-mirror", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
            "ep-finished": LocalMedia(mediaId: "ep-finished", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
        ]
        let states = [
            "ep-unhashed-inprogress": MediaState(id: "ep-unhashed-inprogress", mediaKind: .episode, positionSeconds: 240),
            "ep-finished": MediaState(id: "ep-finished", mediaKind: .episode, isFinished: true),
        ]

        let needHash = HostDownloadDecision.episodesNeedingHash(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            adSkippingEnabled: true
        )
        #expect(needHash == ["ep-unhashed-inprogress", "ep-unhashed-unstarted"])

        let offlineActions = HostDownloadDecision.upgradeCandidates(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            host: host,
            hostReachable: false,
            activeMediaId: nil,
            adSkippingEnabled: true
        )
        #expect(offlineActions == [.markAsMirror(mediaId: "ep-already-hashed")])
    }

    @Test("Downloaded RSS fallback episodes without an active or ready mirror request processing from a reachable mounted host, while failed mirrors only re-request on explicit retry")
    func hostProcessingRequestsForUnmirroredFallbacks() {
        let idleHost = makeHost()
        var busyHost = makeHost()
        busyHost.queueDepth = 2
        busyHost.processingEpisodeId = "ep-processing"

        let locals = [
            "ep-nil": LocalMedia(mediaId: "ep-nil", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-evicted": LocalMedia(mediaId: "ep-evicted", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-pending": LocalMedia(mediaId: "ep-pending", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-processing": LocalMedia(mediaId: "ep-processing", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-ready": LocalMedia(mediaId: "ep-ready", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-failed": LocalMedia(mediaId: "ep-failed", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-archived": LocalMedia(mediaId: "ep-archived", mediaKind: .episode, state: .downloaded, audioSource: .origin),
            "ep-mirror": LocalMedia(mediaId: "ep-mirror", mediaKind: .episode, state: .downloaded, audioSource: .mirror),
        ]
        let states = [
            "ep-archived": MediaState(id: "ep-archived", mediaKind: .episode, isArchived: true),
        ]
        let mirrors: [String: EpisodeMirror] = [
            "ep-evicted": makeMirror(id: "ep-evicted", status: .evicted),
            "ep-pending": makeMirror(id: "ep-pending", status: .pending),
            "ep-processing": makeMirror(id: "ep-processing", status: .processing),
            "ep-ready": makeMirror(id: "ep-ready", status: .ready),
            "ep-failed": makeMirror(id: "ep-failed", status: .failed),
        ]

        let autoWhileBusy = HostDownloadDecision.episodesNeedingHostProcessing(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            host: busyHost,
            hostReachable: true,
            adSkippingEnabled: true,
            includeFailed: false
        )
        #expect(autoWhileBusy == ["ep-evicted", "ep-nil"])

        let autoWhileIdle = HostDownloadDecision.episodesNeedingHostProcessing(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            host: idleHost,
            hostReachable: true,
            adSkippingEnabled: true,
            includeFailed: false
        )
        #expect(autoWhileIdle == ["ep-evicted", "ep-nil", "ep-pending"])

        let explicitRetry = HostDownloadDecision.episodesNeedingHostProcessing(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            host: busyHost,
            hostReachable: true,
            adSkippingEnabled: true,
            includeFailed: true
        )
        #expect(explicitRetry == ["ep-evicted", "ep-failed", "ep-nil"])

        let unreachable = HostDownloadDecision.episodesNeedingHostProcessing(
            localMedia: locals,
            states: states,
            mirrors: mirrors,
            host: idleHost,
            hostReachable: false,
            adSkippingEnabled: true,
            includeFailed: true
        )
        #expect(unreachable.isEmpty)
    }

    @Test("Confirmed in-progress DAI fallbacks do not raise a warning badge on their own, while unhashed fallbacks and failed mirrors do")
    func noticeSeparatesConfirmedInProgressDAIFromActionableIssues() {
        let settings = AppSettings()
        let host = makeHost()

        let confirmedDAI = HostNoticeState.evaluate(
            host: host,
            localMedia: [
                "ep-dai": LocalMedia(mediaId: "ep-dai", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "local-dai-hash"),
            ],
            states: [
                "ep-dai": MediaState(id: "ep-dai", mediaKind: .episode, positionSeconds: 300),
            ],
            mirrors: [
                "ep-dai": makeMirror(id: "ep-dai", status: .ready, hash: "host-canonical-hash"),
            ],
            settings: settings,
            hostReachable: true,
            lastHostError: nil
        )
        #expect(!confirmedDAI.hasWarning)
        #expect(confirmedDAI.badgeText == nil)
        #expect(confirmedDAI.keptInProgressFallbackEpisodeIds == ["ep-dai"])
        #expect(confirmedDAI.upgradeableFallbackEpisodeIds.isEmpty)

        let unhashedInProgress = HostNoticeState.evaluate(
            host: host,
            localMedia: [
                "ep-prehost": LocalMedia(mediaId: "ep-prehost", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
            ],
            states: [
                "ep-prehost": MediaState(id: "ep-prehost", mediaKind: .episode, positionSeconds: 300),
            ],
            mirrors: [
                "ep-prehost": makeMirror(id: "ep-prehost", status: .ready, hash: "host-canonical-hash"),
            ],
            settings: settings,
            hostReachable: true,
            lastHostError: nil
        )
        #expect(unhashedInProgress.hasWarning)
        #expect(unhashedInProgress.badgeText == "1")
        #expect(unhashedInProgress.upgradeableFallbackEpisodeIds == ["ep-prehost"])

        let failedOnly = HostNoticeState.evaluate(
            host: host,
            localMedia: [:],
            states: [:],
            mirrors: [
                "ep-fail": makeMirror(id: "ep-fail", status: .failed),
            ],
            settings: settings,
            hostReachable: true,
            lastHostError: nil
        )
        #expect(failedOnly.hasWarning)
        #expect(failedOnly.badgeText == "1")
        #expect(failedOnly.failedMirrorEpisodeIds == ["ep-fail"])
    }

    @Test("Pending episodes prioritize active upgrades and host processing, distinguish all states, and let a retry override a prior failure until a newer failure arrives")
    func pendingEpisodesResolutionAndOrdering() {
        var host = makeHost()
        host.processingEpisodeId = "ep-processing"
        let t1 = now.addingTimeInterval(-600)
        let t2 = now.addingTimeInterval(-300)

        let inputs = [
            HostPendingEpisodeInput(
                id: "ep-kept-dai", title: "DAI", showTitle: "Show", publishedAt: now,
                isSubscribedShow: true, isDownloadedLocally: true, localAudioSource: .origin, localAudioHash: "local-dai",
                isInProgress: true, isFinished: false, isArchived: false,
                mirrorStatus: .ready, mirrorAudioHash: "mirror-hash", mirrorError: nil, mirrorUpdatedAt: t1
            ),
            HostPendingEpisodeInput(
                id: "ep-failed-retried", title: "Retried", showTitle: "Show", publishedAt: now,
                isSubscribedShow: true, isDownloadedLocally: true, localAudioSource: .origin, localAudioHash: "x",
                isInProgress: false, isFinished: false, isArchived: false,
                mirrorStatus: .failed, mirrorAudioHash: nil, mirrorError: "Timed out", mirrorUpdatedAt: t1
            ),
            HostPendingEpisodeInput(
                id: "ep-failed-again", title: "Failed Again", showTitle: "Show", publishedAt: now,
                isSubscribedShow: true, isDownloadedLocally: false, localAudioSource: nil, localAudioHash: nil,
                isInProgress: false, isFinished: false, isArchived: false,
                mirrorStatus: .failed, mirrorAudioHash: nil, mirrorError: "Bad feed", mirrorUpdatedAt: t2
            ),
            HostPendingEpisodeInput(
                id: "ep-processing", title: "Processing", showTitle: "Show", publishedAt: now,
                isSubscribedShow: true, isDownloadedLocally: false, localAudioSource: nil, localAudioHash: nil,
                isInProgress: false, isFinished: false, isArchived: false,
                mirrorStatus: .processing, mirrorAudioHash: nil, mirrorError: nil, mirrorUpdatedAt: t1
            ),
            HostPendingEpisodeInput(
                id: "ep-upgrading", title: "Upgrading", showTitle: "Show", publishedAt: now,
                isSubscribedShow: true, isDownloadedLocally: true, localAudioSource: .origin, localAudioHash: "old",
                isInProgress: false, isFinished: false, isArchived: false,
                mirrorStatus: .ready, mirrorAudioHash: "new", mirrorError: nil, mirrorUpdatedAt: t1
            ),
            HostPendingEpisodeInput(
                id: "ep-ready-wifi", title: "WiFi Wait", showTitle: "Show", publishedAt: now,
                isSubscribedShow: true, isDownloadedLocally: true, localAudioSource: .origin, localAudioHash: "old",
                isInProgress: false, isFinished: false, isArchived: false,
                mirrorStatus: .ready, mirrorAudioHash: "new", mirrorError: nil, mirrorUpdatedAt: t1
            ),
        ]

        let resolved = HostDownloadDecision.pendingEpisodes(
            inputs: inputs,
            host: host,
            hostReachable: true,
            onWiFi: false,
            adSkippingEnabled: true,
            upgradingIds: ["ep-upgrading"],
            requestedMirrors: [
                "ep-failed-retried": HostProcessRequest(requestedAt: now, baselineMirrorUpdatedAt: t1, baselineHostUpdatedAt: t1),
                "ep-failed-again": HostProcessRequest(requestedAt: now, baselineMirrorUpdatedAt: t1, baselineHostUpdatedAt: t1),
            ],
            now: now
        )

        #expect(resolved.map(\.id) == [
            "ep-upgrading",
            "ep-processing",
            "ep-failed-retried",
            "ep-failed-again",
            "ep-ready-wifi",
            "ep-kept-dai",
        ])
        #expect(resolved.map(\.status) == [
            .upgrading,
            .processingOnHost,
            .queuedOnHost,
            .failed("Bad feed"),
            .waitingForWiFi,
            .keptInProgress,
        ])
    }

    @Test("Automatic mirror upgrades honor per-show and per-episode cellular overrides while manual upgrades override them")
    func mirrorUpgradesHonorCellularOverrides() {
        var globalCellular = AppSettings()
        globalCellular.storage.allowCellularDownloads = true
        var wifiOnlyShow = Podcast(id: "show-wifi", feedUrl: "https://a.test/feed", title: "WiFi Only")
        wifiOnlyShow.overrides.cellularOverride = .wifiOnly
        let episodeAllow = MediaState(id: "ep-1", mediaKind: .episode, overrides: MediaOverrides(cellularOverride: .allow))

        #expect(!HostDownloadDecision.canRedownloadMirrorUpgrade(
            onWiFi: false,
            allowCellularOverride: false,
            settings: globalCellular,
            podcast: wifiOnlyShow,
            state: nil
        ))
        #expect(HostDownloadDecision.canRedownloadMirrorUpgrade(
            onWiFi: false,
            allowCellularOverride: false,
            settings: globalCellular,
            podcast: wifiOnlyShow,
            state: episodeAllow
        ))
        #expect(HostDownloadDecision.canRedownloadMirrorUpgrade(
            onWiFi: false,
            allowCellularOverride: true,
            settings: globalCellular,
            podcast: wifiOnlyShow,
            state: nil
        ))
        #expect(HostDownloadDecision.canRedownloadMirrorUpgrade(
            onWiFi: true,
            allowCellularOverride: false,
            settings: globalCellular,
            podcast: wifiOnlyShow,
            state: nil
        ))
    }

    @Test("Accepted host processing requests expire once evicted after request or once an idle host leaves them unqueued")
    func hostRequestsExpireWhenDroppedOrIdle() {
        let t0 = now.addingTimeInterval(-60)
        let t1 = now.addingTimeInterval(-30)
        let t2 = now.addingTimeInterval(-10)
        let request = HostProcessRequest(requestedAt: t1, baselineMirrorUpdatedAt: t0, baselineHostUpdatedAt: t0)

        var idleSameStamp = makeHost()
        idleSameStamp.updatedAt = t0
        var idleNewerStamp = makeHost()
        idleNewerStamp.updatedAt = t2
        var busyHost = makeHost()
        busyHost.queueDepth = 2
        busyHost.processingEpisodeId = "other-ep"
        busyHost.updatedAt = t2

        // While host is busy on another episode, an unconfirmed request stays live.
        #expect(HostDownloadDecision.isHostRequestLive(request, mirrorStatus: nil, mirrorUpdatedAt: nil, host: busyHost, now: now))

        // If the host evicts the mirror after our request, it expires immediately even if busy.
        #expect(!HostDownloadDecision.isHostRequestLive(request, mirrorStatus: .evicted, mirrorUpdatedAt: t2, host: busyHost, now: now))

        // If the host publishes an idle status after our request without picking it up, it expires immediately.
        #expect(!HostDownloadDecision.isHostRequestLive(request, mirrorStatus: nil, mirrorUpdatedAt: nil, host: idleNewerStamp, now: t2))

        // If the host stays idle with unchanged host_status, the request stays live briefly then expires past the grace window.
        #expect(HostDownloadDecision.isHostRequestLive(request, mirrorStatus: nil, mirrorUpdatedAt: nil, host: idleSameStamp, now: t1.addingTimeInterval(5)))
        #expect(!HostDownloadDecision.isHostRequestLive(request, mirrorStatus: nil, mirrorUpdatedAt: nil, host: idleSameStamp, now: t1.addingTimeInterval(20)))
    }

    @MainActor
    @Test("Database queries partition confirmed in-progress DAI from upgradeable fallbacks and surface active, queued, and subscribed failed mirrors")
    func databaseQueriesFilterAndPartitionAccurately() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "velocipod-host-query-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LocalStore(unsyncedAt: dir.appending(path: "test.sqlite"))

        var host = makeHost()
        host.processingEpisodeId = "ep-processing"
        store.put(host)
        store.put(Podcast(id: "show-sub", feedUrl: "https://a.test/feed", title: "Subscribed", isSubscribed: true))
        store.put(Podcast(id: "show-unsub", feedUrl: "https://b.test/feed", title: "Unsubscribed", isSubscribed: false))

        for (id, pod) in [
            ("ep-dai", "show-sub"),
            ("ep-prehost", "show-sub"),
            ("ep-processing", "show-sub"),
            ("ep-queued", "show-sub"),
            ("ep-failed-sub", "show-sub"),
            ("ep-failed-unsub", "show-unsub"),
            ("ep-done", "show-sub"),
        ] {
            store.put(Episode(id: id, podcastId: pod, guid: id, title: "Title \(id)", publishedAt: now, audioUrl: "https://a.test/\(id).mp3"))
        }

        store.saveLocalMedia(LocalMedia(mediaId: "ep-dai", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: "local-dai"))
        store.saveLocalMedia(LocalMedia(mediaId: "ep-prehost", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil))
        store.saveLocalMedia(LocalMedia(mediaId: "ep-done", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil))

        store.updateMediaState(id: "ep-dai", kind: .episode) { $0.positionSeconds = 120 }
        store.updateMediaState(id: "ep-prehost", kind: .episode) { $0.positionSeconds = 120 }
        store.updateMediaState(id: "ep-done", kind: .episode) { $0.isFinished = true }

        store.put(makeMirror(id: "ep-dai", status: .ready, hash: "host-canonical"))
        store.put(makeMirror(id: "ep-prehost", status: .ready, hash: "host-canonical"))
        store.put(makeMirror(id: "ep-processing", status: .processing, hash: ""))
        store.put(makeMirror(id: "ep-queued", status: .pending, hash: ""))
        store.put(makeMirror(id: "ep-failed-sub", status: .failed, hash: ""))
        store.put(makeMirror(id: "ep-failed-unsub", status: .failed, hash: ""))
        try await store.write { _ in }.value

        let noticeSnapshot = try store.readBlocking { try HostNoticeSnapshot.current.fetch($0) }
        #expect(noticeSnapshot.keptInProgressFallbackEpisodeIds == ["ep-dai"])
        #expect(noticeSnapshot.upgradeableFallbackEpisodeIds == ["ep-prehost"])
        #expect(noticeSnapshot.failedMirrorEpisodeIds == ["ep-failed-sub"])

        let candidates = try store.readBlocking { try HostPendingEpisodeInput.candidates.fetch($0) }
        let resolved = HostDownloadDecision.pendingEpisodes(
            inputs: candidates,
            host: noticeSnapshot.host,
            hostReachable: true,
            onWiFi: true,
            adSkippingEnabled: true
        )
        #expect(resolved.map(\.id) == [
            "ep-processing",
            "ep-prehost",
            "ep-queued",
            "ep-failed-sub",
            "ep-dai",
        ])
    }

    @MainActor
    @Test("Per-podcast ad skip overrides inherit global setting when nil and override it when explicitly enabled or disabled")
    func perPodcastAdSkipOverrides() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "velocipod-podcast-adskip-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LocalStore(unsyncedAt: dir.appending(path: "test.sqlite"))

        let showInherit = Podcast(id: "show-inherit", feedUrl: "https://a.test/inherit", title: "Inherit")
        let showOff = Podcast(id: "show-off", feedUrl: "https://a.test/off", title: "Off", overrides: PodcastOverrides(adSkipping: false))
        let showOn = Podcast(id: "show-on", feedUrl: "https://a.test/on", title: "On", overrides: PodcastOverrides(adSkipping: true))

        // Legacy JSON missing `adSkipping` decodes cleanly as nil (inherit).
        let legacyJSON = #"{"introSkipSeconds":15,"outroSkipSeconds":0,"priority":1,"sortOrder":"newestFirst","notificationsEnabled":false,"cellularOverride":"inherit"}"#
        let decodedLegacy = try RowJSON.decoder.decode(PodcastOverrides.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.adSkipping == nil)

        var globalOn = AppSettings()
        globalOn.host.adSkippingEnabled = true
        var globalOff = AppSettings()
        globalOff.host.adSkippingEnabled = false

        let mirror = makeMirror(id: "ep-1", hash: "sha-1")
        let mirrorLocal = LocalMedia(mediaId: "ep-1", mediaKind: .episode, state: .downloaded, audioSource: .mirror, audioHash: "sha-1")

        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: mirrorLocal, settings: globalOn, podcast: showInherit).count == 1)
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: mirrorLocal, settings: globalOn, podcast: showOff).isEmpty)
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: mirrorLocal, settings: globalOff, podcast: showInherit).isEmpty)
        #expect(HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: mirrorLocal, settings: globalOff, podcast: showOn).count == 1)

        // Per-episode predicate filtering across hash backfill, host processing, and mirror upgrades.
        let host = makeHost()
        let locals = [
            "ep-inherit": LocalMedia(mediaId: "ep-inherit", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
            "ep-off": LocalMedia(mediaId: "ep-off", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
            "ep-on": LocalMedia(mediaId: "ep-on", mediaKind: .episode, state: .downloaded, audioSource: .origin, audioHash: nil),
        ]
        let readyMirrors = [
            "ep-inherit": makeMirror(id: "ep-inherit", hash: "h1"),
            "ep-off": makeMirror(id: "ep-off", hash: "h2"),
            "ep-on": makeMirror(id: "ep-on", hash: "h3"),
        ]
        let podcastByEp = ["ep-inherit": showInherit, "ep-off": showOff, "ep-on": showOn]
        let predicateGlobalOn: (String) -> Bool = { globalOn.skipsAds(for: podcastByEp[$0]) }
        let predicateGlobalOff: (String) -> Bool = { globalOff.skipsAds(for: podcastByEp[$0]) }

        #expect(HostDownloadDecision.episodesNeedingHash(localMedia: locals, states: [:], mirrors: readyMirrors, isAdSkippingEnabled: predicateGlobalOn) == ["ep-inherit", "ep-on"])
        #expect(HostDownloadDecision.episodesNeedingHash(localMedia: locals, states: [:], mirrors: readyMirrors, isAdSkippingEnabled: predicateGlobalOff) == ["ep-on"])

        #expect(HostDownloadDecision.episodesNeedingHostProcessing(localMedia: locals, states: [:], mirrors: [:], host: host, hostReachable: true, isAdSkippingEnabled: predicateGlobalOn) == ["ep-inherit", "ep-on"])
        #expect(HostDownloadDecision.episodesNeedingHostProcessing(localMedia: locals, states: [:], mirrors: [:], host: host, hostReachable: true, isAdSkippingEnabled: predicateGlobalOff) == ["ep-on"])

        let upgradesOn = HostDownloadDecision.upgradeCandidates(localMedia: locals, states: [:], mirrors: readyMirrors, host: host, hostReachable: true, activeMediaId: nil, isAdSkippingEnabled: predicateGlobalOn)
        #expect(upgradesOn.map {
            switch $0 {
            case .markAsMirror(let id), .redownloadFromMirror(let id, _): id
            }
        } == ["ep-inherit", "ep-on"])

        let upgradesOff = HostDownloadDecision.upgradeCandidates(localMedia: locals, states: [:], mirrors: readyMirrors, host: host, hostReachable: true, activeMediaId: nil, isAdSkippingEnabled: predicateGlobalOff)
        #expect(upgradesOff.map {
            switch $0 {
            case .markAsMirror(let id), .redownloadFromMirror(let id, _): id
            }
        } == ["ep-on"])

        // Database queries (HostNoticeSnapshot + HostPendingEpisodeInput) exclude shows with ad skipping Off
        // and still surface shows overridden On even when global ad skipping is Off.
        store.put(host)
        store.put(showInherit)
        store.put(showOff)
        store.put(showOn)
        store.put(Episode(id: "ep-inherit", podcastId: "show-inherit", guid: "ep-inherit", title: "Inherit", publishedAt: now, audioUrl: "https://a.test/1.mp3"))
        store.put(Episode(id: "ep-off", podcastId: "show-off", guid: "ep-off", title: "Off", publishedAt: now, audioUrl: "https://a.test/2.mp3"))
        store.put(Episode(id: "ep-on", podcastId: "show-on", guid: "ep-on", title: "On", publishedAt: now, audioUrl: "https://a.test/3.mp3"))
        store.saveLocalMedia(LocalMedia(mediaId: "ep-inherit", mediaKind: .episode, state: .downloaded, audioSource: .origin))
        store.saveLocalMedia(LocalMedia(mediaId: "ep-off", mediaKind: .episode, state: .downloaded, audioSource: .origin))
        store.saveLocalMedia(LocalMedia(mediaId: "ep-on", mediaKind: .episode, state: .downloaded, audioSource: .origin))
        try await store.write { _ in }.value

        let snapGlobalOn = try store.readBlocking { try HostNoticeSnapshot.current.fetch($0) }
        #expect(snapGlobalOn.upgradeableFallbackEpisodeIds == ["ep-inherit", "ep-on"])
        let pendingGlobalOn = HostDownloadDecision.pendingEpisodes(
            inputs: try store.readBlocking { try HostPendingEpisodeInput.candidates.fetch($0) },
            host: snapGlobalOn.host,
            hostReachable: true,
            onWiFi: true,
            adSkippingEnabled: true
        )
        #expect(Set(pendingGlobalOn.map(\.id)) == ["ep-inherit", "ep-on"])

        store.updateSettings { $0.host.adSkippingEnabled = false }
        try await store.write { _ in }.value

        let snapGlobalOff = try store.readBlocking { try HostNoticeSnapshot.current.fetch($0) }
        #expect(snapGlobalOff.adSkippingEnabled == true)
        #expect(snapGlobalOff.upgradeableFallbackEpisodeIds == ["ep-on"])
        let pendingGlobalOff = HostDownloadDecision.pendingEpisodes(
            inputs: try store.readBlocking { try HostPendingEpisodeInput.candidates.fetch($0) },
            host: snapGlobalOff.host,
            hostReachable: true,
            onWiFi: true,
            adSkippingEnabled: false
        )
        #expect(pendingGlobalOff.map(\.id) == ["ep-on"])
    }
}
