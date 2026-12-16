import Foundation
import GRDB

// MARK: - Audiobook (Catalog, written by ingestion script)

struct Audiobook: Stamped {
    static let table = "audiobooks"

    var id: String
    var title: String
    var subtitle: String
    var authors: [String]
    var narrators: [String]
    var series: [String]
    var genres: [String]
    var description: String
    var publisher: String
    var publishedYear: String
    var asin: String?
    var isbn: String?
    var durationSeconds: Double
    var audioKey: String
    var audioSizeBytes: Int64
    var audioHash: String
    var sampleRateHz: Int
    var integratedLufs: Double?
    var coverKey: String?
    var pdfKey: String?
    var transcriptKey: String?
    var chapters: [MediaChapter]
    var createdAt: Date
    var updatedAt: Date

    var primaryAuthor: String { authors.first ?? "Unknown Author" }
    var primarySeries: String? { series.first }

    init(
        id: String,
        title: String,
        subtitle: String = "",
        authors: [String] = [],
        narrators: [String] = [],
        series: [String] = [],
        genres: [String] = [],
        description: String = "",
        publisher: String = "",
        publishedYear: String = "",
        asin: String? = nil,
        isbn: String? = nil,
        durationSeconds: Double = 0,
        audioKey: String,
        audioSizeBytes: Int64 = 0,
        audioHash: String = "",
        sampleRateHz: Int = 44100,
        integratedLufs: Double? = nil,
        coverKey: String? = nil,
        pdfKey: String? = nil,
        transcriptKey: String? = nil,
        chapters: [MediaChapter] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.authors = authors
        self.narrators = narrators
        self.series = series
        self.genres = genres
        self.description = description
        self.publisher = publisher
        self.publishedYear = publishedYear
        self.asin = asin
        self.isbn = isbn
        self.durationSeconds = durationSeconds
        self.audioKey = audioKey
        self.audioSizeBytes = audioSizeBytes
        self.audioHash = audioHash
        self.sampleRateHz = sampleRateHz
        self.integratedLufs = integratedLufs
        self.coverKey = coverKey
        self.pdfKey = pdfKey
        self.transcriptKey = transcriptKey
        self.chapters = chapters
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        title = row["title"]
        subtitle = row["subtitle"] ?? ""
        authors = (try? row.json("authors")) ?? []
        narrators = (try? row.json("narrators")) ?? []
        series = (try? row.json("series")) ?? []
        genres = (try? row.json("genres")) ?? []
        description = row["description"] ?? ""
        publisher = row["publisher"] ?? ""
        publishedYear = row["published_year"] ?? ""
        asin = row["asin"]
        isbn = row["isbn"]
        durationSeconds = row["duration_seconds"] ?? 0
        audioKey = row["audio_key"]
        audioSizeBytes = row["audio_size_bytes"] ?? 0
        audioHash = row["audio_hash"] ?? ""
        sampleRateHz = row["sample_rate_hz"] ?? 44100
        integratedLufs = row["integrated_lufs"]
        coverKey = row["cover_key"]
        pdfKey = row["pdf_key"]
        transcriptKey = row["transcript_key"]
        chapters = (try? row.json("chapters")) ?? []
        createdAt = try row.instant("created_at")
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["title"] = title
        container["subtitle"] = subtitle
        container["authors"] = try RowJSON.text(authors)
        container["narrators"] = try RowJSON.text(narrators)
        container["series"] = try RowJSON.text(series)
        container["genres"] = try RowJSON.text(genres)
        container["description"] = description
        container["publisher"] = publisher
        container["published_year"] = publishedYear
        container["asin"] = asin
        container["isbn"] = isbn
        container["duration_seconds"] = durationSeconds
        container["audio_key"] = audioKey
        container["audio_size_bytes"] = audioSizeBytes
        container["audio_hash"] = audioHash
        container["sample_rate_hz"] = sampleRateHz
        container["integrated_lufs"] = integratedLufs
        container["cover_key"] = coverKey
        container["pdf_key"] = pdfKey
        container["transcript_key"] = transcriptKey
        container["chapters"] = try RowJSON.text(chapters)
        container["created_at"] = Instant.text(createdAt)
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let listSQL = """
        SELECT id, title, subtitle, authors, narrators, series, genres, '' AS description,
               publisher, published_year, asin, isbn, duration_seconds, audio_key, audio_size_bytes,
               audio_hash, sample_rate_hz, integrated_lufs, cover_key, pdf_key, transcript_key, '[]' AS chapters,
               created_at, updated_at
        FROM audiobooks ORDER BY title COLLATE NOCASE ASC
    """

    static let all = DatabaseQuery<[Audiobook]>([]) { db in
        try Audiobook.fetchAll(db, sql: "SELECT * FROM audiobooks ORDER BY title COLLATE NOCASE ASC")
    }

    /// Lightweight list query omitting large `chapters` JSON and `description` blobs for smooth scrolling.
    static let summaries = DatabaseQuery<[Audiobook]>([]) { db in
        try Audiobook.fetchAll(db, sql: listSQL)
    }

    static func byId(_ id: String) -> DatabaseQuery<Audiobook?> {
        DatabaseQuery(nil) { db in try Audiobook.fetchOne(db, key: id) }
    }
}

// MARK: - Podcast

struct Podcast: Stamped {
    static let table = "podcasts"

