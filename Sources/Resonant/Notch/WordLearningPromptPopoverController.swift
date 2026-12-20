import AppKit
import Observation
import SwiftUI

/// Pure anchor resolution for floating word-learning prompt popovers across all
/// dictation indicator styles.
enum WordLearningPromptAnchorResolver {
    struct AnchorResolution: Equatable, Sendable {
        let anchorRect: CGRect
        let edge: FloatingTooltipEdge
        let screenVisibleFrame: CGRect
    }

    private static let caretOrPipPanelSize = CGSize(width: 36, height: 36)
    private static let bezelSlitPanelSize = CGSize(width: 72, height: 8)
    private static let leftMarginSliverPanelSize = CGSize(width: 28, height: 42)
    private static let menuBarGlyphSize = CGSize(width: 38, height: 22)

    nonisolated static func resolveAnchor(
        for style: DictationIndicatorStyle,
        screens: [MicroScreenSnapshot],
        pinnedDisplayId: Int?,
        glassOrbSize: GlassOrbSize = .medium,
        glassOrbPosition: CGPoint = GlassOrbGeometry.defaultPosition,
        statusItemRect: CGRect? = nil,
        glassCircleAnchor: (rect: CGRect, edge: FloatingTooltipEdge)? = nil,
        trackedRead: MicroTrackedAnchorRead? = nil,
        mouseLocation: CGPoint = .zero
    ) -> AnchorResolution? {
        let pinnedScreen = MicroIndicatorAnchorResolver.resolvePinnedScreen(
            pinnedDisplayId: pinnedDisplayId,
            screens: screens
        )
        let targetScreen = MicroIndicatorAnchorResolver.resolveTargetScreen(
            pinnedDisplayId: pinnedDisplayId,
            screens: screens,
            mouseLocation: mouseLocation
        )

        switch style {
        case .glassOrb:
            guard let targetScreen else { return nil }
            let panelSize = GlassOrbGeometry.panelSize(for: glassOrbSize)
            let origin = GlassOrbGeometry.origin(
                normalized: glassOrbPosition,
                panelSize: panelSize,
                visibleFrame: targetScreen.visibleFrame
            )
            let orbRect = GlassOrbGeometry.orbRect(inPanelFrame: CGRect(origin: origin, size: panelSize))
            let edge = MicroMicDisplayPolicy.tooltipEdge(
                for: .glassOrb,
                indicator: orbRect,
                visibleFrame: targetScreen.visibleFrame
            )
            return AnchorResolution(
                anchorRect: orbRect,
                edge: edge,
                screenVisibleFrame: targetScreen.visibleFrame
            )

        case .bezelSlit:
            guard let targetScreen else { return nil }
            let origin = MicroIndicatorAnchorResolver.bezelSlitOrigin(
                screenFrame: targetScreen.frame,
                panelSize: bezelSlitPanelSize
            )
            let slitRect = CGRect(
                x: origin.x + (bezelSlitPanelSize.width - 68) / 2,
                y: origin.y,
                width: 68,
                height: 2.5
            )
            return AnchorResolution(
                anchorRect: slitRect,
                edge: .above,
                screenVisibleFrame: targetScreen.visibleFrame
            )

        case .leftMarginSliver:
            guard let targetScreen else { return nil }
            let origin = MicroIndicatorAnchorResolver.leftMarginSliverOrigin(
                screenFrame: targetScreen.frame,
                visibleFrame: targetScreen.visibleFrame,
                panelSize: leftMarginSliverPanelSize
            )
            let sliverRect = CGRect(
                x: origin.x,
                y: origin.y + (leftMarginSliverPanelSize.height - 36) / 2,
                width: 4,
                height: 36
            )
            return AnchorResolution(
                anchorRect: sliverRect,
                edge: .right,
                screenVisibleFrame: targetScreen.visibleFrame
            )

        case .cornerChamfer:
            guard let targetScreen else { return nil }
            let origin = MicroIndicatorAnchorResolver.cornerChamferOrigin(screenFrame: targetScreen.frame)
            let chamferRect = CGRect(origin: origin, size: CGSize(width: 22, height: 22))
            return AnchorResolution(
                anchorRect: chamferRect,
                edge: .above,
                screenVisibleFrame: targetScreen.visibleFrame
            )

        case .menuBarGlyph:
            if let statusItemRect,
               !statusItemRect.isEmpty,
               statusItemRect.origin.x.isFinite,
               statusItemRect.origin.y.isFinite {
                let center = CGPoint(x: statusItemRect.midX, y: statusItemRect.midY)
                let screen = screens.first(where: { $0.frame.contains(center) })
                    ?? screens.first(where: { $0.frame.intersects(statusItemRect) })
                    ?? targetScreen
                guard let visibleFrame = screen?.visibleFrame else { return nil }
                return AnchorResolution(
                    anchorRect: statusItemRect,
                    edge: .below,
                    screenVisibleFrame: visibleFrame
                )
            }
            guard let targetScreen else { return nil }
            let visible = targetScreen.visibleFrame
            let fallbackRect = CGRect(
                x: max(visible.minX, visible.maxX - 96),
                y: visible.maxY,
                width: menuBarGlyphSize.width,
                height: menuBarGlyphSize.height
            )
            return AnchorResolution(
                anchorRect: fallbackRect,
                edge: .below,
                screenVisibleFrame: visible
            )

        case .notch:
            guard let targetScreen else { return nil }
            let visible = targetScreen.visibleFrame
            let topCenter = CGRect(
                x: round(visible.midX - 60),
                y: visible.maxY,
                width: 120,
                height: 1
            )
            return AnchorResolution(
                anchorRect: topCenter,
                edge: .below,
                screenVisibleFrame: visible
            )

        case .caretDot:
            guard let anchor = MicroIndicatorAnchorResolver.caretAnchor(
                caretAppKitRect: trackedRead?.caretRect,
                elementAppKitRect: trackedRead?.elementRect,
                pointer: mouseLocation,
                panelSize: caretOrPipPanelSize,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            ) else { return nil }
            let dotRect = CGRect(origin: anchor.origin, size: caretOrPipPanelSize).insetBy(dx: 10, dy: 10)
            let dotScreen = screens.first(where: {
                $0.frame.contains(CGPoint(x: dotRect.midX, y: dotRect.midY))
            }) ?? targetScreen
            guard let visibleFrame = dotScreen?.visibleFrame else { return nil }
            return AnchorResolution(
                anchorRect: dotRect,
                edge: .above,
                screenVisibleFrame: visibleFrame
            )

        case .windowCornerPip:
            guard let origin = MicroIndicatorAnchorResolver.resolvedWindowCornerPipOrigin(
                windowAppKitRect: trackedRead?.windowRect,
                panelSize: caretOrPipPanelSize,
                screens: screens,
                fallbackScreen: targetScreen,
                pinnedScreen: pinnedScreen
            ) else { return nil }
            let pipRect = CGRect(origin: origin, size: caretOrPipPanelSize).insetBy(dx: 10, dy: 10)
            let pipScreen = screens.first(where: {
                $0.frame.contains(CGPoint(x: pipRect.midX, y: pipRect.midY))
            }) ?? targetScreen
            guard let visibleFrame = pipScreen?.visibleFrame else { return nil }
            return AnchorResolution(
                anchorRect: pipRect,
                edge: .below,
                screenVisibleFrame: visibleFrame
            )

        case .bottomPill:
            if let glassCircleAnchor {
                let anchorCenter = CGPoint(x: glassCircleAnchor.rect.midX, y: glassCircleAnchor.rect.midY)
                let anchorScreen = screens.first(where: { $0.frame.contains(anchorCenter) }) ?? targetScreen
                guard let anchorScreen else { return nil }
                return AnchorResolution(
                    anchorRect: glassCircleAnchor.rect,
                    edge: glassCircleAnchor.edge,
                    screenVisibleFrame: anchorScreen.visibleFrame
                )
            }
            guard let targetScreen else { return nil }
            let visible = targetScreen.visibleFrame
            let bottomCenter = CGRect(
                x: round(visible.midX - 60),
                y: visible.minY + 18,
                width: 120,
                height: 1
            )
            return AnchorResolution(
                anchorRect: bottomCenter,
                edge: .above,
                screenVisibleFrame: visible
            )
        }
    }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct WordLearningPopoverContainerView: View {
    let prompt: WordLearningPrompt
    let countdown: WordLearningCountdown?
    let isHovered: Bool
    let shadowBleed: CGFloat
    let onAction: (WordLearningPrompt.Action) -> Void
    let onHoverChange: (Bool) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        WordLearningPromptCardView(
            prompt: prompt,
            countdown: countdown,
            isHovered: isHovered,
            style: .floatingCard,
            onAction: onAction,
            onHoverChange: onHoverChange
        )
        .background {
            ZStack {
                DarkHudMaterialBackground()
                Color.black.opacity(0.46)
            }
            .clipShape(shape)
            .compositingGroup()
            .shadow(color: .black.opacity(0.30), radius: 12, y: 5)
        }
        .overlay {
            shape.strokeBorder(borderColor, lineWidth: 0.5)
        }
        .environment(\.colorScheme, .dark)
        .padding(shadowBleed)
    }

