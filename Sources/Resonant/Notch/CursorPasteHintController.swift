import AppKit
import SwiftUI

/// Room the cursor pills need around their capsule, and the shadow that has
/// to fit in it. Anything past the panel's edge is cut off square.
enum CursorPasteHintSurfaceMetrics {
    /// Liquid Glass draws its own edge and shadow: a little air is enough.
    static let systemGlassOuterPadding: CGFloat = 3

    /// The shadow we cast ourselves on macOS 14 and 15. Tight enough for this
    /// padding and for `MemoryWhisperCaretGeometry.bleed`.
    static let legacyShadowRadius: CGFloat = 3
    static let legacyShadowOffsetY: CGFloat = 1
    /// How far that shadow reaches: its offset, its blur, and a point to spare.
    static let legacyShadowBleed: CGFloat = legacyShadowOffsetY + 2 * legacyShadowRadius + 1

    static var usesSystemGlass: Bool { GlassPillSurface.usesSystemGlass }
    static var currentOuterPadding: CGFloat { outerPadding(usesSystemGlass: usesSystemGlass) }

    static func outerPadding(usesSystemGlass: Bool) -> CGFloat {
        usesSystemGlass ? systemGlassOuterPadding : legacyShadowBleed
    }

    static func legacyShadowOpacity(surfaceStyle: GlassPillSurfaceStyle) -> Double {
        surfaceStyle == .clear ? 0.12 : 0.22
    }
}

/// Floats a tiny pill next to the mouse cursor so delivery feedback lands
/// where the user is looking instead of up in the notch.
///
/// - `show()`: a "⌘V" hint after dictated text falls back to the clipboard.
///   It comes out of the user's dictation indicator (pill, orb, notch) when
///   one is known, else follows the cursor, and dismisses when the user pastes (Cmd+V), copies
///   something else (the hint would be stale), or the timeout elapses.
/// - `showClipboardHold(remaining:onPaste:)`: the same hint with a ring that
///   drains while a recovery copy temporarily holds the clipboard, after
///   which the user's previous clipboard comes back.
/// - `showConfirmation(_:)`: a brief "✓ Pasted" flash after a successful
///   paste or send. It follows the cursor and fades on its own.
@MainActor
final class CursorPasteHintController {

    /// Gap between the pointer hotspot and the pill, mirroring the offset of
    /// a drag badge so the hint reads as attached to the cursor.
    static let cursorOffset = CGPoint(x: 18, y: -22)

    private var panel: NSPanel?
    private var mouseMonitors: [Any] = []
    private var keyMonitors: [Any] = []
    private var postDispatchActivityMonitors: [Any] = []
    private var sawUserActivitySinceDispatch = false
    private var dismissTask: Task<Void, Never>?
    private var staleClipboardTimer: Timer?
    private var expectedPasteboardChangeCount: Int = -1
    private var hintSize: CGSize = .zero
    private var interactiveDismissHandler: (@MainActor () -> Void)?
    /// Bumped per presentation. Dismissals queued by an earlier pill's
    /// monitors carry the old value, so they can't tear down its replacement.
    private var presentation = 0
    /// Where the user's dictation indicator is (pill, orb, notch). Used when
    /// a hint explicitly requests anchoring to the indicator instead of the
    /// mouse cursor.
    var indicatorAnchorProvider: (@MainActor () -> (rect: CGRect, edge: FloatingTooltipEdge)?)?
    /// Matches the Glass pill's dark or clear glass surface recipe.
    var surfaceStyleProvider: (@MainActor () -> GlassPillSurfaceStyle)?
    /// The current hint sits on the indicator and does not follow the pointer.
    private var anchoredToIndicator: (rect: CGRect, edge: FloatingTooltipEdge)?

    // MARK: - Show / hide

