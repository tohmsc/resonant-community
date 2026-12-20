import AppKit
import CoreGraphics
import Foundation

struct FullScreenScreenGeometry: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let safeAreaTopInset: CGFloat
    let visibleFrame: CGRect

    init(
        displayID: CGDirectDisplayID = 0,
        frame: CGRect,
        safeAreaTopInset: CGFloat,
        visibleFrame: CGRect
    ) {
        self.displayID = displayID
        self.frame = frame
        self.safeAreaTopInset = safeAreaTopInset
        self.visibleFrame = visibleFrame
    }
}

struct FullScreenWindowDescriptor: Equatable, Sendable {
    let layer: Int
    let ownerPID: pid_t
    let alpha: Double
    let bounds: CGRect
}

struct FullScreenFrontmostApp: Equatable, Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
}

struct FullScreenFrontmostSnapshot: Equatable, Sendable {
    let screens: [FullScreenScreenGeometry]
    let primaryScreenMaxY: CGFloat
    let ownPID: pid_t
    let targetPID: pid_t?
    let frontmostWindowLookupPID: pid_t?

    init(
        screens: [FullScreenScreenGeometry],
        primaryScreenMaxY: CGFloat? = nil,
        ownPID: pid_t,
        targetPID: pid_t?,
        frontmostWindowLookupPID: pid_t? = nil
    ) {
        self.screens = screens
        if let primaryScreenMaxY {
            self.primaryScreenMaxY = primaryScreenMaxY
        } else {
            self.primaryScreenMaxY = screens.first?.frame.maxY ?? 0
        }
        self.ownPID = ownPID
        self.targetPID = targetPID
        self.frontmostWindowLookupPID = frontmostWindowLookupPID ?? targetPID
    }
}

struct FullScreenFrontmostProbeResult: Equatable, Sendable {
    let isFullScreenAppOnTop: Bool
    let frontmostWindowDisplayID: CGDirectDisplayID?
}

enum FullScreenFrontmostFastResult: Equatable, Sendable {
    case resolved(Bool)
    case needsWindowListProbe(FullScreenFrontmostSnapshot)
}

enum FullScreenFrontmostProbeOutcome: Equatable, Sendable {
    case resolved(FullScreenFrontmostProbeResult)
    case unavailable
}

enum FullScreenFrontmostEvaluation: Equatable, Sendable {
    case resolved(Bool)
    case pending(lastKnown: Bool)
}