    private var borderColor: Color {
        // Monochrome: feedback only firms the edge up.
        Color.white.opacity(prompt.feedback.isActive ? 0.16 : 0.24)
    }
}

/// Presents interactive word-learning prompts in a non-activating HUD panel
/// anchored near micro indicators, the menu bar glyph, or top-center when the
/// notch itself is hidden.
@MainActor
final class WordLearningPromptPopoverController {
    private static let maxCardWidth: CGFloat = 376
    private static let shadowBleed: CGFloat = 12
    private static let anchorGap: CGFloat = 10

    private let coordinator: NotchCoordinator
    private unowned let appState: AppState
    private let statusItemRectProvider: @MainActor () -> CGRect?
    private let screenSnapshotsCache: NotchScreenCache<Bool, [MicroScreenSnapshot]>

    private var panel: NonActivatingPillPanel?
    private var hostingView: FirstMouseHostingView<WordLearningPopoverContainerView>?
    private var sizingController: NSHostingController<WordLearningPopoverContainerView>?
    private var dynamicAnchorTask: Task<Void, Never>?
    private var lastPresentedPromptID: UUID?
    private var cachedDynamicRead: MicroTrackedAnchorRead?
    private var presentationToken: UInt64 = 0
    private var isActive = false
    private var isObservingScreenCache = false

