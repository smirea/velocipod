import Foundation
import Sentry
import SyncEngine

/// The app's only use of Sentry. Until `start` runs the SDK ignores every call, so callers never check whether
/// reporting is on.
enum Telemetry {
    /// First thing at launch, so a crash during the rest of launch is still reported. Crash capture is on by default.
    static func start() {
        #if !DEBUG && !targetEnvironment(simulator)
        guard let dsn = AppEnvironment.sentryDSN, !isTestRun else { return }
        SentrySDK.start { options in
            options.dsn = dsn
            // Report 0.5 s UI stalls, not only the SDK's 2 s default.
            options.appHangTimeoutInterval = 0.5
            // Single-user app: trace and profile every session; keep Session Replay off so main isn't snapshotted.
            options.tracesSampleRate = 1
            options.configureProfiling = {
                $0.sessionSampleRate = 1
                $0.lifecycle = .trace
                $0.profileAppStarts = true
            }
            options.attachScreenshot = true
            options.attachViewHierarchy = true
            options.environment = "production"
        }
        #endif
    }

    private static var isTestRun: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    /// Warns once per distinct sync failure and per refused write while the app runs.
    @MainActor static func watch(_ client: SyncClient) {
        #if !DEBUG && !targetEnvironment(simulator)
        Task { @MainActor in
            var reported = Set<String>()
            for await (status, rejected) in Observations({ (client.status, client.rejected) }) {
                switch status {
                case let .failed(reason) where reported.insert("failed \(reason)").inserted:
                    warn("Sync failed: \(reason)", extras: ["reason": reason])
                case .unauthorized where reported.insert("unauthorized").inserted:
                    warn("Sync unauthorized: the server refused the owner token", extras: [:])
                default:
                    break
                }
                for write in rejected where reported.insert("rejected \(write.table) \(write.id) \(write.reason)").inserted {
                    warn(
                        "Sync rejected a write to \(write.table)",
                        extras: ["table": write.table, "id": write.id, "reason": write.reason]
                    )
                }
            }
        }
        #endif
    }

    private static func warn(_ message: String, extras: [String: Any]) {
        SentrySDK.capture(message: message) { scope in
            scope.setLevel(.warning)
            scope.setExtras(extras)
        }
    }
}
