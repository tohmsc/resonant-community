import AppKit
import Observation
import SwiftUI

final class NonActivatingPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class PillTrackingContainerView: NSView {
    var onPointerInsideChange: ((Bool) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var trackingRect: CGRect = .zero
    private(set) var isPointerInside = false

    func setTrackingRect(_ rect: CGRect) {
        let shouldTrack = !rect.isEmpty && window?.isVisible == true
        let hasArea = trackingArea != nil
        guard rectsDiffer(trackingRect, rect) || hasArea != shouldTrack else { return }
        trackingRect = rect
        rebuildTrackingArea()
    }

    func refreshTrackingArea(forceReport: Bool = false) {
        rebuildTrackingArea(forceReport: forceReport)
    }

    func clearPointerInsideState() { isPointerInside = false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        rebuildTrackingArea()
    }

    override func mouseEntered(with event: NSEvent) {
        reportPointerInside(true)
    }

    override func mouseExited(with event: NSEvent) {
        reportPointerInside(false, force: true)
    }

    private func rebuildTrackingArea(forceReport: Bool = false) {
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
        guard !trackingRect.isEmpty, let window, window.isVisible else {
            reportPointerInside(false, force: forceReport)
            return
        }

        let mouseInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let mouseInView = convert(mouseInWindow, from: nil)
        let inside = trackingRect.contains(mouseInView)
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways]
        if inside {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(
            rect: trackingRect,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        reportPointerInside(inside, force: forceReport)
    }

    private func reportPointerInside(_ inside: Bool, force: Bool = false) {
        guard force || isPointerInside != inside else { return }
        isPointerInside = inside
        onPointerInsideChange?(inside)
    }

    private func rectsDiffer(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) > 0.5
            || abs(lhs.minY - rhs.minY) > 0.5
            || abs(lhs.width - rhs.width) > 0.5
            || abs(lhs.height - rhs.height) > 0.5
    }
}

@MainActor
@Observable
final class BottomPillPresentationModel {
    var isPresented = false
    var renderedState: NotchOverlayState = .idle
}

/// Dictation at the bottom centre of the screen, for people who'd rather look
/// down than up (or have no notch). Same states as the notch strip: how the
/// hotkey is held, which mic, live words, transcribing, and errors with their
/// fix. Settings › "Show dictation at the bottom of the screen".
@MainActor
final class BottomDictationPillController {
    private let coordinator: NotchCoordinator
    private unowned let appState: AppState
    private let presentation = BottomPillPresentationModel()
    private let targetScreenCache: NotchScreenCache<Int?, NSScreen?>

    private var panel: NonActivatingPillPanel?
    private var containerView: PillTrackingContainerView?
    private var pillFrameInHost: CGRect = .zero
    private var orderOutTask: Task<Void, Never>?
    private var globalEntryMonitor: Any?
    private var localEntryMonitor: Any?
    private var isActive = false
    private var isObservingScreenCache = false
    private var lastPinnedDisplayId: Int?

    nonisolated static let panelSize = CGSize(width: 560, height: 170)

    init(coordinator: NotchCoordinator, appState: AppState) {
        self.coordinator = coordinator
        self.appState = appState
        self.targetScreenCache = NotchScreenCache(
            invalidatingOn: NotchWindowManager.targetScreenInvalidationTriggers
        ) { pinnedDisplayId in
            Self.resolveTargetScreen(pinnedDisplayId: pinnedDisplayId)
        }
    }

    static func resolveTargetScreen(pinnedDisplayId: Int?) -> NSScreen? {
        if let pinnedDisplayId {
            let cgId = CGDirectDisplayID(pinnedDisplayId)
            if let pinned = NSScreen.screens.first(where: { $0.displayID == cgId }) {
                return pinned
            }
        }
        if let main = NSScreen.main {
            return main
        }
        let mouseLocation = NSEvent.mouseLocation
        if let hoveredScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return hoveredScreen
        }
        return NSScreen.screens.first
    }

    static func panelOrigin(
        for visibleFrame: CGRect,
        panelSize: CGSize = BottomDictationPillController.panelSize,
        bottomMargin: CGFloat = 18
    ) -> CGPoint {
        CGPoint(
            x: round(visibleFrame.midX - panelSize.width / 2),
            y: round(visibleFrame.minY + bottomMargin)
        )
    }