    var id: String
    var feedUrl: String
    var title: String
    var author: String
    var description: String
    var artworkUrl: String?
    var isSubscribed: Bool
    var isPinned: Bool
    var lastViewedAt: Date?
    var overrides: PodcastOverrides
    var createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString.lowercased(),
        feedUrl: String,
        title: String,
        author: String = "",
        description: String = "",
        artworkUrl: String? = nil,
        isSubscribed: Bool = true,
        isPinned: Bool = false,
        lastViewedAt: Date? = nil,
        overrides: PodcastOverrides = PodcastOverrides(),
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.feedUrl = feedUrl
        self.title = title
        self.author = author
        self.description = description
        self.artworkUrl = artworkUrl
        self.isSubscribed = isSubscribed
        self.isPinned = isPinned
        self.lastViewedAt = lastViewedAt
        self.overrides = overrides
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        feedUrl = row["feed_url"]
        title = row["title"]
        author = row["author"] ?? ""
        description = row["description"] ?? ""
        artworkUrl = row["artwork_url"]
        isSubscribed = row.flag("is_subscribed")
        isPinned = row.flag("is_pinned")
        lastViewedAt = try row.instant("last_viewed_at", optional: true)
        overrides = row.json("overrides", over: PodcastOverrides())
        createdAt = try row.instant("created_at")
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["feed_url"] = feedUrl
        container["title"] = title
        container["author"] = author
        container["description"] = description
        container["artwork_url"] = artworkUrl
        container["is_subscribed"] = isSubscribed ? 1 : 0
        container["is_pinned"] = isPinned ? 1 : 0
        container["last_viewed_at"] = lastViewedAt.map(Instant.text)
        container["overrides"] = try RowJSON.text(overrides)
        container["created_at"] = Instant.text(createdAt)
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let subscribed = DatabaseQuery<[Podcast]>([]) { db in
        try Podcast.fetchAll(db, sql: "SELECT * FROM podcasts WHERE is_subscribed = 1 ORDER BY is_pinned DESC, title COLLATE NOCASE ASC")
    }

    static let all = DatabaseQuery<[Podcast]>([]) { db in
        try Podcast.fetchAll(db, sql: "SELECT * FROM podcasts ORDER BY title COLLATE NOCASE ASC")
    }

    static func byId(_ id: String) -> DatabaseQuery<Podcast?> {
        DatabaseQuery(nil) { db in try Podcast.fetchOne(db, key: id) }
    }
}

// MARK: - Episode (Catalog, written by server RSS poller)

struct Episode: SyncedRecord {
    static let table = "episodes"

