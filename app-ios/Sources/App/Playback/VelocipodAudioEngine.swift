import AVFoundation
import AudioToolbox
import Synchronization

/// Velocipod's playback engine.
///
/// ```
/// producer queue:  AudioByteSource → skip crossfade → SmartSpeedProcessor → StaticLUFSVoiceBoost ─┐
///                                                                                  SPSCRingBuffer ┘
/// render thread:   AVAudioSourceNode (ring copy) → AVAudioUnitTimePitch → PeakLimiter → mainMixer
/// ```
///
/// The clock comes from the ring's source-frame tags, so Smart Speed never skews the reported position.
/// Seeks and DSP setting changes flush the ring and restart the producer at the exact `Int64` frame.
@MainActor
final class VelocipodAudioEngine: AudioPlaybackEngineProtocol {
    private(set) var snapshot = AudioPlaybackSnapshot() {
        didSet {
            if snapshot != oldValue { onSnapshotChange?(snapshot) }
        }
    }

    var onSnapshotChange: ((AudioPlaybackSnapshot) -> Void)?
    var onDidFinishItem: (() -> Void)?
    var onSkippedSegment: ((SkipSegment) -> Void)?

    private struct Graph {
        let engine: AVAudioEngine
        let source: AVAudioSourceNode
        let timePitch: AVAudioUnitTimePitch
        let limiter: AVAudioUnitEffect
    }

    private static let renderFormat = AVAudioFormat(standardFormatWithSampleRate: TimelineMapper.standard.sampleRateHz, channels: 2)!
    private static let rateRange: ClosedRange<Double> = 0.5...3.0

    private let mapper = TimelineMapper.standard
    private let ring = SPSCRingBuffer(capacityFrames: 1 << 17, tagCapacity: 4096)
    private let session = AudioSessionController()
    private var producer: PlaybackProducer!
    private var graph: Graph
    private var configurationObserver: (any NSObjectProtocol)?
    private var tickTask: Task<Void, Never>?

    private var isLoaded = false
    private var loadGeneration = 0
    private var config: EffectivePlaybackConfig?
    private var explicitSegments: [SkipSegment] = []
    private var durationFrames: Int64 = 0
    private var flushToken = 0
    private var pendingPositionFrame: Int64 = 0
    private var compressedFramesBaseline: Int64 = 0
    private var finished = false
    private var resumeAfterInterruption = false
    private var lastUnderrunCount = 0
    private var stalledTicks = 0
    private var volume: Float = 1
    private var errorMessage: String?

