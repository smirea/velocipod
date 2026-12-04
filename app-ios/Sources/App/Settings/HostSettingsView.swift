import Feedback
import GRDB
import SwiftUI

private struct FallbackEpisodeRowItem: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let showTitle: String
    let isInProgress: Bool
    let mirrorStatus: MirrorStatus?
    let mirrorError: String?

    static let active = DatabaseQuery<[FallbackEpisodeRowItem]>([]) { db in
        let ids = try String.fetchAll(db, sql: """
            SELECT lm.media_id FROM local_media lm
            LEFT JOIN media_state ms ON ms.id = lm.media_id
            WHERE lm.media_kind = 'episode'
              AND lm.state = 'downloaded'
              AND lm.audio_source = 'origin'
              AND coalesce(ms.is_finished, 0) = 0
              AND coalesce(ms.is_archived, 0) = 0
        """)
        guard !ids.isEmpty else { return [] }
        let episodes = try Episode.fetchAll(db, keys: ids)
        let podcasts = Dictionary(
            try Podcast.fetchAll(db, keys: Set(episodes.map(\.podcastId))).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let states = Dictionary(
            try MediaState.fetchAll(db, keys: ids).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let mirrors = Dictionary(
            try EpisodeMirror.fetchAll(db, keys: ids).map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        return episodes
            .sorted { $0.publishedAt > $1.publishedAt }
            .map { ep in
                FallbackEpisodeRowItem(
                    id: ep.id,
                    title: ep.title,
                    showTitle: podcasts[ep.podcastId]?.title ?? "Podcast",
                    isInProgress: states[ep.id]?.isInProgress ?? false,
                    mirrorStatus: mirrors[ep.id]?.status,
                    mirrorError: mirrors[ep.id]?.error
                )
            }
    }
}

struct HostSettingsView: View {
    let downloadCenter: DownloadCenter

    @Environment(LocalStore.self) private var store
    @Observe(AppSettings.current, async: true) private var settings
    @Observe(HostNoticeSnapshot.current, async: true) private var noticeSnapshot

    @State private var isChecking = false
    @State private var isRefreshingModels = false
    @State private var refreshError: String?

    private static let driveCaps: [Int64?] = [nil, 50, 100, 250, 500, 1024, 2048].map {
        $0.map { Int64($0) * 1_073_741_824 }
    }
    private static let freeFloors: [Int64] = [10, 25, 50, 100, 250].map {
        Int64($0) * 1_073_741_824
    }

    var body: some View {
        let host = noticeSnapshot.host
        let notice = noticeSnapshot.evaluate(
            hostReachable: downloadCenter.hostReachable,
            lastHostError: downloadCenter.lastHostError
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                statusCard(host: host, notice: notice)
                if let host, !host.endpointUrl.isEmpty {
                    driveCard(host: host)
                }
                capCard
                adRemovalCard(host: host)
                if !notice.fallbackEpisodeIds.isEmpty {
                    FallbackEpisodesSection(
                        isUpgrading: downloadCenter.isUpgradingMirrors || isChecking
                    ) {
                        checkAndUpgrade()
                    }
                }
            }
            .padding(.horizontal, Theme.margin)
            .padding(.bottom, 32)
        }
        .background(Color(.systemGroupedBackground))
        .detailTitle("Home Server")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Check Now", systemImage: "arrow.triangle.2.circlepath") {
                    checkAndUpgrade()
                }
                .disabled(isChecking)
                .symbolEffect(.rotate, isActive: isChecking)
            }
        }
        .task {
            _ = await downloadCenter.checkHostStatus(force: true)
        }
        .feedback(self)
    }

    private func checkAndUpgrade() {
        guard !isChecking else { return }
        isChecking = true
        Task {
            _ = await downloadCenter.checkHostStatus(force: true)
            await downloadCenter.runStorageMaintenance()
            isChecking = false
        }
    }

    private func updateHost(_ change: @escaping @Sendable (inout HostSettings) -> Void) {
        store.updateSettings { change(&$0.host) }
    }

    private static func gigabytes(_ bytes: Int64) -> String {
        if bytes >= 1_099_511_627_776 {
            let tb = Double(bytes) / 1_099_511_627_776
            return "\(tb.formatted(.number.precision(.fractionLength(0...1)))) TB"
        }
        let gb = Double(bytes) / 1_073_741_824
        return "\(gb.formatted(.number.precision(.fractionLength(0...1)))) GB"
    }

    private static func effortLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "xhigh": "Extra High"
        case "default": "Default"
        default: raw.capitalized
        }
    }

    // MARK: - Cards

    private func statusCard(host: HostStatus?, notice: HostNoticeState) -> some View {
        let reachable = downloadCenter.hostReachable
        return StorageCard(
            title: "Server",
            footer: host == nil
                ? "Run `bun scripts/host-service.ts setup` on your Mac to enable podcast archiving and automatic ad removal."
                : nil
        ) {
            if let host, !host.endpointUrl.isEmpty {
                HStack(spacing: 10) {
                    Circle()
                        .fill(reachable && host.driveMounted ? Theme.success : Theme.warning)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.hostName.isEmpty ? "Home Mac" : host.hostName)
                            .font(AppFont.listTitle)
                        Text(host.endpointUrl)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Text(reachable ? "Connected" : "Unreachable")
                        .font(AppFont.chip)
                        .foregroundStyle(reachable ? Theme.success : Theme.warning)
                }
                .accessibilityElement(children: .combine)
                .feedback("HostConnection", data: (host: host.hostName, reachable: reachable))

                Divider()

                LabeledContent("Activity") {
                    if host.processingEpisodeId != nil {
                        Text(host.queueDepth > 1 ? "Processing · \(host.queueDepth) queued" : "Processing 1 episode")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.accent)
                    } else if host.queueDepth > 0 {
                        Text("\(host.queueDepth) queued")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.accent)
                    } else {
                        Text("Idle · \(host.archiveEpisodeCount) archived")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }

                if notice.hasWarning, let detail = notice.detail {
                    Divider()
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.warning)
                            .accessibilityHidden(true)
                        Text(detail)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .feedback("HostErrorDetail", data: detail)
                }
            } else {
                Label("No Home Server Connected", systemImage: "desktopcomputer")
                    .font(AppFont.rowTitle)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func driveCard(host: HostStatus) -> some View {
        let total = max(Int64(1), host.driveTotalBytes)
        let archive = min(total, max(Int64(0), host.archiveUsedBytes))
        let free = min(total, max(Int64(0), host.driveFreeBytes))
        let other = max(Int64(0), total - archive - free)
        let driveTitle = host.driveName.isEmpty ? "External Drive" : host.driveName

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(driveTitle)
                        .font(AppFont.sectionTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text(
                        host.driveMounted
                            ? "\(Formatters.bytes(archive)) archived · \(Formatters.bytes(free)) free of \(Formatters.bytes(total))"
                            : "Drive disconnected"
                    )
                    .font(AppFont.rowDetail)
                    .foregroundStyle(host.driveMounted ? Theme.textSecondary : Theme.warning)
                }
                .accessibilityElement(children: .combine)
                .feedback("DriveSummary", data: (drive: driveTitle, mounted: host.driveMounted, free: free))
                Spacer()
            }

            if host.driveMounted {
                GeometryReader { proxy in
                    HStack(spacing: 2) {
                        Rectangle()
                            .fill(Theme.podcastAccent)
                            .frame(width: max(archive > 0 ? 4 : 0, proxy.size.width * Double(archive) / Double(total)))
                        Rectangle()
                            .fill(Theme.textTertiary.opacity(0.45))
                            .frame(width: max(0, proxy.size.width * Double(other) / Double(total)))
                        Rectangle()
                            .fill(Theme.separator)
                    }
                    .clipShape(.capsule)
                }
                .frame(height: 14)
                .accessibilityHidden(true)
                .feedback("DriveUsageBar", data: (archive: archive, other: other, free: free))

                HStack(spacing: 14) {
                    driveLegend("Velocipod", bytes: archive, color: Theme.podcastAccent)
                    driveLegend("Other", bytes: other, color: Theme.textTertiary.opacity(0.45))
                    driveLegend("Free", bytes: free, color: Theme.separator)
                }
            } else {
                Label(
                    host.lastError ?? "Connect \(driveTitle) on \(host.hostName.isEmpty ? "your Mac" : host.hostName) to resume podcast archiving.",
                    systemImage: "externaldrive.badge.exclamationmark"
                )
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.warning)
            }
        }
        .padding(16)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))
        .feedback("DriveCard", data: driveTitle)
    }

    private func driveLegend(_ title: String, bytes: Int64, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(AppFont.rowDetail).foregroundStyle(Theme.textSecondary)
                Text(Formatters.bytes(bytes)).font(AppFont.chip).monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var capCard: some View {
        StorageCard(
            title: "External Drive Cap",
            footer: "Your Mac archives podcasts using the same retention and priority rules as your iPhone, keeping finished episodes until this cap or free-space floor is reached."
        ) {
            LabeledContent("Archive Cap") {
                Picker("Archive Cap", selection: Binding(
                    get: { settings.host.storageCapBytes },
                    set: { value in updateHost { $0.storageCapBytes = value } }
                )) {
                    ForEach(Self.driveCaps, id: \.self) { cap in
                        Text(cap.map(Self.gigabytes) ?? "Unlimited").tag(cap)
                    }
                }
                .labelsHidden()
            }
            Divider()
            LabeledContent("Always Keep Free") {
                Picker("Always Keep Free", selection: Binding(
                    get: { settings.host.freeSpaceFloorBytes },
                    set: { value in updateHost { $0.freeSpaceFloorBytes = value } }
                )) {
                    ForEach(Self.freeFloors, id: \.self) { floor in
                        Text(Self.gigabytes(floor)).tag(floor)
                    }
                }
                .labelsHidden()
            }
        }
    }

    private func adRemovalCard(host: HostStatus?) -> some View {
        let harnesses = availableHarnessChoices(host: host)
        let activeHarness = harnesses.first { $0.id == settings.host.harness }
        let models = availableModelChoices(for: activeHarness)
        let activeModel = models.first { $0.id == settings.host.model }
        let efforts = availableEffortChoices(for: activeModel)

        return StorageCard(
            title: "Ad Removal",
            footer: "Episodes are transcribed locally with FluidAudio on your Mac, scanned with your chosen CLI harness, and refined to silence boundaries. Skipped ad ranges appear in purple on the scrubber."
        ) {
            Toggle("Skip Podcast Ads", isOn: Binding(
                get: { settings.host.adSkippingEnabled },
                set: { value in updateHost { $0.adSkippingEnabled = value } }
            ))
            .tint(Theme.adSkip)

            Divider()

            LabeledContent("Harness") {
                Picker("Harness", selection: Binding(
                    get: { settings.host.harness },
                    set: { newHarnessId in
                        let picked = harnesses.first { $0.id == newHarnessId }
                        let nextModel = picked?.defaultModel ?? picked?.models.first?.id ?? settings.host.model
                        let pickedModel = picked?.models.first { $0.id == nextModel }
                        let nextEffort = pickedModel?.defaultEffort ?? pickedModel?.reasoningEfforts.first ?? "medium"
                        updateHost {
                            $0.harness = newHarnessId
                            $0.model = nextModel
                            $0.reasoningEffort = nextEffort
                        }
                    }
                )) {
                    ForEach(harnesses) { harness in
                        Text(harness.available ? harness.label : "\(harness.label) (Unavailable)")
                            .tag(harness.id)
                    }
                }
                .labelsHidden()
            }

            Divider()

            LabeledContent("Model") {
                Picker("Model", selection: Binding(
                    get: { settings.host.model },
                    set: { newModelId in
                        let pickedModel = models.first { $0.id == newModelId }
                        let nextEffort: String = if let pickedModel, pickedModel.reasoningEfforts.contains(settings.host.reasoningEffort) {
                            settings.host.reasoningEffort
                        } else {
                            pickedModel?.defaultEffort ?? pickedModel?.reasoningEfforts.first ?? "medium"
                        }
                        updateHost {
                            $0.model = newModelId
                            $0.reasoningEffort = nextEffort
                        }
                    }
                )) {
                    ForEach(models) { model in
                        Text(model.label).tag(model.id)
                    }
                }
                .labelsHidden()
            }

            Divider()

            LabeledContent("Reasoning Effort") {
                Picker("Reasoning Effort", selection: Binding(
                    get: { settings.host.reasoningEffort },
                    set: { value in updateHost { $0.reasoningEffort = value } }
                )) {
                    ForEach(efforts, id: \.self) { effort in
                        Text(Self.effortLabel(effort)).tag(effort)
                    }
                }
                .labelsHidden()
            }

            if let detail = activeHarness?.detail, activeHarness?.available == false {
                Divider()
                Text(detail)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.warning)
            }

            if host != nil {
                Divider()
                Button {
                    guard !isRefreshingModels else { return }
                    isRefreshingModels = true
                    refreshError = nil
                    Task {
                        refreshError = await downloadCenter.refreshHostHarnesses()
                        isRefreshingModels = false
                    }
                } label: {
                    HStack {
                        Text("Refresh Available Models")
                        Spacer()
                        if isRefreshingModels {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(isRefreshingModels)

                if let refreshError {
                    Text(refreshError)
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.destructive)
                }
            }
        }
    }

    private func availableHarnessChoices(host: HostStatus?) -> [HostHarnessInfo] {
        var list = host?.harnesses ?? [
            HostHarnessInfo(
                id: "grok",
                label: "Grok",
                available: true,
                detail: nil,
                defaultModel: "grok-4.7",
                models: [HostHarnessModel(id: "grok-4.7", label: "grok-4.7", reasoningEfforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium")]
            ),
        ]
        if !list.contains(where: { $0.id == settings.host.harness }) {
            list.insert(
                HostHarnessInfo(
                    id: settings.host.harness,
                    label: settings.host.harness.capitalized,
                    available: false,
                    detail: "Not reported by host",
                    defaultModel: settings.host.model,
                    models: []
                ),
                at: 0
            )
        }
        return list
    }

    private func availableModelChoices(for harness: HostHarnessInfo?) -> [HostHarnessModel] {
        var list = harness?.models ?? []
        if !list.contains(where: { $0.id == settings.host.model }) {
            list.insert(
                HostHarnessModel(
                    id: settings.host.model,
                    label: settings.host.model,
                    reasoningEfforts: ["low", "medium", "high", "xhigh"],
                    defaultEffort: settings.host.reasoningEffort
                ),
                at: 0
            )
        }
        return list
    }

    private func availableEffortChoices(for model: HostHarnessModel?) -> [String] {
        var list = model?.reasoningEfforts ?? ["low", "medium", "high", "xhigh"]
        if !list.contains(settings.host.reasoningEffort) {
            list.insert(settings.host.reasoningEffort, at: 0)
        }
        return list
    }
}

private struct FallbackEpisodesSection: View {
    let isUpgrading: Bool
    let onUpgrade: () -> Void
    @Observe(FallbackEpisodeRowItem.active) private var episodes

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Downloaded With Ads")
                    .font(AppFont.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(isUpgrading ? "Checking…" : "Upgrade Now") {
                    onUpgrade()
                }
                .font(AppFont.chip)
                .disabled(isUpgrading)
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(episodes) { ep in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ep.title)
                            .font(AppFont.rowTitle)
                            .lineLimit(1)
                        Text(subtitle(for: ep))
                            .font(AppFont.rowDetail)
                            .foregroundStyle(ep.mirrorStatus == .failed ? Theme.warning : Theme.textSecondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .feedback("FallbackEpisodeRow", data: ep.title)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))

            Text("Unstarted episodes upgrade automatically once your Home Server finishes processing and is reachable on Wi-Fi.")
                .font(AppFont.rowDetail)
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 4)
        }
        .feedback(self)
    }

    private func subtitle(for ep: FallbackEpisodeRowItem) -> String {
        if ep.isInProgress {
            return "\(ep.showTitle) · In progress (kept to protect your place)"
        }
        switch ep.mirrorStatus {
        case .ready: return "\(ep.showTitle) · Ready to upgrade"
        case .processing: return "\(ep.showTitle) · Processing on Mac…"
        case .failed: return "\(ep.showTitle) · \(ep.mirrorError ?? "Mirror failed")"
        case .pending, .evicted, nil: return "\(ep.showTitle) · Waiting for Home Server"
        }
    }
}
