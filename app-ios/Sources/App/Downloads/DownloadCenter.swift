import CryptoKit
import Foundation
import GRDB
import ImageIO
import Network
import Observation
import os
import Synchronization
import UniformTypeIdentifiers

/// Per-item observable progress slot so a download's progress ticks invalidate only its own row/badge,
/// never `RootView`, tabs, or sibling rows while scrolling.
@MainActor @Observable
final class DownloadProgressSlot {
    var fraction: Double?
    init(_ fraction: Double? = nil) { self.fraction = fraction }
}

/// Bounds concurrent cover downloads/downsamples so scrolling past 100+ uncached covers never saturates CPU or disk.
private actor CoverFetchGate {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int = 4) { self.limit = limit }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

/// Owns every device download: background `URLSession` transfers for episodes and books, the storage budget
/// (`StoragePlanner`), and the cover/PDF caches. Progress lives only in memory; SQLite sees one row write per
/// state change (queued → downloading → downloaded/failed), never per progress tick.
@MainActor @Observable
final class DownloadCenter: DownloadCenterProtocol {
    nonisolated static let log = Logger(subsystem: "com.stefan.velocipod", category: "downloads")
    nonisolated static let wifiSessionID = "com.stefan.velocipod.downloads"
    nonisolated static let cellularSessionID = "com.stefan.velocipod.downloads.cellular"
    nonisolated static let coverMaxPixels = 600

    /// Set by the app delegate's `handleEventsForBackgroundURLSession`; called once the session drains.
    static var backgroundCompletionHandlers: [String: () -> Void] = [:]

    /// Snapshot dictionary for protocol/diagnostics; never observed globally so progress ticks don't re-render tabs.
    @ObservationIgnored private(set) var activeProgress: [String: Double] = [:]
    /// Changes only when a download starts, finishes, cancels, or fails — never on progress ticks.
    private(set) var activeDownloadIds: Set<String> = []
    private(set) var onWiFi = true
    /// Any usable network path. Offline, only downloaded media can play, so lists gray out the rest.
    private(set) var isOnline = true
    private(set) var lastPlan: StoragePlan?
    private(set) var availableDiskBytes: Int64 = 0
    /// Wired to the player so the playing item is never evicted.
    @ObservationIgnored var activeMediaIdProvider: @MainActor () -> String? = { nil }
    @ObservationIgnored var onDownloadFinished: ((String) -> Void)?
    @ObservationIgnored var onDownloadFailed: ((String, String) -> Void)?

    @ObservationIgnored private let store: LocalStore
    @ObservationIgnored private let delegate = SessionDelegate()
    @ObservationIgnored private let coverGate = CoverFetchGate(limit: 4)
    @ObservationIgnored private var progressSlots: [String: DownloadProgressSlot] = [:]
    @ObservationIgnored private var wifiSession: URLSession?
    @ObservationIgnored private var cellularSession: URLSession?
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var coverTasks: [String: Task<URL?, Never>] = [:]
    @ObservationIgnored private var loudnessQueue: [(mediaId: String, kind: MediaKind)] = []
    @ObservationIgnored private var loudnessScanTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var maintenanceRunning = false
    @ObservationIgnored private var lastMaintenanceAt = Date.distantPast
    @ObservationIgnored private var deferredMaintenance: Task<Void, Never>?
    @ObservationIgnored private var started = false

    nonisolated static var coverDirectory: URL {
        URL.cachesDirectory.appending(path: "VelocipodCovers", directoryHint: .isDirectory)
    }

    nonisolated static var pdfDirectory: URL {
        URL.cachesDirectory.appending(path: "VelocipodPDFs", directoryHint: .isDirectory)
    }

    nonisolated static var transcriptDirectory: URL {
        URL.cachesDirectory.appending(path: "VelocipodTranscripts", directoryHint: .isDirectory)
    }

    nonisolated static var resumeDirectory: URL {
        URL.cachesDirectory.appending(path: "VelocipodResume", directoryHint: .isDirectory)
    }

    init(store: LocalStore) {
        self.store = store
        delegate.owner = self
    }

    func progressSlot(for mediaId: String) -> DownloadProgressSlot {
        if let existing = progressSlots[mediaId] { return existing }
        let slot = DownloadProgressSlot(activeProgress[mediaId])
        progressSlots[mediaId] = slot
        return slot
    }

