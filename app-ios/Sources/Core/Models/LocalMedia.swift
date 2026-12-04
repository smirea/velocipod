import Foundation
import GRDB

enum LocalDownloadState: String, Codable, Hashable, Sendable {
    case queued
    case downloading
    case downloaded
    case failed
    case removed
}

enum LocalAudioSource: String, Codable, Hashable, Sendable {
    case origin
    case mirror
    case r2
}

/// Device-local download metadata stored in the same SQLite database (outside `syncSchema`) so UI views
/// can observe synced catalog rows + local download state in one `ValueObservation`.
struct LocalMedia: FetchableRecord, PersistableRecord, Identifiable, Hashable, Sendable {
    static let databaseTableName = "local_media"

    var id: String { mediaId }
    var mediaId: String
    var mediaKind: MediaKind
    var sizeBytes: Int64
    var state: LocalDownloadState
    var isPinned: Bool
    var isManualDownload: Bool
    var userRemoved: Bool
    var evictedForSpaceBytes: Int64?
    var retryCount: Int
    var nextRetryAt: Date?
    var downloadedAt: Date?
    var measuredLufs: Double?
    var trueDurationSeconds: Double?
    var localChapters: [MediaChapter]
    var errorMessage: String?
    var audioSource: LocalAudioSource
    var audioHash: String?

    init(
        mediaId: String,
        mediaKind: MediaKind,
        sizeBytes: Int64 = 0,
        state: LocalDownloadState = .queued,
        isPinned: Bool = false,
        isManualDownload: Bool = false,
        userRemoved: Bool = false,
        evictedForSpaceBytes: Int64? = nil,
        retryCount: Int = 0,
        nextRetryAt: Date? = nil,
        downloadedAt: Date? = nil,
        measuredLufs: Double? = nil,
        trueDurationSeconds: Double? = nil,
        localChapters: [MediaChapter] = [],
        errorMessage: String? = nil,
        audioSource: LocalAudioSource? = nil,
        audioHash: String? = nil
    ) {
        self.mediaId = mediaId
        self.mediaKind = mediaKind
        self.sizeBytes = sizeBytes
        self.state = state
        self.isPinned = isPinned
        self.isManualDownload = isManualDownload
        self.userRemoved = userRemoved
        self.evictedForSpaceBytes = evictedForSpaceBytes
        self.retryCount = retryCount
        self.nextRetryAt = nextRetryAt
        self.downloadedAt = downloadedAt
        self.measuredLufs = measuredLufs
        self.trueDurationSeconds = trueDurationSeconds
        self.localChapters = localChapters
        self.errorMessage = errorMessage
        self.audioSource = audioSource ?? (mediaKind == .audiobook ? .r2 : .origin)
        self.audioHash = audioHash
    }

    init(row: Row) throws {
        mediaId = row["media_id"]
        mediaKind = MediaKind(rawValue: row["media_kind"] ?? "episode") ?? .episode
        sizeBytes = row["size_bytes"] ?? 0
        state = LocalDownloadState(rawValue: row["state"] ?? "queued") ?? .queued
        isPinned = row.flag("is_pinned")
        isManualDownload = row.flag("is_manual_download")
        userRemoved = row.flag("user_removed")
        evictedForSpaceBytes = row["evicted_for_space_bytes"]
        retryCount = row["retry_count"] ?? 0
        nextRetryAt = try row.instant("next_retry_at", optional: true)
        downloadedAt = try row.instant("downloaded_at", optional: true)
        measuredLufs = row["measured_lufs"]
        trueDurationSeconds = row["true_duration_seconds"]
        localChapters = (try? row.json("local_chapters")) ?? []
        errorMessage = row["error_message"]
        let defaultSource: LocalAudioSource = mediaKind == .audiobook ? .r2 : .origin
        audioSource = (row["audio_source"] as String?).flatMap(LocalAudioSource.init(rawValue:)) ?? defaultSource
        audioHash = row["audio_hash"]
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["media_id"] = mediaId
        container["media_kind"] = mediaKind.rawValue
        container["size_bytes"] = sizeBytes
        container["state"] = state.rawValue
        container["is_pinned"] = isPinned ? 1 : 0
        container["is_manual_download"] = isManualDownload ? 1 : 0
        container["user_removed"] = userRemoved ? 1 : 0
        container["evicted_for_space_bytes"] = evictedForSpaceBytes
        container["retry_count"] = retryCount
        container["next_retry_at"] = nextRetryAt.map(Instant.text)
        container["downloaded_at"] = downloadedAt.map(Instant.text)
        container["measured_lufs"] = measuredLufs
        container["true_duration_seconds"] = trueDurationSeconds
        container["local_chapters"] = try RowJSON.text(localChapters)
        container["error_message"] = errorMessage
        container["audio_source"] = audioSource.rawValue
        container["audio_hash"] = audioHash
    }

    /// Deterministic file path derived from `(mediaKind, mediaId)` under Application Support (excluded from backup).
    static func mediaRootDirectory(base: URL = LocalDatabase.directory) -> URL {
        base.appending(path: "Media", directoryHint: .isDirectory)
    }

    static func fileURL(mediaId: String, mediaKind: MediaKind, base: URL = LocalDatabase.directory) -> URL {
        let ext = mediaKind == .audiobook ? "m4b" : "audio"
        let safeId = mediaId.replacingOccurrences(of: "/", with: "_")
        return mediaRootDirectory(base: base)
            .appending(path: mediaKind.rawValue, directoryHint: .isDirectory)
            .appending(path: "\(safeId).\(ext)")
    }

    func fileURL(base: URL = LocalDatabase.directory) -> URL {
        Self.fileURL(mediaId: mediaId, mediaKind: mediaKind, base: base)
    }

    static let all = DatabaseQuery<[LocalMedia]>([]) { db in
        try LocalMedia.fetchAll(db, sql: "SELECT * FROM local_media ORDER BY downloaded_at DESC")
    }

    static func byId(_ mediaId: String) -> DatabaseQuery<LocalMedia?> {
        DatabaseQuery(nil) { db in
            try LocalMedia.fetchOne(db, sql: "SELECT * FROM local_media WHERE media_id = ?", arguments: [mediaId])
        }
    }
}

/// High-frequency local playback cursor kept outside sync so scrubbing / 1s ticks never spam `_outbox`.
struct LocalPlaybackPosition: FetchableRecord, PersistableRecord, Hashable, Sendable {
    static let databaseTableName = "local_playback_position"

    var mediaId: String
    var positionSeconds: Double
    var updatedAt: Date

    init(mediaId: String, positionSeconds: Double, updatedAt: Date = .now) {
        self.mediaId = mediaId
        self.positionSeconds = positionSeconds
        self.updatedAt = updatedAt
    }

    init(row: Row) throws {
        mediaId = row["media_id"]
        positionSeconds = row["position_seconds"] ?? 0
        updatedAt = try row.instant("updated_at")
    }

    func encode(to container: inout PersistenceContainer) throws {
        container["media_id"] = mediaId
        container["position_seconds"] = positionSeconds
        container["updated_at"] = Instant.text(updatedAt)
    }
}