    func show(
        timeout: Duration = .seconds(6),
        followCursor: Bool = true,
        onPaste: (@MainActor () -> Void)? = nil
    ) {
        present(
            CursorPasteHintView(countdown: nil),
            timeout: timeout,
            anchorsToIndicator: !followCursor
        )
        expectedPasteboardChangeCount = NSPasteboard.general.changeCount
        installKeyMonitors(for: presentation, onPaste: onPaste)
        startStaleClipboardTimer(for: presentation)
    }

    /// Shows the ⌘V hint for exactly as long as the dictated text holds the
    /// clipboard. `onPaste` fires when the user pastes it.
    func showClipboardHold(
        remaining: Duration,
        followCursor: Bool = true,
        onPaste: @escaping @MainActor () -> Void
    ) {
        let seconds = Double(remaining.components.seconds)
            + Double(remaining.components.attoseconds) / 1e18
        let countdown = CursorPasteHintView.Countdown(
            deadline: Date().addingTimeInterval(seconds),
            total: seconds
        )
        present(
            CursorPasteHintView(countdown: countdown),
            timeout: remaining,
            anchorsToIndicator: !followCursor
        )
        expectedPasteboardChangeCount = NSPasteboard.general.changeCount
        installKeyMonitors(for: presentation, onPaste: onPaste)
        startStaleClipboardTimer(for: presentation)
    }

    /// Confirms a delivery that already happened, so it replaces any ⌘V hint
    /// still on screen and needs no paste or clipboard monitoring.
    func showConfirmation(_ text: String, timeout: Duration = .seconds(1.2)) {
        present(CursorConfirmationView(text: text), timeout: timeout)
        VoiceOverAnnouncer.shared.announce(text)
    }

    /// Interactive non-activating cursor pill shown after a selection transform
    /// so the user can revert to the exact original highlighted text in one click.
    func showTransformUndo(
        timeout: Duration = .seconds(5),
        actionTitle: String = "Undo",
        actionSystemImage: String = "arrow.uturn.backward",
        onUndo: @escaping @MainActor () -> Void,
        onInvalidate: (@MainActor () -> Void)? = nil
    ) {
        let view = CursorTransformUndoView(
            actionTitle: actionTitle,
            actionSystemImage: actionSystemImage,
            onUndo: { [weak self] in
                self?.interactiveDismissHandler = nil
                self?.hide(animated: true)
                onUndo()
            }
        )
        presentInteractive(
            view,
            timeout: timeout,
            dismissOnUserActivity: true,
            onDismiss: onInvalidate
        )
        VoiceOverAnnouncer.shared.announce("Selection edited")
    }

    /// Interactive non-activating cursor pill shown when the model could not tell
    /// whether speech over a selection was an edit command or new dictation.
    func showSelectionDisambiguation(
        timeout: Duration = .seconds(8),
        onEdit: @escaping @MainActor () -> Void,
        onPaste: @escaping @MainActor () -> Void
    ) {
        let view = CursorSelectionDisambiguationView(
            onEdit: { [weak self] in
                self?.interactiveDismissHandler = nil
                self?.hide(animated: true)
                onEdit()
            },
            onPaste: { [weak self] in
                self?.interactiveDismissHandler = nil
                self?.hide(animated: true)
                onPaste()
            }
        )
        presentInteractive(view, timeout: timeout)
        VoiceOverAnnouncer.shared.announce("Not sure that was an edit. Selection kept.")
    }

