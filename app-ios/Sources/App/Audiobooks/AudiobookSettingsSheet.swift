import Feedback
import SwiftUI

/// Per-book overrides. `nil` means "use the audiobook default from Settings".
struct AudiobookSettingsSheet: View {
    let bookId: String
    let downloadCenter: DownloadCenter

    @Environment(LocalStore.self) private var store
    @Environment(PlayerSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Observe private var entry: AudiobookEntry?
    @Observe(AppSettings.current) private var settings
    @State private var confirmsOffload = false
    @State private var pendingJump: PendingPositionJump?

    private static let speeds: [Double] = [0.8, 0.9, 1.0, 1.1, 1.2, 1.25, 1.3, 1.4, 1.5, 1.6, 1.75, 2.0, 2.25, 2.5, 3.0]

    init(bookId: String, downloadCenter: DownloadCenter) {
        self.bookId = bookId
        self.downloadCenter = downloadCenter
        _entry = Observe(AudiobookEntry.byId(bookId))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let entry {
                    playback(entry)
                    downloads(entry)
                    progress(entry)
                }
            }
            .detailTitle("Book Settings", subtitle: entry?.book.title)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .alert("Remove Download?", isPresented: $confirmsOffload) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    downloadCenter.removeLocalFile(mediaId: bookId, kind: .audiobook)
                }
            } message: {
                Text("Frees \(Formatters.bytes(entry?.local?.sizeBytes ?? 0)). Progress and bookmarks stay synced.")
            }
            .positionJumpAlert($pendingJump, session: session)
        }
        .presentationDetents([.medium, .large])
        .feedback(self)
    }

    private func update(_ change: @escaping @Sendable (inout MediaOverrides) -> Void) {
        store.updateMediaState(id: bookId, kind: .audiobook) { change(&$0.overrides) }
    }

    @ViewBuilder
    private func playback(_ entry: AudiobookEntry) -> some View {
        let overrides = entry.state?.overrides ?? MediaOverrides()
        Section {
            Picker("Speed", selection: Binding(
                get: { overrides.speed },
                set: { value in update { $0.speed = value } }
            )) {
                Text("Default (\(Formatters.speed(settings.playback.audiobookSpeed)))").tag(Double?.none)
                ForEach(Self.speeds, id: \.self) { speed in
                    Text(Formatters.speed(speed)).tag(Optional(speed))
                }
            }
            Picker("Smart Speed", selection: Binding(
                get: { overrides.smartSpeed },
                set: { value in update { $0.smartSpeed = value } }
            )) {
                Text("Default (\(settings.playback.audiobookSmartSpeed.rawValue.capitalized))").tag(SmartSpeedAnalyzer.Strength?.none)
                ForEach(SmartSpeedAnalyzer.Strength.allCases, id: \.self) { strength in
                    Text(strength.rawValue.capitalized).tag(Optional(strength))
                }
            }
            Picker("Voice Boost", selection: Binding(
                get: { overrides.voiceBoost },
                set: { value in update { $0.voiceBoost = value } }
            )) {
                Text("Default (\(settings.playback.audiobookVoiceBoost ? "On" : "Off"))").tag(Bool?.none)
                Text("On").tag(Optional(true))
                Text("Off").tag(Optional(false))
            }
        } header: {
            Text("Playback")
        } footer: {
            if let lufs = entry.book.integratedLufs {
                Text("Measured at \(String(format: "%.1f", lufs)) LUFS; Voice Boost levels it toward -14 LUFS.")
            }
        }
    }

    @ViewBuilder
    private func downloads(_ entry: AudiobookEntry) -> some View {
        let overrides = entry.state?.overrides ?? MediaOverrides()
        Section {
            Picker("Cellular Downloads", selection: Binding(
                get: { overrides.cellularOverride },
                set: { value in update { $0.cellularOverride = value } }
            )) {
                ForEach(CellularPolicy.allCases, id: \.self) { policy in
                    Text(policy == .inherit ? "Default (\(settings.storage.allowCellularDownloads ? "Allowed" : "Wi-Fi Only"))" : policy.label).tag(policy)
                }
            }
            Picker("Download Priority", selection: Binding(
                get: { overrides.priority },
                set: { value in update { $0.priority = value } }
            )) {
                ForEach(DownloadPriority.allCases.reversed(), id: \.self) { priority in
                    Text(priority.label).tag(priority)
                }
            }
            Toggle("Keep Offline", isOn: Binding(
                get: { entry.isPinned },
                set: { downloadCenter.setPinned($0, mediaId: bookId, kind: .audiobook) }
            ))
            .tint(Theme.audiobookAccent)
            if entry.isDownloaded {
                Button("Remove Download (\(Formatters.bytes(entry.local?.sizeBytes ?? 0)))", systemImage: "trash", role: .destructive) {
                    confirmsOffload = true
                }
            }
        } header: {
            Text("Downloads")
        } footer: {
            Text("Kept-offline books are never removed to save space. Higher priority books are downloaded first and removed last.")
        }
    }

    private func progress(_ entry: AudiobookEntry) -> some View {
        Section("Progress") {
            Button(entry.isFinished ? "Mark as Unfinished" : "Mark as Finished", systemImage: entry.isFinished ? "arrow.uturn.backward.circle" : "checkmark.circle") {
                session.setPlayed(!entry.isFinished, id: bookId, kind: .audiobook)
            }
            Button(entry.isArchived ? "Unarchive" : "Archive", systemImage: entry.isArchived ? "tray.and.arrow.up" : "archivebox") {
                session.setArchived(!entry.isArchived, id: bookId, kind: .audiobook)
            }
            if !entry.isFinished, entry.positionSeconds > 5 {
                Button("Start Over", systemImage: "backward.end.circle") {
                    let currentPosition = session.currentItem?.id == bookId
                        ? session.snapshot.currentTimeSeconds
                        : entry.positionSeconds
                    if PlaybackPlaceGuard.requiresConfirmation(
                        currentPositionSeconds: currentPosition,
                        targetSeconds: 0,
                        isFinished: entry.isFinished,
                        isArchived: entry.isArchived
                    ) {
                        let currentChapter = entry.chapterIndex(at: currentPosition).map { entry.book.chapters[$0].title }
                        pendingJump = PendingPositionJump(
                            mediaId: bookId,
                            mediaKind: .audiobook,
                            currentPositionSeconds: currentPosition,
                            currentChapterTitle: currentChapter,
                            targetSeconds: 0,
                            targetLabel: "the beginning",
                            confirmTitle: "Start Over",
                            bookmarkConfirmTitle: "Bookmark Place & Start Over"
                        ) {
                            session.resetProgress(id: bookId, kind: .audiobook)
                        }
                    } else {
                        session.resetProgress(id: bookId, kind: .audiobook)
                    }
                }
            }
        }
    }
}
