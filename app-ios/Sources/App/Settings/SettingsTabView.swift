import Feedback
import SwiftUI

struct SettingsTabView<StorageDestination: View>: View {
    @Environment(LocalStore.self) private var store
    let session: PlayerSession
    let downloads: any DownloadCenterProtocol
    @ViewBuilder let storageDestination: () -> StorageDestination

    @Observe(AppSettings.current, async: true) private var settings
    @Observe(LocalMedia.all, async: true) private var localMedia
    @Observe(MediaState.all, async: true) private var mediaStates
    @Observe(Audiobook.summaries, async: true) private var audiobooks
    @Observe(Podcast.subscribed, async: true) private var subscribedPodcasts

    @State private var isSyncing = false
    @State private var isMaintainingStorage = false

    var body: some View {
        let downloadedItems = localMedia.filter { $0.state == .downloaded }
        let downloadedBytes = downloadedItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
        let finishedBooks = mediaStates.count { $0.mediaKind == .audiobook && $0.isFinished }
        let finishedEpisodes = mediaStates.count { $0.mediaKind == .episode && $0.isFinished }

        Form {
            Section {
                NavigationLink {
                    ChangelogView()
                } label: {
                    Label("Changelog", systemImage: "clock.arrow.circlepath")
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

            Section("Podcasts Global Rules") {
                Toggle("Auto-Download New Episodes", isOn: Binding(
                    get: { settings.podcasts.autoDownloadNewEpisodes },
                    set: { value in store.updateSettings { $0.podcasts.autoDownloadNewEpisodes = value } }
                ))
                .tint(Theme.accent)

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
            }

            Section("Storage & Downloads") {
                NavigationLink {
                    storageDestination()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Manage Storage & Budget")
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
                        await downloads.runStorageMaintenance()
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
                LabeledContent("Intros / Outros Skipped") {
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

            Section("Sync & Feedback") {
                LabeledContent("Server") {
                    Text(AppEnvironment.apiURL.host() ?? AppEnvironment.apiURL.absoluteString)
                        .font(AppFont.time)
                        .foregroundStyle(Theme.textSecondary)
                }
                LabeledContent("Sync Cursor") {
                    Text("#\(store.syncPosition.cursor) · \(store.syncPosition.space)")
                        .font(AppFont.time)
                        .foregroundStyle(Theme.textSecondary)
                }
                if let lastSync = store.lastSyncedAt {
                    LabeledContent("Last Synced") {
                        Text(lastSync, style: .relative)
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                if store.pendingWrites > 0 {
                    LabeledContent("Pending Writes") {
                        Text("\(store.pendingWrites)")
                            .font(AppFont.time)
                            .foregroundStyle(Theme.warning)
                    }
                }

                Button {
                    guard !isSyncing else { return }
                    isSyncing = true
                    Task {
                        await store.client.sync()
                        isSyncing = false
                    }
                } label: {
                    HStack {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if isSyncing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }

                Button {
                    Feedback.present()
                } label: {
                    Label("Send Feedback", systemImage: "bubble.left.and.exclamationmark.bubble.right")
                }
            }
        }
        .screenTitle("Settings")
        .feedback(self)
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