    /// Starts watching keyboard and pointer activity from the moment a
    /// selection edit dispatches so any user edit occurring during post-delivery
    /// work disarms the synthetic Undo pill before it is even presented.
    func beginSelectionEditActivityWatch() {
        cancelSelectionEditActivityWatch()
        let dispatchUptime = ProcessInfo.processInfo.systemUptime
        let shouldIgnoreSyntheticCmdV: (NSEvent) -> Bool = { event in
            event.type == .keyDown
                && event.keyCode == 9
                && event.modifierFlags.contains(.command)
                && (ProcessInfo.processInfo.systemUptime - dispatchUptime) < 0.15
        }
        let markActivity: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.sawUserActivitySinceDispatch = true
            self.removePostDispatchActivityMonitors()
        }
        let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { event in
            guard !shouldIgnoreSyntheticCmdV(event) else { return }
            MainActor.assumeIsolated { markActivity() }
        }) {
            postDispatchActivityMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in
            if !shouldIgnoreSyntheticCmdV(event) {
                MainActor.assumeIsolated { markActivity() }
            }
            return event
        }) {
            postDispatchActivityMonitors.append(local)
        }
    }

    func consumeSawUserActivitySinceDispatch() -> Bool {
        let saw = sawUserActivitySinceDispatch
        cancelSelectionEditActivityWatch()
        return saw
    }

    func cancelSelectionEditActivityWatch() {
        removePostDispatchActivityMonitors()
        sawUserActivitySinceDispatch = false
    }

    private func removePostDispatchActivityMonitors() {
        for monitor in postDispatchActivityMonitors {
            NSEvent.removeMonitor(monitor)
        }
        postDispatchActivityMonitors = []
    }

    private func present(_ view: some View, timeout: Duration, anchorsToIndicator: Bool = false) {
        hide(animated: false)
        presentation += 1
        let current = presentation

        let panel = makePanel(view)
        self.panel = panel
        anchoredToIndicator = anchorsToIndicator ? indicatorAnchorProvider?() : nil
        positionPanel(at: NSEvent.mouseLocation)
        panel.alphaValue = 0
        IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3),
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }

        if anchoredToIndicator == nil {
            installMouseMonitors()
        } else {
            // The indicator may still be opening its own error card; settle
            // beyond it once it is up.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, self.presentation == current, self.anchoredToIndicator != nil else { return }
                if let anchor = self.indicatorAnchorProvider?() {
                    self.anchoredToIndicator = anchor
                    self.positionPanel(at: NSEvent.mouseLocation)
                }
            }
        }

        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.hide(animated: true, ifStill: current)
        }
    }

    private func presentInteractive(
        _ view: some View,
        timeout: Duration,
        dismissOnUserActivity: Bool = false,
        onDismiss: (@MainActor () -> Void)? = nil
    ) {
        hide(animated: false)
        presentation += 1
        let current = presentation
        interactiveDismissHandler = onDismiss
        anchoredToIndicator = nil

        let panel = makeInteractivePanel(view)
        self.panel = panel
        positionPanel(at: NSEvent.mouseLocation)
        panel.alphaValue = 0
        IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3),
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }

        if dismissOnUserActivity {
            installUserActivityDismissMonitors(for: current)
        } else {
            installEscapeMonitor(for: current)
        }

        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.hide(animated: true, ifStill: current)
        }
    }

    private func hide(animated: Bool, ifStill expected: Int) {
        guard presentation == expected else { return }
        hide(animated: animated)
    }

    func hide(animated: Bool) {
        dismissTask?.cancel()
        dismissTask = nil
        staleClipboardTimer?.invalidate()
        staleClipboardTimer = nil
        let dismissHandler = interactiveDismissHandler
        interactiveDismissHandler = nil
        for monitor in mouseMonitors + keyMonitors {
            NSEvent.removeMonitor(monitor)
        }
        mouseMonitors = []
        keyMonitors = []
        dismissHandler?()

        guard let panel else { return }
        self.panel = nil
        panel.ignoresMouseEvents = true

        if animated {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.15
                panel.animator().alphaValue = 0
            }, completionHandler: {
                panel.orderOut(nil)
            })
        } else {
            panel.orderOut(nil)
        }
    }

    // MARK: - Panel

    private func makePanel(_ view: some View) -> NSPanel {
        let surfaceStyle = surfaceStyleProvider?() ?? .dark
        let host = NSHostingView(rootView: CursorPillEnvironmentHost(surfaceStyle: surfaceStyle) { view })
        // Measure before opting out of SwiftUI-driven sizing: with no sizing
        // options the hosting view reports a zero fitting size.
        let size = host.fittingSize
        host.sizingOptions = []
        hintSize = size
        host.frame = NSRect(origin: .zero, size: size)

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3),
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )
        panel.backgroundColor    = .clear
        panel.isOpaque           = false
        panel.hasShadow          = false
        panel.animationBehavior  = .none
        panel.ignoresMouseEvents = true
        panel.tabbingMode        = .disallowed
        panel.sharingType        = .none
        panel.contentView        = host
        return panel
    }

    private func makeInteractivePanel(_ view: some View) -> NonActivatingPillPanel {
        let surfaceStyle = surfaceStyleProvider?() ?? .dark
        let host = FirstMouseHostingView(rootView: CursorPillEnvironmentHost(surfaceStyle: surfaceStyle) { view })
        let size = host.fittingSize
        host.sizingOptions = []
        hintSize = size
        host.frame = NSRect(origin: .zero, size: size)

        let panel = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3),
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )
        panel.backgroundColor    = .clear
        panel.isOpaque           = false
        panel.hasShadow          = false
        panel.animationBehavior  = .none
        panel.ignoresMouseEvents = false
        panel.tabbingMode        = .disallowed
        panel.sharingType        = .none
        panel.contentView        = host
        return panel
    }

    private func positionPanel(at mouseLocation: CGPoint) {
        guard let panel else { return }
        if let anchor = anchoredToIndicator {
            let center = CGPoint(x: anchor.rect.midX, y: anchor.rect.midY)
            let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
            let clampRect = (screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)).insetBy(dx: 8, dy: 8)
            panel.setFrameOrigin(Self.anchoredPanelOrigin(
                panelSize: hintSize,
                anchorRect: anchor.rect,
                edge: anchor.edge,
                clampRect: clampRect,
                outerPadding: CursorPasteHintSurfaceMetrics.currentOuterPadding
            ))
            return
        }
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        guard let screen else { return }

        let origin = Self.hintOrigin(
            mouseLocation: mouseLocation,
            hintSize: hintSize,
            screenFrame: screen.visibleFrame
        )
        panel.setFrameOrigin(origin)
    }

    /// Places the visible capsule, not the panel's invisible padding, next to
    /// the indicator: the gap and the clamping are measured from the glass, so
    /// they look the same whatever `outerPadding` the surface needs.
    nonisolated static func anchoredPanelOrigin(
        panelSize: CGSize,
        anchorRect: CGRect,
        edge: FloatingTooltipEdge,
        clampRect: CGRect,
        outerPadding: CGFloat
    ) -> CGPoint {
        let capsuleOrigin = FloatingTooltipPlacement.cardOrigin(
            cardSize: CGSize(
                width: max(0, panelSize.width - 2 * outerPadding),
                height: max(0, panelSize.height - 2 * outerPadding)
            ),
            anchor: anchorRect,
            edge: edge,
            clampRect: clampRect
        )
        return CGPoint(x: capsuleOrigin.x - outerPadding, y: capsuleOrigin.y - outerPadding)
    }

    /// Places the hint below-right of the pointer, flipping to the opposite
    /// side when it would run off the screen edge.
    static func hintOrigin(
        mouseLocation: CGPoint,
        hintSize: CGSize,
        screenFrame: CGRect
    ) -> CGPoint {
        var x = mouseLocation.x + cursorOffset.x
        var y = mouseLocation.y + cursorOffset.y - hintSize.height

        if x + hintSize.width > screenFrame.maxX {
            x = mouseLocation.x - cursorOffset.x - hintSize.width
        }
        if y < screenFrame.minY {
            y = mouseLocation.y - cursorOffset.y
        }

        x = min(max(x, screenFrame.minX), max(screenFrame.minX, screenFrame.maxX - hintSize.width))
        y = min(max(y, screenFrame.minY), max(screenFrame.minY, screenFrame.maxY - hintSize.height))
        return CGPoint(x: x, y: y)
    }

    // MARK: - Dismissal triggers

    private func installMouseMonitors() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] _ in
            MainActor.assumeIsolated {
                self?.positionPanel(at: NSEvent.mouseLocation)
            }
        }) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            MainActor.assumeIsolated {
                self?.positionPanel(at: NSEvent.mouseLocation)
            }
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    /// Dismisses the hint the moment the user pastes. Global keyDown monitors
    /// only deliver events when the app is trusted for Accessibility; when
    /// they stay silent (e.g. the fallback was caused by a missing permission)
    /// the timeout still tears the hint down.
    private func installKeyMonitors(for current: Int, onPaste: (@MainActor () -> Void)?) {
        let isPaste: (NSEvent) -> Bool = { event in
            event.modifierFlags.contains(.command)
                && event.charactersIgnoringModifiers?.lowercased() == "v"
        }
        let pasted: @MainActor () -> Void = { [weak self] in
            guard let self, self.presentation == current else { return }
            self.hide(animated: true)
            onPaste?()
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            guard isPaste(event) else { return }
            MainActor.assumeIsolated { pasted() }
        }) {
            keyMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            if isPaste(event) {
                MainActor.assumeIsolated { pasted() }
            }
            return event
        }) {
            keyMonitors.append(local)
        }
    }

    private func installEscapeMonitor(for current: Int) {
        let isEscape: (NSEvent) -> Bool = { event in
            event.keyCode == 53
        }
        let dismiss: @MainActor () -> Void = { [weak self] in
            guard let self, self.presentation == current else { return }
            self.hide(animated: true, ifStill: current)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { event in
            guard isEscape(event) else { return }
            MainActor.assumeIsolated { dismiss() }
        }) {
            keyMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            if isEscape(event) {
                MainActor.assumeIsolated { dismiss() }
            }
            return event
        }) {
            keyMonitors.append(local)
        }
    }

    private func installUserActivityDismissMonitors(for current: Int) {
        let dismiss: @MainActor () -> Void = { [weak self] in
            guard let self, self.presentation == current else { return }
            self.hide(animated: true, ifStill: current)
        }
        if let globalKey = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { _ in
            MainActor.assumeIsolated { dismiss() }
        }) {
            keyMonitors.append(globalKey)
        }
        if let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            MainActor.assumeIsolated { dismiss() }
            return event
        }) {
            keyMonitors.append(localKey)
        }

        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        let handleMouseDown: @MainActor () -> Void = { [weak self] in
            guard let self, self.presentation == current else { return }
            if let panelFrame = self.panel?.frame,
               NSMouseInRect(NSEvent.mouseLocation, panelFrame, false) {
                return
            }
            self.hide(animated: true, ifStill: current)
        }
        if let globalMouse = NSEvent.addGlobalMonitorForEvents(matching: mouseMask, handler: { _ in
            MainActor.assumeIsolated { handleMouseDown() }
        }) {
            mouseMonitors.append(globalMouse)
        }
        if let localMouse = NSEvent.addLocalMonitorForEvents(matching: mouseMask, handler: { event in
            MainActor.assumeIsolated { handleMouseDown() }
            return event
        }) {
            mouseMonitors.append(localMouse)
        }
    }

    /// If the user copies something else, the clipboard no longer holds the
    /// dictated text and the hint would be misleading.
    private func startStaleClipboardTimer(for current: Int) {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if NSPasteboard.general.changeCount != self.expectedPasteboardChangeCount {
                    self.hide(animated: true, ifStill: current)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        staleClipboardTimer = timer
    }
}