    var id: String
    var podcastId: String
    var guid: String
    var title: String
    var summary: String
    var publishedAt: Date
    var durationSeconds: Double
    var audioUrl: String
    var audioSizeBytes: Int64
    var artworkUrl: String?
    var chaptersUrl: String?
    var transcriptUrl: String?
    var createdAt: Date

    init(
        id: String,
        podcastId: String,
        guid: String,
        title: String,
        summary: String = "",
        publishedAt: Date = .now,
        durationSeconds: Double = 0,
        audioUrl: String,
        audioSizeBytes: Int64 = 0,
        artworkUrl: String? = nil,
        chaptersUrl: String? = nil,
        transcriptUrl: String? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.podcastId = podcastId
        self.guid = guid
        self.title = title
        self.summary = summary
        self.publishedAt = publishedAt
        self.durationSeconds = durationSeconds
        self.audioUrl = audioUrl
        self.audioSizeBytes = audioSizeBytes
        self.artworkUrl = artworkUrl
        self.chaptersUrl = chaptersUrl
        self.transcriptUrl = transcriptUrl
        self.createdAt = createdAt
    }

    init(row: Row) throws {
        id = row["id"]
        podcastId = row["podcast_id"]
        guid = row["guid"]
        title = row["title"]
        summary = row["summary"] ?? ""
        publishedAt = try row.instant("published_at")
        durationSeconds = row["duration_seconds"] ?? 0
        audioUrl = row["audio_url"]
        audioSizeBytes = row["audio_size_bytes"] ?? 0
        artworkUrl = row["artwork_url"]
        chaptersUrl = row["chapters_url"]
        transcriptUrl = row["transcript_url"]
        createdAt = try row.instant("created_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["podcast_id"] = podcastId
        container["guid"] = guid
        container["title"] = title
        container["summary"] = summary
        container["published_at"] = Instant.text(publishedAt)
        container["duration_seconds"] = durationSeconds
        container["audio_url"] = audioUrl
        container["audio_size_bytes"] = audioSizeBytes
        container["artwork_url"] = artworkUrl
        container["chapters_url"] = chaptersUrl
        container["transcript_url"] = transcriptUrl
        container["created_at"] = Instant.text(createdAt)
    }

    static let listSQL = """
        SELECT id, podcast_id, guid, title, '' AS summary, published_at, duration_seconds,
               audio_url, audio_size_bytes, artwork_url, chapters_url, transcript_url, created_at
        FROM episodes ORDER BY published_at DESC
    """

    static let all = DatabaseQuery<[Episode]>([]) { db in
        try Episode.fetchAll(db, sql: "SELECT * FROM episodes ORDER BY published_at DESC")
    }

    /// Lightweight list query omitting large HTML `summary` blobs for smooth scrolling.
    static let summaries = DatabaseQuery<[Episode]>([]) { db in
        try Episode.fetchAll(db, sql: listSQL)
    }

    static func forPodcast(_ podcastId: String) -> DatabaseQuery<[Episode]> {
        DatabaseQuery([]) { db in
            try Episode.fetchAll(db, sql: "SELECT * FROM episodes WHERE podcast_id = ? ORDER BY published_at DESC", arguments: [podcastId])
        }
    }
}

// MARK: - MediaState (User-owned progress, ratings, per-item overrides)

struct MediaState: Stamped {
    static let table = "media_state"

    var id: String
    var mediaKind: MediaKind
    var positionSeconds: Double
    var isFinished: Bool
    var finishedAt: Date?
    var lastHeardAt: Date?
    var timeListenedSeconds: Double
    var rating: Int?
    var isFavorite: Bool
    var isArchived: Bool
    var isManuallyAdded: Bool
    var overrides: MediaOverrides
    var updatedAt: Date

    var isInProgress: Bool {
        !isFinished && !isArchived && positionSeconds > 5
    }

