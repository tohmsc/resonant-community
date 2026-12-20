import AppKit
import Observation
import os
import SwiftUI

/// Pure geometry and tail-truncation policy for the caret-anchored live stream
/// overlay (`LiveCursorStreamController`). Kept `nonisolated` so all coordinate
/// and edge-clamping logic is directly unit-testable without live AX windows.
enum LiveCursorStreamLayout {
    static let minPanelWidth: CGFloat = 128
    static let maxPanelWidth: CGFloat = 380
    static let minPanelHeight: CGFloat = 36
    static let maxPanelHeight: CGFloat = 96
    static let caretGap: CGFloat = 8
    static let screenInset: CGFloat = 8
    static let shadowPadding: CGFloat = 8

    nonisolated static func clampedPanelSize(for fittingSize: CGSize) -> CGSize {
        let width = min(max(ceil(fittingSize.width), minPanelWidth), maxPanelWidth)
        let height = min(max(ceil(fittingSize.height), minPanelHeight), maxPanelHeight)
        return CGSize(width: width, height: height)
    }

    nonisolated static func displayTail(for text: String, maxCharacters: Int = 180) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        guard maxCharacters > 4, collapsed.count > maxCharacters else {
            return collapsed
        }

        let suffixLength = maxCharacters - 1
        let tailStart = collapsed.index(collapsed.endIndex, offsetBy: -suffixLength)
        var slice = collapsed[tailStart...]

        if let firstSpace = slice.firstIndex(of: " ") {
            let trimmed = slice[slice.index(after: firstSpace)...]
            if trimmed.count >= (suffixLength * 3) / 5 {
                slice = trimmed
            }
        }
        return "…" + slice
    }

    nonisolated static func origin(
        caretAppKitRect: CGRect?,
        elementAppKitRect: CGRect?,
        pointer: CGPoint,
        panelSize: CGSize,
        screens: [MicroScreenSnapshot],
        fallbackScreen: MicroScreenSnapshot?
    ) -> CaretAnchorResult? {
        let screenFrames = screens.map(\.frame)

        if let caretAppKitRect,
           MicroIndicatorAnchorResolver.isPlausibleCaretRect(caretAppKitRect, screenFrames: screenFrames) {
            let anchorPoint = CGPoint(x: caretAppKitRect.midX, y: caretAppKitRect.midY)
            let targetScreen = MicroIndicatorAnchorResolver.screen(
                forAnchorPoint: anchorPoint,
                fallbackRect: caretAppKitRect,
                screens: screens
            ) ?? fallbackScreen
            if let visibleFrame = targetScreen?.visibleFrame {
                let bounds = visibleFrame.insetBy(dx: screenInset, dy: screenInset)
                let x = caretAppKitRect.minX - shadowPadding
                var y = caretAppKitRect.minY - panelSize.height - caretGap + shadowPadding
                if y < bounds.minY {
                    y = caretAppKitRect.maxY + caretGap - shadowPadding
                }
                return CaretAnchorResult(
                    origin: MicroIndicatorAnchorResolver.clampedOrigin(
                        CGPoint(x: round(x), y: round(y)),
                        panelSize: panelSize,
                        within: bounds
                    ),
                    tier: .caretRange
                )
            }
        }

        if let elementAppKitRect,
           elementAppKitRect.width >= 20,
           elementAppKitRect.height >= 12,
           elementAppKitRect.origin.x.isFinite,
           elementAppKitRect.origin.y.isFinite,
           screenFrames.contains(where: { $0.intersects(elementAppKitRect) }) {
            let cornerPoint = CGPoint(x: elementAppKitRect.minX + 16, y: elementAppKitRect.minY + 12)
            let targetScreen = MicroIndicatorAnchorResolver.screen(
                forAnchorPoint: cornerPoint,
                fallbackRect: elementAppKitRect,
                screens: screens
            ) ?? fallbackScreen
            if let visibleFrame = targetScreen?.visibleFrame {
                let bounds = visibleFrame.insetBy(dx: screenInset, dy: screenInset)
                let x = elementAppKitRect.minX - shadowPadding
                var y = elementAppKitRect.minY - panelSize.height - caretGap + shadowPadding
                if y < bounds.minY {
                    y = elementAppKitRect.minY + 6 - shadowPadding
                }
                return CaretAnchorResult(
                    origin: MicroIndicatorAnchorResolver.clampedOrigin(
                        CGPoint(x: round(x), y: round(y)),
                        panelSize: panelSize,
                        within: bounds
                    ),
                    tier: .focusedElement
                )
            }
        }

        let pointerScreen = screens.first(where: { $0.frame.contains(pointer) })
            ?? fallbackScreen
            ?? screens.first
        guard let visibleFrame = pointerScreen?.visibleFrame else { return nil }
        let bounds = visibleFrame.insetBy(dx: screenInset, dy: screenInset)
        let x = pointer.x + 14 - shadowPadding
        var y = pointer.y - 18 - panelSize.height + shadowPadding
        if y < bounds.minY {
            y = pointer.y + 18 - shadowPadding
        }
        return CaretAnchorResult(
            origin: MicroIndicatorAnchorResolver.clampedOrigin(
                CGPoint(x: round(x), y: round(y)),
                panelSize: panelSize,
                within: bounds
            ),
            tier: .pointer
        )
    }
}

