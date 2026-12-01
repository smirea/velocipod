import Foundation
import Observation
import os
import UIKit
import WatchConnectivity

/// Mirrors `PlayerSession` to the watch app and runs the watch's commands on it.
@MainActor
final class WatchBridge: NSObject {
    nonisolated static let log = Logger(subsystem: "com.stefan.velocipod", category: "watch")

    /// Further than this between the watch's extrapolated position and the real one sends a correction.
    private static let maxDriftSeconds = 2.0

    private let player: PlayerSession
    private let store: LocalStore
    private var hasSent = false
    private var lastSent: WatchNowPlaying?

    init(player: PlayerSession, store: LocalStore) {
        self.player = player
        self.store = store
    }

    func start() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        observePlayer()
    }

    private func observePlayer() {
        withObservationTracking {
            _ = (
                player.currentItem, player.snapshot, player.sleepTimer, player.sleepTimerRemainingSeconds,
                player.skipBackSeconds, player.skipForwardSeconds, player.nowPlayingArtwork
            )
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.publish()
                self?.observePlayer()
            }
        }
    }

    private var canReachWatch: Bool {
        let session = WCSession.default
        return session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
    }

    private func publish(force: Bool = false) {
        guard canReachWatch else { return }
        let state = currentState()
        guard force || needsSend(state) else { return }
        remember(state)
        guard let data = WatchMessage.encode(WatchState(nowPlaying: state)) else { return }
        do {
            try WCSession.default.updateApplicationContext([WatchMessage.state: data])
        } catch {
            Self.log.error("Watch context update failed: \(String(describing: error))")
        }
        if WCSession.default.isReachable {
            WCSession.default.sendMessage([WatchMessage.state: data], replyHandler: nil) { @Sendable error in
                WatchBridge.log.debug("Watch message failed: \(String(describing: error))")
            }
        }
    }

    private func remember(_ state: WatchNowPlaying?) {
        hasSent = true
        lastSent = state
    }

    private func needsSend(_ state: WatchNowPlaying?) -> Bool {
        guard hasSent else { return true }
        guard let state, let previous = lastSent else { return (state == nil) != (lastSent == nil) }
        if state.withoutClock != previous.withoutClock { return true }
        if abs(state.positionSeconds - previous.position(at: state.sentAt)) > Self.maxDriftSeconds { return true }
        switch (state.sleepTimerEndsAt, previous.sleepTimerEndsAt) {
        case (nil, nil): return false
        case (let a?, let b?): return abs(a.timeIntervalSince(b)) > Self.maxDriftSeconds
        default: return true
        }
    }

    private func currentState() -> WatchNowPlaying? {
        guard let item = player.currentItem else { return nil }
        let snapshot = player.snapshot
        let config = item.effectiveConfig
        let now = Date.now
        return WatchNowPlaying(
            itemId: item.id,
            isAudiobook: item.mediaKind == .audiobook,
            title: item.title,
            subtitle: item.author.isEmpty ? item.subtitle : item.author,
            chapters: item.chapters.map {
                .init(title: $0.title, startSeconds: $0.startSeconds, endSeconds: $0.endSeconds)
            },
            positionSeconds: snapshot.currentTimeSeconds,
            durationSeconds: snapshot.durationSeconds > 0 ? snapshot.durationSeconds : item.durationSeconds,
            isPlaying: snapshot.isPlaying,
            speed: config.speed,
            smartSpeed: config.smartSpeed != .off,
            voiceBoost: config.voiceBoost,
            skipBackSeconds: player.skipBackSeconds,
            skipForwardSeconds: player.skipForwardSeconds,
            sleepTimer: player.sleepTimer,
            sleepTimerEndsAt: player.sleepTimerRemainingSeconds.map { now.addingTimeInterval($0) },
            hasArtwork: player.nowPlayingArtwork != nil,
            sentAt: now
        )
    }

    private func run(_ command: WatchCommand) {
        switch command {
        case .togglePlayPause: player.togglePlayPause()
        case .skipBack: player.skipBackward()
        case .skipForward: player.skipForward()
        case .seek(let seconds): player.seek(to: seconds, recordUndo: true)
        case .setSpeed(let speed):
            updateConfig(.speed) { $0.speed = WatchCommand.steppedSpeed(speed) }
        case .setSmartSpeed(let enabled):
            let strength = enabled ? smartSpeedStrengthWhenOn() : .off
            updateConfig(.smartSpeed) { $0.smartSpeed = strength }
        case .setVoiceBoost(let enabled):
            updateConfig(.voiceBoost) { $0.voiceBoost = enabled }
        case .setSleepTimer(let option): player.setSleepTimer(option)
        }
    }

    private func updateConfig(_ field: PlayerSession.ConfigField, _ change: (inout EffectivePlaybackConfig) -> Void) {
        guard var config = player.currentItem?.effectiveConfig else { return }
        change(&config)
        player.applyLiveConfig(config, changed: field, persistScope: .item)
    }

    /// The watch's Smart Speed button is on/off, so turning it on uses the strength set for this kind of media in
    /// Settings, or Normal when that is Off.
    private func smartSpeedStrengthWhenOn() -> SmartSpeedAnalyzer.Strength {
        let playback = ((try? store.readBlocking { try AppSettings.current.fetch($0) }) ?? AppSettings()).playback
        let preferred = player.currentItem?.mediaKind == .audiobook ? playback.audiobookSmartSpeed : playback.podcastSmartSpeed
        return preferred == .off ? .normal : preferred
    }

    private func artworkJPEG(for itemId: String) -> Data? {
        guard player.currentItem?.id == itemId, let image = player.nowPlayingArtwork else { return nil }
        let side: CGFloat = 240
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = max(side / max(1, image.size.width), side / max(1, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
        return resized.jpegData(compressionQuality: 0.75)
    }

    private func reply(for request: WatchRequest) -> [String: Any] {
        switch request {
        case .command(let command):
            run(command)
            publish(force: true)
        case .refresh:
            publish(force: true)
        case .artwork(let itemId):
            return artworkJPEG(for: itemId).map { [WatchMessage.artwork: $0] } ?? [:]
        }
        let state = currentState()
        remember(state)
        return WatchMessage.encode(WatchState(nowPlaying: state)).map { [WatchMessage.state: $0] } ?? [:]
    }
}

private enum WatchRequest: Sendable {
    case command(WatchCommand)
    case refresh
    case artwork(String)

    init?(_ message: [String: Any]) {
        if let data = message[WatchMessage.command] as? Data {
            guard let command = try? JSONDecoder().decode(WatchCommand.self, from: data) else { return nil }
            self = .command(command)
        } else if let itemId = message[WatchMessage.artwork] as? String {
            self = .artwork(itemId)
        } else if message[WatchMessage.refresh] != nil {
            self = .refresh
        } else {
            return nil
        }
    }
}

/// WatchConnectivity hands over its reply closure on its own queue; it is safe to call from the main actor.
private struct ReplyHandler: @unchecked Sendable {
    let send: ([String: Any]) -> Void
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: (any Error)?) {
        if let error { Self.log.error("Watch session activation failed: \(String(describing: error))") }
        Task { @MainActor in self.publish(force: true) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Switching to another paired watch deactivates the session; activating again connects to the new one.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.publish(force: true) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.publish(force: true) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let request = WatchRequest(message) else { return }
        Task { @MainActor in _ = self.reply(for: request) }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let handler = ReplyHandler(send: replyHandler)
        guard let request = WatchRequest(message) else {
            handler.send([:])
            return
        }
        Task { @MainActor in handler.send(self.reply(for: request)) }
    }
}