    init(
        id: String,
        mediaKind: MediaKind,
        positionSeconds: Double = 0,
        isFinished: Bool = false,
        finishedAt: Date? = nil,
        lastHeardAt: Date? = nil,
        timeListenedSeconds: Double = 0,
        rating: Int? = nil,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        isManuallyAdded: Bool = false,
        overrides: MediaOverrides = MediaOverrides(),
        updatedAt: Date = .now
    ) {
        self.id = id
        self.mediaKind = mediaKind
        self.positionSeconds = positionSeconds
        self.isFinished = isFinished
        self.finishedAt = finishedAt
        self.lastHeardAt = lastHeardAt
        self.timeListenedSeconds = timeListenedSeconds
        self.rating = rating
        self.isFavorite = isFavorite
        self.isArchived = isArchived
        self.isManuallyAdded = isManuallyAdded
        self.overrides = overrides
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        let kindRaw: String = row["media_kind"]
        guard let kind = MediaKind(rawValue: kindRaw) else {
            throw RowDecodingError(description: "Invalid media_kind: \(kindRaw)")
        }
        mediaKind = kind
        positionSeconds = row["position_seconds"] ?? 0
        isFinished = row.flag("is_finished")
        finishedAt = try row.instant("finished_at", optional: true)
        lastHeardAt = try row.instant("last_heard_at", optional: true)
        timeListenedSeconds = row["time_listened_seconds"] ?? 0
        rating = row["rating"]
        isFavorite = row.flag("is_favorite")
        isArchived = row.flag("is_archived")
        isManuallyAdded = row.flag("is_manually_added")
        overrides = row.json("overrides", over: MediaOverrides())
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["media_kind"] = mediaKind.rawValue
        container["position_seconds"] = positionSeconds
        container["is_finished"] = isFinished ? 1 : 0
        container["finished_at"] = finishedAt.map(Instant.text)
        container["last_heard_at"] = lastHeardAt.map(Instant.text)
        container["time_listened_seconds"] = timeListenedSeconds
        container["rating"] = rating
        container["is_favorite"] = isFavorite ? 1 : 0
        container["is_archived"] = isArchived ? 1 : 0
        container["is_manually_added"] = isManuallyAdded ? 1 : 0
        container["overrides"] = try RowJSON.text(overrides)
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let all = DatabaseQuery<[MediaState]>([]) { db in
        try MediaState.fetchAll(db, sql: "SELECT * FROM media_state")
    }

    static func byId(_ id: String) -> DatabaseQuery<MediaState?> {
        DatabaseQuery(nil) { db in try MediaState.fetchOne(db, key: id) }
    }
}

// MARK: - Playlist

struct Playlist: Stamped {
    static let table = "playlists"
    static let queueID = "queue"
    static let recentID = "smart-recent"
    /// Queue and Recent Episodes are the only playlists the app shows; creating smart playlists was removed,
    /// so rows a user made earlier stay synced but hidden.
    static let builtInIDs = [queueID, recentID]

    var id: String
    var name: String
    var kind: PlaylistKind
    var color: String
    var icon: String
    var sortOrder: PlaylistSortOrder
    var position: Int
    var rules: PlaylistRules
    var itemIds: [String]
    var createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        kind: PlaylistKind = .smart,
        color: String = "orange",
        icon: String = "list.bullet",
        sortOrder: PlaylistSortOrder = .newest,
        position: Int = 0,
        rules: PlaylistRules = PlaylistRules(),
        itemIds: [String] = [],
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.color = color
        self.icon = icon
        self.sortOrder = sortOrder
        self.position = position
        self.rules = rules
        self.itemIds = itemIds
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        name = row["name"]
        kind = PlaylistKind(rawValue: row["kind"] ?? "smart") ?? .smart
        color = row["color"] ?? "orange"
        icon = row["icon"] ?? "list.bullet"
        sortOrder = PlaylistSortOrder(rawValue: row["sort_order"] ?? "newest") ?? .newest
        position = row["position"] ?? 0
        rules = row.json("rules", over: PlaylistRules())
        itemIds = (try? row.json("item_ids")) ?? []
        createdAt = try row.instant("created_at")
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["name"] = name
        container["kind"] = kind.rawValue
        container["color"] = color
        container["icon"] = icon
        container["sort_order"] = sortOrder.rawValue
        container["position"] = position
        container["rules"] = try RowJSON.text(rules)
        container["item_ids"] = try RowJSON.text(itemIds)
        container["created_at"] = Instant.text(createdAt)
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let builtIn = DatabaseQuery<[Playlist]>([]) { db in
        try Playlist.fetchAll(db, keys: builtInIDs).sorted { $0.position < $1.position }
    }

