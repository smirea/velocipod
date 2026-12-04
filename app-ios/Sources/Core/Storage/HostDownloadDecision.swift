import Foundation
import GRDB

struct HostNoticeSnapshot: Equatable, Sendable {
    var host: HostStatus?
    var adSkippingEnabled: Bool = true
    var fallbackEpisodeIds: [String] = []
    var failedMirrorEpisodeIds: [String] = []

    static let empty = HostNoticeSnapshot()

    func evaluate(hostReachable: Bool, lastHostError: String?) -> HostNoticeState {
        var settings = AppSettings()
        settings.host.adSkippingEnabled = adSkippingEnabled
        let locals = Dictionary(
            fallbackEpisodeIds.map { ($0, LocalMedia(mediaId: $0, mediaKind: .episode, state: .downloaded, audioSource: .origin)) },
            uniquingKeysWith: { a, _ in a }
        )
        let mirrors = Dictionary(
            failedMirrorEpisodeIds.map { ($0, EpisodeMirror(id: $0, status: .failed)) },
            uniquingKeysWith: { a, _ in a }
        )
        return HostNoticeState.evaluate(
            host: host,
            localMedia: locals,
            states: [:],
            mirrors: mirrors,
            settings: settings,
            hostReachable: hostReachable,
            lastHostError: lastHostError
        )
    }

    /// Lightweight query used by `RootView` and `SettingsTabView`; GRDB deduplicates identical snapshots so
    /// playback position ticks never invalidate the tab bar.
    static let current = DatabaseQuery<HostNoticeSnapshot>(.empty) { db in
        let host = try HostStatus.fetchOne(db, key: HostStatus.rowID)
        let settings = try AppSettings.fetchOne(db, key: AppSettings.rowID) ?? AppSettings()
        let fallbackIds = try String.fetchAll(db, sql: """
            SELECT lm.media_id FROM local_media lm
            LEFT JOIN media_state ms ON ms.id = lm.media_id
            WHERE lm.media_kind = 'episode'
              AND lm.state = 'downloaded'
              AND lm.audio_source = 'origin'
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
            ORDER BY lm.media_id ASC
        """)
        let failedIds = try String.fetchAll(db, sql: """
            SELECT em.id FROM episode_mirrors em
            LEFT JOIN media_state ms ON ms.id = em.id
            WHERE em.status = 'failed'
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
            ORDER BY em.id ASC
        """)
        return HostNoticeSnapshot(
            host: host,
            adSkippingEnabled: settings.host.adSkippingEnabled,
            fallbackEpisodeIds: fallbackIds,
            failedMirrorEpisodeIds: failedIds
        )
    }
}

enum HostEpisodeDownloadRoute: Equatable, Sendable {
    case mirror(url: String, fallbackURL: String)
    case waitForHost
    case originFallback(url: String, reason: String)
    case origin(url: String)
}

enum HostMirrorUpgradeAction: Equatable, Sendable {
    /// Local RSS bytes already have the same SHA-256 as the Mac mirror (static feed); promote without re-downloading.
    case markAsMirror(mediaId: String)
    /// Local RSS file is unstarted and not currently playing; swap it transparently with the Mac mirror.
    case redownloadFromMirror(mediaId: String, url: String)
}

struct HostNoticeState: Equatable, Sendable {
    var hasWarning: Bool = false
    var badgeText: String? = nil
    var headline: String? = nil
    var detail: String? = nil
    var fallbackEpisodeIds: [String] = []
    var failedMirrorEpisodeIds: [String] = []

    static let none = HostNoticeState()