    init(
        coordinator: NotchCoordinator,
        appState: AppState,
        statusItemRectProvider: @escaping @MainActor () -> CGRect?
    ) {
        self.coordinator = coordinator
        self.appState = appState
        self.statusItemRectProvider = statusItemRectProvider
        self.screenSnapshotsCache = NotchScreenCache(
            invalidatingOn: NotchWindowManager.targetScreenInvalidationTriggers
        ) { _ in
            MicroIndicatorAnchorResolver.captureScreenSnapshots()
        }
    }

    func setup() {
        guard !isActive else { return }
        isActive = true
        update()
        observe()
    }

    func teardown() {
        isActive = false
        dynamicAnchorTask?.cancel()
        dynamicAnchorTask = nil
        presentationToken &+= 1
        lastPresentedPromptID = nil
        cachedDynamicRead = nil
        if isObservingScreenCache {
            screenSnapshotsCache.stopObserving()
            isObservingScreenCache = false
        }
        panel?.ignoresMouseEvents = true
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        hostingView = nil
        sizingController = nil
    }

    private func observe() {
        guard isActive else { return }
        withObservationTracking {
            let isReady = appState.isOverlayReadyForPresentation
            let hasPrompt = coordinator.activeLearningPrompt != nil
            if isReady && hasPrompt {
                let showsFloating = coordinator.showsLearningPromptInFloatingPopover
                _ = coordinator.learningPromptSurface
                _ = coordinator.learningPromptCountdown
                _ = coordinator.isLearningPromptHovered
                _ = coordinator.state
                if showsFloating {
                    _ = appState.settingsManager.pinnedDisplayId
                    _ = appState.settingsManager.glassOrbSize
                    _ = appState.settingsManager.glassOrbPosition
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
        guard appState.isOverlayReadyForPresentation,
              coordinator.showsLearningPromptInFloatingPopover,
              let prompt = coordinator.activeLearningPrompt,
              case .floating(let anchorStyle) = coordinator.learningPromptSurface else {
            hidePopover()
            return
        }

        if !isObservingScreenCache {
            screenSnapshotsCache.startObserving()
            isObservingScreenCache = true
        }

        let isNewPrompt = (lastPresentedPromptID != prompt.id)
        if isNewPrompt {
            lastPresentedPromptID = prompt.id
            cachedDynamicRead = nil
            dynamicAnchorTask?.cancel()
            dynamicAnchorTask = nil
            if anchorStyle.tracksDynamicAnchor {
                startDynamicAnchorResolve(for: prompt.id, style: anchorStyle)
            }
        }

        let containerView = WordLearningPopoverContainerView(
            prompt: prompt,
            countdown: coordinator.learningPromptCountdown,
            isHovered: coordinator.isLearningPromptHovered,
            shadowBleed: Self.shadowBleed,
            onAction: { [weak coordinator] action in
                coordinator?.triggerLearningPromptAction(action, for: prompt.id)
            },
            onHoverChange: { [weak coordinator] hovered in
                coordinator?.setLearningPromptHovered(hovered)
            }
        )

        let panel = ensurePanel(initialView: containerView)
        guard let hostingView else { return }

        hostingView.rootView = containerView
        let maxPanelWidth = Self.maxCardWidth + Self.shadowBleed * 2
        let sizer: NSHostingController<WordLearningPopoverContainerView>
        if let existingSizer = sizingController {
            existingSizer.rootView = containerView
            sizer = existingSizer
        } else {
            let createdSizer = NSHostingController(rootView: containerView)
            sizingController = createdSizer
            sizer = createdSizer
        }
        let fitted = sizer.sizeThatFits(in: CGSize(width: maxPanelWidth, height: 600))

        let panelSize = CGSize(
            width: min(max(ceil(fitted.width), 220), maxPanelWidth),
            height: max(ceil(fitted.height), 56)
        )
        let cardSize = CGSize(
            width: max(0, panelSize.width - Self.shadowBleed * 2),
            height: max(0, panelSize.height - Self.shadowBleed * 2)
        )
        if abs(hostingView.frame.width - panelSize.width) > 0.5
            || abs(hostingView.frame.height - panelSize.height) > 0.5 {
            hostingView.frame = NSRect(origin: .zero, size: panelSize)
        }

        positionPanel(
            panel,
            panelSize: panelSize,
            cardSize: cardSize,
            anchorStyle: anchorStyle
        )

        presentationToken &+= 1
        panel.ignoresMouseEvents = false
        // Instant reveal with no fade-in delay; cancel any in-flight fade-out.
        if panel.alphaValue != 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = 1
            }
            panel.alphaValue = 1
        }
        if !panel.isVisible || !panel.isOnActiveSpace {
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: IndicatorOverlayWindowSupport.calloutWindowLevel
            )
        }
    }

