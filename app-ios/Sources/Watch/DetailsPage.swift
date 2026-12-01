import SwiftUI

struct DetailsPage: View {
    @Environment(PhoneConnection.self) private var connection
    let nowPlaying: WatchNowPlaying

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let activeChapter = nowPlaying.activeChapterIndex(at: nowPlaying.position(at: context.date))
            List {
                VStack(spacing: 6) {
                    ArtworkView(nowPlaying: nowPlaying)
                        .frame(maxWidth: 120)
                    Text(nowPlaying.title)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    if !nowPlaying.subtitle.isEmpty {
                        Text(nowPlaying.subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)

                if !nowPlaying.chapters.isEmpty {
                    Section("Chapters") {
                        ForEach(nowPlaying.chapters.indices, id: \.self) { index in
                            ChapterRow(chapter: nowPlaying.chapters[index], isActive: index == activeChapter)
                        }
                    }
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { nowPlaying.voiceBoost },
                        set: { connection.send(.setVoiceBoost($0)) }
                    )) {
                        Label("Voice Boost", systemImage: "waveform.path.ecg")
                    }
                    .tint(WatchTheme.voiceBoost)

                    NavigationLink {
                        SleepTimerList(selected: nowPlaying.sleepTimer)
                    } label: {
                        SleepTimerRow(nowPlaying: nowPlaying, now: context.date)
                    }
                }
            }
        }
    }
}

private struct ChapterRow: View {
    @Environment(PhoneConnection.self) private var connection
    let chapter: WatchNowPlaying.Chapter
    let isActive: Bool

    var body: some View {
        Button {
            connection.send(.seek(chapter.startSeconds))
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(chapter.title)
                        .font(.footnote.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? WatchTheme.accent : .primary)
                        .lineLimit(2)
                    Text(WatchFormat.clock(max(0, chapter.endSeconds - chapter.startSeconds)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if isActive {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(WatchTheme.accent)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

private struct SleepTimerRow: View {
    let nowPlaying: WatchNowPlaying
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Label("Sleep Timer", systemImage: nowPlaying.sleepTimer == .off ? "moon.zzz" : "moon.zzz.fill")
            Group {
                if let endsAt = nowPlaying.sleepTimerEndsAt, endsAt > now {
                    Text(timerInterval: now...endsAt, countsDown: true)
                } else {
                    Text(nowPlaying.sleepTimer.label)
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private struct SleepTimerList: View {
    @Environment(PhoneConnection.self) private var connection
    @Environment(\.dismiss) private var dismiss
    let selected: SleepTimerOption

    var body: some View {
        List(SleepTimerOption.choices, id: \.self) { option in
            Button {
                connection.send(.setSleepTimer(option))
                dismiss()
            } label: {
                HStack {
                    Text(option.label)
                    Spacer()
                    if option == selected {
                        Image(systemName: "checkmark")
                            .foregroundStyle(WatchTheme.accent)
                    }
                }
            }
            .accessibilityAddTraits(option == selected ? .isSelected : [])
        }
        .navigationTitle("Sleep Timer")
    }
}
