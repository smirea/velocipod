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
    var autoDownload: Bool?
    var keepLimit: EpisodeKeepLimit?
    var autoDeletePlayed: AutoDeletePolicy?
    var cellularOverride: CellularPolicy = .inherit
    var introSkipSeconds: Double = 0
    var outroSkipSeconds: Double = 0
    var priority: DownloadPriority = .normal
    var sortOrder: PodcastSortOrder = .newestFirst
    var notificationsEnabled: Bool = false

    init(
        speed: Double? = nil,
        smartSpeed: SmartSpeedAnalyzer.Strength? = nil,
        voiceBoost: Bool? = nil,
        autoDownload: Bool? = nil,
        keepLimit: EpisodeKeepLimit? = nil,
        autoDeletePlayed: AutoDeletePolicy? = nil,
        cellularOverride: CellularPolicy = .inherit,
        introSkipSeconds: Double = 0,
        outroSkipSeconds: Double = 0,
        priority: DownloadPriority = .normal,
        sortOrder: PodcastSortOrder = .newestFirst,
        notificationsEnabled: Bool = false
    ) {
        self.speed = speed
        self.smartSpeed = smartSpeed
        self.voiceBoost = voiceBoost
        self.autoDownload = autoDownload
        self.keepLimit = keepLimit
        self.autoDeletePlayed = autoDeletePlayed
        self.cellularOverride = cellularOverride
        self.introSkipSeconds = introSkipSeconds
        self.outroSkipSeconds = outroSkipSeconds
        self.priority = priority
        self.sortOrder = sortOrder
        self.notificationsEnabled = notificationsEnabled
    }
}

struct MediaOverrides: Codable, Hashable, Sendable {
    var speed: Double?
    var smartSpeed: SmartSpeedAnalyzer.Strength?
    var voiceBoost: Bool?
    var cellularOverride: CellularPolicy = .inherit
    var priority: DownloadPriority = .normal

    init(
        speed: Double? = nil,
        smartSpeed: SmartSpeedAnalyzer.Strength? = nil,
        voiceBoost: Bool? = nil,
        cellularOverride: CellularPolicy = .inherit,
        priority: DownloadPriority = .normal
    ) {
        self.speed = speed
        self.smartSpeed = smartSpeed
        self.voiceBoost = voiceBoost
        self.cellularOverride = cellularOverride
        self.priority = priority
    }
}

struct PlaylistRules: Codable, Hashable, Sendable {
    var includedPodcastIds: [String] = []
    var excludedPodcastIds: [String] = []
    var priorityPodcastIds: [String] = []
    var includeAudiobooks: Bool = false
    var downloadedOnly: Bool = false
    var unplayedOnly: Bool = true

    init(
        includedPodcastIds: [String] = [],
        excludedPodcastIds: [String] = [],
        priorityPodcastIds: [String] = [],
        includeAudiobooks: Bool = false,
        downloadedOnly: Bool = false,
        unplayedOnly: Bool = true
    ) {
        self.includedPodcastIds = includedPodcastIds
        self.excludedPodcastIds = excludedPodcastIds
        self.priorityPodcastIds = priorityPodcastIds
        self.includeAudiobooks = includeAudiobooks
        self.downloadedOnly = downloadedOnly
        self.unplayedOnly = unplayedOnly
    }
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
    let skipSegments: [SkipSegment]
    let mediaKey: String?
    let remoteAudioURL: URL?
    let coverKey: String?
    let artworkURL: URL?
    let pdfKey: String?
    let transcriptKey: String?
    let summary: String
    let audioSizeBytes: Int64
    let initialPositionSeconds: Double
    let effectiveConfig: EffectivePlaybackConfig
    let allowsCellular: Bool

    var isLongFormAudiobook: Bool {
        mediaKind == .audiobook && durationSeconds > 7200 && !chapters.isEmpty
    }
}
