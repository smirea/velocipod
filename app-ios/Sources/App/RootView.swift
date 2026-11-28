import Feedback
import SwiftUI

enum AppTab: String, Hashable {
    case listen
    case podcasts
    case audiobooks
    case settings
}

enum ListenRoute: Hashable {
    case playlist(String)
    case audiobook(String)
}

private struct PresentedPDF: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

struct RootView: View {
    @Environment(LocalStore.self) private var store
    let session: PlayerSession
    let downloadCenter: DownloadCenter

    @State private var selectedTab: AppTab = .listen
    @State private var listenPath = NavigationPath()
    @State private var showingNewPlaylist = false
    @State private var presentedPDF: PresentedPDF?
    @State private var pdfError: String?

    private var podcastActions: PodcastPlaybackActions {
        PodcastPlaybackActions(
            onPlay: { item in session.play(item: item) },
            onQueueNext: { item in session.addToQueue(item, playNext: true) },
            onDownload: { item in downloadCenter.download(item: item, manual: true, allowCellularOverride: item.allowsCellular) },
            onRemoveDownload: { mediaId in downloadCenter.removeLocalFile(mediaId: mediaId, kind: .episode) },
            activeMediaId: session.activeMediaId,
            downloadProgress: downloadCenter.activeProgress,
            isPlaying: session.snapshot.isPlaying
        )
    }

    var body: some View {
        let hasMiniPlayer = session.currentItem != nil || session.pendingPlayItem != nil

        TabView(selection: $selectedTab) {
            Tab("Listen", systemImage: "headphones", value: .listen) {
                NavigationStack(path: $listenPath) {
                    ListenTabView(
                        session: session,
                        onOpenPlaylist: { playlist in listenPath.append(ListenRoute.playlist(playlist.id)) },
                        onCreatePlaylist: { showingNewPlaylist = true },
                        onOpenAudiobook: { book in listenPath.append(ListenRoute.audiobook(book.id)) },
                        onJumpToTab: { tab in selectedTab = tab }
                    ) { item, size in
                        CoverArtworkView(
                            key: item.coverKey ?? item.artworkURL?.absoluteString,
                            downloadCenter: downloadCenter,
                            cornerRadius: size >= 56 ? Theme.smallCornerRadius : Theme.tinyCornerRadius,
                            placeholderSymbol: item.mediaKind == .audiobook ? "book.closed.fill" : "dot.radiowaves.left.and.right",
                            tint: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
                        )
                        .frame(width: size, height: size)
                    }
                    .navigationDestination(for: ListenRoute.self) { route in
                        switch route {
                        case .playlist(let playlistId):
                            PlaylistDetailView(playlistId: playlistId, actions: podcastActions)
                        case .audiobook(let bookId):
                            AudiobookDetailView(
                                bookId: bookId,
                                downloadCenter: downloadCenter,
                                activeMediaId: session.activeMediaId,
                                isPlaying: session.snapshot.isPlaying,
                                onPlay: { session.play(item: $0) },
                                onQueueNext: { session.addToQueue($0, playNext: true) },
                                onPlayFrom: { session.play(item: $0, startAt: $1) }
                            )
                        }
                    }
                }
            }

            Tab("Podcasts", systemImage: "dot.radiowaves.left.and.right", value: .podcasts) {
                NavigationStack {
                    PodcastsTabView(
                        onPlay: { item in session.play(item: item) },
                        onQueueNext: { item in session.addToQueue(item, playNext: true) },
                        onDownload: { item in downloadCenter.download(item: item, manual: true, allowCellularOverride: item.allowsCellular) },
                        onRemoveDownload: { mediaId in downloadCenter.removeLocalFile(mediaId: mediaId, kind: .episode) },
                        activeMediaId: session.activeMediaId,
                        downloadProgress: downloadCenter.activeProgress,
                        isPlaying: session.snapshot.isPlaying
                    )
                }
            }

            Tab("Audiobooks", systemImage: "book.closed", value: .audiobooks) {
                NavigationStack {
                    AudiobooksTabView(
                        onPlay: { item in session.play(item: item) },
                        onQueueNext: { item in session.addToQueue(item, playNext: true) },
                        downloadCenter: downloadCenter,
                        activeMediaId: session.activeMediaId,
                        isPlaying: session.snapshot.isPlaying,
                        onPlayFrom: { item, pos in session.play(item: item, startAt: pos) }
                    )
                }
            }

            Tab("Settings", systemImage: "gearshape", value: .settings) {
                NavigationStack {
                    SettingsTabView(session: session, downloads: downloadCenter) {
                        StorageManagerView(downloadCenter: downloadCenter)
                    }
                }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: hasMiniPlayer) {
            MiniPlayerBar(session: session, downloadCenter: downloadCenter)
        }
        .sheet(isPresented: Binding(
            get: { session.isNowPlayingPresented },
            set: { session.isNowPlayingPresented = $0 }
        )) {
            NowPlayingSheet(
                session: session,
                downloadCenter: downloadCenter,
                onOpenPDF: { bookId, pdfKey, title in
                    openCompanionPDF(bookId: bookId, pdfKey: pdfKey, title: title)
                }
            )
        }
        .sheet(isPresented: $showingNewPlaylist) {
            SmartPlaylistEditorSheet(playlist: nil)
        }
        .sheet(item: $presentedPDF) { pdf in
            PDFViewerSheet(url: pdf.url, title: pdf.title)
        }
        .alert(
            "Download Over Cellular?",
            isPresented: Binding(
                get: { session.pendingCellularPrompt != nil },
                set: { if !$0 { session.pendingCellularPrompt = nil } }
            ),
            presenting: session.pendingCellularPrompt
        ) { item in
            Button("Download Once (\(Formatters.bytes(item.audioSizeBytes)))") {
                session.confirmCellularDownloadOnce()
            }
            Button("Always Allow for \(item.mediaKind == .audiobook ? "This Book" : "This Podcast")") {
                session.confirmCellularAlwaysAllow()
            }
            Button("Queue for Wi-Fi") {
                session.queueForWiFiInstead()
            }
            Button("Cancel", role: .cancel) {
                session.pendingCellularPrompt = nil
            }
        } message: { item in
            Text("Cellular downloads are currently off. Download \"\(item.title)\" now over cellular, or queue it for Wi-Fi?")
        }
        .alert(
            "Could Not Open PDF",
            isPresented: Binding(
                get: { pdfError != nil },
                set: { if !$0 { pdfError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { pdfError = nil }
        } message: {
            Text(pdfError ?? "")
        }
        .feedback(self)
    }

    private func openCompanionPDF(bookId: String, pdfKey: String, title: String) {
        Task {
            do {
                let url = try await downloadCenter.downloadCompanionPDF(bookId: bookId, pdfKey: pdfKey)
                session.isNowPlayingPresented = false
                presentedPDF = PresentedPDF(url: url, title: title)
            } catch {
                pdfError = error.localizedDescription
            }
        }
    }
}
