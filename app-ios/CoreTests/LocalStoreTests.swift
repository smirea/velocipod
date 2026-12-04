import Foundation
import Testing
@testable import Core

@Suite("LocalStore & Sync Schema")
struct LocalStoreTests {
    @MainActor
    @Test("LocalStore migrates synced tables, local_media, and default playlists")
    func localStoreMigrationAndState() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "velocipod-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try LocalStore(unsyncedAt: dir.appending(path: "test.sqlite"))
        store.ensureDefaultPlaylists()

        let book = Audiobook(
            id: "B009PRJ6BS",
            title: "Antifragile",
            authors: ["Nassim Nicholas Taleb"],
            durationSeconds: 58483,
            audioKey: "audiobooks/B009PRJ6BS/abc.m4b",
            audioSizeBytes: 928_277_973,
            sampleRateHz: 44100,
            integratedLufs: -18.5,
            chapters: [MediaChapter(id: 0, title: "Intro", startSeconds: 0, endSeconds: 22.5)]
        )
        store.put(book)
        store.updateMediaState(id: book.id, kind: .audiobook) { state in
            state.positionSeconds = 1234.5
            state.rating = 5
        }
        store.saveLocalMedia(LocalMedia(
            mediaId: book.id,
            mediaKind: .audiobook,
            sizeBytes: book.audioSizeBytes,
            state: .downloaded,
            isPinned: true
        ))
        try await store.write { _ in }.value

        let fetchedBook = try store.readBlocking { try Audiobook.fetchOne($0, key: "B009PRJ6BS") }
        let fetchedState = try store.readBlocking { try MediaState.fetchOne($0, key: "B009PRJ6BS") }
        let fetchedLocal = try store.readBlocking { try LocalMedia.fetchOne($0, key: "B009PRJ6BS") }
        let playlists = try store.readBlocking { try Playlist.builtIn.fetch($0) }

        #expect(fetchedBook?.title == "Antifragile")
        #expect(fetchedBook?.integratedLufs == -18.5)
        #expect(fetchedState?.positionSeconds == 1234.5)
        #expect(fetchedState?.rating == 5)
        #expect(fetchedLocal?.isPinned == true)
        #expect(playlists.contains(where: { $0.id == Playlist.queueID }))
    }

    @MainActor
    @Test("Upgrading a database created before podcasts.last_viewed_at adds the column and defaults missing settings keys")
    func upgradeFromPreLastViewedAtSchema() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "velocipod-upgrade-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appending(path: "upgrade.sqlite")

        let legacy = try LocalDatabase(at: dbURL)
        try await legacy.pool.write { db in
            try db.execute(sql: """
                CREATE TABLE podcasts (
                    id TEXT PRIMARY KEY,
                    feed_url TEXT NOT NULL,
                    title TEXT NOT NULL,
                    author TEXT NOT NULL DEFAULT '',
                    description TEXT NOT NULL DEFAULT '',
                    artwork_url TEXT,
                    is_subscribed INTEGER NOT NULL DEFAULT 1,
                    is_pinned INTEGER NOT NULL DEFAULT 0,
                    overrides TEXT NOT NULL DEFAULT '{}',
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
            """)
            try db.execute(sql: """
                CREATE TABLE settings (
                    id TEXT PRIMARY KEY,
                    playback TEXT NOT NULL DEFAULT '{}',
                    storage TEXT NOT NULL DEFAULT '{}',
                    podcasts TEXT NOT NULL DEFAULT '{}',
                    stats TEXT NOT NULL DEFAULT '{}',
                    updated_at TEXT NOT NULL DEFAULT ''
                )
            """)
            try db.execute(
                sql: "INSERT INTO podcasts (id, feed_url, title, is_subscribed, is_pinned, created_at, updated_at) VALUES (?, ?, ?, 1, 1, ?, ?)",
                arguments: ["pod-1", "https://example.com/feed.xml", "Existing Show", "2026-11-01T00:00:00.000Z", "2026-11-01T00:00:00.000Z"]
            )
            try db.execute(
                sql: "INSERT INTO settings (id, podcasts, updated_at) VALUES ('settings', '{\"autoDownloadNewEpisodes\":false}', '2026-11-01T00:00:00.000Z')"
            )
        }

        let upgraded = try LocalStore(unsyncedAt: dbURL)
        let podcast = try upgraded.readBlocking { try Podcast.fetchOne($0, key: "pod-1") }
        let settings = try upgraded.readBlocking { try AppSettings.current.fetch($0) }

        #expect(podcast?.title == "Existing Show")
        #expect(podcast?.isPinned == true)
        #expect(podcast?.lastViewedAt == nil)
        #expect(settings.podcasts.autoDownloadNewEpisodes == false)
        #expect(settings.podcasts.recentEpisodeWindow == .threeMonths)

        let viewedAt = Date(timeIntervalSince1970: 1_800_000_000)
        upgraded.edit(Podcast.self, id: "pod-1") { $0.lastViewedAt = viewedAt }
        try await upgraded.write { _ in }.value

        let saved = try upgraded.readBlocking { try Podcast.fetchOne($0, key: "pod-1") }
        #expect(saved?.lastViewedAt == viewedAt)
    }
}
