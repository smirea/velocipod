import Foundation
import GRDB

/// One library row: catalog book + synced user state + device download state, observed together.
struct AudiobookEntry: Identifiable, Hashable, Sendable {
    var book: Audiobook
    var state: MediaState?
    var local: LocalMedia?
    var localPositionSeconds: Double?

    var id: String { book.id }
    var isFinished: Bool { state?.isFinished ?? false }
    var isArchived: Bool { state?.isArchived ?? false }
    var isDownloaded: Bool { local?.state == .downloaded }
    var isPinned: Bool { local?.isPinned ?? false }

    /// The player's high-frequency local cursor runs ahead of the synced position between flushes.
    var positionSeconds: Double {
        guard !isFinished else { return 0 }
        return max(state?.positionSeconds ?? 0, localPositionSeconds ?? 0)
    }

    var isInProgress: Bool { !isFinished && !isArchived && positionSeconds > 5 }
    var isUnstarted: Bool { !isFinished && !isArchived && !isInProgress }

    var progress: Double {
        if isFinished { return 1 }
        guard book.durationSeconds > 0 else { return 0 }
        return min(1, positionSeconds / book.durationSeconds)
    }

    func speed(settings: AppSettings) -> Double {
        state?.overrides.speed ?? settings.playback.audiobookSpeed
    }

    func remainingLabel(settings: AppSettings) -> String {
        if isFinished { return "Finished" }
        if isArchived { return "Archived" }
        if !isInProgress { return Formatters.duration(book.durationSeconds / max(0.5, speed(settings: settings))) }
        return Formatters.remaining(book.durationSeconds - positionSeconds, rate: speed(settings: settings))
    }

    func chapterIndex(at seconds: Double) -> Int? {
        book.chapters.lastIndex { seconds >= $0.startSeconds - 0.1 }
    }

    func playableItem(settings: AppSettings, startAt: Double? = nil) -> PlayableItem {
        PlayableItem(
            id: book.id,
            mediaKind: .audiobook,
            title: book.title,
            subtitle: book.primarySeries ?? book.primaryAuthor,
            author: book.primaryAuthor,
            podcastId: nil,
            durationSeconds: book.durationSeconds,
            sampleRateHz: book.sampleRateHz,
            integratedLufs: book.integratedLufs,
            chapters: book.chapters,
            skipSegments: [],
            mediaKey: book.audioKey,
            remoteAudioURL: nil,
            coverKey: book.coverKey,
            artworkURL: nil,
            pdfKey: book.pdfKey,
            transcriptKey: book.transcriptKey,
            summary: book.description,
            audioSizeBytes: book.audioSizeBytes,
            initialPositionSeconds: startAt ?? positionSeconds,
            effectiveConfig: settings.effectiveConfig(for: book, state: state),
            allowsCellular: settings.allowsCellular(podcast: nil, state: state)
        )
    }

    static let all = DatabaseQuery<[AudiobookEntry]>([]) { db in
        // Omit large `chapters` JSON and `description` text from the library list; detail & player hydrate by id.
        let books = try Audiobook.fetchAll(db, sql: Audiobook.listSQL)
        let states = try MediaState.fetchAll(db, sql: "SELECT * FROM media_state WHERE media_kind = 'audiobook'")
        let locals = try LocalMedia.fetchAll(db, sql: "SELECT * FROM local_media WHERE media_kind = 'audiobook'")
        let positions = try LocalPlaybackPosition.fetchAll(db)
        let stateById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let localById = Dictionary(locals.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
        let positionById = Dictionary(positions.map { ($0.mediaId, $0.positionSeconds) }, uniquingKeysWith: { a, _ in a })
        return books.map {
            AudiobookEntry(book: $0, state: stateById[$0.id], local: localById[$0.id], localPositionSeconds: positionById[$0.id])
        }
    }

    static func byId(_ id: String) -> DatabaseQuery<AudiobookEntry?> {
        DatabaseQuery(nil) { db in
            guard let book = try Audiobook.fetchOne(db, key: id) else { return nil }
            return AudiobookEntry(
                book: book,
                state: try MediaState.fetchOne(db, key: id),
                local: try LocalMedia.fetchOne(db, key: id),
                localPositionSeconds: try LocalPlaybackPosition.fetchOne(db, key: id)?.positionSeconds
            )
        }
    }
}
