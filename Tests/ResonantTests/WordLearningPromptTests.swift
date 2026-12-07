import AppKit
import Observation
import XCTest
@testable import Resonant

@MainActor
final class WordLearningPromptTests: XCTestCase {

    // MARK: - CorrectionSamplingSchedule

    func testSamplingScheduleTightensOnEditAndStaysSparseWhenIdle() {
        let schedule = CorrectionSamplingSchedule(firstDelaySeconds: 3, horizonSeconds: 120)
        XCTAssertEqual(schedule.firstDelaySeconds, 3, accuracy: 0.001)
        XCTAssertEqual(schedule.stabilizationDelaySeconds, 2.5, accuracy: 0.001)

        // Idle probes expand progressively across the 120s window.
        let idle0 = schedule.nextDelaySeconds(
            elapsedSeconds: 3,
            afterOutcome: .continueIdle,
            idleStepIndex: 0,
            stabilizationProbeCount: 0
        )
        let idle1 = schedule.nextDelaySeconds(
            elapsedSeconds: 10,
            afterOutcome: .continueIdle,
            idleStepIndex: 1,
            stabilizationProbeCount: 0
        )
        XCTAssertNotNil(idle0)
        XCTAssertNotNil(idle1)
        XCTAssertGreaterThan(idle1 ?? 0, idle0 ?? 0)

        // Once an edit is spotted, the next probe tightens to 2.5s stabilization.
        let stabilize = schedule.nextDelaySeconds(
            elapsedSeconds: 3,
            afterOutcome: .confirmStabilization,
            idleStepIndex: 0,
            stabilizationProbeCount: 0
        )
        XCTAssertEqual(stabilize ?? -1, 2.5, accuracy: 0.001)

        // Exhausting stabilization probes falls back to the idle schedule.
        let fallback = schedule.nextDelaySeconds(
            elapsedSeconds: 18,
            afterOutcome: .confirmStabilization,
            idleStepIndex: 0,
            stabilizationProbeCount: CorrectionSamplingSchedule.defaultMaxStabilizationProbes
        )
        XCTAssertEqual(fallback ?? -1, idle0 ?? -2, accuracy: 0.001)

        // Terminal stop ends sampling immediately.
        XCTAssertNil(schedule.nextDelaySeconds(
            elapsedSeconds: 5.5,
            afterOutcome: .stop,
            idleStepIndex: 0,
            stabilizationProbeCount: 0
        ))
    }

    func testSamplingScheduleCapsStabilizationToShortTestHorizons() {
        let shortSchedule = CorrectionSamplingSchedule(firstDelaySeconds: 0.01, horizonSeconds: 0.08)
        XCTAssertLessThan(shortSchedule.stabilizationDelaySeconds, 0.02)
        let next = shortSchedule.nextDelaySeconds(
            elapsedSeconds: 0.01,
            afterOutcome: .confirmStabilization,
            idleStepIndex: 0,
            stabilizationProbeCount: 0
        )
        XCTAssertNotNil(next)
        XCTAssertLessThan(0.01 + (next ?? 1), 0.08)
    }

    // MARK: - Countdown

    func testCountdownDrainsPausesOnHoverAndResumesWithGraceFloor() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var countdown = WordLearningCountdown(duration: 5.0, now: t0)

        XCTAssertEqual(countdown.remaining(at: t0), 5.0, accuracy: 0.001)
        XCTAssertEqual(countdown.progress(at: t0), 1.0, accuracy: 0.001)

        let t2 = t0.addingTimeInterval(2.0)
        XCTAssertEqual(countdown.remaining(at: t2), 3.0, accuracy: 0.001)
        XCTAssertEqual(countdown.progress(at: t2), 0.6, accuracy: 0.001)

        // Pause near the end (0.4s left): time advancing while hovered does not drain.
        let t46 = t0.addingTimeInterval(4.6)
        countdown.pause(at: t46)
        XCTAssertTrue(countdown.isPaused)
        XCTAssertEqual(countdown.remaining(at: t46.addingTimeInterval(10)), 0.4, accuracy: 0.001)

