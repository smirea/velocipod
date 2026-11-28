import Feedback
import SwiftUI

struct MiniPlayerBar: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    let session: PlayerSession
    let downloadProgress: [String: Double]

    var body: some View {
        Group {
            if let item = session.currentItem {
                activeBar(item: item)
            } else if let pending = session.pendingPlayItem {
                downloadingBar(item: pending, progress: downloadProgress[pending.id] ?? 0)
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
                            Text(session.activeChapter?.title ?? item.subtitle)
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
                    Image(systemName: session.snapshot.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 32, height: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.snapshot.isPlaying ? "Pause" : "Play")

                if !isInline {
                    Button {
                        session.skipForward()
                    } label: {
                        Image(systemName: "goforward.30")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 32, height: 32)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Skip forward")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isInline ? 6 : 8)
    }

    private func downloadingBar(item: PlayableItem, progress: Double) -> some View {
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
            Button {
                session.downloads.cancelDownload(mediaId: item.id)
                session.stop()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel download")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func miniArtwork(item: PlayableItem) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7)
                .fill(item.mediaKind == .audiobook ? Theme.audiobookAccent.opacity(0.22) : Theme.podcastAccent.opacity(0.22))
            Image(systemName: item.mediaKind == .audiobook ? "book.closed.fill" : "mic.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent)
        }
        .frame(width: 36, height: 36)
        .accessibilityHidden(true)
    }
}
