import Feedback
import SwiftUI

enum AppTab: String, Hashable {
    case listen
    case podcasts
    case audiobooks
    case settings
}

struct RootView: View {
    @State private var selectedTab: AppTab = .listen

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Listen", systemImage: "headphones", value: .listen) {
                NavigationStack {
                    ContentUnavailableView("Velocipod", systemImage: "headphones", description: Text("Initializing library…"))
                        .screenTitle("Listen")
                }
            }
            Tab("Podcasts", systemImage: "dot.radiowaves.left.and.right", value: .podcasts) {
                NavigationStack {
                    ContentUnavailableView("Podcasts", systemImage: "dot.radiowaves.left.and.right")
                        .screenTitle("Podcasts")
                }
            }
            Tab("Audiobooks", systemImage: "book.closed", value: .audiobooks) {
                NavigationStack {
                    ContentUnavailableView("Audiobooks", systemImage: "book.closed")
                        .screenTitle("Audiobooks")
                }
            }
            Tab("Settings", systemImage: "gearshape", value: .settings) {
                NavigationStack {
                    ContentUnavailableView("Settings", systemImage: "gearshape")
                        .screenTitle("Settings")
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .feedback(self)
    }
}
