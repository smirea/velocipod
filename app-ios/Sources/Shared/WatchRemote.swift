import Foundation

// Compiled into both the iPhone app and the watch app, the two ends of the WatchConnectivity link.

enum SleepTimerOption: Codable, Equatable, Hashable, Sendable {
    case off
    case minutes(Int)
    case endOfChapter
    case endOfItem

    static let choices: [SleepTimerOption] = [
        .off, .minutes(5), .minutes(15), .minutes(30), .minutes(45), .minutes(60), .endOfChapter, .endOfItem,
    ]

    var label: String {
        switch self {
        case .off: "Off"
        case .minutes(let m): "\(m) min"
        case .endOfChapter: "End of Chapter"
        case .endOfItem: "End of Episode / Book"
        }
    }
}

/// The iPhone player as the watch shows it. The phone sends a new one when anything but the advancing position
/// changes, or when the position drifts from what `position(at:)` extrapolates, so the watch animates time locally.
struct WatchNowPlaying: Codable, Equatable, Sendable {
    struct Chapter: Codable, Equatable, Sendable {
        var title: String
        var startSeconds: Double
        var endSeconds: Double
    }

    var itemId: String
    var isAudiobook: Bool
    var title: String
    var subtitle: String
    var chapters: [Chapter]
    var positionSeconds: Double
    var durationSeconds: Double
    var isPlaying: Bool
    var speed: Double
    var smartSpeed: Bool
    var voiceBoost: Bool
    var skipBackSeconds: Int
    var skipForwardSeconds: Int
    var sleepTimer: SleepTimerOption
    var sleepTimerEndsAt: Date?
    var hasArtwork: Bool
    var sentAt: Date

    /// Extrapolates at the chosen speed. Smart Speed runs content faster than that, and the phone corrects the drift.
    func position(at date: Date) -> Double {
        guard isPlaying else { return positionSeconds }
        return min(durationSeconds, positionSeconds + max(0, date.timeIntervalSince(sentAt)) * speed)
    }

    func activeChapterIndex(at position: Double) -> Int? {
        guard !chapters.isEmpty else { return nil }
        return chapters.lastIndex { position >= $0.startSeconds - 0.1 } ?? 0
    }

    /// The same state with its time-varying fields cleared, for deciding whether anything else changed.
    var withoutClock: WatchNowPlaying {
        var copy = self
        copy.positionSeconds = 0
        copy.sentAt = .distantPast
        copy.sleepTimerEndsAt = nil
        return copy
    }
}

struct WatchState: Codable, Sendable {
    var nowPlaying: WatchNowPlaying?
}

enum WatchCommand: Codable, Sendable {
    case togglePlayPause
    case skipBack
    case skipForward
    case seek(Double)
    case setSpeed(Double)
    case setSmartSpeed(Bool)
    case setVoiceBoost(Bool)
    case setSleepTimer(SleepTimerOption)

    /// The iPhone's Effects pane uses the same range and step.
    static let speedRange = 0.5...3.0
    static let speedStep = 0.05

    static func steppedSpeed(_ value: Double) -> Double {
        min(speedRange.upperBound, max(speedRange.lowerBound, (value * 20).rounded() / 20))
    }
}

/// WatchConnectivity dictionary keys. Payloads travel as JSON `Data`, so both ends decode the Codable types above.
enum WatchMessage {
    /// Phone to watch, in the application context, live messages, and replies: a `WatchState`.
    static let state = "state"
    /// Watch to phone: a `WatchCommand`, replied to with the resulting `state`.
    static let command = "command"
    /// Watch to phone: asks for the current `state`.
    static let refresh = "refresh"
    /// Watch to phone: an item id, replied to with that item's artwork as JPEG `Data` under the same key.
    static let artwork = "artwork"

    static func encode(_ state: WatchState) -> Data? {
        try? JSONEncoder().encode(state)
    }

    static func decodeState(_ message: [String: Any]) -> WatchState? {
        guard let data = message[state] as? Data else { return nil }
        return try? JSONDecoder().decode(WatchState.self, from: data)
    }
}