enum FullScreenFrontmostDetector {
    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
    ]

    /// True when a normal-layer app window fills the entire display bounds
    /// (covering the menu bar / dock area, as in macOS Full-Screen Spaces or
    /// borderless full-screen presentations/video), or on notched MacBooks fills
    /// the full screen area below the camera housing while the Dock still takes space.
    nonisolated static func isWindowFrameFullScreen(
        _ windowBounds: CGRect,
        screenFrame: CGRect,
        safeAreaTopInset: CGFloat = 0,
        visibleFrame: CGRect? = nil
    ) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }
        let tolerance: CGFloat = 2
        if windowBounds.width >= screenFrame.width - tolerance
            && windowBounds.height >= screenFrame.height - tolerance {
            return true
        }
        guard safeAreaTopInset > 0, let visibleFrame else { return false }
        let belowNotchHeight = max(0, screenFrame.height - safeAreaTopInset)
        let dockTakesSpace = visibleFrame.height < belowNotchHeight - 4
            || visibleFrame.width < screenFrame.width - 4
        guard dockTakesSpace else { return false }
        return windowBounds.width >= screenFrame.width - tolerance
            && windowBounds.height >= belowNotchHeight - tolerance
    }

    /// Evaluates everything that can be decided without blocking on WindowServer IPC.
    /// Native macOS Full-Screen Spaces resolve immediately via `systemPresentationOptions`.
    /// Non-native borderless full-screen checks return a `Sendable` snapshot to probe off-main.
    nonisolated static func evaluateFastPath(
        screens: [FullScreenScreenGeometry],
        frontmostApp: FullScreenFrontmostApp?,
        ownPID: pid_t,
        ownBundleIdentifier: String?,
        systemPresentationOptions: NSApplication.PresentationOptions
    ) -> FullScreenFrontmostFastResult {
        guard !screens.isEmpty else { return .resolved(false) }

        let isOwnAppFrontmost = frontmostApp?.processIdentifier == ownPID
            || (ownBundleIdentifier != nil && frontmostApp?.bundleIdentifier == ownBundleIdentifier)

        if !isOwnAppFrontmost && systemPresentationOptions.contains(.fullScreen) {
            return .resolved(true)
        }

        return .needsWindowListProbe(
            makeProbeSnapshot(
                screens: screens,
                frontmostApp: frontmostApp,
                ownPID: ownPID,
                ownBundleIdentifier: ownBundleIdentifier
            )
        )
    }

    nonisolated static func makeProbeSnapshot(
        screens: [FullScreenScreenGeometry],
        frontmostApp: FullScreenFrontmostApp?,
        ownPID: pid_t,
        ownBundleIdentifier: String?
    ) -> FullScreenFrontmostSnapshot {
        let isOwnAppFrontmost = frontmostApp?.processIdentifier == ownPID
            || (ownBundleIdentifier != nil && frontmostApp?.bundleIdentifier == ownBundleIdentifier)

        let targetPID: pid_t?
        if isOwnAppFrontmost {
            targetPID = nil
        } else if let frontmostApp,
                  let bundleID = frontmostApp.bundleIdentifier,
                  !ignoredBundleIDs.contains(bundleID) {
            targetPID = frontmostApp.processIdentifier
        } else {
            targetPID = nil
        }

        let frontmostWindowLookupPID: pid_t?
        if !isOwnAppFrontmost,
           let frontmostApp,
           frontmostApp.bundleIdentifier != "com.apple.dock" {
            frontmostWindowLookupPID = frontmostApp.processIdentifier
        } else {
            frontmostWindowLookupPID = nil
        }

        return FullScreenFrontmostSnapshot(
            screens: screens,
            primaryScreenMaxY: screens.first?.frame.maxY ?? 0,
            ownPID: ownPID,
            targetPID: targetPID,
            frontmostWindowLookupPID: frontmostWindowLookupPID
        )
    }

    nonisolated static func evaluateWindowList(
        _ windows: [FullScreenWindowDescriptor],
        snapshot: FullScreenFrontmostSnapshot
    ) -> Bool {
        guard !snapshot.screens.isEmpty else { return false }
        let screenFrames = snapshot.screens.map(\.frame)

        for window in windows {
            guard window.layer == 0,
                  window.ownerPID != snapshot.ownPID,
                  window.alpha > 0.01,
                  window.bounds.width > 100,
                  window.bounds.height > 100 else {
                continue
            }
            if let targetPID = snapshot.targetPID, window.ownerPID != targetPID {
                continue
            }
            guard let screenIndex = IndicatorOverlayWindowSupport.screenIndex(
                forQuartzWindowBounds: window.bounds,
                primaryScreenMaxY: snapshot.primaryScreenMaxY,
                screenFrames: screenFrames
            ) else {
                continue
            }
            let screen = snapshot.screens[screenIndex]
            if isWindowFrameFullScreen(
                window.bounds,
                screenFrame: screen.frame,
                safeAreaTopInset: screen.safeAreaTopInset,
                visibleFrame: screen.visibleFrame
            ) {
                return true
            }
        }
        return false
    }

    nonisolated static func evaluateFrontmostWindowDisplayID(
        _ windows: [FullScreenWindowDescriptor],
        snapshot: FullScreenFrontmostSnapshot
    ) -> CGDirectDisplayID? {
        guard let targetPID = snapshot.frontmostWindowLookupPID,
              !snapshot.screens.isEmpty else {
            return nil
        }
        if snapshot.screens.count == 1 {
            return snapshot.screens[0].displayID
        }
        let screenFrames = snapshot.screens.map(\.frame)

        // Pass 1: standard normal-layer windows.
        for window in windows {
            guard window.ownerPID == targetPID,
                  window.layer == 0,
                  window.bounds.width >= 50,
                  window.bounds.height >= 50 else {
                continue
            }
            if let index = IndicatorOverlayWindowSupport.screenIndex(
                forQuartzWindowBounds: window.bounds,
                primaryScreenMaxY: snapshot.primaryScreenMaxY,
                screenFrames: screenFrames
            ) {
                return snapshot.screens[index].displayID
            }
        }

        // Pass 2: elevated-layer fallback for full-screen / overlay windows.
        for window in windows {
            guard window.ownerPID == targetPID,
                  window.alpha > 0.01,
                  window.bounds.width >= 200,
                  window.bounds.height >= 200 else {
                continue
            }
            if let index = IndicatorOverlayWindowSupport.screenIndex(
                forQuartzWindowBounds: window.bounds,
                primaryScreenMaxY: snapshot.primaryScreenMaxY,
                screenFrames: screenFrames
            ) {
                return snapshot.screens[index].displayID
            }
        }
        return nil
    }

    /// Runs `CGWindowListCopyWindowInfo` off the main thread for borderless full-screen
    /// detection and multi-display frontmost-window screen resolution.
    nonisolated static func probeWindowList(
        for snapshot: FullScreenFrontmostSnapshot
    ) -> FullScreenFrontmostProbeOutcome {
        guard let rawEntries = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [NSDictionary] else {
            return .unavailable
        }

        var descriptors: [FullScreenWindowDescriptor] = []
        descriptors.reserveCapacity(rawEntries.count)
        for entry in rawEntries {
            guard let layer = (entry[kCGWindowLayer] as? NSNumber)?.intValue,
                  let ownerPID = (entry[kCGWindowOwnerPID] as? NSNumber)?.int32Value,
                  let boundsDict = entry[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }
            let alpha = (entry[kCGWindowAlpha] as? NSNumber)?.doubleValue ?? 1.0
            descriptors.append(
                FullScreenWindowDescriptor(
                    layer: layer,
                    ownerPID: ownerPID,
                    alpha: alpha,
                    bounds: bounds
                )
            )
        }
        return .resolved(
            FullScreenFrontmostProbeResult(
                isFullScreenAppOnTop: evaluateWindowList(descriptors, snapshot: snapshot),
                frontmostWindowDisplayID: evaluateFrontmostWindowDisplayID(descriptors, snapshot: snapshot)
            )
        )
    }

    @MainActor
    static func captureScreens(from screens: [NSScreen] = NSScreen.screens) -> [FullScreenScreenGeometry] {
        screens.map { screen in
            FullScreenScreenGeometry(
                displayID: screen.displayID,
                frame: screen.frame,
                safeAreaTopInset: screen.safeAreaInsets.top,
                visibleFrame: screen.visibleFrame
            )
        }
    }

    @MainActor
    static func evaluateLiveFastPath(
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        systemPresentationOptions: NSApplication.PresentationOptions? = nil
    ) -> FullScreenFrontmostFastResult {
        let screens = captureScreens()
        let frontmostApp = NSWorkspace.shared.frontmostApplication.map { app in
            FullScreenFrontmostApp(
                processIdentifier: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier
            )
        }
        let presentationOptions: NSApplication.PresentationOptions
        if let explicitOptions = systemPresentationOptions {
            presentationOptions = explicitOptions
        } else {
            presentationOptions = NSApp?.currentSystemPresentationOptions ?? []
        }

        return evaluateFastPath(
            screens: screens,
            frontmostApp: frontmostApp,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            ownBundleIdentifier: ownBundleIdentifier,
            systemPresentationOptions: presentationOptions
        )
    }

    @MainActor
    static func makeNonBlockingProvider(
        coordinator: FullScreenFrontmostProbeCoordinator? = nil,
        onChange: @escaping @MainActor () -> Void
    ) -> () -> Bool {
        let resolvedCoordinator = coordinator ?? .shared
        let waiterID = UUID()
        return {
            resolvedCoordinator.nonBlockingIsFullScreenAppOnTop(
                waiterID: waiterID,
                onChange: onChange
            )
        }
    }
}

