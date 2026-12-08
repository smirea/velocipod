import Feedback
import GRDB
import SwiftUI

/// A `local_media` row joined with the catalog title it belongs to.
struct StorageItem: Identifiable, Hashable, Sendable {
    let local: LocalMedia
    let title: String
    let subtitle: String
    let artKeys: [String]
    let priority: DownloadPriority

    var id: String { local.mediaId }

    static let all = DatabaseQuery<[StorageItem]>([]) { db in
        let locals = try LocalMedia.fetchAll(db, sql: "SELECT * FROM local_media WHERE state != 'removed'")
        let ids = locals.map(\.mediaId)
        let books = Dictionary(try Audiobook.fetchAll(db, keys: ids).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let episodes = Dictionary(try Episode.fetchAll(db, keys: ids).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let podcasts = Dictionary(try Podcast.fetchAll(db, keys: Set(episodes.values.map(\.podcastId))).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let states = Dictionary(try MediaState.fetchAll(db, keys: ids).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return locals.map { local in
            let state = states[local.mediaId]
            if let book = books[local.mediaId] {
                return StorageItem(
                    local: local, title: book.title, subtitle: book.primaryAuthor,
                    artKeys: ArtworkKeys.forAudiobook(coverKey: book.coverKey),
                    priority: state?.overrides.priority ?? .normal
                )
            }
            if let episode = episodes[local.mediaId] {
                let podcast = podcasts[episode.podcastId]
                let itemPriority = state?.overrides.priority ?? .normal
                return StorageItem(
                    local: local, title: episode.title, subtitle: podcast?.title ?? "Podcast",
                    artKeys: ArtworkKeys.forEpisode(episodeArtworkUrl: episode.artworkUrl, podcastArtworkUrl: podcast?.artworkUrl),
                    priority: itemPriority != .normal ? itemPriority : (podcast?.overrides.priority ?? .normal)
                )
            }
            return StorageItem(local: local, title: "Removed item", subtitle: local.mediaId, artKeys: [], priority: .low)
        }
    }
}

struct StorageManagerView: View {
    let downloadCenter: DownloadCenter

    @Environment(LocalStore.self) private var store
    @Observe(AppSettings.current, async: true) private var settings
    @Observe(StorageItem.all, async: true) private var items
    @State private var sort: Sort = .size
    @State private var optimizing = false

    enum Sort: String, CaseIterable, Identifiable {
        case size = "Size"
        case priority = "Priority"
        var id: String { rawValue }
    }

    private static let budgets: [Int64?] = [nil, 5, 10, 20, 50, 100].map { $0.map { Int64($0) * 1_073_741_824 } }
    private static let floors: [Int64] = [1, 2, 5, 10].map { Int64($0) * 1_073_741_824 }

    var body: some View {
        let downloaded = items.filter { $0.local.state == .downloaded }
        let active = items.filter { $0.local.state != .downloaded || downloadCenter.isDownloading($0.id) }
        let bookBytes = downloaded.filter { $0.local.mediaKind == .audiobook }.reduce(Int64(0)) { $0 + $1.local.sizeBytes }
        let podcastBytes = downloaded.filter { $0.local.mediaKind == .episode }.reduce(Int64(0)) { $0 + $1.local.sizeBytes }

        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                StorageUsageCard(
                    audiobookBytes: bookBytes,
                    podcastBytes: podcastBytes,
                    freeBytes: downloadCenter.availableDiskBytes,
                    budgetBytes: settings.storage.budgetBytes,
                    floorBytes: settings.storage.freeSpaceFloorBytes,
                    pinnedExceedsBudget: downloadCenter.lastPlan?.pinnedExceedsBudget ?? false
                )
                budgetCard
                networkCard
                if !active.isEmpty { activeSection(active) }
                downloadedSection(downloaded)
            }
            .padding(.horizontal, Theme.margin)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground))
        .detailTitle("Storage & Downloads")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Optimize Now", systemImage: "arrow.triangle.2.circlepath") {
                    optimize()
                }
                .disabled(optimizing)
                .symbolEffect(.rotate, isActive: optimizing)
            }
        }
        .task { await downloadCenter.runStorageMaintenance() }
        .feedback(self)
    }

    private func optimize() {
        optimizing = true
        Task {
            await downloadCenter.runStorageMaintenance()
            optimizing = false
        }
    }

    private func updateStorage(_ change: @escaping @Sendable (inout StorageSettings) -> Void) {
        store.updateSettings { change(&$0.storage) }
        Task {
            try? await store.write { _ in }.value
            await downloadCenter.runStorageMaintenance()
        }
    }

    // MARK: Settings cards

    /// Budget options are binary gigabytes (like the 2 GiB floor default), so label them as whole "GB".
    private static func gigabytes(_ bytes: Int64) -> String {
        "\((Double(bytes) / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1)))) GB"
    }

    private var budgetCard: some View {
        StorageCard(title: "Budget", footer: "Podcasts auto-download per show rules; audiobooks download only when you play, download, or keep them offline. Unlimited always leaves \(Self.gigabytes(settings.storage.freeSpaceFloorBytes)) free on the device. When over budget, finished items go first, then unstarted ones, and kept-offline items never.") {
            LabeledContent("Storage Budget") {
                Picker("Storage Budget", selection: Binding(
                    get: { settings.storage.budgetBytes },
                    set: { value in updateStorage { $0.budgetBytes = value } }
                )) {
                    ForEach(Self.budgets, id: \.self) { budget in
                        Text(budget.map(Self.gigabytes) ?? "Unlimited").tag(budget)
                    }
                }
                .labelsHidden()
            }
            Divider()
            LabeledContent("Always Keep Free") {
                Picker("Always Keep Free", selection: Binding(
                    get: { settings.storage.freeSpaceFloorBytes },
                    set: { value in updateStorage { $0.freeSpaceFloorBytes = value } }
                )) {
                    ForEach(Self.floors, id: \.self) { floor in
                        Text(Self.gigabytes(floor)).tag(floor)
                    }
                }
                .labelsHidden()
            }
        }
    }

    private var networkCard: some View {
        StorageCard(title: "Network", footer: downloadCenter.onWiFi ? "On Wi-Fi now." : "On cellular now. Wi-Fi only downloads wait and resume automatically.") {
            Toggle("Allow Cellular Downloads", isOn: Binding(
                get: { settings.storage.allowCellularDownloads },
                set: { value in updateStorage { $0.allowCellularDownloads = value } }
            ))
            Divider()
            Toggle("Download on Play (Wi-Fi)", isOn: Binding(
                get: { settings.storage.downloadOnPlayWifi },
                set: { value in updateStorage { $0.downloadOnPlayWifi = value } }
            ))
            Divider()
            Toggle("Download on Play (Cellular)", isOn: Binding(
                get: { settings.storage.downloadOnPlayCellular },
                set: { value in updateStorage { $0.downloadOnPlayCellular = value } }
            ))
        }
        .tint(Theme.accent)
    }

    // MARK: Lists

    private func activeSection(_ active: [StorageItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Downloading", detail: "\(active.count)")
            VStack(spacing: 0) {
                ForEach(active) { item in
                    ActiveDownloadRow(item: item, progressSlot: downloadCenter.progressSlot(for: item.id), downloadCenter: downloadCenter)
                }
            }
            .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))
            .clipShape(.rect(cornerRadius: Theme.cornerRadius))
        }
    }

    private func downloadedSection(_ downloaded: [StorageItem]) -> some View {
        let sorted = downloaded.sorted { a, b in
            switch sort {
            case .size:
                return a.local.sizeBytes > b.local.sizeBytes
            case .priority:
                if a.local.isPinned != b.local.isPinned { return a.local.isPinned }
                if a.priority != b.priority { return a.priority > b.priority }
                return a.local.sizeBytes > b.local.sizeBytes
            }
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader("Downloaded", detail: "\(downloaded.count)")
                Spacer()
                Picker("Sort", selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
            }
            if sorted.isEmpty {
                ContentUnavailableView("Nothing Downloaded", systemImage: "arrow.down.circle", description: Text("Play, queue, or download a book or episode to keep it offline."))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(sorted) { item in
                        DownloadedItemRow(item: item, downloadCenter: downloadCenter)
                            .background(Theme.surface)
                            .rowSwipeActions(trailing: [SwipeAction.destructive("Offload") {
                                downloadCenter.removeLocalFile(mediaId: item.id, kind: item.local.mediaKind)
                            }])
                    }
                }
                .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))
                .clipShape(.rect(cornerRadius: Theme.cornerRadius))
            }
        }
    }

    private func sectionHeader(_ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(AppFont.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(AppFont.chip)
                .foregroundStyle(Theme.textSecondary)
        }
    }
}

