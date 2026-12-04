import SwiftUI

enum Theme {
    static let background = Color(.systemBackground)
    static let surface = Color(.secondarySystemGroupedBackground)
    static let surfaceRaised = Color(.tertiarySystemGroupedBackground)
    static let separator = Color(.separator).opacity(0.35)

    static let textPrimary = Color(.label)
    static let textSecondary = Color(.secondaryLabel)
    static let textTertiary = Color(.tertiaryLabel)
    static let onAccent = Color.white

    /// Overcast-inspired warm orange accent.
    static let accent = Color(hex: 0xFC7E0F)
    static let audiobookAccent = Color(hex: 0xF5A623)
    static let podcastAccent = Color(hex: 0xFC7E0F)
    static let smartSpeed = Color(hex: 0x34C759)
    static let voiceBoost = Color(hex: 0x0A84FF)
    static let adSkip = Color(hex: 0xBF5AF2)
    static let destructive = Color(hex: 0xFF453A)
    static let warning = Color(hex: 0xFF9F0A)
    static let success = Color(hex: 0x30D158)

    static let cornerRadius: CGFloat = 16
    static let smallCornerRadius: CGFloat = 10
    static let tinyCornerRadius: CGFloat = 6
    static let margin: CGFloat = 16

    static func playlistColor(_ name: String) -> Color {
        switch name.lowercased() {
        case "orange": Color(hex: 0xFC7E0F)
        case "blue": Color(hex: 0x0A84FF)
        case "green": Color(hex: 0x30D158)
        case "purple": Color(hex: 0xBF5AF2)
        case "pink": Color(hex: 0xFF375F)
        case "teal": Color(hex: 0x40C8E0)
        case "yellow": Color(hex: 0xFFD60A)
        case "red": Color(hex: 0xFF453A)
        case "indigo": Color(hex: 0x5E5CE6)
        default: accent
        }
    }
}

enum AppFont {
    static let sectionTitle = Font.system(.title3, design: .rounded, weight: .bold)
    static let listTitle = Font.system(.headline, design: .default, weight: .semibold)
    static let rowTitle = Font.system(.subheadline, design: .default, weight: .semibold)
    static let rowDetail = Font.system(.caption, design: .default, weight: .regular)
    static let chip = Font.system(.footnote, design: .rounded, weight: .semibold)
    static let badge = Font.system(.caption2, design: .rounded, weight: .bold)
    static let time = Font.system(.caption, design: .monospaced, weight: .medium).monospacedDigit()
    static let timerLarge = Font.system(.title3, design: .rounded, weight: .semibold).monospacedDigit()
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

extension View {
    /// Media that can't play right now (offline and not downloaded) stays visible but reads as unavailable.
    func unavailable(_ isUnavailable: Bool) -> some View {
        saturation(isUnavailable ? 0 : 1)
            .opacity(isUnavailable ? 0.4 : 1)
            .accessibilityValue(isUnavailable ? "Not downloaded, unavailable offline" : "")
    }
}
