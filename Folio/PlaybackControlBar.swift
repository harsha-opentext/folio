import SwiftUI

struct PlaybackControlBar: View {
    @Environment(AudiobookEngine.self) private var engine
    @Namespace private var glassNamespace

    let isExpanded: Bool
    let pages: [BookPage]
    let currentPageIndex: Int
    let palette: ThemePalette

    let onOpenSleepTimer: () -> Void
    var onOpenRenderProgress: () -> Void = {}
    let onSetPlaybackRate: (Float) -> Void

    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0

    private let speedPresets: [Float] = [0.75, 0.9, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0]

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            if isExpanded {
                expandedDeck
                    .glassEffect(.regular, in: .rect(cornerRadius: 28))
                    .glassEffectID("playbackDock", in: glassNamespace)
            } else {
                compactPill
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("playbackDock", in: glassNamespace)
            }
        }
    }

    // MARK: - Compact Floating Pill (when reading silently)

    private var compactPill: some View {
        HStack(spacing: 12) {
            Button {
                engine.togglePlayPause()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "play.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("Listen")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(palette.swiftUIPrimaryText)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            Divider()
                .frame(height: 18)

            if let progress = currentPageProgress {
                Text("\(Int(progress.fraction * 100))%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.swiftUISecondaryText)
            }
            lookaheadIndicators
                .padding(.trailing, 14)
        }
    }

    // MARK: - Expanded Liquid Glass Audiobook Deck

    private var expandedDeck: some View {
        VStack(spacing: 10) {
            // Top Row: Page Audio Scrubber + Lookahead Buffer Status
            HStack(spacing: 10) {
                Slider(
                    value: Binding(
                        get: { isScrubbing ? scrubValue : engine.pageProgress },
                        set: { newVal in
                            scrubValue = newVal
                            isScrubbing = true
                        }
                    ),
                    in: 0...1,
                    onEditingChanged: { editing in
                        if !editing {
                            isScrubbing = false
                            engine.seekToProgress(scrubValue)
                        }
                    }
                )
                .tint(palette.swiftUIAccent)
                .disabled(engine.totalFrames == 0)

                lookaheadIndicators
            }

            // Bottom Row: Speed | Transport | Voice & Sleep Timer
            HStack(spacing: 0) {
                // Playback Speed Menu
                Menu {
                    ForEach(speedPresets, id: \.self) { rate in
                        Button {
                            onSetPlaybackRate(rate)
                        } label: {
                            if abs(engine.playbackRate - rate) < 0.01 {
                                Label(formatRate(rate), systemImage: "checkmark")
                            } else {
                                Text(formatRate(rate))
                            }
                        }
                    }
                } label: {
                    Text(formatRate(engine.playbackRate))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(palette.swiftUIPrimaryText)
                        .frame(minWidth: 46, minHeight: 34)
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Playback Speed")

                Spacer()

                // Transport Controls
                HStack(spacing: 18) {
                    Button {
                        engine.skipToPreviousSentence()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.body.weight(.semibold))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.swiftUIPrimaryText)
                    .accessibilityLabel("Previous Sentence")

                    Button {
                        engine.togglePlayPause()
                    } label: {
                        ZStack {
                            if engine.isBuffering {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.title3.weight(.semibold))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                        }
                        .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(palette.swiftUIAccent)
                    .accessibilityLabel(engine.isPlaying ? "Pause" : "Play")

                    Button {
                        engine.skipToNextSentence()
                    } label: {
                        Image(systemName: "forward.end.fill")
                            .font(.body.weight(.semibold))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.swiftUIPrimaryText)
                    .accessibilityLabel("Next Sentence")
                }

                Spacer()

                // Sleep Timer + Voice Button
                HStack(spacing: 8) {
                    Button(action: onOpenSleepTimer) {
                        HStack(spacing: 4) {
                            Image(systemName: engine.sleepTimerOption == .off ? "moon" : "moon.fill")
                                .font(.caption.weight(.semibold))
                            if let remaining = engine.sleepTimerRemainingSeconds {
                                Text(formatCountdown(remaining))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                            } else if engine.sleepTimerOption != .off {
                                Text("End")
                                    .font(.caption2.weight(.semibold))
                            }
                        }
                        .foregroundStyle(engine.sleepTimerOption == .off ? palette.swiftUIPrimaryText : palette.swiftUIAccent)
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Sleep Timer")
                }
            }

            if let progress = currentPageProgress {
                VStack(spacing: 4) {
                    ProgressView(value: progress.fraction)
                        .tint(palette.swiftUIAccent)
                    HStack {
                        Text("Rendering page \(currentPageIndex + 1) — sentence \(progress.done) of \(progress.total)")
                        Spacer()
                        Text("\(Int(progress.fraction * 100))%")
                            .monospacedDigit()
                    }
                    .font(.caption2)
                    .foregroundStyle(palette.swiftUISecondaryText)
                }
            }

            if engine.bookRenderState == .running {
                Button(action: onOpenRenderProgress) {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                        Text("Rendering book: \(engine.renderedPageCount) of \(pages.count) pages (\(Int(engine.bookRenderFraction * 100))%)")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.swiftUISecondaryText)
                }
                .buttonStyle(.plain)
            }

            if let error = engine.errorMessage {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var currentPageProgress: (fraction: Double, done: Int, total: Int)? {
        guard pages.indices.contains(currentPageIndex) else { return nil }
        return engine.synthesisProgress[pages[currentPageIndex].id]
    }

    /// Shows subtle dots representing audio readiness for the current page + next N lookahead pages.
    private var lookaheadIndicators: some View {
        let count = min(engine.lookaheadPageCount + 1, max(0, pages.count - currentPageIndex))
        return HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { offset in
                let idx = currentPageIndex + offset
                let status = engine.cacheStatus(forPageIndex: idx)
                Circle()
                    .fill(dotColor(for: status, isCurrent: offset == 0))
                    .frame(width: offset == 0 ? 7 : 5.5, height: offset == 0 ? 7 : 5.5)
                    .scaleEffect(status == .synthesizing ? 1.25 : 1.0)
                    .animation(
                        status == .synthesizing
                            ? .easeInOut(duration: 0.6).repeatForever(autoreverses: true)
                            : .default,
                        value: status
                    )
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Lookahead audio cache status")
    }

    private func dotColor(for status: PageCacheStatus, isCurrent: Bool) -> Color {
        switch status {
        case .ready:
            return isCurrent ? palette.swiftUIAccent : Color.green.opacity(0.85)
        case .synthesizing:
            return Color.orange
        case .failed:
            return Color.red.opacity(0.8)
        case .idle:
            return palette.swiftUISecondaryText.opacity(0.32)
        }
    }

    private func formatRate(_ rate: Float) -> String {
        if abs(rate - Float(Int(rate))) < 0.01 {
            return "\(Int(rate))×"
        }
        return String(format: "%.2g×", rate)
    }

    private func formatCountdown(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "%d:%02d", m, s)
    }
}