@MainActor
@Observable
final class LiveCursorStreamModel {
    enum Phase: Equatable {
        case hidden
        case streaming
        case refining
    }

    var phase: Phase = .hidden
    var text: String = ""
}

@MainActor
protocol LiveFieldOverlayPresenter: AnyObject {
    func begin(pinnedDisplayId: @escaping @MainActor () -> Int?)
    func updateText(_ text: String)
    func markRefining()
    func hide(animated: Bool)
    func teardown()
}

/// Non-activating, click-through floating pill anchored near the active caret
/// for apps that bypass Accessibility value writes (browsers, Electron, terminals).
/// Stays hidden until the first partial arrives, switches to a compact refining
/// state during cleanup, and hides cleanly as the final text lands.
@MainActor
final class LiveCursorStreamController: LiveFieldOverlayPresenter {
    private static let log = Logger.resonant("LiveCursorStream")

    private let model = LiveCursorStreamModel()
    private let anchorTracker = MicroAnchorTracker()
    private let screenSnapshotsCache: NotchScreenCache<Bool, [MicroScreenSnapshot]>

    private var panel: NonActivatingPillPanel?
    private var hostingView: NSHostingView<LiveCursorStreamView>?
    private var pinnedDisplayIdProvider: (() -> Int?)?
    private var lastRead: MicroTrackedAnchorRead?
    private var hideTask: Task<Void, Never>?
    private var isActiveSession = false
    private var isObservingScreenCache = false
    private var loggedPresentationForSession = false

    init() {
        self.screenSnapshotsCache = NotchScreenCache(
            invalidatingOn: NotchWindowManager.targetScreenInvalidationTriggers
        ) { _ in
            MicroIndicatorAnchorResolver.captureScreenSnapshots()
        }
    }

    func begin(pinnedDisplayId: @escaping @MainActor () -> Int?) {
        hideTask?.cancel()
        hideTask = nil
        pinnedDisplayIdProvider = pinnedDisplayId
        isActiveSession = true
        loggedPresentationForSession = false
        lastRead = nil
        model.phase = .hidden
        model.text = ""
        if !isObservingScreenCache {
            screenSnapshotsCache.startObserving()
            isObservingScreenCache = true
        }
        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
    }

    func updateText(_ text: String) {
        guard isActiveSession else { return }
        let tail = LiveCursorStreamLayout.displayTail(for: text)
        guard !tail.isEmpty else { return }

        hideTask?.cancel()
        hideTask = nil
        model.phase = .streaming
        model.text = tail

        presentAndReflowPanel()
    }

