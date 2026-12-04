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
}