/// Coalesces off-main `CGWindowListCopyWindowInfo` probes across Space, display,
/// and overlay observers so `@MainActor` never blocks on SkyLight IPC.
@MainActor
final class FullScreenFrontmostProbeCoordinator {
    typealias FastPathEvaluator = @MainActor () -> FullScreenFrontmostFastResult
    typealias ProbeExecutor = @Sendable (
        FullScreenFrontmostSnapshot,
        @escaping @Sendable (FullScreenFrontmostProbeOutcome) -> Void
    ) -> Void
    typealias Clock = @MainActor () -> TimeInterval

    private nonisolated static let probeQueue = DispatchQueue(
        label: "com.resonant.fullscreen-frontmost-probe",
        qos: .userInitiated
    )

    nonisolated static let liveProbeExecutor: ProbeExecutor = { snapshot, completion in
        probeQueue.async {
            let outcome = FullScreenFrontmostDetector.probeWindowList(for: snapshot)
            completion(outcome)
        }
    }

    static let shared = FullScreenFrontmostProbeCoordinator()

    private struct FullScreenCacheEntry {
        let snapshot: FullScreenFrontmostSnapshot
        let isFullScreen: Bool
        let timestamp: TimeInterval
    }

    private struct FrontmostDisplayCacheEntry {
        let screens: [FullScreenScreenGeometry]
        let frontmostPID: pid_t
        let displayID: CGDirectDisplayID?
        let timestamp: TimeInterval
    }