    func markRefining() {
        guard isActiveSession, !model.text.isEmpty else {
            hide(animated: false)
            return
        }
        model.phase = .refining
        presentAndReflowPanel()
    }

    func hide(animated: Bool = true) {
        isActiveSession = false
        loggedPresentationForSession = false
        hideTask?.cancel()
        hideTask = nil
        anchorTracker.stop()
        lastRead = nil
        if isObservingScreenCache {
            screenSnapshotsCache.stopObserving()
            isObservingScreenCache = false
        }

        guard let panel else {
            model.phase = .hidden
            model.text = ""
            return
        }
        guard panel.isVisible else {
            model.phase = .hidden
            model.text = ""
            return
        }

        if animated {
            let activePanel = panel
            hideTask = Task { @MainActor [weak self] in
                await withCheckedContinuation { continuation in
                    NSAnimationContext.runAnimationGroup({ context in
                        context.duration = 0.14
                        activePanel.animator().alphaValue = 0
                    }, completionHandler: {
                        continuation.resume()
                    })
                }
                guard let self, !Task.isCancelled, !self.isActiveSession else { return }
                activePanel.orderOut(nil)
                activePanel.alphaValue = 1
                self.model.phase = .hidden
                self.model.text = ""
                self.hideTask = nil
            }
        } else {
            panel.orderOut(nil)
            panel.alphaValue = 1
            model.phase = .hidden
            model.text = ""
        }
    }

    func teardown() {
        hide(animated: false)
        panel?.close()
        panel = nil
        hostingView = nil
        pinnedDisplayIdProvider = nil
    }

    // MARK: - Panel lifecycle & tracking

    private func ensurePanel() -> (panel: NonActivatingPillPanel, host: NSHostingView<LiveCursorStreamView>) {
        if let panel, let hostingView {
            return (panel, hostingView)
        }
        let host = NSHostingView(rootView: LiveCursorStreamView(model: model))
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        let initialSize = CGSize(
            width: LiveCursorStreamLayout.maxPanelWidth,
            height: LiveCursorStreamLayout.minPanelHeight
        )
        host.frame = NSRect(origin: .zero, size: initialSize)

        let created = NonActivatingPillPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        IndicatorOverlayWindowSupport.configureFloatingPanel(
            created,
            level: MicroDictationIndicatorController.panelLevel(for: .caretDot),
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )
        created.backgroundColor = .clear
        created.isOpaque = false
        created.hasShadow = false
        created.ignoresMouseEvents = true
        created.tabbingMode = .disallowed
        created.sharingType = .none
        created.contentView = host

        self.panel = created
        self.hostingView = host
        return (created, host)
    }

    private func presentAndReflowPanel() {
        let (panel, host) = ensurePanel()
        let prevHeight = panel.frame.height
        let measured = measuredPanelSize(for: host)
        let sizeChanged = abs(panel.frame.width - measured.width) > 0.5
            || abs(prevHeight - measured.height) > 0.5
        let heightChanged = abs(prevHeight - measured.height) > 0.5
        if sizeChanged {
            panel.setContentSize(measured)
        }
        host.frame = NSRect(origin: .zero, size: measured)
        host.layoutSubtreeIfNeeded()

        if let origin = resolvedOrigin(panelSize: measured) {
            setPanelOrigin(origin, panel: panel)
        }

        if !panel.isVisible || !panel.isOnActiveSpace {
            panel.alphaValue = 1
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: MicroDictationIndicatorController.panelLevel(for: .caretDot),
                collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
            )
        } else if panel.alphaValue < 0.99 {
            panel.alphaValue = 1
        }

        if !loggedPresentationForSession {
            loggedPresentationForSession = true
            Self.log.info("Presenting overlay width=\(Int(measured.width), privacy: .public) height=\(Int(measured.height), privacy: .public) textLen=\(self.model.text.count, privacy: .public)")
        }

