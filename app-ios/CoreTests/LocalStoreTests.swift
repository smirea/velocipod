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
}
