import Feedback
import SwiftUI

/// Per-show overrides. "Default" rows inherit the global setting shown in parentheses; every change
/// writes straight to the synced `podcasts.overrides` column.
struct PodcastSettingsSheet: View {
    @Environment(LocalStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let podcast: Podcast
    let settings: AppSettings
    let onUnsubscribed: () -> Void

    @State private var overrides: PodcastOverrides
    @State private var confirmingUnsubscribe = false
    @State private var unsubscribing = false
    @State private var error: String?

    private static let speeds: [Double] = [0.8, 1.0, 1.1, 1.2, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 1.8, 2.0, 2.25, 2.5, 3.0]
    private static let skipSteps: [Double] = [0, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 300]

    init(podcast: Podcast, settings: AppSettings, onUnsubscribed: @escaping () -> Void) {
        self.podcast = podcast
        self.settings = settings
        self.onUnsubscribed = onUnsubscribed
        _overrides = State(initialValue: podcast.overrides)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Playback") {
                    Picker("Speed", selection: $overrides.speed) {
                        Text("Default (\(Formatters.speed(settings.playback.podcastSpeed)))").tag(Double?.none)
                        ForEach(Self.speeds, id: \.self) { Text(Formatters.speed($0)).tag(Double?.some($0)) }
                    }
                    Picker("Smart Speed", selection: $overrides.smartSpeed) {
                        Text("Default (\(settings.playback.podcastSmartSpeed.rawValue.capitalized))").tag(SmartSpeedAnalyzer.Strength?.none)
                        ForEach(SmartSpeedAnalyzer.Strength.allCases, id: \.self) {
                            Text($0.rawValue.capitalized).tag(SmartSpeedAnalyzer.Strength?.some($0))
                        }
                    }
                    Picker("Voice Boost", selection: $overrides.voiceBoost) {
                        Text("Default (\(settings.playback.podcastVoiceBoost ? "On" : "Off"))").tag(Bool?.none)
                        Text("On").tag(Bool?.some(true))
                        Text("Off").tag(Bool?.some(false))
                    }
                }

                Section {
                    Picker("Skip Ads", selection: $overrides.adSkipping) {
                        Text("Default (\(settings.host.adSkippingEnabled ? "On" : "Off"))").tag(Bool?.none)
                        Text("On").tag(Bool?.some(true))
                        Text("Off").tag(Bool?.some(false))
                    }
                    Picker("Skip Intro", selection: $overrides.introSkipSeconds) {
                        ForEach(Self.skipSteps, id: \.self) { Text(skipLabel($0)).tag($0) }
                    }
                    Picker("Skip Outro", selection: $overrides.outroSkipSeconds) {
                        ForEach(Self.skipSteps, id: \.self) { Text(skipLabel($0)).tag($0) }
                    }
                } header: {
                    Text("Skips")
                } footer: {
                    Text("Skips detected ads via your Home Server, plus the first and last seconds of every episode.")
                }

                Section("Downloads") {
                    Picker("Auto-Download", selection: $overrides.autoDownload) {
                        Text("Default (\(settings.podcasts.autoDownloadNewEpisodes ? "On" : "Off"))").tag(Bool?.none)
                        Text("On").tag(Bool?.some(true))
                        Text("Off").tag(Bool?.some(false))
                    }
                    Picker("Keep", selection: $overrides.keepLimit) {
                        Text("Default (\(settings.podcasts.defaultKeepLimit.label))").tag(EpisodeKeepLimit?.none)
                        ForEach(EpisodeKeepLimit.allCases, id: \.self) { Text($0.label).tag(EpisodeKeepLimit?.some($0)) }
                    }
                    Picker("Delete Played", selection: $overrides.autoDeletePlayed) {
                        Text("Default (\(settings.podcasts.defaultAutoDelete.label))").tag(AutoDeletePolicy?.none)
                        ForEach(AutoDeletePolicy.allCases, id: \.self) { Text($0.label).tag(AutoDeletePolicy?.some($0)) }
                    }
                    Picker("Cellular", selection: $overrides.cellularOverride) {
                        ForEach(CellularPolicy.allCases, id: \.self) { policy in
                            Text(policy == .inherit
                                ? "Default (\(settings.storage.allowCellularDownloads ? "Allow" : "Wi-Fi Only"))"
                                : policy.label
                            ).tag(policy)
                        }
                    }
                    Picker("Priority", selection: $overrides.priority) {
                        ForEach(DownloadPriority.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }

                Section("Episodes") {
                    Picker("Sort Order", selection: $overrides.sortOrder) {
                        ForEach(PodcastSortOrder.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Button("Reset to Defaults") { overrides = PodcastOverrides() }
                        .disabled(overrides == PodcastOverrides())
                }

                Section {
                    Button(role: .destructive) {
                        confirmingUnsubscribe = true
                    } label: {
                        if unsubscribing {
                            ProgressView()
                        } else {
                            Text("Unsubscribe")
                        }
                    }
                    .disabled(unsubscribing)
                } footer: {
                    Text("Played history and progress are kept, so resubscribing picks up where you left off.")
                }
            }
            .detailTitle(podcast.title, subtitle: "Podcast Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .onChange(of: overrides) { _, next in
                store.edit(Podcast.self, id: podcast.id) { $0.overrides = next }
            }
            .alert("Unsubscribe from \(podcast.title)?", isPresented: $confirmingUnsubscribe) {
                Button("Unsubscribe", role: .destructive) { Task { await unsubscribe() } }
                Button("Cancel", role: .cancel) {}
            }
            .alert("Couldn't Unsubscribe", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
        .feedback(self)
    }

    private func skipLabel(_ seconds: Double) -> String {
        seconds == 0 ? "Off" : seconds < 60 ? "\(Int(seconds))s" : Formatters.clock(seconds)
    }

    private func unsubscribe() async {
        unsubscribing = true
        defer { unsubscribing = false }
        do {
            try await PodcastService().unsubscribe(podcastId: podcast.id)
            dismiss()
            onUnsubscribed()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