struct CursorPillEnvironmentHost<Content: View>: View {
    let surfaceStyle: GlassPillSurfaceStyle
    @Environment(\.colorScheme) private var systemColorScheme
    @ViewBuilder var content: () -> Content

    var body: some View {
        let palette = GlassPillPalette.resolve(surfaceStyle: surfaceStyle, colorScheme: systemColorScheme)
        content()
            .environment(\.cursorHintSurfaceStyle, surfaceStyle)
            .environment(\.glassPillPalette, palette)
            .environment(\.colorScheme, surfaceStyle == .clear ? systemColorScheme : .dark)
    }
}

private struct CursorHintSurfaceStyleKey: EnvironmentKey {
    static let defaultValue: GlassPillSurfaceStyle = .dark
}

private extension EnvironmentValues {
    var cursorHintSurfaceStyle: GlassPillSurfaceStyle {
        get { self[CursorHintSurfaceStyleKey.self] }
        set { self[CursorHintSurfaceStyleKey.self] = newValue }
    }
}

/// Raised glass capsule treatment matching the Glass Pill's dark or clear glass surface.
/// Takes no room of its own: the caller's panel leaves space for the shadow
/// (`CursorPasteHintSurfaceMetrics`, `MemoryWhisperCaretGeometry.bleed`).
private struct CursorHintPillChrome: ViewModifier {
    private static let warmInk = Color(red: 0.094, green: 0.086, blue: 0.078)

