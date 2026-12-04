import Foundation
import GRDB
import Observation
import os
import SyncEngine

@MainActor @Observable
final class LocalStore {
    nonisolated static let log = Logger(subsystem: "com.stefan.velocipod", category: "store")

    @ObservationIgnored let database: LocalDatabase
    @ObservationIgnored let client: SyncClient
    private(set) var pendingWrites = 0

    @ObservationIgnored private var lastWrite: Task<Void, Never>?
    @ObservationIgnored private var syncSpace = "none"

    init(database: LocalDatabase, client: SyncClient) {
        self.database = database
        self.client = client
    }

    /// Unsynced store over a temporary/test file for `swift test`.
    init(unsyncedAt url: URL) throws {
        database = try LocalDatabase(at: url)
        client = SyncClient(
            database: database.pool,
            schema: syncSchema,
            endpoint: URL(string: "http://localhost")!,
            token: { nil }
        )
        try client.migrate()
        try Self.ensureLocalTablesAndIndexes(in: database.pool)
    }

    nonisolated static func ensureLocalTablesAndIndexes(in pool: DatabasePool) throws {
        try pool.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS local_media (
                    media_id TEXT PRIMARY KEY,
                    media_kind TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL DEFAULT 0,
                    state TEXT NOT NULL DEFAULT 'queued',
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    is_manual_download INTEGER NOT NULL DEFAULT 0,
                    user_removed INTEGER NOT NULL DEFAULT 0,
                    evicted_for_space_bytes INTEGER,
                    retry_count INTEGER NOT NULL DEFAULT 0,
                    next_retry_at TEXT,
                    downloaded_at TEXT,
                    measured_lufs REAL,
                    true_duration_seconds REAL,
                    local_chapters TEXT NOT NULL DEFAULT '[]',
                    error_message TEXT,
                    audio_source TEXT NOT NULL DEFAULT 'origin',
                    audio_hash TEXT
                )
            """)
            // Additive upgrades for existing device installs created before these columns existed.
            let existingCols = Set(try Row.fetchAll(db, sql: "PRAGMA table_info(local_media)").compactMap { $0["name"] as String? })
            if !existingCols.contains("user_removed") {
                try db.execute(sql: "ALTER TABLE local_media ADD COLUMN user_removed INTEGER NOT NULL DEFAULT 0")
            }
            if !existingCols.contains("evicted_for_space_bytes") {
                try db.execute(sql: "ALTER TABLE local_media ADD COLUMN evicted_for_space_bytes INTEGER")
            }
            if !existingCols.contains("retry_count") {
                try db.execute(sql: "ALTER TABLE local_media ADD COLUMN retry_count INTEGER NOT NULL DEFAULT 0")
            }
            if !existingCols.contains("next_retry_at") {
                try db.execute(sql: "ALTER TABLE local_media ADD COLUMN next_retry_at TEXT")
            }
            if !existingCols.contains("audio_source") {
                try db.execute(sql: "ALTER TABLE local_media ADD COLUMN audio_source TEXT NOT NULL DEFAULT 'origin'")
            }
            if !existingCols.contains("audio_hash") {
                try db.execute(sql: "ALTER TABLE local_media ADD COLUMN audio_hash TEXT")
            }
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS local_playback_position (
                    media_id TEXT PRIMARY KEY,
                    position_seconds REAL NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL
                )
            """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_episodes_podcast_pub ON episodes(podcast_id, published_at DESC)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_media_state_kind ON media_state(media_kind)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_bookmarks_media ON bookmarks(media_id)")
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_local_media_state ON local_media(state)")
        }
    }

    var syncPosition: (cursor: Int, space: String) { (client.head, syncSpace) }
    var lastSyncedAt: Date? { client.lastSyncAt }
    var snapshotRows: Int? { client.snapshotRows }

    func watchSyncSpace() {
        let pool = database.pool
        Task { [client] in
            for await _ in Observations({ client.lastSyncAt }) {
                let space = try? await pool.read {
                    try String.fetchOne($0, sql: "SELECT value FROM _meta WHERE key = 'space'")
                }
                syncSpace = (space ?? nil) ?? "none"
            }
        }
    }

    @discardableResult
    func write<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) -> Task<T, any Error> {
        pendingWrites += 1
        let previous = lastWrite
        let pool = database.pool
        let task = Task<T, any Error> {
            defer { pendingWrites -= 1 }
            await previous?.value
            do {
                return try await pool.write(body)
            } catch {
                Self.log.error("A write failed: \(String(describing: error))")
                throw error
            }
        }
        lastWrite = Task { _ = await task.result }
        return task
    }

    func insert(_ record: some SyncedRecord) {
        write { try record.insert($0) }
    }

    func delete<R: SyncedRecord>(_: R.Type, id: R.ID) {
        write { _ = try R.deleteOne($0, key: R.key(id)) }
    }

    func modify<R: SyncedRecord>(
        _: R.Type, id: R.ID, orInsert make: (@Sendable () -> R)? = nil, _ change: @escaping @Sendable (inout R) -> Void
    ) {
        write { db in
            if let existing = try R.fetchOne(db, key: R.key(id)) {
                var changed = existing
                change(&changed)
                try changed.updateChanges(db, from: existing)
            } else if let make {
                var fresh = make()
                change(&fresh)
                try fresh.insert(db)
            }
        }
    }

    func put(_ record: some SyncedRecord) {
        write { try Self.put(record, in: $0) }
    }

    nonisolated static func put<R: SyncedRecord>(_ record: R, in db: Database) throws {
        guard let existing = try R.fetchOne(db, key: record.key) else { return try record.insert(db) }
        try record.updateChanges(db, from: existing)
    }

    func edit<R: Stamped>(_: R.Type, id: R.ID, _ change: @escaping @Sendable (inout R) -> Void) {
        modify(R.self, id: id) {
            change(&$0)
            $0.updatedAt = .now
        }
    }

    func updateSettings(_ change: @escaping @Sendable (inout AppSettings) -> Void) {
        modify(AppSettings.self, id: AppSettings.rowID, orInsert: { AppSettings() }) {
            change(&$0)
            $0.updatedAt = .now
        }
    }

    func updateMediaState(
        id: String,
        kind: MediaKind,
        _ change: @escaping @Sendable (inout MediaState) -> Void
    ) {
        modify(MediaState.self, id: id, orInsert: { MediaState(id: id, mediaKind: kind) }) {
            change(&$0)
            $0.updatedAt = .now
        }
    }

    func saveLocalPosition(mediaId: String, positionSeconds: Double) {
        write { db in
            let row = LocalPlaybackPosition(mediaId: mediaId, positionSeconds: max(0, positionSeconds), updatedAt: .now)
            try row.save(db)
        }
    }

    func saveLocalMedia(_ media: LocalMedia) {
        write { db in try media.save(db) }
    }

    func deleteLocalMedia(mediaId: String) {
        write { db in
            try db.execute(sql: "DELETE FROM local_media WHERE media_id = ?", arguments: [mediaId])
        }
    }

    func ensureDefaultPlaylists() {
        write { db in
            if try Playlist.fetchOne(db, key: Playlist.queueID) == nil {
                let queue = Playlist(
                    id: Playlist.queueID,
                    name: "Queue",
                    kind: .queue,
                    color: "orange",
                    icon: "text.line.first.and.arrowtriangle.forward",
                    sortOrder: .manual,
                    position: 0
                )
                try queue.insert(db)
            }
            if try Playlist.fetchOne(db, key: Playlist.recentID) == nil {
                let recent = Playlist(
                    id: Playlist.recentID,
                    name: "Recent Episodes",
                    kind: .smart,
                    color: "blue",
                    icon: "clock",
                    sortOrder: .newest,
                    position: 1,
                    rules: PlaylistRules(includeAudiobooks: false, downloadedOnly: false, unplayedOnly: true)
                )
                try recent.insert(db)
            }
        }
    }

    func read<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await database.pool.read(body)
    }

    func readBlocking<T>(_ body: (Database) throws -> T) throws -> T {
        try database.pool.read(body)
    }
}