    static func pillRectInAppKitView(
        pillFrameInTopLeftHost: CGRect,
        containerHeight: CGFloat
    ) -> CGRect {
        guard !pillFrameInTopLeftHost.isEmpty else { return .zero }
        return CGRect(
            x: pillFrameInTopLeftHost.minX,
            y: containerHeight - pillFrameInTopLeftHost.maxY,
            width: pillFrameInTopLeftHost.width,
            height: pillFrameInTopLeftHost.height
        )
    }

    struct PointerMoveOutcome: Equatable, Sendable {
        let ignoresMouseEvents: Bool
        let shouldRefreshTrackingArea: Bool
        let shouldClearPointerInside: Bool
        let shouldHideTooltips: Bool
    }

    nonisolated static func evaluatePointerMove(
        currentlyIgnoringMouseEvents: Bool,
        pointerInsidePill: Bool,
        forcesInteractiveForError: Bool
    ) -> PointerMoveOutcome {
        if currentlyIgnoringMouseEvents {
            if pointerInsidePill {
                return PointerMoveOutcome(
                    ignoresMouseEvents: false,
                    shouldRefreshTrackingArea: true,
                    shouldClearPointerInside: false,
                    shouldHideTooltips: false
                )
            }
            return PointerMoveOutcome(
                ignoresMouseEvents: true,
                shouldRefreshTrackingArea: false,
                shouldClearPointerInside: false,
                shouldHideTooltips: false
            )
        } else {
            if !pointerInsidePill && !forcesInteractiveForError {
                return PointerMoveOutcome(
                    ignoresMouseEvents: true,
                    shouldRefreshTrackingArea: false,
                    shouldClearPointerInside: true,
                    shouldHideTooltips: true
                )
            }
            return PointerMoveOutcome(
                ignoresMouseEvents: false,
                shouldRefreshTrackingArea: false,
                shouldClearPointerInside: !pointerInsidePill,
                shouldHideTooltips: false
            )
        }
    }

    func setup() {
        guard panel == nil else { return }
        isActive = true

        let panel = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.tabbingMode = .disallowed
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.sharingType = .none // like the notch: never in screen shares

        let container = PillTrackingContainerView(frame: NSRect(origin: .zero, size: Self.panelSize))
        container.autoresizingMask = [.width, .height]
        container.onPointerInsideChange = { [weak self] inside in
            self?.syncIgnoresMouseEvents(pointerInside: inside)
        }

        let rootView = BottomDictationPill(
            coordinator: coordinator,
            presentation: presentation,
            onPillFrameChange: { [weak self] frame in
                self?.handlePillFrameChange(frame)
            }
        )
        .environment(appState)

        let host = NSHostingView(rootView: rootView)
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        panel.contentView = container

        self.containerView = container
        self.panel = panel

        update()
        observe()
    }

