import Feedback
import SwiftUI

struct HostSettingsView: View {
    let downloadCenter: DownloadCenter

    @Environment(LocalStore.self) private var store
    @Observe(AppSettings.current, async: true) private var settings
    @Observe(HostNoticeSnapshot.current, async: true) private var noticeSnapshot
    @Observe(HostPendingEpisodeInput.candidates, async: true) private var pendingInputs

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
        let pendingEpisodes = HostDownloadDecision.pendingEpisodes(
            inputs: pendingInputs,
            host: host,
            hostReachable: downloadCenter.hostReachable,
            onWiFi: downloadCenter.onWiFi,
            adSkippingEnabled: settings.host.adSkippingEnabled,
            upgradingIds: downloadCenter.upgradingEpisodeIds,
            requestedMirrors: downloadCenter.requestedHostMirrors,
            isCheckingHost: isChecking || downloadCenter.isCheckingHost
        )
        let readyFallbackIds = pendingEpisodes
            .filter { $0.isLocalFallback && $0.status == .readyToUpgrade }
            .map(\.id)

        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                statusCard(host: host, notice: notice)
                if !pendingEpisodes.isEmpty {
                    PendingEpisodesSection(
                        episodes: pendingEpisodes,
                        isWorking: downloadCenter.isUpgradingMirrors || isChecking,
                        canRetry: downloadCenter.hostReachable && (host?.driveMounted ?? false),
                        onUpgrade: { retryFailed in
                            checkAndUpgrade(retryFailed: retryFailed)
                        },
                        onRetryEpisode: { episodeId in
                            retryEpisode(episodeId)
                        }
                    )
                }
                if let host, !host.endpointUrl.isEmpty {
                    driveCard(host: host)
                }
                capCard
                adRemovalCard(host: host)
                if settings.host.adStrategy == .harness {
                    harnessCard(host: host)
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
                    checkAndUpgrade(retryFailed: false)
                }
                .disabled(isChecking)
                .symbolEffect(.rotate, isActive: isChecking)
            }
        }
        .task {
            _ = await downloadCenter.checkHostStatus(force: true)
            await downloadCenter.syncHostMirrors(forceRequest: false)
        }
        .onChange(of: readyFallbackIds) { _, ids in
            guard !ids.isEmpty else { return }
            Task {
                await downloadCenter.syncHostMirrors(forceRequest: false)
            }
        }
        .feedback(self)
    }

    private func checkAndUpgrade(retryFailed: Bool) {
        guard !isChecking else { return }
        isChecking = true
        Task {
            _ = await downloadCenter.checkHostStatus(force: true)
            await downloadCenter.syncHostMirrors(
                forceRequest: true,
                retryFailed: retryFailed,
                allowCellularUpgrade: true
            )
            await downloadCenter.runStorageMaintenance()
            isChecking = false
        }
    }

    private func retryEpisode(_ episodeId: String) {
        Task {
            await downloadCenter.retryHostProcessing(episodeId: episodeId)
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
                        let waiting = max(0, host.queueDepth - 1)
                        Text(waiting > 0 ? "Processing · \(waiting) queued" : "Processing 1 episode")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.adSkip)
                    } else if host.queueDepth > 0 {
                        Text("\(host.queueDepth) queued")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.adSkip)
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
        let gemini = host?.harnesses.first { $0.id == "gemini-decision-2" }
        return StorageCard(
            title: "Ad Strategy",
            footer: "Measured by speech time in 76 clips from 18 episodes. CLI results use Grok 4.7 at Medium. Your choice applies to new scans."
        ) {
            Toggle("Skip Podcast Ads", isOn: Binding(
                get: { settings.host.adSkippingEnabled },
                set: { value in updateHost { $0.adSkippingEnabled = value } }
            ))
            .tint(Theme.adSkip)

            Divider()

            AdStrategyRow(
                title: "CLI Harness",
                detail: "Choose a model on your Mac to mark ad breaks in chunks of the transcript.",
                detection: "99.1%",
                lost: "85s",
                selected: settings.host.adStrategy == .harness
            ) {
                updateHost { $0.adStrategy = .harness }
            }

            Divider()

            AdStrategyRow(
                title: "Gemini Decision 2",
                detail: "Google checks the full transcript and reviews unclear lines in context. About 1.3¢ per audio hour.",
                detection: "99.9%",
                lost: "0s",
                selected: settings.host.adStrategy == .gemini
            ) {
                updateHost { $0.adStrategy = .gemini }
            }
            .disabled(gemini?.available != true)

            if gemini?.available != true {
                Text(gemini?.detail ?? "Connect to an updated Mac host to enable Gemini.")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.warning)
            }
        }
    }

    private func harnessCard(host: HostStatus?) -> some View {
        let harnesses = availableHarnessChoices(host: host)
        let activeHarness = harnesses.first { $0.id == settings.host.harness }
        let models = availableModelChoices(for: activeHarness)
        let activeModel = models.first { $0.id == settings.host.model }
        let efforts = availableEffortChoices(for: activeModel)

        return StorageCard(title: "CLI Settings") {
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
        var list = host?.harnesses.filter { $0.id != "gemini-decision-2" } ?? [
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

private struct AdStrategyRow: View {
    let title: String
    let detail: String
    let detection: String
    let lost: String
    let selected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Theme.adSkip : Theme.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(AppFont.rowTitle)
                    Text(detail).font(.subheadline).foregroundStyle(Theme.textSecondary)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 18) { metrics }.fixedSize()
                        VStack(alignment: .leading, spacing: 3) { metrics }
                    }
                    .padding(.top, 2)
                }
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(Text("\(detail) Ads detected, \(detection). Show skipped by mistake, \(lost)."))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .feedback(self)
    }

    @ViewBuilder private var metrics: some View {
        metric("Ads detected", detection)
        metric("Show lost", lost)
    }

    private func metric(_ label: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text(value).font(AppFont.chip).monospacedDigit()
            Text(label).font(AppFont.rowDetail).foregroundStyle(Theme.textSecondary)
        }
        .feedback(label, data: value)
    }
}

