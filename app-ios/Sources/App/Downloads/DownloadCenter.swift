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
    private(set) var onWiFi = !DownloadCenter.forcesOffline
    /// Any usable network path. Offline, only downloaded media can play, so lists gray out the rest.
    private(set) var isOnline = !DownloadCenter.forcesOffline
    private(set) var lastPlan: StoragePlan?
    private(set) var availableDiskBytes: Int64 = 0
    /// Live reachability of the user's home Mac mirror over Tailscale (or loopback in local dev).
    private(set) var hostReachable = false
    private(set) var lastHostError: String?
    private(set) var lastHostCheckAt: Date?
    private(set) var isCheckingHost = false
    private(set) var isUpgradingMirrors = false
    /// Fallback episodes currently downloading clean audio from the Mac mirror.
    private(set) var upgradingEpisodeIds: Set<String> = []
    /// Episodes accepted by `POST /episodes/:id/process`, with baselines so evicted/dropped requests expire cleanly.
    private(set) var requestedHostMirrors: [String: HostProcessRequest] = [:]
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
    @ObservationIgnored private var fallbackDownloads: [String: FallbackDownload] = [:]
    @ObservationIgnored private var hostProcessRequestedAt: [String: Date] = [:]
    @ObservationIgnored private var hostRequestExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var coverTasks: [String: Task<URL?, Never>] = [:]
    @ObservationIgnored private var coverPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var loudnessQueue: [(mediaId: String, kind: MediaKind)] = []
    @ObservationIgnored private var loudnessScanTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var maintenanceRunning = false
    @ObservationIgnored private var lastMaintenanceAt = Date.distantPast
    @ObservationIgnored private var deferredMaintenance: Task<Void, Never>?
    @ObservationIgnored private var started = false

    private struct FallbackDownload {
        let url: String
        let expectedBytes: Int64
        let allowsCellular: Bool
        let manual: Bool
    }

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

    // MARK: - Home Mac Host

    @discardableResult
    func checkHostStatus(force: Bool = false) async -> Bool {
        guard isOnline else {
            hostReachable = false
            return false
        }
        let host = try? await store.read { try HostStatus.current.fetch($0) }
        guard let host = host ?? nil, !host.endpointUrl.isEmpty else {
            hostReachable = false
            lastHostError = nil
            return false
        }
        if !force, let checked = lastHostCheckAt, Date.now.timeIntervalSince(checked) < 45 {
            return hostReachable
        }
        let base = host.endpointUrl.hasSuffix("/") ? String(host.endpointUrl.dropLast()) : host.endpointUrl
        guard let url = URL(string: "\(base)/status") else {
            hostReachable = false
            lastHostError = "Invalid home server URL."
            return false
        }
        isCheckingHost = true
        defer { isCheckingHost = false }
        var request = URLRequest(url: url, timeoutInterval: 3.5)
        request.setValue("Bearer \(AppEnvironment.ownerToken)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            lastHostCheckAt = .now
            if (200..<300).contains(code) {
                hostReachable = true
                lastHostError = nil
                return true
            }
            hostReachable = false
            lastHostError = "Home server answered HTTP \(code)."
            return false
        } catch {
            lastHostCheckAt = .now
            hostReachable = false
            lastHostError = error.localizedDescription
            return false
        }
    }

    func refreshHostHarnesses() async -> String? {
        guard isOnline else { return "Offline." }
        let host = try? await store.read { try HostStatus.current.fetch($0) }
        guard let host = host ?? nil, !host.endpointUrl.isEmpty else { return "Home server not configured." }
        let base = host.endpointUrl.hasSuffix("/") ? String(host.endpointUrl.dropLast()) : host.endpointUrl
        guard let url = URL(string: "\(base)/harnesses/refresh") else { return "Invalid home server URL." }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(AppEnvironment.ownerToken)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else { return "Home server answered HTTP \(code)." }
            hostReachable = true
            lastHostError = nil
            lastHostCheckAt = .now
            return nil
        } catch {
            hostReachable = false
            lastHostError = error.localizedDescription
            return error.localizedDescription
        }
    }

    private enum HostProcessRequestOutcome {
        case queued
        case rejected(Int)
        case unreachable(String)
    }

    @discardableResult
    private func requestHostProcessing(episodeId: String, baselineMirrorUpdatedAt: Date) async -> HostProcessRequestOutcome {
        guard isOnline, hostReachable else { return .unreachable("Offline or host unreachable") }
        let host = try? await store.read { try HostStatus.current.fetch($0) }
        guard let host = host ?? nil, !host.endpointUrl.isEmpty, host.driveMounted else {
            return .unreachable("Home server unavailable")
        }
        let base = host.endpointUrl.hasSuffix("/") ? String(host.endpointUrl.dropLast()) : host.endpointUrl
        let escaped = episodeId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? episodeId
        guard let url = URL(string: "\(base)/episodes/\(escaped)/process") else {
            return .unreachable("Invalid home server URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer \(AppEnvironment.ownerToken)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(code) {
                let now = Date.now
                hostProcessRequestedAt[episodeId] = now
                requestedHostMirrors[episodeId] = HostProcessRequest(
                    requestedAt: now,
                    baselineMirrorUpdatedAt: baselineMirrorUpdatedAt,
                    baselineHostUpdatedAt: host.updatedAt
                )
                scheduleHostRequestExpiryCheck()
                return .queued
            }
            return .rejected(code)
        } catch {
            hostReachable = false
            lastHostError = error.localizedDescription
            return .unreachable(error.localizedDescription)
        }
    }

    private func scheduleHostRequestExpiryCheck() {
        hostRequestExpiryTask?.cancel()
        guard !requestedHostMirrors.isEmpty else { return }
        hostRequestExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(HostDownloadDecision.unconfirmedIdleRequestExpirySeconds + 1))
            guard !Task.isCancelled, let self else { return }
            await self.pruneExpiredHostRequests()
        }
    }

    private func pruneExpiredHostRequests() async {
        guard !requestedHostMirrors.isEmpty else { return }
        let ids = Array(requestedHostMirrors.keys)
        let fetched = try? await store.read { db in
            (
                host: try HostStatus.current.fetch(db),
                locals: try LocalMedia.fetchAll(db, keys: ids),
                states: try MediaState.fetchAll(db, keys: ids),
                mirrors: try EpisodeMirror.fetchAll(db, keys: ids)
            )
        }
        guard let fetched else { return }
        let localMap = Dictionary(fetched.locals.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
        let statesMap = Dictionary(fetched.states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let mirrorsMap = Dictionary(fetched.mirrors.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        pruneRequestedHostMirrors(host: fetched.host, localMap: localMap, statesMap: statesMap, mirrorsMap: mirrorsMap)
    }

    private func pruneRequestedHostMirrors(
        host: HostStatus?,
        localMap: [String: LocalMedia],
        statesMap: [String: MediaState],
        mirrorsMap: [String: EpisodeMirror]
    ) {
        let now = Date.now
        for (id, request) in requestedHostMirrors {
            let isDone = statesMap[id]?.isFinished == true || statesMap[id]?.isArchived == true
            let mirror = mirrorsMap[id]
            let isLive = HostDownloadDecision.isHostRequestLive(
                request,
                mirrorStatus: mirror?.status,
                mirrorUpdatedAt: mirror?.updatedAt,
                host: host,
                now: now
            )
            if isDone || localMap[id]?.audioSource == .mirror || !isLive {
                requestedHostMirrors.removeValue(forKey: id)
            }
        }
    }

    func retryHostProcessing(episodeId: String) async {
        guard isOnline else { return }
        if !hostReachable {
            _ = await checkHostStatus(force: true)
        }
        guard hostReachable else { return }
        let baseline = (try? await store.read { try EpisodeMirror.fetchOne($0, key: episodeId)?.updatedAt }) ?? nil
        _ = await requestHostProcessing(episodeId: episodeId, baselineMirrorUpdatedAt: baseline ?? .distantPast)
    }

    // MARK: - DownloadCenterProtocol

    func download(item: PlayableItem, manual: Bool, allowCellularOverride: Bool) {
        prefetchCovers(item.artworkKeys)
        if item.mediaKind == .audiobook, let key = item.mediaKey {
            enqueue(
                mediaId: item.id, kind: .audiobook, source: .r2(key: key), expectedBytes: item.audioSizeBytes,
                allowsCellular: item.allowsCellular || allowCellularOverride, manual: manual, resetOverrides: manual
            )
            return
        }
        guard item.mediaKind == .episode, let remoteURL = item.remoteAudioURL else {
            if let key = item.mediaKey {
                enqueue(
                    mediaId: item.id, kind: item.mediaKind, source: .r2(key: key), expectedBytes: item.audioSizeBytes,
                    allowsCellular: item.allowsCellular || allowCellularOverride, manual: manual, resetOverrides: manual
                )
            } else {
                Self.log.error("No download source for \(item.id, privacy: .public)")
            }
            return
        }
        if manual {
            store.updateMediaState(id: item.id, kind: .episode) { $0.isManuallyAdded = true }
        }
        let allowCell = item.allowsCellular || allowCellularOverride
        Task {
            let lookup = try? await store.read { db -> (
                episode: Episode?,
                podcast: Podcast?,
                mirror: EpisodeMirror?,
                host: HostStatus?,
                settings: AppSettings
            ) in
                let ep = try Episode.fetchOne(db, key: item.id)
                let podcastId = (item.podcastId?.isEmpty == false ? item.podcastId : nil) ?? ep?.podcastId
                let podcast = try podcastId.flatMap { try Podcast.fetchOne(db, key: $0) }
                return (
                    episode: ep,
                    podcast: podcast,
                    mirror: try EpisodeMirror.fetchOne(db, key: item.id),
                    host: try HostStatus.current.fetch(db),
                    settings: try AppSettings.current.fetch(db)
                )
            }
            let effectiveAdSkipping = lookup?.settings.skipsAds(for: lookup?.podcast) ?? true
            if let host = lookup?.host, !host.endpointUrl.isEmpty, effectiveAdSkipping, lastHostCheckAt == nil {
                _ = await checkHostStatus(force: false)
            }
            let episode = lookup?.episode ?? Episode(id: item.id, podcastId: item.podcastId ?? "", guid: item.id, title: item.title, audioUrl: remoteURL.absoluteString)
            let route = HostDownloadDecision.resolveEpisodeSource(
                episode: episode,
                mirror: lookup?.mirror,
                host: lookup?.host,
                hostReachable: hostReachable,
                adSkippingEnabled: effectiveAdSkipping,
                isImmediate: true
            )
            let source: StorageSource
            switch route {
            case let .mirror(url, fallbackURL):
                source = .mirror(url: url, fallbackURL: fallbackURL)
            case let .originFallback(url, reason):
                source = .url(url)
                if !hostReachable { lastHostError = lastHostError ?? reason }
                if hostReachable, lookup?.mirror?.status != .ready, lookup?.mirror?.status != .processing {
                    let baseline = lookup?.mirror?.updatedAt ?? .distantPast
                    Task { _ = await self.requestHostProcessing(episodeId: item.id, baselineMirrorUpdatedAt: baseline) }
                }
            case let .origin(url):
                source = .url(url)
            case .waitForHost:
                source = .url(remoteURL.absoluteString)
            }
            enqueue(
                mediaId: item.id, kind: .episode, source: source, expectedBytes: item.audioSizeBytes,
                allowsCellular: allowCell, manual: manual, resetOverrides: manual
            )
        }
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

        if isOnline {
            _ = await checkHostStatus(force: false)
        }

        let inFlightReceived = tasks.mapValues { max(Int64(0), $0.countOfBytesReceived) }
        let activeMediaId = activeMediaIdProvider()
        let currentOnWiFi = onWiFi
        let currentHostReachable = hostReachable
        let computed: (diskBytes: Int64, plan: StoragePlan, snapshot: Snapshot, localMap: [String: LocalMedia], statesMap: [String: MediaState], mirrorsMap: [String: EpisodeMirror])? = await Task.detached(priority: .utility) { [store] in
            let diskBytes = Self.availableDiskBytes()
            guard let snapshot = try? await store.read({ try Snapshot.fetch($0) }) else { return nil }
            let localMap = Dictionary(snapshot.local.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a })
            let statesMap = Dictionary(snapshot.states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let mirrorsMap = Dictionary(snapshot.mirrors.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let input = StoragePlannerInput(
                settings: snapshot.settings.storage,
                podcastSettings: snapshot.settings.podcasts,
                hostSettings: snapshot.settings.host,
                hostStatus: snapshot.hostStatus,
                hostReachable: currentHostReachable,
                mirrors: mirrorsMap,
                audiobooks: snapshot.audiobooks,
                podcasts: snapshot.podcasts,
                episodes: snapshot.episodes,
                states: statesMap,
                localMedia: localMap,
                queueItemIds: snapshot.queue,
                activeMediaId: activeMediaId,
                availableDiskBytes: diskBytes,
                inFlightReceivedBytes: inFlightReceived,
                onWiFi: currentOnWiFi
            )
            return (diskBytes, StoragePlanner.plan(input), snapshot, localMap, statesMap, mirrorsMap)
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

        let podcastsById = Dictionary(computed.snapshot.podcasts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let episodesById = Dictionary(computed.snapshot.episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let booksById = Dictionary(computed.snapshot.audiobooks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        if onWiFi {
            var artworkKeys: [String] = []
            for local in computed.localMap.values where local.state == .downloaded || local.state == .downloading {
                switch local.mediaKind {
                case .episode:
                    if let episode = episodesById[local.mediaId] {
                        artworkKeys.append(contentsOf: ArtworkKeys.forEpisode(
                            episodeArtworkUrl: episode.artworkUrl,
                            podcastArtworkUrl: podcastsById[episode.podcastId]?.artworkUrl
                        ))
                    }
                case .audiobook:
                    if let book = booksById[local.mediaId] {
                        artworkKeys.append(contentsOf: ArtworkKeys.forAudiobook(coverKey: book.coverKey))
                    }
                }
            }
            for podcast in computed.snapshot.podcasts where podcast.isSubscribed {
                if let showURL = ArtworkKeys.validRemoteURL(podcast.artworkUrl)?.absoluteString {
                    artworkKeys.append(showURL)
                }
            }
            scheduleMissingCoverPrefetch(artworkKeys)
        }

        await syncHostMirrors(
            settings: computed.snapshot.settings,
            hostStatus: computed.snapshot.hostStatus,
            podcastsMap: podcastsById,
            episodesMap: episodesById,
            localMap: computed.localMap,
            statesMap: computed.statesMap,
            mirrorsMap: computed.mirrorsMap,
            forceRequest: false,
            retryFailed: false,
            allowCellularUpgrade: false
        )
    }

    func syncHostMirrors(
        forceRequest: Bool = false,
        retryFailed: Bool = false,
        allowCellularUpgrade: Bool = false
    ) async {
        guard !isUpgradingMirrors else { return }
        let fetched = try? await store.read { db -> (
            settings: AppSettings,
            hostStatus: HostStatus?,
            podcasts: [Podcast],
            episodes: [Episode],
            local: [LocalMedia],
            states: [MediaState],
            mirrors: [EpisodeMirror]
        ) in
            let locals = try LocalMedia.fetchAll(db)
            let mirrors = try EpisodeMirror.fetchAll(db)
            var episodeIds = Set(
                locals
                    .filter { $0.mediaKind == .episode && $0.state == .downloaded && $0.audioSource == .origin }
                    .map(\.mediaId)
            )
            if retryFailed {
                for mirror in mirrors where mirror.status == .failed {
                    episodeIds.insert(mirror.id)
                }
            }
            let episodes = episodeIds.isEmpty ? [] : try Episode.fetchAll(db, keys: Array(episodeIds))
            let podcastIds = Set(episodes.map(\.podcastId))
            let podcasts = podcastIds.isEmpty ? [] : try Podcast.fetchAll(db, keys: podcastIds)
            return (
                settings: try AppSettings.fetchOne(db, key: AppSettings.rowID) ?? AppSettings(),
                hostStatus: try HostStatus.current.fetch(db),
                podcasts: podcasts,
                episodes: episodes,
                local: locals,
                states: try MediaState.fetchAll(db),
                mirrors: mirrors
            )
        }
        guard let fetched else { return }
        await syncHostMirrors(
            settings: fetched.settings,
            hostStatus: fetched.hostStatus,
            podcastsMap: Dictionary(fetched.podcasts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            episodesMap: Dictionary(fetched.episodes.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            localMap: Dictionary(fetched.local.map { ($0.mediaId, $0) }, uniquingKeysWith: { a, _ in a }),
            statesMap: Dictionary(fetched.states.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            mirrorsMap: Dictionary(fetched.mirrors.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            forceRequest: forceRequest,
            retryFailed: retryFailed,
            allowCellularUpgrade: allowCellularUpgrade
        )
    }

    /// Backfills missing hashes on pre-host RSS downloads, requests processing from a reachable Mac for unmirrored
    /// fallback episodes, and transparently upgrades ready mirrors (promoting hash-matched static audio in place).
    private func syncHostMirrors(
        settings: AppSettings,
        hostStatus: HostStatus?,
        podcastsMap: [String: Podcast],
        episodesMap: [String: Episode],
        localMap: [String: LocalMedia],
        statesMap: [String: MediaState],
        mirrorsMap: [String: EpisodeMirror],
        forceRequest: Bool,
        retryFailed: Bool,
        allowCellularUpgrade: Bool
    ) async {
        guard !isUpgradingMirrors else { return }
        isUpgradingMirrors = true
        defer { isUpgradingMirrors = false }

        pruneRequestedHostMirrors(host: hostStatus, localMap: localMap, statesMap: statesMap, mirrorsMap: mirrorsMap)

        let skipsAds: (String) -> Bool = { episodeId in
            let podcast = episodesMap[episodeId].flatMap { podcastsMap[$0.podcastId] }
            return settings.skipsAds(for: podcast)
        }
        var updatedLocalMap = localMap

        // 1. Lazily hash pre-host RSS downloads when a ready mirror exists so static feeds promote without re-downloading.
        let needHash = HostDownloadDecision.episodesNeedingHash(
            localMedia: updatedLocalMap,
            states: statesMap,
            mirrors: mirrorsMap,
            isAdSkippingEnabled: skipsAds
        )
        for mediaId in needHash {
            let fileURL = LocalMedia.fileURL(mediaId: mediaId, mediaKind: .episode)
            if let sha = await Self.computeSHA256(of: fileURL), !sha.isEmpty {
                updatedLocalMap[mediaId]?.audioHash = sha
                store.write { db in
                    guard var row = try LocalMedia.fetchOne(db, key: mediaId) else { return }
                    row.audioHash = sha
                    try row.save(db)
                }
            }
        }

        // 2. Ask the reachable Mac host to process downloaded RSS fallbacks that don't have an active mirror yet.
        if isOnline, hostReachable, let host = hostStatus, !host.endpointUrl.isEmpty, host.driveMounted {
            var toRequest = Set(HostDownloadDecision.episodesNeedingHostProcessing(
                localMedia: updatedLocalMap,
                states: statesMap,
                mirrors: mirrorsMap,
                host: host,
                hostReachable: hostReachable,
                isAdSkippingEnabled: skipsAds,
                includeFailed: retryFailed
            ))
            if retryFailed {
                for mirror in mirrorsMap.values where mirror.status == .failed {
                    guard skipsAds(mirror.id) else { continue }
                    let state = statesMap[mirror.id]
                    if state?.isFinished != true && state?.isArchived != true {
                        toRequest.insert(mirror.id)
                    }
                }
            }
            for episodeId in toRequest.sorted() {
                if !forceRequest && !retryFailed,
                   let prev = hostProcessRequestedAt[episodeId],
                   Date.now.timeIntervalSince(prev) < 300 {
                    continue
                }
                let baseline = mirrorsMap[episodeId]?.updatedAt ?? .distantPast
                let outcome = await requestHostProcessing(episodeId: episodeId, baselineMirrorUpdatedAt: baseline)
                if case .unreachable = outcome {
                    break
                }
            }
        }

        // 3. Upgrade ready mirrors (hash-matched files promote locally; unstarted DAI files swap from Mac per cellular rules).
        let actions = HostDownloadDecision.upgradeCandidates(
            localMedia: updatedLocalMap,
            states: statesMap,
            mirrors: mirrorsMap,
            host: hostStatus,
            hostReachable: hostReachable,
            activeMediaId: activeMediaIdProvider(),
            isAdSkippingEnabled: skipsAds
        )
        let hostEndpoint = hostStatus?.endpointUrl

        for action in actions {
            switch action {
            case .markAsMirror(let mediaId):
                let mirror = mirrorsMap[mediaId]
                store.write { db in
                    guard var row = try LocalMedia.fetchOne(db, key: mediaId), row.state == .downloaded else { return }
                    row.audioSource = .mirror
                    if let hash = mirror?.audioHash, !hash.isEmpty { row.audioHash = hash }
                    if row.measuredLufs == nil, let lufs = mirror?.integratedLufs { row.measuredLufs = lufs }
                    if row.trueDurationSeconds == nil, let dur = mirror?.durationSeconds, dur > 0 { row.trueDurationSeconds = dur }
                    try row.save(db)
                }
                requestedHostMirrors.removeValue(forKey: mediaId)
                hostProcessRequestedAt.removeValue(forKey: mediaId)
                if isOnline, hostReachable, mirror?.hasTranscript == true {
                    _ = try? await Self.transcript(
                        key: HostDownloadDecision.mirrorTranscriptKey(episodeId: mediaId),
                        hostEndpoint: hostEndpoint
                    )
                }
            case let .redownloadFromMirror(mediaId, urlString):
                let podcast = episodesMap[mediaId].flatMap { podcastsMap[$0.podcastId] }
                let canRedownload = isOnline && hostReachable && HostDownloadDecision.canRedownloadMirrorUpgrade(
                    onWiFi: onWiFi,
                    allowCellularOverride: allowCellularUpgrade,
                    settings: settings,
                    podcast: podcast,
                    state: statesMap[mediaId]
                )
                guard canRedownload, tasks[mediaId] == nil, activeMediaIdProvider() != mediaId,
                      let url = URL(string: urlString) else { continue }
                upgradingEpisodeIds.insert(mediaId)
                var request = URLRequest(url: url, timeoutInterval: 60)
                request.setValue("Bearer \(AppEnvironment.ownerToken)", forHTTPHeaderField: "Authorization")
                do {
                    let (tempURL, response) = try await URLSession.shared.download(for: request)
                    let http = response as? HTTPURLResponse
                    let status = http?.statusCode ?? 0
                    let mime = http?.mimeType?.lowercased() ?? ""
                    guard (200..<300).contains(status), !mime.hasPrefix("text/") else {
                        try? FileManager.default.removeItem(at: tempURL)
                        upgradingEpisodeIds.remove(mediaId)
                        continue
                    }
                    // Re-check right before swapping so we never touch an episode the user just started listening to.
                    let latestState = (try? await store.read { try MediaState.fetchOne($0, key: mediaId) }) ?? nil
                    guard activeMediaIdProvider() != mediaId, latestState?.isInProgress != true else {
                        try? FileManager.default.removeItem(at: tempURL)
                        upgradingEpisodeIds.remove(mediaId)
                        continue
                    }
                    let fm = FileManager.default
                    var destination = LocalMedia.fileURL(mediaId: mediaId, mediaKind: .episode)
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    _ = try? fm.replaceItemAt(destination, withItemAt: tempURL)
                    if fm.fileExists(atPath: tempURL.path) {
                        try? fm.removeItem(at: destination)
                        try fm.moveItem(at: tempURL, to: destination)
                    }
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try? destination.setResourceValues(values)
                    let size = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
                    let headerHash = http?.value(forHTTPHeaderField: "X-Velocipod-Audio-Hash")
                    let mirror = mirrorsMap[mediaId]
                    store.write { db in
                        guard var row = try LocalMedia.fetchOne(db, key: mediaId) else { return }
                        row.state = .downloaded
                        row.sizeBytes = size
                        row.audioSource = .mirror
                        row.audioHash = headerHash ?? mirror?.audioHash
                        if let lufs = mirror?.integratedLufs { row.measuredLufs = lufs }
                        if let dur = mirror?.durationSeconds, dur > 0 { row.trueDurationSeconds = dur }
                        row.downloadedAt = .now
                        row.errorMessage = nil
                        try row.save(db)
                    }
                    requestedHostMirrors.removeValue(forKey: mediaId)
                    hostProcessRequestedAt.removeValue(forKey: mediaId)
                    upgradingEpisodeIds.remove(mediaId)
                    if mirror?.hasTranscript == true {
                        _ = try? await Self.transcript(
                            key: HostDownloadDecision.mirrorTranscriptKey(episodeId: mediaId),
                            hostEndpoint: hostEndpoint
                        )
                    }
                    Self.log.info("Upgraded \(mediaId, privacy: .public) to Mac mirror")
                } catch {
                    upgradingEpisodeIds.remove(mediaId)
                    Self.log.error("Mirror upgrade failed for \(mediaId, privacy: .public): \(String(describing: error))")
                    hostReachable = false
                    lastHostError = error.localizedDescription
                    break
                }
            }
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
        let audioSource: LocalAudioSource
        switch source {
        case .r2:
            audioSource = .r2
            fallbackDownloads.removeValue(forKey: mediaId)
        case let .mirror(_, fallbackURL):
            audioSource = .mirror
            fallbackDownloads[mediaId] = FallbackDownload(
                url: fallbackURL, expectedBytes: expectedBytes, allowsCellular: allowsCellular, manual: manual
            )
        case .url:
            audioSource = .origin
            fallbackDownloads.removeValue(forKey: mediaId)
        }
        let resumeURL = resumeDataURL(mediaId)
        let task: URLSessionDownloadTask
        if audioSource != .mirror, let resume = try? Data(contentsOf: resumeURL) {
            try? FileManager.default.removeItem(at: resumeURL)
            task = session.downloadTask(withResumeData: resume)
        } else {
            guard let request = Self.request(for: source) else {
                Self.log.error("Invalid download URL for \(mediaId, privacy: .public)")
                return
            }
            task = session.downloadTask(with: request)
        }
        task.taskDescription = TaskRef(mediaId: mediaId, kind: kind, audioSource: audioSource).description
        if expectedBytes > 0 { task.countOfBytesClientExpectsToReceive = expectedBytes }
        tasks[mediaId] = task
        setProgress(0, for: mediaId)
        store.write { db in
            var row = try LocalMedia.fetchOne(db, key: mediaId) ?? LocalMedia(mediaId: mediaId, mediaKind: kind)
            row.state = .downloading
            row.audioSource = audioSource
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
        case .mirror(let string, _):
            guard let url = URL(string: string), let scheme = url.scheme, ["http", "https"].contains(scheme) else { return nil }
            var request = URLRequest(url: url, timeoutInterval: 20)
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

    fileprivate func didFinish(_ ref: TaskRef, sizeBytes: Int64, headerHash: String?) {
        tasks[ref.mediaId] = nil
        fallbackDownloads.removeValue(forKey: ref.mediaId)
        setProgress(nil, for: ref.mediaId)
        if ref.audioSource == .mirror {
            hostReachable = true
            lastHostError = nil
        }
        let write = store.write { db in
            var row = try LocalMedia.fetchOne(db, key: ref.mediaId) ?? LocalMedia(mediaId: ref.mediaId, mediaKind: ref.kind)
            row.state = .downloaded
            row.sizeBytes = sizeBytes
            row.audioSource = ref.audioSource
            if let headerHash, !headerHash.isEmpty { row.audioHash = headerHash }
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
                let episodeArtworkKeys = (try? await store.read { db -> [String] in
                    guard let ep = try Episode.fetchOne(db, key: ref.mediaId) else { return [] }
                    let podcast = try Podcast.fetchOne(db, key: ep.podcastId)
                    return ArtworkKeys.forEpisode(episodeArtworkUrl: ep.artworkUrl, podcastArtworkUrl: podcast?.artworkUrl)
                }) ?? []
                prefetchCovers(episodeArtworkKeys)
                if headerHash == nil {
                    let fileURL = LocalMedia.fileURL(mediaId: ref.mediaId, mediaKind: .episode)
                    if let sha = await Self.computeSHA256(of: fileURL) {
                        let hashWrite = store.write { db in
                            guard var row = try LocalMedia.fetchOne(db, key: ref.mediaId) else { return }
                            row.audioHash = sha
                            try row.save(db)
                        }
                        _ = try? await hashWrite.value
                    }
                }
                if ref.audioSource == .origin {
                    await syncHostMirrors(forceRequest: false)
                }
                if ref.audioSource == .mirror {
                    let info = try? await store.read { db in
                        (
                            hasTranscript: try EpisodeMirror.fetchOne(db, key: ref.mediaId)?.hasTranscript ?? false,
                            endpoint: try HostStatus.current.fetch(db)?.endpointUrl
                        )
                    }
                    if info?.hasTranscript == true {
                        _ = try? await Self.transcript(
                            key: HostDownloadDecision.mirrorTranscriptKey(episodeId: ref.mediaId),
                            hostEndpoint: info?.endpoint
                        )
                    }
                }
                enqueueLoudnessScan(mediaId: ref.mediaId, kind: ref.kind)
            } else if let book = try? await store.read({ db in try Audiobook.fetchOne(db, key: ref.mediaId) }) {
                prefetchCovers(ArtworkKeys.forAudiobook(coverKey: book.coverKey))
                if let key = book.transcriptKey {
                    // A downloaded book should show its transcript offline too.
                    _ = try? await Self.transcript(key: key)
                }
            }
        }
    }

    private nonisolated static func computeSHA256(of fileURL: URL) async -> String? {
        await Task.detached(priority: .utility) {
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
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
        if ref.audioSource == .mirror, !cancelled, let fallback = fallbackDownloads.removeValue(forKey: ref.mediaId) {
            // Transparent fallback: if the Mac mirror drops mid-transfer, fetch the RSS enclosure seamlessly.
            hostReachable = false
            lastHostError = "Home server transfer failed (\(message)); fell back to RSS."
            lastHostCheckAt = .now
            enqueue(
                mediaId: ref.mediaId, kind: ref.kind, source: .url(fallback.url),
                expectedBytes: fallback.expectedBytes, allowsCellular: fallback.allowsCellular,
                manual: fallback.manual, resetOverrides: false
            )
            return
        }
        fallbackDownloads.removeValue(forKey: ref.mediaId)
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
        let lower = key.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: key) else { return nil }
            request = URLRequest(url: url, timeoutInterval: 15)
        } else {
            guard let r2 = Self.request(for: .r2(key: key)) else { return nil }
            request = r2
        }
        let destination = Self.coverFileURL(for: key)
        let gate = coverGate
        let online = isOnline
        let task = Task<URL?, Never>.detached(priority: .utility) {
            if let existing = Self.cachedCoverURLNonisolated(for: key) { return existing }
            guard online, !Task.isCancelled else { return nil }
            await gate.acquire()
            defer { Task { await gate.release() } }
            if let existing = Self.cachedCoverURLNonisolated(for: key) { return existing }
            guard !Task.isCancelled else { return nil }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                guard (200..<300).contains(status) else { return nil }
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

    /// Prefetches artwork into the disk cache so downloaded items keep their covers offline even if
    /// their rows were never scrolled on screen before going offline.
    func prefetchCovers(_ keys: [String]) {
        guard isOnline else { return }
        let ordered = ArtworkKeys.ordered(keys)
        guard !ordered.isEmpty else { return }
        Task { [weak self] in
            let missing = await Task.detached(priority: .utility) {
                ordered.filter { Self.cachedCoverURLNonisolated(for: $0) == nil }
            }.value
            guard let self, self.isOnline else { return }
            for key in missing {
                guard self.isOnline else { return }
                _ = await self.fetchCoverIfNeeded(key: key)
            }
        }
    }

    private func scheduleMissingCoverPrefetch(_ keys: [String]) {
        coverPrefetchTask?.cancel()
        guard onWiFi else { return }
        let ordered = ArtworkKeys.ordered(keys)
        guard !ordered.isEmpty else { return }
        coverPrefetchTask = Task { [weak self] in
            let missing = await Task.detached(priority: .utility) {
                ordered.filter { Self.cachedCoverURLNonisolated(for: $0) == nil }
            }.value
            guard let self, !Task.isCancelled, self.onWiFi else { return }
            for key in missing {
                guard !Task.isCancelled, self.onWiFi else { return }
                _ = await self.fetchCoverIfNeeded(key: key)
            }
        }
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
        let temp = destination.appendingPathExtension("\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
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

    /// Keys are content-addressed for R2 audiobooks, or `host:episode/<id>` for Mac-mirrored podcasts.
    /// Cache is always checked first so downloaded items keep transcripts offline.
    nonisolated static func transcript(key: String, hostEndpoint: String? = nil) async throws -> Transcript {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = transcriptDirectory.appending(path: "\(digest.prefix(32)).json")
        let requestURL: URL
        if let episodeId = HostDownloadDecision.episodeIdFromMirrorTranscriptKey(key) {
            if let data = try? Data(contentsOf: file), let cached = try? Transcript.decode(data) { return cached }
            guard let hostEndpoint, !hostEndpoint.isEmpty,
                  let url = URL(string: HostDownloadDecision.mirrorTranscriptURL(endpoint: hostEndpoint, episodeId: episodeId)) else {
                throw DownloadError.hostUnavailable
            }
            requestURL = url
        } else {
            requestURL = AppEnvironment.mediaURL(forKey: key)
        }
        var request = URLRequest(url: requestURL, timeoutInterval: 15)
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
        case hostUnavailable
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .invalidURL: "The download URL is invalid."
            case .hostUnavailable: "Connect to your Home Server to load this transcript."
            case .http(let status): "The server answered HTTP \(status)."
            }
        }
    }
}

// MARK: - Snapshot

private struct Snapshot: Sendable {
    var settings: AppSettings
    var hostStatus: HostStatus?
    var mirrors: [EpisodeMirror]
    var audiobooks: [Audiobook]
    var podcasts: [Podcast]
    var episodes: [Episode]
    var states: [MediaState]
    var local: [LocalMedia]
    var queue: [String]

    static func fetch(_ db: Database) throws -> Snapshot {
        Snapshot(
            settings: try AppSettings.fetchOne(db, key: AppSettings.rowID) ?? AppSettings(),
            hostStatus: try HostStatus.current.fetch(db),
            mirrors: try EpisodeMirror.fetchAll(db),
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
    let audioSource: LocalAudioSource

    init(mediaId: String, kind: MediaKind, audioSource: LocalAudioSource) {
        self.mediaId = mediaId
        self.kind = kind
        self.audioSource = audioSource
    }

    init?(_ description: String?) {
        guard let description, let firstColon = description.firstIndex(of: ":"),
              let kind = MediaKind(rawValue: String(description[..<firstColon])) else { return nil }
        self.kind = kind
        let rest = description[description.index(after: firstColon)...]
        if let secondColon = rest.firstIndex(of: ":"),
           let source = LocalAudioSource(rawValue: String(rest[..<secondColon])) {
            self.audioSource = source
            self.mediaId = String(rest[rest.index(after: secondColon)...])
        } else {
            self.audioSource = kind == .audiobook ? .r2 : .origin
            self.mediaId = String(rest)
        }
    }

    var description: String { "\(kind.rawValue):\(audioSource.rawValue):\(mediaId)" }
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
            let headerHash = http?.value(forHTTPHeaderField: "X-Velocipod-Audio-Hash")
            Task { @MainActor [owner] in owner?.didFinish(ref, sizeBytes: size, headerHash: headerHash) }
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
