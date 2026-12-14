import Feedback
import SwiftUI

enum NowPlayingPane: String, CaseIterable, Identifiable {
    case player = "Player"
    case transcript = "Transcript"
    case chapters = "Chapters"
    case info = "Info"
    case effects = "Effects"

    var id: String { rawValue }
}

struct NowPlayingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(LocalStore.self) private var store
    let session: PlayerSession
    let downloadCenter: DownloadCenter
    let onOpenPDF: ((String, String, String) -> Void)?

    @State private var selectedPane: NowPlayingPane = .player
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var showSleepSheet = false
    @State private var showBookmarkAlert = false
    @State private var bookmarkNote = ""
    @State private var pendingJump: PendingPositionJump?

    @Observe(AppSettings.current) private var settings

    var body: some View {
        NavigationStack {
            Group {
                if let item = session.currentItem {
                    VStack(spacing: 0) {
                        Picker("Now Playing View", selection: $selectedPane) {
                            ForEach(NowPlayingPane.allCases.filter { $0 != .transcript || item.transcriptKey != nil }) { pane in
                                Text(pane.rawValue).tag(pane)
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, Theme.margin)
                        .padding(.top, 8)
                        .padding(.bottom, 12)

                        switch selectedPane {
                        case .player:
                            playerPane(item: item)
                        case .transcript:
                            if let key = item.transcriptKey {
                                TranscriptPane(item: item, transcriptKey: key, session: session, pendingJump: $pendingJump)
                            } else {
                                playerPane(item: item)
                            }
                        case .chapters:
                            chaptersPane(item: item)
                        case .info:
                            infoPane(item: item)
                        case .effects:
                            effectsPane(item: item)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let label = session.undoSeekLabel {
                            Button {
                                session.undoLargeSeek()
                            } label: {
                                Label(label, systemImage: "arrow.uturn.backward")
                                    .font(AppFont.chip)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.glass)
                            .padding(.bottom, 18)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                } else {
                    ContentUnavailableView("Nothing Playing", systemImage: "headphones")
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(role: .close) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showBookmarkAlert = true
                    } label: {
                        Image(systemName: "bookmark.fill")
                    }
                    .accessibilityLabel("Add Bookmark")
                    .disabled(session.currentItem == nil)
                }
            }
        }
        .alert("Add Bookmark", isPresented: $showBookmarkAlert) {
            TextField("Optional note", text: $bookmarkNote)
            Button("Save") {
                session.addBookmark(note: bookmarkNote)
                bookmarkNote = ""
            }
            Button("Cancel", role: .cancel) { bookmarkNote = "" }
        } message: {
            Text("Bookmark at \(Formatters.clock(session.snapshot.currentTimeSeconds))")
        }
        .sheet(isPresented: $showSleepSheet) {
            sleepTimerSheet
                .presentationDetents([.medium])
        }
        .positionJumpAlert($pendingJump, session: session)
        .feedback(self)
    }

    // MARK: - Player Pane

    private func playerPane(item: PlayableItem) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            let wide = size.width >= 560 && size.width > size.height
            let tight = size.height < 560
            let spacing: CGFloat = tight ? 12 : 22
            let layout = wide ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: spacing))
            let cover = wide
                ? min(320, size.width * 0.41, max(100, size.height - 32))
                : min(310, max(100, size.height - (tight ? 300 : 350)))

            ScrollView {
                layout {
                    CoverArtworkView(item: item, downloadCenter: downloadCenter, cornerRadius: 20, targetPixels: 900)
                        .frame(maxWidth: cover)
                        .shadow(color: .black.opacity(0.2), radius: 18, y: 10)
                        .feedback("Artwork", data: item.title)
                    playerControls(item: item, spacing: spacing)
                        .frame(maxWidth: 480)
                }
                .padding(.horizontal, wide ? Theme.margin : 0)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .feedback("PlayerPane", data: item.title)
    }

    private func playerControls(item: PlayableItem, spacing: CGFloat) -> some View {
        let position = isScrubbing ? scrubPosition : session.snapshot.currentTimeSeconds
        let duration = max(1, session.snapshot.durationSeconds > 0 ? session.snapshot.durationSeconds : item.durationSeconds)
        let rate = item.effectiveConfig.speed

        return VStack(spacing: spacing) {
            VStack(spacing: 4) {
                Text(item.title)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(session.activeChapterTitle ?? item.subtitle)
                    .font(AppFont.rowTitle)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, Theme.margin)

            let adSegments = item.skipSegments.filter { $0.enabled && ($0.kind == .ad || $0.kind == .sponsor) }
            let adTotalSeconds = adSegments.reduce(0.0) { $0 + max(0, $1.endSeconds - $1.startSeconds) }

            VStack(spacing: 6) {
                PlaybackScrubber(
                    position: position,
                    duration: duration,
                    adSegments: adSegments,
                    isScrubbing: $isScrubbing,
                    scrubPosition: $scrubPosition
                ) { target in
                    session.seek(to: target, recordUndo: true)
                }

                HStack {
                    Text(Formatters.clock(position))
                        .font(AppFont.time)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    if let chapter = session.activeChapter, item.mediaKind == .audiobook {
                        Text("\(Formatters.remaining(max(0, chapter.endSeconds - position), rate: rate)) in ch.")
                            .font(AppFont.rowDetail)
                            .foregroundStyle(Theme.textTertiary)
                        Spacer()
                    } else if !adSegments.isEmpty {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Theme.adSkip)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text("\(adSegments.count) \(adSegments.count == 1 ? "ad" : "ads") · \(Formatters.timeSaved(adTotalSeconds))")
                                .font(AppFont.rowDetail)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(adSegments.count) \(adSegments.count == 1 ? "ad" : "ads") skipped, \(Formatters.timeSaved(adTotalSeconds))")
                        Spacer()
                    }
                    Text("-\(Formatters.clock(max(0, (duration - position) / max(0.5, rate))))")
                        .font(AppFont.time)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, Theme.margin)

            GlassEffectContainer(spacing: 24) {
                HStack(spacing: 20) {
                    Button { session.skipBackward() } label: {
                        Image(systemName: "gobackward.\(settings.playback.skipBackSeconds)")
                            .font(.system(size: 26, weight: .semibold))
                            .frame(width: 56, height: 56)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Skip back \(settings.playback.skipBackSeconds) seconds")

                    Button { session.togglePlayPause() } label: {
                        Image(systemName: session.snapshot.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .frame(width: 74, height: 74)
                    }
                    .prominentButton()
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(session.snapshot.isPlaying ? "Pause" : "Play")

                    Button { session.skipForward() } label: {
                        Image(systemName: "goforward.\(settings.playback.skipForwardSeconds)")
                            .font(.system(size: 26, weight: .semibold))
                            .frame(width: 56, height: 56)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Skip forward \(settings.playback.skipForwardSeconds) seconds")
                }
            }

            ViewThatFits(in: .horizontal) {
                shortcuts(item: item)
                shortcuts(item: item).labelStyle(.iconOnly)
            }
        }
    }

    private func shortcuts(item: PlayableItem) -> some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    selectedPane = .effects
                } label: {
                    Text(Formatters.speed(item.effectiveConfig.speed))
                }
                .chipButton()
                .accessibilityLabel("Playback speed \(Formatters.speed(item.effectiveConfig.speed))")

                if item.effectiveConfig.smartSpeed != .off {
                    Button { selectedPane = .effects } label: {
                        Label("Smart", systemImage: "bolt.fill")
                    }
                    .chipButton()
                    .tint(Theme.smartSpeed)
                    .accessibilityLabel("Smart Speed")
                }

                if item.effectiveConfig.voiceBoost {
                    Button { selectedPane = .effects } label: {
                        Label("Boost", systemImage: "waveform.path.ecg")
                    }
                    .chipButton()
                    .tint(Theme.voiceBoost)
                    .accessibilityLabel("Voice Boost")
                }

                Button {
                    showSleepSheet = true
                } label: {
                    if let rem = session.sleepTimerRemainingSeconds {
                        Label(Formatters.clock(rem), systemImage: "moon.zzz.fill")
                    } else if session.sleepTimer != .off {
                        Label("Sleep", systemImage: "moon.zzz.fill")
                    } else {
                        Image(systemName: "moon.zzz")
                    }
                }
                .chipButton()
                .accessibilityLabel("Sleep timer")
            }
        }
    }

    // MARK: - Chapters & Bookmarks Pane

    private func chaptersPane(item: PlayableItem) -> some View {
        ChaptersAndBookmarksPane(item: item, session: session, pendingJump: $pendingJump)
    }

    // MARK: - Info & PDF Pane

    private func infoPane(item: PlayableItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(AppFont.sectionTitle)
                    Text(item.author.isEmpty ? item.subtitle : item.author)
                        .font(AppFont.rowTitle)
                        .foregroundStyle(Theme.textSecondary)
                }

                if let pdfKey = item.pdfKey, let onOpenPDF {
                    Button {
                        onOpenPDF(item.id, pdfKey, item.title)
                    } label: {
                        Label("Open Companion PDF", systemImage: "doc.richtext")
                    }
                    .primaryPill(tint: Theme.audiobookAccent)
                }

                HStack(spacing: 16) {
                    statChip("Duration", Formatters.duration(item.durationSeconds))
                    statChip("Size", Formatters.bytes(item.audioSizeBytes))
                    if let lufs = item.integratedLufs {
                        statChip("Loudness", String(format: "%.1f LUFS", lufs))
                    }
                }

                if !item.summary.isEmpty {
                    ShowNotesView(
                        raw: item.summary,
                        trimSponsors: item.mediaKind == .episode,
                        sponsorHints: item.mediaKind == .episode ? ShowNotesParser.sponsorHints(from: item.skipSegments) : [],
                        font: .body,
                        accent: item.mediaKind == .audiobook ? Theme.audiobookAccent : Theme.podcastAccent
                    )
                }
            }
            .padding(Theme.margin)
        }
        .feedback("InfoPane", data: item.title)
    }

    private func statChip(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(AppFont.badge).foregroundStyle(Theme.textTertiary)
            Text(value).font(AppFont.rowTitle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.smallCornerRadius))
    }

    // MARK: - Effects Pane

    private func effectsPane(item: PlayableItem) -> some View {
        let config = item.effectiveConfig
        return Form {
            Section("Playback Speed") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Speed").font(AppFont.rowTitle)
                        Spacer()
                        Text(Formatters.speed(config.speed))
                            .font(AppFont.timerLarge)
                            .foregroundStyle(Theme.accent)
                    }
                    Slider(
                        value: Binding(
                            get: { config.speed },
                            set: { newSpeed in
                                let stepped = (newSpeed * 20).rounded() / 20
                                var updated = config
                                updated.speed = stepped
                                session.applyLiveConfig(updated, changed: .speed, persistScope: nil)
                            }
                        ),
                        in: 0.5...3.0,
                        step: 0.05,
                        onEditingChanged: { editing in
                            if !editing, let current = session.currentItem?.effectiveConfig {
                                session.applyLiveConfig(current, changed: .speed, persistScope: .item)
                            }
                        }
                    )
                    .accessibilityLabel("Playback speed")
                    .accessibilityValue(Formatters.speed(config.speed))
                    HStack(spacing: 8) {
                        ForEach([1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { preset in
                            Button(Formatters.speed(preset)) {
                                var updated = config
                                updated.speed = preset
                                session.applyLiveConfig(updated, changed: .speed, persistScope: .item)
                            }
                            .chipButton()
                        }
                    }
                }
            }

            Section("Overcast Audio Engine") {
                Picker("Smart Speed", selection: Binding(
                    get: { config.smartSpeed },
                    set: { strength in
                        var updated = config
                        updated.smartSpeed = strength
                        session.applyLiveConfig(updated, changed: .smartSpeed, persistScope: .item)
                    }
                )) {
                    Text("Off").tag(SmartSpeedAnalyzer.Strength.off)
                    Text("Gentle").tag(SmartSpeedAnalyzer.Strength.gentle)
                    Text("Normal").tag(SmartSpeedAnalyzer.Strength.normal)
                    Text("Strong").tag(SmartSpeedAnalyzer.Strength.strong)
                }

                Toggle("Voice Boost (-14 LUFS)", isOn: Binding(
                    get: { config.voiceBoost },
                    set: { enabled in
                        var updated = config
                        updated.voiceBoost = enabled
                        session.applyLiveConfig(updated, changed: .voiceBoost, persistScope: .item)
                    }
                ))
                .tint(Theme.voiceBoost)

                if config.voiceBoost {
                    LabeledContent("Makeup Gain") {
                        Text(String(format: "%+.1f dB", session.snapshot.voiceBoostGainDB))
                            .font(AppFont.time)
                    }
                }
            }

            Section("Save As Global Default") {
                Button("Use These Effects for All \(item.mediaKind == .audiobook ? "Audiobooks" : "Podcasts")") {
                    session.applyLiveConfig(config, changed: .all, persistScope: .global)
                }
            }

            Section("Time Saved") {
                LabeledContent("Smart Speed (This Session)") {
                    Text(Formatters.timeSaved(session.snapshot.smartSpeedSavedSeconds))
                        .font(AppFont.time)
                }
                LabeledContent("Smart Speed (Lifetime)") {
                    Text(Formatters.timeSaved(settings.stats.smartSpeedSavedSeconds + session.snapshot.smartSpeedSavedSeconds))
                        .font(AppFont.time)
                }
            }
        }
        .feedback("EffectsPane", data: Formatters.speed(config.speed))
    }

    private var sleepTimerSheet: some View {
        NavigationStack {
            List {
                ForEach(SleepTimerOption.choices, id: \.self) { option in
                    Button {
                        session.setSleepTimer(option)
                        showSleepSheet = false
                    } label: {
                        HStack {
                            Text(option.label).foregroundStyle(Theme.textPrimary)
                            Spacer()
                            if session.sleepTimer == option {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                    }
                    .accessibilityAddTraits(session.sleepTimer == option ? .isSelected : [])
                }
            }
            .navigationTitle("Sleep Timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { showSleepSheet = false }
                }
            }
        }
    }
}

