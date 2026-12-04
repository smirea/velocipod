import Feedback
import SwiftUI

struct SettingsTabView<StorageDestination: View>: View {
    @Environment(LocalStore.self) private var store
    let session: PlayerSession
    let downloadCenter: DownloadCenter
    @ViewBuilder let storageDestination: () -> StorageDestination

    @Observe(AppSettings.current, async: true) private var settings
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(MediaState.all, async: true) private var mediaStates
    @Observe(Audiobook.summaries, async: true) private var audiobooks
    @Observe(Podcast.subscribed, async: true) private var subscribedPodcasts
    @Observe(HostNoticeSnapshot.current, async: true) private var hostNoticeSnapshot

    @State private var isMaintainingStorage = false

    var body: some View {
        let downloadedItems = localMedia.filter { $0.state == .downloaded }
        let downloadedBytes = downloadedItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let finishedBooks = mediaStates.count { $0.mediaKind == .audiobook && $0.isFinished }
        let finishedEpisodes = mediaStates.count { $0.mediaKind == .episode && $0.isFinished }
        let hostNotice = hostNoticeSnapshot.evaluate(
            hostReachable: downloadCenter.hostReachable,
            lastHostError: downloadCenter.lastHostError
        )
        let host = hostNoticeSnapshot.host

        Form {
            Section {
                NavigationLink {
                    ChangelogView()
                } label: {
                    Label("Changelog", systemImage: "clock.arrow.circlepath")
                }
            }

            if hostNotice.hasWarning {
                Section {
                    NavigationLink {
                        HostSettingsView(downloadCenter: downloadCenter)
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.warning)
                                .padding(.top, 2)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(hostNotice.headline ?? "Home Server Notice")
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(Theme.textPrimary)
                                if let detail = hostNotice.detail {
                                    Text(detail)
                                        .font(AppFont.rowDetail)
                                        .foregroundStyle(Theme.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .feedback("HostWarningRow", data: hostNotice.headline ?? "")
                }
            }

            Section("Podcast Audio Defaults") {
                speedRow(
                    title: "Default Speed",
                    value: settings.playback.podcastSpeed,
                    tint: Theme.podcastAccent
                ) { newSpeed in
                    store.updateSettings { $0.playback.podcastSpeed = newSpeed }
                }

                Picker("Smart Speed", selection: Binding(
                    get: { settings.playback.podcastSmartSpeed },
                    set: { value in store.updateSettings { $0.playback.podcastSmartSpeed = value } }
                )) {
                    smartSpeedOptions
                }

                Toggle("Voice Boost (-14 LUFS)", isOn: Binding(
                    get: { settings.playback.podcastVoiceBoost },
                    set: { value in store.updateSettings { $0.playback.podcastVoiceBoost = value } }
                ))
                .tint(Theme.voiceBoost)
            }

            Section("Audiobook Audio Defaults") {
                speedRow(
                    title: "Default Speed",
                    value: settings.playback.audiobookSpeed,
                    tint: Theme.audiobookAccent
                ) { newSpeed in
                    store.updateSettings { $0.playback.audiobookSpeed = newSpeed }
                }

                Picker("Smart Speed", selection: Binding(
                    get: { settings.playback.audiobookSmartSpeed },
                    set: { value in store.updateSettings { $0.playback.audiobookSmartSpeed = value } }
                )) {
                    smartSpeedOptions
                }

                Toggle("Voice Boost (-14 LUFS)", isOn: Binding(
                    get: { settings.playback.audiobookVoiceBoost },
                    set: { value in store.updateSettings { $0.playback.audiobookVoiceBoost = value } }
                ))
                .tint(Theme.voiceBoost)
            }

            Section("Playback Behavior") {
                Picker("Skip Back", selection: Binding(
                    get: { settings.playback.skipBackSeconds },
                    set: { value in store.updateSettings { $0.playback.skipBackSeconds = value } }
                )) {
                    ForEach([10, 15, 30, 45], id: \.self) { sec in
                        Text("\(sec) seconds").tag(sec)
                    }
                }

                Picker("Skip Forward", selection: Binding(
                    get: { settings.playback.skipForwardSeconds },
                    set: { value in store.updateSettings { $0.playback.skipForwardSeconds = value } }
                )) {
                    ForEach([15, 30, 45, 60], id: \.self) { sec in
                        Text("\(sec) seconds").tag(sec)
                    }
                }

                Picker("Smart Resume", selection: Binding(
                    get: { settings.playback.smartResumeSeconds },
                    set: { value in store.updateSettings { $0.playback.smartResumeSeconds = value } }
                )) {
                    Text("Off").tag(0.0)
                    Text("1 second").tag(1.0)
                    Text("2 seconds").tag(2.0)
                    Text("3 seconds").tag(3.0)
                    Text("5 seconds").tag(5.0)
                }

                Toggle("Lock Screen Chapter Scrubber", isOn: Binding(
                    get: { settings.playback.lockScreenChapterScrubbing },
                    set: { value in store.updateSettings { $0.playback.lockScreenChapterScrubbing = value } }
                ))
                .tint(Theme.accent)

                Toggle("Continuous Playback", isOn: Binding(
                    get: { settings.playback.continuousPlayback },
                    set: { value in store.updateSettings { $0.playback.continuousPlayback = value } }
                ))
                .tint(Theme.accent)
            }

            Section {
                Toggle("Auto-Download New Episodes", isOn: Binding(
                    get: { settings.podcasts.autoDownloadNewEpisodes },
                    set: { value in store.updateSettings { $0.podcasts.autoDownloadNewEpisodes = value } }
                ))
                .tint(Theme.accent)

                Picker("New Episodes Window", selection: Binding(
                    get: { settings.podcasts.recentEpisodeWindow },
                    set: { value in store.updateSettings { $0.podcasts.recentEpisodeWindow = value } }
                )) {
                    ForEach(RecentEpisodeWindow.allCases, id: \.self) { window in
                        Text(window.label).tag(window)
                    }
                }

                Picker("Keep Latest Episodes", selection: Binding(
                    get: { settings.podcasts.defaultKeepLimit },
                    set: { value in store.updateSettings { $0.podcasts.defaultKeepLimit = value } }
                )) {
                    ForEach(EpisodeKeepLimit.allCases, id: \.self) { limit in
                        Text(limit.label).tag(limit)
                    }
                }

                Picker("Delete Played Episodes", selection: Binding(
                    get: { settings.podcasts.defaultAutoDelete },
                    set: { value in store.updateSettings { $0.podcasts.defaultAutoDelete = value } }
                )) {
                    ForEach(AutoDeletePolicy.allCases, id: \.self) { policy in
                        Text(policy.label).tag(policy)
                    }
                }
            } header: {
                Text("Podcasts Global Rules")
            } footer: {
                Text("Unfinished episodes within the New Episodes Window count toward each show's badge on the Podcasts tab; older episodes appear below a separator on the show page.")
            }

            Section("Storage & Downloads") {
                NavigationLink {
                    storageDestination()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Storage")
                            Text("\(downloadedItems.count) offline · \(Formatters.bytes(downloadedBytes))")
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        Spacer()
                        Text(settings.storage.budgetBytes.map(Formatters.bytes) ?? "Unlimited")
                            .font(AppFont.chip)
                            .foregroundStyle(Theme.accent)
                    }
                }

                NavigationLink {
                    HostSettingsView(downloadCenter: downloadCenter)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Home Server")
                            Text(hostSubtitle(host: host, reachable: downloadCenter.hostReachable))
                                .font(AppFont.rowDetail)
                                .foregroundStyle(hostNotice.hasWarning ? Theme.warning : Theme.textSecondary)
                        }
                        Spacer()
                        if hostNotice.hasWarning {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Theme.warning)
                                .accessibilityHidden(true)
                        } else if host != nil {
                            Text(settings.host.storageCapBytes.map(Formatters.bytes) ?? "Unlimited")
                                .font(AppFont.chip)
                                .foregroundStyle(Theme.accent)
                        }
                    }
                }

                Toggle("Allow Cellular Downloads", isOn: Binding(
                    get: { settings.storage.allowCellularDownloads },
                    set: { value in store.updateSettings { $0.storage.allowCellularDownloads = value } }
                ))
                .tint(Theme.accent)

                Toggle("Download on Play (Wi-Fi)", isOn: Binding(
                    get: { settings.storage.downloadOnPlayWifi },
                    set: { value in store.updateSettings { $0.storage.downloadOnPlayWifi = value } }
                ))
                .tint(Theme.accent)

                Toggle("Download on Play (Cellular)", isOn: Binding(
                    get: { settings.storage.downloadOnPlayCellular },
                    set: { value in store.updateSettings { $0.storage.downloadOnPlayCellular = value } }
                ))
                .tint(Theme.accent)

                Button {
                    guard !isMaintainingStorage else { return }
                    isMaintainingStorage = true
                    Task {
                        await downloadCenter.runStorageMaintenance()
                        isMaintainingStorage = false
                    }
                } label: {
                    HStack {
                        Text("Run Storage Planner Now")
                        Spacer()
                        if isMaintainingStorage {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }

            Section("Listening Stats") {
                LabeledContent("Smart Speed Saved") {
                    Text(Formatters.timeSaved(settings.stats.smartSpeedSavedSeconds + session.snapshot.smartSpeedSavedSeconds))
                        .font(AppFont.time)
                }
                LabeledContent("Ads & Intros Skipped") {
                    Text(Formatters.timeSaved(settings.stats.skipSavedSeconds))
                        .font(AppFont.time)
                }
                LabeledContent("Audiobooks Completed") {
                    Text("\(finishedBooks) / \(audiobooks.count)")
                        .font(AppFont.time)
                }
                LabeledContent("Episodes Completed") {
                    Text("\(finishedEpisodes)")
                        .font(AppFont.time)
                }
                LabeledContent("Subscribed Podcasts") {
                    Text("\(subscribedPodcasts.count)")
                        .font(AppFont.time)
                }
            }
        }
        .tabRoot("Settings", hidesNavigationBar: true)
        .feedback(self)
    }

    private func hostSubtitle(host: HostStatus?, reachable: Bool) -> String {
        guard let host, !host.endpointUrl.isEmpty else {
            return "Not configured"
        }
        if !host.driveMounted {
            return "\(host.driveName.isEmpty ? "Drive" : host.driveName) disconnected"
        }
        if !reachable {
            return "\(host.hostName.isEmpty ? "Mac" : host.hostName) unreachable"
        }
        let driveLabel = host.driveName.isEmpty ? "Drive" : host.driveName
        return "\(driveLabel) · \(Formatters.bytes(host.driveFreeBytes)) free"
    }

    @ViewBuilder
    private var smartSpeedOptions: some View {
        Text("Off").tag(SmartSpeedAnalyzer.Strength.off)
        Text("Gentle").tag(SmartSpeedAnalyzer.Strength.gentle)
        Text("Normal").tag(SmartSpeedAnalyzer.Strength.normal)
        Text("Strong").tag(SmartSpeedAnalyzer.Strength.strong)
    }

    private func speedRow(
        title: String,
        value: Double,
        tint: Color,
        onChange: @escaping (Double) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(Formatters.speed(value))
                    .font(AppFont.time)
                    .foregroundStyle(tint)
            }
            Slider(
                value: Binding(
                    get: { value },
                    set: { onChange(($0 * 20).rounded() / 20) }
                ),
                in: 0.5...3.0,
                step: 0.05
            )
            .tint(tint)
        }
    }
}