    static let queue = DatabaseQuery<Playlist?>(nil) { db in
        try Playlist.fetchOne(db, key: Playlist.queueID)
    }
}

// MARK: - Bookmark

struct Bookmark: Stamped {
    static let table = "bookmarks"

    var id: String
    var mediaKind: MediaKind
    var mediaId: String
    var positionSeconds: Double
    var endPositionSeconds: Double?
    var title: String
    var note: String
    var createdAt: Date
    var updatedAt: Date

    init(
        id: String = UUID().uuidString.lowercased(),
        mediaKind: MediaKind,
        mediaId: String,
        positionSeconds: Double,
        endPositionSeconds: Double? = nil,
        title: String = "",
        note: String = "",
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.mediaKind = mediaKind
        self.mediaId = mediaId
        self.positionSeconds = positionSeconds
        self.endPositionSeconds = endPositionSeconds
        self.title = title
        self.note = note
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        let kindRaw: String = row["media_kind"]
        mediaKind = MediaKind(rawValue: kindRaw) ?? .audiobook
        mediaId = row["media_id"]
        positionSeconds = row["position_seconds"] ?? 0
        endPositionSeconds = row["end_position_seconds"]
        title = row["title"] ?? ""
        note = row["note"] ?? ""
        createdAt = try row.instant("created_at")
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["media_kind"] = mediaKind.rawValue
        container["media_id"] = mediaId
        container["position_seconds"] = positionSeconds
        container["end_position_seconds"] = endPositionSeconds
        container["title"] = title
        container["note"] = note
        container["created_at"] = Instant.text(createdAt)
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let all = DatabaseQuery<[Bookmark]>([]) { db in
        try Bookmark.fetchAll(db, sql: "SELECT * FROM bookmarks ORDER BY created_at DESC")
    }

    static func forMedia(_ mediaId: String) -> DatabaseQuery<[Bookmark]> {
        DatabaseQuery([]) { db in
            try Bookmark.fetchAll(db, sql: "SELECT * FROM bookmarks WHERE media_id = ? ORDER BY position_seconds ASC", arguments: [mediaId])
        }
    }
}

// MARK: - AppSettings (Singleton synced row)

struct PlaybackSettings: Codable, Hashable, Sendable {
    var podcastSpeed: Double = 1.5
    var podcastSmartSpeed: SmartSpeedAnalyzer.Strength = .normal
    var podcastVoiceBoost: Bool = true
    var audiobookSpeed: Double = 1.25
    var audiobookSmartSpeed: SmartSpeedAnalyzer.Strength = .off
    var audiobookVoiceBoost: Bool = true
    var skipBackSeconds: Int = 15
    var skipForwardSeconds: Int = 30
    var smartResumeSeconds: Double = 2.0
    var lockScreenChapterScrubbing: Bool = true
    var continuousPlayback: Bool = true
}

struct StorageSettings: Codable, Hashable, Sendable {
    /// `nil` = Unlimited (default: store everything, subject to `freeSpaceFloorBytes`).
    var budgetBytes: Int64?
    /// Always preserve at least 2 GB free on device even when budget is Unlimited.
    var freeSpaceFloorBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// Global cellular download toggle (off = Wi-Fi only; per-podcast/per-book can override).
    var allowCellularDownloads: Bool = false
    /// Err on the side of downloading offline whenever playback starts on Wi-Fi.
    var downloadOnPlayWifi: Bool = true
    /// Also auto-download on play when cellular is allowed.
    var downloadOnPlayCellular: Bool = false
}

struct PodcastGlobalSettings: Codable, Hashable, Sendable {
    var autoDownloadNewEpisodes: Bool = true
    var defaultKeepLimit: EpisodeKeepLimit = .three
    var defaultAutoDelete: AutoDeletePolicy = .after24Hours
    var recentEpisodeWindow: RecentEpisodeWindow = .threeMonths
}

struct ListeningStats: Codable, Hashable, Sendable {
    var smartSpeedSavedSeconds: Double = 0
    var speedSavedSeconds: Double = 0
    var skipSavedSeconds: Double = 0
}

enum AdStrategy: String, Codable, Sendable {
    case harness, gemini
}

struct HostSettings: Codable, Hashable, Sendable {
    /// `nil` = Unlimited (subject to `freeSpaceFloorBytes`).
    var storageCapBytes: Int64?
    /// Always preserve at least 50 GB free on the external archive drive.
    var freeSpaceFloorBytes: Int64 = 50 * 1024 * 1024 * 1024
    var adStrategy: AdStrategy = .harness
    var harness: String = "grok"
    var model: String = "grok-4.7"
    var reasoningEffort: String = "medium"
    var adSkippingEnabled: Bool = true
}

struct AppSettings: SyncedRecord {
    static let table = "settings"
    static let rowID = "settings"

