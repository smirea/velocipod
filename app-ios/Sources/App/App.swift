import Feedback
import SwiftUI

@main
struct VelocipodApp: App {
    @State private var store: LocalStore

    init() {
        let store = LocalStore()
        _store = State(initialValue: store)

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
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .tint(Theme.accent)
        }
    }
}
