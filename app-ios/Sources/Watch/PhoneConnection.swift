import Foundation
import Observation
import os
import UIKit
import WatchConnectivity

/// The watch's view of the iPhone player: the last state the phone sent, and the commands that change it.
@MainActor @Observable
final class PhoneConnection: NSObject {
    nonisolated static let log = Logger(subsystem: "com.stefan.velocipod.watchkitapp", category: "connection")

    private(set) var nowPlaying: WatchNowPlaying?
    private(set) var artwork: (itemId: String, image: UIImage)?
    private(set) var isReachable = false
    private(set) var hasHeardFromPhone = false

    /// What the phone last said, restored when a command fails after the watch showed its result early.
    @ObservationIgnored private var phoneState: WatchNowPlaying?
    @ObservationIgnored private var requestedArtworkFor: String?

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func refresh() {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        WCSession.default.sendMessage([WatchMessage.refresh: true]) { @Sendable reply in
            let state = WatchMessage.decodeState(reply)
            Task { @MainActor in if let state { self.receive(state) } }
        } errorHandler: { @Sendable error in
            PhoneConnection.log.debug("Refresh failed: \(String(describing: error))")
        }
    }

    func send(_ command: WatchCommand) {
        guard let data = try? JSONEncoder().encode(command) else { return }
        showEarly(command)
        WCSession.default.sendMessage([WatchMessage.command: data]) { @Sendable reply in
            let state = WatchMessage.decodeState(reply)
            Task { @MainActor in if let state { self.receive(state) } }
        } errorHandler: { @Sendable error in
            PhoneConnection.log.error("Command failed: \(String(describing: error))")
            Task { @MainActor in self.nowPlaying = self.phoneState }
        }
    }

    /// Shows a command's effect before the phone confirms it, so buttons respond at once over a slow link.
    private func showEarly(_ command: WatchCommand) {
        guard var state = nowPlaying else { return }
        let now = Date.now
        state.positionSeconds = state.position(at: now)
        state.sentAt = now
        switch command {
        case .togglePlayPause: state.isPlaying.toggle()
        case .skipBack: state.positionSeconds = max(0, state.positionSeconds - Double(state.skipBackSeconds))
        case .skipForward:
            state.positionSeconds = min(state.durationSeconds, state.positionSeconds + Double(state.skipForwardSeconds))
        case .seek(let seconds): state.positionSeconds = seconds
        case .setSpeed(let speed): state.speed = WatchCommand.steppedSpeed(speed)
        case .setSmartSpeed(let enabled): state.smartSpeed = enabled
        case .setVoiceBoost(let enabled): state.voiceBoost = enabled
        case .setSleepTimer(let option):
            state.sleepTimer = option
            if case .minutes(let minutes) = option {
                state.sleepTimerEndsAt = now.addingTimeInterval(Double(minutes * 60))
            } else {
                state.sleepTimerEndsAt = nil
            }
        }
        nowPlaying = state
    }

    private func receive(_ state: WatchState) {
        // Context updates and live messages can arrive out of order; the phone's clock orders them.
        if let incoming = state.nowPlaying?.sentAt, let current = phoneState?.sentAt, incoming < current { return }
        phoneState = state.nowPlaying
        nowPlaying = state.nowPlaying
        hasHeardFromPhone = true
        requestArtworkIfNeeded()
    }

    private func requestArtworkIfNeeded() {
        guard let state = nowPlaying, state.hasArtwork, artwork?.itemId != state.itemId,
              requestedArtworkFor != state.itemId, WCSession.default.isReachable else { return }
        let itemId = state.itemId
        requestedArtworkFor = itemId
        WCSession.default.sendMessage([WatchMessage.artwork: itemId]) { @Sendable reply in
            let data = reply[WatchMessage.artwork] as? Data
            Task { @MainActor in
                if let data, let image = UIImage(data: data) {
                    self.artwork = (itemId, image)
                } else {
                    self.requestedArtworkFor = nil
                }
            }
        } errorHandler: { @Sendable _ in
            Task { @MainActor in self.requestedArtworkFor = nil }
        }
    }

    private func updateReachability(_ reachable: Bool) {
        isReachable = reachable
        if reachable {
            refresh()
            requestArtworkIfNeeded()
        }
    }
}

extension PhoneConnection: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: (any Error)?) {
        if let error { Self.log.error("Activation failed: \(String(describing: error))") }
        let context = WatchMessage.decodeState(session.receivedApplicationContext)
        let reachable = session.isReachable
        Task { @MainActor in
            if let context { self.receive(context) }
            self.updateReachability(reachable)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in self.updateReachability(reachable) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        guard let state = WatchMessage.decodeState(applicationContext) else { return }
        Task { @MainActor in self.receive(state) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let state = WatchMessage.decodeState(message) else { return }
        Task { @MainActor in self.receive(state) }
    }
}
