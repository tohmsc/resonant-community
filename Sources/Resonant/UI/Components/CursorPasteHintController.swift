import AppKit
import SwiftUI

/// Floats a tiny pill next to the mouse cursor so delivery feedback lands
/// where the user is looking instead of up in the notch.
///
/// - `show()`: a "⌘V" hint after dictated text falls back to the clipboard.
///   It follows the cursor and dismisses when the user pastes (Cmd+V), copies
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
    private var dismissTask: Task<Void, Never>?
    private var staleClipboardTimer: Timer?
    private var expectedPasteboardChangeCount: Int = -1
    private var hintSize: CGSize = .zero
    /// Bumped per presentation. Dismissals queued by an earlier pill's
    /// monitors carry the old value, so they can't tear down its replacement.
    private var presentation = 0

    // MARK: - Show / hide

    func show(timeout: Duration = .seconds(6)) {
        present(CursorPasteHintView(countdown: nil), timeout: timeout)
        expectedPasteboardChangeCount = NSPasteboard.general.changeCount
        installKeyMonitors(for: presentation, onPaste: nil)
        startStaleClipboardTimer(for: presentation)
    }

    /// Shows the ⌘V hint for exactly as long as the dictated text holds the
    /// clipboard. `onPaste` fires when the user pastes it.
    func showClipboardHold(remaining: Duration, onPaste: @escaping @MainActor () -> Void) {
        let seconds = Double(remaining.components.seconds)
            + Double(remaining.components.attoseconds) / 1e18
        let countdown = CursorPasteHintView.Countdown(
            deadline: Date().addingTimeInterval(seconds),
            total: seconds
        )
        present(CursorPasteHintView(countdown: countdown), timeout: remaining)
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

    private func present(_ view: some View, timeout: Duration) {
        hide(animated: false)
        presentation += 1
        let current = presentation

        let panel = makePanel(view)
        self.panel = panel
        positionPanel(at: NSEvent.mouseLocation)
        panel.alphaValue = 0
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }

        installMouseMonitors()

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
        for monitor in mouseMonitors + keyMonitors {
            NSEvent.removeMonitor(monitor)
        }
        mouseMonitors = []
        keyMonitors = []

        guard let panel else { return }
        self.panel = nil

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
        let host = NSHostingView(rootView: view)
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
        panel.level              = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        panel.backgroundColor    = .clear
        panel.isOpaque           = false
        panel.hasShadow          = false
        panel.ignoresMouseEvents = true
        panel.tabbingMode        = .disallowed
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        panel.sharingType        = .none
        panel.contentView        = host
        return panel
    }

    private func positionPanel(at mouseLocation: CGPoint) {
        guard let panel else { return }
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
            Task { @MainActor [weak self] in
                self?.positionPanel(at: NSEvent.mouseLocation)
            }
        }) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            Task { @MainActor [weak self] in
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
            Task { @MainActor in pasted() }
        }) {
            keyMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            if isPaste(event) {
                Task { @MainActor in pasted() }
            }
            return event
        }) {
            keyMonitors.append(local)
        }
    }

    /// If the user copies something else, the clipboard no longer holds the
    /// dictated text and the hint would be misleading.
    private func startStaleClipboardTimer(for current: Int) {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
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

/// The pill itself: clipboard glyph + "⌘V", sized to stay unobtrusive. With a
/// countdown, a ring around the glyph drains until the clipboard reverts.
private struct CursorPasteHintView: View {
    struct Countdown {
        let deadline: Date
        let total: TimeInterval
    }

    let countdown: Countdown?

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
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassPill(elevation: .raised)
        .padding(6)  // headroom so the pill's shadow isn't clipped by the panel
    }
}

private struct CountdownGlyph: View {
    let countdown: CursorPasteHintView.Countdown

    var body: some View {
        TimelineView(.animation) { context in
            let remaining = countdown.deadline.timeIntervalSince(context.date)
            let fraction = countdown.total > 0 ? min(max(remaining / countdown.total, 0), 1) : 0
            ZStack {
                Circle()
                    .stroke(.primary.opacity(0.15), lineWidth: 1.5)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(.primary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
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

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "checkmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.green)
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassPill(elevation: .raised)
        .padding(6)  // headroom so the pill's shadow isn't clipped by the panel
    }
}