    func teardown() {
        isActive = false
        orderOutTask?.cancel()
        orderOutTask = nil
        if isObservingScreenCache {
            targetScreenCache.stopObserving()
            isObservingScreenCache = false
        }
        lastPinnedDisplayId = nil
        FloatingTooltipPresenter.shared.hideAll()
        presentation.isPresented = false
        containerView?.setTrackingRect(.zero)
        setIgnoresMouseEvents(true)
        setEntryMonitorsInstalled(false)
        panel?.close()
        panel = nil
        containerView = nil
        pillFrameInHost = .zero
    }

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            let enabled = appState.settingsManager.dictationIndicatorAtBottom
            if enabled {
                _ = coordinator.state
                if panel?.isVisible == true || presentation.isPresented {
                    _ = appState.settingsManager.pinnedDisplayId
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.update()
                self.observe()
            }
        }
    }

    private func update() {
        let enabled = appState.settingsManager.dictationIndicatorAtBottom
        if coordinator.dictationAtBottom != enabled {
            coordinator.dictationAtBottom = enabled
        }
        guard let panel else { return }

        let shouldShow = enabled && NotchCoordinator.isDictationFlowState(coordinator.state)
        if shouldShow {
            orderOutTask?.cancel()
            orderOutTask = nil

            let wasVisible = panel.isVisible && presentation.isPresented
            if !isObservingScreenCache {
                targetScreenCache.startObserving()
                isObservingScreenCache = true
            }

            let nextState = BottomDictationPill.renderedState(for: coordinator.state)
            if presentation.renderedState != nextState {
                presentation.renderedState = nextState
            }

            let pinnedDisplayId = appState.settingsManager.pinnedDisplayId
            if !wasVisible || lastPinnedDisplayId != pinnedDisplayId || targetScreenCache.currentValue == nil {
                lastPinnedDisplayId = pinnedDisplayId
                repositionPanel(panel, pinnedDisplayId: pinnedDisplayId)
            }

            if !panel.isVisible {
                panel.orderFrontRegardless()
            }

            updateTrackingRect()
            syncIgnoresMouseEvents(pointerInside: containerView?.isPointerInside ?? false)

            if !presentation.isPresented {
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.isActive,
                          self.appState.settingsManager.dictationIndicatorAtBottom,
                          NotchCoordinator.isDictationFlowState(self.coordinator.state)
                    else { return }
                    self.presentation.isPresented = true
                    self.updateTrackingRect()
                }
            }
        } else {
            if isObservingScreenCache {
                targetScreenCache.stopObserving()
                isObservingScreenCache = false
            }
            containerView?.setTrackingRect(.zero)
            setIgnoresMouseEvents(true)
            setEntryMonitorsInstalled(false)
            FloatingTooltipPresenter.shared.hideAll()
            if presentation.isPresented {
                presentation.isPresented = false
            }

            guard panel.isVisible else { return }
            if orderOutTask == nil {
                let delayMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 180 : 220
                orderOutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard let self, !Task.isCancelled else { return }
                    self.orderOutTask = nil
                    guard !self.presentation.isPresented else { return }
                    self.panel?.orderOut(nil)
                    self.pillFrameInHost = .zero
                }
            }
        }
    }

    private func repositionPanel(_ panel: NonActivatingPillPanel, pinnedDisplayId: Int?) {
        let screen = targetScreenCache.value(for: pinnedDisplayId)
        guard let visibleFrame = screen?.visibleFrame else { return }
        let origin = Self.panelOrigin(for: visibleFrame, panelSize: Self.panelSize)
        if abs(panel.frame.origin.x - origin.x) > 0.5 || abs(panel.frame.origin.y - origin.y) > 0.5 {
            panel.setFrameOrigin(origin)
            containerView?.refreshTrackingArea()
        }
    }

    private func handlePillFrameChange(_ frame: CGRect) {
        pillFrameInHost = frame
        updateTrackingRect()
    }

    private func updateTrackingRect() {
        guard let panel, let containerView else { return }
        guard panel.isVisible, presentation.isPresented, !pillFrameInHost.isEmpty else {
            containerView.setTrackingRect(.zero)
            setIgnoresMouseEvents(!forcesInteractiveForError)
            setEntryMonitorsInstalled(false)
            return
        }

        let localRect = Self.pillRectInAppKitView(
            pillFrameInTopLeftHost: pillFrameInHost,
            containerHeight: containerView.bounds.height
        )
        containerView.setTrackingRect(localRect)
        setEntryMonitorsInstalled(true)
    }

    /// A window with ignoresMouseEvents = true gets no tracking-area events,
    /// so the tracking area alone can never turn hover on. While the pill is
    /// visible, global + local mouse-moved monitors detect when the pointer
    /// enters the pill rect (whether Resonant is background or frontmost) and
    /// flip the panel interactive + refresh the tracking area with `.assumeInside`,
    /// and restore click-through if the pointer leaves without `mouseExited`.
    private func setEntryMonitorsInstalled(_ installed: Bool) {
        if installed {
            if globalEntryMonitor == nil {
                globalEntryMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handlePointerMoved() }
                }
            }
            if localEntryMonitor == nil {
                localEntryMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                    MainActor.assumeIsolated { self?.handlePointerMoved() }
                    return event
                }
            }
        } else {
            if let monitor = globalEntryMonitor {
                NSEvent.removeMonitor(monitor)
                globalEntryMonitor = nil
            }
            if let monitor = localEntryMonitor {
                NSEvent.removeMonitor(monitor)
                localEntryMonitor = nil
            }
        }
    }

    private func handlePointerMoved() {
        guard let panel, let containerView, let window = containerView.window else { return }
        let localRect = Self.pillRectInAppKitView(
            pillFrameInTopLeftHost: pillFrameInHost,
            containerHeight: containerView.bounds.height
        )
        let inside = !localRect.isEmpty
            && window.convertToScreen(containerView.convert(localRect, to: nil)).contains(NSEvent.mouseLocation)
        let outcome = Self.evaluatePointerMove(
            currentlyIgnoringMouseEvents: panel.ignoresMouseEvents,
            pointerInsidePill: inside,
            forcesInteractiveForError: forcesInteractiveForError
        )
        if outcome.shouldClearPointerInside {
            containerView.clearPointerInsideState()
        }
        setIgnoresMouseEvents(outcome.ignoresMouseEvents)
        if outcome.shouldHideTooltips {
            FloatingTooltipPresenter.shared.hideAll()
        }
        if outcome.shouldRefreshTrackingArea {
            containerView.refreshTrackingArea(forceReport: true)
        }
    }

    private var forcesInteractiveForError: Bool {
        guard case .error(let message, let subtype) = coordinator.state else { return false }
        let issue = notchIssuePresentation(
            message: message,
            subtype: subtype,
            offersRetry: appState.canRetryLastFailedDictation
        )
        return issue.actionLabel != nil
    }

    private func syncIgnoresMouseEvents(pointerInside: Bool) {
        setIgnoresMouseEvents(!(pointerInside || forcesInteractiveForError))
    }

    private func setIgnoresMouseEvents(_ ignores: Bool) {
        if ignores {
            FloatingTooltipPresenter.shared.hideAll()
        }
        guard let panel, panel.ignoresMouseEvents != ignores else { return }
        panel.ignoresMouseEvents = ignores
    }
}