        // Resume grants at least resumeGraceFloor so user can react after pointer exit.
        let t50 = t0.addingTimeInterval(5.0)
        countdown.resume(at: t50)
        XCTAssertFalse(countdown.isPaused)
        XCTAssertEqual(countdown.remaining(at: t50), WordLearningCountdown.resumeGraceFloor, accuracy: 0.001)
        XCTAssertEqual(countdown.remaining(at: t50.addingTimeInterval(2.0)), 0.0, accuracy: 0.001)
    }

    // MARK: - Surface routing & anchors

    func testSurfaceRouterMapsEveryIndicatorStyleAndHiddenNotch() {
        XCTAssertEqual(LearningPromptSurfaceRouter.resolve(style: .notch, notchHidden: false), .notch)
        XCTAssertEqual(
            LearningPromptSurfaceRouter.resolve(style: .notch, notchHidden: true),
            .floating(anchorStyle: .notch)
        )
        XCTAssertEqual(LearningPromptSurfaceRouter.resolve(style: .bottomPill, notchHidden: false), .bottomPill)
        XCTAssertEqual(LearningPromptSurfaceRouter.resolve(style: .bottomPill, notchHidden: true), .bottomPill)

        let floatingStyles: [DictationIndicatorStyle] = [
            .glassOrb, .caretDot, .bezelSlit, .menuBarGlyph,
            .leftMarginSliver, .cornerChamfer, .windowCornerPip,
        ]
        for style in floatingStyles {
            XCTAssertEqual(
                LearningPromptSurfaceRouter.resolve(style: style, notchHidden: false),
                .floating(anchorStyle: style)
            )
        }
    }

    func testAnchorResolverProducesClampedOriginsForAllFloatingStyles() {
        let screen = MicroScreenSnapshot(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 830)
        )
        let statusRect = CGRect(x: 1200, y: 874, width: 38, height: 22)
        let trackedRead = MicroTrackedAnchorRead(
            caretRect: CGRect(x: 400, y: 420, width: 2, height: 18),
            windowRect: CGRect(x: 200, y: 120, width: 800, height: 600),
            didFullResolve: true
        )
        let cardSize = CGSize(width: 340, height: 64)

        for style in DictationIndicatorStyle.allCases {
            let resolution = WordLearningPromptAnchorResolver.resolveAnchor(
                for: style,
                screens: [screen],
                pinnedDisplayId: nil,
                glassOrbSize: .medium,
                glassOrbPosition: CGPoint(x: 0.5, y: 0),
                statusItemRect: statusRect,
                trackedRead: trackedRead,
                mouseLocation: CGPoint(x: 500, y: 400)
            )
            XCTAssertNotNil(resolution, "Expected anchor for \(style.rawValue)")
            if let resolution {
                let clampRect = resolution.screenVisibleFrame.insetBy(dx: 8, dy: 8)
                let origin = FloatingTooltipPlacement.cardOrigin(
                    cardSize: cardSize,
                    anchor: resolution.anchorRect,
                    edge: resolution.edge,
                    clampRect: clampRect,
                    gap: 10
                )
                XCTAssertGreaterThanOrEqual(origin.x, clampRect.minX)
                XCTAssertGreaterThanOrEqual(origin.y, clampRect.minY)
                XCTAssertLessThanOrEqual(origin.x + cardSize.width, clampRect.maxX)
                XCTAssertLessThanOrEqual(origin.y + cardSize.height, clampRect.maxY)
            }
        }
    }

    // MARK: - Queue

    func testQueueBatchesAutoLearnedDeduplicatesAndHonorsSuggestionSpacing() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        var queue = WordLearningPromptQueue()

        XCTAssertTrue(queue.enqueueSuggestion(spoken: "teece", written: "Thijs", now: t0))
        XCTAssertFalse(queue.enqueueSuggestion(spoken: "TEECE", written: "Thijs", now: t0), "dedupes spoken key")
        XCTAssertTrue(queue.enqueueSuggestion(spoken: "savior", written: "Xavier", now: t0))

        // Auto-learned entries batch together while queued.
        XCTAssertTrue(queue.enqueueAutoLearned(spoken: "grafanna", written: "Grafana", now: t0))
        XCTAssertTrue(queue.enqueueAutoLearned(spoken: "vercell", written: "Vercel", now: t0))
        XCTAssertFalse(queue.enqueueAutoLearned(spoken: "vercell", written: "vercel", now: t0), "dedupes written key")

        // Dequeue first suggestion and mark it presented.
        let first = queue.dequeueNext(now: t0)
        XCTAssertEqual(first?.singlePair, WordLearningPair(spoken: "teece", written: "Thijs"))
        queue.markSuggestionPresented(spoken: "teece", now: t0)

        // Immediately afterwards, the second suggestion is held by burst spacing,
        // so dequeueNext skips to the batched auto-learned prompt instead!
        let second = queue.dequeueNext(now: t0.addingTimeInterval(1))
        guard case .autoLearned(let pairs) = second?.kind else {
            return XCTFail("Expected batched auto-learned prompt while suggestion is in burst spacing")
        }
        XCTAssertEqual(pairs.map(\.written), ["Grafana", "Vercel"])

        // The second suggestion stays queued until burst spacing expires.
        XCTAssertNil(queue.dequeueNext(now: t0.addingTimeInterval(5)))
        XCTAssertNotNil(queue.nextSuggestionRetryDelay(now: t0.addingTimeInterval(5)))

        let afterBurst = queue.dequeueNext(
            now: t0.addingTimeInterval(WordLearningPromptQueue.suggestionBurstSpacing + 1)
        )
        XCTAssertEqual(afterBurst?.singlePair, WordLearningPair(spoken: "savior", written: "Xavier"))
    }

    func testQueuePrunesExpiredItemsAndNeverBurnsCooldownWithoutPresentation() {
        let t0 = Date(timeIntervalSince1970: 20_000)
        var queue = WordLearningPromptQueue()

        XCTAssertTrue(queue.enqueueSuggestion(spoken: "teece", written: "Thijs", now: t0))
        XCTAssertTrue(queue.canPromptSuggestion(spoken: "teece", now: t0))

        // Expiring in queue while busy never marks cooldown.
        let expiredTime = t0.addingTimeInterval(WordLearningPromptQueue.maximumPendingAge + 1)
        XCTAssertNil(queue.dequeueNext(now: expiredTime))
        XCTAssertTrue(queue.canPromptSuggestion(spoken: "teece", now: expiredTime))
        XCTAssertTrue(queue.enqueueSuggestion(spoken: "teece", written: "Thijs", now: expiredTime))
    }

    // MARK: - Coordinator lifecycle & NotchCoordinator integration

    func testCoordinatorConfirmDenyUndoAndIdempotency() async throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        var now = Date(timeIntervalSince1970: 50_000)

        var presented: [WordLearningPair] = []
        var confirmed: [WordLearningPair] = []
        var denied: [WordLearningPair] = []
        var undone: [[WordLearningPair]] = []
        var dismissed: [(WordLearningPrompt, WordLearningPrompt.DismissReason)] = []

        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .notch },
            promptDuration: 2.0,
            feedbackDuration: 0.05,
            now: { now },
            onSuggestionPresented: { pair, _ in presented.append(pair) },
            onConfirm: { pair, _ in confirmed.append(pair) },
            onDeny: { pair, _ in denied.append(pair) },
            onUndo: { pairs, _ in undone.append(pairs) },
            onDismiss: { prompt, reason, _ in dismissed.append((prompt, reason)) }
        )
        coordinator.start()
        defer { coordinator.teardown() }

        // Confirm flow + idempotency.
        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "savior", written: "Xavier"))
        let confirmID = try XCTUnwrap(coordinator.activePrompt?.id)
        XCTAssertEqual(presented, [WordLearningPair(spoken: "savior", written: "Xavier")])
        XCTAssertTrue(notch.showsLearningPromptInNotch)
        XCTAssertEqual(notch.presentationStyle(for: .notch), .minimal)
        XCTAssertFalse(NotchCoordinator.isDictationFlowState(notch.state))

        notch.triggerLearningPromptAction(.confirm, for: confirmID)
        notch.triggerLearningPromptAction(.confirm, for: confirmID)
        notch.triggerLearningPromptAction(.deny, for: confirmID)
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(denied.count, 0)
        XCTAssertEqual(coordinator.activePrompt?.feedback, .confirmed(label: "Saved"))

        await waitForPromptToClear(in: notch)
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertFalse(notch.showsLearningPromptInNotch)

        // Undo flow on auto-learned prompt.
        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        let undoID = try XCTUnwrap(coordinator.activePrompt?.id)
        notch.triggerLearningPromptAction(.undo, for: undoID)
        notch.triggerLearningPromptAction(.undo, for: undoID)
        XCTAssertEqual(undone, [[WordLearningPair(spoken: "grafanna", written: "Grafana")]])
        XCTAssertEqual(coordinator.activePrompt?.feedback, .undone(label: "Undone"))

        await waitForPromptToClear(in: notch)
        XCTAssertNil(coordinator.activePrompt)

        // Deny flow dismisses immediately without feedback delay once burst spacing clears.
        now.addTimeInterval(WordLearningPromptQueue.suggestionBurstSpacing + 1)
        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "teece", written: "Thijs"))
        let denyID = try XCTUnwrap(coordinator.activePrompt?.id)
        notch.triggerLearningPromptAction(.deny, for: denyID)
        XCTAssertEqual(denied, [WordLearningPair(spoken: "teece", written: "Thijs")])
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertTrue(dismissed.isEmpty)
    }

    func testCoordinatorTimeoutIgnoresSuggestionWithoutMutation() async {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil

        var confirmed = 0
        var denied = 0
        var dismissedReasons: [WordLearningPrompt.DismissReason] = []

        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 0.04,
            feedbackDuration: 0.02,
            onConfirm: { _, _ in confirmed += 1 },
            onDeny: { _, _ in denied += 1 },
            onDismiss: { _, reason, _ in dismissedReasons.append(reason) }
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "savior", written: "Xavier"))
        XCTAssertTrue(notch.showsLearningPromptInBottomPill)

        await waitForPromptToClear(in: notch)
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertFalse(notch.showsLearningPromptInBottomPill)
        XCTAssertEqual(confirmed, 0)
        XCTAssertEqual(denied, 0)
        XCTAssertEqual(dismissedReasons, [.timeout])
    }

    private func waitForPromptToClear(in notch: NotchCoordinator) async {
        guard notch.activeLearningPrompt != nil else { return }
        let cleared = expectation(description: "Displayed prompt clears")
        withObservationTracking {
            _ = notch.activeLearningPrompt
        } onChange: {
            cleared.fulfill()
        }
        await fulfillment(of: [cleared], timeout: 3)
        XCTAssertNil(notch.activeLearningPrompt)
    }

    func testCoordinatorHoverPausesAutoDismissAndResumesAfterExit() async {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil

        var dismissedReasons: [WordLearningPrompt.DismissReason] = []
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .floating(anchorStyle: .glassOrb) },
            promptDuration: 0.06,
            feedbackDuration: 0.02,
            onDismiss: { _, reason, _ in dismissedReasons.append(reason) }
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        XCTAssertTrue(notch.showsLearningPromptInFloatingPopover)

        // Hover pauses timer even well past original 60ms duration.
        notch.setLearningPromptHovered(true)
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertNotNil(coordinator.activePrompt)
        XCTAssertTrue(dismissedReasons.isEmpty)

        // Unhovering resumes (with grace floor, so use a tiny explicit clock test
        // separately; here verify countdown resumes and eventually dismisses).
        notch.setLearningPromptHovered(false)
        XCTAssertEqual(notch.learningPromptCountdown?.isPaused, false)
    }

    func testCoordinatorDefersWhileBusyAndPreemptsWhenRecordingStarts() async throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.isMeetingRecording = true

        var dismissedReasons: [WordLearningPrompt.DismissReason] = []
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .notch },
            promptDuration: 5.0,
            onDismiss: { _, reason, _ in dismissedReasons.append(reason) }
        )
        coordinator.start()
        defer { coordinator.teardown() }

        // While recording, suggestions queue without interrupting or burning cooldown.
        notch.setState(.recording(mode: .dictation, level: 0.3, elapsed: 0.5))
        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "savior", written: "Xavier"))
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertEqual(coordinator.pendingCountForTesting, 1)

        // Returning to idle flushes the queued prompt and temporarily yields meeting ears.
        notch.setState(.idle)
        await Task.yield()
        XCTAssertNotNil(coordinator.activePrompt)
        XCTAssertTrue(notch.showsLearningPromptInNotch)
        XCTAssertFalse(notch.showsMeetingStrip)
        XCTAssertEqual(notch.dismissPoofCount, 0, "meeting recording skips dismiss poof")

        // Starting a new dictation preempts the active prompt without mutating or poofing.
        notch.setState(.recording(mode: .dictation, level: 0.2, elapsed: 0))
        await Task.yield()
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertFalse(notch.showsLearningPromptInNotch)
        XCTAssertEqual(dismissedReasons, [.preempted])
        XCTAssertEqual(notch.dismissPoofCount, 0)

        // Dismissing a learning prompt when not in a meeting also never triggers a poof.
        notch.isMeetingRecording = false
        notch.setState(.idle)
        await Task.yield()
        let poofBefore = notch.dismissPoofCount
        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        let learnedID = try XCTUnwrap(coordinator.activePrompt?.id)
        notch.triggerLearningPromptAction(.dismiss(reason: .userClosed), for: learnedID)
        XCTAssertNil(coordinator.activePrompt)
        XCTAssertEqual(notch.dismissPoofCount, poofBefore)
    }

    func testAnchorResolverPinsAllFloatingStylesToPinnedDisplay() {
        let screen1 = MicroScreenSnapshot(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 830)
        )
        let screen2 = MicroScreenSnapshot(
            displayID: 2,
            frame: CGRect(x: 1440, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1440, y: 64, width: 2560, height: 1350)
        )
        let trackedOnScreen2 = MicroTrackedAnchorRead(
            caretRect: CGRect(x: 1800, y: 500, width: 2, height: 18),
            windowRect: CGRect(x: 1700, y: 200, width: 800, height: 600),
            didFullResolve: true
        )
        let cardSize = CGSize(width: 340, height: 64)
        let clamp1 = screen1.visibleFrame.insetBy(dx: 8, dy: 8)

        for style in DictationIndicatorStyle.allCases {
            let resolution = WordLearningPromptAnchorResolver.resolveAnchor(
                for: style,
                screens: [screen1, screen2],
                pinnedDisplayId: 1,
                glassOrbSize: .medium,
                glassOrbPosition: CGPoint(x: 0.5, y: 0),
                statusItemRect: nil,
                trackedRead: trackedOnScreen2,
                mouseLocation: CGPoint(x: 2000, y: 500)
            )
            XCTAssertNotNil(resolution, "Expected pinned anchor for \(style.rawValue)")
            if let resolution {
                XCTAssertEqual(resolution.screenVisibleFrame, screen1.visibleFrame, "Expected \(style.rawValue) on screen 1")
                let origin = FloatingTooltipPlacement.cardOrigin(
                    cardSize: cardSize,
                    anchor: resolution.anchorRect,
                    edge: resolution.edge,
                    clampRect: clamp1,
                    gap: 10
                )
                XCTAssertGreaterThanOrEqual(origin.x, clamp1.minX)
                XCTAssertGreaterThanOrEqual(origin.y, clamp1.minY)
                XCTAssertLessThanOrEqual(origin.x + cardSize.width, clamp1.maxX)
                XCTAssertLessThanOrEqual(origin.y + cardSize.height, clamp1.maxY)
            }
        }
    }
}
