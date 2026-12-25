import Foundation

enum Formatters {
    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    static func remaining(_ seconds: Double, rate: Double = 1.0) -> String {
        let effectiveRate = max(0.5, rate)
        let adjusted = max(0, seconds / effectiveRate)
        let totalMinutes = Int((adjusted / 60).rounded(.up))
        if totalMinutes < 1 { return "<1m left" }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 { return "\(hours)h \(minutes)m left" }
        if hours > 0 { return "\(hours)h left" }
        return "\(minutes)m left"
    }

    static func duration(_ seconds: Double) -> String {
        let totalMinutes = max(0, Int((seconds / 60).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 { return "\(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h" }
        return "\(max(1, minutes))m"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
    }

    /// For the storage budgets and floors, which are binary multiples labelled as whole GB or TB.
    static func gigabytes(_ bytes: Int64) -> String {
        if bytes >= 1_099_511_627_776 {
            let tb = Double(bytes) / 1_099_511_627_776
            return "\(tb.formatted(.number.precision(.fractionLength(0...1)))) TB"
        }
        let gb = Double(bytes) / 1_073_741_824
        return "\(gb.formatted(.number.precision(.fractionLength(0...1)))) GB"
    }

    static func speed(_ rate: Double) -> String {
        let hundredths = Int((rate * 100).rounded())
        let value = Double(hundredths) / 100.0
        if hundredths % 10 == 0 {
            return String(format: "%.1f×", value)
        }
        return String(format: "%.2f×", value)
    }

    static func timeSaved(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let remMin = minutes % 60
        return remMin > 0 ? "\(hours)h \(remMin)m" : "\(hours)h"
    }

    /// Converts sanitized RSS HTML show notes into readable plain paragraphs without spawning WebKit.
    static func showNotes(_ raw: String) -> String {
        ShowNotesParser.plainText(raw)
    }
}