    @Environment(\.cursorHintSurfaceStyle) private var surfaceStyle
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = Capsule(style: .continuous)
        content
            .background {
                surface(shape: shape)
            }
            .background {
                // Liquid Glass casts its own shadow.
                if !CursorPasteHintSurfaceMetrics.usesSystemGlass {
                    legacyShadow(shape: shape)
                }
            }
    }

    /// The shadow alone, with the capsule cut out of it, so it never darkens
    /// the translucent surface from behind.
    private func legacyShadow(shape: Capsule) -> some View {
        let bleed = CursorPasteHintSurfaceMetrics.legacyShadowBleed
        return shape
            .fill(Color.black)
            .shadow(
                color: .black.opacity(CursorPasteHintSurfaceMetrics.legacyShadowOpacity(surfaceStyle: surfaceStyle)),
                radius: CursorPasteHintSurfaceMetrics.legacyShadowRadius,
                y: CursorPasteHintSurfaceMetrics.legacyShadowOffsetY
            )
            .padding(bleed)
            .mask {
                ZStack {
                    Color.white
                    shape
                        .padding(bleed)
                        .blendMode(.destinationOut)
                }
                .compositingGroup()
            }
            .padding(-bleed)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func surface(shape: Capsule) -> some View {
        if surfaceStyle == .clear {
            let light = colorScheme == .light
            if #available(macOS 26.0, *) {
                let recipe: GlassPillClearGlass = light ? .light : .dark
                ZStack {
                    Color.clear.glassEffect(.clear, in: shape)
                    shape.fill(recipe.veil)
                    clearRim(shape: shape, recipe: recipe)
                }
            } else {
                let recipe: GlassPillClearGlass = light ? .legacyLight : .legacyDark
                ZStack {
                    if light {
                        LightHudMaterialBackground()
                    } else {
                        DarkHudMaterialBackground()
                    }
                    recipe.veil
                }
                .clipShape(shape)
                .overlay { clearRim(shape: shape, recipe: recipe) }
            }
        } else if #available(macOS 26.0, *) {
            ZStack {
                Color.clear.glassEffect(.clear, in: shape)
                shape.fill(Self.warmInk.opacity(0.58))
            }
        } else {
            ZStack {
                DarkHudMaterialBackground()
                Self.warmInk.opacity(0.46)
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(0.15), location: 0),
                        .init(color: .white.opacity(0), location: 0.48),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .clipShape(shape)
            .overlay {
                shape.stroke(
                    LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0.8), location: 0),
                            .init(color: .white.opacity(0.14), location: 0.28),
                            .init(color: .white.opacity(0.03), location: 0.56),
                            .init(color: .white.opacity(0.36), location: 1),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
            }
        }
    }

    private func clearRim(shape: Capsule, recipe: GlassPillClearGlass) -> some View {
        ZStack {
            if let edge = recipe.edge {
                shape.stroke(edge, lineWidth: recipe.rimWidth + 0.5)
            }
            shape.stroke(
                LinearGradient(
                    stops: recipe.rim,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: recipe.rimWidth
            )
        }
    }
}