        if !anchorTracker.isRunning {
            anchorTracker.start(
                kind: .caret,
                window: panel,
                primaryMaxY: { [weak self] in
                    MicroIndicatorAnchorResolver.primaryScreenMaxY(
                        from: self?.screenSnapshotsCache.value(for: true) ?? []
                    )
                },
                onRead: { [weak self] read in
                    self?.applyTrackedRead(read)
                }
            )
        } else if heightChanged {
            anchorTracker.invalidate()
        }
    }

    private func measuredPanelSize(for host: NSHostingView<LiveCursorStreamView>) -> CGSize {
        let probeSize = CGSize(width: LiveCursorStreamLayout.maxPanelWidth, height: 400)
        host.frame = NSRect(origin: .zero, size: probeSize)
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let measured = LiveCursorStreamLayout.clampedPanelSize(for: host.fittingSize)
        host.frame = NSRect(origin: .zero, size: measured)
        return measured
    }

    private func applyTrackedRead(_ read: MicroTrackedAnchorRead) {
        guard isActiveSession, let panel else { return }
        lastRead = read
        guard panel.isVisible, let origin = resolvedOrigin(panelSize: panel.frame.size) else { return }
        setPanelOrigin(origin, panel: panel)
    }

    private func resolvedOrigin(panelSize: CGSize) -> CGPoint? {
        let screens = screenSnapshotsCache.value(for: true)
        let mouseLocation = NSEvent.mouseLocation
        let fallbackScreen = MicroIndicatorAnchorResolver.resolveTargetScreen(
            pinnedDisplayId: pinnedDisplayIdProvider?() ?? nil,
            screens: screens,
            mouseLocation: mouseLocation
        )
        return LiveCursorStreamLayout.origin(
            caretAppKitRect: lastRead?.caretRect,
            elementAppKitRect: lastRead?.elementRect,
            pointer: mouseLocation,
            panelSize: panelSize,
            screens: screens,
            fallbackScreen: fallbackScreen
        )?.origin
    }

    private func setPanelOrigin(_ origin: CGPoint, panel: NonActivatingPillPanel) {
        guard abs(panel.frame.origin.x - origin.x) > 0.5 || abs(panel.frame.origin.y - origin.y) > 0.5 else {
            return
        }
        panel.setFrameOrigin(origin)
    }
}

private extension View {
    @ViewBuilder
    func liveCursorStreamGlassSurface(isDark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        if #available(macOS 26.0, *) {
            self
                .clipShape(shape)
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: .black.opacity(isDark ? 0.28 : 0.12), radius: 12, y: 4)
        } else {
            self
                .background(shape.fill(.regularMaterial))
                .clipShape(shape)
                .overlay(
                    shape.strokeBorder(
                        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: .black.opacity(isDark ? 0.28 : 0.12), radius: 12, y: 4)
        }
    }
}

private struct LiveCursorStreamView: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: LiveCursorStreamModel

    var body: some View {
        let isDark = colorScheme == .dark
        let dotColor: Color = model.phase == .refining
            ? Color.secondary
            : Color(red: 0.20, green: 0.83, blue: 0.60)

        HStack(alignment: .top, spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
                .padding(.top, 5)

            VStack(alignment: .leading, spacing: 2) {
                if !model.text.isEmpty {
                    Text(model.text)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(isDark ? Color.white.opacity(0.94) : Color.black.opacity(0.90))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.phase == .refining {
                    Text("Refining…")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isDark ? Color.white.opacity(0.55) : Color.black.opacity(0.50))
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: LiveCursorStreamLayout.maxPanelWidth - (LiveCursorStreamLayout.shadowPadding * 2), alignment: .leading)
        .liveCursorStreamGlassSurface(isDark: isDark)
        .padding(LiveCursorStreamLayout.shadowPadding)
    }
}
