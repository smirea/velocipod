import Foundation

struct StoragePlannerInput: Sendable {
    var settings: StorageSettings
    var podcastSettings: PodcastGlobalSettings
    var hostSettings: HostSettings
    var hostStatus: HostStatus?
    var hostReachable: Bool
    var mirrors: [String: EpisodeMirror]
    var audiobooks: [Audiobook]
    var podcasts: [Podcast]
    var episodes: [Episode]
    var states: [String: MediaState]
    var localMedia: [String: LocalMedia]
    var queueItemIds: [String]
    var activeMediaId: String?
    var availableDiskBytes: Int64
    var inFlightReceivedBytes: [String: Int64]
    var onWiFi: Bool
    var now: Date

    init(
        settings: StorageSettings = StorageSettings(),
        podcastSettings: PodcastGlobalSettings = PodcastGlobalSettings(),
        hostSettings: HostSettings = HostSettings(),
        hostStatus: HostStatus? = nil,
        hostReachable: Bool = false,
        mirrors: [String: EpisodeMirror] = [:],
        audiobooks: [Audiobook] = [],
        podcasts: [Podcast] = [],
        episodes: [Episode] = [],
        states: [String: MediaState] = [:],
        localMedia: [String: LocalMedia] = [:],
        queueItemIds: [String] = [],
        activeMediaId: String? = nil,
        availableDiskBytes: Int64,
        inFlightReceivedBytes: [String: Int64] = [:],
        onWiFi: Bool,
        now: Date = .now
    ) {
        self.settings = settings
        self.podcastSettings = podcastSettings
        self.hostSettings = hostSettings
        self.hostStatus = hostStatus
        self.hostReachable = hostReachable
        self.mirrors = mirrors
        self.audiobooks = audiobooks
        self.podcasts = podcasts
        self.episodes = episodes
        self.states = states
        self.localMedia = localMedia
        self.queueItemIds = queueItemIds
        self.activeMediaId = activeMediaId
        self.availableDiskBytes = availableDiskBytes
        self.inFlightReceivedBytes = inFlightReceivedBytes
        self.onWiFi = onWiFi
        self.now = now
    }
}

/// Stable priority key. Deliberately built only from user intent and catalog facts (never a last-accessed
/// stamp), so evicting an item can never make it outrank what replaced it on the next pass.
struct StorageRank: Comparable, Hashable, Sendable {
    enum Protection: Int, Comparable, Sendable {
        case none = 0
        case pinned = 1
        case active = 2

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let protection: Protection
    let isFinished: Bool
    let isEngaged: Bool
    /// `queue.count - index` for queued items, `0` otherwise, so earlier queue slots rank higher.
    let queueScore: Int
    let priority: DownloadPriority
    /// Finished: when finished. In progress: when last heard. Otherwise: when published.
    let recency: Double
    let mediaId: String

    var isProtected: Bool { protection != .none }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.protection != rhs.protection { return lhs.protection < rhs.protection }
        if lhs.isFinished != rhs.isFinished { return lhs.isFinished }
        if lhs.isEngaged != rhs.isEngaged { return !lhs.isEngaged }
        if lhs.queueScore != rhs.queueScore { return lhs.queueScore < rhs.queueScore }
        if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
        if lhs.recency != rhs.recency { return lhs.recency < rhs.recency }
        return lhs.mediaId > rhs.mediaId
    }
}

enum StorageSource: Hashable, Sendable {
    case r2(key: String)
    case mirror(url: String, fallbackURL: String)
    case url(String)
}

struct StorageCandidate: Hashable, Sendable {
    enum Reason: String, Sendable {
        case active
        case requested
        case inProgress
        case queued
        case autoDownload
    }

    let mediaId: String
    let mediaKind: MediaKind
    let sizeBytes: Int64
    let source: StorageSource
    let rank: StorageRank
    let reason: Reason
    let allowsCellular: Bool
}

