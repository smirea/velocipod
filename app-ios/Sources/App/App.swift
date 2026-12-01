import Feedback
import SwiftUI
import UIKit

@MainActor
final class VelocipodAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        DownloadCenter.backgroundCompletionHandlers[identifier] = completionHandler
    }
}

@main
struct VelocipodApp: App {
    @UIApplicationDelegateAdaptor(VelocipodAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var store: LocalStore
    @State private var downloadCenter: DownloadCenter
    @State private var audioEngine: VelocipodAudioEngine
    @State private var playerSession: PlayerSession
    @State private var watchBridge: WatchBridge

    init() {
        Telemetry.start()
        let store = LocalStore()
        Telemetry.watch(store.client)
        let downloadCenter = DownloadCenter(store: store)
        let audioEngine = VelocipodAudioEngine()
        let playerSession = PlayerSession(store: store, engine: audioEngine, downloads: downloadCenter)
        playerSession.restoreLastPlayed()
        let watchBridge = WatchBridge(player: playerSession, store: store)
        watchBridge.start()

        downloadCenter.activeMediaIdProvider = { [weak playerSession] in playerSession?.activeMediaId }
        downloadCenter.start()

        BackgroundTaskScheduler.register(store: store, downloads: downloadCenter)
        BackgroundTaskScheduler.scheduleNextRefresh()
        BackgroundTaskScheduler.scheduleNextMaintenance()

        _store = State(initialValue: store)
        _downloadCenter = State(initialValue: downloadCenter)
        _audioEngine = State(initialValue: audioEngine)
        _playerSession = State(initialValue: playerSession)
        _watchBridge = State(initialValue: watchBridge)

        // Seed Feedback's initial ProcrastiMate project to a/VelociPod on first launch.
        if UserDefaults.standard.string(forKey: "feedback.procrastimate.project") == nil,
           let projectId = AppEnvironment.procrastimateProjectID {
            UserDefaults.standard.set(projectId, forKey: "feedback.procrastimate.project")
        }

        Feedback.enable()
        Feedback.pinned = ["ProcrastiMate"]
        Feedback.webhooks = [
            FeedbackWebhook(
                name: "GitHub Issue",
                url: AppEnvironment.apiURL.appending(path: "api/feedback"),
                image: Feedback.githubIcon,
                headers: ["Authorization": "Bearer \(AppEnvironment.ownerToken)"]
            ),
        ]
        Feedback.context("Sync") {
            let pos = store.syncPosition
            return (
                api: AppEnvironment.apiURL.absoluteString,
                pendingWrites: store.pendingWrites,
                cursor: pos.cursor,
                space: pos.space
            )
        }
        Feedback.context("Player") {
            (
                activeId: playerSession.currentItem?.id ?? "none",
                title: playerSession.currentItem?.title ?? "none",
                isPlaying: playerSession.snapshot.isPlaying,
                positionSeconds: Int(playerSession.snapshot.currentTimeSeconds.rounded()),
                effectiveRate: playerSession.snapshot.effectiveRate,
                smartSpeedSavedSeconds: Int(playerSession.snapshot.smartSpeedSavedSeconds.rounded()),
                voiceBoostGainDB: playerSession.snapshot.voiceBoostGainDB
            )
        }
        Feedback.context("Storage") {
            (
                onWiFi: downloadCenter.onWiFi,
                activeDownloads: downloadCenter.activeProgress.count,
                availableDiskMB: Int(downloadCenter.availableDiskBytes / (1024 * 1024)),
                usedMB: Int((downloadCenter.lastPlan?.totalUsedBytes ?? 0) / (1024 * 1024))
            )
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(session: playerSession, downloadCenter: downloadCenter)
                .environment(store)
                .environment(playerSession)
                .environment(downloadCenter)
                .tint(Theme.accent)
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .background:
                        playerSession.handleSceneDidEnterBackground()
                        BackgroundTaskScheduler.scheduleNextRefresh()
                        BackgroundTaskScheduler.scheduleNextMaintenance()
                    case .active:
                        Task { await store.client.sync() }
                    default:
                        break
                    }
                }
        }
    }
}
