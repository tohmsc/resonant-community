import AppKit
import SwiftUI

// MARK: - Memory whisper beside the caret

/// Shows a learning whisper as a 24 pt capsule just above the caret that
/// was edited, in its own panel (a paste hint may be out at the same
/// time). Follows the active prompt on `LearningPromptSurface.caret`:
/// the spoken form resolves into the written one, resting on it holds
/// it and brings out Undo, and when it is kept it drifts toward the
/// indicator, which answers with its own pulse.
@MainActor
final class CursorMemoryWhisperPresenter {
    /// Where the user's dictation indicator is: an absorbed whisper drifts
    /// toward it.
    var indicatorAnchorProvider: (@MainActor () -> (rect: CGRect, edge: FloatingTooltipEdge)?)?
    /// Matches the Glass pill's dark or clear glass surface recipe.
    var surfaceStyleProvider: (@MainActor () -> GlassPillSurfaceStyle)?
    /// The caret a learning whisper belongs beside, in AppKit screen
    /// coordinates: set by whoever routed the prompt to
    /// `LearningPromptSurface.caret`, just before it is presented.
    var caretRect: CGRect?
    private weak var coordinator: NotchCoordinator?
    private var observationGeneration: UInt64 = 0
    private var whisperPanel: NonActivatingPillPanel?
    private var whisperModel: MemoryWhisperCaretModel?
    private var whisperPromptID: UUID?
    private var capsuleCenter: CGPoint = .zero
    private var morphTask: Task<Void, Never>?

    /// Starts following `coordinator`'s active prompt.
    func bind(to coordinator: NotchCoordinator) {
        self.coordinator = coordinator
        observationGeneration &+= 1
        observe(generation: observationGeneration)
        sync()
    }

    func unbind() {
        observationGeneration &+= 1
        coordinator = nil
        dismiss(exit: .cut)
    }

    var isShowing: Bool { whisperPanel != nil && whisperPromptID != nil }
    /// Where the capsule's panel is on screen, while it is out.
    var panelFrame: CGRect? { whisperPanel?.frame }
    /// The row the capsule is drawing, while it is out.
    var row: GlassPillWhisper? { whisperModel?.whisper }

