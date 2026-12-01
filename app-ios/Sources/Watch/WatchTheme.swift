import SwiftUI

enum WatchTheme {
    static let accent = Color(red: 0.988, green: 0.494, blue: 0.059)
    static let audiobookAccent = Color(red: 0.961, green: 0.651, blue: 0.137)
    static let smartSpeed = Color(red: 0.204, green: 0.780, blue: 0.349)
    static let voiceBoost = Color(red: 0.039, green: 0.518, blue: 1)
}

enum WatchFormat {
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    static func speed(_ rate: Double) -> String {
        let hundredths = Int((rate * 100).rounded())
        return hundredths % 10 == 0
            ? String(format: "%.1f×", Double(hundredths) / 100)
            : String(format: "%.2f×", Double(hundredths) / 100)
    }
}