struct StorageEviction: Hashable, Sendable {
    enum Reason: String, Sendable {
        /// Played episode past its podcast's auto-delete policy.
        case played
        /// Older than the podcast's "keep latest N" window.
        case keepLimit
        /// Needed to fit the budget or keep the free-space floor.
        case overBudget
    }

    let mediaId: String
    let mediaKind: MediaKind
    let sizeBytes: Int64
    let rank: StorageRank
    let reason: Reason
}

struct StoragePlan: Equatable, Sendable {
    var toDownload: [StorageCandidate]
    var toEvict: [StorageEviction]
    var totalUsedBytes: Int64
    var effectiveBudgetBytes: Int64?
    /// Pinned + playing items alone exceed the cap; the UI warns instead of deleting them.
    var pinnedExceedsBudget: Bool
}

enum StoragePlanner {
    /// Rough 128 kbps estimate for feeds that omit `enclosure length`, so unknown sizes still count against the cap.
    static let estimatedBytesPerSecond: Double = 16_000
    static let fallbackEpisodeBytes: Int64 = 60 * 1024 * 1024
    /// Extra slack required before re-downloading an item that was previously evicted for space.
    static let reAdmitMarginBytes: Int64 = 32 * 1024 * 1024
    static let maxAutoRetries = 4

    private struct Item {
        let id: String
        let kind: MediaKind
        let catalogBytes: Int64
        let source: StorageSource?
        let state: MediaState?
        let podcast: Podcast?
        let publishedAt: Date
        let allowsCellular: Bool
    }