    private func observe(generation: UInt64) {
        guard let coordinator else { return }
        withObservationTracking {
            _ = coordinator.state
            _ = coordinator.activeLearningPrompt
            _ = coordinator.learningPromptSurface
            _ = coordinator.isLearningPromptHovered
            _ = coordinator.learningWhisperAbsorption
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationGeneration == generation else { return }
                self.sync()
                self.observe(generation: generation)
            }
        }
    }

    private func sync() {
        guard let coordinator else { return }
        guard coordinator.showsLearningPromptAtCaret,
              let prompt = coordinator.activeLearningPrompt,
              let caretRect else {
            guard whisperPromptID != nil else { return }
            // Kept: it drifts to the indicator. Taken back: it fades.
            let exit: LearningPromptExit = coordinator.learningWhisperAbsorption.map { $0.pulses ? .absorb : .recede } ?? .cut
            dismiss(exit: exit)
            return
        }
        let row = prompt.whisper
        if whisperPromptID != prompt.id {
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            present(
                GlassPillWhisper(row, isMorphed: reduceMotion || !row.morphs, isHovered: false),
                promptID: prompt.id,
                caretRect: caretRect
            )
            return
        }
        guard let model = whisperModel else { return }
        let next = GlassPillWhisper(row, isMorphed: model.whisper.isMorphed, isHovered: coordinator.isLearningPromptHovered)
        if model.whisper != next {
            model.whisper = next
        }
    }

    private func present(_ whisper: GlassPillWhisper, promptID: UUID, caretRect: CGRect) {
        dismiss(exit: .cut)
        let screen = NSScreen.screens.first { $0.frame.intersects(caretRect) } ?? NSScreen.main
        guard let screen else { return }

        let model = MemoryWhisperCaretModel(whisper: whisper)
        let surfaceStyle = surfaceStyleProvider?() ?? .dark
        let view = CursorMemoryWhisperView(
            model: model,
            onAction: { [weak self] action in
                self?.coordinator?.triggerLearningPromptAction(action.promptAction, for: promptID)
            },
            onHover: { [weak self] hovering in
                guard let self, self.whisperPromptID == promptID,
                      self.coordinator?.showsLearningPromptAtCaret == true else { return }
                self.coordinator?.setLearningPromptHovered(hovering)
            }
        )
        let host = FirstMouseHostingView(rootView: CursorPillEnvironmentHost(surfaceStyle: surfaceStyle) { view })
        host.sizingOptions = []

        // The panel never changes size: it is as wide as the row can get
        // (hovered, with Undo), and the capsule grows inside it from the
        // middle, so the caret stays under its centre.
        let widest = MemoryWhisperCaretGeometry.widestCapsuleSize(for: whisper.whisper)
        let capsuleFrame = MemoryWhisperCaretGeometry.capsuleFrame(
            caretRect: caretRect,
            capsuleSize: widest,
            visibleFrame: screen.visibleFrame
        )
        let panelFrame = MemoryWhisperCaretGeometry.panelFrame(forCapsule: capsuleFrame)
        host.frame = NSRect(origin: .zero, size: panelFrame.size)

        let panel = NonActivatingPillPanel(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let whisperLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: whisperLevel,
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )
        panel.allowsUnconstrainedFrame = true
        panel.backgroundColor    = .clear
        panel.isOpaque           = false
        panel.hasShadow          = false
        panel.ignoresMouseEvents = false
        panel.tabbingMode        = .disallowed
        panel.sharingType        = .none
        panel.contentView        = host
        panel.setFrame(panelFrame, display: false)

        whisperPanel = panel
        whisperModel = model
        whisperPromptID = promptID
        capsuleCenter = CGPoint(x: capsuleFrame.midX, y: capsuleFrame.midY)
        IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: whisperLevel,
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )
        // The capsule swells in on the next runloop turn, once it is on screen.
        Task { @MainActor in model.isOut = true }

        guard !whisper.isMorphed else { return }
        morphTask = Task { @MainActor [weak self] in
            guard await MemoryWhisperTimeline.waitForMorph() else { return }
            guard let self, self.whisperPromptID == promptID,
                  let model = self.whisperModel else { return }
            self.morphTask = nil
            model.whisper.isMorphed = true
        }
    }

    private func dismiss(exit: LearningPromptExit) {
        morphTask?.cancel()
        morphTask = nil
        whisperPromptID = nil
        guard let panel = whisperPanel else { return }
        let model = whisperModel
        whisperPanel = nil
        whisperModel = nil
        panel.ignoresMouseEvents = true

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard exit != .cut, let model else {
            panel.orderOut(nil)
            return
        }
        if exit == .absorb, !reduceMotion {
            // Ten points toward the indicator as it fades: where it went.
            let indicator = indicatorAnchorProvider?().map { CGPoint(x: $0.rect.midX, y: $0.rect.midY) }
            model.drift = MemoryWhisperCaretGeometry.driftOffset(
                from: capsuleCenter,
                toward: indicator
            )
        }
        model.isLeaving = true
        let lifetime = MemoryWhisperCaretGeometry.exitDuration(reduceMotion: reduceMotion) + 0.05
        Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(lifetime))
            } catch {
                // Cut short or not, the panel goes.
            }
            panel.orderOut(nil)
        }
    }
}

