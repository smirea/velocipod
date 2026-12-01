import SwiftUI

struct WatchRootView: View {
    @Environment(PhoneConnection.self) private var connection

    var body: some View {
        NavigationStack {
            if let nowPlaying = connection.nowPlaying {
                // Horizontal pages keep the Digital Crown free for the speed sheet and the chapter list.
                TabView {
                    ControlsPage(nowPlaying: nowPlaying)
                        .containerBackground(for: .tabView) { ArtworkBackdrop(nowPlaying: nowPlaying) }
                    DetailsPage(nowPlaying: nowPlaying)
                        .containerBackground(for: .tabView) { ArtworkBackdrop(nowPlaying: nowPlaying) }
                }
                .tabViewStyle(.page)
            } else {
                ContentUnavailableView {
                    Label("Nothing Playing", systemImage: "headphones")
                } description: {
                    Text(connection.isReachable || !connection.hasHeardFromPhone
                        ? "Play something in Velocipod on your iPhone."
                        : "Can't reach your iPhone.")
                }
            }
        }
    }
}

struct ArtworkView: View {
    @Environment(PhoneConnection.self) private var connection
    let nowPlaying: WatchNowPlaying
    var cornerRadius: CGFloat = 12

    var body: some View {
        Group {
            if let artwork = connection.artwork, artwork.itemId == nowPlaying.itemId {
                Image(uiImage: artwork.image)
                    .resizable()
                    .scaledToFill()
            } else {
                let tint = nowPlaying.isAudiobook ? WatchTheme.audiobookAccent : WatchTheme.accent
                Rectangle()
                    .fill(tint.gradient)
                    .overlay {
                        Image(systemName: nowPlaying.isAudiobook ? "book.closed.fill" : "waveform")
                            .font(.title)
                            .foregroundStyle(.white.opacity(0.85))
                    }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }
}

/// The artwork blurred behind both pages, like the iPhone's Now Playing, or the accent color until it arrives.
private struct ArtworkBackdrop: View {
    @Environment(PhoneConnection.self) private var connection
    let nowPlaying: WatchNowPlaying

    var body: some View {
        if let artwork = connection.artwork, artwork.itemId == nowPlaying.itemId {
            Image(uiImage: artwork.image)
                .resizable()
                .scaledToFill()
                .blur(radius: 24)
                .overlay(.black.opacity(0.45))
        } else {
            LinearGradient(colors: [WatchTheme.accent.opacity(0.45), .black], startPoint: .top, endPoint: .bottom)
        }
    }
}