extension View {
    func cursorHintGlassPill() -> some View {
        modifier(CursorHintPillChrome())
    }
}

private extension View {
    /// The glass capsule as the whole content of one of this file's panels: at
    /// its ideal size, so whole-point panel rounding never truncates a label,
    /// with the room its surface needs around it.
    func cursorHintPanelPill() -> some View {
        fixedSize()
            .cursorHintGlassPill()
            .padding(CursorPasteHintSurfaceMetrics.currentOuterPadding)
    }
}

/// The pill itself: clipboard glyph + "⌘V", sized to stay unobtrusive. With a
/// countdown, a ring around the glyph drains until the clipboard reverts.
private struct CursorPasteHintView: View {
    struct Countdown {
        let deadline: Date
        let total: TimeInterval
    }

    let countdown: Countdown?
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            if let countdown {
                CountdownGlyph(countdown: countdown)
            } else {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 9, weight: .semibold))
            }
            Text("⌘V")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(palette.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .cursorHintPanelPill()
    }
}

private struct CountdownGlyph: View {
    let countdown: CursorPasteHintView.Countdown
    @Environment(\.glassPillPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let interval = SystemLoadMonitor.shared.level.animationInterval(1.0 / 24.0)
        TimelineView(.animation(minimumInterval: interval, paused: reduceMotion)) { context in
            let remaining = countdown.deadline.timeIntervalSince(context.date)
            let fraction = countdown.total > 0 ? min(max(remaining / countdown.total, 0), 1) : 0
            ZStack {
                Circle()
                    .stroke(palette.progressTrack, lineWidth: 1.5)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(palette.progressFill, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 7, weight: .semibold))
            }
            .frame(width: 15, height: 15)
        }
        .accessibilityLabel("Clipboard reverts soon")
    }
}