    static func evaluate(
        host: HostStatus?,
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        settings: AppSettings,
        hostReachable: Bool,
        lastHostError: String?
    ) -> HostNoticeState {
        guard settings.host.adSkippingEnabled, let host, !host.endpointUrl.isEmpty else {
            return .none
        }

        let fallbackIds = localMedia.values
            .filter { row in
                guard row.mediaKind == .episode, row.state == .downloaded, row.audioSource == .origin else { return false }
                let state = states[row.mediaId]
                return state?.isFinished != true && state?.isArchived != true
            }
            .map(\.mediaId)
            .sorted()

        let failedIds = mirrors.values
            .filter { mirror in
                guard mirror.status == .failed else { return false }
                let state = states[mirror.id]
                return state?.isFinished != true && state?.isArchived != true
            }
            .map(\.id)
            .sorted()

        let hostName = host.hostName.isEmpty ? "Home Mac" : host.hostName

        if !host.driveMounted {
            return HostNoticeState(
                hasWarning: true,
                badgeText: fallbackIds.isEmpty ? "!" : "\(fallbackIds.count)",
                headline: "Archive Drive Disconnected",
                detail: host.lastError ?? "External drive \"\(host.driveName)\" is not mounted on \(hostName).",
                fallbackEpisodeIds: fallbackIds,
                failedMirrorEpisodeIds: failedIds
            )
        }

        if !hostReachable, (!fallbackIds.isEmpty || lastHostError != nil) {
            let reason = lastHostError ?? "Could not reach \(hostName) over Tailscale."
            let extra = fallbackIds.isEmpty
                ? ""
                : " \(fallbackIds.count) \(fallbackIds.count == 1 ? "episode" : "episodes") downloaded directly with ads."
            return HostNoticeState(
                hasWarning: true,
                badgeText: fallbackIds.isEmpty ? "!" : "\(fallbackIds.count)",
                headline: "Home Server Unreachable",
                detail: "\(reason)\(extra)",
                fallbackEpisodeIds: fallbackIds,
                failedMirrorEpisodeIds: failedIds
            )
        }

        if !fallbackIds.isEmpty {
            let count = fallbackIds.count
            let detail = lastHostError
                ?? host.lastError
                ?? "\(count) \(count == 1 ? "episode was" : "episodes were") downloaded from the RSS feed with ads. They will upgrade automatically when ready."
            return HostNoticeState(
                hasWarning: true,
                badgeText: "\(count)",
                headline: count == 1 ? "1 Episode Downloaded With Ads" : "\(count) Episodes Downloaded With Ads",
                detail: detail,
                fallbackEpisodeIds: fallbackIds,
                failedMirrorEpisodeIds: failedIds
            )
        }

        if let hostError = host.lastError, !hostError.isEmpty {
            return HostNoticeState(
                hasWarning: true,
                badgeText: "!",
                headline: "Home Server Issue",
                detail: hostError,
                fallbackEpisodeIds: fallbackIds,
                failedMirrorEpisodeIds: failedIds
            )
        }

        return .none
    }
}

enum HostDownloadDecision {
    /// Grace window for background auto-downloads so a brand-new episode lets the Mac finish transcribing before
    /// falling back to the RSS enclosure. Never delays explicit Play or Download taps.
    static let freshEpisodeGraceSeconds: TimeInterval = 15 * 60
    static let transcriptKeyPrefix = "host:episode/"

    static func mirrorAudioURL(endpoint: String, episodeId: String) -> String {
        let base = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
        let escaped = episodeId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? episodeId
        return "\(base)/episodes/\(escaped)/audio"
    }

    static func mirrorTranscriptURL(endpoint: String, episodeId: String) -> String {
        let base = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
        let escaped = episodeId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? episodeId
        return "\(base)/episodes/\(escaped)/transcript"
    }

    static func mirrorTranscriptKey(episodeId: String) -> String {
        "\(transcriptKeyPrefix)\(episodeId)"
    }

    static func episodeIdFromMirrorTranscriptKey(_ key: String) -> String? {
        guard key.hasPrefix(transcriptKeyPrefix) else { return nil }
        let id = String(key.dropFirst(transcriptKeyPrefix.count))
        return id.isEmpty ? nil : id
    }

