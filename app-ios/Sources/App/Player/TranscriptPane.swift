import Feedback
import SwiftUI

/// Read-along transcript for the loaded book: the playing sentence is highlighted and kept in view, tapping a
/// sentence seeks to it, and scrolling away stops following until "Follow Along".
struct TranscriptPane: View {
    let item: PlayableItem
    let transcriptKey: String
    let session: PlayerSession
    @Binding var pendingJump: PendingPositionJump?

    @State private var loaded: Loaded?
    @State private var failure: String?
    @State private var following = true
    @Observe(HostStatus.current, async: true) private var hostStatus

    private struct Loaded {
        let key: String
        let transcript: Transcript
        let paragraphs: [Transcript.Paragraph]
    }

    var body: some View {
        Group {
            if let loaded, loaded.key == transcriptKey {
                reader(loaded)
            } else if let failure {
                ContentUnavailableView {
                    Label("Transcript Unavailable", systemImage: "text.quote")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else {
                ProgressView("Loading Transcript")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: transcriptKey) { await load() }
        .feedback(self)
    }

    private func load() async {
        failure = nil
        do {
            let transcript = try await DownloadCenter.transcript(key: transcriptKey, hostEndpoint: hostStatus?.endpointUrl)
            loaded = Loaded(key: transcriptKey, transcript: transcript, paragraphs: transcript.paragraphs(chapters: item.chapters))
        } catch {
            failure = error.localizedDescription
        }
    }

    private func reader(_ loaded: Loaded) -> some View {
        let active = loaded.transcript.sentenceIndex(at: session.snapshot.currentTimeSeconds)
        let activeParagraph = active.flatMap { index in Self.paragraph(containing: index, in: loaded.paragraphs) }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(loaded.paragraphs) { paragraph in
                        TranscriptParagraphView(
                            paragraph: paragraph,
                            sentences: loaded.transcript.sentences[paragraph.sentences],
                            activeSentence: paragraph.id == activeParagraph?.id ? active : nil
                        )
                        .id(paragraph.id)
                    }
                    Text("Transcribed by \(loaded.transcript.engine)")
                        .font(AppFont.rowDetail)
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.vertical, 24)
                }
                .padding(.horizontal, Theme.margin)
                .padding(.bottom, 80)
            }
            .environment(\.openURL, OpenURLAction { url in
                guard let index = TranscriptParagraphView.sentenceIndex(from: url),
                      loaded.transcript.sentences.indices.contains(index) else { return .systemAction }
                let target = loaded.transcript.sentences[index].start
                let current = session.snapshot.currentTimeSeconds
                let perform = {
                    following = true
                    session.seek(to: target, recordUndo: true)
                }
                if PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: current, targetSeconds: target, isFinished: false) {
                    let targetChapter = item.chapters.last { target >= $0.startSeconds - 0.1 }?.title
                    pendingJump = PendingPositionJump(
                        mediaId: item.id,
                        mediaKind: item.mediaKind,
                        currentPositionSeconds: current,
                        currentChapterTitle: session.activeChapter?.title,
                        targetSeconds: target,
                        targetLabel: targetChapter,
                        perform: perform
                    )
                } else {
                    perform()
                }
                return .handled
            })
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { following = false }
            }
            .onAppear {
                if let id = activeParagraph?.id { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: activeParagraph?.id) { _, id in
                guard following, let id else { return }
                withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(id, anchor: .center) }
            }
            .overlay(alignment: .bottom) {
                if !following, let id = activeParagraph?.id {
                    Button {
                        following = true
                        withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(id, anchor: .center) }
                    } label: {
                        Label("Follow Along", systemImage: "text.line.first.and.arrowtriangle.forward")
                            .font(AppFont.chip)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.glass)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.default, value: following)
        }
    }

    private static func paragraph(containing sentence: Int, in paragraphs: [Transcript.Paragraph]) -> Transcript.Paragraph? {
        var low = 0
        var high = paragraphs.count
        while low < high {
            let mid = (low + high) / 2
            if paragraphs[mid].sentences.lowerBound <= sentence { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : paragraphs[low - 1]
    }
}

/// One paragraph as a single text, each sentence a link that seeks to it, so it wraps like prose.
private struct TranscriptParagraphView: View, Equatable {
    let paragraph: Transcript.Paragraph
    let sentences: ArraySlice<Transcript.Sentence>
    let activeSentence: Int?

    static let scheme = "velocipod-transcript"

    static func sentenceIndex(from url: URL) -> Int? {
        url.scheme == scheme ? Int(url.host() ?? "") : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = paragraph.chapterTitle {
                Text(title)
                    .font(AppFont.sectionTitle)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.top, paragraph.id == 0 ? 0 : 18)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(text)
                .font(.system(.body, design: .serif))
                .lineSpacing(5)
                .tint(Theme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .feedback("TranscriptParagraph", data: paragraph.id)
    }

    private var text: AttributedString {
        var result = AttributedString()
        for (index, sentence) in zip(sentences.indices, sentences) {
            var run = AttributedString(sentence.text + " ")
            run.link = URL(string: "\(Self.scheme)://\(index)")
            if index == activeSentence {
                run.foregroundColor = Theme.accent
                run.backgroundColor = Theme.accent.opacity(0.14)
            } else {
                run.foregroundColor = Theme.textPrimary
            }
            result.append(run)
        }
        return result
    }
}
