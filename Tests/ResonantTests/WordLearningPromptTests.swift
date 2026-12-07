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

// MARK: - Memory whispers: the six signals, routing, novelty, undo / keep / skip

extension WordLearningPromptTests {
    private func makeScratchDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "MemoryWhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), description)
    }

    private func prompt(_ note: MemoryNote) -> WordLearningPrompt {
        WordLearningPrompt(kind: .memory(note))
    }

    func testSurfaceRouterGivesTheGlassCircleItsOwnWhispers() {
        XCTAssertEqual(
            LearningPromptSurfaceRouter.resolve(style: .bottomPill, notchHidden: false, glassCircleEnabled: true),
            .glassCircle
        )
        XCTAssertEqual(
            LearningPromptSurfaceRouter.resolve(style: .bottomPill, notchHidden: true, glassCircleEnabled: true),
            .glassCircle
        )
        XCTAssertEqual(
            LearningPromptSurfaceRouter.resolve(style: .bottomPill, notchHidden: false, glassCircleEnabled: false),
            .bottomPill
        )
        // The circle belongs to the bottom pill: no other indicator borrows it.
        XCTAssertEqual(
            LearningPromptSurfaceRouter.resolve(style: .notch, notchHidden: false, glassCircleEnabled: true),
            .notch
        )
        XCTAssertEqual(
            LearningPromptSurfaceRouter.resolve(style: .glassOrb, notchHidden: false, glassCircleEnabled: true),
            .floating(anchorStyle: .glassOrb)
        )
        XCTAssertEqual(LearningPromptSurface.glassCircle.analyticsName, "glassCircle")
        XCTAssertEqual(LearningPromptSurface.caret.analyticsName, "caret")
    }

    func testEachOfTheSixSignalsIsOneMonochromeRow() {
        // 1. A word auto-learned: spoken → written, Undo only under the pointer.
        let learned = WordLearningPrompt(
            kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
        ).whisper
        XCTAssertEqual(learned.signal, .wordLearned)
        XCTAssertEqual(learned.lead, "grafanna")
        XCTAssertEqual(learned.text, "Grafana")
        XCTAssertNil(learned.symbol)
        XCTAssertEqual(learned.actions(hovered: false), [])
        XCTAssertEqual(learned.actions(hovered: true), [.undo])
        XCTAssertTrue(learned.morphs)
        XCTAssertEqual(learned.plainText, "grafanna → Grafana")

        let batch = WordLearningPrompt(kind: .autoLearned(pairs: [
            WordLearningPair(spoken: "grafanna", written: "Grafana"),
            WordLearningPair(spoken: "kube cuddle", written: "kubectl"),
        ])).whisper
        XCTAssertNil(batch.lead)
        XCTAssertEqual(batch.text, "Learned 2 words")
        XCTAssertFalse(batch.morphs)
        XCTAssertEqual(batch.actions(hovered: true), [.undo])

        // 2. An uncertain proper noun: a question, so its answers stand.
        let question = WordLearningPrompt(
            kind: .confirmSuggestion(pair: WordLearningPair(spoken: "savior", written: "Xavier"))
        ).whisper
        XCTAssertEqual(question.signal, .wordSuggestion)
        XCTAssertEqual(question.lead, "savior")
        XCTAssertEqual(question.text, "Xavier?")
        XCTAssertEqual(question.actions(hovered: false), [.keep, .skip])
        XCTAssertEqual(question.actions(hovered: true), [.keep, .skip])
        XCTAssertEqual(MemoryWhisper.Action.keep.promptAction, .confirm)
        XCTAssertEqual(MemoryWhisper.Action.skip.promptAction, .deny)
        XCTAssertEqual(MemoryWhisper.Action.undo.promptAction, .undo)
        XCTAssertEqual([MemoryWhisper.Action.undo, .keep, .skip].map(\.label), ["Undo", "Keep", "Skip"])

        // 3. A formatting habit: a pair where there is one, else a short line.
        let casing = prompt(.formatHabit(spoken: "iphone", written: "iPhone", preferenceID: "p1")).whisper
        XCTAssertEqual(casing.signal, .formatHabit)
        XCTAssertEqual(casing.lead, "iphone")
        XCTAssertEqual(casing.text, "iPhone")
        XCTAssertNil(casing.symbol)
        XCTAssertEqual(casing.actions(hovered: true), [.undo])
        let policy = prompt(.formatHabit(written: "No periods in Slack", preferenceID: nil)).whisper
        XCTAssertNil(policy.lead)
        XCTAssertEqual(policy.text, "No periods in Slack")
        XCTAssertEqual(policy.actions(hovered: true), [], "a style policy cannot be undone from the whisper")

        // 4. A matched recipient.
        let matched = prompt(.recipientMatch(name: " Anna ")).whisper
        XCTAssertEqual(matched.signal, .recipientMatch)
        XCTAssertEqual(matched.text, "Matched Anna")
        XCTAssertEqual(matched.symbol, "bubble.left")
        XCTAssertEqual(matched.actions(hovered: true), [])

        // 5. The voiceprint.
        let voice = prompt(.voiceprint).whisper
        XCTAssertEqual(voice.signal, .voiceprint)
        XCTAssertEqual(voice.text, "Learned your voice")
        XCTAssertEqual(voice.symbol, "waveform")
        XCTAssertEqual(voice.actions(hovered: true), [])

        // Never a sparkle or a star, anywhere a whisper can put a glyph.
        for whisper in [learned, batch, question, casing, policy, matched, voice] {
            let symbol = whisper.symbol ?? ""
            XCTAssertFalse(symbol.contains("sparkle"))
            XCTAssertFalse(symbol.contains("star"))
        }
    }

    func testAnsweredWhisperShowsOnlyItsStatus() {
        var answered = WordLearningPrompt(
            kind: .confirmSuggestion(pair: WordLearningPair(spoken: "savior", written: "Xavier"))
        )
        answered.feedback = .confirmed(label: "Saved")
        XCTAssertEqual(answered.whisper.status, "Saved")
        XCTAssertEqual(answered.whisper.actions(hovered: true), [])
        XCTAssertFalse(answered.whisper.morphs)
        XCTAssertEqual(answered.whisper.plainText, "Saved")
    }

    func testPassivePromptsAndWhatUndoCanTakeBack() {
        let question = WordLearningPrompt(
            kind: .confirmSuggestion(pair: WordLearningPair(spoken: "savior", written: "Xavier"))
        )
        XCTAssertFalse(question.isPassive)
        XCTAssertFalse(question.isUndoable)

        let learned = WordLearningPrompt(
            kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
        )
        XCTAssertTrue(learned.isPassive)
        XCTAssertTrue(learned.isUndoable)

        XCTAssertTrue(prompt(.voiceprint).isPassive)
        XCTAssertFalse(prompt(.voiceprint).isUndoable)
        XCTAssertFalse(prompt(.recipientMatch(name: "Anna")).isUndoable)
        XCTAssertTrue(prompt(.formatHabit(spoken: "iphone", written: "iPhone", preferenceID: "p1")).isUndoable)

        let held = learned.withDuration(WordLearningPrompt.passiveWhisperDuration)
        XCTAssertEqual(held.id, learned.id)
        XCTAssertEqual(held.duration, 2.8, accuracy: 0.0001)
        XCTAssertEqual(MemoryWhisperTimeline.morphAt, 0.4, accuracy: 0.0001)
        XCTAssertEqual(MemoryWhisperTimeline.absorbAt, 2.8, accuracy: 0.0001)
        XCTAssertEqual(MemoryWhisperTimeline.pulseDelay, 0.12, accuracy: 0.0001)
        XCTAssertEqual(MemoryWhisperTimeline.pulseDuration, 0.25, accuracy: 0.0001)
        // The indicator stays for the whole pulse.
        XCTAssertGreaterThanOrEqual(
            MemoryWhisperTimeline.absorbTail,
            MemoryWhisperTimeline.caretPulseDelay + MemoryWhisperTimeline.pulseDuration
        )
    }

    // MARK: Novelty caps

    func testVoiceprintIsWhisperedOnceEverPerDevice() {
        let scratch = makeScratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.suite) }
        let ledger = MemoryWhisperNoveltyLedger(defaults: scratch.defaults)
        let start = Date(timeIntervalSince1970: 1_000_000)

        XCTAssertTrue(ledger.canShow(.voiceprint, now: start))
        ledger.markShown(.voiceprint, now: start)
        XCTAssertFalse(ledger.canShow(.voiceprint, now: start.addingTimeInterval(1)))
        // Not next year either, and not after a relaunch (a fresh ledger on
        // the same defaults).
        let muchLater = start.addingTimeInterval(60 * 60 * 24 * 400)
        XCTAssertFalse(ledger.canShow(.voiceprint, now: muchLater))
        XCTAssertFalse(MemoryWhisperNoveltyLedger(defaults: scratch.defaults).canShow(.voiceprint, now: muchLater))

        // Filling the ledger never drops the voiceprint.
        for index in 0..<(MemoryWhisperNoveltyLedger.maximumEntries + 20) {
            ledger.markShown(
                .formatHabit(written: "Habit \(index)", preferenceID: "preference-\(index)"),
                now: muchLater.addingTimeInterval(Double(index))
            )
        }
        XCTAssertFalse(ledger.canShow(.voiceprint, now: muchLater.addingTimeInterval(10_000)))

        ledger.reset()
        XCTAssertTrue(ledger.canShow(.voiceprint, now: muchLater))
    }

    func testRecipientMatchesAreRateLimitedAndNeverRepeatAName() {
        let scratch = makeScratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.suite) }
        let ledger = MemoryWhisperNoveltyLedger(defaults: scratch.defaults)
        let start = Date(timeIntervalSince1970: 2_000_000)

        XCTAssertTrue(ledger.canShow(.recipientMatch(name: "Anna"), now: start))
        ledger.markShown(.recipientMatch(name: "Anna"), now: start)

        // Another name inside the window waits.
        let soon = start.addingTimeInterval(MemoryWhisperNoveltyLedger.recipientSpacing - 60)
        XCTAssertFalse(ledger.canShow(.recipientMatch(name: "Björn"), now: soon))
        let later = start.addingTimeInterval(MemoryWhisperNoveltyLedger.recipientSpacing + 1)
        XCTAssertTrue(ledger.canShow(.recipientMatch(name: "Björn"), now: later))
        // The same name never comes back, however it is cased.
        XCTAssertFalse(ledger.canShow(.recipientMatch(name: "anna"), now: later.addingTimeInterval(1_000_000)))

        // The recipient window does not hold the other signals back.
        XCTAssertTrue(ledger.canShow(.voiceprint, now: soon))
        XCTAssertTrue(
            ledger.canShow(.formatHabit(spoken: "iphone", written: "iPhone", preferenceID: "p1"), now: soon)
        )
    }

    func testHabitsAreSpacedOutAndEachIsNewOnce() {
        let scratch = makeScratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.suite) }
        let ledger = MemoryWhisperNoveltyLedger(defaults: scratch.defaults)
        let start = Date(timeIntervalSince1970: 3_000_000)
        let iphone = MemoryNote.formatHabit(spoken: "iphone", written: "iPhone", preferenceID: "p1")
        let github = MemoryNote.formatHabit(spoken: "github", written: "GitHub", preferenceID: "p2")

        XCTAssertTrue(ledger.canShow(iphone, now: start))
        ledger.markShown(iphone, now: start)
        XCTAssertFalse(ledger.canShow(iphone, now: start.addingTimeInterval(60 * 60 * 24)))
        XCTAssertFalse(ledger.canShow(github, now: start.addingTimeInterval(MemoryWhisperNoveltyLedger.habitSpacing - 1)))
        XCTAssertTrue(ledger.canShow(github, now: start.addingTimeInterval(MemoryWhisperNoveltyLedger.habitSpacing + 1)))
        // The habit window does not hold the other signals back.
        XCTAssertTrue(ledger.canShow(.recipientMatch(name: "Anna"), now: start.addingTimeInterval(1)))
    }

    // MARK: Queue

    func testQueueHoldsOneMemoryOfEachKindAndNeverTheSameTwice() {
        var queue = WordLearningPromptQueue()
        let now = Date(timeIntervalSince1970: 4_000_000)
        XCTAssertTrue(queue.enqueueMemory(.recipientMatch(name: "Anna"), now: now))
        XCTAssertFalse(queue.enqueueMemory(.recipientMatch(name: "Anna"), now: now), "already waiting")
        XCTAssertFalse(queue.enqueueMemory(.recipientMatch(name: "Björn"), now: now), "one of a kind at a time")
        XCTAssertTrue(queue.enqueueMemory(.voiceprint, now: now))
        XCTAssertTrue(
            queue.enqueueMemory(.formatHabit(spoken: "iphone", written: "iPhone", preferenceID: "p1"), now: now)
        )
        XCTAssertEqual(queue.pending.count, 3)

        let first = queue.dequeueNext(now: now)
        XCTAssertEqual(first?.memoryNote, .recipientMatch(name: "Anna"))
        XCTAssertFalse(
            queue.enqueueMemory(.recipientMatch(name: "Anna"), activePrompt: first, now: now),
            "it is on screen right now"
        )
        XCTAssertFalse(queue.enqueueMemory(MemoryNote(signal: .formatHabit, text: "  "), now: now))
    }

    // MARK: Coordinator

    func testCoordinatorWhispersAMemoryOnTheGlassCircleAndUndoTakesItBack() async throws {
        let scratch = makeScratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.suite) }
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.learningWhisperAbsorbTail = 0.5

        var presented: [(MemoryNote, LearningPromptSurface)] = []
        var undone: [(MemoryNote, LearningPromptSurface)] = []
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: {
                LearningPromptSurfaceRouter.resolve(style: .bottomPill, notchHidden: false, glassCircleEnabled: true)
            },
            promptDuration: 5,
            feedbackDuration: 0.03
        )
        coordinator.whispers.noveltyLedger = MemoryWhisperNoveltyLedger(defaults: scratch.defaults)
        coordinator.whispers.passiveDurationProvider = { surface in
            surface == .glassCircle ? WordLearningPrompt.passiveWhisperDuration : nil
        }
        coordinator.whispers.onMemoryPresented = { note, surface in presented.append((note, surface)) }
        coordinator.whispers.onUndoMemory = { note, surface in undone.append((note, surface)) }
        coordinator.start()
        defer { coordinator.teardown() }

        let habit = MemoryNote.formatHabit(written: "No periods in Slack", preferenceID: "preference-1")
        XCTAssertTrue(coordinator.enqueueMemory(habit))
        let active = try XCTUnwrap(coordinator.activePrompt)
        XCTAssertEqual(active.memoryNote, habit)
        // Natively on the circle: not the floating popover.
        XCTAssertEqual(notch.learningPromptSurface, .glassCircle)
        XCTAssertTrue(notch.showsLearningPromptInGlassCircle)
        XCTAssertFalse(notch.showsLearningPromptInFloatingPopover)
        XCTAssertFalse(notch.showsLearningPromptInBottomPill)
        XCTAssertEqual(active.duration, WordLearningPrompt.passiveWhisperDuration, accuracy: 0.0001)
        XCTAssertEqual(presented.count, 1)
        XCTAssertEqual(presented.first?.0, habit)
        XCTAssertEqual(presented.first?.1, .glassCircle)

        // Seen once: the same habit is never whispered again.
        XCTAssertFalse(coordinator.enqueueMemory(habit))

        notch.triggerLearningPromptAction(.undo, for: active.id)
        notch.triggerLearningPromptAction(.undo, for: active.id)
        XCTAssertEqual(undone.count, 1)
        XCTAssertEqual(undone.first?.0, habit)
        XCTAssertEqual(coordinator.activePrompt?.feedback, .undone(label: "Undone"))

        await waitForPromptToClear(in: notch)
        // Taken back: the drop only recedes, the circle does not pulse.
        let absorption = try XCTUnwrap(notch.learningWhisperAbsorptionForGlassCircle)
        XCTAssertEqual(absorption.prompt.id, active.id)
        XCTAssertEqual(absorption.surface, .glassCircle)
        XCTAssertFalse(absorption.pulses)
        XCTAssertNil(absorption.pulseStartsAt)
        XCTAssertNil(notch.learningWhisperAbsorptionForBottomPill)
        await waitUntil("the circle lets go once the drop is back in") {
            notch.learningWhisperAbsorption == nil
        }
    }

    func testUndoIsIgnoredForAMemoryThatCannotBeTakenBack() throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        var undone = 0
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .glassCircle },
            promptDuration: 5,
            feedbackDuration: 0.03,
            whispers: MemoryWhisperHooks(onUndoMemory: { _, _ in undone += 1 })
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueMemory(.voiceprint))
        let active = try XCTUnwrap(coordinator.activePrompt)
        notch.triggerLearningPromptAction(.undo, for: active.id)
        XCTAssertEqual(undone, 0)
        XCTAssertEqual(coordinator.activePrompt?.feedback, .active)
    }

    func testVoiceprintIsNeverQueuedASecondTime() async throws {
        let scratch = makeScratchDefaults()
        defer { scratch.defaults.removePersistentDomain(forName: scratch.suite) }
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.learningWhisperAbsorbTail = 0.02
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 0.03,
            feedbackDuration: 0.02,
            whispers: MemoryWhisperHooks(noveltyLedger: MemoryWhisperNoveltyLedger(defaults: scratch.defaults))
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueMemory(.voiceprint))
        XCTAssertNotNil(coordinator.activePrompt)
        await waitForPromptToClear(in: notch)
        XCTAssertFalse(coordinator.enqueueMemory(.voiceprint), "once ever")
        XCTAssertNil(coordinator.activePrompt)

        // A second coordinator on the same device (a relaunch) knows too.
        let relaunched = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            whispers: MemoryWhisperHooks(noveltyLedger: MemoryWhisperNoveltyLedger(defaults: scratch.defaults))
        )
        XCTAssertFalse(relaunched.enqueueMemory(.voiceprint))
    }

    func testAPassiveWhisperThatRunsOutIsAbsorbedWithAPulse() async throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.learningWhisperAbsorbTail = 0.5
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 0.04,
            feedbackDuration: 0.02
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        let active = try XCTUnwrap(coordinator.activePrompt)
        XCTAssertTrue(notch.showsLearningPromptInBottomPill)
        await waitForPromptToClear(in: notch)

        // What was learned stays learned: back into the pill, then a pulse.
        let absorption = try XCTUnwrap(notch.learningWhisperAbsorptionForBottomPill)
        XCTAssertEqual(absorption.prompt.id, active.id)
        XCTAssertTrue(absorption.pulses)
        XCTAssertEqual(absorption.pulseDelay, MemoryWhisperTimeline.pulseDelay, accuracy: 0.0001)
        let pulseStartsAt = try XCTUnwrap(absorption.pulseStartsAt)
        XCTAssertEqual(
            pulseStartsAt.timeIntervalSince(absorption.startedAt),
            MemoryWhisperTimeline.pulseDelay,
            accuracy: 0.0001
        )
        XCTAssertNil(notch.learningWhisperAbsorptionForGlassCircle)
        await waitUntil("the pill lets go after the tail") { notch.learningWhisperAbsorption == nil }
    }

    func testKeepIsAbsorbedWithAPulseAndSkipOnlyRecedes() async throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.learningWhisperAbsorbTail = 1.5
        var now = Date(timeIntervalSince1970: 60_000)
        var kept: [WordLearningPair] = []
        var skipped: [WordLearningPair] = []
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .glassCircle },
            promptDuration: 5,
            feedbackDuration: 0.03,
            now: { now },
            onConfirm: { pair, _ in kept.append(pair) },
            onDeny: { pair, _ in skipped.append(pair) }
        )
        coordinator.start()
        defer { coordinator.teardown() }

        // Keep.
        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "savior", written: "Xavier"))
        let keepID = try XCTUnwrap(coordinator.activePrompt?.id)
        XCTAssertEqual(coordinator.activePrompt?.whisper.actions(hovered: false), [.keep, .skip])
        notch.triggerLearningPromptAction(MemoryWhisper.Action.keep.promptAction, for: keepID)
        XCTAssertEqual(kept, [WordLearningPair(spoken: "savior", written: "Xavier")])
        XCTAssertEqual(coordinator.activePrompt?.whisper.status, "Saved")
        await waitForPromptToClear(in: notch)
        XCTAssertEqual(notch.learningWhisperAbsorptionForGlassCircle?.pulses, true)

        // Skip: asked and declined, so nothing was learned and nothing pulses.
        now.addTimeInterval(WordLearningPromptQueue.suggestionBurstSpacing + 1)
        XCTAssertTrue(coordinator.enqueueSuggestion(spoken: "teece", written: "Thijs"))
        // A new whisper ends the last one's absorb at once.
        XCTAssertNil(notch.learningWhisperAbsorption)
        let skipID = try XCTUnwrap(coordinator.activePrompt?.id)
        notch.triggerLearningPromptAction(MemoryWhisper.Action.skip.promptAction, for: skipID)
        XCTAssertEqual(skipped, [WordLearningPair(spoken: "teece", written: "Thijs")])
        XCTAssertNil(coordinator.activePrompt)
        let receding = try XCTUnwrap(notch.learningWhisperAbsorptionForGlassCircle)
        XCTAssertEqual(receding.prompt.id, skipID)
        XCTAssertFalse(receding.pulses)
    }

    func testADictationCutsAWhisperOffWithoutAnAbsorb() throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 5
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        let active = try XCTUnwrap(coordinator.activePrompt)
        notch.triggerLearningPromptAction(.dismiss(reason: .preempted), for: active.id)
        XCTAssertNil(notch.activeLearningPrompt)
        XCTAssertNil(notch.learningWhisperAbsorption)

        // The legacy surfaces never hold an absorb.
        notch.presentLearningPrompt(active, on: .notch, countdown: WordLearningCountdown(duration: 1))
        notch.clearLearningPrompt(exit: .absorb)
        XCTAssertNil(notch.learningWhisperAbsorption)
        notch.presentLearningPrompt(active, on: .floating(anchorStyle: .glassOrb), countdown: WordLearningCountdown(duration: 1))
        notch.clearLearningPrompt(exit: .absorb)
        XCTAssertNil(notch.learningWhisperAbsorption)
        // The caret capsule hands its absorb to whichever glass indicator is up.
        notch.presentLearningPrompt(active, on: .caret, countdown: WordLearningCountdown(duration: 1))
        XCTAssertTrue(notch.showsLearningPromptAtCaret)
        notch.clearLearningPrompt(exit: .absorb)
        XCTAssertEqual(notch.learningWhisperAbsorptionForBottomPill?.pulses, true)
        XCTAssertEqual(notch.learningWhisperAbsorptionForGlassCircle?.pulses, true)
        XCTAssertEqual(
            notch.learningWhisperAbsorption?.pulseDelay ?? 0,
            MemoryWhisperTimeline.caretPulseDelay,
            accuracy: 0.0001
        )
    }

    func testHoverPausesAPassiveWhisperOnTheGlassCircle() async throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.learningWhisperAbsorbTail = 0.02
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .glassCircle },
            promptDuration: 5,
            feedbackDuration: 0.02,
            whispers: MemoryWhisperHooks(passiveDurationProvider: { _ in 0.08 })
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueMemory(.formatHabit(written: "No periods in Slack", preferenceID: "p-hover")))
        let active = try XCTUnwrap(coordinator.activePrompt)
        notch.setLearningPromptHovered(true)
        XCTAssertTrue(notch.isLearningPromptHovered)
        XCTAssertEqual(notch.learningPromptCountdown?.isPaused, true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(coordinator.activePrompt?.id, active.id, "held for as long as the pointer is on it")
        XCTAssertEqual(coordinator.activePrompt?.whisper.actions(hovered: true), [.undo])

        notch.setLearningPromptHovered(false)
        XCTAssertEqual(notch.learningPromptCountdown?.isPaused, false)
    }

    func testSurfaceOverrideSendsAPassiveWordToTheCaret() throws {
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        let screens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let caret = CGRect(x: 600, y: 400, width: 2, height: 18)
        let coordinator = WordLearningPromptCoordinator(
            notchCoordinator: notch,
            surfaceProvider: { .bottomPill },
            promptDuration: 5,
            whispers: MemoryWhisperHooks(surfaceOverride: { prompt, base in
                MemoryWhisperCaretRouting.resolve(
                    prompt: prompt,
                    base: base,
                    isGlassLayout: true,
                    caretRect: caret,
                    caretAge: 0.5,
                    screenFrames: screens
                )
            })
        )
        coordinator.start()
        defer { coordinator.teardown() }

        XCTAssertTrue(coordinator.enqueueAutoLearned(spoken: "grafanna", written: "Grafana"))
        XCTAssertEqual(notch.learningPromptSurface, .caret)
        XCTAssertTrue(notch.showsLearningPromptAtCaret)
        XCTAssertFalse(notch.showsLearningPromptInBottomPill)
        XCTAssertFalse(notch.showsLearningPromptInFloatingPopover)
    }

    // MARK: Caret routing

    private static let whisperScreens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
    // Read from `resolve`'s default argument, which is evaluated outside the
    // main actor.
    nonisolated private static let whisperCaret = CGRect(x: 600, y: 400, width: 2, height: 18)

    private func resolve(
        _ prompt: WordLearningPrompt,
        base: LearningPromptSurface = .bottomPill,
        isGlass: Bool = true,
        caret: CGRect? = WordLearningPromptTests.whisperCaret,
        age: TimeInterval? = 0.5
    ) -> LearningPromptSurface {
        MemoryWhisperCaretRouting.resolve(
            prompt: prompt,
            base: base,
            isGlassLayout: isGlass,
            caretRect: caret,
            caretAge: age,
            screenFrames: Self.whisperScreens
        )
    }

    func testCaretRoutingOnlyTakesPassiveEditsWithAFreshCaretOnLiquidGlass() {
        let learned = WordLearningPrompt(
            kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
        )
        let habit = prompt(.formatHabit(spoken: "iphone", written: "iPhone", preferenceID: "p1"))
        let question = WordLearningPrompt(
            kind: .confirmSuggestion(pair: WordLearningPair(spoken: "savior", written: "Xavier"))
        )

        XCTAssertEqual(resolve(learned), .caret)
        XCTAssertEqual(resolve(habit), .caret)
        XCTAssertEqual(resolve(learned, base: .glassCircle, isGlass: true), .caret)

        // A question needs its buttons: the indicator's own drop keeps it.
        XCTAssertEqual(resolve(question), .bottomPill)
        XCTAssertEqual(resolve(question, base: .glassCircle), .glassCircle)
        // Signals that did not come from an edit at the caret.
        XCTAssertEqual(resolve(prompt(.voiceprint)), .bottomPill)
        XCTAssertEqual(resolve(prompt(.recipientMatch(name: "Anna"))), .bottomPill)
        XCTAssertEqual(resolve(prompt(.voiceprint), base: .glassCircle), .glassCircle)

        // No caret, a stale one, or one that is not believable: the drop.
        XCTAssertEqual(resolve(learned, caret: nil), .bottomPill)
        XCTAssertEqual(resolve(learned, age: nil), .bottomPill)
        XCTAssertEqual(resolve(learned, age: MemoryWhisperCaretRouting.caretFreshness + 0.1), .bottomPill)
        XCTAssertEqual(resolve(learned, age: -1), .bottomPill)
        XCTAssertEqual(resolve(learned, caret: .zero), .bottomPill)
        XCTAssertEqual(resolve(learned, caret: CGRect(x: 600, y: 400, width: 2, height: 400)), .bottomPill)

        // Only the liquid-glass indicators have a caret whisper.
        XCTAssertEqual(resolve(learned, isGlass: false), .bottomPill)
        XCTAssertEqual(resolve(learned, base: .notch), .notch)
        XCTAssertEqual(
            resolve(learned, base: .floating(anchorStyle: .glassOrb)),
            .floating(anchorStyle: .glassOrb)
        )
    }

    // MARK: Signal sources

    func testRecipientMatchNeedsAConfidentNameThatWasNotHeard() {
        let anna = ActiveRecipientContext(fullName: "Anna Lindqvist", firstName: "Anna", confidence: 0.95)
        XCTAssertEqual(
            RecipientMatchDetector.repairedName(
                rawTranscript: "hi anne can you send the deck",
                finalText: "Hi Anna, can you send the deck?",
                recipient: anna
            ),
            "Anna"
        )
        // Heard right the first time: nothing was matched.
        XCTAssertNil(RecipientMatchDetector.repairedName(
            rawTranscript: "hi anna can you send the deck",
            finalText: "Hi Anna, can you send the deck?",
            recipient: anna
        ))
        // Not in what was delivered.
        XCTAssertNil(RecipientMatchDetector.repairedName(
            rawTranscript: "send the deck",
            finalText: "Send the deck.",
            recipient: anna
        ))
        // A guess is not worth a whisper.
        XCTAssertNil(RecipientMatchDetector.repairedName(
            rawTranscript: "hi anne",
            finalText: "Hi Anna",
            recipient: ActiveRecipientContext(fullName: "Anna Lindqvist", firstName: "Anna", confidence: 0.6)
        ))
        XCTAssertNil(RecipientMatchDetector.repairedName(rawTranscript: "hi anne", finalText: "Hi Anna", recipient: nil))
        // Whole words only, and never a one-letter name.
        XCTAssertNil(RecipientMatchDetector.repairedName(
            rawTranscript: "one banana",
            finalText: "One banana.",
            recipient: ActiveRecipientContext(fullName: "Ana Ruiz", firstName: "Ana", confidence: 0.99)
        ))
        XCTAssertNil(RecipientMatchDetector.repairedName(
            rawTranscript: "hello there",
            finalText: "Hello J there",
            recipient: ActiveRecipientContext(fullName: "J", firstName: "J", confidence: 0.99)
        ))
        XCTAssertTrue(RecipientMatchDetector.containsWord("Björn", in: "thanks, bjorn!"))
        XCTAssertFalse(RecipientMatchDetector.containsWord("Ana", in: "banana"))
    }

    func testFormatHabitWhispersSayWhatChangedInOneLine() {
        let id = UUID()
        let casing = MemoryNote.formatHabit(FormatHabitActivation(kind: .preference(
            id: id, category: .wordCasing, scopeKey: "global", preferredValue: "iPhone"
        )))
        XCTAssertEqual(casing.signal, .formatHabit)
        XCTAssertEqual(casing.pair, WordLearningPair(spoken: "iphone", written: "iPhone"))
        XCTAssertEqual(casing.undoToken, id.uuidString)
        XCTAssertTrue(casing.isReversible)

        // Already lowercase: no before and after to show.
        let lower = MemoryNote.formatHabit(FormatHabitActivation(kind: .preference(
            id: id, category: .wordCasing, scopeKey: "global", preferredValue: "npm"
        )))
        XCTAssertNil(lower.pair)
        XCTAssertEqual(lower.text, "Writes npm")

        let periods = MemoryNote.formatHabit(FormatHabitActivation(kind: .stylePolicy(
            rule: .noTrailingPeriod, surfaceName: "Slack", styleKey: "app:slack"
        )))
        XCTAssertEqual(periods.text, "No periods in Slack")
        XCTAssertNil(periods.pair)
        XCTAssertFalse(periods.isReversible)
        let nowhere = MemoryNote.formatHabit(FormatHabitActivation(kind: .stylePolicy(
            rule: .lowercaseOpening, surfaceName: nil, styleKey: "app:unknown"
        )))
        XCTAssertEqual(nowhere.text, "Lowercase openings")

        // Each rule is its own memory; the same rule on the same surface is one.
        XCTAssertNotEqual(periods.noveltyKey, nowhere.noveltyKey)
        XCTAssertEqual(
            periods.noveltyKey,
            MemoryNote.formatHabit(FormatHabitActivation(kind: .stylePolicy(
                rule: .noTrailingPeriod, surfaceName: "Slack", styleKey: "APP:Slack"
            ))).noveltyKey
        )
        for rule in FormatHabitActivation.StyleRule.allCases {
            let note = MemoryNote.formatHabit(FormatHabitActivation(kind: .stylePolicy(
                rule: rule, surfaceName: "Mail", styleKey: "app:mail"
            )))
            XCTAssertTrue(note.text.hasSuffix(" in Mail"), note.text)
            XCTAssertLessThanOrEqual(note.text.count, 32, "one short line")
        }
    }

    func testStylePolicyActivationReportsOnlyTheRulesThatJustTurned() {
        var before = StylePolicy()
        var after = StylePolicy()
        XCTAssertEqual(FormatHabitActivation.activatedStyleRules(from: before, to: after), [])
        after.trailingPeriod = .omit
        XCTAssertEqual(FormatHabitActivation.activatedStyleRules(from: before, to: after), [.noTrailingPeriod])
        before = after
        after.openingCase = .lowercase
        XCTAssertEqual(FormatHabitActivation.activatedStyleRules(from: before, to: after), [.lowercaseOpening])
        // Falling back to "inherit" is not a habit taking effect.
        before = after
        after.trailingPeriod = .inherit
        XCTAssertEqual(FormatHabitActivation.activatedStyleRules(from: before, to: after), [])
    }

    func testVoiceprintNotificationNameIsStable() {
        XCTAssertEqual(PassiveVoiceEnrollment.didEnrollNotification.rawValue, "PassiveVoiceEnrollment.didEnroll")
        XCTAssertEqual(MemoryNote.voiceprint.noveltyKey, "voiceprint:device")
    }
}
