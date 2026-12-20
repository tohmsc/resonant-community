import Observation
import SwiftUI

// A loud room while you dictate (machinery, AC): said once, outside the
// indicator, then carried quietly by the mic glyph for as long as it lasts.
// The indicator's own text slot never holds it: your voice still draws the
// waveform, and your words still have their place.

// MARK: - Copy

enum RecordingNoiseCopy {
    static let title = "Loud background noise"
    /// One line, for the note under the mic menu.
    static let note = title
    /// What VoiceOver says, once, when the notice comes out.
    static let spoken = title
}

/// The Glass pill's drop: as tall as the pill, as wide as its words in steps
/// of 8 (like the live words bubble).
enum RecordingNoiseLayout {
    static var dropSize: CGSize {
        let natural = GlassPillMenuContent.wordsTextWidth(RecordingNoiseCopy.title)
            + 2 * GlassPillMenuContent.wordsInset
        let step = GlassPillMetrics.gap
        return CGSize(width: (natural / step).rounded(.up) * step, height: GlassPillMetrics.height)
    }
}

// MARK: - State

/// `clear` → `announcing` (the notice is out) → `ambient` (only the mic glyph
/// tells) → `clear` (you were heard, the noise stopped, or recording ended).
@MainActor
@Observable
final class RecordingNoiseWarning {
    enum Phase: Equatable, Sendable {
        case clear
        case announcing
        case ambient
    }

    /// How long the notice stays out with no pointer on it.
    static let visibleDuration: Duration = .seconds(3)
    /// The least it stays once the pointer leaves, so it never vanishes
    /// from under a hand that has just moved away.
    static let exitGrace: Duration = .milliseconds(600)

    private(set) var phase: Phase = .clear

    var isActive: Bool { phase != .clear }
    var isAnnouncing: Bool { phase == .announcing }

    @ObservationIgnored var onPhaseChange: (@MainActor (Phase) -> Void)?
    @ObservationIgnored private(set) var isHovered = false
    @ObservationIgnored private var isSuppressedByMicFooter = false
    /// What is left of the notice's time, as of the last pause.
    @ObservationIgnored private(set) var remaining: Duration = .zero
    @ObservationIgnored private var runningSince: ContinuousClock.Instant?
    @ObservationIgnored private var timer: Task<Void, Never>?

    /// Brings the notice out. Once per recording: only from `clear`.
    func announce() {
        guard phase == .clear else { return }
        if isSuppressedByMicFooter {
            markAmbient()
            return
        }
        remaining = Self.visibleDuration
        move(to: .announcing)
        if !isHovered { startTimer() }
    }

    /// Skips or ends the notice and leaves the glyph to tell.
    func markAmbient() {
        stopTimer()
        move(to: .ambient)
    }

    /// Something more important took the stage: a notice that is out goes.
    func settle() {
        if isAnnouncing { markAmbient() }
    }

    /// The notice's time is up. A pointer resting on it keeps it.
    func expire() {
        if isAnnouncing, !isHovered { markAmbient() }
    }

    func clear() {
        stopTimer()
        isHovered = false
        isSuppressedByMicFooter = false
        move(to: .clear)
    }

    /// The pointer came onto the notice, or left it.
    func setHovered(_ hovered: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        guard isAnnouncing else { return }
        if hovered {
            if let runningSince {
                remaining = max(.zero, remaining - (ContinuousClock.now - runningSince))
            }
            stopTimer()
        } else {
            remaining = max(remaining, Self.exitGrace)
            startTimer()
        }
    }

    /// Coordinates with Glass pill / Circle menus. A mic menu that actually
    /// displays the noise footer settles the announcement; any other open
    /// menu or a hovered notice pauses its clock.
    func syncGlassInteraction(activeZone: GlassPillZone?, micMenuShowsNoise: Bool) {
        if activeZone == .mic, micMenuShowsNoise {
            isSuppressedByMicFooter = true
            setHovered(false)
            settle()
        } else if activeZone != nil {
            isSuppressedByMicFooter = false
            setHovered(true)
        } else {
            isSuppressedByMicFooter = false
            setHovered(false)
        }
    }

