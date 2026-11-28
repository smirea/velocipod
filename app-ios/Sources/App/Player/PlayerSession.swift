import AVFoundation
import Foundation
import MediaPlayer
import Observation
import os
import UIKit

enum SleepTimerOption: Equatable, Hashable, Sendable {
    case off
    case minutes(Int)
    case endOfChapter
    case endOfItem

    var label: String {
        switch self {
        case .off: "Off"
        case .minutes(let m): "\(m) min"
        case .endOfChapter: "End of Chapter"
        case .endOfItem: "End of Episode / Book"
        }
    }
}

@MainActor @Observable
final class PlayerSession {
    nonisolated static let log = Logger(subsystem: "com.stefan.velocipod", category: "player")

    let store: LocalStore
    let engine: any AudioPlaybackEngineProtocol
    let downloads: any DownloadCenterProtocol

    private(set) var currentItem: PlayableItem?
    private(set) var snapshot = AudioPlaybackSnapshot()
    private(set) var pendingPlayItem: PlayableItem?
    var pendingCellularPrompt: PlayableItem?
    var isNowPlayingPresented = false

    /// Temporary Undo Large Seek target (visible for 12s after a seek >30s).
    private(set) var undoSeekTargetSeconds: Double?
    private(set) var undoSeekLabel: String?
    @ObservationIgnored private var undoClearTask: Task<Void, Never>?

    /// Sleep timer state.
    private(set) var sleepTimer: SleepTimerOption = .off
    private(set) var sleepTimerRemainingSeconds: Double?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?

    /// Smart Resume tracking.
    @ObservationIgnored private var pausedAt: Date?
    @ObservationIgnored private var lastLocalPositionWrite = Date.distantPast
    @ObservationIgnored private var lastSyncedPositionWrite = Date.distantPast
    @ObservationIgnored private var lastSyncedSmartSpeedSaved: Double = 0
    @ObservationIgnored private var lastChapterIndexForSleep: Int?
    @ObservationIgnored private var artworkImageCache: (id: String, image: UIImage)?

    init(
        store: LocalStore,
        engine: any AudioPlaybackEngineProtocol,
        downloads: any DownloadCenterProtocol
    ) {
        self.store = store
        self.engine = engine
        self.downloads = downloads

        configureAudioSession()
        configureRemoteCommands()
        wireCallbacks()
    }