    init() {
        graph = Self.makeGraph(ring: ring)
        producer = PlaybackProducer(ring: ring) { [weak self] message in
            Task { @MainActor in self?.handleProducerError(message) }
        }
        observeConfigurationChanges()
        session.onInterruptionBegan = { [weak self] in self?.handleInterruptionBegan() }
        session.onInterruptionEnded = { [weak self] shouldResume in self?.handleInterruptionEnded(shouldResume: shouldResume) }
        session.onOutputDeviceLost = { [weak self] in self?.pause() }
        session.onMediaServicesReset = { [weak self] in self?.handleMediaServicesReset() }
        do {
            try session.configure()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    isolated deinit {
        tickTask?.cancel()
        graph.engine.stop()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    // MARK: AudioPlaybackEngineProtocol

    func load(
        fileURL: URL,
        startSeconds: Double,
        durationSeconds: Double,
        integratedLufs: Double?,
        config: EffectivePlaybackConfig,
        skipSegments: [SkipSegment]
    ) async throws {
        loadGeneration += 1
        let generation = loadGeneration
        halt()

        let source = try await LocalFileByteSource.open(fileURL)
        guard generation == loadGeneration else { throw CancellationError() }

        let lengthFrames = source.lengthFrames > 0 ? source.lengthFrames : mapper.frames(forSeconds: durationSeconds)
        durationFrames = lengthFrames
        self.config = config
        explicitSegments = skipSegments
        let startFrame = mapper.clamp(mapper.frames(forSeconds: startSeconds), lengthFrames: lengthFrames)
        flushToken += 1
        pendingPositionFrame = startFrame
        compressedFramesBaseline = ring.playedCompressedFrames
        finished = false
        errorMessage = nil
        isLoaded = true
        producer.load(
            PlaybackProducer.Item(
                source: source,
                lengthFrames: lengthFrames,
                segments: resolvedSegments(for: config),
                measuredLUFS: integratedLufs,
                config: config
            ),
            startFrame: startFrame,
            flushToken: flushToken
        )
        graph.timePitch.rate = Self.rate(for: config)
        graph.engine.prepare()
        publish()
    }

    func play() {
        guard isLoaded else { return }
        if finished {
            seek(to: 0, bypassSkipAtStart: false)
        }
        do {
            try session.activate()
            if !graph.engine.isRunning {
                try graph.engine.start()
            }
        } catch {
            errorMessage = error.localizedDescription
            publish()
            return
        }
        errorMessage = nil
        producer.setPlaying(true)
        snapshot.isPlaying = true
        stalledTicks = 0
        lastUnderrunCount = ring.underrunFrameCount
        startTicking()
        publish()
    }

    func pause() {
        guard snapshot.isPlaying else { return }
        graph.engine.pause()
        producer.setPlaying(false)
        stopTicking()
        snapshot.isPlaying = false
        publish()
    }

    func stop() {
        loadGeneration += 1
        halt()
        session.deactivate()
        isLoaded = false
        config = nil
        explicitSegments = []
        durationFrames = 0
        snapshot = AudioPlaybackSnapshot()
    }

    func seek(to seconds: Double, bypassSkipAtStart: Bool) {
        guard isLoaded else { return }
        let frame = mapper.clamp(mapper.frames(forSeconds: seconds), lengthFrames: durationFrames)
        flushToken += 1
        pendingPositionFrame = frame
        finished = false
        graph.timePitch.reset()
        producer.seek(to: frame, bypassSkipAtTarget: bypassSkipAtStart, flushToken: flushToken)
        publish()
    }

    func updateConfig(_ newConfig: EffectivePlaybackConfig) {
        guard isLoaded, let old = config else {
            config = newConfig
            return
        }
        config = newConfig
        graph.timePitch.rate = Self.rate(for: newConfig)
        let needsRestart = old.smartSpeed != newConfig.smartSpeed
            || old.voiceBoost != newConfig.voiceBoost
            || old.introSkipSeconds != newConfig.introSkipSeconds
            || old.outroSkipSeconds != newConfig.outroSkipSeconds
        if needsRestart {
            let frame = currentFrame()
            flushToken += 1
            pendingPositionFrame = frame
            producer.reconfigure(config: newConfig, segments: resolvedSegments(for: newConfig), at: frame, flushToken: flushToken)
        }
        publish()
    }

    func updateSkipSegments(_ skipSegments: [SkipSegment]) {
        guard isLoaded, let config, explicitSegments != skipSegments else {
            explicitSegments = skipSegments
            return
        }
        explicitSegments = skipSegments
        let frame = currentFrame()
        flushToken += 1
        pendingPositionFrame = frame
        producer.reconfigure(config: config, segments: resolvedSegments(for: config), at: frame, flushToken: flushToken)
        publish()
    }

    func setVolume(_ volume: Float) {
        self.volume = min(max(volume, 0), 1)
        graph.engine.mainMixerNode.outputVolume = self.volume
    }

    // MARK: Clock

    private func currentFrame() -> Int64 {
        ring.handledFlushToken >= flushToken ? ring.currentSourceFrame : pendingPositionFrame
    }

    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func stopTicking() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func tick() {
        guard isLoaded, snapshot.isPlaying else { return }
        let flushApplied = ring.handledFlushToken >= flushToken
        let consumed = ring.consumedFrames
        let dueSkips = flushApplied ? producer.takeDueSkips(consumedFrames: consumed) : []
        let endIndex = producer.endOfStreamOutputIndex

        let underruns = ring.underrunFrameCount
        stalledTicks = underruns != lastUnderrunCount && endIndex == nil ? stalledTicks + 1 : 0
        lastUnderrunCount = underruns

        if flushApplied, let endIndex, consumed >= endIndex {
            dueSkips.forEach { onSkippedSegment?($0) }
            finishItem()
            return
        }
        publish()
        dueSkips.forEach { onSkippedSegment?($0) }
    }

    private func finishItem() {
        finished = true
        graph.engine.pause()
        producer.setPlaying(false)
        stopTicking()
        snapshot.isPlaying = false
        publish(positionFrame: durationFrames)
        onDidFinishItem?()
    }

    private func publish(positionFrame: Int64? = nil) {
        guard isLoaded else { return }
        let frame = positionFrame ?? currentFrame()
        snapshot = AudioPlaybackSnapshot(
            isPlaying: snapshot.isPlaying,
            currentTimeSeconds: mapper.seconds(forFrames: min(frame, durationFrames)),
            durationSeconds: mapper.seconds(forFrames: durationFrames),
            effectiveRate: Double(graph.timePitch.rate),
            smartSpeedSavedSeconds: mapper.seconds(forFrames: ring.playedCompressedFrames - compressedFramesBaseline),
            voiceBoostGainDB: config?.voiceBoost == true ? producer.voiceBoostGainDB : 0,
            isStalled: snapshot.isPlaying && stalledTicks >= 2,
            errorMessage: errorMessage
        )
    }

    // MARK: Lifecycle

    /// Stops output and production without touching the session (used between items).
    private func halt() {
        stopTicking()
        graph.engine.pause()
        producer.unload()
        isLoaded = false
        snapshot.isPlaying = false
    }

    private func resolvedSegments(for config: EffectivePlaybackConfig) -> [SkipSegment] {
        SkipSegmentResolver.effectiveSegments(
            explicit: explicitSegments,
            introSkipSeconds: config.introSkipSeconds,
            outroSkipSeconds: config.outroSkipSeconds,
            durationSeconds: mapper.seconds(forFrames: durationFrames)
        )
    }

    private static func rate(for config: EffectivePlaybackConfig) -> Float {
        Float(min(max(config.speed, rateRange.lowerBound), rateRange.upperBound))
    }

    private func handleProducerError(_ message: String) {
        errorMessage = message
        pause()
        publish()
    }

    private func handleInterruptionBegan() {
        resumeAfterInterruption = snapshot.isPlaying
        pause()
    }

    private func handleInterruptionEnded(shouldResume: Bool) {
        defer { resumeAfterInterruption = false }
        if shouldResume && resumeAfterInterruption { play() }
    }

    /// Hardware format or route changed: the engine has stopped itself; reconnect the output and resume.
    private func handleConfigurationChange() {
        let engine = graph.engine
        do {
            try engine.connectNode(engine.mainMixerNode, to: engine.outputNode, format: engine.outputNode.outputFormat(forBus: 0))
        } catch {
            errorMessage = error.localizedDescription
        }
        guard snapshot.isPlaying else {
            engine.prepare()
            return
        }
        do {
            try engine.start()
        } catch {
            errorMessage = error.localizedDescription
            pause()
        }
    }

    /// Every AVAudio object is invalid after a media-services reset, so the graph is rebuilt from scratch.
    /// The ring and producer survive, so playback resumes at the same frame.
    private func handleMediaServicesReset() {
        let wasPlaying = snapshot.isPlaying
        stopTicking()
        producer.setPlaying(false)
        snapshot.isPlaying = false
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        graph = Self.makeGraph(ring: ring)
        graph.engine.mainMixerNode.outputVolume = volume
        if let config { graph.timePitch.rate = Self.rate(for: config) }
        observeConfigurationChanges()
        do {
            try session.configure()
        } catch {
            errorMessage = error.localizedDescription
        }
        if wasPlaying { play() } else { publish() }
    }

    private func observeConfigurationChanges() {
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: graph.engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        }
    }

    // MARK: Graph

    private static func makeGraph(ring: SPSCRingBuffer) -> Graph {
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: renderFormat, renderBlock: makeRenderBlock(ring: ring))
        let timePitch = AVAudioUnitTimePitch()
        let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        ))
        engine.attach(source)
        engine.attach(timePitch)
        engine.attach(limiter)
        do {
            try engine.connectNode(source, to: timePitch, format: renderFormat)
            try engine.connectNode(timePitch, to: limiter, format: renderFormat)
            try engine.connectNode(limiter, to: engine.mainMixerNode, format: renderFormat)
        } catch {
            // Fixed 44.1 kHz stereo Float32 between built-in nodes: failing here is a programming error.
            fatalError("Building the audio graph failed: \(error)")
        }
        return Graph(engine: engine, source: source, timePitch: timePitch, limiter: limiter)
    }

    /// Built outside the main actor so the block is not main-actor isolated (it runs on the real-time render
    /// thread). It only copies floats out of the ring: no allocation, locks, or retain/release — the ring is
    /// reached through an unretained reference that the engine keeps alive for the graph's lifetime.
    private nonisolated static func makeRenderBlock(ring: SPSCRingBuffer) -> AVAudioSourceNodeRenderBlock {
        let ringRef = Unmanaged.passUnretained(ring)
        return { isSilence, _, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let frames = Int(frameCount)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let read = ringRef._withUnsafeGuaranteedRef { $0.read(left: left, right: right, frameCount: frames) }
            if read < frames {
                (left + read).update(repeating: 0, count: frames - read)
                (right + read).update(repeating: 0, count: frames - read)
            }
            if read == 0 { isSilence.pointee = true }
            return noErr
        }
    }
}
