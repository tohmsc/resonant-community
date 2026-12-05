import AppKit
import Foundation

// MARK: - Top Notch Adapter

@MainActor
final class NotchVisualizationAdapter: IndicatorVisualizationAdapter {
    let style: DictationIndicatorStyle = .notch
    let capabilities: IndicatorVisualizationCapabilities = .topNotchOwner

    private let coordinator: NotchCoordinator
    private let appState: AppState
    let windowManager: NotchWindowManager

    var isVisible: Bool {
        windowManager.isPanelVisibleForTesting
    }

    init(coordinator: NotchCoordinator, appState: AppState) {
        self.coordinator = coordinator
        self.appState = appState
        self.windowManager = NotchWindowManager(coordinator: coordinator, appState: appState)
    }

    func setup() {
        windowManager.setup()
    }

    func teardown() {
        windowManager.teardown()
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        windowManager.syncNotchOverlayVisibility()
    }

    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        windowManager.indicatorAnchor()
    }

    func repositionForDisplayChange() {
        windowManager.repositionToTargetScreen()
    }

    func presentModelReady(
        title: String,
        detail: String?,
        source: ModelPreparationSource,
        duration: Duration,
        isQuietSettingsCompletion: Bool
    ) -> Bool {
        guard !isQuietSettingsCompletion else {
            return false
        }
        guard appState.isOverlayReadyForPresentation, !appState.settingsManager.notchHidden else {
            return false
        }
        // The notch speaks only for people who chose it. For any other
        // indicator its window is hidden, and a notice queued here would
        // surface later, the moment something else opened the notch.
        guard appState.settingsManager.dictationIndicatorStyle == .notch else {
            return false
        }
        guard !NotchCoordinator.isDictationFlowState(coordinator.state) else {
            return true
        }
        coordinator.showNotice(
            NotchOverlayState.Notice(
                title: title,
                detail: detail,
                icon: "checkmark.circle.fill"
            ),
            timeout: duration
        )
        return true
    }
}

// MARK: - Bottom Pill Adapter

@MainActor
final class BottomPillVisualizationAdapter: IndicatorVisualizationAdapter {
    let style: DictationIndicatorStyle = .bottomPill
    let capabilities: IndicatorVisualizationCapabilities = .richExternalOwner

    private let coordinator: NotchCoordinator
    private let appState: AppState
    private var controller: BottomDictationPillController?
    private var isSetUp = false

    var isVisible: Bool {
        controller?.isPanelVisibleForTesting ?? false
    }

    init(coordinator: NotchCoordinator, appState: AppState) {
        self.coordinator = coordinator
        self.appState = appState
    }

    func setup() {
        isSetUp = true
    }

    func teardown() {
        isSetUp = false
        controller?.teardown()
        controller = nil
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        if !isActiveForSelection && controller == nil {
            return
        }
        let activeController = ensureController()
        activeController.render(snapshot: snapshot, isActiveForSelection: isActiveForSelection)
    }

    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        controller?.indicatorAnchor()
    }

    func repositionForDisplayChange() {
        controller?.repositionForDisplayChange()
    }

    func presentModelReady(
        title: String,
        detail: String?,
        source: ModelPreparationSource,
        duration: Duration,
        isQuietSettingsCompletion: Bool
    ) -> Bool {
        guard appState.isOverlayReadyForPresentation else {
            return false
        }
        guard !NotchCoordinator.isDictationFlowState(coordinator.state) else {
            return true
        }
        coordinator.showDone(title, timeout: duration)
        return true
    }

    private func ensureController() -> BottomDictationPillController {
        if let controller {
            return controller
        }
        let created = BottomDictationPillController(coordinator: coordinator, appState: appState)
        if isSetUp {
            created.setup(externallyDriven: true)
        }
        controller = created
        return created
    }
}

// MARK: - Floating Micro Indicator Adapters

@MainActor
class FloatingMicroVisualizationAdapter: IndicatorVisualizationAdapter {
    let style: DictationIndicatorStyle
    let capabilities: IndicatorVisualizationCapabilities = .floatingMicroOwner

    private let coordinator: NotchCoordinator
    private let appState: AppState
    private var controller: MicroDictationIndicatorController?
    private var isSetUp = false

    var isVisible: Bool {
        controller?.isVisible ?? false
    }

    init(style: DictationIndicatorStyle, coordinator: NotchCoordinator, appState: AppState) {
        self.style = style
        self.coordinator = coordinator
        self.appState = appState
    }

    func setup() {
        isSetUp = true
    }

    func teardown() {
        isSetUp = false
        controller?.teardown()
        controller = nil
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        if !isActiveForSelection && controller == nil {
            return
        }
        let activeController = ensureController()
        activeController.render(snapshot: snapshot, isActiveForSelection: isActiveForSelection)
    }

    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        controller?.indicatorAnchor()
    }

    func repositionForDisplayChange() {
        controller?.repositionForDisplayChange()
    }

    private func ensureController() -> MicroDictationIndicatorController {
        if let controller {
            return controller
        }
        let created = MicroDictationIndicatorController(
            coordinator: coordinator,
            appState: appState,
            boundStyle: style
        )
        if isSetUp {
            created.setup(externallyDriven: true)
        }
        controller = created
        return created
    }
}