    var id: String = AppSettings.rowID
    var playback: PlaybackSettings = PlaybackSettings()
    var storage: StorageSettings = StorageSettings()
    var podcasts: PodcastGlobalSettings = PodcastGlobalSettings()
    var host: HostSettings = HostSettings()
    var stats: ListeningStats = ListeningStats()
    var updatedAt: Date = .now

    init(
        playback: PlaybackSettings = PlaybackSettings(),
        storage: StorageSettings = StorageSettings(),
        podcasts: PodcastGlobalSettings = PodcastGlobalSettings(),
        host: HostSettings = HostSettings(),
        stats: ListeningStats = ListeningStats(),
        updatedAt: Date = .now
    ) {
        self.id = AppSettings.rowID
        self.playback = playback
        self.storage = storage
        self.podcasts = podcasts
        self.host = host
        self.stats = stats
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        playback = row.json("playback", over: PlaybackSettings())
        storage = row.json("storage", over: StorageSettings())
        podcasts = row.json("podcasts", over: PodcastGlobalSettings())
        host = row.json("host", over: HostSettings())
        stats = row.json("stats", over: ListeningStats())
        updatedAt = (try? row.instant("updated_at", optional: true)) ?? .now
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["playback"] = try RowJSON.text(playback)
        container["storage"] = try RowJSON.text(storage)
        container["podcasts"] = try RowJSON.text(podcasts)
        container["host"] = try RowJSON.text(host)
        container["stats"] = try RowJSON.text(stats)
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let current = DatabaseQuery<AppSettings>(AppSettings()) { db in
        (try AppSettings.fetchOne(db, key: AppSettings.rowID)) ?? AppSettings()
    }

    func effectiveConfig(for audiobook: Audiobook, state: MediaState?) -> EffectivePlaybackConfig {
        EffectivePlaybackConfig(
            speed: state?.overrides.speed ?? playback.audiobookSpeed,
            smartSpeed: state?.overrides.smartSpeed ?? playback.audiobookSmartSpeed,
            voiceBoost: state?.overrides.voiceBoost ?? playback.audiobookVoiceBoost,
            introSkipSeconds: 0,
            outroSkipSeconds: 0
        )
    }

    func effectiveConfig(for podcast: Podcast?, state: MediaState?) -> EffectivePlaybackConfig {
        EffectivePlaybackConfig(
            speed: state?.overrides.speed ?? podcast?.overrides.speed ?? playback.podcastSpeed,
            smartSpeed: state?.overrides.smartSpeed ?? podcast?.overrides.smartSpeed ?? playback.podcastSmartSpeed,
            voiceBoost: state?.overrides.voiceBoost ?? podcast?.overrides.voiceBoost ?? playback.podcastVoiceBoost,
            introSkipSeconds: podcast?.overrides.introSkipSeconds ?? 0,
            outroSkipSeconds: podcast?.overrides.outroSkipSeconds ?? 0
        )
    }

    func allowsCellular(override policy: CellularPolicy) -> Bool {
        switch policy {
        case .inherit: storage.allowCellularDownloads
        case .allow: true
        case .wifiOnly: false
        }
    }

    func allowsCellular(podcast: Podcast?, state: MediaState?) -> Bool {
        if let state, state.overrides.cellularOverride != .inherit {
            return allowsCellular(override: state.overrides.cellularOverride)
        }
        if let podcast, podcast.overrides.cellularOverride != .inherit {
            return allowsCellular(override: podcast.overrides.cellularOverride)
        }
        return storage.allowCellularDownloads
    }

    func skipsAds(for podcast: Podcast?) -> Bool {
        podcast?.overrides.adSkipping ?? host.adSkippingEnabled
    }
}

// MARK: - EpisodeMirror (Published by home Mac host)

enum MirrorStatus: String, Codable, Hashable, Sendable {
    case pending
    case processing
    case ready
    case evicted
    case failed
}

struct EpisodeMirror: Stamped {
    static let table = "episode_mirrors"