    private enum WaiterKind {
        case fullScreen
        case frontmostDisplay
    }

    private struct Waiter {
        let generation: UInt64
        let kind: WaiterKind
        let handler: @MainActor (FullScreenFrontmostProbeOutcome) -> Void
    }

    private struct PendingProbe {
        let snapshot: FullScreenFrontmostSnapshot
        let generation: UInt64
    }

    private let fastPathEvaluator: FastPathEvaluator
    private let probeExecutor: ProbeExecutor
    private let clock: Clock
    private let cacheTTL: TimeInterval
    private let coalesceWindow: TimeInterval

    private var fullScreenCache: FullScreenCacheEntry?
    private var frontmostDisplayCache: FrontmostDisplayCacheEntry?
    private var lastKnownDisplayByPID: [pid_t: CGDirectDisplayID] = [:]
    private var lastKnownDisplayScreens: [FullScreenScreenGeometry] = []
    private var lastKnownValue = false

    private var inFlightSnapshot: FullScreenFrontmostSnapshot?
    private var inFlightStartedAt: TimeInterval = 0
    private var inFlightGeneration: UInt64 = 0
    private var pendingProbe: PendingProbe?
    private var latestGeneration: UInt64 = 0
    private var minimumDeliverableFullScreenGeneration: UInt64 = 0
    private var waiters: [UUID: Waiter] = [:]
    private let frontmostDisplayWaiterID = UUID()

    private var deliveringWaiterID: UUID?
    private var deliveringValue = false
    private var isDeliveringFrontmostDisplayChange = false

    init(
        fastPathEvaluator: @escaping FastPathEvaluator = { FullScreenFrontmostDetector.evaluateLiveFastPath() },
        probeExecutor: @escaping ProbeExecutor = FullScreenFrontmostProbeCoordinator.liveProbeExecutor,
        clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
        cacheTTL: TimeInterval = 0.25,
        coalesceWindow: TimeInterval = 0.05
    ) {
        self.fastPathEvaluator = fastPathEvaluator
        self.probeExecutor = probeExecutor
        self.clock = clock
        self.cacheTTL = cacheTTL
        self.coalesceWindow = coalesceWindow
    }

    func evaluate(
        waiterID: UUID,
        forceRefresh: Bool,
        onResolved: @escaping @MainActor (FullScreenFrontmostProbeOutcome) -> Void
    ) -> FullScreenFrontmostEvaluation {
        switch fastPathEvaluator() {
        case .resolved(let isFullScreen):
            latestGeneration &+= 1
            let authoritativeGeneration = latestGeneration
            minimumDeliverableFullScreenGeneration = authoritativeGeneration
            lastKnownValue = isFullScreen
            fullScreenCache = nil
            waiters.removeValue(forKey: waiterID)
            supersedeFullScreenWaiters(with: isFullScreen, generation: authoritativeGeneration)
            return .resolved(isFullScreen)

        case .needsWindowListProbe(let snapshot):
            let now = clock()
            if forceRefresh {
                if fullScreenCache?.snapshot == snapshot {
                    fullScreenCache = nil
                }
            } else if waiters[waiterID] == nil,
                      let fullScreenCache,
                      fullScreenCache.snapshot == snapshot,
                      now - fullScreenCache.timestamp <= cacheTTL {
                return .resolved(fullScreenCache.isFullScreen)
            }

            let immediateKnown: Bool
            if let fullScreenCache, fullScreenCache.snapshot == snapshot {
                immediateKnown = fullScreenCache.isFullScreen
            } else {
                immediateKnown = lastKnownValue
            }

            scheduleProbe(
                snapshot: snapshot,
                now: now,
                waiterID: waiterID,
                kind: .fullScreen,
                onResolved: onResolved
            )
            return .pending(lastKnown: immediateKnown)
        }
    }