    /// Where the pointer is on the Glass pill. The notice hangs over the
    /// waveform; the mic's menu repeats it, so going there has read it.
    func pointer(on zone: GlassPillZone?) {
        syncGlassInteraction(activeZone: zone, micMenuShowsNoise: zone == .mic)
    }

    /// Touches `phase` only on a change: `clear()` runs with every new word.
    private func move(to newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
        onPhaseChange?(newPhase)
    }

    private func startTimer() {
        timer?.cancel()
        runningSince = ContinuousClock.now
        let duration = remaining
        timer = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.expire()
        }
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        runningSince = nil
    }
}

extension RecordingLevelWindow {
    /// The whole window sits under the bar a loud bed has to clear.
    var loudBedHasLifted: Bool {
        guard samples.count >= Self.minimumSamplesForJudgment, let loudest = samples.max() else { return false }
        return loudest < Self.steadyBedMinimumLevel
    }
}

// MARK: - Rules

@MainActor
extension NotchCoordinator {
    /// Judges the first moments of a recording. A warning already in the text
    /// slot (runaway countdown, mic dropout) or a model status outranks the
    /// notice: then only the glyph tells.
    func warnIfNoisy(_ window: RecordingLevelWindow) {
        guard window.indicatesSteadyLoudBed, !noiseWarning.isActive, !hasRecordingWords else { return }
        guard effectiveRecordingHint == nil, activeModelStatus == nil else {
            noiseWarning.markAmbient()
            return
        }
        noiseWarning.announce()
        voiceOverAnnouncer.announce(RecordingNoiseCopy.spoken)
    }

    /// The bed itself keeps the level above any absolute bar; only movement
    /// over it (you, speaking) or the bed going away ends the warning.
    func updateNoiseWarning(for window: RecordingLevelWindow) {
        guard noiseWarning.isActive else { return }
        if window.indicatesSpeechDynamics {
            noiseWarning.clear()
            recordingHint = nil
        } else if window.loudBedHasLifted {
            noiseWarning.clear()
        }
    }

    /// Called whenever streaming ASR recognizes nonempty words — even when live
    /// field streaming writes directly into the focused app instead of setting
    /// `recordingLiveText`.
    func noteRecognizedRecordingSpeech(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        hasRecognizedRecordingSpeech = true
        noiseWarning.clear()
    }