    var id: String
    var status: MirrorStatus
    var audioSizeBytes: Int64
    var audioHash: String
    var durationSeconds: Double
    var integratedLufs: Double?
    var skipSegments: [SkipSegment]
    var hasTranscript: Bool
    var processedWith: String
    var processedAt: Date?
    var error: String?
    var updatedAt: Date

    init(
        id: String,
        status: MirrorStatus = .pending,
        audioSizeBytes: Int64 = 0,
        audioHash: String = "",
        durationSeconds: Double = 0,
        integratedLufs: Double? = nil,
        skipSegments: [SkipSegment] = [],
        hasTranscript: Bool = false,
        processedWith: String = "",
        processedAt: Date? = nil,
        error: String? = nil,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.status = status
        self.audioSizeBytes = audioSizeBytes
        self.audioHash = audioHash
        self.durationSeconds = durationSeconds
        self.integratedLufs = integratedLufs
        self.skipSegments = skipSegments
        self.hasTranscript = hasTranscript
        self.processedWith = processedWith
        self.processedAt = processedAt
        self.error = error
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        status = MirrorStatus(rawValue: row["status"] ?? "pending") ?? .pending
        audioSizeBytes = row["audio_size_bytes"] ?? 0
        audioHash = row["audio_hash"] ?? ""
        durationSeconds = row["duration_seconds"] ?? 0
        integratedLufs = row["integrated_lufs"]
        skipSegments = (try? row.json("skip_segments")) ?? []
        hasTranscript = row.flag("has_transcript")
        processedWith = row["processed_with"] ?? ""
        processedAt = try row.instant("processed_at", optional: true)
        error = row["error"]
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["status"] = status.rawValue
        container["audio_size_bytes"] = audioSizeBytes
        container["audio_hash"] = audioHash
        container["duration_seconds"] = durationSeconds
        container["integrated_lufs"] = integratedLufs
        container["skip_segments"] = try RowJSON.text(skipSegments)
        container["has_transcript"] = hasTranscript ? 1 : 0
        container["processed_with"] = processedWith
        container["processed_at"] = processedAt.map(Instant.text)
        container["error"] = error
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let all = DatabaseQuery<[EpisodeMirror]>([]) { db in
        try EpisodeMirror.fetchAll(db, sql: "SELECT * FROM episode_mirrors")
    }

    static func byId(_ id: String) -> DatabaseQuery<EpisodeMirror?> {
        DatabaseQuery(nil) { db in try EpisodeMirror.fetchOne(db, key: id) }
    }
}

// MARK: - HostStatus (Singleton row published by home Mac host)

struct HostHarnessModel: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var label: String
    var reasoningEfforts: [String]
    var defaultEffort: String?
}

struct HostHarnessInfo: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var label: String
    var available: Bool
    var detail: String?
    var defaultModel: String?
    var models: [HostHarnessModel]
}

struct HostStatus: Stamped {
    static let table = "host_status"
    static let rowID = "primary"