    /// Synchronous non-blocking helper for callers with a `() -> Bool` provider contract.
    /// Returns the immediate fast-path or last-known result and invokes `onChange` once
    /// if the coalesced off-main probe resolves to a different value.
    func nonBlockingIsFullScreenAppOnTop(
        waiterID: UUID,
        onChange: @escaping @MainActor () -> Void
    ) -> Bool {
        if deliveringWaiterID == waiterID {
            return deliveringValue
        }

        var immediateReturn = false
        let evaluation = evaluate(waiterID: waiterID, forceRefresh: true) { [weak self] outcome in
            guard let self, case .resolved(let result) = outcome else { return }
            let detected = result.isFullScreenAppOnTop
            guard detected != immediateReturn else { return }
            let previousID = self.deliveringWaiterID
            let previousValue = self.deliveringValue
            self.deliveringWaiterID = waiterID
            self.deliveringValue = detected
            defer {
                self.deliveringWaiterID = previousID
                self.deliveringValue = previousValue
            }
            onChange()
        }

        switch evaluation {
        case .resolved(let value):
            immediateReturn = value
            return value
        case .pending(let lastKnown):
            immediateReturn = lastKnown
            return lastKnown
        }
    }

    /// Non-blocking multi-display lookup of the frontmost foreign app's window display.
    /// Returns a fresh cached display ID immediately; on a cache miss, returns the
    /// last-known connected display ID for that PID (if any) and schedules a coalesced
    /// off-main `CGWindowListCopyWindowInfo` probe that notifies `onDisplayResolved`
    /// only if the resolved display differs.
    func nonBlockingFrontmostWindowDisplayID(
        forFrontmostApp frontmostApp: FullScreenFrontmostApp,
        screens: [FullScreenScreenGeometry],
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        onDisplayResolved: @escaping @MainActor () -> Void
    ) -> CGDirectDisplayID? {
        guard screens.count > 1 else {
            return screens.first?.displayID
        }

        let now = clock()
        let pid = frontmostApp.processIdentifier
        if let frontmostDisplayCache,
           frontmostDisplayCache.frontmostPID == pid,
           frontmostDisplayCache.screens == screens,
           now - frontmostDisplayCache.timestamp <= cacheTTL {
            return frontmostDisplayCache.displayID
        }

        if lastKnownDisplayScreens != screens {
            lastKnownDisplayByPID.removeAll()
            lastKnownDisplayScreens = screens
        }
        let connectedIDs = Set(screens.map(\.displayID))
        let immediateDisplayID: CGDirectDisplayID?
        if let known = lastKnownDisplayByPID[pid], connectedIDs.contains(known) {
            immediateDisplayID = known
        } else {
            immediateDisplayID = nil
        }

        let snapshot = FullScreenFrontmostDetector.makeProbeSnapshot(
            screens: screens,
            frontmostApp: frontmostApp,
            ownPID: ownPID,
            ownBundleIdentifier: ownBundleIdentifier
        )

        scheduleProbe(
            snapshot: snapshot,
            now: now,
            waiterID: frontmostDisplayWaiterID,
            kind: .frontmostDisplay
        ) { [weak self] outcome in
            guard let self,
                  case .resolved(let result) = outcome,
                  result.frontmostWindowDisplayID != immediateDisplayID,
                  !self.isDeliveringFrontmostDisplayChange else {
                return
            }
            self.isDeliveringFrontmostDisplayChange = true
            defer { self.isDeliveringFrontmostDisplayChange = false }
            onDisplayResolved()
        }

        return immediateDisplayID
    }

    func cancelWaiter(_ waiterID: UUID) {
        waiters.removeValue(forKey: waiterID)
    }

