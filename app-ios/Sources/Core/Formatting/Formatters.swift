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
        guard !raw.isEmpty else { return "" }
        var text = raw
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</(p|div|li|h[1-6]|blockquote)>"#, with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)<li[^>]*>"#, with: "• ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
            ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        // Decode numeric HTML character references (&#8217;, &#x2019;, etc.).
        if let regex = try? NSRegularExpression(pattern: #"&#(?:x([0-9a-fA-F]+)|(\d+));"#) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let code: UInt32? = if match.range(at: 1).location != NSNotFound {
                    UInt32(ns.substring(with: match.range(at: 1)), radix: 16)
                } else if match.range(at: 2).location != NSNotFound {
                    UInt32(ns.substring(with: match.range(at: 2)), radix: 10)
                } else {
                    nil
                }
                if let code, let scalar = UnicodeScalar(code) {
                    text = (text as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        text = text.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