/// Where the caret-side whisper goes, and how it leaves. Pure geometry, in
/// AppKit screen coordinates (y up) unless said otherwise.
enum MemoryWhisperCaretGeometry {
    /// The capsule: 24 pt tall, 8 pt above the caret.
    static let height: CGFloat = 24
    static let gap: CGFloat = GlassPillMetrics.gap
    /// How far it drifts toward the indicator as it is absorbed.
    static let driftDistance: CGFloat = 10
    /// Room around the capsule for its shadow and its drift.
    static let bleed: CGFloat = 13
    static let screenMargin: CGFloat = GlassPillMetrics.gap
    static let horizontalPadding: CGFloat = GlassPillMetrics.gap
    static let arrowWidth: CGFloat = 8
    static let partGap: CGFloat = 5
    static let buttonHeight: CGFloat = 18
    static let buttonPadding: CGFloat = 6
    static let buttonTrailingInset: CGFloat = 3
    static let maxLeadWidth: CGFloat = 89
    static let maxTextWidth: CGFloat = 144
    static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)

    static func exitDuration(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? 0.12 : 0.2
    }

    static func textWidth(_ text: String, max: CGFloat) -> CGFloat {
        min(max, ceil((text as NSString).size(withAttributes: [.font: font]).width))
    }

    static func buttonWidth(_ label: String) -> CGFloat {
        textWidth(label, max: .greatestFiniteMagnitude) + 2 * buttonPadding
    }

    /// The capsule that holds `whisper` as it is right now.
    static func capsuleSize(for whisper: GlassPillWhisper) -> CGSize {
        let row = whisper.whisper
        var width = horizontalPadding
        if let status = row.status {
            width += textWidth(status, max: maxTextWidth) + horizontalPadding
            return CGSize(width: ceil(width), height: height)
        }
        if let lead = row.lead {
            width += textWidth(lead, max: maxLeadWidth)
            if !whisper.showsLeadOnly {
                width += 2 * partGap + arrowWidth + textWidth(row.text, max: maxTextWidth)
            }
        } else {
            width += textWidth(row.text, max: maxTextWidth)
        }
        let buttons = whisper.actions
        if buttons.isEmpty {
            width += horizontalPadding
        } else {
            width += partGap + 1
            width += buttons.map { buttonWidth($0.label) }.reduce(0, +)
            width += CGFloat(buttons.count - 1) * partGap
            width += buttonTrailingInset
        }
        return CGSize(width: ceil(width), height: height)
    }

    /// The widest the capsule gets in its life: resolved, with the pointer
    /// on it. The panel is sized and placed for this, once.
    static func widestCapsuleSize(for whisper: MemoryWhisper) -> CGSize {
        capsuleSize(for: GlassPillWhisper(whisper, isMorphed: true, isHovered: true))
    }

    /// The capsule's frame for a caret at `caretRect`: centred on the caret,
    /// 8 pt above it; below it when there is no room above; always inside
    /// the screen's visible frame.
    static func capsuleFrame(caretRect: CGRect, capsuleSize: CGSize, visibleFrame: CGRect) -> CGRect {
        let bounds = visibleFrame.insetBy(dx: screenMargin, dy: screenMargin)
        var x = caretRect.midX - capsuleSize.width / 2
        var y = caretRect.maxY + gap
        if y + capsuleSize.height > bounds.maxY {
            y = caretRect.minY - gap - capsuleSize.height
        }
        x = min(max(x, bounds.minX), max(bounds.minX, bounds.maxX - capsuleSize.width))
        y = min(max(y, bounds.minY), max(bounds.minY, bounds.maxY - capsuleSize.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: capsuleSize)
    }

    /// The panel around a capsule: the capsule plus `bleed` on every side.
    static func panelFrame(forCapsule capsule: CGRect) -> CGRect {
        capsule.insetBy(dx: -bleed, dy: -bleed)
    }

    /// The drift as the whisper is absorbed: `distance` points from the
    /// capsule toward the indicator, as a SwiftUI offset (y down). Zero when
    /// there is no indicator to go to, or it is right there.
    static func driftOffset(
        from capsuleCenter: CGPoint,
        toward indicatorCenter: CGPoint?,
        distance: CGFloat = driftDistance
    ) -> CGSize {
        guard let indicatorCenter else { return .zero }
        let dx = indicatorCenter.x - capsuleCenter.x
        let dy = indicatorCenter.y - capsuleCenter.y
        let length = hypot(dx, dy)
        guard length > 0.5 else { return .zero }
        return CGSize(width: dx / length * distance, height: -(dy / length * distance))
    }
}

/// Decides whether a learning whisper leaves the indicator for the caret.
enum MemoryWhisperCaretRouting {
    /// A caret read this long ago still marks where the edit was.
    static let caretFreshness: TimeInterval = 4

    /// `.caret` when the indicator is a liquid-glass one, the whisper is a
    /// passive one that came from an edit at the caret (a learned word, a
    /// formatting habit), and there are fresh, believable caret bounds.
    /// Otherwise `base`: the indicator's own drop takes it, as it does every
    /// question (Keep / Skip) and every memory with no caret to point at.
    static func resolve(
        prompt: WordLearningPrompt,
        base: LearningPromptSurface,
        isGlassLayout: Bool,
        caretRect: CGRect?,
        caretAge: TimeInterval?,
        screenFrames: [CGRect]
    ) -> LearningPromptSurface {
        guard base == .glassCircle || (base == .bottomPill && isGlassLayout) else { return base }
        guard prompt.isPassive else { return base }
        switch prompt.whisper.signal {
        case .wordLearned, .editLearned, .formatHabit:
            break
        case .wordSuggestion, .recipientMatch, .voiceprint:
            return base
        }
        guard let caretRect, let caretAge, caretAge >= 0, caretAge <= caretFreshness,
              MicroIndicatorAnchorResolver.isPlausibleCaretRect(caretRect, screenFrames: screenFrames) else {
            return base
        }
        return .caret
    }
}