    func isDownloading(_ mediaId: String) -> Bool {
        activeDownloadIds.contains(mediaId)
    }

    private func setProgress(_ fraction: Double?, for mediaId: String) {
        activeProgress[mediaId] = fraction
        if fraction != nil {
            if !activeDownloadIds.contains(mediaId) { activeDownloadIds.insert(mediaId) }
        } else {
            if activeDownloadIds.contains(mediaId) { activeDownloadIds.remove(mediaId) }
        }
        if let slot = progressSlots[mediaId], slot.fraction != fraction {
            slot.fraction = fraction
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        prepareDirectories()
        wifiSession = makeSession(id: Self.wifiSessionID, cellular: false)
        cellularSession = makeSession(id: Self.cellularSessionID, cellular: true)
        startPathMonitor()
        Task {
            await adoptLiveTasks()
            await reconcileWithDisk()
            await runStorageMaintenance()
            await maintainAfterSyncs()
        }
    }

    /// New catalog rows (episodes, imported books) and queue edits arrive through sync, not through this class.
    private func maintainAfterSyncs() async {
        for await syncedAt in Observations({ [store] in store.lastSyncedAt }) {
            guard syncedAt != nil, deferredMaintenance == nil else { continue }
            let wait = 30 - Date.now.timeIntervalSince(lastMaintenanceAt)
            deferredMaintenance = Task {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                deferredMaintenance = nil
                await runStorageMaintenance()
            }
        }
    }

    private func makeSession(id: String, cellular: Bool) -> URLSession {
        let config = URLSessionConfiguration.background(withIdentifier: id)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = cellular
        config.allowsExpensiveNetworkAccess = cellular
        config.allowsConstrainedNetworkAccess = cellular
        config.httpMaximumConnectionsPerHost = 3
        config.timeoutIntervalForResource = 7 * 24 * 3600
        return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    /// Debug builds launched with `-forceOffline` behave as if the device had no network, since a simulator
    /// shares the Mac's connection and can't enter airplane mode.
    #if DEBUG
    nonisolated static let forcesOffline = ProcessInfo.processInfo.arguments.contains("-forceOffline")
    #else
    nonisolated static let forcesOffline = false
    #endif

    func canPlay(_ local: LocalMedia?) -> Bool {
        PlaybackAvailability.canStart(local, isOnline: isOnline)
    }

    private func prepareDirectories() {
        let fm = FileManager.default
        for dir in [LocalMedia.mediaRootDirectory(), Self.coverDirectory, Self.pdfDirectory, Self.resumeDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var root = LocalMedia.mediaRootDirectory()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied && !Self.forcesOffline
            let wifi = online && !path.isExpensive
            Task { @MainActor in
                guard let self else { return }
                if self.isOnline != online { self.isOnline = online }
                guard self.onWiFi != wifi else { return }
                self.onWiFi = wifi
                if wifi { await self.runStorageMaintenance() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.stefan.velocipod.downloads.path"))
        pathMonitor = monitor
    }

    private func adoptLiveTasks() async {
        for session in [wifiSession, cellularSession].compactMap(\.self) {
            for task in await session.allTasks {
                guard let download = task as? URLSessionDownloadTask,
                      let ref = TaskRef(download.taskDescription) else { continue }
                if task.state == .running || task.state == .suspended {
                    tasks[ref.mediaId] = download
                    setProgress(download.progress.fractionCompleted, for: ref.mediaId)
                }
            }
        }
    }

    /// Rows and files drift when the app is killed mid-move or the OS purges a container; disk wins.
    private func reconcileWithDisk() async {
        let rows = (try? await store.read { try LocalMedia.fetchAll($0) }) ?? []
        let fm = FileManager.default
        var known: Set<String> = []
        for var row in rows {
            let url = row.fileURL()
            known.insert(url.standardizedFileURL.path)
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            switch row.state {
            case .downloaded:
                if let size {
                    if size != row.sizeBytes {
                        row.sizeBytes = size
                        store.saveLocalMedia(row)
                    }
                } else if row.isPinned || row.isManualDownload {
                    row.state = .queued
                    store.saveLocalMedia(row)
                } else {
                    store.deleteLocalMedia(mediaId: row.mediaId)
                }
            case .downloading where tasks[row.mediaId] == nil:
                if let size, size > 0, row.sizeBytes > 0, size >= row.sizeBytes {
                    row.state = .downloaded
                    row.sizeBytes = size
                    row.downloadedAt = row.downloadedAt ?? .now
                    store.saveLocalMedia(row)
                } else {
                    row.state = .queued
                    store.saveLocalMedia(row)
                }
            default:
                break
            }
        }
        for kind in MediaKind.allCases {
            let dir = LocalMedia.mediaRootDirectory().appending(path: kind.rawValue, directoryHint: .isDirectory)
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for file in files where !known.contains(file.standardizedFileURL.path) {
                let mediaId = file.deletingPathExtension().lastPathComponent
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                guard size > 0 else {
                    try? fm.removeItem(at: file)
                    continue
                }
                store.saveLocalMedia(LocalMedia(mediaId: mediaId, mediaKind: kind, sizeBytes: size, state: .downloaded, downloadedAt: .now))
            }
        }
        try? await store.write { _ in }.value
    }

    // MARK: - DownloadCenterProtocol

    func download(item: PlayableItem, manual: Bool, allowCellularOverride: Bool) {
        let source: StorageSource
        if item.mediaKind == .audiobook, let key = item.mediaKey {
            source = .r2(key: key)
        } else if let url = item.remoteAudioURL {
            source = .url(url.absoluteString)
        } else if let key = item.mediaKey {
            source = .r2(key: key)
        } else {
            Self.log.error("No download source for \(item.id, privacy: .public)")
            return
        }
        if manual, item.mediaKind == .episode {
            store.updateMediaState(id: item.id, kind: .episode) { $0.isManuallyAdded = true }
        }
        enqueue(
            mediaId: item.id, kind: item.mediaKind, source: source, expectedBytes: item.audioSizeBytes,
            allowsCellular: item.allowsCellular || allowCellularOverride, manual: manual, resetOverrides: manual
        )
    }

    func cancelDownload(mediaId: String) {
        tasks.removeValue(forKey: mediaId)?.cancel()
        setProgress(nil, for: mediaId)
        try? FileManager.default.removeItem(at: resumeDataURL(mediaId))
        store.write { db in
            guard var row = try LocalMedia.fetchOne(db, key: mediaId), row.state != .downloaded else { return }
            row.isPinned = false
            row.isManualDownload = false
            row.userRemoved = true
            row.state = .removed
            row.errorMessage = nil
            try row.save(db)
        }
    }

    func removeLocalFile(mediaId: String, kind: MediaKind) {
        removeLocalFile(mediaId: mediaId, kind: kind, userRemoved: true, evictedForSpaceBytes: nil)
    }

    private func removeLocalFile(
        mediaId: String,
        kind: MediaKind,
        userRemoved: Bool,
        evictedForSpaceBytes: Int64?
    ) {
        tasks.removeValue(forKey: mediaId)?.cancel()
        setProgress(nil, for: mediaId)
        let fm = FileManager.default
        let fileURL = LocalMedia.fileURL(mediaId: mediaId, mediaKind: kind)
        let actualSize = (try? fm.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        try? fm.removeItem(at: fileURL)
        try? fm.removeItem(at: resumeDataURL(mediaId))
        store.write { db in
            var row = try LocalMedia.fetchOne(db, key: mediaId) ?? LocalMedia(mediaId: mediaId, mediaKind: kind)
            row.state = .removed
            row.isPinned = false
            row.isManualDownload = false
            row.userRemoved = userRemoved
            if let evictedForSpaceBytes {
                row.evictedForSpaceBytes = max(evictedForSpaceBytes, max(actualSize, row.sizeBytes))
            }
            row.errorMessage = nil
            try row.save(db)
        }
    }

    func setPinned(_ pinned: Bool, mediaId: String, kind: MediaKind) {
        let write = store.write { db -> Bool in
            if var row = try LocalMedia.fetchOne(db, key: mediaId) {
                row.isPinned = pinned
                if pinned {
                    row.userRemoved = false
                    row.retryCount = 0
                    row.nextRetryAt = nil
                    if row.state == .removed || row.state == .failed { row.state = .queued }
                }
                try row.save(db)
                return pinned && row.state != .downloaded && row.state != .downloading
            }
            guard pinned else { return false }
            try LocalMedia(mediaId: mediaId, mediaKind: kind, state: .queued, isPinned: true).save(db)
            return true
        }
        Task {
            if (try? await write.value) == true { await runStorageMaintenance() }
        }
    }

    func runStorageMaintenance() async {
        guard started, !maintenanceRunning else { return }
        maintenanceRunning = true
        defer {
            maintenanceRunning = false
            lastMaintenanceAt = .now
        }

        let inFlightReceived = tasks.mapValues { max(Int64(0), $0.countOfBytesReceived) }
        let activeMediaId = activeMediaIdProvider()
        let currentOnWiFi = onWiFi
        let computed: (diskBytes: Int64, plan: StoragePlan, localMap: [String: LocalMedia])? = await Task.detached(priority: .utility) { [store] in
            let diskBytes = Self.availableDiskBytes()
            guard let snapshot = try? await store.read({ try Snapshot.fetch($0) }) else { return nil }
            let localMap = Dictionary(snapshot.local.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
            let input = StoragePlannerInput(
                settings: snapshot.settings.storage,
                podcastSettings: snapshot.settings.podcasts,
                audiobooks: snapshot.audiobooks,
                podcasts: snapshot.podcasts,
                episodes: snapshot.episodes,
                states: Dictionary(snapshot.states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
                localMedia: localMap,
                queueItemIds: snapshot.queue,
                activeMediaId: activeMediaId,
                availableDiskBytes: diskBytes,
                inFlightReceivedBytes: inFlightReceived,
                onWiFi: currentOnWiFi
            )
            return (diskBytes, StoragePlanner.plan(input), localMap)
        }.value

        guard let computed else {
            Self.log.error("Storage maintenance snapshot failed")
            return
        }
        availableDiskBytes = computed.diskBytes
        let plan = computed.plan
        lastPlan = plan
        for eviction in plan.toEvict {
            Self.log.info("Evicting \(eviction.mediaId, privacy: .public) (\(eviction.reason.rawValue, privacy: .public))")
            removeLocalFile(
                mediaId: eviction.mediaId,
                kind: eviction.mediaKind,
                userRemoved: false,
                evictedForSpaceBytes: eviction.reason == .overBudget ? eviction.sizeBytes : nil
            )
        }
        for candidate in plan.toDownload where tasks[candidate.mediaId] == nil {
            enqueue(
                mediaId: candidate.mediaId, kind: candidate.mediaKind, source: candidate.source,
                expectedBytes: candidate.sizeBytes, allowsCellular: candidate.allowsCellular,
                manual: computed.localMap[candidate.mediaId]?.isManualDownload ?? false,
                resetOverrides: false
            )
        }
    }

    // MARK: - Transfers

    private func enqueue(
        mediaId: String,
        kind: MediaKind,
        source: StorageSource,
        expectedBytes: Int64,
        allowsCellular: Bool,
        manual: Bool,
        resetOverrides: Bool
    ) {
        guard tasks[mediaId] == nil else { return }
        guard let session = allowsCellular ? cellularSession : wifiSession else {
            Self.log.error("DownloadCenter.start() was not called before download \(mediaId, privacy: .public)")
            return
        }
        let resumeURL = resumeDataURL(mediaId)
        let task: URLSessionDownloadTask
        if let resume = try? Data(contentsOf: resumeURL) {
            try? FileManager.default.removeItem(at: resumeURL)
            task = session.downloadTask(withResumeData: resume)
        } else {
            guard let request = Self.request(for: source) else {
                Self.log.error("Invalid download URL for \(mediaId, privacy: .public)")
                return
            }
            task = session.downloadTask(with: request)
        }
        task.taskDescription = TaskRef(mediaId: mediaId, kind: kind).description
        if expectedBytes > 0 { task.countOfBytesClientExpectsToReceive = expectedBytes }
        tasks[mediaId] = task
        setProgress(0, for: mediaId)
        store.write { db in
            var row = try LocalMedia.fetchOne(db, key: mediaId) ?? LocalMedia(mediaId: mediaId, mediaKind: kind)
            row.state = .downloading
            row.isManualDownload = row.isManualDownload || manual
            if resetOverrides {
                row.userRemoved = false
                row.evictedForSpaceBytes = nil
                row.retryCount = 0
                row.nextRetryAt = nil
            }
            row.errorMessage = nil
            if row.sizeBytes == 0 { row.sizeBytes = max(0, expectedBytes) }
            try row.save(db)
        }
        task.resume()
    }

    private static func request(for source: StorageSource) -> URLRequest? {
        switch source {
        case .r2(let key):
            var request = URLRequest(url: AppEnvironment.mediaURL(forKey: key))
            request.setValue("Bearer \(AppEnvironment.ownerToken)", forHTTPHeaderField: "Authorization")
            return request
        case .url(let string):
            guard let url = URL(string: string), let scheme = url.scheme, ["http", "https"].contains(scheme) else { return nil }
            return URLRequest(url: url)
        }
    }

    private func resumeDataURL(_ mediaId: String) -> URL {
        Self.resumeDirectory.appending(path: "\(mediaId.replacingOccurrences(of: "/", with: "_")).resume")
    }

    fileprivate func didProgress(_ ref: TaskRef, fraction: Double) {
        guard tasks[ref.mediaId] != nil else { return }
        let previous = activeProgress[ref.mediaId] ?? 0
        if fraction >= 1 || fraction - previous >= 0.015 { setProgress(fraction, for: ref.mediaId) }
    }

    fileprivate func didFinish(_ ref: TaskRef, sizeBytes: Int64) {
        tasks[ref.mediaId] = nil
        setProgress(nil, for: ref.mediaId)
        let write = store.write { db in
            var row = try LocalMedia.fetchOne(db, key: ref.mediaId) ?? LocalMedia(mediaId: ref.mediaId, mediaKind: ref.kind)
            row.state = .downloaded
            row.sizeBytes = sizeBytes
            row.downloadedAt = .now
            row.retryCount = 0
            row.nextRetryAt = nil
            row.userRemoved = false
            row.evictedForSpaceBytes = nil
            row.errorMessage = nil
            try row.save(db)
        }
        Task {
            _ = try? await write.value
            onDownloadFinished?(ref.mediaId)
            if ref.kind == .episode {
                enqueueLoudnessScan(mediaId: ref.mediaId, kind: ref.kind)
            } else if let key = try? await store.read({ db in try Audiobook.fetchOne(db, key: ref.mediaId)?.transcriptKey }) {
                // A downloaded book should show its transcript offline too.
                _ = try? await Self.transcript(key: key)
            }
        }
    }

    /// Serializes post-download full-file decodes so simultaneous podcast downloads never thrash CPU/disk.
    private func enqueueLoudnessScan(mediaId: String, kind: MediaKind) {
        guard !loudnessQueue.contains(where: { $0.mediaId == mediaId }) else { return }
        loudnessQueue.append((mediaId, kind))
        guard loudnessScanTask == nil else { return }
        loudnessScanTask = Task { [weak self] in
            while let self, !self.loudnessQueue.isEmpty {
                let next = self.loudnessQueue.removeFirst()
                let fileURL = LocalMedia.fileURL(mediaId: next.mediaId, mediaKind: next.kind)
                if let scan = try? await LoudnessScanner.scan(fileURL: fileURL) {
                    self.store.write { db in
                        guard var row = try LocalMedia.fetchOne(db, key: next.mediaId) else { return }
                        row.measuredLufs = scan.integratedLufs
                        if scan.durationSeconds > 0 { row.trueDurationSeconds = scan.durationSeconds }
                        if !scan.chapters.isEmpty { row.localChapters = scan.chapters }
                        try row.save(db)
                    }
                }
            }
            self?.loudnessScanTask = nil
        }
    }

    fileprivate func didFail(_ ref: TaskRef, message: String, resumeData: Data?, cancelled: Bool) {
        let wasTracked = tasks.removeValue(forKey: ref.mediaId) != nil
        setProgress(nil, for: ref.mediaId)
        if let resumeData { try? resumeData.write(to: resumeDataURL(ref.mediaId)) }
        guard wasTracked || !cancelled else { return }
        Self.log.error("Download \(ref.mediaId, privacy: .public) failed: \(message, privacy: .public)")
        store.write { db in
            guard var row = try LocalMedia.fetchOne(db, key: ref.mediaId), row.state != .downloaded else { return }
            row.state = .failed
            row.retryCount += 1
            let backoffSeconds = min(4.0 * 3600.0, 300.0 * pow(3.0, Double(max(0, row.retryCount - 1))))
            row.nextRetryAt = Date.now.addingTimeInterval(backoffSeconds)
            row.errorMessage = message
            try row.save(db)
        }
        onDownloadFailed?(ref.mediaId, message)
    }

    fileprivate func sessionDidFinishEvents(_ identifier: String?) {
        guard let identifier, let handler = Self.backgroundCompletionHandlers.removeValue(forKey: identifier) else { return }
        handler()
    }

    nonisolated static func availableDiskBytes() -> Int64 {
        let values = try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    // MARK: - Covers

    nonisolated static func cachedCoverURLNonisolated(for key: String) -> URL? {
        let url = coverFileURL(for: key)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func cachedCoverURL(for key: String) -> URL? {
        Self.cachedCoverURLNonisolated(for: key)
    }

    /// `key` is an R2 cover key (`audiobooks/<id>/<sha>.jpg`) or an absolute podcast artwork URL.
    func fetchCoverIfNeeded(key: String) async -> URL? {
        if let running = coverTasks[key] { return await running.value }
        let request: URLRequest
        if key.hasPrefix("http://") || key.hasPrefix("https://") {
            guard let url = URL(string: key) else { return nil }
            request = URLRequest(url: url)
        } else {
            guard let r2 = Self.request(for: .r2(key: key)) else { return nil }
            request = r2
        }
        let destination = Self.coverFileURL(for: key)
        let gate = coverGate
        let task = Task<URL?, Never>.detached(priority: .utility) {
            if let existing = Self.cachedCoverURLNonisolated(for: key) { return existing }
            guard !Task.isCancelled else { return nil }
            await gate.acquire()
            defer { Task { await gate.release() } }
            if let existing = Self.cachedCoverURLNonisolated(for: key) { return existing }
            guard !Task.isCancelled else { return nil }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode ?? 200 < 300 else { return nil }
                return try Self.writeDownsampled(data, to: destination) ? destination : nil
            } catch {
                Self.log.error("Cover fetch failed for \(key, privacy: .public): \(String(describing: error))")
                return nil
            }
        }
        coverTasks[key] = task
        let result = await task.value
        coverTasks[key] = nil
        return result
    }

    nonisolated static func coverFileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return coverDirectory.appending(path: "\(digest.prefix(32)).jpg")
    }

    nonisolated private static func writeDownsampled(_ data: Data, to destination: URL) throws -> Bool {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return false }
        let thumbOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: coverMaxPixels,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions) else { return false }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = destination.appendingPathExtension("tmp")
        guard let output = CGImageDestinationCreateWithURL(temp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { return false }
        _ = try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return true
    }

    // MARK: - Companion PDFs

    func downloadCompanionPDF(bookId: String, pdfKey: String) async throws -> URL {
        let safeId = bookId.replacingOccurrences(of: "/", with: "_")
        let destination = Self.pdfDirectory.appending(path: "\(safeId).pdf")
        let keyFile = Self.pdfDirectory.appending(path: "\(safeId).key")
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path), (try? String(contentsOf: keyFile, encoding: .utf8)) == pdfKey {
            return destination
        }
        guard let request = Self.request(for: .r2(key: pdfKey)) else { throw DownloadError.invalidURL }
        let (temp, response) = try await URLSession.shared.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            try? fm.removeItem(at: temp)
            throw DownloadError.http(status)
        }
        try fm.createDirectory(at: Self.pdfDirectory, withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: temp, to: destination)
        try pdfKey.write(to: keyFile, atomically: true, encoding: .utf8)
        return destination
    }

    // MARK: - Transcripts

    /// Keys are content-addressed, so a cached file never goes stale. Decoding a 60-hour book's ~8 MB runs off the main actor.
    nonisolated static func transcript(key: String) async throws -> Transcript {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = transcriptDirectory.appending(path: "\(digest.prefix(32)).json")
        var request = URLRequest(url: AppEnvironment.mediaURL(forKey: key))
        request.setValue("Bearer \(AppEnvironment.ownerToken)", forHTTPHeaderField: "Authorization")
        return try await Task.detached(priority: .userInitiated) {
            if let data = try? Data(contentsOf: file), let cached = try? Transcript.decode(data) { return cached }
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { throw DownloadError.http(status) }
            let transcript = try Transcript.decode(data)
            try FileManager.default.createDirectory(at: transcriptDirectory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            return transcript
        }.value
    }

    enum DownloadError: LocalizedError {
        case invalidURL
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .invalidURL: "The download URL is invalid."
            case .http(let status): "The server answered HTTP \(status)."
            }
        }
    }
}

// MARK: - Snapshot

private struct Snapshot: Sendable {
    var settings: AppSettings
    var audiobooks: [Audiobook]
    var podcasts: [Podcast]
    var episodes: [Episode]
    var states: [MediaState]
    var local: [LocalMedia]
    var queue: [String]

    static func fetch(_ db: Database) throws -> Snapshot {
        Snapshot(
            settings: try AppSettings.fetchOne(db, key: AppSettings.rowID) ?? AppSettings(),
            audiobooks: try Audiobook.fetchAll(db, sql: Audiobook.listSQL),
            podcasts: try Podcast.fetchAll(db),
            episodes: try Episode.fetchAll(db, sql: Episode.listSQL),
            states: try MediaState.fetchAll(db),
            local: try LocalMedia.fetchAll(db),
            queue: try Playlist.fetchOne(db, key: Playlist.queueID)?.itemIds ?? []
        )
    }
}

// MARK: - Session delegate

/// Survives relaunches: background tasks are matched back to rows by `taskDescription`.
private struct TaskRef: CustomStringConvertible, Sendable {
    let mediaId: String
    let kind: MediaKind

    init(mediaId: String, kind: MediaKind) {
        self.mediaId = mediaId
        self.kind = kind
    }

    init?(_ description: String?) {
        guard let description, let colon = description.firstIndex(of: ":"),
              let kind = MediaKind(rawValue: String(description[..<colon])) else { return nil }
        self.kind = kind
        mediaId = String(description[description.index(after: colon)...])
    }

    var description: String { "\(kind.rawValue):\(mediaId)" }
}

/// `owner` is assigned once in `DownloadCenter.init`, before either session exists, and never again.
private final class SessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    weak var owner: DownloadCenter?
    private let lastReported = Mutex<[String: (fraction: Double, at: TimeInterval)]>([:])

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let ref = TaskRef(downloadTask.taskDescription) else { return }
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : downloadTask.countOfBytesClientExpectsToReceive
        guard expected > 0 else { return }
        let fraction = min(1, Double(totalBytesWritten) / Double(expected))
        let now = Date().timeIntervalSinceReferenceDate
        let shouldSend = lastReported.withLock { map -> Bool in
            if let prev = map[ref.mediaId], fraction < 1, fraction - prev.fraction < 0.02, now - prev.at < 0.25 {
                return false
            }
            map[ref.mediaId] = (fraction, now)
            return true
        }
        guard shouldSend else { return }
        Task { @MainActor [owner] in owner?.didProgress(ref, fraction: fraction) }
    }

    /// The temp file is deleted when this returns, so it is moved synchronously here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let ref = TaskRef(downloadTask.taskDescription) else { return }
        lastReported.withLock { $0[ref.mediaId] = nil }
        let http = downloadTask.response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            Task { @MainActor [owner] in owner?.didFail(ref, message: "HTTP \(status)", resumeData: nil, cancelled: false) }
            return
        }
        // Guard against captive portals or error pages returning HTTP 200 text/html.
        if let mime = http?.mimeType?.lowercased(), mime.hasPrefix("text/") {
            Task { @MainActor [owner] in owner?.didFail(ref, message: "Unexpected content type \(mime)", resumeData: nil, cancelled: false) }
            return
        }
        var destination = LocalMedia.fileURL(mediaId: ref.mediaId, mediaKind: ref.kind)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: location, to: destination)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try destination.setResourceValues(values)
            let size = (try fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            Task { @MainActor [owner] in owner?.didFinish(ref, sizeBytes: size) }
        } catch {
            let message = error.localizedDescription
            Task { @MainActor [owner] in owner?.didFail(ref, message: message, resumeData: nil, cancelled: false) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error, let ref = TaskRef(task.taskDescription) else { return }
        let nsError = error as NSError
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let cancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
        let message = error.localizedDescription
        Task { @MainActor [owner] in owner?.didFail(ref, message: message, resumeData: resumeData, cancelled: cancelled) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let identifier = session.configuration.identifier
        Task { @MainActor [owner] in owner?.sessionDidFinishEvents(identifier) }
    }
}
