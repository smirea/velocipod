import SwiftUI

@main
struct VelocipodWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var connection: PhoneConnection

    init() {
        let connection = PhoneConnection()
        connection.activate()
        _connection = State(initialValue: connection)
    }

    var body: some Scene {
        WindowGroup {
            WatchRootView()
                .environment(connection)
                .tint(WatchTheme.accent)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { connection.refresh() }
                }
        }
    }
}
