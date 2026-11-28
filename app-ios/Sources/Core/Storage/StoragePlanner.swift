import Foundation

struct StoragePlannerInput: Sendable {
    var settings: StorageSettings
    var podcastSettings: PodcastGlobalSettings
    var audiobooks: [Audiobook]
    var podcasts: [Podcast]
    var episodes: [Episode]
    var states: [String: MediaState]
    var localMedia: [String: LocalMedia]
    var queueItemIds: [String]
    var activeMediaId: String?
    var availableDiskBytes: Int64
    var onWiFi: Bool
    var now: Date

    init(
        settings: StorageSettings = StorageSettings(),
        podcastSettings: PodcastGlobalSettings = PodcastGlobalSettings(),
        audiobooks: [Audiobook] = [],
        podcasts: [Podcast] = [],
        episodes: [Episode] = [],
        states: [String: MediaState] = [:],
        localMedia: [String: LocalMedia] = [:],
        queueItemIds: [String] = [],
        activeMediaId: String? = nil,
        availableDiskBytes: Int64,
        onWiFi: Bool,
        now: Date = .now
    ) {
        self.settings = settings
        self.podcastSettings = podcastSettings
        self.audiobooks = audiobooks
        self.podcasts = podcasts
        self.episodes = episodes
        self.states = states
        self.localMedia = localMedia
        self.queueItemIds = queueItemIds
        self.activeMediaId = activeMediaId
        self.availableDiskBytes = availableDiskBytes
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
        let appSettings = AppSettings(storage: input.settings, podcasts: input.podcastSettings)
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
            let estimated = episode.durationSeconds > 0
                ? Int64(episode.durationSeconds * estimatedBytesPerSecond)
                : fallbackEpisodeBytes
            items[episode.id] = Item(
                id: episode.id,
                kind: .episode,
                catalogBytes: episode.audioSizeBytes > 0 ? episode.audioSizeBytes : estimated,
                source: episode.audioUrl.isEmpty ? nil : .url(episode.audioUrl),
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
        let reservedBytes = inFlight.reduce(Int64(0)) { $0 + max($1.sizeBytes, items[$1.mediaId]?.catalogBytes ?? 0) }
        let diskCap = usedBytes + max(0, input.availableDiskBytes - input.settings.freeSpaceFloorBytes)
        let cap = min(input.settings.budgetBytes ?? .max, diskCap)

        // Retention: Overcast-style per-show rules, applied whether or not space is tight.
        var evictions: [StorageEviction] = []
        var evictedIds: Set<String> = []
        func evict(_ local: LocalMedia, _ reason: StorageEviction.Reason) {
            evictions.append(StorageEviction(
                mediaId: local.mediaId, mediaKind: local.mediaKind, sizeBytes: max(0, local.sizeBytes),
                rank: rank(local.mediaId), reason: reason
            ))
            evictedIds.insert(local.mediaId)
        }

        let window = keepWindows(input, podcastsById: podcastsById)
        for local in downloaded.sorted(by: { rank($0.mediaId) < rank($1.mediaId) }) {
            let r = rank(local.mediaId)
            guard !r.isProtected else { continue }
            // A row without a catalog item (e.g. mid-snapshot sync) stays until space is actually needed.
            guard let item = items[local.mediaId] else { continue }
            guard item.kind == .episode, r.queueScore == 0, item.podcast?.isSubscribed == true else { continue }
            if r.isFinished, let state = item.state {
                if isPastAutoDelete(state: state, podcast: item.podcast, input: input) { evict(local, .played) }
            } else if !r.isEngaged, !window.kept.contains(item.id) {
                evict(local, .keepLimit)
            }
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
            let reason: StorageCandidate.Reason
            if r.protection == .active {
                reason = .active
            } else if local != nil {
                reason = .requested
            } else if r.isFinished {
                continue
            } else if r.isEngaged {
                reason = .inProgress
            } else if r.queueScore > 0 {
                reason = .queued
            } else if window.autoDownload.contains(item.id) {
                reason = .autoDownload
            } else {
                continue
            }
            if !input.onWiFi, !item.allowsCellular { continue }
            let size = max(local?.sizeBytes ?? 0, item.catalogBytes)
            wanted.append(StorageCandidate(
                mediaId: item.id, mediaKind: item.kind, sizeBytes: size, source: source,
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

    /// Latest `N` unplayed episodes per subscribed show (`N` = per-show keep limit or the global default);
    /// `autoDownload` narrows that to shows with auto-download on.
    private static func keepWindows(
        _ input: StoragePlannerInput, podcastsById: [String: Podcast]
    ) -> (kept: Set<String>, autoDownload: Set<String>) {
        var kept: Set<String> = []
        var autoDownload: Set<String> = []
        for (podcastId, episodes) in Dictionary(grouping: input.episodes, by: \.podcastId) {
            guard let podcast = podcastsById[podcastId], podcast.isSubscribed else { continue }
            let limit = podcast.overrides.keepLimit ?? input.podcastSettings.defaultKeepLimit
            let unplayed = episodes
                .filter { !(input.states[$0.id]?.isFinished ?? false) }
                .sorted { ($0.publishedAt, $0.id) > ($1.publishedAt, $1.id) }
            let window = Set((limit == .all ? unplayed[...] : unplayed.prefix(limit.rawValue)).map(\.id))
            kept.formUnion(window)
            if podcast.overrides.autoDownload ?? input.podcastSettings.autoDownloadNewEpisodes {
                autoDownload.formUnion(window)
            }
        }
        return (kept, autoDownload)
    }

    private static func isPastAutoDelete(state: MediaState, podcast: Podcast?, input: StoragePlannerInput) -> Bool {
        switch podcast?.overrides.autoDeletePlayed ?? input.podcastSettings.defaultAutoDelete {
        case .immediately:
            true
        case .after24Hours:
            (state.finishedAt ?? state.updatedAt).addingTimeInterval(24 * 3600) <= input.now
        case .manual:
            false
        }
    }
}
