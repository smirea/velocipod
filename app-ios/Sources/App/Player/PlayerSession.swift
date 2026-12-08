import AVFoundation
import Foundation
import GRDB
import MediaPlayer
import Observation
import os
import UIKit

@MainActor @Observable
final class PlayerSession {
    nonisolated static let log = Logger(subsystem: "com.stefan.velocipod", category: "player")

    let store: LocalStore
    let engine: any AudioPlaybackEngineProtocol
    let downloads: any DownloadCenterProtocol

    private(set) var currentItem: PlayableItem?
    private(set) var isPlaying = false
    private(set) var activeChapterTitle: String?
    private(set) var snapshot = AudioPlaybackSnapshot()
    private(set) var pendingPlayItem: PlayableItem?
    @ObservationIgnored private var pendingPlayRequestedAt: Date?
    var pendingCellularPrompt: PlayableItem?
    var isNowPlayingPresented = false
    /// Set when an item ends and nothing continues it: what to play now. Cleared by playing anything.
    private(set) var finishedPrompt: FinishedPrompt?

    /// Temporary Undo Large Seek target (visible for 12s after a seek >30s).
    private(set) var undoSeekTargetSeconds: Double?
    private(set) var undoSeekLabel: String?
    @ObservationIgnored private var undoClearTask: Task<Void, Never>?

    /// Sleep timer state.
    private(set) var sleepTimer: SleepTimerOption = .off
    private(set) var sleepTimerRemainingSeconds: Double?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?

    private(set) var skipBackSeconds = PlaybackSettings().skipBackSeconds
    private(set) var skipForwardSeconds = PlaybackSettings().skipForwardSeconds

    /// Smart Resume tracking.
    @ObservationIgnored private var pausedAt: Date?
    /// The item that just finished or was archived. The stop that follows (the end-of-item pause, or loading
    /// the next Queue item) must not flush its old position or clear `isArchived`.
    @ObservationIgnored private var endedItemId: String?
    @ObservationIgnored private var lastLocalPositionWrite = Date.distantPast
    @ObservationIgnored private var lastSyncedPositionWrite = Date.distantPast
    @ObservationIgnored private var lastSyncedSmartSpeedSaved: Double = 0
    @ObservationIgnored private var lastChapterIndexForSleep: Int?
    @ObservationIgnored private var lastNowPlayingChapterIndex: Int?
    private var artworkImageCache: (id: String, key: String, image: UIImage)?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var settingsObservation: AnyDatabaseCancellable?
    @ObservationIgnored private var podcastSkipObservation: AnyDatabaseCancellable?

    init(
        store: LocalStore,
        engine: any AudioPlaybackEngineProtocol,
        downloads: any DownloadCenterProtocol
    ) {
        self.store = store
        self.engine = engine
        self.downloads = downloads

        Self.installRemoteCommands(session: self)
        observeRemoteSkipIntervals()
        wireCallbacks()
    }

    /// Loads the last item paused at its saved position so the mini player, Control Center, the lock screen,
    /// and headphone play buttons can resume it after a relaunch without opening a screen first.
    func restoreLastPlayed() {
        restoreTask = Task { [weak self] in
            guard let self else { return }
            defer { self.restoreTask = nil }
            let candidate = try? await store.read { db in
                PlaybackResume.lastPlayed(
                    states: try MediaState.fetchAll(db),
                    localPositions: try LocalPlaybackPosition.fetchAll(db)
                )
            }
            guard let candidate = candidate ?? nil, let item = await buildPlayableItem(mediaId: candidate.mediaId) else { return }
            let fileURL = LocalMedia.fileURL(mediaId: item.id, mediaKind: item.mediaKind)
            guard !Task.isCancelled, activeMediaId == nil, FileManager.default.fileExists(atPath: fileURL.path) else { return }
            await loadAndStart(item: item, fileURL: fileURL, startAt: nil, autoplay: false, pausedSince: candidate.heardAt)
        }
    }

    var activeMediaId: String? { currentItem?.id ?? pendingPlayItem?.id }

    var nowPlayingArtwork: UIImage? {
        guard let cached = artworkImageCache, cached.id == currentItem?.id else { return nil }
        return cached.image
    }

    var activeChapter: MediaChapter? {
        guard let item = currentItem, !item.chapters.isEmpty else { return nil }
        let pos = snapshot.currentTimeSeconds
        return item.chapters.last(where: { pos >= $0.startSeconds - 0.1 }) ?? item.chapters.first
    }

    var activeChapterIndex: Int? {
        guard let item = currentItem, let chapter = activeChapter else { return nil }
        return item.chapters.firstIndex(of: chapter)
    }

    func play(item: PlayableItem, startAt overrideSeconds: Double? = nil) {
        restoreTask?.cancel()
        finishedPrompt = nil
        // Same item already loaded: seek if requested, else resume/toggle.
        if currentItem?.id == item.id {
            if let overrideSeconds {
                seek(to: overrideSeconds, recordUndo: true)
                if !snapshot.isPlaying { resumePlayback() }
            } else if snapshot.isPlaying {
                pause()
            } else {
                resumePlayback()
            }
            return
        }

        let fileURL = LocalMedia.fileURL(mediaId: item.id, mediaKind: item.mediaKind)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            pendingPlayItem = nil
            Task { await loadAndStart(item: item, fileURL: fileURL, startAt: overrideSeconds, autoplay: true) }
            return
        }

        guard downloads.isOnline else { return }