    func cancelFrontmostDisplayProbe() {
        waiters.removeValue(forKey: frontmostDisplayWaiterID)
    }

    private func supersedeFullScreenWaiters(with isFullScreen: Bool, generation: UInt64) {
        var reTargetedIDs: [UUID] = []
        for (id, waiter) in waiters where waiter.kind == .fullScreen && waiter.generation < generation {
            waiters[id] = Waiter(generation: generation, kind: .fullScreen, handler: waiter.handler)
            reTargetedIDs.append(id)
        }
        guard !reTargetedIDs.isEmpty else { return }
        let outcome = FullScreenFrontmostProbeOutcome.resolved(
            FullScreenFrontmostProbeResult(
                isFullScreenAppOnTop: isFullScreen,
                frontmostWindowDisplayID: nil
            )
        )
        Task { @MainActor [weak self] in
            self?.deliverSupersededFullScreenWaiters(generation: generation, outcome: outcome)
        }
    }

    private func deliverSupersededFullScreenWaiters(
        generation: UInt64,
        outcome: FullScreenFrontmostProbeOutcome
    ) {
        guard generation >= minimumDeliverableFullScreenGeneration else { return }
        var handlers: [@MainActor (FullScreenFrontmostProbeOutcome) -> Void] = []
        var deliveredKeys: [UUID] = []
        for (id, waiter) in waiters where waiter.kind == .fullScreen && waiter.generation == generation {
            handlers.append(waiter.handler)
            deliveredKeys.append(id)
        }
        for id in deliveredKeys {
            waiters.removeValue(forKey: id)
        }
        for handler in handlers {
            handler(outcome)
        }
    }

    private func scheduleProbe(
        snapshot: FullScreenFrontmostSnapshot,
        now: TimeInterval,
        waiterID: UUID,
        kind: WaiterKind,
        onResolved: @escaping @MainActor (FullScreenFrontmostProbeOutcome) -> Void
    ) {
        if inFlightSnapshot == nil {
            latestGeneration &+= 1
            inFlightSnapshot = snapshot
            inFlightStartedAt = now
            inFlightGeneration = latestGeneration
            waiters[waiterID] = Waiter(generation: latestGeneration, kind: kind, handler: onResolved)
            launchProbe(snapshot: snapshot, generation: latestGeneration)
            return
        }

        let canCoalesceInFlight = kind != .fullScreen
            || inFlightGeneration >= minimumDeliverableFullScreenGeneration
        if pendingProbe == nil,
           inFlightSnapshot == snapshot,
           now - inFlightStartedAt <= coalesceWindow,
           canCoalesceInFlight {
            waiters[waiterID] = Waiter(generation: inFlightGeneration, kind: kind, handler: onResolved)
            return
        }

        if let existingPending = pendingProbe, existingPending.snapshot == snapshot {
            let canCoalescePending = kind != .fullScreen
                || existingPending.generation >= minimumDeliverableFullScreenGeneration
            if canCoalescePending {
                waiters[waiterID] = Waiter(generation: existingPending.generation, kind: kind, handler: onResolved)
                return
            }
            latestGeneration &+= 1
            let promotedGeneration = latestGeneration
            for (id, waiter) in waiters where waiter.generation == existingPending.generation && waiter.kind == .frontmostDisplay {
                waiters[id] = Waiter(generation: promotedGeneration, kind: .frontmostDisplay, handler: waiter.handler)
            }
            pendingProbe = PendingProbe(snapshot: snapshot, generation: promotedGeneration)
            waiters[waiterID] = Waiter(generation: promotedGeneration, kind: kind, handler: onResolved)
            return
        }

        latestGeneration &+= 1
        pendingProbe = PendingProbe(snapshot: snapshot, generation: latestGeneration)
        waiters[waiterID] = Waiter(generation: latestGeneration, kind: kind, handler: onResolved)
    }

    private func launchProbe(snapshot: FullScreenFrontmostSnapshot, generation: UInt64) {
        probeExecutor(snapshot) { [weak self] outcome in
            Task { @MainActor [weak self] in
                self?.handleProbeCompletion(
                    snapshot: snapshot,
                    generation: generation,
                    outcome: outcome
                )
            }
        }
    }