    var hasRecordingWords: Bool {
        if hasRecognizedRecordingSpeech { return true }
        guard let recordingLiveText else { return false }
        return !recordingLiveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// How the chosen indicator says it.
enum RecordingNoiseSurface: Equatable, Sendable {
    /// A drop of the Glass pill's own glass, over the waveform.
    case glassDrop
    /// A small card beside the indicator, where its mic card also opens.
    case card
    /// The micro indicators carry no notices of their own.
    case unannounced

    static func resolve(
        style: DictationIndicatorStyle,
        layout: BottomPillLayout,
        glassPillForm: GlassPillForm = .capsule
    ) -> RecordingNoiseSurface {
        switch style {
        case .bottomPill:
            return layout == .glass ? .glassDrop : .card
        case .notch:
            return .card
        default:
            return .unannounced
        }
    }

    /// Expands a closed-notch anchor downward to cover the open recording
    /// height so card-style notices sit below the hold line instead of
    /// overlapping it. Other styles keep their anchor unchanged.
    static func adjustedAnchor(
        _ anchor: (rect: CGRect, edge: FloatingTooltipEdge),
        style: DictationIndicatorStyle,
        openNotchHeight: CGFloat
    ) -> (rect: CGRect, edge: FloatingTooltipEdge) {
        guard style == .notch else { return anchor }
        let height = max(anchor.rect.height, openNotchHeight)
        let rect = CGRect(
            x: anchor.rect.minX,
            y: anchor.rect.maxY - height,
            width: anchor.rect.width,
            height: height
        )
        return (rect, anchor.edge)
    }
}

@MainActor
extension AppState {
    /// Notch and classic, compact and minimal pills: the notice is the mic
    /// card's label, shown by itself. (The Glass pill draws its own drop.)
    func configureNoiseNotice() {
        let switcher = MicSwitcherPopoverController.shared
        switcher.noiseAnchorProvider = { [weak self] in
            self?.noiseNoticeAnchor()
        }
        notchCoordinator.noiseWarning.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            switcher.syncNoiseNotice(
                phase,
                info: self.notchCoordinator.recordingMicInfo,
                anchor: phase == .announcing ? self.noiseNoticeAnchor() : nil
            )
        }
        switcher.onCardHoverChanged = { [weak self] hovering in
            self?.notchCoordinator.noiseWarning.setHovered(hovering)
        }
    }

    /// Keeps standalone and deferred card-style notices aligned with the
    /// active indicator style/layout (dismissing them when switching away
    /// from `.card`, e.g. Classic → Glass).
    func syncNoiseNoticeSurface(
        indicatorAnchor: (rect: CGRect, edge: FloatingTooltipEdge)? = nil
    ) {
        let switcher = MicSwitcherPopoverController.shared
        guard switcher.hasNoiseNotice else { return }
        switcher.syncNoiseSurface(anchor: noiseNoticeAnchor(indicatorAnchor: indicatorAnchor))
    }

    private func noiseNoticeAnchor(
        indicatorAnchor: (rect: CGRect, edge: FloatingTooltipEdge)? = nil
    ) -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let style = settingsManager.dictationIndicatorStyle
        let surface = RecordingNoiseSurface.resolve(
            style: style,
            layout: settingsManager.bottomPillLayout,
            glassPillForm: settingsManager.glassPillForm
        )
        guard surface == .card, isOverlayReadyForPresentation else { return nil }
        if style == .notch, settingsManager.notchHidden { return nil }
        guard let anchor = indicatorAnchor ?? dictationIndicatorAnchor() else { return nil }
        // The anchor is the closed notch. While recording it is open, with
        // the hold line on it; the notice goes under that.
        let open = notchCoordinator.preferredSize(for: settingsManager.overlayMode).height
        return RecordingNoiseSurface.adjustedAnchor(anchor, style: style, openNotchHeight: open)
    }
}

// MARK: - The persistent cue

/// The state glyph, warmed from below while the room is loud: amber stands in
/// the lower part of the line icon the way the noise floor stands under your
/// voice, and the top stays ink. A fallback mic's glyph is amber all over, so
/// the two never read the same. Font and symbol transition come from outside.
struct RecordingNoiseGlyph: View {
    let symbolName: String
    let ink: Color
    let tint: Color
    let isNoisy: Bool

    /// Ink to here from the top, amber from `tintStart` down, blended between.
    static let inkEnd: CGFloat = 0.18
    static let tintStart: CGFloat = 0.62

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Image(systemName: symbolName)
                .foregroundStyle(ink)
                .opacity(isNoisy ? 0 : 1)
            Image(systemName: symbolName)
                .foregroundStyle(
                    LinearGradient(
                        stops: [
                            .init(color: ink, location: Self.inkEnd),
                            .init(color: tint, location: Self.tintStart),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .opacity(isNoisy ? 1 : 0)
                .accessibilityHidden(true)
        }
        .animation(.easeOut(duration: reduceMotion ? 0.14 : 0.28), value: isNoisy)
    }
}

// MARK: - The notice

/// Inside the Glass pill's drop: a quiet single-line warning.
/// The glass, and the way out of and back into the pill, are the menus'.
struct GlassPillNoiseNotice: View {
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        Text(RecordingNoiseCopy.title)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.primary)
            .lineLimit(1)
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(RecordingNoiseCopy.spoken)
    }
}

/// The same notice on the dark indicators: the mic card's label.
struct RecordingNoiseLabel: View {
    var body: some View {
        Text(RecordingNoiseCopy.title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.92))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(IndicatorCardBackground(cornerRadius: 8))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(RecordingNoiseCopy.spoken)
    }
}