// MARK: - Components

struct StorageCard<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(AppFont.sectionTitle)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))
            if let footer {
                Text(footer)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 4)
            }
        }
        .feedback(self)
    }
}

struct StorageUsageCard: View {
    let audiobookBytes: Int64
    let podcastBytes: Int64
    let freeBytes: Int64
    let budgetBytes: Int64?
    let floorBytes: Int64
    let pinnedExceedsBudget: Bool

    var body: some View {
        let used = audiobookBytes + podcastBytes
        let total = max(1, used + max(0, freeBytes))
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Formatters.bytes(used))
                        .font(.system(.largeTitle, design: .rounded, weight: .bold))
                        .monospacedDigit()
                    Text(budgetBytes.map { "used of \(Formatters.bytes($0)) budget" } ?? "used · Unlimited budget")
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .feedback("Used", data: used)
                Spacer()
            }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    segment(Theme.audiobookAccent, width: proxy.size.width * Double(audiobookBytes) / Double(total))
                    segment(Theme.voiceBoost, width: proxy.size.width * Double(podcastBytes) / Double(total))
                    Rectangle().fill(Theme.separator)
                }
                .clipShape(.capsule)
            }
            .frame(height: 14)
            .accessibilityHidden(true)
            .feedback("Usage Bar", data: (audiobooks: audiobookBytes, podcasts: podcastBytes, free: freeBytes))
            HStack(spacing: 14) {
                legend("Audiobooks", bytes: audiobookBytes, color: Theme.audiobookAccent)
                legend("Podcasts", bytes: podcastBytes, color: Theme.voiceBoost)
                legend("Free", bytes: freeBytes, color: Theme.separator)
            }
            if pinnedExceedsBudget {
                Label("Kept-offline and playing items alone exceed the budget. Unpin something or raise the budget.", systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.warning)
            } else if freeBytes < floorBytes {
                Label("Less than \(Formatters.bytes(floorBytes)) free on this iPhone; new downloads are paused.", systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.warning)
            }
        }
        .padding(16)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))
        .feedback(self)
    }

    private func segment(_ color: Color, width: Double) -> some View {
        Rectangle().fill(color).frame(width: max(0, width))
    }

    private func legend(_ title: String, bytes: Int64, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(AppFont.rowDetail).foregroundStyle(Theme.textSecondary)
                Text(Formatters.bytes(bytes)).font(AppFont.chip).monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct ActiveDownloadRow: View {
    let item: StorageItem
    let progressSlot: DownloadProgressSlot
    let downloadCenter: DownloadCenter

    var body: some View {
        let progress = progressSlot.fraction
        HStack(spacing: 12) {
            artwork
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(AppFont.rowTitle)
                    .lineLimit(1)
                if let progress {
                    ProgressView(value: progress)
                        .tint(Theme.voiceBoost)
                    Text("\(Int(progress * 100))% of \(Formatters.bytes(item.local.sizeBytes))")
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textSecondary)
                        .monospacedDigit()
                } else {
                    Text(statusText)
                        .font(AppFont.rowDetail)
                        .foregroundStyle(item.local.state == .failed ? Theme.destructive : Theme.textSecondary)
                        .lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            if item.local.state == .failed {
                Button("Retry", systemImage: "arrow.clockwise") {
                    Task { await downloadCenter.runStorageMaintenance() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
            }
            Button("Cancel", systemImage: "xmark") {
                downloadCenter.cancelDownload(mediaId: item.id)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Cancel download of \(item.title)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .feedback(self)
    }

    @ViewBuilder
    private var artwork: some View {
        CoverArtworkView(
            keys: item.artKeys,
            downloadCenter: downloadCenter,
            cornerRadius: Theme.tinyCornerRadius,
            placeholderSymbol: item.local.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
            tint: item.local.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
        )
    }

    private var statusText: String {
        switch item.local.state {
        case .failed: "Failed: \(item.local.errorMessage ?? "Unknown error")"
        case .queued: downloadCenter.onWiFi ? "Waiting to download" : "Waiting for Wi-Fi"
        case .downloading: "Starting…"
        case .downloaded: "Downloaded"
        case .removed: "Removed"
        }
    }
}

struct DownloadedItemRow: View {
    let item: StorageItem
    let downloadCenter: DownloadCenter

    var body: some View {
        HStack(spacing: 12) {
            CoverArtworkView(
                keys: item.artKeys,
                downloadCenter: downloadCenter,
                cornerRadius: Theme.tinyCornerRadius,
                placeholderSymbol: item.local.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
                tint: item.local.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
            )
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(AppFont.rowTitle)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(item.subtitle).lineLimit(1)
                    if item.priority != .normal {
                        Text(item.priority.label)
                            .font(AppFont.badge)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.surfaceRaised, in: .capsule)
                    }
                }
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            Text(Formatters.bytes(item.local.sizeBytes))
                .font(AppFont.time)
                .foregroundStyle(Theme.textSecondary)
            Button {
                downloadCenter.setPinned(!item.local.isPinned, mediaId: item.id, kind: item.local.mediaKind)
            } label: {
                Image(systemName: item.local.isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(item.local.isPinned ? Theme.audiobookAccent : Theme.textTertiary)
                    .frame(width: 36, height: 36)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.local.isPinned ? "Unpin \(item.title)" : "Keep \(item.title) offline")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .feedback(self)
    }
}