@MainActor
@Observable
final class MemoryWhisperCaretModel {
    var whisper: GlassPillWhisper
    /// On screen (it swells in from a touch small).
    var isOut = false
    /// Fading out; with `drift`, on its way to the indicator.
    var isLeaving = false
    var drift: CGSize = .zero

    init(whisper: GlassPillWhisper) {
        self.whisper = whisper
    }
}

/// The caret-side whisper: `spoken → written` in a 24 pt glass capsule, with
/// Undo inline while the pointer is on it.
private struct CursorMemoryWhisperView: View {
    let model: MemoryWhisperCaretModel
    let onAction: (MemoryWhisper.Action) -> Void
    let onHover: (Bool) -> Void

    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var resolve: AnyTransition {
        reduceMotion ? .opacity : .glassPillWhisperResolve
    }

    var body: some View {
        let whisper = model.whisper
        let row = whisper.whisper
        let buttons = whisper.actions
        let size = MemoryWhisperCaretGeometry.capsuleSize(for: whisper)
        let visible = model.isOut && !model.isLeaving
        HStack(spacing: 0) {
            if let status = row.status {
                label(status, color: palette.detail)
                    .transition(resolve)
            } else {
                if let lead = row.lead {
                    label(lead, color: palette.detail, maxWidth: MemoryWhisperCaretGeometry.maxLeadWidth)
                    if !whisper.showsLeadOnly {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(palette.hint)
                            .frame(width: MemoryWhisperCaretGeometry.arrowWidth)
                            .padding(.horizontal, MemoryWhisperCaretGeometry.partGap)
                            .transition(resolve)
                            .accessibilityHidden(true)
                        label(row.text, color: palette.primary, maxWidth: MemoryWhisperCaretGeometry.maxTextWidth)
                            .transition(resolve)
                    }
                } else {
                    label(row.text, color: palette.primary, maxWidth: MemoryWhisperCaretGeometry.maxTextWidth)
                }
                ForEach(Array(buttons.enumerated()), id: \.element) { index, action in
                    Button { onAction(action) } label: {
                        Text(action.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fixText)
                            .padding(.horizontal, MemoryWhisperCaretGeometry.buttonPadding)
                            .frame(height: MemoryWhisperCaretGeometry.buttonHeight)
                            .background(Capsule(style: .continuous).fill(palette.fixFill))
                            .overlay(Capsule(style: .continuous).strokeBorder(palette.fixBorder, lineWidth: 0.5))
                            .contentShape(Capsule(style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, index == 0 ? MemoryWhisperCaretGeometry.partGap + 1 : MemoryWhisperCaretGeometry.partGap)
                    .transition(resolve)
                    .accessibilityLabel(action.label)
                }
            }
        }
        .padding(.leading, MemoryWhisperCaretGeometry.horizontalPadding)
        .padding(
            .trailing,
            buttons.isEmpty ? MemoryWhisperCaretGeometry.horizontalPadding : MemoryWhisperCaretGeometry.buttonTrailingInset
        )
        .frame(width: size.width, height: size.height)
        .cursorHintGlassPill()
        .overlay {
            AlwaysActiveHoverOverlay { hovering, _ in onHover(hovering) }
        }
        .scaleEffect(visible || reduceMotion ? 1 : (model.isLeaving ? 0.96 : 0.9))
        .opacity(visible ? 1 : 0)
        .offset(model.drift)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(
            reduceMotion
                ? .easeOut(duration: 0.12)
                : .spring(response: GlassPillMotion.slideAcross.response, dampingFraction: GlassPillMotion.slideAcross.damping),
            value: whisper
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.21, dampingFraction: 0.74),
            value: model.isOut
        )
        .animation(
            .easeOut(duration: MemoryWhisperCaretGeometry.exitDuration(reduceMotion: reduceMotion)),
            value: model.isLeaving
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.plainText)
    }

    private func label(_ text: String, color: Color, maxWidth: CGFloat? = nil) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: maxWidth)
    }
}
