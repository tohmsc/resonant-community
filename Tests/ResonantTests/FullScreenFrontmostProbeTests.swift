import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import Resonant

@MainActor
final class FullScreenFrontmostProbeTests: XCTestCase {
    private nonisolated static let sampleScreen = FullScreenScreenGeometry(
        displayID: 1,
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        safeAreaTopInset: 38,
        visibleFrame: CGRect(x: 0, y: 74, width: 1512, height: 870)
    )

    private nonisolated static let externalScreen = FullScreenScreenGeometry(
        displayID: 2,
        frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
        safeAreaTopInset: 0,
        visibleFrame: CGRect(x: 1512, y: 0, width: 2560, height: 1415)
    )

    private static let ownPID: pid_t = 100
    private static let ownBundleID = "com.resonance.resonant"

    private final class ProbeDriver: @unchecked Sendable {
        struct PendingCall {
            let snapshot: FullScreenFrontmostSnapshot
            let complete: @Sendable (FullScreenFrontmostProbeOutcome) -> Void
        }

        private let lock = NSLock()
        private var calls: [PendingCall] = []

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return calls.count
        }

        var recordedSnapshots: [FullScreenFrontmostSnapshot] {
            lock.lock()
            defer { lock.unlock() }
            return calls.map(\.snapshot)
        }

        var executor: FullScreenFrontmostProbeCoordinator.ProbeExecutor {
            { [weak self] snapshot, completion in
                guard let self else { return }
                self.lock.lock()
                self.calls.append(PendingCall(snapshot: snapshot, complete: completion))
                self.lock.unlock()
            }
        }

        func finishCall(
            at index: Int,
            isFullScreen: Bool,
            frontmostDisplayID: CGDirectDisplayID? = nil
        ) {
            finishCall(
                at: index,
                with: .resolved(
                    FullScreenFrontmostProbeResult(
                        isFullScreenAppOnTop: isFullScreen,
                        frontmostWindowDisplayID: frontmostDisplayID
                    )
                )
            )
        }