private struct PendingEpisodesSection: View {
    let episodes: [HostPendingEpisode]
    let isWorking: Bool
    let canRetry: Bool
    let onUpgrade: (Bool) -> Void
    let onRetryEpisode: (String) -> Void

    private var hasActionableUpgrade: Bool {
        episodes.contains { $0.status.isActionableUpgrade }
    }

    private var hasFailed: Bool {
        episodes.contains { $0.status.isFailed }
    }

    private var footerText: String? {
        let fallbacks = episodes.filter(\.isLocalFallback)
        guard !fallbacks.isEmpty else { return nil }
        if fallbacks.allSatisfy({ $0.status == .keptInProgress }) {
            return "In-progress episodes with dynamically inserted ads are kept as downloaded so your playback position stays exact."
        }
        return "Unstarted episodes upgrade automatically once your Home Server finishes processing on Wi-Fi."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("Pending Episodes")
                        .font(AppFont.sectionTitle)
                    Text("\(episodes.count)")
                        .font(AppFont.chip)
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                Spacer()
                if hasActionableUpgrade {
                    Button(isWorking ? "Checking…" : "Upgrade Now") {
                        onUpgrade(hasFailed)
                    }
                    .font(AppFont.chip)
                    .disabled(isWorking)
                } else if hasFailed, canRetry {
                    Button(isWorking ? "Retrying…" : "Retry Failed") {
                        onUpgrade(true)
                    }
                    .font(AppFont.chip)
                    .disabled(isWorking)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(episodes) { ep in
                    PendingEpisodeRow(
                        episode: ep,
                        canRetry: canRetry,
                        onRetry: { onRetryEpisode(ep.id) }
                    )
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.cornerRadius))

            if let footerText {
                Text(footerText)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 4)
            }
        }
        .feedback("PendingEpisodesSection", data: (count: episodes.count, isWorking: isWorking))
    }
}

private struct PendingEpisodeRow: View {
    let episode: HostPendingEpisode
    let canRetry: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            statusIndicator
                .frame(width: 18, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title)
                    .font(AppFont.rowTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text(episode.showTitle)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Text(episode.statusLabel)
                    .font(AppFont.rowDetail)
                    .foregroundStyle(statusColor)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            if episode.status.isFailed, canRetry {
                Button("Retry", systemImage: "arrow.clockwise") {
                    onRetry()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Retry processing \(episode.title)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .feedback("PendingEpisodeRow", data: (title: episode.title, show: episode.showTitle, status: episode.statusLabel))
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch episode.status {
        case .upgrading:
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.voiceBoost)
        case .processingOnHost:
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.adSkip)
        case .requestingHost:
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.accent)
        case .readyToUpgrade:
            Image(systemName: "arrow.down.circle.fill")
                .font(.footnote)
                .foregroundStyle(Theme.success)
        case .queuedOnHost:
            Image(systemName: "clock")
                .font(.footnote)
                .foregroundStyle(Theme.adSkip)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(Theme.destructive)
        case .waitingForDrive, .waitingForHost, .awaitingHostRequest:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(Theme.warning)
        case .waitingForWiFi:
            Image(systemName: "wifi.slash")
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
        case .keptInProgress:
            Image(systemName: "headphones")
                .font(.footnote)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var statusColor: Color {
        switch episode.status {
        case .upgrading: Theme.voiceBoost
        case .processingOnHost: Theme.adSkip
        case .requestingHost: Theme.accent
        case .readyToUpgrade: Theme.success
        case .queuedOnHost: Theme.textSecondary
        case .failed: Theme.destructive
        case .waitingForDrive, .waitingForHost, .awaitingHostRequest: Theme.warning
        case .waitingForWiFi, .keptInProgress: Theme.textSecondary
        }
    }
}
