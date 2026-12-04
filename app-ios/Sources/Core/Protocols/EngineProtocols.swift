import Foundation

struct AudioPlaybackSnapshot: Equatable, Sendable {
    var isPlaying: Bool = false
    var currentTimeSeconds: Double = 0
    var durationSeconds: Double = 0
    var effectiveRate: Double = 1.0
    var smartSpeedSavedSeconds: Double = 0
    var voiceBoostGainDB: Float = 0
    var isStalled: Bool = false
    var errorMessage: String?
}

/// Frozen contract implemented by `Sources/App/Playback/VelocipodAudioEngine.swift` (Slice 1).
@MainActor
protocol AudioPlaybackEngineProtocol: AnyObject {
    var snapshot: AudioPlaybackSnapshot { get }
    var onSnapshotChange: ((AudioPlaybackSnapshot) -> Void)? { get set }
    var onDidFinishItem: (() -> Void)? { get set }
    var onSkippedSegment: ((SkipSegment) -> Void)? { get set }

    func load(
        fileURL: URL,
        startSeconds: Double,
        durationSeconds: Double,
        integratedLufs: Double?,
        config: EffectivePlaybackConfig,
        skipSegments: [SkipSegment]
    ) async throws

    func play()
    func pause()
    func stop()
    func seek(to seconds: Double, bypassSkipAtStart: Bool)
    func updateConfig(_ config: EffectivePlaybackConfig)
    func updateSkipSegments(_ skipSegments: [SkipSegment])
    func setVolume(_ volume: Float)
}

/// Frozen contract implemented by `Sources/App/Downloads/DownloadCenter.swift` (Slice 3).
@MainActor
protocol DownloadCenterProtocol: AnyObject {
    var activeProgress: [String: Double] { get }
    var onWiFi: Bool { get }
    var isOnline: Bool { get }
    var onDownloadFinished: ((String) -> Void)? { get set }
    var onDownloadFailed: ((String, String) -> Void)? { get set }

    func start()
    func download(item: PlayableItem, manual: Bool, allowCellularOverride: Bool)
    func cancelDownload(mediaId: String)
    func removeLocalFile(mediaId: String, kind: MediaKind)
    func setPinned(_ pinned: Bool, mediaId: String, kind: MediaKind)
    func runStorageMaintenance() async
    func cachedCoverURL(for key: String) -> URL?
    func fetchCoverIfNeeded(key: String) async -> URL?
    func downloadCompanionPDF(bookId: String, pdfKey: String) async throws -> URL
}