    var id: String
    var endpointUrl: String
    var hostName: String
    var driveName: String
    var driveMounted: Bool
    var driveTotalBytes: Int64
    var driveFreeBytes: Int64
    var archiveUsedBytes: Int64
    var archiveEpisodeCount: Int
    var queueDepth: Int
    var processingEpisodeId: String?
    var harnesses: [HostHarnessInfo]
    var lastSeenAt: Date
    var lastError: String?
    var updatedAt: Date

    init(
        id: String = HostStatus.rowID,
        endpointUrl: String = "",
        hostName: String = "",
        driveName: String = "",
        driveMounted: Bool = false,
        driveTotalBytes: Int64 = 0,
        driveFreeBytes: Int64 = 0,
        archiveUsedBytes: Int64 = 0,
        archiveEpisodeCount: Int = 0,
        queueDepth: Int = 0,
        processingEpisodeId: String? = nil,
        harnesses: [HostHarnessInfo] = [],
        lastSeenAt: Date = .now,
        lastError: String? = nil,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.endpointUrl = endpointUrl
        self.hostName = hostName
        self.driveName = driveName
        self.driveMounted = driveMounted
        self.driveTotalBytes = driveTotalBytes
        self.driveFreeBytes = driveFreeBytes
        self.archiveUsedBytes = archiveUsedBytes
        self.archiveEpisodeCount = archiveEpisodeCount
        self.queueDepth = queueDepth
        self.processingEpisodeId = processingEpisodeId
        self.harnesses = harnesses
        self.lastSeenAt = lastSeenAt
        self.lastError = lastError
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        id = row["id"]
        endpointUrl = row["endpoint_url"] ?? ""
        hostName = row["host_name"] ?? ""
        driveName = row["drive_name"] ?? ""
        driveMounted = row.flag("drive_mounted")
        driveTotalBytes = row["drive_total_bytes"] ?? 0
        driveFreeBytes = row["drive_free_bytes"] ?? 0
        archiveUsedBytes = row["archive_used_bytes"] ?? 0
        archiveEpisodeCount = row["archive_episode_count"] ?? 0
        queueDepth = row["queue_depth"] ?? 0
        processingEpisodeId = row["processing_episode_id"]
        harnesses = (try? row.json("harnesses")) ?? []
        lastSeenAt = try row.instant("last_seen_at")
        lastError = row["last_error"]
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id
        container["endpoint_url"] = endpointUrl
        container["host_name"] = hostName
        container["drive_name"] = driveName
        container["drive_mounted"] = driveMounted ? 1 : 0
        container["drive_total_bytes"] = driveTotalBytes
        container["drive_free_bytes"] = driveFreeBytes
        container["archive_used_bytes"] = archiveUsedBytes
        container["archive_episode_count"] = archiveEpisodeCount
        container["queue_depth"] = queueDepth
        container["processing_episode_id"] = processingEpisodeId
        container["harnesses"] = try RowJSON.text(harnesses)
        container["last_seen_at"] = Instant.text(lastSeenAt)
        container["last_error"] = lastError
        container["updated_at"] = Instant.text(updatedAt)
    }

    static let current = DatabaseQuery<HostStatus?>(nil) { db in
        try HostStatus.fetchOne(db, key: HostStatus.rowID)
    }
}