private struct BottomPillFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty {
            value = next
        }
    }
}

private struct BottomPillOrbView: View {
    let coordinator: NotchCoordinator
    let mode: String
    let customHue: Double
    let isLocked: Bool
    let reactive: Bool

    var body: some View {
        let level = reactive ? CGFloat(coordinator.audioLevel) : 0.12
        let isDimmed = reactive ? coordinator.isAudioInputSilent : false

        ZStack(alignment: .bottomTrailing) {
            OriginalOrbView(
                mode: mode,
                reactiveLevel: level,
                expression: nil,
                customHue: customHue,
                isDimmed: isDimmed
            )
            .frame(width: 20, height: 20)

            Group {
                if isLocked {
                    OriginalRecordingLockBadge()
                } else if originalModeTheme(for: mode) != nil {
                    OriginalModeIconBadge(mode: mode)
                }
            }
            .offset(x: 1, y: 1)
        }
    }
}

private struct BottomPillElapsedTimerView: View {
    let coordinator: NotchCoordinator
    let isLocked: Bool
    let isToggleMode: Bool

    var body: some View {
        let elapsed = coordinator.recordingElapsed
        if (isLocked || isToggleMode) && elapsed >= 1 {
            Text(formatElapsed(elapsed))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.48))
        }
    }

    private func formatElapsed(_ timeInterval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(timeInterval.rounded(.down)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private struct BottomPillProcessingProgressView: View {
    let coordinator: NotchCoordinator

    var body: some View {
        let progress = coordinator.processingProgress
        if progress > 0 {
            Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.55))
        }
    }
}