    var activeMediaId: String? { currentItem?.id ?? pendingPlayItem?.id }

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
            Task { await loadAndStart(item: item, fileURL: fileURL, startAt: overrideSeconds) }
            return
        }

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
        guard snapshot.isPlaying else { return }
        engine.pause()
        pausedAt = .now
        flushProgressToSync(isFinished: false)
        updateNowPlayingInfo()
    }

    func resumePlayback() {
        guard currentItem != nil else { return }
        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        if let pausedAt, Date.now.timeIntervalSince(pausedAt) > 10, settings.playback.smartResumeSeconds > 0 {
            let rewound = max(0, snapshot.currentTimeSeconds - settings.playback.smartResumeSeconds)
            engine.seek(to: rewound, bypassSkipAtStart: false)
        }
        pausedAt = nil
        try? AVAudioSession.sharedInstance().setActive(true)
        engine.play()
        updateNowPlayingInfo()
    }

    func stop() {
        flushProgressToSync(isFinished: false)
        engine.stop()
        currentItem = nil
        pendingPlayItem = nil
        cancelSleepTimer()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func seek(to seconds: Double, recordUndo: Bool = true, bypassSkipAtStart: Bool = true) {
        guard let item = currentItem else { return }
        let clamped = max(0, min(item.durationSeconds, seconds))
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

    func applyLiveConfig(_ config: EffectivePlaybackConfig, persistScope: ConfigPersistScope = .item) {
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
            pdfKey: existing.pdfKey,
            summary: existing.summary,
            audioSizeBytes: existing.audioSizeBytes,
            initialPositionSeconds: snapshot.currentTimeSeconds,
            effectiveConfig: config,
            allowsCellular: existing.allowsCellular
        )
        currentItem = item
        engine.updateConfig(config)
        updateNowPlayingInfo()

        switch persistScope {
        case .item:
            if let podcastId = item.podcastId {
                store.edit(Podcast.self, id: podcastId) {
                    $0.overrides.speed = config.speed
                    $0.overrides.smartSpeed = config.smartSpeed
                    $0.overrides.voiceBoost = config.voiceBoost
                }
            } else {
                store.updateMediaState(id: item.id, kind: item.mediaKind) {
                    $0.overrides.speed = config.speed
                    $0.overrides.smartSpeed = config.smartSpeed
                    $0.overrides.voiceBoost = config.voiceBoost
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
        let bookmark = Bookmark(
            mediaKind: item.mediaKind,
            mediaId: item.id,
            positionSeconds: snapshot.currentTimeSeconds,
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
                coverKey: item.coverKey, artworkURL: item.artworkURL, pdfKey: item.pdfKey,
                summary: item.summary, audioSizeBytes: item.audioSizeBytes, initialPositionSeconds: startAt,
                effectiveConfig: item.effectiveConfig, allowsCellular: item.allowsCellular
            )
        }
        pendingPlayItem = queued
        downloads.download(item: queued, manual: true, allowCellularOverride: allowCellularOverride)
    }

    private func loadAndStart(item: PlayableItem, fileURL: URL, startAt: Double?) async {
        flushProgressToSync(isFinished: false)
        lastSyncedSmartSpeedSaved = 0

        let localPos = try? await store.read { db in
            try LocalPlaybackPosition.fetchOne(db, key: item.id)?.positionSeconds
        }
        let localMedia = try? await store.read { db in
            try LocalMedia.fetchOne(db, key: item.id)
        }
        let startPosition = startAt ?? max(localPos ?? 0, item.initialPositionSeconds)
        let resolvedLufs = item.integratedLufs ?? localMedia?.measuredLufs
        let resolvedDuration = localMedia?.trueDurationSeconds ?? item.durationSeconds
        let resolvedChapters = item.chapters.isEmpty ? (localMedia?.localChapters ?? []) : item.chapters
        let effectiveSkipSegments = SkipSegmentResolver.effectiveSegments(
            explicit: item.skipSegments,
            introSkipSeconds: item.effectiveConfig.introSkipSeconds,
            outroSkipSeconds: item.effectiveConfig.outroSkipSeconds,
            durationSeconds: resolvedDuration
        )

        let hydrated = PlayableItem(
            id: item.id, mediaKind: item.mediaKind, title: item.title, subtitle: item.subtitle,
            author: item.author, podcastId: item.podcastId, durationSeconds: resolvedDuration,
            sampleRateHz: item.sampleRateHz, integratedLufs: resolvedLufs, chapters: resolvedChapters,
            skipSegments: effectiveSkipSegments, mediaKey: item.mediaKey, remoteAudioURL: item.remoteAudioURL,
            coverKey: item.coverKey, artworkURL: item.artworkURL, pdfKey: item.pdfKey,
            summary: item.summary, audioSizeBytes: item.audioSizeBytes, initialPositionSeconds: startPosition,
            effectiveConfig: item.effectiveConfig, allowsCellular: item.allowsCellular
        )

        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try await engine.load(
                fileURL: fileURL,
                startSeconds: startPosition,
                durationSeconds: resolvedDuration,
                integratedLufs: resolvedLufs,
                config: hydrated.effectiveConfig,
                skipSegments: effectiveSkipSegments
            )
            currentItem = hydrated
            lastChapterIndexForSleep = activeChapterIndex
            pausedAt = nil
            engine.play()
            loadNowPlayingArtwork(for: hydrated)
            updateNowPlayingInfo()
        } catch {
            Self.log.error("Failed to load audio \(item.id): \(String(describing: error))")
            snapshot.errorMessage = error.localizedDescription
        }
    }

    private func wireCallbacks() {
        engine.onSnapshotChange = { [weak self] snap in
            guard let self else { return }
            self.snapshot = snap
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
            self.pendingPlayItem = nil
            let fileURL = LocalMedia.fileURL(mediaId: pending.id, mediaKind: pending.mediaKind)
            Task { await self.loadAndStart(item: pending, fileURL: fileURL, startAt: pending.initialPositionSeconds) }
        }
    }

    private func handleTick(_ snap: AudioPlaybackSnapshot) {
        guard let item = currentItem else { return }
        let now = Date.now

        // High-frequency local-only position persistence every 2s (zero sync churn).
        if snap.isPlaying && now.timeIntervalSince(lastLocalPositionWrite) >= 2.0 {
            lastLocalPositionWrite = now
            store.saveLocalPosition(mediaId: item.id, positionSeconds: snap.currentTimeSeconds)
        }

        // Low-frequency synced position write every 60s.
        if snap.isPlaying && now.timeIntervalSince(lastSyncedPositionWrite) >= 60.0 {
            flushProgressToSync(isFinished: false)
        }

        // Sleep timer: End of Chapter detection.
        if sleepTimer == .endOfChapter, let currentIdx = activeChapterIndex {
            if let prev = lastChapterIndexForSleep, currentIdx > prev {
                pause()
                sleepTimer = .off
            }
            lastChapterIndexForSleep = currentIdx
        }

        updateNowPlayingInfo()
    }

    private func handleItemFinished() {
        guard let finished = currentItem else { return }
        flushProgressToSync(isFinished: true)

        // Remove from Queue if present.
        store.modify(Playlist.self, id: Playlist.queueID) { queue in
            queue.itemIds.removeAll { $0 == finished.id }
            queue.updatedAt = .now
        }

        if sleepTimer == .endOfItem {
            sleepTimer = .off
            engine.pause()
            return
        }

        let settings = (try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
        if settings.playback.continuousPlayback {
            Task { await advanceQueue(after: finished.id) }
        }
    }

    private func advanceQueue(after finishedId: String) async {
        guard let queue = try? await store.read({ try Playlist.queue.fetch($0) }),
              let nextId = queue.itemIds.first(where: { $0 != finishedId }) else { return }
        if let nextItem = await buildPlayableItem(mediaId: nextId) {
            play(item: nextItem)
        }
    }

    func buildPlayableItem(mediaId: String) async -> PlayableItem? {
        try? await store.read { db in
            let settings = (try? AppSettings.current.fetch(db)) ?? AppSettings()
            let state = try? MediaState.fetchOne(db, key: mediaId)
            if let book = try? Audiobook.fetchOne(db, key: mediaId) {
                return PlayableItem(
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
                    summary: book.description,
                    audioSizeBytes: book.audioSizeBytes,
                    initialPositionSeconds: state?.positionSeconds ?? 0,
                    effectiveConfig: settings.effectiveConfig(for: book, state: state),
                    allowsCellular: settings.allowsCellular(override: state?.overrides.cellularOverride ?? .inherit)
                )
            }
            if let ep = try? Episode.fetchOne(db, key: mediaId) {
                let podcast = try? Podcast.fetchOne(db, key: ep.podcastId)
                return PlayableItem(
                    id: ep.id,
                    mediaKind: .episode,
                    title: ep.title,
                    subtitle: podcast?.title ?? "Podcast",
                    author: podcast?.author ?? "",
                    podcastId: ep.podcastId,
                    durationSeconds: ep.durationSeconds,
                    sampleRateHz: 44100,
                    integratedLufs: nil,
                    chapters: [],
                    skipSegments: [],
                    mediaKey: nil,
                    remoteAudioURL: URL(string: ep.audioUrl),
                    coverKey: nil,
                    artworkURL: (ep.artworkUrl ?? podcast?.artworkUrl).flatMap(URL.init(string:)),
                    pdfKey: nil,
                    summary: ep.summary,
                    audioSizeBytes: ep.audioSizeBytes,
                    initialPositionSeconds: state?.positionSeconds ?? 0,
                    effectiveConfig: settings.effectiveConfig(for: podcast, state: state),
                    allowsCellular: settings.allowsCellular(podcast: podcast, state: state)
                )
            }
            return nil
        }
    }

    private func flushProgressToSync(isFinished: Bool) {
        guard let item = currentItem else { return }
        lastSyncedPositionWrite = .now
        let pos = isFinished ? 0 : snapshot.currentTimeSeconds
        let savedDelta = max(0, snapshot.smartSpeedSavedSeconds - lastSyncedSmartSpeedSaved)
        lastSyncedSmartSpeedSaved = snapshot.smartSpeedSavedSeconds

        store.saveLocalPosition(mediaId: item.id, positionSeconds: pos)
        store.updateMediaState(id: item.id, kind: item.mediaKind) { state in
            state.positionSeconds = pos
            state.lastHeardAt = .now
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

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.allowAirPlay, .allowBluetoothA2DP])
    }

    private func configureRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resumePlayback() }
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [15]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipBackward() }
            return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [30]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipForward() }
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = event.positionTime
            Task { @MainActor in
                guard let self, let item = self.currentItem else { return }
                let settings = (try? self.store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()
                if item.isLongFormAudiobook && settings.playback.lockScreenChapterScrubbing,
                   let chapter = self.activeChapter {
                    self.seek(to: chapter.startSeconds + target, recordUndo: true)
                } else {
                    self.seek(to: target, recordUndo: true)
                }
            }
            return .success
        }
        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextChapter() }
            return .success
        }
        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousChapter() }
            return .success
        }
    }

    private func loadNowPlayingArtwork(for item: PlayableItem) {
        if artworkImageCache?.id == item.id { return }
        Task {
            if let coverKey = item.coverKey, let url = await downloads.fetchCoverIfNeeded(key: coverKey),
               let image = UIImage(contentsOfFile: url.path) {
                artworkImageCache = (item.id, image)
                updateNowPlayingInfo()
            } else if let artURL = item.artworkURL, let (data, _) = try? await URLSession.shared.data(from: artURL),
                      let image = UIImage(data: data) {
                artworkImageCache = (item.id, image)
                updateNowPlayingInfo()
            }
        }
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
            let image = cached.image
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
