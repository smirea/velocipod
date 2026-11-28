import BackgroundTasks
import Foundation
import os

@MainActor
enum BackgroundTaskScheduler {
    nonisolated static let refreshIdentifier = "com.stefan.velocipod.refresh"
    nonisolated static let maintenanceIdentifier = "com.stefan.velocipod.maintenance"
    nonisolated private static let log = Logger(subsystem: "com.stefan.velocipod", category: "background")

    nonisolated static func register(store: LocalStore, downloads: DownloadCenter) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshIdentifier, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else { return }
            nonisolated(unsafe) let bgTask = refreshTask
            Task { @MainActor in
                scheduleNextRefresh()
                let work = Task {
                    await store.client.sync()
                    await downloads.runStorageMaintenance()
                }
                bgTask.expirationHandler = { work.cancel() }
                await work.value
                bgTask.setTaskCompleted(success: !work.isCancelled)
            }
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: maintenanceIdentifier, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else { return }
            nonisolated(unsafe) let bgTask = processingTask
            Task { @MainActor in
                scheduleNextMaintenance()
                let work = Task {
                    await downloads.runStorageMaintenance()
                }
                bgTask.expirationHandler = { work.cancel() }
                await work.value
                bgTask.setTaskCompleted(success: !work.isCancelled)
            }
        }
    }

    static func scheduleNextRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        BGTaskScheduler.shared.submitTaskRequest(request) { error in
            if let error {
                log.debug("Could not schedule BGAppRefreshTask: \(String(describing: error))")
            }
        }
    }

    static func scheduleNextMaintenance() {
        let request = BGProcessingTaskRequest(identifier: maintenanceIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 2 * 60 * 60)
        BGTaskScheduler.shared.submitTaskRequest(request) { error in
            if let error {
                log.debug("Could not schedule BGProcessingTask: \(String(describing: error))")
            }
        }
    }
}