        func finishCall(at index: Int, with outcome: FullScreenFrontmostProbeOutcome) {
            lock.lock()
            let call = calls[index]
            lock.unlock()
            call.complete(outcome)
        }
    }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set(_ newValue: Bool) {
            lock.lock()
            value = newValue
            lock.unlock()
        }

        func get() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func drainMainActorTasks() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }

    private func makeSnapshot(
        screens: [FullScreenScreenGeometry] = [sampleScreen],
        targetPID: pid_t? = 200,
        frontmostWindowLookupPID: pid_t? = nil
    ) -> FullScreenFrontmostSnapshot {
        FullScreenFrontmostSnapshot(
            screens: screens,
            ownPID: Self.ownPID,
            targetPID: targetPID,
            frontmostWindowLookupPID: frontmostWindowLookupPID ?? targetPID
        )
    }

    // MARK: - Fast Path & Window List Evaluation

    func testFastPathResolvesEmptyScreensAndNativeFullScreenWithoutProbe() {
        XCTAssertEqual(
            FullScreenFrontmostDetector.evaluateFastPath(
                screens: [],
                frontmostApp: FullScreenFrontmostApp(processIdentifier: 200, bundleIdentifier: "com.apple.Safari"),
                ownPID: Self.ownPID,
                ownBundleIdentifier: Self.ownBundleID,
                systemPresentationOptions: []
            ),
            .resolved(false)
        )

        XCTAssertEqual(
            FullScreenFrontmostDetector.evaluateFastPath(
                screens: [Self.sampleScreen],
                frontmostApp: FullScreenFrontmostApp(processIdentifier: 200, bundleIdentifier: "com.apple.Safari"),
                ownPID: Self.ownPID,
                ownBundleIdentifier: Self.ownBundleID,
                systemPresentationOptions: [.fullScreen]
            ),
            .resolved(true)
        )
    }

    func testFastPathTargetPIDFilteringForOwnAppAndIgnoredSystemBundles() {
        let ownAppResult = FullScreenFrontmostDetector.evaluateFastPath(
            screens: [Self.sampleScreen],
            frontmostApp: FullScreenFrontmostApp(processIdentifier: Self.ownPID, bundleIdentifier: Self.ownBundleID),
            ownPID: Self.ownPID,
            ownBundleIdentifier: Self.ownBundleID,
            systemPresentationOptions: [.fullScreen]
        )
        XCTAssertEqual(ownAppResult, .needsWindowListProbe(makeSnapshot(targetPID: nil, frontmostWindowLookupPID: nil)))

        let dockResult = FullScreenFrontmostDetector.evaluateFastPath(
            screens: [Self.sampleScreen],
            frontmostApp: FullScreenFrontmostApp(processIdentifier: 50, bundleIdentifier: "com.apple.dock"),
            ownPID: Self.ownPID,
            ownBundleIdentifier: Self.ownBundleID,
            systemPresentationOptions: []
        )
        XCTAssertEqual(dockResult, .needsWindowListProbe(makeSnapshot(targetPID: nil, frontmostWindowLookupPID: nil)))

        let safariResult = FullScreenFrontmostDetector.evaluateFastPath(
            screens: [Self.sampleScreen],
            frontmostApp: FullScreenFrontmostApp(processIdentifier: 200, bundleIdentifier: "com.apple.Safari"),
            ownPID: Self.ownPID,
            ownBundleIdentifier: Self.ownBundleID,
            systemPresentationOptions: []
        )
        XCTAssertEqual(safariResult, .needsWindowListProbe(makeSnapshot(targetPID: 200)))
    }

    func testEvaluateWindowListFiltersLayerPIDAlphaAndSize() {
        let snapshot = makeSnapshot(targetPID: 200)
        let fullBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)

        let ignoredWindows = [
            // Own app window
            FullScreenWindowDescriptor(layer: 0, ownerPID: Self.ownPID, alpha: 1.0, bounds: fullBounds),
            // Different foreign PID when targetPID is set
            FullScreenWindowDescriptor(layer: 0, ownerPID: 300, alpha: 1.0, bounds: fullBounds),
            // Non-zero window layer
            FullScreenWindowDescriptor(layer: 25, ownerPID: 200, alpha: 1.0, bounds: fullBounds),
            // Transparent window
            FullScreenWindowDescriptor(layer: 0, ownerPID: 200, alpha: 0.0, bounds: fullBounds),
            // Normal windowed app
            FullScreenWindowDescriptor(layer: 0, ownerPID: 200, alpha: 1.0, bounds: CGRect(x: 0, y: 38, width: 1200, height: 800)),
        ]
        XCTAssertFalse(FullScreenFrontmostDetector.evaluateWindowList(ignoredWindows, snapshot: snapshot))

        let matchingWindow = FullScreenWindowDescriptor(layer: 0, ownerPID: 200, alpha: 1.0, bounds: fullBounds)
        XCTAssertTrue(FullScreenFrontmostDetector.evaluateWindowList(ignoredWindows + [matchingWindow], snapshot: snapshot))
    }

    func testEvaluateWindowListDoesNotFalsePositiveAcrossDifferentSizedDisplays() {
        let dualScreens = [Self.sampleScreen, Self.externalScreen]
        let snapshot = makeSnapshot(screens: dualScreens, targetPID: 200)

        // Normal 1800x1100 desktop window on the 2560x1440 external monitor is larger than
        // the 1512x982 laptop screen, but must be evaluated against the external display only.
        // In Quartz coords (primaryScreenMaxY = 982): external screen y spans [-458, 982].
        let normalExternalWindow = FullScreenWindowDescriptor(
            layer: 0,
            ownerPID: 200,
            alpha: 1.0,
            bounds: CGRect(x: 1600, y: -300, width: 1800, height: 1100)
        )
        XCTAssertFalse(FullScreenFrontmostDetector.evaluateWindowList([normalExternalWindow], snapshot: snapshot))

        // True full-screen 2560x1440 window on the external display returns true.
        let fullExternalWindow = FullScreenWindowDescriptor(
            layer: 0,
            ownerPID: 200,
            alpha: 1.0,
            bounds: CGRect(x: 1512, y: -458, width: 2560, height: 1440)
        )
        XCTAssertTrue(FullScreenFrontmostDetector.evaluateWindowList([fullExternalWindow], snapshot: snapshot))

        // True full-screen 1512x982 window on the laptop display returns true.
        let fullLaptopWindow = FullScreenWindowDescriptor(
            layer: 0,
            ownerPID: 200,
            alpha: 1.0,
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        XCTAssertTrue(FullScreenFrontmostDetector.evaluateWindowList([fullLaptopWindow], snapshot: snapshot))
    }

    func testEvaluateFrontmostWindowDisplayIDSelectsNormalLayerThenElevatedFallback() {
        let dualScreens = [Self.sampleScreen, Self.externalScreen]
        let snapshot = makeSnapshot(screens: dualScreens, targetPID: 200)

        let normalOnExternal = FullScreenWindowDescriptor(
            layer: 0,
            ownerPID: 200,
            alpha: 1.0,
            bounds: CGRect(x: 1650, y: -200, width: 1000, height: 700)
        )
        let elevatedOnLaptop = FullScreenWindowDescriptor(
            layer: 25,
            ownerPID: 200,
            alpha: 1.0,
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982)
        )
        // Pass 1 prefers normal-layer windows even if an elevated window appears earlier.
        XCTAssertEqual(
            FullScreenFrontmostDetector.evaluateFrontmostWindowDisplayID(
                [elevatedOnLaptop, normalOnExternal],
                snapshot: snapshot
            ),
            Self.externalScreen.displayID
        )

        // Pass 2 falls back to elevated-layer windows >= 200x200 when no normal-layer window exists.
        XCTAssertEqual(
            FullScreenFrontmostDetector.evaluateFrontmostWindowDisplayID(
                [elevatedOnLaptop],
                snapshot: snapshot
            ),
            Self.sampleScreen.displayID
        )
    }

    func testLiveProbeExecutorRunsOffMainThread() {
        let exp = expectation(description: "probe completes on background thread")
        let ranOffMain = LockedFlag()

        FullScreenFrontmostProbeCoordinator.liveProbeExecutor(makeSnapshot(targetPID: 999_999)) { _ in
            ranOffMain.set(!Thread.isMainThread)
            exp.fulfill()
        }

        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(ranOffMain.get(), "CGWindowListCopyWindowInfo probe must never execute on the main thread")
    }

    // MARK: - Probe Coordinator Coalescing, Caching, & Cancellation

    func testCoordinatorCoalescesSameTickObserversIntoSingleProbe() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        var now: TimeInterval = 100.0
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { now },
            cacheTTL: 0.25,
            coalesceWindow: 0.05
        )

        var results: [Bool] = []
        let e1 = coordinator.evaluate(waiterID: UUID(), forceRefresh: true) {
            if case .resolved(let r) = $0 { results.append(r.isFullScreenAppOnTop) }
        }
        now += 0.01
        let e2 = coordinator.evaluate(waiterID: UUID(), forceRefresh: true) {
            if case .resolved(let r) = $0 { results.append(r.isFullScreenAppOnTop) }
        }
        now += 0.01
        let e3 = coordinator.evaluate(waiterID: UUID(), forceRefresh: true) {
            if case .resolved(let r) = $0 { results.append(r.isFullScreenAppOnTop) }
        }

        XCTAssertEqual(e1, .pending(lastKnown: false))
        XCTAssertEqual(e2, .pending(lastKnown: false))
        XCTAssertEqual(e3, .pending(lastKnown: false))
        XCTAssertEqual(driver.callCount, 1, "Observers firing in the same tick must share one probe")

        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()

        XCTAssertEqual(results, [true, true, true])
    }

    func testCoordinatorSingleFlightLatestWinsDuringBurst() async {
        let driver = ProbeDriver()
        var currentSnapshot = makeSnapshot(targetPID: 201)
        let now: TimeInterval = 100.0
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(currentSnapshot) },
            probeExecutor: driver.executor,
            clock: { now }
        )

        let waiterID = UUID()
        var outcomes: [Bool] = []

        _ = coordinator.evaluate(waiterID: waiterID, forceRefresh: true) {
            if case .resolved(let r) = $0 { outcomes.append(r.isFullScreenAppOnTop) }
        }
        XCTAssertEqual(driver.callCount, 1)

        // Rapid bursts while first probe is stuck in WindowServer IPC.
        for pid: pid_t in [202, 203, 204, 205] {
            currentSnapshot = makeSnapshot(targetPID: pid)
            _ = coordinator.evaluate(waiterID: waiterID, forceRefresh: true) {
                if case .resolved(let r) = $0 { outcomes.append(r.isFullScreenAppOnTop) }
            }
        }
        XCTAssertEqual(driver.callCount, 1, "Must keep single-flight while first probe is still running")

        // Stale first probe finishes — waiter must NOT receive its stale result,
        // and only ONE trailing probe for PID 205 should be launched.
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()

        XCTAssertTrue(outcomes.isEmpty, "Superseded probe result must not be delivered to waiter")
        XCTAssertEqual(driver.callCount, 2)
        XCTAssertEqual(driver.recordedSnapshots.last?.targetPID, 205)

        driver.finishCall(at: 1, isFullScreen: false)
        await drainMainActorTasks()

        XCTAssertEqual(outcomes, [false])
    }

    func testCoordinatorCacheRespectsTTLAndForceRefresh() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        var now: TimeInterval = 50.0
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { now },
            cacheTTL: 0.25
        )

        let waiterID = UUID()
        _ = coordinator.evaluate(waiterID: waiterID, forceRefresh: false) { _ in }
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()
        XCTAssertEqual(driver.callCount, 1)

        // Within TTL and non-forceRefresh: resolves synchronously from cache.
        now += 0.10
        let cachedEval = coordinator.evaluate(waiterID: waiterID, forceRefresh: false) { _ in
            XCTFail("Cached evaluation must not invoke async callback")
        }
        XCTAssertEqual(cachedEval, .resolved(true))
        XCTAssertEqual(driver.callCount, 1)

        // forceRefresh bypasses cache even within TTL (same-app borderless fullscreen toggle).
        let forcedEval = coordinator.evaluate(waiterID: waiterID, forceRefresh: true) { _ in }
        XCTAssertEqual(forcedEval, .pending(lastKnown: true))
        XCTAssertEqual(driver.callCount, 2)
        driver.finishCall(at: 1, isFullScreen: false)
        await drainMainActorTasks()

        // After TTL expires, non-forceRefresh triggers a new probe.
        now += 0.30
        let expiredEval = coordinator.evaluate(waiterID: waiterID, forceRefresh: false) { _ in }
        XCTAssertEqual(expiredEval, .pending(lastKnown: false))
        XCTAssertEqual(driver.callCount, 3)
    }

    func testForcedRefreshIsNotCancelledBySubsequentNonForcedCacheRead() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        var now: TimeInterval = 50.0
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { now },
            cacheTTL: 0.25,
            coalesceWindow: 0.05
        )

        var policy: NSApplication.ActivationPolicy = .regular
        var repositionCount = 0
        let controller = FullScreenActivationPolicyController(
            probeCoordinator: coordinator,
            showInDock: { true },
            isParkedInMenuBar: { false },
            isAppActive: { false },
            currentPolicy: { policy },
            applyPolicy: { desired, _ in
                guard policy != desired else { return false }
                policy = desired
                return true
            },
            repositionIndicators: { repositionCount += 1 }
        )

        // Populate cache with false (desktop Space).
        controller.sync(repositionIfChanged: false, preserveKeyWindow: false, forceRefresh: false)
        driver.finishCall(at: 0, isFullScreen: false)
        await drainMainActorTasks()
        XCTAssertEqual(policy, .regular)

        // 100ms later (still within 250ms TTL), Space transition triggers a forced refresh
        // for the same PID (e.g. borderless full-screen toggle inside same app).
        now += 0.10
        controller.sync(repositionIfChanged: true, preserveKeyWindow: false, forceRefresh: true)
        XCTAssertEqual(driver.callCount, 2)

        // Before the forced probe finishes, beforeOverlayPresentation calls sync(forceRefresh: false).
        // This must NOT cancel the forced refresh or drop pendingAsyncReposition.
        now += 0.01
        controller.sync(
            repositionIfChanged: false,
            preserveKeyWindow: false,
            forceRefresh: false,
            repositionOnAsyncTransition: true
        )
        XCTAssertEqual(driver.callCount, 2)

        driver.finishCall(at: 1, isFullScreen: true)
        await drainMainActorTasks()

        XCTAssertEqual(policy, .accessory)
        XCTAssertEqual(repositionCount, 1)
    }

    func testCrossConsumerFastPathSupersedesOtherConsumerSlowProbe() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        var fastResult: FullScreenFrontmostFastResult = .needsWindowListProbe(snapshot)
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { fastResult },
            probeExecutor: driver.executor,
            clock: { 10.0 }
        )

        let consumerA = UUID()
        let consumerB = UUID()
        var consumerAValues: [Bool] = []

        // Consumer A starts a slow desktop probe.
        _ = coordinator.evaluate(waiterID: consumerA, forceRefresh: true) { outcome in
            if case .resolved(let result) = outcome {
                consumerAValues.append(result.isFullScreenAppOnTop)
            }
        }
        XCTAssertEqual(driver.callCount, 1)

        // Before consumer A's probe completes, consumer B observes native full-screen (.resolved(true)).
        fastResult = .resolved(true)
        let fastEval = coordinator.evaluate(waiterID: consumerB, forceRefresh: true) { _ in }
        XCTAssertEqual(fastEval, .resolved(true))
        await drainMainActorTasks()

        // Consumer A receives the authoritative fast-path true instead of waiting on obsolete probe 0.
        XCTAssertEqual(consumerAValues, [true])

        // Obsolete probe 0 completes with false — must NOT deliver stale false to consumer A
        // or overwrite lastKnownValue.
        driver.finishCall(at: 0, isFullScreen: false)
        await drainMainActorTasks()
        XCTAssertEqual(consumerAValues, [true])

        fastResult = .needsWindowListProbe(snapshot)
        let nextEval = coordinator.evaluate(waiterID: UUID(), forceRefresh: false) { _ in }
        XCTAssertEqual(nextEval, .pending(lastKnown: true))
    }

    func testFullScreenRequestWithinCoalesceWindowAfterFastPathDoesNotAttachToSupersededGeneration() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        var fastResult: FullScreenFrontmostFastResult = .needsWindowListProbe(snapshot)
        var now: TimeInterval = 10.0
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { fastResult },
            probeExecutor: driver.executor,
            clock: { now },
            cacheTTL: 0.25,
            coalesceWindow: 0.05
        )

        let consumerA = UUID()
        let consumerB = UUID()
        let consumerC = UUID()

        // 1. Slow probe (gen 1) starts for snapshot.
        _ = coordinator.evaluate(waiterID: consumerA, forceRefresh: true) { _ in }
        XCTAssertEqual(driver.callCount, 1)

        // 2. Native full-screen fast path supersedes gen 1 (sets floor to gen 2).
        fastResult = .resolved(true)
        XCTAssertEqual(coordinator.evaluate(waiterID: consumerB, forceRefresh: true) { _ in }, .resolved(true))
        await drainMainActorTasks()

        // 3. Within the 50ms coalesce window, before gen 1 completes, consumer C requests
        //    the same snapshot again (e.g. immediately exiting native full-screen).
        //    Must NOT attach to obsolete gen 1; must queue a fresh generation.
        now += 0.01
        fastResult = .needsWindowListProbe(snapshot)
        var consumerCValues: [Bool] = []
        let evalC = coordinator.evaluate(waiterID: consumerC, forceRefresh: true) { outcome in
            if case .resolved(let result) = outcome {
                consumerCValues.append(result.isFullScreenAppOnTop)
            }
        }
        XCTAssertEqual(evalC, .pending(lastKnown: true))
        XCTAssertEqual(driver.callCount, 1)

        // 4. Obsolete gen 1 finishes -> must launch fresh probe (gen 3) for consumer C without losing callback.
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()
        XCTAssertTrue(consumerCValues.isEmpty)
        XCTAssertEqual(driver.callCount, 2)

        // 5. Fresh probe (gen 3) finishes with false -> consumer C receives false.
        driver.finishCall(at: 1, isFullScreen: false)
        await drainMainActorTasks()
        XCTAssertEqual(consumerCValues, [false])
    }

    func testNonBlockingProviderNotifiesOnceOnChangeWithoutInfiniteLoop() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { 10.0 }
        )

        var provider: (() -> Bool)!
        var observedValues: [Bool] = []
        provider = FullScreenFrontmostDetector.makeNonBlockingProvider(coordinator: coordinator) {
            // Re-invoking provider inside onChange (as GlassCircleController.refreshFullscreenVisibility does)
            // must return the resolved value immediately without scheduling another probe.
            observedValues.append(provider())
        }

        // Initial synchronous call returns immediate non-blocking value (false) and schedules 1 probe.
        XCTAssertFalse(provider())
        XCTAssertEqual(driver.callCount, 1)

        // Background probe discovers borderless fullscreen app (true).
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()

        XCTAssertEqual(observedValues, [true])
        XCTAssertEqual(driver.callCount, 1, "Re-reading provider inside onChange must not schedule another probe")
    }

    func testNonBlockingFrontmostWindowDisplayIDUsesCacheAndNotifiesOnAsyncDisplayChange() async {
        let driver = ProbeDriver()
        let dualScreens = [Self.sampleScreen, Self.externalScreen]
        let safari = FullScreenFrontmostApp(processIdentifier: 200, bundleIdentifier: "com.apple.Safari")
        var now: TimeInterval = 200.0
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(self.makeSnapshot(screens: dualScreens, targetPID: 200)) },
            probeExecutor: driver.executor,
            clock: { now },
            cacheTTL: 0.25,
            coalesceWindow: 0.05
        )

        var resolvedDisplayAfterNotify: [CGDirectDisplayID?] = []
        // First lookup on multi-display returns nil synchronously (no blocking IPC) and schedules 1 probe.
        let immediate = coordinator.nonBlockingFrontmostWindowDisplayID(
            forFrontmostApp: safari,
            screens: dualScreens,
            ownPID: Self.ownPID,
            ownBundleIdentifier: Self.ownBundleID
        ) {
            // Inside the notification, re-querying hits the freshly populated cache with 0 extra probes.
            let cached = coordinator.nonBlockingFrontmostWindowDisplayID(
                forFrontmostApp: safari,
                screens: dualScreens,
                ownPID: Self.ownPID,
                ownBundleIdentifier: Self.ownBundleID,
                onDisplayResolved: { XCTFail("Cache hit must not schedule another display notification") }
            )
            resolvedDisplayAfterNotify.append(cached)
        }
        XCTAssertNil(immediate)
        XCTAssertEqual(driver.callCount, 1)

        // Same-tick full-screen observer shares the exact same in-flight probe.
        now += 0.01
        var fullScreenNotified = false
        _ = coordinator.evaluate(waiterID: UUID(), forceRefresh: true) { outcome in
            if case .resolved(let result) = outcome {
                fullScreenNotified = !result.isFullScreenAppOnTop
            }
        }
        XCTAssertEqual(driver.callCount, 1, "Display lookup and full-screen observer must share one probe")

        driver.finishCall(at: 0, isFullScreen: false, frontmostDisplayID: Self.externalScreen.displayID)
        await drainMainActorTasks()

        XCTAssertTrue(fullScreenNotified)
        XCTAssertEqual(resolvedDisplayAfterNotify, [Self.externalScreen.displayID])
        XCTAssertEqual(driver.callCount, 1)
    }

    // MARK: - FullScreenActivationPolicyController

    func testActivationPolicyControllerSkipsWindowListProbeWhenDockOffOrParkedOrActive() {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { 10.0 }
        )

        var showInDock = false
        var parked = false
        var appActive = false
        var policy: NSApplication.ActivationPolicy = .regular
        var appliedPolicies: [NSApplication.ActivationPolicy] = []

        let controller = FullScreenActivationPolicyController(
            probeCoordinator: coordinator,
            showInDock: { showInDock },
            isParkedInMenuBar: { parked },
            isAppActive: { appActive },
            currentPolicy: { policy },
            applyPolicy: { desired, _ in
                guard policy != desired else { return false }
                policy = desired
                appliedPolicies.append(desired)
                return true
            },
            repositionIndicators: {}
        )

        // Dock disabled -> accessory with zero probes.
        controller.sync(repositionIfChanged: true, preserveKeyWindow: false, forceRefresh: true)
        XCTAssertEqual(policy, .accessory)
        XCTAssertEqual(driver.callCount, 0)

        // Dock enabled, parked in menu bar -> accessory with zero probes.
        showInDock = true
        parked = true
        controller.sync(repositionIfChanged: true, preserveKeyWindow: false, forceRefresh: true)
        XCTAssertEqual(policy, .accessory)
        XCTAssertEqual(driver.callCount, 0)

        // Dock enabled, unparked, app active -> regular with zero probes.
        parked = false
        appActive = true
        controller.sync(repositionIfChanged: true, preserveKeyWindow: true, forceRefresh: true)
        XCTAssertEqual(policy, .regular)
        XCTAssertEqual(driver.callCount, 0)
        XCTAssertEqual(appliedPolicies, [.accessory, .regular])
    }

    func testActivationPolicyControllerTransitionsOffMainAndRepositionsOnBorderlessFullScreen() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { 10.0 }
        )

        var policy: NSApplication.ActivationPolicy = .regular
        var repositionCount = 0

        let controller = FullScreenActivationPolicyController(
            probeCoordinator: coordinator,
            showInDock: { true },
            isParkedInMenuBar: { false },
            isAppActive: { false },
            currentPolicy: { policy },
            applyPolicy: { desired, _ in
                guard policy != desired else { return false }
                policy = desired
                return true
            },
            repositionIndicators: { repositionCount += 1 }
        )

        // Mimics beforeOverlayPresentation: no sync reposition, async reposition enabled.
        controller.sync(
            repositionIfChanged: false,
            preserveKeyWindow: false,
            forceRefresh: false,
            repositionOnAsyncTransition: true
        )
        XCTAssertEqual(policy, .regular)
        XCTAssertEqual(repositionCount, 0)
        XCTAssertEqual(driver.callCount, 1)

        // Off-main probe resolves true -> transitions to .accessory and repositions indicators.
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()

        XCTAssertEqual(policy, .accessory)
        XCTAssertEqual(repositionCount, 1)
    }

    func testActivationPolicyControllerIgnoresStaleProbeAfterAppBecomesActive() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { 10.0 }
        )

        var appActive = false
        var policy: NSApplication.ActivationPolicy = .regular
        var repositionCount = 0

        let controller = FullScreenActivationPolicyController(
            probeCoordinator: coordinator,
            showInDock: { true },
            isParkedInMenuBar: { false },
            isAppActive: { appActive },
            currentPolicy: { policy },
            applyPolicy: { desired, _ in
                guard policy != desired else { return false }
                policy = desired
                return true
            },
            repositionIndicators: { repositionCount += 1 }
        )

        controller.sync(repositionIfChanged: true, preserveKeyWindow: false, forceRefresh: true)
        XCTAssertEqual(driver.callCount, 1)

        // User activates Resonant before the slow WindowServer probe returns.
        appActive = true
        controller.sync(repositionIfChanged: false, preserveKeyWindow: true, forceRefresh: false)
        XCTAssertEqual(policy, .regular)

        // Slow probe completes with true — must be ignored so Resonant stays .regular.
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()

        XCTAssertEqual(policy, .regular)
        XCTAssertEqual(repositionCount, 0)
    }

    func testActivationPolicyControllerPreservesLastKnownStateWhenProbeUnavailable() async {
        let driver = ProbeDriver()
        let snapshot = makeSnapshot(targetPID: 200)
        let coordinator = FullScreenFrontmostProbeCoordinator(
            fastPathEvaluator: { .needsWindowListProbe(snapshot) },
            probeExecutor: driver.executor,
            clock: { 10.0 }
        )

        var policy: NSApplication.ActivationPolicy = .regular
        let controller = FullScreenActivationPolicyController(
            probeCoordinator: coordinator,
            showInDock: { true },
            isParkedInMenuBar: { false },
            isAppActive: { false },
            currentPolicy: { policy },
            applyPolicy: { desired, _ in
                guard policy != desired else { return false }
                policy = desired
                return true
            },
            repositionIndicators: {}
        )

        controller.sync(repositionIfChanged: true, preserveKeyWindow: false, forceRefresh: true)
        driver.finishCall(at: 0, isFullScreen: true)
        await drainMainActorTasks()
        XCTAssertEqual(policy, .accessory)

        // Next probe returns .unavailable -> preserve .accessory instead of flapping to .regular.
        controller.sync(repositionIfChanged: true, preserveKeyWindow: false, forceRefresh: true)
        driver.finishCall(at: 1, with: .unavailable)
        await drainMainActorTasks()
        XCTAssertEqual(policy, .accessory)
    }
}