    private func handleProbeCompletion(
        snapshot: FullScreenFrontmostSnapshot,
        generation: UInt64,
        outcome: FullScreenFrontmostProbeOutcome
    ) {
        var matchingHandlers: [@MainActor (FullScreenFrontmostProbeOutcome) -> Void] = []
        var hadFullScreenWaiter = false
        var deliveredKeys: [UUID] = []
        for (id, waiter) in waiters where waiter.generation == generation {
            deliveredKeys.append(id)
            if waiter.kind == .fullScreen {
                if generation >= minimumDeliverableFullScreenGeneration {
                    hadFullScreenWaiter = true
                    matchingHandlers.append(waiter.handler)
                }
            } else {
                matchingHandlers.append(waiter.handler)
            }
        }
        for id in deliveredKeys {
            waiters.removeValue(forKey: id)
        }

        if case .resolved(let result) = outcome {
            let now = clock()
            if let lookupPID = snapshot.frontmostWindowLookupPID {
                frontmostDisplayCache = FrontmostDisplayCacheEntry(
                    screens: snapshot.screens,
                    frontmostPID: lookupPID,
                    displayID: result.frontmostWindowDisplayID,
                    timestamp: now
                )
                if lastKnownDisplayScreens != snapshot.screens {
                    lastKnownDisplayByPID.removeAll()
                    lastKnownDisplayScreens = snapshot.screens
                }
                if let displayID = result.frontmostWindowDisplayID {
                    lastKnownDisplayByPID[lookupPID] = displayID
                } else {
                    lastKnownDisplayByPID.removeValue(forKey: lookupPID)
                }
            }

            if generation == latestGeneration,
               generation >= minimumDeliverableFullScreenGeneration,
               hadFullScreenWaiter {
                lastKnownValue = result.isFullScreenAppOnTop
                fullScreenCache = FullScreenCacheEntry(
                    snapshot: snapshot,
                    isFullScreen: result.isFullScreenAppOnTop,
                    timestamp: now
                )
            }
        }

        let nextProbe: PendingProbe?
        if let queued = pendingProbe {
            pendingProbe = nil
            inFlightSnapshot = queued.snapshot
            inFlightStartedAt = clock()
            inFlightGeneration = queued.generation
            nextProbe = queued
        } else {
            inFlightSnapshot = nil
            nextProbe = nil
        }

        for handler in matchingHandlers {
            handler(outcome)
        }

        if let nextProbe {
            if waiters.values.contains(where: { $0.generation == nextProbe.generation }) {
                launchProbe(snapshot: nextProbe.snapshot, generation: nextProbe.generation)
            } else if let latestQueued = pendingProbe {
                pendingProbe = nil
                inFlightSnapshot = latestQueued.snapshot
                inFlightStartedAt = clock()
                inFlightGeneration = latestQueued.generation
                launchProbe(snapshot: latestQueued.snapshot, generation: latestQueued.generation)
            } else if inFlightGeneration == nextProbe.generation {
                inFlightSnapshot = nil
            }
        }
    }
}

/// Synchronizes `NSApplication.ActivationPolicy` with Dock preferences and foreign
/// full-screen Space visibility without blocking `@MainActor` on WindowServer IPC.
@MainActor
final class FullScreenActivationPolicyController {
    private let probeCoordinator: FullScreenFrontmostProbeCoordinator
    private let waiterID = UUID()
    private var isSyncing = false
    private var lastDetectedFullScreenAppOnTop = false
    private var pendingAsyncReposition = false

    private let showInDock: @MainActor () -> Bool
    private let isParkedInMenuBar: @MainActor () -> Bool
    private let isAppActive: @MainActor () -> Bool
    private let currentPolicy: @MainActor () -> NSApplication.ActivationPolicy
    private let applyPolicy: @MainActor (NSApplication.ActivationPolicy, Bool) -> Bool
    private let repositionIndicators: @MainActor () -> Void