/// Brief success flash: checkmark + "Pasted"/"Sent", same pill as the hint.
private struct CursorConfirmationView: View {
    let text: String
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.green)
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(palette.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .cursorHintPanelPill()
    }
}

/// Interactive confirmation after a selection edit with one-click Undo.
private struct CursorTransformUndoView: View {
    let actionTitle: String
    let actionSystemImage: String
    let onUndo: () -> Void
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        HStack(spacing: 7) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.green)
                Text("Edited")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
            }

            Rectangle()
                .fill(palette.fixBorder)
                .frame(width: 1, height: 11)

            Button(action: onUndo) {
                HStack(spacing: 3) {
                    Image(systemName: actionSystemImage)
                        .font(.system(size: 9, weight: .semibold))
                    Text(actionTitle)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(palette.fixText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule(style: .continuous).fill(palette.fixFill))
                .overlay(Capsule(style: .continuous).strokeBorder(palette.fixBorder, lineWidth: 0.5))
                .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(palette.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .cursorHintPanelPill()
    }
}

/// Interactive disambiguation pill when speech over a selection could be either
/// an edit command or ordinary dictation.
private struct CursorSelectionDisambiguationView: View {
    let onEdit: () -> Void
    let onPaste: () -> Void
    @Environment(\.glassPillPalette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "text.cursor")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.detail)
                Text("Selection kept")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.detail)
            }

            Button(action: onEdit) {
                Text("Apply as edit")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(palette.fixText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(palette.fixFillHover))
                    .overlay(Capsule(style: .continuous).strokeBorder(palette.fixBorder, lineWidth: 0.5))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)

            Button(action: onPaste) {
                Text("Paste words")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(palette.fixText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(palette.fixFill))
                    .overlay(Capsule(style: .continuous).strokeBorder(palette.fixBorder, lineWidth: 0.5))
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(palette.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .cursorHintPanelPill()
    }
}