    static func resolveEpisodeSource(
        episode: Episode,
        mirror: EpisodeMirror?,
        host: HostStatus?,
        hostReachable: Bool,
        adSkippingEnabled: Bool,
        isImmediate: Bool,
        now: Date = .now
    ) -> HostEpisodeDownloadRoute {
        guard adSkippingEnabled, let host, !host.endpointUrl.isEmpty else {
            return .origin(url: episode.audioUrl)
        }

        if mirror?.status == .ready, host.driveMounted, hostReachable {
            return .mirror(
                url: mirrorAudioURL(endpoint: host.endpointUrl, episodeId: episode.id),
                fallbackURL: episode.audioUrl
            )
        }

        if !isImmediate, hostReachable, host.driveMounted {
            if mirror?.status == .processing || mirror?.status == .pending {
                return .waitForHost
            }
            if mirror == nil, now.timeIntervalSince(episode.publishedAt) < freshEpisodeGraceSeconds {
                return .waitForHost
            }
        }

        let hostName = host.hostName.isEmpty ? "Home Mac" : host.hostName
        let reason: String = if !hostReachable {
            "\(hostName) is unreachable"
        } else if !host.driveMounted {
            host.lastError ?? "Archive drive \(host.driveName) is not mounted"
        } else if mirror?.status == .failed {
            mirror?.error ?? "Ad processing failed on \(hostName)"
        } else if mirror?.status == .processing || mirror?.status == .pending {
            "Still processing ads on \(hostName)"
        } else {
            "Not yet mirrored on \(hostName)"
        }
        return .originFallback(url: episode.audioUrl, reason: reason)
    }

    /// DAI safety invariant: ad timestamps from the Mac host only apply when the local file came from the Mac mirror
    /// or has a matching SHA-256 hash, so dynamically inserted ads never shift skip windows into real content.
    static func effectiveAdSkips(
        mirror: EpisodeMirror?,
        local: LocalMedia?,
        settings: AppSettings
    ) -> [SkipSegment] {
        guard settings.host.adSkippingEnabled,
              let mirror,
              mirror.status == .ready,
              !mirror.skipSegments.isEmpty,
              let local,
              local.state == .downloaded
        else {
            return []
        }
        let hashMatches = !mirror.audioHash.isEmpty && local.audioHash == mirror.audioHash
        guard local.audioSource == .mirror || hashMatches else {
            return []
        }
        return mirror.skipSegments.filter { $0.enabled && $0.endSeconds > $0.startSeconds }
    }

    /// Finds downloaded RSS fallback episodes that can be transparently upgraded to the Mac mirror once it is ready.
    /// Never swaps an in-progress DAI episode (different SHA-256) so saved playback positions never jump mid-listen.
    static func upgradeCandidates(
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        host: HostStatus?,
        hostReachable: Bool,
        activeMediaId: String?,
        adSkippingEnabled: Bool
    ) -> [HostMirrorUpgradeAction] {
        guard adSkippingEnabled, let host, !host.endpointUrl.isEmpty, host.driveMounted, hostReachable else {
            return []
        }
        var actions: [HostMirrorUpgradeAction] = []
        for row in localMedia.values.sorted(by: { $0.mediaId < $1.mediaId }) {
            guard row.mediaKind == .episode, row.state == .downloaded, row.audioSource == .origin else { continue }
            guard let mirror = mirrors[row.mediaId], mirror.status == .ready else { continue }
            let state = states[row.mediaId]
            if state?.isFinished == true || state?.isArchived == true { continue }

            if !mirror.audioHash.isEmpty, row.audioHash == mirror.audioHash {
                actions.append(.markAsMirror(mediaId: row.mediaId))
                continue
            }

            if row.mediaId == activeMediaId { continue }
            if state?.isInProgress == true { continue }

            actions.append(.redownloadFromMirror(
                mediaId: row.mediaId,
                url: mirrorAudioURL(endpoint: host.endpointUrl, episodeId: row.mediaId)
            ))
        }
        return actions
    }
}
