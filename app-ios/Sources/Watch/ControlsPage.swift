import SwiftUI

struct ControlsPage: View {
    @Environment(PhoneConnection.self) private var connection
    let nowPlaying: WatchNowPlaying
    @State private var showSpeed = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let position = nowPlaying.position(at: context.date)
            VStack(spacing: 5) {
                header(position: position)
                progress(position: position)
                Spacer(minLength: 0)
                transport
                effects
            }
        }
        .toolbar {
            if !connection.isReachable {
                ToolbarItem(placement: .topBarLeading) {
                    Image(systemName: "iphone.slash")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("iPhone not reachable")
                }
            }
        }
        .sheet(isPresented: $showSpeed) {
            SpeedSheet(speed: nowPlaying.speed)
        }
    }

    /// Compact glass capsules: watchOS's bordered buttons are too tall to fit under the transport on a 42mm watch.
    private var effects: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    showSpeed = true
                } label: {
                    Text(WatchFormat.speed(nowPlaying.speed))
                        .monospacedDigit()
                        .capsuleLabel()
                }
                .accessibilityLabel("Playback speed")
                .accessibilityValue(WatchFormat.speed(nowPlaying.speed))

                Button {
                    connection.send(.setSmartSpeed(!nowPlaying.smartSpeed))
                } label: {
                    Label("Smart", systemImage: nowPlaying.smartSpeed ? "bolt.fill" : "bolt.slash")
                        .foregroundStyle(nowPlaying.smartSpeed ? WatchTheme.smartSpeed : .secondary)
                        .capsuleLabel(tint: nowPlaying.smartSpeed ? WatchTheme.smartSpeed : nil)
                }
                .accessibilityLabel("Smart Speed")
                .accessibilityValue(nowPlaying.smartSpeed ? "On" : "Off")
            }
            .font(.system(.footnote, design: .rounded, weight: .semibold))
            .buttonStyle(.plain)
        }
    }

    private func header(position: Double) -> some View {
        let chapter = nowPlaying.activeChapterIndex(at: position).map { nowPlaying.chapters[$0].title }
        return VStack(spacing: 1) {
            Text(nowPlaying.title)
                .font(.headline)
                .lineLimit(1)
            Text(chapter ?? nowPlaying.subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func progress(position: Double) -> some View {
        let duration = max(1, nowPlaying.durationSeconds)
        let remaining = max(0, duration - position) / max(0.5, nowPlaying.speed)
        return VStack(spacing: 2) {
            ProgressView(value: min(position, duration), total: duration)
                .tint(WatchTheme.accent)
            HStack {
                Text(WatchFormat.clock(position))
                Spacer()
                Text("-\(WatchFormat.clock(remaining))")
            }
            .font(.system(.caption2, design: .rounded).monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Position")
        .accessibilityValue("\(WatchFormat.clock(position)) of \(WatchFormat.clock(duration))")
    }

    private var transport: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    connection.send(.skipBack)
                } label: {
                    Image(systemName: "gobackward.\(nowPlaying.skipBackSeconds)")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Skip back \(nowPlaying.skipBackSeconds) seconds")

                Button {
                    connection.send(.togglePlayPause)
                } label: {
                    Image(systemName: nowPlaying.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 24, weight: .bold))
                        .frame(width: 52, height: 52)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(WatchTheme.accent)
                .accessibilityLabel(nowPlaying.isPlaying ? "Pause" : "Play")

                Button {
                    connection.send(.skipForward)
                } label: {
                    Image(systemName: "goforward.\(nowPlaying.skipForwardSeconds)")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Skip forward \(nowPlaying.skipForwardSeconds) seconds")
            }
        }
    }
}

/// Step speed with the slider's buttons or the Digital Crown. The phone gets the speed once the crown settles, so
/// spinning through a dozen steps writes one override instead of twelve.
struct SpeedSheet: View {
    @Environment(PhoneConnection.self) private var connection
    @State private var speed: Double
    @State private var pendingSend: Task<Void, Never>?

    init(speed: Double) {
        _speed = State(initialValue: speed)
    }

    var body: some View {
        let stepped = WatchCommand.steppedSpeed(speed)
        VStack(spacing: 10) {
            Text(WatchFormat.speed(stepped))
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: stepped))
                .animation(.snappy, value: stepped)
                .accessibilityHidden(true)

            Slider(value: $speed, in: WatchCommand.speedRange, step: WatchCommand.speedStep) {
                Text("Playback speed")
            }
            .focusable(false)
            .tint(WatchTheme.accent)
            .accessibilityValue(WatchFormat.speed(stepped))

            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach([1.0, 1.5, 2.0], id: \.self) { preset in
                        Button(WatchFormat.speed(preset)) { speed = preset }
                            .font(.system(.footnote, design: .rounded, weight: .semibold))
                            .buttonStyle(.glass)
                            .tint(stepped == preset ? WatchTheme.accent : nil)
                    }
                }
            }
        }
        .focusable()
        .digitalCrownRotation(
            $speed,
            from: WatchCommand.speedRange.lowerBound,
            through: WatchCommand.speedRange.upperBound,
            by: WatchCommand.speedStep,
            sensitivity: .low,
            isContinuous: false,
            isHapticFeedbackEnabled: true
        )
        .navigationTitle("Speed")
        .onChange(of: stepped) { _, value in
            pendingSend?.cancel()
            pendingSend = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                connection.send(.setSpeed(value))
            }
        }
    }
}

private extension View {
    func capsuleLabel(tint: Color? = nil) -> some View {
        frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .contentShape(.capsule)
            .glassEffect(.regular.tint(tint?.opacity(0.25)).interactive(), in: .capsule)
    }
}
