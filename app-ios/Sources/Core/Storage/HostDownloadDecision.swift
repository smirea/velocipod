import Foundation
import GRDB

struct HostNoticeSnapshot: Equatable, Sendable {
    var host: HostStatus?
    var adSkippingEnabled: Bool = true
    var upgradeableFallbackEpisodeIds: [String] = []
    var keptInProgressFallbackEpisodeIds: [String] = []
    var failedMirrorEpisodeIds: [String] = []

    var fallbackEpisodeIds: [String] {
        (upgradeableFallbackEpisodeIds + keptInProgressFallbackEpisodeIds).sorted()
    }

    static let empty = HostNoticeSnapshot()

    func evaluate(hostReachable: Bool, lastHostError: String?) -> HostNoticeState {
        HostNoticeState.evaluate(
            host: host,
            upgradeableFallbackIds: upgradeableFallbackEpisodeIds,
            keptInProgressFallbackIds: keptInProgressFallbackEpisodeIds,
            failedMirrorIds: failedMirrorEpisodeIds,
            adSkippingEnabled: adSkippingEnabled,
            hostReachable: hostReachable,
            lastHostError: lastHostError
        )
    }

    /// Lightweight query used by `RootView` and `SettingsTabView`; GRDB deduplicates identical snapshots so
    /// playback position ticks never invalidate the tab bar.
    static let current = DatabaseQuery<HostNoticeSnapshot>(.empty) { db in
        let host = try HostStatus.fetchOne(db, key: HostStatus.rowID)
        let settings = try AppSettings.fetchOne(db, key: AppSettings.rowID) ?? AppSettings()
        let podcasts = Dictionary(
            try Podcast.fetchAll(db).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let fallbackRows = try Row.fetchAll(db, sql: """
            SELECT
                lm.media_id AS id,
                e.podcast_id AS podcast_id,
                CASE WHEN coalesce(ms.position_seconds, 0) > 5 THEN 1 ELSE 0 END AS is_in_progress,
                coalesce(lm.audio_hash, '') AS local_hash,
                em.status AS mirror_status,
                coalesce(em.audio_hash, '') AS mirror_hash
            FROM local_media lm
            JOIN episodes e ON e.id = lm.media_id
            LEFT JOIN media_state ms ON ms.id = lm.media_id
            LEFT JOIN episode_mirrors em ON em.id = lm.media_id
            WHERE lm.media_kind = 'episode'
              AND lm.state = 'downloaded'
              AND lm.audio_source = 'origin'
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
            ORDER BY lm.media_id ASC
        """)
        var upgradeable: [String] = []
        var keptInProgress: [String] = []
        for row in fallbackRows {
            let id: String = row["id"]
            let podcastId: String? = row["podcast_id"]
            guard settings.skipsAds(for: podcastId.flatMap { podcasts[$0] }) else { continue }
            let inProgress = (row["is_in_progress"] as Int? ?? 0) != 0
            let localHash: String = row["local_hash"] ?? ""
            let mirrorStatus = (row["mirror_status"] as String?).flatMap(MirrorStatus.init(rawValue:))
            let mirrorHash: String = row["mirror_hash"] ?? ""
            if HostDownloadDecision.isConfirmedInProgressDAI(
                isInProgress: inProgress,
                localAudioHash: localHash,
                mirrorStatus: mirrorStatus,
                mirrorAudioHash: mirrorHash
            ) {
                keptInProgress.append(id)
            } else {
                upgradeable.append(id)
            }
        }
        let failedRows = try Row.fetchAll(db, sql: """
            SELECT em.id AS id, e.podcast_id AS podcast_id
            FROM episode_mirrors em
            JOIN episodes e ON e.id = em.id
            LEFT JOIN podcasts p ON p.id = e.podcast_id
            LEFT JOIN media_state ms ON ms.id = em.id
            LEFT JOIN local_media lm ON lm.media_id = em.id AND lm.state = 'downloaded'
            WHERE em.status = 'failed'
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
              AND (coalesce(p.is_subscribed, 0) = 1 OR lm.media_id IS NOT NULL)
            ORDER BY em.id ASC
        """)
        let failedIds: [String] = failedRows.compactMap { row in
            let id: String = row["id"]
            let podcastId: String? = row["podcast_id"]
            guard settings.skipsAds(for: podcastId.flatMap { podcasts[$0] }) else { return nil }
            return id
        }
        let anyAdSkippingEnabled = settings.host.adSkippingEnabled
            || podcasts.values.contains { $0.isSubscribed && $0.overrides.adSkipping == true }
            || !upgradeable.isEmpty
            || !keptInProgress.isEmpty
            || !failedIds.isEmpty
        return HostNoticeSnapshot(
            host: host,
            adSkippingEnabled: anyAdSkippingEnabled,
            upgradeableFallbackEpisodeIds: upgradeable,
            keptInProgressFallbackEpisodeIds: keptInProgress,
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

struct HostProcessRequest: Equatable, Hashable, Sendable {
    let requestedAt: Date
    let baselineMirrorUpdatedAt: Date
    let baselineHostUpdatedAt: Date
}

enum HostPendingEpisodeStatus: Equatable, Hashable, Sendable {
    case upgrading
    case processingOnHost
    case readyToUpgrade
    case queuedOnHost
    case requestingHost
    case failed(String)
    case waitingForDrive(String)
    case waitingForHost(String)
    case waitingForWiFi
    case awaitingHostRequest
    case keptInProgress

    var sortOrder: Int {
        switch self {
        case .upgrading: 0
        case .processingOnHost: 1
        case .readyToUpgrade: 2
        case .queuedOnHost: 3
        case .requestingHost: 4
        case .failed: 5
        case .waitingForDrive: 6
        case .waitingForHost: 7
        case .waitingForWiFi: 8
        case .awaitingHostRequest: 9
        case .keptInProgress: 10
        }
    }

    var isInFlight: Bool {
        switch self {
        case .upgrading, .processingOnHost, .requestingHost: true
        default: false
        }
    }

    var isActionableUpgrade: Bool {
        switch self {
        case .readyToUpgrade, .awaitingHostRequest, .waitingForWiFi, .waitingForHost: true
        default: false
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct HostPendingEpisodeInput: Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let showTitle: String
    let publishedAt: Date
    let isSubscribedShow: Bool
    let allowsCellular: Bool
    let adSkippingEnabled: Bool?
    let isDownloadedLocally: Bool
    let localAudioSource: LocalAudioSource?
    let localAudioHash: String?
    let isInProgress: Bool
    let isFinished: Bool
    let isArchived: Bool
    let mirrorStatus: MirrorStatus?
    let mirrorAudioHash: String?
    let mirrorError: String?
    let mirrorUpdatedAt: Date?

    init(
        id: String,
        title: String,
        showTitle: String,
        publishedAt: Date,
        isSubscribedShow: Bool,
        allowsCellular: Bool = false,
        adSkippingEnabled: Bool? = nil,
        isDownloadedLocally: Bool,
        localAudioSource: LocalAudioSource?,
        localAudioHash: String?,
        isInProgress: Bool,
        isFinished: Bool,
        isArchived: Bool,
        mirrorStatus: MirrorStatus?,
        mirrorAudioHash: String?,
        mirrorError: String?,
        mirrorUpdatedAt: Date?
    ) {
        self.id = id
        self.title = title
        self.showTitle = showTitle
        self.publishedAt = publishedAt
        self.isSubscribedShow = isSubscribedShow
        self.allowsCellular = allowsCellular
        self.adSkippingEnabled = adSkippingEnabled
        self.isDownloadedLocally = isDownloadedLocally
        self.localAudioSource = localAudioSource
        self.localAudioHash = localAudioHash
        self.isInProgress = isInProgress
        self.isFinished = isFinished
        self.isArchived = isArchived
        self.mirrorStatus = mirrorStatus
        self.mirrorAudioHash = mirrorAudioHash
        self.mirrorError = mirrorError
        self.mirrorUpdatedAt = mirrorUpdatedAt
    }

    /// Observes only episodes that are actively processing, queued, failed, or downloaded from RSS with ads.
    static let candidates = DatabaseQuery<[HostPendingEpisodeInput]>([]) { db in
        let settings = try AppSettings.fetchOne(db, key: AppSettings.rowID) ?? AppSettings()
        let hostProcessingId = try String.fetchOne(
            db,
            sql: "SELECT processing_episode_id FROM host_status WHERE id = ?",
            arguments: [HostStatus.rowID]
        )
        var ids = Set(try String.fetchAll(db, sql: """
            SELECT lm.media_id FROM local_media lm
            LEFT JOIN media_state ms ON ms.id = lm.media_id
            WHERE lm.media_kind = 'episode'
              AND lm.state = 'downloaded'
              AND lm.audio_source = 'origin'
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
            UNION
            SELECT em.id FROM episode_mirrors em
            LEFT JOIN media_state ms ON ms.id = em.id
            WHERE em.status IN ('processing', 'pending', 'failed')
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
        """))
        if let hostProcessingId, !hostProcessingId.isEmpty {
            ids.insert(hostProcessingId)
        }
        guard !ids.isEmpty else { return [] }
        let idList = Array(ids)
        let episodes = try Episode.fetchAll(db, keys: idList)
        guard !episodes.isEmpty else { return [] }
        let podcasts = Dictionary(
            try Podcast.fetchAll(db, keys: Set(episodes.map(\.podcastId))).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let locals = Dictionary(
            try LocalMedia.fetchAll(db, keys: idList).map { ($0.mediaId, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let states = Dictionary(
            try MediaState.fetchAll(db, keys: idList).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let mirrors = Dictionary(
            try EpisodeMirror.fetchAll(db, keys: idList).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        return episodes.map { ep in
            let podcast = podcasts[ep.podcastId]
            let local = locals[ep.id]
            let state = states[ep.id]
            let mirror = mirrors[ep.id]
            return HostPendingEpisodeInput(
                id: ep.id,
                title: ep.title,
                showTitle: podcast?.title ?? "Podcast",
                publishedAt: ep.publishedAt,
                isSubscribedShow: podcast?.isSubscribed ?? false,
                allowsCellular: settings.allowsCellular(podcast: podcast, state: state),
                adSkippingEnabled: settings.skipsAds(for: podcast),
                isDownloadedLocally: local?.mediaKind == .episode && local?.state == .downloaded,
                localAudioSource: local?.audioSource,
                localAudioHash: local?.audioHash,
                isInProgress: state?.isInProgress ?? false,
                isFinished: state?.isFinished ?? false,
                isArchived: state?.isArchived ?? false,
                mirrorStatus: mirror?.status,
                mirrorAudioHash: mirror?.audioHash,
                mirrorError: mirror?.error,
                mirrorUpdatedAt: mirror?.updatedAt
            )
        }
    }
}

struct HostPendingEpisode: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let showTitle: String
    let publishedAt: Date
    let isLocalFallback: Bool
    let status: HostPendingEpisodeStatus

    var statusLabel: String {
        switch status {
        case .upgrading:
            "Upgrading to ad-free audio…"
        case .processingOnHost:
            isLocalFallback ? "Processing on Mac… · Downloaded with ads" : "Processing on Mac…"
        case .readyToUpgrade:
            "Ready to upgrade"
        case .queuedOnHost:
            isLocalFallback ? "Queued on Mac · Downloaded with ads" : "Queued on Mac"
        case .requestingHost:
            "Requesting processing on Mac…"
        case .failed(let reason):
            "Failed: \(reason)"
        case .waitingForDrive(let driveName):
            isLocalFallback
                ? "Downloaded with ads · \(driveName) disconnected"
                : "Queued · \(driveName) disconnected"
        case .waitingForHost(let hostName):
            isLocalFallback
                ? "Downloaded with ads · Waiting for \(hostName)"
                : "Waiting for \(hostName)"
        case .waitingForWiFi:
            "Ready on Mac · Upgrades on Wi-Fi"
        case .awaitingHostRequest:
            "Downloaded with ads · Waiting for Home Server"
        case .keptInProgress:
            "In progress · Kept to protect your place"
        }
    }
}

struct HostNoticeState: Equatable, Sendable {
    var hasWarning: Bool = false
    var badgeText: String? = nil
    var headline: String? = nil
    var detail: String? = nil
    var fallbackEpisodeIds: [String] = []
    var upgradeableFallbackEpisodeIds: [String] = []
    var keptInProgressFallbackEpisodeIds: [String] = []
    var failedMirrorEpisodeIds: [String] = []

    static let none = HostNoticeState()

    static func evaluate(
        host: HostStatus?,
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        episodes: [String: Episode] = [:],
        podcasts: [String: Podcast] = [:],
        settings: AppSettings,
        hostReachable: Bool,
        lastHostError: String?
    ) -> HostNoticeState {
        var upgradeable: [String] = []
        var keptInProgress: [String] = []
        for row in localMedia.values.sorted(by: { $0.mediaId < $1.mediaId }) {
            guard row.mediaKind == .episode, row.state == .downloaded, row.audioSource == .origin else { continue }
            let podcast = episodes[row.mediaId].flatMap { podcasts[$0.podcastId] }
            guard settings.skipsAds(for: podcast) else { continue }
            let state = states[row.mediaId]
            guard state?.isFinished != true, state?.isArchived != true else { continue }
            let mirror = mirrors[row.mediaId]
            if HostDownloadDecision.isConfirmedInProgressDAI(
                isInProgress: state?.isInProgress ?? false,
                localAudioHash: row.audioHash,
                mirrorStatus: mirror?.status,
                mirrorAudioHash: mirror?.audioHash
            ) {
                keptInProgress.append(row.mediaId)
            } else {
                upgradeable.append(row.mediaId)
            }
        }

        let failedIds = mirrors.values
            .filter { mirror in
                guard mirror.status == .failed else { return false }
                let podcast = episodes[mirror.id].flatMap { podcasts[$0.podcastId] }
                guard settings.skipsAds(for: podcast) else { return false }
                let state = states[mirror.id]
                return state?.isFinished != true && state?.isArchived != true
            }
            .map(\.id)
            .sorted()

        let anyAdSkippingEnabled = settings.host.adSkippingEnabled
            || podcasts.values.contains { $0.isSubscribed && $0.overrides.adSkipping == true }
            || !upgradeable.isEmpty
            || !keptInProgress.isEmpty
            || !failedIds.isEmpty

        return evaluate(
            host: host,
            upgradeableFallbackIds: upgradeable,
            keptInProgressFallbackIds: keptInProgress,
            failedMirrorIds: failedIds,
            adSkippingEnabled: anyAdSkippingEnabled,
            hostReachable: hostReachable,
            lastHostError: lastHostError
        )
    }

    static func evaluate(
        host: HostStatus?,
        upgradeableFallbackIds: [String],
        keptInProgressFallbackIds: [String],
        failedMirrorIds: [String],
        adSkippingEnabled: Bool,
        hostReachable: Bool,
        lastHostError: String?
    ) -> HostNoticeState {
        guard adSkippingEnabled, let host, !host.endpointUrl.isEmpty else {
            return .none
        }

        let fallbackIds = (upgradeableFallbackIds + keptInProgressFallbackIds).sorted()
        let attentionIds = Set(upgradeableFallbackIds).union(failedMirrorIds)
        let hostName = host.hostName.isEmpty ? "Home Mac" : host.hostName

        if !host.driveMounted {
            return HostNoticeState(
                hasWarning: true,
                badgeText: attentionIds.isEmpty ? "!" : "\(attentionIds.count)",
                headline: "Archive Drive Disconnected",
                detail: host.lastError ?? "External drive \"\(host.driveName)\" is not mounted on \(hostName).",
                fallbackEpisodeIds: fallbackIds,
                upgradeableFallbackEpisodeIds: upgradeableFallbackIds,
                keptInProgressFallbackEpisodeIds: keptInProgressFallbackIds,
                failedMirrorEpisodeIds: failedMirrorIds
            )
        }

        if !hostReachable, (!upgradeableFallbackIds.isEmpty || !failedMirrorIds.isEmpty || lastHostError != nil) {
            let reason = lastHostError ?? "Could not reach \(hostName) over Tailscale."
            let extra = upgradeableFallbackIds.isEmpty
                ? ""
                : " \(upgradeableFallbackIds.count) \(upgradeableFallbackIds.count == 1 ? "episode" : "episodes") downloaded directly with ads."
            return HostNoticeState(
                hasWarning: true,
                badgeText: attentionIds.isEmpty ? "!" : "\(attentionIds.count)",
                headline: "Home Server Unreachable",
                detail: "\(reason)\(extra)",
                fallbackEpisodeIds: fallbackIds,
                upgradeableFallbackEpisodeIds: upgradeableFallbackIds,
                keptInProgressFallbackEpisodeIds: keptInProgressFallbackIds,
                failedMirrorEpisodeIds: failedMirrorIds
            )
        }

        if !upgradeableFallbackIds.isEmpty {
            let count = upgradeableFallbackIds.count
            let keptCount = keptInProgressFallbackIds.count
            let fallbackDetail: String = if keptCount > 0 {
                "\(count) \(count == 1 ? "episode was" : "episodes were") downloaded from the RSS feed with ads and will upgrade when ready; \(keptCount) in-progress \(keptCount == 1 ? "episode is" : "episodes are") kept to protect your place."
            } else if count == 1 {
                "1 episode was downloaded from the RSS feed with ads. It will upgrade automatically when ready."
            } else {
                "\(count) episodes were downloaded from the RSS feed with ads. They will upgrade automatically when ready."
            }
            let detail = lastHostError ?? host.lastError ?? fallbackDetail
            return HostNoticeState(
                hasWarning: true,
                badgeText: "\(attentionIds.count)",
                headline: count == 1 ? "1 Episode Downloaded With Ads" : "\(count) Episodes Downloaded With Ads",
                detail: detail,
                fallbackEpisodeIds: fallbackIds,
                upgradeableFallbackEpisodeIds: upgradeableFallbackIds,
                keptInProgressFallbackEpisodeIds: keptInProgressFallbackIds,
                failedMirrorEpisodeIds: failedMirrorIds
            )
        }

        if !failedMirrorIds.isEmpty {
            let count = failedMirrorIds.count
            let detail = lastHostError
                ?? host.lastError
                ?? (count == 1
                    ? "Ad processing failed on \(hostName) for 1 episode."
                    : "Ad processing failed on \(hostName) for \(count) episodes.")
            return HostNoticeState(
                hasWarning: true,
                badgeText: "\(count)",
                headline: count == 1 ? "1 Episode Failed Ad Removal" : "\(count) Episodes Failed Ad Removal",
                detail: detail,
                fallbackEpisodeIds: fallbackIds,
                upgradeableFallbackEpisodeIds: upgradeableFallbackIds,
                keptInProgressFallbackEpisodeIds: keptInProgressFallbackIds,
                failedMirrorEpisodeIds: failedMirrorIds
            )
        }

        if let hostError = host.lastError, !hostError.isEmpty {
            return HostNoticeState(
                hasWarning: true,
                badgeText: "!",
                headline: "Home Server Issue",
                detail: hostError,
                fallbackEpisodeIds: fallbackIds,
                upgradeableFallbackEpisodeIds: upgradeableFallbackIds,
                keptInProgressFallbackEpisodeIds: keptInProgressFallbackIds,
                failedMirrorEpisodeIds: failedMirrorIds
            )
        }

        return HostNoticeState(
            hasWarning: false,
            badgeText: nil,
            headline: nil,
            detail: nil,
            fallbackEpisodeIds: fallbackIds,
            upgradeableFallbackEpisodeIds: upgradeableFallbackIds,
            keptInProgressFallbackEpisodeIds: keptInProgressFallbackIds,
            failedMirrorEpisodeIds: failedMirrorIds
        )
    }
}

enum HostDownloadDecision {
    /// Grace window for background auto-downloads so a brand-new episode lets the Mac finish transcribing before
    /// falling back to the RSS enclosure. Never delays explicit Play or Download taps.
    static let freshEpisodeGraceSeconds: TimeInterval = 15 * 60
    /// How long an accepted `/process` request stays optimistically "Queued on Mac" while the host remains idle
    /// without publishing a mirror row (e.g. if the host's drive cap excluded the episode).
    static let unconfirmedIdleRequestExpirySeconds: TimeInterval = 15
    static let transcriptKeyPrefix = "host:episode/"

    static func isHostRequestLive(
        _ request: HostProcessRequest,
        mirrorStatus: MirrorStatus?,
        mirrorUpdatedAt: Date?,
        host: HostStatus?,
        now: Date = .now
    ) -> Bool {
        let hostIsIdle = host.map { $0.queueDepth == 0 && ($0.processingEpisodeId ?? "").isEmpty } ?? true
        switch mirrorStatus {
        case .ready, .processing:
            return false
        case .pending:
            return true
        case .failed, .evicted:
            if (mirrorUpdatedAt ?? .distantPast) > request.baselineMirrorUpdatedAt {
                return false
            }
        case nil:
            break
        }
        if hostIsIdle {
            if let host, host.updatedAt > request.baselineHostUpdatedAt {
                return false
            }
            if now.timeIntervalSince(request.requestedAt) >= unconfirmedIdleRequestExpirySeconds {
                return false
            }
        }
        return true
    }

    static func canRedownloadMirrorUpgrade(
        onWiFi: Bool,
        allowCellularOverride: Bool,
        settings: AppSettings,
        podcast: Podcast?,
        state: MediaState?
    ) -> Bool {
        onWiFi || allowCellularOverride || settings.allowsCellular(podcast: podcast, state: state)
    }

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

    /// True only once both hashes are known and differ for an in-progress episode, meaning swapping files would
    /// shift the user's playback position across dynamically inserted ads.
    static func isConfirmedInProgressDAI(
        isInProgress: Bool,
        localAudioHash: String?,
        mirrorStatus: MirrorStatus?,
        mirrorAudioHash: String?
    ) -> Bool {
        guard isInProgress,
              mirrorStatus == .ready,
              let localHash = localAudioHash, !localHash.isEmpty,
              let mirrorHash = mirrorAudioHash, !mirrorHash.isEmpty
        else {
            return false
        }
        return localHash != mirrorHash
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
        settings: AppSettings,
        podcast: Podcast? = nil
    ) -> [SkipSegment] {
        guard settings.skipsAds(for: podcast),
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

    /// Pre-host RSS downloads lack `local_media.audio_hash`; hashing them lazily when a ready mirror exists lets
    /// static-feed episodes promote via `.markAsMirror` without re-downloading or disturbing in-progress playback.
    static func episodesNeedingHash(
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        adSkippingEnabled: Bool
    ) -> [String] {
        guard adSkippingEnabled else { return [] }
        return episodesNeedingHash(
            localMedia: localMedia,
            states: states,
            mirrors: mirrors,
            isAdSkippingEnabled: { _ in true }
        )
    }

    static func episodesNeedingHash(
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        isAdSkippingEnabled: (String) -> Bool
    ) -> [String] {
        localMedia.values
            .filter { row in
                guard row.mediaKind == .episode, row.state == .downloaded, row.audioSource == .origin else { return false }
                guard isAdSkippingEnabled(row.mediaId) else { return false }
                guard (row.audioHash ?? "").isEmpty else { return false }
                let state = states[row.mediaId]
                guard state?.isFinished != true, state?.isArchived != true else { return false }
                guard let mirror = mirrors[row.mediaId], mirror.status == .ready, !mirror.audioHash.isEmpty else { return false }
                return true
            }
            .map(\.mediaId)
            .sorted()
    }

    /// Finds locally downloaded RSS fallback episodes that the reachable Mac host does not currently have ready or
    /// actively processing, so `POST /episodes/:id/process` wakes the host instead of leaving fallbacks stuck.
    static func episodesNeedingHostProcessing(
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        host: HostStatus?,
        hostReachable: Bool,
        adSkippingEnabled: Bool,
        includeFailed: Bool = false
    ) -> [String] {
        guard adSkippingEnabled else { return [] }
        return episodesNeedingHostProcessing(
            localMedia: localMedia,
            states: states,
            mirrors: mirrors,
            host: host,
            hostReachable: hostReachable,
            isAdSkippingEnabled: { _ in true },
            includeFailed: includeFailed
        )
    }

    static func episodesNeedingHostProcessing(
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        host: HostStatus?,
        hostReachable: Bool,
        isAdSkippingEnabled: (String) -> Bool,
        includeFailed: Bool = false
    ) -> [String] {
        guard let host, !host.endpointUrl.isEmpty, host.driveMounted, hostReachable else {
            return []
        }
        let hostIsIdle = host.queueDepth == 0 && (host.processingEpisodeId ?? "").isEmpty
        return localMedia.values
            .filter { row in
                guard row.mediaKind == .episode, row.state == .downloaded, row.audioSource == .origin else { return false }
                guard isAdSkippingEnabled(row.mediaId) else { return false }
                let state = states[row.mediaId]
                guard state?.isFinished != true, state?.isArchived != true else { return false }
                if host.processingEpisodeId == row.mediaId { return false }
                switch mirrors[row.mediaId]?.status {
                case nil, .evicted:
                    return true
                case .pending:
                    return hostIsIdle
                case .failed:
                    return includeFailed
                case .processing, .ready:
                    return false
                }
            }
            .map(\.mediaId)
            .sorted()
    }

    /// Finds downloaded RSS fallback episodes that can be transparently upgraded to the Mac mirror once it is ready.
    /// Hash-matched files promote locally even offline; unstarted DAI fallbacks re-download when the host is reachable.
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
        guard adSkippingEnabled else { return [] }
        return upgradeCandidates(
            localMedia: localMedia,
            states: states,
            mirrors: mirrors,
            host: host,
            hostReachable: hostReachable,
            activeMediaId: activeMediaId,
            isAdSkippingEnabled: { _ in true }
        )
    }

    static func upgradeCandidates(
        localMedia: [String: LocalMedia],
        states: [String: MediaState],
        mirrors: [String: EpisodeMirror],
        host: HostStatus?,
        hostReachable: Bool,
        activeMediaId: String?,
        isAdSkippingEnabled: (String) -> Bool
    ) -> [HostMirrorUpgradeAction] {
        let canDownloadFromHost = host.map { !$0.endpointUrl.isEmpty && $0.driveMounted } == true && hostReachable
        var actions: [HostMirrorUpgradeAction] = []
        for row in localMedia.values.sorted(by: { $0.mediaId < $1.mediaId }) {
            guard row.mediaKind == .episode, row.state == .downloaded, row.audioSource == .origin else { continue }
            guard isAdSkippingEnabled(row.mediaId) else { continue }
            guard let mirror = mirrors[row.mediaId], mirror.status == .ready else { continue }
            let state = states[row.mediaId]
            if state?.isFinished == true || state?.isArchived == true { continue }

            if !mirror.audioHash.isEmpty, row.audioHash == mirror.audioHash {
                actions.append(.markAsMirror(mediaId: row.mediaId))
                continue
            }

            guard canDownloadFromHost, let host else { continue }
            if row.mediaId == activeMediaId { continue }
            if state?.isInProgress == true { continue }

            actions.append(.redownloadFromMirror(
                mediaId: row.mediaId,
                url: mirrorAudioURL(endpoint: host.endpointUrl, episodeId: row.mediaId)
            ))
        }
        return actions
    }

    static func pendingEpisodes(
        inputs: [HostPendingEpisodeInput],
        host: HostStatus?,
        hostReachable: Bool,
        onWiFi: Bool,
        adSkippingEnabled: Bool,
        upgradingIds: Set<String> = [],
        requestedMirrors: [String: HostProcessRequest] = [:],
        isCheckingHost: Bool = false,
        now: Date = .now
    ) -> [HostPendingEpisode] {
        guard let host, !host.endpointUrl.isEmpty else {
            return []
        }
        let hostName = host.hostName.isEmpty ? "Home Mac" : host.hostName
        let driveName = host.driveName.isEmpty ? "External Drive" : host.driveName

        var result: [HostPendingEpisode] = []
        for item in inputs {
            let itemSkipsAds = item.adSkippingEnabled ?? adSkippingEnabled
            let isDone = item.isFinished || item.isArchived
            let isActivelyProcessing = host.processingEpisodeId == item.id || item.mirrorStatus == .processing
            let isUpgrading = upgradingIds.contains(item.id)
            guard itemSkipsAds || isUpgrading || isActivelyProcessing else {
                continue
            }
            let isLocalFallback = !isDone && item.isDownloadedLocally && item.localAudioSource == .origin
            let isQueuedMirror = !isDone && item.mirrorStatus == .pending
            let hasLiveRequest: Bool = if !isDone, let request = requestedMirrors[item.id] {
                isHostRequestLive(
                    request,
                    mirrorStatus: item.mirrorStatus,
                    mirrorUpdatedAt: item.mirrorUpdatedAt,
                    host: host,
                    now: now
                )
            } else {
                false
            }
            let isFailedMirror = !isDone && item.mirrorStatus == .failed && !hasLiveRequest
                && (item.isSubscribedShow || item.isDownloadedLocally)

            guard isUpgrading || isActivelyProcessing || isLocalFallback || isQueuedMirror || hasLiveRequest || isFailedMirror else {
                continue
            }

            let status: HostPendingEpisodeStatus
            if isUpgrading {
                status = .upgrading
            } else if isActivelyProcessing {
                status = .processingOnHost
            } else if isLocalFallback, item.mirrorStatus == .ready {
                if isConfirmedInProgressDAI(
                    isInProgress: item.isInProgress,
                    localAudioHash: item.localAudioHash,
                    mirrorStatus: item.mirrorStatus,
                    mirrorAudioHash: item.mirrorAudioHash
                ) {
                    status = .keptInProgress
                } else if let mirrorHash = item.mirrorAudioHash, !mirrorHash.isEmpty, item.localAudioHash == mirrorHash {
                    status = .readyToUpgrade
                } else if (item.localAudioHash ?? "").isEmpty {
                    status = .readyToUpgrade
                } else if !host.driveMounted {
                    status = .waitingForDrive(driveName)
                } else if !hostReachable {
                    status = .waitingForHost(hostName)
                } else if !onWiFi, !item.allowsCellular {
                    status = .waitingForWiFi
                } else {
                    status = .readyToUpgrade
                }
            } else if isQueuedMirror || hasLiveRequest {
                status = host.driveMounted ? .queuedOnHost : .waitingForDrive(driveName)
            } else if isFailedMirror {
                let rawError = item.mirrorError?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                status = .failed(rawError.isEmpty ? "Processing failed" : rawError)
            } else if !host.driveMounted {
                status = .waitingForDrive(driveName)
            } else if !hostReachable {
                status = .waitingForHost(hostName)
            } else if isCheckingHost {
                status = .requestingHost
            } else {
                status = .awaitingHostRequest
            }

            result.append(HostPendingEpisode(
                id: item.id,
                title: item.title,
                showTitle: item.showTitle,
                publishedAt: item.publishedAt,
                isLocalFallback: isLocalFallback,
                status: status
            ))
        }

        return result.sorted { a, b in
            if a.status.sortOrder != b.status.sortOrder { return a.status.sortOrder < b.status.sortOrder }
            if a.publishedAt != b.publishedAt { return a.publishedAt > b.publishedAt }
            return a.id < b.id
        }
    }
}