struct BottomDictationPill: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let coordinator: NotchCoordinator
    /// Renders regardless of the setting (snapshots and previews).
    var alwaysShow = false
    var presentation: BottomPillPresentationModel? = nil
    var onPillFrameChange: (CGRect) -> Void = { _ in }

    static func renderedState(for state: NotchOverlayState) -> NotchOverlayState {
        switch state {
        case .recording(let mode, _, _):
            return .recording(mode: mode, level: 0, elapsed: 0)
        case .command(.listening):
            return .command(stage: .listening(level: 0, elapsed: 0))
        case .command(.awaitingFollowUp(_, _, let status)):
            return .command(stage: .awaitingFollowUp(level: 0, elapsed: 0, status: status))
        case .processing(_, let stage):
            return .processing(progress: 0, stage: stage)
        case .idle, .done, .notice, .error, .hotMic, .command(.thinking), .command(.result):
            return state
        }
    }

    var body: some View {
        let activeState = presentation?.renderedState ?? coordinator.state
        let settingAllows = alwaysShow || appState.settingsManager.dictationIndicatorAtBottom
        let isVisible: Bool = if let presentation {
            settingAllows && presentation.isPresented
        } else {
            settingAllows && NotchCoordinator.isDictationFlowState(coordinator.state)
        }
        let pillTransition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .opacity
                    .combined(with: .scale(scale: 0.92, anchor: .bottom))
                    .combined(with: .offset(y: 8)),
                removal: .opacity
                    .combined(with: .scale(scale: 0.96, anchor: .bottom))
            )
        let visibilityAnimation: Animation = isVisible
            ? (reduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.30, dampingFraction: 0.86, blendDuration: 0))
            : (reduceMotion ? .easeOut(duration: 0.16) : .easeOut(duration: 0.2))

        VStack {
            Spacer(minLength: 0)
            if isVisible {
                content(for: activeState)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minWidth: 300, maxWidth: 520)
                    .fixedSize(horizontal: true, vertical: true)
                    .background {
                        ZStack {
                            DarkHudMaterialBackground()
                            Color.black.opacity(0.42)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .compositingGroup()
                        .shadow(color: .black.opacity(0.28), radius: 14, y: 5)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(pillBorderColor(for: activeState), lineWidth: 0.5)
                    }
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: BottomPillFramePreferenceKey.self,
                                value: proxy.frame(in: .named("bottomPillCanvas"))
                            )
                        }
                    }
                    .environment(\.colorScheme, .dark)
                    .transition(pillTransition)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 10)
        .coordinateSpace(.named("bottomPillCanvas"))
        .animation(visibilityAnimation, value: isVisible)
        .animation(
            reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.28, dampingFraction: 0.88, blendDuration: 0),
            value: layoutAnimationKey(for: activeState)
        )
        .onPreferenceChange(BottomPillFramePreferenceKey.self) { frame in
            onPillFrameChange(frame)
        }
        .onChange(of: isVisible) { _, visible in
            if !visible {
                onPillFrameChange(.zero)
            }
        }
    }

    private var hotkey: String {
        let trigger = appState.settingsManager.hotkeyTrigger
        return trigger == .fn ? "fn" : trigger.shortName
    }

    private func issue(for state: NotchOverlayState) -> NotchIssuePresentation? {
        guard case .error(let message, let subtype) = state else { return nil }
        return notchIssuePresentation(message: message, subtype: subtype, offersRetry: appState.canRetryLastFailedDictation)
    }

    private func orbMode(for mode: DictationMode) -> String {
        switch mode {
        case .dictation: return "listening"
        case .memo: return "memo"
        case .command: return "command"
        }
    }

    private func pillBorderColor(for state: NotchOverlayState) -> Color {
        switch state {
        case .recording(.command, _, _), .command:
            return originalModeAccentColor(for: "command").opacity(0.32)
        default:
            return Color.white.opacity(0.14)
        }
    }

    private func layoutAnimationKey(for state: NotchOverlayState) -> String {
        switch state {
        case .idle: return "idle"
        case .recording(let mode, _, _): return "recording:\(mode.rawValue)"
        case .processing: return "processing"
        case .done: return "done"
        case .notice: return "notice"
        case .error: return "error"
        case .hotMic: return "hotMic"
        case .command(let stage):
            switch stage {
            case .listening: return "command:listening"
            case .awaitingFollowUp: return "command:awaitingFollowUp"
            case .thinking: return "command:thinking"
            case .result: return "command:result"
            }
        }
    }

    @ViewBuilder
    private func content(for state: NotchOverlayState) -> some View {
        switch state {
        case .recording(let mode, _, _):
            let visualMode = orbMode(for: mode)
            let isLocked = coordinator.recordingLocked
            let holdLabel = NotchCoordinator.recordingHoldLabel(
                mode: mode,
                locked: isLocked,
                hotkey: hotkey,
                hotkeyMode: appState.settingsManager.hotkeyMode
            ) ?? ""

            HStack(alignment: .center, spacing: 10) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: visualMode,
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: isLocked,
                    reactive: true
                )

                VStack(alignment: .leading, spacing: 5) {
                    if let live = coordinator.recordingLiveText?.trimmingCharacters(in: .whitespacesAndNewlines), !live.isEmpty {
                        Text(live)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(2)
                            .truncationMode(.head) // newest words stay visible
                            .frame(maxWidth: 420, alignment: .leading)
                    }
                    if let hint = coordinator.recordingHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
                        Label(hint, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.orange.opacity(0.95))
                            .lineLimit(2)
                    }
                    RecordingMetaLine(
                        hold: holdLabel,
                        hotkey: hotkey,
                        micInfo: coordinator.recordingMicInfo,
                        isAudioSilent: coordinator.isAudioInputSilent,
                        tooltipEdge: .above
                    )
                }

                BottomPillElapsedTimerView(
                    coordinator: coordinator,
                    isLocked: isLocked,
                    isToggleMode: appState.settingsManager.hotkeyMode.normalized == .toggle
                )
            }

        case .command(let stage):
            commandContent(stage)

        case .processing(_, let stage):
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(stage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .lineLimit(1)
                BottomPillProcessingProgressView(coordinator: coordinator)
            }

        case .done(let text):
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.82))
                Text(text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
            }

        case .error:
            if let issue = issue(for: state) {
                errorRow(issue, state: state)
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func commandContent(_ stage: NotchOverlayState.CommandStage) -> some View {
        switch stage {
        case .listening:
            let holdLabel = NotchCoordinator.recordingHoldLabel(
                mode: .command,
                locked: false,
                hotkey: hotkey,
                hotkeyMode: appState.settingsManager.hotkeyMode
            ) ?? "Command"
            HStack(alignment: .center, spacing: 10) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: true
                )
                RecordingMetaLine(
                    hold: holdLabel,
                    hotkey: hotkey,
                    micInfo: coordinator.recordingMicInfo,
                    isAudioSilent: coordinator.isAudioInputSilent,
                    tooltipEdge: .above
                )
            }

        case .awaitingFollowUp(_, _, let status):
            HStack(alignment: .center, spacing: 10) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: true
                )
                VStack(alignment: .leading, spacing: 5) {
                    Text(status)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(2)
                        .frame(maxWidth: 420, alignment: .leading)
                    RecordingMetaLine(
                        hold: "Command · listening",
                        hotkey: hotkey,
                        micInfo: coordinator.recordingMicInfo,
                        isAudioSilent: coordinator.isAudioInputSilent,
                        tooltipEdge: .above
                    )
                }
            }

        case .thinking(let status):
            HStack(alignment: .center, spacing: 10) {
                BottomPillOrbView(
                    coordinator: coordinator,
                    mode: "command",
                    customHue: appState.settingsManager.dictationOrbHue,
                    isLocked: false,
                    reactive: false
                )
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text(status)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)
            }

        case .result(let text, let success):
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: success ? "checkmark" : "exclamationmark.triangle.fill")
                    .font(.system(size: success ? 10 : 12, weight: .bold))
                    .foregroundStyle(success ? Color.white.opacity(0.85) : Color.orange.opacity(0.95))
                Text(text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(2)
            }
        }
    }

    private func errorRow(_ issue: NotchIssuePresentation, state: NotchOverlayState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: issue.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(issue.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                if let detail = issue.detail {
                    Text(detail)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.66))
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: 340, alignment: .leading)
            if let action = issue.actionLabel {
                Button(action) {
                    if issue.performsRetry {
                        Task { await appState.retryLastFailedDictation() }
                    } else if case .error(let message, let subtype) = state {
                        appState.performNotchIssueFix(message: message, subtype: subtype)
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                )
                .clickableCursor()
            }
        }
    }
}