@MainActor
final class GlassOrbVisualizationAdapter: FloatingMicroVisualizationAdapter {
    init(coordinator: NotchCoordinator, appState: AppState) {
        super.init(style: .glassOrb, coordinator: coordinator, appState: appState)
    }
}

@MainActor
final class CaretDotVisualizationAdapter: FloatingMicroVisualizationAdapter {
    init(coordinator: NotchCoordinator, appState: AppState) {
        super.init(style: .caretDot, coordinator: coordinator, appState: appState)
    }
}

@MainActor
final class BezelSlitVisualizationAdapter: FloatingMicroVisualizationAdapter {
    init(coordinator: NotchCoordinator, appState: AppState) {
        super.init(style: .bezelSlit, coordinator: coordinator, appState: appState)
    }
}

@MainActor
final class LeftMarginSliverVisualizationAdapter: FloatingMicroVisualizationAdapter {
    init(coordinator: NotchCoordinator, appState: AppState) {
        super.init(style: .leftMarginSliver, coordinator: coordinator, appState: appState)
    }
}

@MainActor
final class CornerChamferVisualizationAdapter: FloatingMicroVisualizationAdapter {
    init(coordinator: NotchCoordinator, appState: AppState) {
        super.init(style: .cornerChamfer, coordinator: coordinator, appState: appState)
    }
}

@MainActor
final class WindowCornerPipVisualizationAdapter: FloatingMicroVisualizationAdapter {
    init(coordinator: NotchCoordinator, appState: AppState) {
        super.init(style: .windowCornerPip, coordinator: coordinator, appState: appState)
    }
}

// MARK: - Menu Bar Glyph Adapter

@MainActor
final class MenuBarGlyphVisualizationAdapter: IndicatorVisualizationAdapter {
    let style: DictationIndicatorStyle = .menuBarGlyph
    let capabilities: IndicatorVisualizationCapabilities = .menuBarOwner

    private let coordinator: NotchCoordinator
    private let appState: AppState
    private var glyphView: MenuBarMicroGlyphView?
    private var isGlyphAttached = false

    var isVisible: Bool {
        isGlyphAttached
    }

    init(coordinator: NotchCoordinator, appState: AppState) {
        self.coordinator = coordinator
        self.appState = appState
    }

    func setup() {}

    func teardown() {
        deactivate(restoreIcon: false)
    }

    func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
        guard isActiveForSelection, snapshot.isOverlayReadyForPresentation else {
            deactivate(restoreIcon: true)
            return
        }

        let basePhase = MenuBarMicroGlyphView.Phase.from(snapshot.overlayState)
        let phase: MenuBarMicroGlyphView.Phase = (basePhase == .idle && snapshot.modelTransfer != nil)
            ? .processing
            : basePhase

        guard phase != .idle else {
            deactivate(restoreIcon: true)
            return
        }

        guard let host = appState.menuBarGlyphHost else {
            return
        }

        let glyph = ensureGlyphView()
        let isLocked = snapshot.isRecordingLocked

        if !isGlyphAttached {
            isGlyphAttached = true
            host.attachGlyph(glyph, MenuBarMicroGlyphView.viewSize)
            glyph.start(
                levelProvider: { [weak coordinator] in
                    guard let coordinator, !coordinator.isAudioInputSilent else { return 0 }
                    return coordinator.audioLevel
                },
                phase: phase,
                locked: isLocked
            )
        } else {
            glyph.update(phase: phase, locked: isLocked)
        }

        switch phase {
        case .listening, .memo, .command:
            if let anchor = indicatorAnchor() {
                MicroMicTooltipController.shared.sync(
                    snapshot.micInfo,
                    anchorScreenRect: anchor.rect,
                    edge: anchor.edge
                )
            }
        case .idle, .processing, .done, .error:
            MicroMicTooltipController.shared.hide()
        }
    }

    func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? {
        let rect = appState.menuBarGlyphHost?.anchorRectProvider() ?? appState.statusItemAnchorRectProvider?()
        return rect.map { ($0, .below) }
    }

    func repositionForDisplayChange() {}

    private func ensureGlyphView() -> MenuBarMicroGlyphView {
        if let glyphView {
            return glyphView
        }
        let created = MenuBarMicroGlyphView(
            frame: NSRect(origin: .zero, size: MenuBarMicroGlyphView.viewSize)
        )
        created.onHoverChanged = { [weak self] hovering, screenRect in
            self?.handleHoverChanged(hovering, screenRect: screenRect)
        }
        glyphView = created
        return created
    }

    private func handleHoverChanged(_ hovering: Bool, screenRect: CGRect) {
        guard isGlyphAttached else { return }
        guard hovering else {
            MicroMicTooltipController.shared.endHover()
            return
        }
        let phase = MenuBarMicroGlyphView.Phase.from(coordinator.state)
        switch phase {
        case .listening, .memo, .command:
            MicroMicTooltipController.shared.beginHover(
                coordinator.recordingMicInfo,
                anchorScreenRect: screenRect,
                edge: .below
            )
        case .idle, .processing, .done, .error:
            break
        }
    }

    private func deactivate(restoreIcon: Bool) {
        glyphView?.stop()
        if isGlyphAttached {
            isGlyphAttached = false
            MicroMicTooltipController.shared.hide()
            if let glyph = glyphView {
                appState.menuBarGlyphHost?.detachGlyph(glyph, restoreIcon)
            }
        } else if let glyph = glyphView {
            glyph.removeFromSuperview()
        }
    }
}