    init(
        probeCoordinator: FullScreenFrontmostProbeCoordinator? = nil,
        showInDock: @escaping @MainActor () -> Bool,
        isParkedInMenuBar: @escaping @MainActor () -> Bool,
        isAppActive: @escaping @MainActor () -> Bool,
        currentPolicy: @escaping @MainActor () -> NSApplication.ActivationPolicy,
        applyPolicy: @escaping @MainActor (NSApplication.ActivationPolicy, Bool) -> Bool,
        repositionIndicators: @escaping @MainActor () -> Void
    ) {
        self.probeCoordinator = probeCoordinator ?? .shared
        self.showInDock = showInDock
        self.isParkedInMenuBar = isParkedInMenuBar
        self.isAppActive = isAppActive
        self.currentPolicy = currentPolicy
        self.applyPolicy = applyPolicy
        self.repositionIndicators = repositionIndicators
    }

    func sync(
        repositionIfChanged: Bool,
        preserveKeyWindow: Bool,
        forceRefresh: Bool = false,
        repositionOnAsyncTransition: Bool = false
    ) {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        let dockEnabled = showInDock()
        let parked = isParkedInMenuBar()
        let active = isAppActive()

        if !dockEnabled || parked {
            probeCoordinator.cancelWaiter(waiterID)
            pendingAsyncReposition = false
            applyDesiredPolicy(
                showInDock: dockEnabled,
                isParkedInMenuBar: parked,
                isAppActive: active,
                repositionIfChanged: repositionIfChanged,
                preserveKeyWindow: preserveKeyWindow
            )
            return
        }

        if active {
            probeCoordinator.cancelWaiter(waiterID)
            pendingAsyncReposition = false
            lastDetectedFullScreenAppOnTop = false
            applyDesiredPolicy(
                showInDock: dockEnabled,
                isParkedInMenuBar: parked,
                isAppActive: true,
                repositionIfChanged: repositionIfChanged,
                preserveKeyWindow: preserveKeyWindow
            )
            return
        }

        let asyncReposition = repositionIfChanged || repositionOnAsyncTransition
        let evaluation = probeCoordinator.evaluate(
            waiterID: waiterID,
            forceRefresh: forceRefresh
        ) { [weak self] outcome in
            self?.handleAsyncProbeOutcome(outcome)
        }

        switch evaluation {
        case .resolved(let detected):
            pendingAsyncReposition = false
            lastDetectedFullScreenAppOnTop = detected
        case .pending:
            pendingAsyncReposition = pendingAsyncReposition || asyncReposition
        }

        applyDesiredPolicy(
            showInDock: dockEnabled,
            isParkedInMenuBar: parked,
            isAppActive: false,
            repositionIfChanged: repositionIfChanged,
            preserveKeyWindow: preserveKeyWindow
        )
    }

    func cancelPendingProbe() {
        probeCoordinator.cancelWaiter(waiterID)
        probeCoordinator.cancelFrontmostDisplayProbe()
        pendingAsyncReposition = false
    }

    private func handleAsyncProbeOutcome(_ outcome: FullScreenFrontmostProbeOutcome) {
        let shouldReposition = pendingAsyncReposition
        pendingAsyncReposition = false

        guard !isSyncing else { return }
        let dockEnabled = showInDock()
        let parked = isParkedInMenuBar()
        let active = isAppActive()
        guard dockEnabled, !parked, !active else { return }
        guard case .resolved(let result) = outcome else { return }

        isSyncing = true
        defer { isSyncing = false }

        lastDetectedFullScreenAppOnTop = result.isFullScreenAppOnTop
        applyDesiredPolicy(
            showInDock: dockEnabled,
            isParkedInMenuBar: parked,
            isAppActive: false,
            repositionIfChanged: shouldReposition,
            preserveKeyWindow: false
        )
    }

    private func applyDesiredPolicy(
        showInDock: Bool,
        isParkedInMenuBar: Bool,
        isAppActive: Bool,
        repositionIfChanged: Bool,
        preserveKeyWindow: Bool
    ) {
        let desired = FullScreenActivationPolicy.desiredPolicy(
            showInDock: showInDock,
            isParkedInMenuBar: isParkedInMenuBar,
            isAppActive: isAppActive,
            isFullScreenAppOnTop: lastDetectedFullScreenAppOnTop
        )
        let previousPolicy = currentPolicy()
        let changed = applyPolicy(desired, preserveKeyWindow)
        if changed && repositionIfChanged && previousPolicy != .accessory && desired == .accessory {
            repositionIndicators()
        }
    }
}
