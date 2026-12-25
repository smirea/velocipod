import Foundation

enum MediaKind: String, Codable, Hashable, Sendable, CaseIterable {
    case audiobook
    case episode
}

enum CellularPolicy: String, Codable, Hashable, Sendable, CaseIterable {
    case inherit
    case allow
    case wifiOnly

    var label: String {
        switch self {
        case .inherit: "Global Default"
        case .allow: "Allow Cellular"
        case .wifiOnly: "Wi-Fi Only"
        }
    }
}

enum DownloadPriority: Int, Codable, Hashable, Sendable, Comparable, CaseIterable {
    case low = 0
    case normal = 1
    case high = 2
    case urgent = 3

    static func < (lhs: DownloadPriority, rhs: DownloadPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var label: String {
        switch self {
        case .low: "Low"
        case .normal: "Normal"
        case .high: "High"
        case .urgent: "Urgent"
        }
    }
}

enum AutoDeletePolicy: String, Codable, Hashable, Sendable, CaseIterable {
    case immediately
    case after24Hours
    case manual

    var label: String {
        switch self {
        case .immediately: "When Completed"
        case .after24Hours: "After 24 Hours"
        case .manual: "Manually"
        }
    }
}

enum EpisodeKeepLimit: Int, Codable, Hashable, Sendable, CaseIterable {
    case all = 0
    case one = 1
    case two = 2
    case three = 3
    case five = 5
    case ten = 10
    case twenty = 20

    var label: String {
        self == .all ? "All Unplayed" : "\(rawValue) Latest"
    }
}

enum RecentEpisodeWindow: String, Codable, Hashable, Sendable, CaseIterable {
    case oneWeek
    case twoWeeks
    case oneMonth
    case threeMonths
    case sixMonths
    case oneYear

    var label: String {
        switch self {
        case .oneWeek: "Past Week"
        case .twoWeeks: "Past 2 Weeks"
        case .oneMonth: "Past Month"
        case .threeMonths: "Past 3 Months"
        case .sixMonths: "Past 6 Months"
        case .oneYear: "Past Year"
        }
    }

    var olderLabel: String {
        switch self {
        case .oneWeek: "Older than 1 week"
        case .twoWeeks: "Older than 2 weeks"
        case .oneMonth: "Older than 1 month"
        case .threeMonths: "Older than 3 months"
        case .sixMonths: "Older than 6 months"
        case .oneYear: "Older than 1 year"
        }
    }

    func cutoff(from now: Date, calendar: Calendar = .current) -> Date {
        let offset: DateComponents = switch self {
        case .oneWeek: DateComponents(day: -7)
        case .twoWeeks: DateComponents(day: -14)
        case .oneMonth: DateComponents(month: -1)
        case .threeMonths: DateComponents(month: -3)
        case .sixMonths: DateComponents(month: -6)
        case .oneYear: DateComponents(year: -1)
        }
        return calendar.date(byAdding: offset, to: now) ?? now
    }
}

enum PodcastSortOrder: String, Codable, Hashable, Sendable, CaseIterable {
    case newestFirst
    case oldestFirst

    var label: String {
        switch self {
        case .newestFirst: "Newest to Oldest"
        case .oldestFirst: "Oldest to Newest"
        }
    }
}

enum PlaylistKind: String, Codable, Hashable, Sendable {
    case queue
    case smart
}

enum PlaylistSortOrder: String, Codable, Hashable, Sendable, CaseIterable {
    case newest
    case oldest
    case manual
    case shortest
    case longest

    var label: String {
        switch self {
        case .newest: "Newest First"
        case .oldest: "Oldest First"
        case .manual: "Manual Order"
        case .shortest: "Shortest First"
        case .longest: "Longest First"
        }
    }
}

struct PodcastOverrides: Codable, Hashable, Sendable {
    var speed: Double?
    var smartSpeed: SmartSpeedAnalyzer.Strength?
    var voiceBoost: Bool?
    var adSkipping: Bool?
    var autoDownload: Bool?
    var keepLimit: EpisodeKeepLimit?
    var autoDeletePlayed: AutoDeletePolicy?
    var cellularOverride: CellularPolicy = .inherit
    var introSkipSeconds: Double = 0
    var outroSkipSeconds: Double = 0
    var priority: DownloadPriority = .normal
    var sortOrder: PodcastSortOrder = .newestFirst
    var notificationsEnabled: Bool = false
}

struct MediaOverrides: Codable, Hashable, Sendable {
    var speed: Double?
    var smartSpeed: SmartSpeedAnalyzer.Strength?
    var voiceBoost: Bool?
    var cellularOverride: CellularPolicy = .inherit
    var priority: DownloadPriority = .normal
}

struct PlaylistRules: Codable, Hashable, Sendable {
    var includedPodcastIds: [String] = []
    var excludedPodcastIds: [String] = []
    var priorityPodcastIds: [String] = []
    var includeAudiobooks: Bool = false
    var downloadedOnly: Bool = false
    var unplayedOnly: Bool = true
}

struct EffectivePlaybackConfig: Hashable, Sendable {
    var speed: Double
    var smartSpeed: SmartSpeedAnalyzer.Strength
    var voiceBoost: Bool
    var introSkipSeconds: Double
    var outroSkipSeconds: Double
}

struct PlayableItem: Identifiable, Hashable, Sendable {
    let id: String
    let mediaKind: MediaKind
    let title: String
    let subtitle: String
    let author: String
    let podcastId: String?
    let durationSeconds: Double
    let sampleRateHz: Int
    let integratedLufs: Double?
    let chapters: [MediaChapter]
    var skipSegments: [SkipSegment]
    let mediaKey: String?
    let remoteAudioURL: URL?
    let coverKey: String?
    let artworkURL: URL?
    var fallbackArtworkURL: URL? = nil
    let pdfKey: String?
    let transcriptKey: String?
    let summary: String
    let audioSizeBytes: Int64
    var initialPositionSeconds: Double
    var effectiveConfig: EffectivePlaybackConfig
    let allowsCellular: Bool

    var artworkKeys: [String] {
        ArtworkKeys.ordered([coverKey, artworkURL?.absoluteString, fallbackArtworkURL?.absoluteString])
    }

    var isLongFormAudiobook: Bool {
        mediaKind == .audiobook && durationSeconds > 7200 && !chapters.isEmpty
    }
}
