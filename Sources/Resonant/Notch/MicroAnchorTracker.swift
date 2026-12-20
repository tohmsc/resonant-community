import AppKit
import ApplicationServices
import QuartzCore

/// Held by the AX observer callback; weak so a late notification after
/// `stop()` finds nothing.
private final class MicroAnchorObserverContext: @unchecked Sendable {
    weak var tracker: MicroAnchorTracker?
}

/// An AXObserver carried from the registration queue back to main.
private struct MicroAnchorObserverRegistration: @unchecked Sendable {
    let pid: pid_t
    let observer: AXObserver
    let hasCompleteNotifications: Bool
}

/// CADisplayLink retains its target; this proxy keeps the tracker out of
/// that cycle.
@MainActor
private final class MicroAnchorDisplayLinkProxy: NSObject {
    weak var tracker: MicroAnchorTracker?

    @objc func step(_ link: CADisplayLink) {
        tracker?.tick(now: CACurrentMediaTime())
    }
}

/// Keeps the caret dot and window pip locked to their anchor.
///
/// The old loop re-ran a full Accessibility lookup every 250 ms on the main
/// thread, so the dot trailed the caret by up to a quarter second. Now:
/// - a display link ticks on every frame of the panel's display while it is
///   visible, and `MicroAnchorRefreshPolicy` decides which ticks read AX
///   (every frame during activity, a 100 ms heartbeat otherwise);
/// - an AXObserver on the frontmost app (caret moves, focus, window moves)
///   and scroll/drag monitors mark activity, so motion starts a burst at once;
/// - the focused element (or window) is cached, so a frame costs two AX round
///   trips, and every read runs on a serial background queue, one at a time,
///   so a slow app can never stall the main thread;
/// - results are applied with `setFrameOrigin` directly: no interpolation.
@MainActor
final class MicroAnchorTracker {
    enum Kind: Equatable {
        case caret
        case windowCorner
    }