        // Not downloaded yet: err on the side of downloading offline when on Wi-Fi or cellular allowed.
        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        if downloads.onWiFi {
            beginDownloadAndPlayWhenReady(item: item, startAt: overrideSeconds, allowCellularOverride: false)
        } else if item.allowsCellular || settings.storage.downloadOnPlayCellular {
            beginDownloadAndPlayWhenReady(item: item, startAt: overrideSeconds, allowCellularOverride: true)
        } else {
            // Explicit tap on cellular while cellular downloads are off -> prompt user cleanly.
            pendingCellularPrompt = item
        }
    }

    func confirmCellularDownloadOnce() {
        guard let item = pendingCellularPrompt else { return }
        pendingCellularPrompt = nil
        beginDownloadAndPlayWhenReady(item: item, startAt: nil, allowCellularOverride: true)
    }

    func confirmCellularAlwaysAllow() {
        guard let item = pendingCellularPrompt else { return }
        pendingCellularPrompt = nil
        if let podcastId = item.podcastId {
            store.edit(Podcast.self, id: podcastId) { $0.overrides.cellularOverride = .allow }
        } else {
            store.updateMediaState(id: item.id, kind: item.mediaKind) { $0.overrides.cellularOverride = .allow }
        }
        beginDownloadAndPlayWhenReady(item: item, startAt: nil, allowCellularOverride: true)
    }

    func queueForWiFiInstead() {
        guard let item = pendingCellularPrompt else { return }
        pendingCellularPrompt = nil
        downloads.download(item: item, manual: true, allowCellularOverride: false)
    }

    func togglePlayPause() {
        if snapshot.isPlaying {
            pause()
        } else {
            resumePlayback()
        }
    }

    func pause() {
        engine.pause()
    }

    func resumePlayback() {
        guard currentItem != nil else {
            // A headphone or lock-screen play right after launch can land before the restore finishes loading.
            if let restoreTask {
                Task {
                    await restoreTask.value
                    if self.currentItem != nil { self.resumePlayback() }
                }
            }
            return
        }
        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        if let pausedAt, Date.now.timeIntervalSince(pausedAt) > 10, settings.playback.smartResumeSeconds > 0 {
            let rewound = max(0, snapshot.currentTimeSeconds - settings.playback.smartResumeSeconds)
            engine.seek(to: rewound, bypassSkipAtStart: false)
        }
        if let currentItem { loadNowPlayingArtwork(for: currentItem) }
        engine.play()
    }

    func dismissFinishedPrompt() {
        finishedPrompt = nil
    }

    func stop() {
        flushProgressToSync(isFinished: false)
        unload()
        pendingPlayItem = nil
        pendingPlayRequestedAt = nil
    }

    /// Every Mark Played / Mark Finished goes through here. Finishing the loaded item ends it the way playing to
    /// its end does: if it was playing the Queue continues, otherwise it unloads. Left loaded, its next flush
    /// (a pause, backgrounding, loading another item) would save its old position back as unfinished progress.
    func setPlayed(_ played: Bool, id: String, kind: MediaKind) {
        let finishesLoaded = played && currentItem?.id == id
        if finishesLoaded { endedItemId = id }
        store.updateMediaState(id: id, kind: kind) { state in
            state.isFinished = played
            state.finishedAt = played ? .now : nil
            if played {
                state.isArchived = false
                state.positionSeconds = 0
            }
        }
        guard played else { return }
        store.modify(Playlist.self, id: Playlist.queueID) { queue in
            queue.itemIds.removeAll { $0 == id }
            queue.updatedAt = .now
        }
        store.write { db in
            try db.execute(sql: "DELETE FROM local_playback_position WHERE media_id = ?", arguments: [id])
        }
        if finishesLoaded {
            endFinishedItem(id, continues: isPlaying && continuousPlayback)
        }
    }

    /// Marks an item done without finishing it: drops it from In Progress, Listen, Queue, and show badges while
    /// preserving its saved position and keeping `isFinished = false`. Unloads if currently loaded.
    func setArchived(_ archived: Bool, id: String, kind: MediaKind) {
        let endsLoaded = archived && currentItem?.id == id
        let currentPosition = endsLoaded ? snapshot.currentTimeSeconds : nil
        if endsLoaded { endedItemId = id }
        store.updateMediaState(id: id, kind: kind) { state in
            state.isArchived = archived
            if archived {
                state.isFinished = false
                state.finishedAt = nil
                if let currentPosition, currentPosition > 0 {
                    state.positionSeconds = currentPosition
                }
            }
        }
        guard archived else { return }
        if let currentPosition, currentPosition > 0 {
            store.saveLocalPosition(mediaId: id, positionSeconds: currentPosition)
        }
        store.modify(Playlist.self, id: Playlist.queueID) { queue in
            queue.itemIds.removeAll { $0 == id }
            queue.updatedAt = .now
        }
        if endsLoaded {
            endFinishedItem(id, continues: isPlaying && continuousPlayback, wasArchived: true)
        }
    }

    func resetProgress(id: String, kind: MediaKind) {
        store.updateMediaState(id: id, kind: kind) { state in
            state.positionSeconds = 0
            state.isFinished = false
            state.finishedAt = nil
            state.isArchived = false
        }
        store.write { db in
            try db.execute(sql: "DELETE FROM local_playback_position WHERE media_id = ?", arguments: [id])
        }
        if currentItem?.id == id {
            seek(to: 0, recordUndo: true)
        }
    }

    private func unload() {
        artworkTask?.cancel()
        artworkTask = nil
        artworkImageCache = nil
        podcastSkipObservation?.cancel()
        podcastSkipObservation = nil
        engine.stop()
        currentItem = nil
        isPlaying = false
        activeChapterTitle = nil
        isNowPlayingPresented = false
        cancelSleepTimer()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func seek(to seconds: Double, recordUndo: Bool = true, bypassSkipAtStart: Bool = true) {
        guard let item = currentItem else { return }
        let clamped = max(0, min(item.durationSeconds, seconds))
        endedItemId = nil
        let previous = snapshot.currentTimeSeconds
        if recordUndo && abs(clamped - previous) >= 30 {
            armUndoSeek(from: previous)
        }
        engine.seek(to: clamped, bypassSkipAtStart: bypassSkipAtStart)
        store.saveLocalPosition(mediaId: item.id, positionSeconds: clamped)
        updateNowPlayingInfo()
    }

    func undoLargeSeek() {
        guard let target = undoSeekTargetSeconds else { return }
        clearUndoSeek()
        seek(to: target, recordUndo: false, bypassSkipAtStart: true)
    }

    func skipForward() {
        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        seek(to: snapshot.currentTimeSeconds + Double(settings.playback.skipForwardSeconds), recordUndo: false, bypassSkipAtStart: false)
    }

    func skipBackward() {
        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        seek(to: snapshot.currentTimeSeconds - Double(settings.playback.skipBackSeconds), recordUndo: false, bypassSkipAtStart: true)
    }

    func remoteNextTrack() {
        switch currentItem?.remoteTrackAction {
        case .chapter: nextChapter()
        case .skip: skipForward()
        case nil: break
        }
    }

    func remotePreviousTrack() {
        switch currentItem?.remoteTrackAction {
        case .chapter: previousChapter()
        case .skip: skipBackward()
        case nil: break
        }
    }

    func nextChapter() {
        guard let item = currentItem, let idx = activeChapterIndex, idx + 1 < item.chapters.count else { return }
        seek(to: item.chapters[idx + 1].startSeconds, recordUndo: true)
    }

    func previousChapter() {
        guard let item = currentItem, let idx = activeChapterIndex else { return }
        let currentStart = item.chapters[idx].startSeconds
        if snapshot.currentTimeSeconds - currentStart > 4 || idx == 0 {
            seek(to: currentStart, recordUndo: false)
        } else {
            seek(to: item.chapters[idx - 1].startSeconds, recordUndo: true)
        }
    }

    enum ConfigField { case speed, smartSpeed, voiceBoost, all }

    func applyLiveConfig(
        _ config: EffectivePlaybackConfig,
        changed: ConfigField = .all,
        persistScope: ConfigPersistScope? = .item
    ) {
        guard let existing = currentItem else { return }
        let item = PlayableItem(
            id: existing.id,
            mediaKind: existing.mediaKind,
            title: existing.title,
            subtitle: existing.subtitle,
            author: existing.author,
            podcastId: existing.podcastId,
            durationSeconds: existing.durationSeconds,
            sampleRateHz: existing.sampleRateHz,
            integratedLufs: existing.integratedLufs,
            chapters: existing.chapters,
            skipSegments: existing.skipSegments,
            mediaKey: existing.mediaKey,
            remoteAudioURL: existing.remoteAudioURL,
            coverKey: existing.coverKey,
            artworkURL: existing.artworkURL,
            fallbackArtworkURL: existing.fallbackArtworkURL,
            pdfKey: existing.pdfKey,
            transcriptKey: existing.transcriptKey,
            summary: existing.summary,
            audioSizeBytes: existing.audioSizeBytes,
            initialPositionSeconds: snapshot.currentTimeSeconds,
            effectiveConfig: config,
            allowsCellular: existing.allowsCellular
        )
        currentItem = item
        engine.updateConfig(config)
        updateNowPlayingInfo()

        guard let persistScope else { return }
        switch persistScope {
        case .item:
            if let podcastId = item.podcastId {
                store.edit(Podcast.self, id: podcastId) {
                    switch changed {
                    case .speed: $0.overrides.speed = config.speed
                    case .smartSpeed: $0.overrides.smartSpeed = config.smartSpeed
                    case .voiceBoost: $0.overrides.voiceBoost = config.voiceBoost
                    case .all:
                        $0.overrides.speed = config.speed
                        $0.overrides.smartSpeed = config.smartSpeed
                        $0.overrides.voiceBoost = config.voiceBoost
                    }
                }
            } else {
                store.updateMediaState(id: item.id, kind: item.mediaKind) {
                    switch changed {
                    case .speed: $0.overrides.speed = config.speed
                    case .smartSpeed: $0.overrides.smartSpeed = config.smartSpeed
                    case .voiceBoost: $0.overrides.voiceBoost = config.voiceBoost
                    case .all:
                        $0.overrides.speed = config.speed
                        $0.overrides.smartSpeed = config.smartSpeed
                        $0.overrides.voiceBoost = config.voiceBoost
                    }
                }
            }
        case .global:
            store.updateSettings { settings in
                if item.mediaKind == .audiobook {
                    settings.playback.audiobookSpeed = config.speed
                    settings.playback.audiobookSmartSpeed = config.smartSpeed
                    settings.playback.audiobookVoiceBoost = config.voiceBoost
                } else {
                    settings.playback.podcastSpeed = config.speed
                    settings.playback.podcastSmartSpeed = config.smartSpeed
                    settings.playback.podcastVoiceBoost = config.voiceBoost
                }
            }
        }
    }

    enum ConfigPersistScope { case item, global }

    func addBookmark(title: String = "", note: String = "") {
        guard let item = currentItem else { return }
        let label = title.isEmpty ? (activeChapter?.title ?? Formatters.clock(snapshot.currentTimeSeconds)) : title
        saveBookmark(
            mediaId: item.id,
            mediaKind: item.mediaKind,
            positionSeconds: snapshot.currentTimeSeconds,
            title: label,
            note: note
        )
    }

    func saveBookmark(mediaId: String, mediaKind: MediaKind, positionSeconds: Double, title: String = "", note: String = "") {
        let label = title.isEmpty ? Formatters.clock(positionSeconds) : title
        let bookmark = Bookmark(
            mediaKind: mediaKind,
            mediaId: mediaId,
            positionSeconds: max(0, positionSeconds),
            title: label,
            note: note
        )
        store.insert(bookmark)
    }

    func setSleepTimer(_ option: SleepTimerOption) {
        cancelSleepTimer()
        sleepTimer = option
        lastChapterIndexForSleep = activeChapterIndex
        switch option {
        case .off:
            sleepTimerRemainingSeconds = nil
        case .minutes(let mins):
            sleepTimerRemainingSeconds = Double(mins * 60)
            sleepTimerTask = Task { [weak self] in
                while let self, !Task.isCancelled, let rem = self.sleepTimerRemainingSeconds {
                    if rem <= 5.0 && rem > 0 {
                        self.engine.setVolume(Float(max(0.05, rem / 5.0)))
                    }
                    if rem <= 0 {
                        self.pause()
                        self.engine.setVolume(1.0)
                        self.sleepTimer = .off
                        self.sleepTimerRemainingSeconds = nil
                        return
                    }
                    try? await Task.sleep(for: .seconds(0.5))
                    self.sleepTimerRemainingSeconds = max(0, rem - 0.5)
                }
            }
        case .endOfChapter, .endOfItem:
            sleepTimerRemainingSeconds = nil
        }
    }

    func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = .off
        sleepTimerRemainingSeconds = nil
        engine.setVolume(1.0)
    }

    func handleSceneDidEnterBackground() {
        flushProgressToSync(isFinished: false)
    }

    func addToQueue(_ item: PlayableItem, playNext: Bool) {
        store.modify(Playlist.self, id: Playlist.queueID) { queue in
            queue.itemIds.removeAll { $0 == item.id }
            if playNext {
                queue.itemIds.insert(item.id, at: 0)
            } else {
                queue.itemIds.append(item.id)
            }
            queue.updatedAt = .now
        }
    }

    // MARK: - Private

    private func beginDownloadAndPlayWhenReady(item: PlayableItem, startAt: Double?, allowCellularOverride: Bool) {
        var queued = item
        if let startAt {
            queued = PlayableItem(
                id: item.id, mediaKind: item.mediaKind, title: item.title, subtitle: item.subtitle,
                author: item.author, podcastId: item.podcastId, durationSeconds: item.durationSeconds,
                sampleRateHz: item.sampleRateHz, integratedLufs: item.integratedLufs, chapters: item.chapters,
                skipSegments: item.skipSegments, mediaKey: item.mediaKey, remoteAudioURL: item.remoteAudioURL,
                coverKey: item.coverKey, artworkURL: item.artworkURL, fallbackArtworkURL: item.fallbackArtworkURL, pdfKey: item.pdfKey,
                transcriptKey: item.transcriptKey,
                summary: item.summary, audioSizeBytes: item.audioSizeBytes, initialPositionSeconds: startAt,
                effectiveConfig: item.effectiveConfig, allowsCellular: item.allowsCellular
            )
        }
        pendingPlayItem = queued
        pendingPlayRequestedAt = .now
        downloads.download(item: queued, manual: true, allowCellularOverride: allowCellularOverride)
    }

    private func loadAndStart(item: PlayableItem, fileURL: URL, startAt: Double?, autoplay: Bool, pausedSince: Date? = nil) async {
        loadGeneration += 1
        let generation = loadGeneration
        flushProgressToSync(isFinished: false)

        let stored = try? await store.read { db -> (
            localPos: LocalPlaybackPosition?,
            state: MediaState?,
            localMedia: LocalMedia?,
            mirror: EpisodeMirror?,
            podcast: Podcast?,
            settings: AppSettings,
            book: Audiobook?,
            episode: Episode?
        ) in
            let episode = item.mediaKind == .episode && (item.summary.isEmpty || (item.podcastId ?? "").isEmpty)
                ? try Episode.fetchOne(db, key: item.id)
                : nil
            let podcastId = (item.podcastId?.isEmpty == false ? item.podcastId : nil) ?? episode?.podcastId
            let podcast = try podcastId.flatMap { try Podcast.fetchOne(db, key: $0) }
            return (
                localPos: try LocalPlaybackPosition.fetchOne(db, key: item.id),
                state: try MediaState.fetchOne(db, key: item.id),
                localMedia: try LocalMedia.fetchOne(db, key: item.id),
                mirror: item.mediaKind == .episode ? try EpisodeMirror.fetchOne(db, key: item.id) : nil,
                podcast: podcast,
                settings: (try? AppSettings.current.fetch(db)) ?? AppSettings(),
                book: item.mediaKind == .audiobook && (item.chapters.isEmpty || item.summary.isEmpty)
                    ? try Audiobook.fetchOne(db, key: item.id) : nil,
                episode: episode
            )
        }
        guard generation == loadGeneration else { return }
        let localMedia = stored?.localMedia
        let startPosition: Double
        if let startAt {
            startPosition = startAt
        } else if stored?.state?.isFinished == true {
            startPosition = 0
        } else if let lp = stored?.localPos, let state = stored?.state {
            // Prefer whichever cursor was written more recently so rewinds aren't overwritten by older positions.
            startPosition = lp.updatedAt >= state.updatedAt ? lp.positionSeconds : state.positionSeconds
        } else {
            startPosition = stored?.localPos?.positionSeconds ?? stored?.state?.positionSeconds ?? item.initialPositionSeconds
        }
        let resolvedLufs = item.integratedLufs ?? localMedia?.measuredLufs ?? stored?.mirror?.integratedLufs
        let mirrorDuration = stored?.mirror?.durationSeconds ?? 0
        let resolvedDuration = localMedia?.trueDurationSeconds ?? (mirrorDuration > 0 ? mirrorDuration : item.durationSeconds)
        let catalogChapters = stored?.book?.chapters ?? item.chapters
        let resolvedChapters = catalogChapters.isEmpty ? (localMedia?.localChapters ?? []) : catalogChapters
        let resolvedSummary = if !item.summary.isEmpty {
            item.summary
        } else {
            stored?.book?.description ?? stored?.episode?.summary ?? ""
        }
        let resolvedSkips: [SkipSegment]
        if item.mediaKind == .episode, let settings = stored?.settings {
            resolvedSkips = HostDownloadDecision.effectiveAdSkips(
                mirror: stored?.mirror,
                local: localMedia,
                settings: settings,
                podcast: stored?.podcast
            )
        } else {
            resolvedSkips = item.skipSegments
        }
        let resolvedTranscriptKey = item.transcriptKey
            ?? (stored?.mirror?.hasTranscript == true ? HostDownloadDecision.mirrorTranscriptKey(episodeId: item.id) : nil)
        let resolvedArtwork: (primary: URL?, fallback: URL?) = if item.mediaKind == .episode {
            ArtworkKeys.episodeArtworkURLs(
                episodeArtworkUrl: item.artworkURL?.absoluteString,
                podcastArtworkUrl: item.fallbackArtworkURL?.absoluteString ?? stored?.podcast?.artworkUrl
            )
        } else {
            (item.artworkURL, item.fallbackArtworkURL)
        }
        let hydrated = PlayableItem(
            id: item.id, mediaKind: item.mediaKind, title: item.title, subtitle: item.subtitle,
            author: item.author, podcastId: item.podcastId, durationSeconds: resolvedDuration,
            sampleRateHz: item.sampleRateHz, integratedLufs: resolvedLufs, chapters: resolvedChapters,
            skipSegments: resolvedSkips, mediaKey: item.mediaKey, remoteAudioURL: item.remoteAudioURL,
            coverKey: item.coverKey, artworkURL: resolvedArtwork.primary, fallbackArtworkURL: resolvedArtwork.fallback,
            pdfKey: item.pdfKey,
            transcriptKey: resolvedTranscriptKey,
            summary: resolvedSummary, audioSizeBytes: item.audioSizeBytes, initialPositionSeconds: startPosition,
            effectiveConfig: item.effectiveConfig, allowsCellular: item.allowsCellular
        )

        let diskArtworkKeys = hydrated.artworkKeys
        let diskArtworkTask = Task.detached(priority: .userInitiated) {
            Self.loadCachedArtwork(for: diskArtworkKeys)
        }

        do {
            try await engine.load(
                fileURL: fileURL,
                startSeconds: startPosition,
                durationSeconds: resolvedDuration,
                integratedLufs: resolvedLufs,
                config: hydrated.effectiveConfig,
                skipSegments: resolvedSkips
            )
            guard generation == loadGeneration else {
                diskArtworkTask.cancel()
                return
            }
            let cachedArtwork = await diskArtworkTask.value
            guard generation == loadGeneration else { return }
            if let cachedArtwork {
                artworkImageCache = (hydrated.id, cachedArtwork.key, cachedArtwork.image)
            } else if artworkImageCache?.id != hydrated.id {
                artworkImageCache = nil
            }
            // Reset only now: `engine.load` halts the outgoing item, and that stop flushes its savings again.
            lastSyncedSmartSpeedSaved = 0
            currentItem = hydrated
            observePodcastAdSkipping(podcastId: hydrated.mediaKind == .episode ? (hydrated.podcastId ?? stored?.podcast?.id) : nil)
            lastChapterIndexForSleep = activeChapterIndex
            lastNowPlayingChapterIndex = activeChapterIndex
            activeChapterTitle = activeChapter?.title
            pausedAt = autoplay ? nil : pausedSince
            if autoplay {
                if stored?.state?.isArchived == true {
                    store.updateMediaState(id: item.id, kind: item.mediaKind) { $0.isArchived = false }
                }
                engine.play()
            }
            updateNowPlayingInfo()
            loadNowPlayingArtwork(for: hydrated)
        } catch {
            diskArtworkTask.cancel()
            guard generation == loadGeneration else { return }
            Self.log.error("Failed to load audio \(item.id): \(String(describing: error))")
            snapshot.errorMessage = error.localizedDescription
        }
    }

    private func wireCallbacks() {
        engine.onSnapshotChange = { [weak self] snap in
            guard let self else { return }
            // Every stop lands here, including ones the engine makes itself (AirPods out, headphones unplugged,
            // a call), so Smart Resume and the saved position cover them too. The flush runs before the
            // snapshot is replaced because `stop()` publishes a zeroed one.
            if self.isPlaying && !snap.isPlaying {
                self.pausedAt = .now
                self.flushProgressToSync(isFinished: false)
            }
            self.snapshot = snap
            if self.isPlaying != snap.isPlaying {
                self.isPlaying = snap.isPlaying
                if snap.isPlaying {
                    self.pausedAt = nil
                    self.endedItemId = nil
                }
                self.updateNowPlayingInfo()
            }
            self.handleTick(snap)
        }
        engine.onDidFinishItem = { [weak self] in
            self?.handleItemFinished()
        }
        engine.onSkippedSegment = { [weak self] segment in
            guard let self else { return }
            let saved = max(0, segment.endSeconds - segment.startSeconds)
            self.store.updateSettings { $0.stats.skipSavedSeconds += saved }
        }
        downloads.onDownloadFinished = { [weak self] mediaId in
            guard let self, let pending = self.pendingPlayItem, pending.id == mediaId else { return }
            let requestedAt = self.pendingPlayRequestedAt ?? .distantPast
            self.pendingPlayItem = nil
            self.pendingPlayRequestedAt = nil
            // Only auto-start playback if the app is foreground and the user asked within the last 5 minutes.
            guard UIApplication.shared.applicationState == .active,
                  Date.now.timeIntervalSince(requestedAt) <= 300 else { return }
            let fileURL = LocalMedia.fileURL(mediaId: pending.id, mediaKind: pending.mediaKind)
            Task { await self.loadAndStart(item: pending, fileURL: fileURL, startAt: pending.initialPositionSeconds, autoplay: true) }
        }
        downloads.onDownloadFailed = { [weak self] mediaId, message in
            guard let self, self.pendingPlayItem?.id == mediaId else { return }
            self.pendingPlayItem = nil
            self.pendingPlayRequestedAt = nil
            self.snapshot.errorMessage = "Download failed: \(message)"
        }
    }

    private func handleTick(_ snap: AudioPlaybackSnapshot) {
        guard let item = currentItem else { return }
        let now = Date.now

        // High-frequency local-only position persistence every 5s (zero sync churn, minimal DB observer churn).
        if snap.isPlaying && item.id != endedItemId && now.timeIntervalSince(lastLocalPositionWrite) >= 5.0 {
            lastLocalPositionWrite = now
            store.saveLocalPosition(mediaId: item.id, positionSeconds: snap.currentTimeSeconds)
        }

        // Low-frequency synced position write every 60s.
        if snap.isPlaying && now.timeIntervalSince(lastSyncedPositionWrite) >= 60.0 {
            flushProgressToSync(isFinished: false)
        }

        // Sleep timer: End of Chapter detection & chapter-change Now Playing refresh (avoid 10 Hz NPIC spam).
        let currentIdx = activeChapterIndex
        if sleepTimer == .endOfChapter, let currentIdx {
            if let prev = lastChapterIndexForSleep, currentIdx > prev {
                pause()
                sleepTimer = .off
            }
            lastChapterIndexForSleep = currentIdx
        }
        if currentIdx != lastNowPlayingChapterIndex {
            lastNowPlayingChapterIndex = currentIdx
            activeChapterTitle = activeChapter?.title
            updateNowPlayingInfo()
        }
    }

    private func handleItemFinished() {
        guard let finished = currentItem else { return }
        flushProgressToSync(isFinished: true)
        endedItemId = finished.id

        // Remove from Queue if present.
        store.modify(Playlist.self, id: Playlist.queueID) { queue in
            queue.itemIds.removeAll { $0 == finished.id }
            queue.updatedAt = .now
        }

        endFinishedItem(finished.id, continues: sleepTimer != .endOfItem && continuousPlayback)
    }

    private var continuousPlayback: Bool {
        ((try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()).playback.continuousPlayback
    }

    /// A finished item never stays loaded: the next playable Queue item replaces it, or the player unloads so the
    /// mini player and Listen drop it.
    private func endFinishedItem(_ id: String, continues: Bool, wasArchived: Bool = false) {
        let finished = currentItem
        guard continues else {
            unload()
            if let finished { offerNextSteps(after: finished, wasArchived: wasArchived) }
            return
        }
        Task {
            let next = await nextInQueue(after: id)
            guard currentItem?.id == id else { return }
            guard let next else {
                unload()
                if let finished { offerNextSteps(after: finished, wasArchived: wasArchived) }
                return
            }
            // A downloaded next item replaces the finished one in place, keeping the audio session active so
            // background playback continues; one that has to download first would leave the finished item showing.
            if !FileManager.default.fileExists(atPath: LocalMedia.fileURL(mediaId: next.id, mediaKind: next.mediaKind).path) {
                unload()
            }
            play(item: next)
        }
    }

    private func nextInQueue(after finishedId: String) async -> PlayableItem? {
        let isOnline = downloads.isOnline
        return try? await store.read { db in
            guard let queue = try Playlist.queue.fetch(db) else { return nil }
            let podcasts = try Podcast.fetchAll(db)
            let episodes = try Episode.fetchAll(db)
            let audiobooks = try Audiobook.fetchAll(db)
            let states = Dictionary(try MediaState.fetchAll(db).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let locals = Dictionary(try LocalMedia.fetchAll(db).map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
            let settings = (try? AppSettings.current.fetch(db)) ?? AppSettings()
            let resolved = SmartPlaylistResolver.resolve(
                playlist: queue,
                podcasts: podcasts,
                episodes: episodes,
                audiobooks: audiobooks,
                states: states,
                localMedia: locals,
                settings: settings
            )
            return PlaybackAvailability.nextInQueue(resolved, after: finishedId, localMedia: locals, isOnline: isOnline)
        }
    }

    /// "When I'm done with something": offer the show's next episode and the reverse queue's top (Back to).
    private func offerNextSteps(after finished: PlayableItem, wasArchived: Bool) {
        let isOnline = downloads.isOnline
        Task {
            let picks = try? await store.read { db -> (next: String?, back: String?) in
                let states = try MediaState.fetchAll(db)
                let statesById = Dictionary(states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let locals = Dictionary(try LocalMedia.fetchAll(db).map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
                let stack = ListenHome.unfinished(states: states, localPositions: try LocalPlaybackPosition.fetchAll(db))
                let back = ListenHome.back(from: stack, after: finished.id, localMedia: locals, isOnline: isOnline)
                var next: Episode?
                if finished.mediaKind == .episode, let episode = try Episode.fetchOne(db, key: finished.id) {
                    let show = try Episode.forPodcast(episode.podcastId).fetch(db)
                    next = ListenHome.nextEpisode(after: episode, showEpisodes: show, states: statesById)
                        .flatMap { PlaybackAvailability.canStart(locals[$0.id], isOnline: isOnline) ? $0 : nil }
                }
                return (next?.id, back?.id)
            }
            guard let picks else { return }
            let next = if let id = picks.next { await buildPlayableItem(mediaId: id) } else { PlayableItem?.none }
            let back = if let id = picks.back { await buildPlayableItem(mediaId: id) } else { PlayableItem?.none }
            guard activeMediaId == nil, next != nil || back != nil else { return }
            finishedPrompt = FinishedPrompt(finished: finished, next: next, back: back, wasArchived: wasArchived)
        }
    }

    func buildPlayableItem(mediaId: String) async -> PlayableItem? {
        try? await store.read { db in
            let settings = (try? AppSettings.current.fetch(db)) ?? AppSettings()
            let state = try? MediaState.fetchOne(db, key: mediaId)
            let local = try? LocalMedia.fetchOne(db, key: mediaId)
            if let book = try? Audiobook.fetchOne(db, key: mediaId) {
                return .make(audiobook: book, state: state, local: local, settings: settings)
            }
            if let ep = try? Episode.fetchOne(db, key: mediaId) {
                let podcast = try? Podcast.fetchOne(db, key: ep.podcastId)
                let mirror = try? EpisodeMirror.fetchOne(db, key: ep.id)
                return .make(episode: ep, podcast: podcast, state: state, local: local, mirror: mirror, settings: settings)
            }
            return nil
        }
    }

    private func flushProgressToSync(isFinished: Bool) {
        guard let item = currentItem, isFinished || item.id != endedItemId else { return }
        lastSyncedPositionWrite = .now
        let pos = isFinished ? 0 : snapshot.currentTimeSeconds
        let savedDelta = max(0, snapshot.smartSpeedSavedSeconds - lastSyncedSmartSpeedSaved)
        lastSyncedSmartSpeedSaved = snapshot.smartSpeedSavedSeconds

        store.saveLocalPosition(mediaId: item.id, positionSeconds: pos)
        store.updateMediaState(id: item.id, kind: item.mediaKind) { state in
            state.positionSeconds = pos
            state.lastHeardAt = .now
            state.isArchived = false
            if isFinished {
                state.isFinished = true
                state.finishedAt = .now
            } else if pos > 5 {
                state.isFinished = false
            }
        }
        if savedDelta > 0.1 {
            store.updateSettings { $0.stats.smartSpeedSavedSeconds += savedDelta }
        }
    }

    private func armUndoSeek(from seconds: Double) {
        undoClearTask?.cancel()
        undoSeekTargetSeconds = seconds
        undoSeekLabel = "Undo seek to \(Formatters.clock(seconds))"
        undoClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            if !Task.isCancelled { self?.clearUndoSeek() }
        }
    }

    private func clearUndoSeek() {
        undoClearTask?.cancel()
        undoClearTask = nil
        undoSeekTargetSeconds = nil
        undoSeekLabel = nil
    }

    private func observeRemoteSkipIntervals() {
        struct ObservedSettings: Equatable {
            let skipBack: Int
            let skipForward: Int
            let adSkipping: Bool
        }
        settingsObservation = ValueObservation.trackingConstantRegion(AppSettings.current.fetch)
            .map { ObservedSettings(skipBack: $0.playback.skipBackSeconds, skipForward: $0.playback.skipForwardSeconds, adSkipping: $0.host.adSkippingEnabled) }
            .removeDuplicates()
            .start(
                in: store.database.pool,
                scheduling: .immediate,
                onError: { Self.log.error("Settings observation failed: \(String(describing: $0))") },
                onChange: { [weak self] values in
                    guard let self else { return }
                    self.skipBackSeconds = values.skipBack
                    self.skipForwardSeconds = values.skipForward
                    let cc = MPRemoteCommandCenter.shared()
                    cc.skipBackwardCommand.preferredIntervals = [NSNumber(value: values.skipBack)]
                    cc.skipForwardCommand.preferredIntervals = [NSNumber(value: values.skipForward)]
                    self.refreshActiveSkipSegments()
                }
            )
    }

    private func observePodcastAdSkipping(podcastId: String?) {
        podcastSkipObservation?.cancel()
        podcastSkipObservation = nil
        guard let podcastId, !podcastId.isEmpty else { return }
        podcastSkipObservation = ValueObservation.trackingConstantRegion { db in
            try Podcast.fetchOne(db, key: podcastId)?.overrides.adSkipping
        }
        .removeDuplicates()
        .start(
            in: store.database.pool,
            scheduling: .immediate,
            onError: { Self.log.error("Podcast skip observation failed: \(String(describing: $0))") },
            onChange: { [weak self] _ in
                self?.refreshActiveSkipSegments()
            }
        )
    }

    private func refreshActiveSkipSegments() {
        guard let existing = currentItem, existing.mediaKind == .episode else { return }
        Task {
            let resolved = try? await store.read { db -> [SkipSegment] in
                let mirror = try EpisodeMirror.fetchOne(db, key: existing.id)
                let local = try LocalMedia.fetchOne(db, key: existing.id)
                let settings = try AppSettings.current.fetch(db)
                let podcastId: String? = if let id = existing.podcastId, !id.isEmpty {
                    id
                } else {
                    try Episode.fetchOne(db, key: existing.id)?.podcastId
                }
                let podcast = try podcastId.flatMap { try Podcast.fetchOne(db, key: $0) }
                return HostDownloadDecision.effectiveAdSkips(mirror: mirror, local: local, settings: settings, podcast: podcast)
            }
            guard let resolved, let current = currentItem, current.id == existing.id, current.skipSegments != resolved else { return }
            currentItem = PlayableItem(
                id: current.id, mediaKind: current.mediaKind, title: current.title, subtitle: current.subtitle,
                author: current.author, podcastId: current.podcastId, durationSeconds: current.durationSeconds,
                sampleRateHz: current.sampleRateHz, integratedLufs: current.integratedLufs, chapters: current.chapters,
                skipSegments: resolved, mediaKey: current.mediaKey, remoteAudioURL: current.remoteAudioURL,
                coverKey: current.coverKey, artworkURL: current.artworkURL, fallbackArtworkURL: current.fallbackArtworkURL, pdfKey: current.pdfKey,
                transcriptKey: current.transcriptKey, summary: current.summary, audioSizeBytes: current.audioSizeBytes,
                initialPositionSeconds: snapshot.currentTimeSeconds, effectiveConfig: current.effectiveConfig,
                allowsCellular: current.allowsCellular
            )
            engine.updateSkipSegments(resolved)
        }
    }

    nonisolated private static func installRemoteCommands(session: PlayerSession) {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.resumePlayback() }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.pause() }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.togglePlayPause() }
            return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.skipBackward() }
            return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.skipForward() }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak session] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = event.positionTime
            Task { @MainActor in
                guard let session, let item = session.currentItem else { return }
                let settings = (try? session.store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
                if item.isLongFormAudiobook && settings.playback.lockScreenChapterScrubbing,
                   let chapter = session.activeChapter {
                    session.seek(to: chapter.startSeconds + target, recordUndo: true)
                } else {
                    session.seek(to: target, recordUndo: true)
                }
            }
            return .success
        }
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.remoteNextTrack() }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak session] _ in
            Task { @MainActor in session?.remotePreviousTrack() }
            return .success
        }
    }

    private func loadNowPlayingArtwork(for item: PlayableItem) {
        let keys = item.artworkKeys
        guard let primaryKey = keys.first else {
            artworkTask?.cancel()
            artworkTask = nil
            if artworkImageCache?.id == item.id { artworkImageCache = nil }
            return
        }
        if let cached = artworkImageCache, cached.id == item.id, cached.key == primaryKey {
            return
        }
        artworkTask?.cancel()
        let existingKey = artworkImageCache?.id == item.id ? artworkImageCache?.key : nil
        artworkTask = Task { [weak self] in
            var activeKey = existingKey
            if activeKey != primaryKey {
                let diskHit = await Task.detached(priority: .userInitiated) {
                    Self.loadCachedArtwork(for: keys)
                }.value
                guard let self, !Task.isCancelled, self.currentItem?.id == item.id else { return }
                if let diskHit, diskHit.key != activeKey {
                    self.artworkImageCache = (item.id, diskHit.key, diskHit.image)
                    self.updateNowPlayingInfo()
                    activeKey = diskHit.key
                }
            }

            guard let self, !Task.isCancelled, self.currentItem?.id == item.id else { return }
            let resolution = ArtworkKeys.resolve(keys: keys, isOnline: self.downloads.isOnline) { key in
                key == activeKey
            }
            for key in resolution.networkKeys {
                guard !Task.isCancelled, self.currentItem?.id == item.id else { return }
                guard let url = await self.downloads.fetchCoverIfNeeded(key: key) else { continue }
                let image = await Task.detached(priority: .userInitiated) {
                    UIImage(contentsOfFile: url.path)
                }.value
                guard !Task.isCancelled, self.currentItem?.id == item.id else { return }
                if let image {
                    self.artworkImageCache = (item.id, key, image)
                    self.updateNowPlayingInfo()
                    return
                }
            }
        }
    }

    nonisolated private static func loadCachedArtwork(for keys: [String]) -> (key: String, image: UIImage)? {
        for key in keys {
            guard !Task.isCancelled else { return nil }
            if let url = DownloadCenter.cachedCoverURLNonisolated(for: key),
               let image = UIImage(contentsOfFile: url.path) {
                return (key, image)
            }
        }
        return nil
    }

    private func updateNowPlayingInfo() {
        guard let item = currentItem else { return }
        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: activeChapter?.title ?? item.title,
            MPMediaItemPropertyAlbumTitle: item.title,
            MPMediaItemPropertyArtist: item.author.isEmpty ? item.subtitle : item.author,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.isPlaying ? snapshot.effectiveRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: item.effectiveConfig.speed,
        ]
        if item.isLongFormAudiobook && settings.playback.lockScreenChapterScrubbing, let chapter = activeChapter {
            info[MPMediaItemPropertyPlaybackDuration] = max(1, chapter.endSeconds - chapter.startSeconds)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, snapshot.currentTimeSeconds - chapter.startSeconds)
        } else {
            info[MPMediaItemPropertyPlaybackDuration] = max(1, snapshot.durationSeconds)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = snapshot.currentTimeSeconds
        }
        if let cached = artworkImageCache, cached.id == item.id {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(cached.image)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}

struct FinishedPrompt: Equatable {
    let finished: PlayableItem
    let next: PlayableItem?
    let back: PlayableItem?
    var wasArchived: Bool = false
}