    private func positionPanel(
        _ panel: NonActivatingPillPanel,
        panelSize: CGSize,
        cardSize: CGSize,
        anchorStyle: DictationIndicatorStyle
    ) {
        let screens = screenSnapshotsCache.value(for: true)
        guard let anchor = WordLearningPromptAnchorResolver.resolveAnchor(
            for: anchorStyle,
            screens: screens,
            pinnedDisplayId: appState.settingsManager.pinnedDisplayId,
            glassOrbSize: appState.settingsManager.glassOrbSize,
            glassOrbPosition: appState.settingsManager.glassOrbPosition,
            statusItemRect: anchorStyle == .menuBarGlyph ? statusItemRectProvider() : nil,
            glassCircleAnchor: anchorStyle == .bottomPill ? appState.indicatorRouter?.activeIndicatorAnchor() : nil,
            trackedRead: cachedDynamicRead,
            mouseLocation: NSEvent.mouseLocation
        ) else { return }

        let clampRect = anchor.screenVisibleFrame.insetBy(dx: 8, dy: 8)
        let cardOrigin = FloatingTooltipPlacement.cardOrigin(
            cardSize: cardSize,
            anchor: anchor.anchorRect,
            edge: anchor.edge,
            clampRect: clampRect,
            gap: Self.anchorGap
        )
        let panelOrigin = CGPoint(
            x: cardOrigin.x - Self.shadowBleed,
            y: cardOrigin.y - Self.shadowBleed
        )
        let targetFrame = NSRect(origin: panelOrigin, size: panelSize)
        if Self.framesDiffer(panel.frame, targetFrame) {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func startDynamicAnchorResolve(for promptID: UUID, style: DictationIndicatorStyle) {
        let screens = screenSnapshotsCache.value(for: true)
        let primaryMaxY = MicroIndicatorAnchorResolver.primaryScreenMaxY(from: screens)
        dynamicAnchorTask = Task { @MainActor [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> MicroTrackedAnchorRead in
                switch style {
                case .windowCornerPip:
                    return MicroIndicatorAnchorResolver.readTrackedWindow(
                        cachedWindow: nil,
                        primaryMaxY: primaryMaxY
                    )
                case .caretDot:
                    return MicroIndicatorAnchorResolver.readTrackedCaret(
                        cachedElement: nil,
                        primaryMaxY: primaryMaxY
                    )
                default:
                    return MicroTrackedAnchorRead(didFullResolve: false)
                }
            }.value

            guard let self,
                  !Task.isCancelled,
                  self.isActive,
                  self.lastPresentedPromptID == promptID,
                  !read.isEmpty else {
                return
            }
            self.cachedDynamicRead = read
            if let panel = self.panel,
               panel.isVisible,
               case .floating(let currentStyle) = self.coordinator.learningPromptSurface,
               currentStyle == style {
                let panelSize = panel.frame.size
                let cardSize = CGSize(
                    width: max(0, panelSize.width - Self.shadowBleed * 2),
                    height: max(0, panelSize.height - Self.shadowBleed * 2)
                )
                self.positionPanel(
                    panel,
                    panelSize: panelSize,
                    cardSize: cardSize,
                    anchorStyle: style
                )
            }
        }
    }

    private func hidePopover() {
        dynamicAnchorTask?.cancel()
        dynamicAnchorTask = nil
        lastPresentedPromptID = nil
        cachedDynamicRead = nil
        sizingController = nil
        if isObservingScreenCache {
            screenSnapshotsCache.stopObserving()
            isObservingScreenCache = false
        }

        guard let panel, panel.isVisible else {
            panel?.ignoresMouseEvents = true
            return
        }
        panel.ignoresMouseEvents = true
        let expectedToken = presentationToken

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil)
            return
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            Task { @MainActor [weak self, weak panel] in
                guard let self,
                      self.isActive,
                      self.presentationToken == expectedToken,
                      !self.coordinator.showsLearningPromptInFloatingPopover else {
                    return
                }
                panel?.orderOut(nil)
            }
        })
    }

    private func ensurePanel(initialView: WordLearningPopoverContainerView) -> NonActivatingPillPanel {
        if let panel {
            return panel
        }
        let panel = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 320, height: 80)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.calloutWindowLevel
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.tabbingMode = .disallowed
        panel.sharingType = .none

        let host = FirstMouseHostingView(rootView: initialView)
        host.sizingOptions = []
        panel.contentView = host

        self.hostingView = host
        self.panel = panel
        return panel
    }

    private static func framesDiffer(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) > 0.5
            || abs(lhs.minY - rhs.minY) > 0.5
            || abs(lhs.width - rhs.width) > 0.5
            || abs(lhs.height - rhs.height) > 0.5
    }
}