    nonisolated private static let observedNotifications: [String] = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXSelectedTextChangedNotification,
        kAXValueChangedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXMovedNotification,
        kAXResizedNotification,
    ]

    private static let focusNotifications: Set<String> = [
        kAXFocusedUIElementChangedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
    ]

    nonisolated private static let readQueue = DispatchQueue(
        label: "app.resonant.micro-anchor.ax",
        qos: .userInteractive
    )

    private let observerContext = MicroAnchorObserverContext()
    private let displayLinkProxy = MicroAnchorDisplayLinkProxy()

    private var kind: Kind = .caret
    private var displayLink: CADisplayLink?
    private var onRead: ((MicroTrackedAnchorRead) -> Void)?
    private var primaryMaxYProvider: (() -> CGFloat)?

    private var cachedElement: AXUIElement?
    private var lastRead: MicroTrackedAnchorRead?
    private var isReadInFlight = false
    private var lastRefreshAt: TimeInterval?
    private var lastActivityAt: TimeInterval?
    private var lastFullResolveAt: TimeInterval?
    private var focusInvalidated = true
    private var generation = 0

    private var axObserver: AXObserver?
    private var axObserverComplete = false
    private var observedPid: pid_t?
    private var revalidationTask: Task<Void, Never>?
    private var activationObserver: NSObjectProtocol?
    private var activityMonitor: Any?
    private var lastFallbackPointerLocation: NSPoint?

    private(set) var isRunning = false

    init() {
        observerContext.tracker = self
        displayLinkProxy.tracker = self
    }

    /// Starts (or retargets) tracking. `onRead` fires on main with each AX
    /// result, and on every frame while the pointer fallback is in effect.
    func start(
        kind: Kind,
        window: NSWindow,
        primaryMaxY: @escaping () -> CGFloat,
        onRead: @escaping (MicroTrackedAnchorRead) -> Void
    ) {
        if isRunning, self.kind == kind {
            self.onRead = onRead
            self.primaryMaxYProvider = primaryMaxY
            return
        }
        // stop() clears the callbacks, so retarget first and install them after.
        if isRunning { stop() }
        self.onRead = onRead
        self.primaryMaxYProvider = primaryMaxY

        self.kind = kind
        isRunning = true
        generation &+= 1
        resetReadState()

        let link = window.displayLink(target: displayLinkProxy, selector: #selector(MicroAnchorDisplayLinkProxy.step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        displayLink = link

        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.focusInvalidated = true
                    self.noteActivity()
                    if let pid { self.observeApplication(pid: pid) }
                }
            }
        }
        if activityMonitor == nil {
            activityMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.scrollWheel, .leftMouseDragged, .leftMouseUp, .rightMouseUp]
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.noteActivity()
                }
            }
        }
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            observeApplication(pid: pid)
        }
    }

    func stop() {
        guard isRunning || displayLink != nil || axObserver != nil || revalidationTask != nil else { return }
        isRunning = false
        generation &+= 1
        revalidationTask?.cancel()
        revalidationTask = nil
        displayLink?.invalidate()
        displayLink = nil
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        if let activityMonitor {
            NSEvent.removeMonitor(activityMonitor)
            self.activityMonitor = nil
        }
        removeAXObserver()
        resetReadState()
        onRead = nil
        primaryMaxYProvider = nil
    }

    /// Forces the next frame to re-read, e.g. after the panel was resized.
    func invalidate() {
        focusInvalidated = true
        noteActivity()
    }

    // MARK: - Frame loop

    fileprivate func tick(now: TimeInterval) {
        guard isRunning else { return }

        // Pointer fallback: no AX needed, follow the pointer when it actually moves.
        if kind == .caret, let lastRead, lastRead.caretRect == nil, lastRead.elementRect == nil {
            let mouse = NSEvent.mouseLocation
            let moved: Bool = if let prev = lastFallbackPointerLocation {
                hypot(mouse.x - prev.x, mouse.y - prev.y) >= 0.5
            } else {
                true
            }
            if moved {
                lastFallbackPointerLocation = mouse
                onRead?(lastRead)
            }
        }

        let pressedButtons = NSEvent.pressedMouseButtons
        guard !isReadInFlight,
              MicroAnchorRefreshPolicy.shouldRefresh(
                  now: now,
                  lastRefreshAt: lastRefreshAt,
                  lastActivityAt: lastActivityAt,
                  isMouseButtonDown: pressedButtons != 0
              ) else {
            if !isReadInFlight,
               axObserver != nil,
               axObserverComplete,
               cachedElement != nil,
               !focusInvalidated,
               pressedButtons == 0,
               let lastActivityAt,
               now - lastActivityAt > MicroAnchorRefreshPolicy.burstWindow,
               let lastFullResolveAt,
               now - lastFullResolveAt < MicroAnchorRefreshPolicy.focusRevalidationInterval {
                let remaining = max(0.05, MicroAnchorRefreshPolicy.focusRevalidationInterval - (now - lastFullResolveAt))
                scheduleRevalidationWakeup(after: remaining)
                displayLink?.isPaused = true
            }
            return
        }

        let isFull = MicroAnchorRefreshPolicy.needsFullResolve(
            now: now,
            lastFullResolveAt: lastFullResolveAt,
            focusInvalidated: focusInvalidated
        )
        if !isFull, cachedElement == nil {
            // Nothing was focused at the last full resolve; the pointer
            // branch above already covers this frame.
            lastRefreshAt = now
            return
        }
        if isFull {
            lastFullResolveAt = now
            focusInvalidated = false
        }

        lastRefreshAt = now
        isReadInFlight = true
        let cached = MicroTrackedAnchorRead(element: isFull ? nil : cachedElement, didFullResolve: isFull)
        let kind = self.kind
        let primaryMaxY = primaryMaxYProvider?() ?? NSScreen.screens.first?.frame.maxY ?? 0
        let generation = self.generation

        Self.readQueue.async { [weak self] in
            let read: MicroTrackedAnchorRead = switch kind {
            case .caret:
                MicroIndicatorAnchorResolver.readTrackedCaret(cachedElement: cached.element, primaryMaxY: primaryMaxY)
            case .windowCorner:
                MicroIndicatorAnchorResolver.readTrackedWindow(cachedWindow: cached.element, primaryMaxY: primaryMaxY)
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.complete(read, generation: generation)
                }
            }
        }
    }

    private func complete(_ read: MicroTrackedAnchorRead, generation: Int) {
        guard generation == self.generation, isRunning else { return }
        isReadInFlight = false
        cachedElement = read.element
        if !read.didFullResolve, read.isEmpty {
            // The cached element went stale (closed field, destroyed window).
            cachedElement = nil
            focusInvalidated = true
        }
        lastRead = read
        onRead?(read)
    }

    private func scheduleRevalidationWakeup(after delaySeconds: TimeInterval) {
        revalidationTask?.cancel()
        let generation = self.generation
        revalidationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(max(50, Int((delaySeconds * 1000).rounded(.up)))))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isRunning, self.generation == generation else { return }
            self.revalidationTask = nil
            if self.displayLink?.isPaused == true {
                self.displayLink?.isPaused = false
            }
        }
    }

    private func noteActivity() {
        revalidationTask?.cancel()
        revalidationTask = nil
        lastActivityAt = CACurrentMediaTime()
        if displayLink?.isPaused == true {
            displayLink?.isPaused = false
        }
    }

    fileprivate func handleAXNotification(_ name: String) {
        guard isRunning else { return }
        if Self.focusNotifications.contains(name) {
            focusInvalidated = true
        }
        noteActivity()
    }

    private func resetReadState() {
        cachedElement = nil
        lastRead = nil
        isReadInFlight = false
        lastRefreshAt = nil
        lastActivityAt = nil
        lastFullResolveAt = nil
        lastFallbackPointerLocation = nil
        focusInvalidated = true
    }

    // MARK: - AX observer on the frontmost app

    private func observeApplication(pid: pid_t) {
        guard pid > 0, pid != observedPid, pid != ProcessInfo.processInfo.processIdentifier else { return }
        removeAXObserver()
        observedPid = pid
        guard AXIsProcessTrusted() else { return }

        let context = observerContext
        let generation = self.generation
        // AXObserverAddNotification is a round trip into the target app.
        Self.readQueue.async { [weak self] in
            var created: AXObserver?
            guard AXObserverCreate(pid, Self.axCallback, &created) == .success, let observer = created else { return }
            let appElement = AXUIElementCreateApplication(pid)
            let refcon = Unmanaged.passUnretained(context).toOpaque()
            var hasCompleteNotifications = true
            for name in Self.observedNotifications {
                let status = AXObserverAddNotification(observer, appElement, name as CFString, refcon)
                if status != .success && status != .notificationAlreadyRegistered {
                    hasCompleteNotifications = false
                }
            }
            let registration = MicroAnchorObserverRegistration(
                pid: pid,
                observer: observer,
                hasCompleteNotifications: hasCompleteNotifications
            )
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.install(registration, generation: generation)
                }
            }
        }
    }

    private func install(_ registration: MicroAnchorObserverRegistration, generation: Int) {
        guard isRunning,
              generation == self.generation,
              observedPid == registration.pid,
              axObserver == nil else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        axObserver = registration.observer
        axObserverComplete = registration.hasCompleteNotifications
    }

    private func removeAXObserver() {
        revalidationTask?.cancel()
        revalidationTask = nil
        if let axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .commonModes)
        }
        axObserver = nil
        axObserverComplete = false
        observedPid = nil
    }

    nonisolated private static let axCallback: AXObserverCallback = { _, _, notification, refcon in
        guard let refcon else { return }
        let context = Unmanaged<MicroAnchorObserverContext>.fromOpaque(refcon).takeUnretainedValue()
        let name = notification as String
        // The run loop source lives on the main run loop.
        MainActor.assumeIsolated {
            context.tracker?.handleAXNotification(name)
        }
    }
}