private struct ChaptersAndBookmarksPane: View {
    @Environment(LocalStore.self) private var store
    let item: PlayableItem
    let session: PlayerSession
    @Binding var pendingJump: PendingPositionJump?
    @Observe private var bookmarks: [Bookmark]

    init(item: PlayableItem, session: PlayerSession, pendingJump: Binding<PendingPositionJump?>) {
        self.item = item
        self.session = session
        _pendingJump = pendingJump
        _bookmarks = Observe(Bookmark.forMedia(item.id))
    }

    var body: some View {
        List {
            if !bookmarks.isEmpty {
                Section("Bookmarks & Clips") {
                    ForEach(bookmarks) { bm in
                        Button {
                            jump(to: bm.positionSeconds, label: bm.title.isEmpty ? "Bookmark" : bm.title)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bm.title.isEmpty ? "Bookmark" : bm.title)
                                        .font(AppFont.rowTitle)
                                        .foregroundStyle(Theme.textPrimary)
                                    if !bm.note.isEmpty {
                                        Text(bm.note)
                                            .font(AppFont.rowDetail)
                                            .foregroundStyle(Theme.textSecondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                Text(Formatters.clock(bm.positionSeconds))
                                    .font(AppFont.time)
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                store.delete(Bookmark.self, id: bm.id)
                            }
                        }
                    }
                }
            }

            if !item.chapters.isEmpty {
                Section("Chapters (\(item.chapters.count))") {
                    ForEach(item.chapters) { chapter in
                        let isActive = session.activeChapter?.id == chapter.id
                        Button {
                            jump(to: chapter.startSeconds, label: chapter.title)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isActive ? "speaker.wave.2.fill" : "bookmark")
                                    .foregroundStyle(isActive ? Theme.accent : Theme.textTertiary)
                                    .frame(width: 20)
                                Text(chapter.title)
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(isActive ? Theme.accent : Theme.textPrimary)
                                    .lineLimit(2)
                                Spacer()
                                Text(Formatters.duration(max(0, chapter.endSeconds - chapter.startSeconds)))
                                    .font(AppFont.time)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView("No Chapters", systemImage: "list.bullet", description: Text("This item has no chapter markers."))
            }
        }
        .feedback(self)
    }

    private func jump(to seconds: Double, label: String?) {
        let current = session.snapshot.currentTimeSeconds
        if PlaybackPlaceGuard.requiresConfirmation(currentPositionSeconds: current, targetSeconds: seconds, isFinished: false) {
            pendingJump = PendingPositionJump(
                mediaId: item.id,
                mediaKind: item.mediaKind,
                currentPositionSeconds: current,
                currentChapterTitle: session.activeChapter?.title,
                targetSeconds: seconds,
                targetLabel: label
            ) {
                session.seek(to: seconds, recordUndo: true)
            }
            return
        }
        session.seek(to: seconds, recordUndo: true)
    }
}

/// Custom scrubber track that renders skipped ad/sponsor segments in `Theme.adSkip` so listeners can see
/// every detected ad break directly on the timeline and scrub past or into one deliberately.
private struct PlaybackScrubber: View {
    let position: Double
    let duration: Double
    let adSegments: [SkipSegment]
    @Binding var isScrubbing: Bool
    @Binding var scrubPosition: Double
    let onCommit: (Double) -> Void

    var body: some View {
        let clampedDuration = max(1, duration)
        let fraction = min(1, max(0, position / clampedDuration))
        let trackHeight: CGFloat = isScrubbing ? 8 : 6
        let thumbDiameter: CGFloat = isScrubbing ? 18 : 14

        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let thumbX = width * fraction

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Theme.separator)
                    .frame(height: trackHeight)

                Capsule()
                    .fill(Theme.accent)
                    .frame(width: max(0, thumbX), height: trackHeight)

                ForEach(Array(adSegments.enumerated()), id: \.offset) { _, segment in
                    let startFrac = min(1, max(0, segment.startSeconds / clampedDuration))
                    let endFrac = min(1, max(startFrac, segment.endSeconds / clampedDuration))
                    let segX = width * startFrac
                    let segWidth = max(3, width * (endFrac - startFrac))
                    RoundedRectangle(cornerRadius: trackHeight / 2)
                        .fill(Theme.adSkip)
                        .frame(width: segWidth, height: trackHeight)
                        .offset(x: segX)
                }

                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Theme.accent.opacity(0.35), lineWidth: 1))
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                    .frame(width: thumbDiameter, height: thumbDiameter)
                    .offset(x: min(max(0, thumbX - thumbDiameter / 2), width - thumbDiameter))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let frac = min(1, max(0, value.location.x / width))
                        if !isScrubbing { isScrubbing = true }
                        scrubPosition = frac * clampedDuration
                    }
                    .onEnded { value in
                        let frac = min(1, max(0, value.location.x / width))
                        let target = frac * clampedDuration
                        scrubPosition = target
                        isScrubbing = false
                        onCommit(target)
                    }
            )
        }
        .frame(height: 28)
        .animation(.easeOut(duration: 0.12), value: isScrubbing)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(
            adSegments.isEmpty
                ? "\(Formatters.clock(position)) of \(Formatters.clock(clampedDuration))"
                : "\(Formatters.clock(position)) of \(Formatters.clock(clampedDuration)), \(adSegments.count) ad segments marked"
        )
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                onCommit(min(clampedDuration, position + 15))
            case .decrement:
                onCommit(max(0, position - 15))
            @unknown default:
                break
            }
        }
        .feedback("PlaybackScrubber", data: (position: Int(position), ads: adSegments.count))
    }
}
