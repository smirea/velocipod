import Feedback
import SwiftUI

struct MiniPlayerBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Observe(AppSettings.current) private var settings
    let session: PlayerSession
    let downloadCenter: DownloadCenter

    var body: some View {
        Group {
            if let item = session.currentItem {
                activeBar(item: item)
            } else if let pending = session.pendingPlayItem {
                DownloadingMiniBar(
                    item: pending,
                    progressSlot: downloadCenter.progressSlot(for: pending.id),
                    onCancel: {
                        session.downloads.cancelDownload(mediaId: pending.id)
                        session.stop()
                    }
                )
            } else if let prompt = session.finishedPrompt {
                FinishedMiniBar(prompt: prompt, session: session, isInline: placement == .inline)
            }
        }
        .feedback(self)
    }

    private func activeBar(item: PlayableItem) -> some View {
        let isInline = placement == .inline
        return HStack(spacing: 12) {
            Button {
                session.isNowPlayingPresented = true
            } label: {
                HStack(spacing: 10) {
                    miniArtwork(item: item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(AppFont.rowTitle)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        if !isInline {
                            Text(session.activeChapterTitle ?? item.subtitle)
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Now Playing for \(item.title)")

            HStack(spacing: 14) {
                Button {
                    session.togglePlayPause()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.isPlaying ? "Pause" : "Play")

                if !isInline {
                    Button {
                        session.skipForward()
                    } label: {
                        Image(systemName: "goforward.\(settings.playback.skipForwardSeconds)")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Skip forward \(settings.playback.skipForwardSeconds) seconds")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isInline ? 6 : 8)
    }

    @ViewBuilder
    private func miniArtwork(item: PlayableItem) -> some View {
        CoverArtworkView(
            key: item.coverKey ?? item.artworkURL?.absoluteString,
            downloadCenter: downloadCenter,
            cornerRadius: 7,
            placeholderSymbol: item.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
            tint: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent,
            targetPixels: 120
        )
        .frame(width: 36, height: 36)
    }
}

private struct DownloadingMiniBar: View {
    let item: PlayableItem
    let progressSlot: DownloadProgressSlot
    let onCancel: () -> Void

    var body: some View {
        let progress = progressSlot.fraction ?? 0
        HStack(spacing: 10) {
            ProgressView(value: progress)
                .progressViewStyle(.circular)
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Downloading \(item.title)")
                    .font(AppFont.rowTitle)
                    .lineLimit(1)
                Text("\(Int((progress * 100).rounded()))% — will play when ready")
                    .font(AppFont.rowDetail)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel download")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

/// The mini player's slot after an item ends with nothing continuing it: Next Episode or Back to, from any tab.
private struct FinishedMiniBar: View {
    let prompt: FinishedPrompt
    let session: PlayerSession
    let isInline: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Label(
                    prompt.wasArchived ? "Archived" : "Finished",
                    systemImage: prompt.wasArchived ? "archivebox.fill" : "checkmark.circle.fill"
                )
                    .font(AppFont.badge)
                    .foregroundStyle(prompt.wasArchived ? Theme.warning : Theme.success)
                if !isInline {
                    Text(prompt.finished.title)
                        .font(AppFont.rowTitle)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if let next = prompt.next {
                    choice("Next", systemImage: "forward.end.fill", item: next, accessibility: "Next episode")
                }
                if let back = prompt.back {
                    choice("Back", systemImage: "arrow.uturn.backward", item: back, accessibility: "Back to")
                }
            }
            .labelStyle(.titleAndIcon)
            .fixedSize()
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, isInline ? 4 : 6)
        .feedback(self)
    }

    private func choice(_ title: String, systemImage: String, item: PlayableItem, accessibility: String) -> some View {
        Button {
            session.play(item: item)
        } label: {
            Label(title, systemImage: systemImage)
        }
        .chipButton()
        .accessibilityLabel("\(accessibility) \(item.title)")
    }
}