    static func plan(_ input: StoragePlannerInput) -> StoragePlan {
        let appSettings = AppSettings(storage: input.settings, podcasts: input.podcastSettings, host: input.hostSettings)
        let podcastsById = Dictionary(input.podcasts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let queueIndex = Dictionary(input.queueItemIds.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

        var items: [String: Item] = [:]
        for book in input.audiobooks {
            let state = input.states[book.id]
            items[book.id] = Item(
                id: book.id,
                kind: .audiobook,
                catalogBytes: book.audioSizeBytes,
                source: book.audioKey.isEmpty ? nil : .r2(key: book.audioKey),
                state: state,
                podcast: nil,
                publishedAt: book.createdAt,
                allowsCellular: appSettings.allowsCellular(podcast: nil, state: state)
            )
        }
        for episode in input.episodes {
            let state = input.states[episode.id]
            let podcast = podcastsById[episode.podcastId]
            let local = input.localMedia[episode.id]
            let isImmediate = episode.id == input.activeMediaId
                || local?.state == .queued
                || local?.isPinned == true
                || local?.isManualDownload == true
            let source: StorageSource?
            if episode.audioUrl.isEmpty {
                source = nil
            } else {
                let route = HostDownloadDecision.resolveEpisodeSource(
                    episode: episode,
                    mirror: input.mirrors[episode.id],
                    host: input.hostStatus,
                    hostReachable: input.hostReachable,
                    adSkippingEnabled: appSettings.skipsAds(for: podcast),
                    isImmediate: isImmediate,
                    now: input.now
                )
                switch route {
                case let .mirror(url, fallbackURL):
                    source = .mirror(url: url, fallbackURL: fallbackURL)
                case .waitForHost:
                    source = nil
                case let .originFallback(url, _), let .origin(url):
                    source = .url(url)
                }
            }
            let mirrorBytes = input.mirrors[episode.id]?.audioSizeBytes ?? 0
            let estimated = episode.durationSeconds > 0
                ? Int64(episode.durationSeconds * estimatedBytesPerSecond)
                : fallbackEpisodeBytes
            let catalogBytes = mirrorBytes > 0 ? mirrorBytes : (episode.audioSizeBytes > 0 ? episode.audioSizeBytes : estimated)
            items[episode.id] = Item(
                id: episode.id,
                kind: .episode,
                catalogBytes: catalogBytes,
                source: source,
                state: state,
                podcast: podcast,
                publishedAt: episode.publishedAt,
                allowsCellular: appSettings.allowsCellular(podcast: podcast, state: state)
            )
        }

        func rank(_ id: String) -> StorageRank {
            let item = items[id]
            let state = item?.state
            let local = input.localMedia[id]
            let protection: StorageRank.Protection =
                id == input.activeMediaId ? .active : (local?.isPinned == true ? .pinned : .none)
            let isFinished = state?.isFinished ?? false
            let inProgress = state?.isInProgress ?? false
            let itemPriority = state?.overrides.priority ?? .normal
            let priority = itemPriority != .normal ? itemPriority : (item?.podcast?.overrides.priority ?? .normal)
            let published = item?.publishedAt ?? .distantPast
            let recency: Date = if isFinished {
                state?.finishedAt ?? state?.lastHeardAt ?? published
            } else if inProgress {
                state?.lastHeardAt ?? published
            } else {
                published
            }
            return StorageRank(
                protection: protection,
                isFinished: isFinished,
                isEngaged: !isFinished && (inProgress || local?.isManualDownload == true),
                queueScore: queueIndex[id].map { input.queueItemIds.count - $0 } ?? 0,
                priority: priority,
                recency: recency.timeIntervalSinceReferenceDate,
                mediaId: id
            )
        }

        let downloaded = input.localMedia.values.filter { $0.state == .downloaded }
        let inFlight = input.localMedia.values.filter { $0.state == .downloading }
        let usedBytes = downloaded.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
        // Only reserve remaining bytes of in-flight transfers because `availableDiskBytes` already dropped
        // by whatever URLSession has written to disk so far.
        let reservedBytes = inFlight.reduce(Int64(0)) { total, row in
            let expected = max(row.sizeBytes, items[row.mediaId]?.catalogBytes ?? 0)
            let received = max(0, input.inFlightReceivedBytes[row.mediaId] ?? 0)
            return total + max(0, expected - received)
        }
        let diskCap = usedBytes + max(0, input.availableDiskBytes - input.settings.freeSpaceFloorBytes)
        let cap = min(input.settings.budgetBytes ?? .max, diskCap)

        // Retention: delegate podcast keep-limit, auto-delete, and auto-download rules to PodcastRetentionPlanner
        // so there is a single source of truth. Orphans stay until space is needed to avoid mid-snapshot wipes.
        var protectedIds = Set(input.queueItemIds.filter { !(input.states[$0]?.isFinished ?? false) })
        if let active = input.activeMediaId { protectedIds.insert(active) }
        let retention = PodcastRetentionPlanner.plan(
            podcasts: input.podcasts,
            episodes: input.episodes,
            states: input.states,
            localMedia: input.localMedia,
            settings: input.podcastSettings,
            protectedIds: protectedIds,
            now: input.now
        )
        let retentionDeletions = Set(retention.deletions)
        let retentionAutoDownloads = Set(retention.downloads)

        var evictions: [StorageEviction] = []
        var evictedIds: Set<String> = []
        func evict(_ local: LocalMedia, _ reason: StorageEviction.Reason) {
            evictions.append(StorageEviction(
                mediaId: local.mediaId, mediaKind: local.mediaKind, sizeBytes: max(0, local.sizeBytes),
                rank: rank(local.mediaId), reason: reason
            ))
            evictedIds.insert(local.mediaId)
        }

        for local in downloaded.sorted(by: { rank($0.mediaId) < rank($1.mediaId) }) {
            let r = rank(local.mediaId)
            guard !r.isProtected, retentionDeletions.contains(local.mediaId) else { continue }
            // A row without a catalog item (e.g. mid-snapshot sync) stays until space is actually needed.
            guard let item = items[local.mediaId] else { continue }
            let reason: StorageEviction.Reason = (item.state?.isFinished == true || item.state?.isArchived == true)
                ? .played
                : .keepLimit
            evict(local, reason)
        }

        var committed = usedBytes + reservedBytes - evictions.reduce(0) { $0 + $1.sizeBytes }
        var pool = downloaded
            .filter { !evictedIds.contains($0.mediaId) && !rank($0.mediaId).isProtected }
            .sorted { rank($0.mediaId) < rank($1.mediaId) }

        // The anti-thrash ceiling only tracks space-driven evictions: retention evictions are never candidates.
        var highestEvicted: StorageRank?
        func evictForSpace(_ local: LocalMedia) {
            evict(local, .overBudget)
            committed -= max(0, local.sizeBytes)
            let r = rank(local.mediaId)
            if highestEvicted.map({ r > $0 }) ?? true { highestEvicted = r }
        }

        while committed > cap, !pool.isEmpty {
            evictForSpace(pool.removeFirst())
        }
        let pinnedExceedsBudget = committed > cap

        var wanted: [StorageCandidate] = []
        for item in items.values {
            let local = input.localMedia[item.id]
            if let local, local.state == .downloaded || local.state == .downloading { continue }
            guard let source = item.source else { continue }
            let r = rank(item.id)
            if r.protection != .active {
                if local?.userRemoved == true { continue }
                if let local, local.state == .failed {
                    if local.retryCount >= Self.maxAutoRetries { continue }
                    if let nextRetry = local.nextRetryAt, nextRetry > input.now { continue }
                }
            }
            let reason: StorageCandidate.Reason
            if r.protection == .active {
                reason = .active
            } else if let local, local.state == .queued || local.state == .failed || local.isPinned {
                reason = .requested
            } else if item.kind == .audiobook {
                // Audiobooks are multi-GB and never auto-download in the background; they download only on explicit
                // user action (Play, Download, or Keep Offline).
                continue
            } else if r.isFinished {
                continue
            } else if r.isEngaged {
                reason = .inProgress
            } else if r.queueScore > 0 {
                reason = .queued
            } else if retentionAutoDownloads.contains(item.id) {
                reason = .autoDownload
            } else {
                continue
            }
            if !input.onWiFi, !item.allowsCellular { continue }
            let knownSize = max(local?.evictedForSpaceBytes ?? 0, max(local?.sizeBytes ?? 0, item.catalogBytes))
            // If this item was previously evicted for space (measured size > catalog estimate), only re-admit
            // once there is genuine slack beyond its remembered size + hysteresis margin.
            if r.protection == .none, let evictedSize = local?.evictedForSpaceBytes, evictedSize > 0 {
                let requiredSlack = max(knownSize, evictedSize) + Self.reAdmitMarginBytes
                if cap - committed < requiredSlack { continue }
            }
            wanted.append(StorageCandidate(
                mediaId: item.id, mediaKind: item.kind, sizeBytes: knownSize, source: source,
                rank: r, reason: reason, allowsCellular: item.allowsCellular
            ))
        }

        var toDownload: [StorageCandidate] = []
        for candidate in wanted.sorted(by: { $0.rank > $1.rank }) {
            if let highestEvicted, candidate.rank <= highestEvicted { continue }
            let overflow = committed + candidate.sizeBytes - cap
            if overflow <= 0 {
                toDownload.append(candidate)
                committed += candidate.sizeBytes
                continue
            }
            var freed: Int64 = 0
            var victims = 0
            while victims < pool.count, freed < overflow, rank(pool[victims].mediaId) < candidate.rank {
                freed += max(0, pool[victims].sizeBytes)
                victims += 1
            }
            guard freed >= overflow else { continue }
            for local in pool.prefix(victims) { evictForSpace(local) }
            pool.removeFirst(victims)
            toDownload.append(candidate)
            committed += candidate.sizeBytes
        }

        return StoragePlan(
            toDownload: toDownload,
            toEvict: evictions,
            totalUsedBytes: usedBytes,
            effectiveBudgetBytes: cap,
            pinnedExceedsBudget: pinnedExceedsBudget
        )
    }
}
