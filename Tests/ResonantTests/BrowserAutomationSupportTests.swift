import os
import XCTest
@testable import Resonant

@MainActor
final class BrowserAutomationSupportTests: XCTestCase {

    func testBraveAppleScriptFallbackReturnsTabContext() {
        let context = BrowserAutomationSupport.activeTabContext(bundleId: "com.brave.Browser") { source in
            XCTAssertTrue(source.contains("tell application id \"com.brave.browser\""))
            XCTAssertTrue(source.contains("title of active tab of front window"))
            XCTAssertTrue(source.contains("URL of active tab of front window"))
            return "Threads\u{1F}https://threads.net/@resonance"
        }

        XCTAssertEqual(context?.windowTitle, "Threads - Brave")
        XCTAssertEqual(context?.browserURL, "https://threads.net/@resonance")
    }

    func testOperaAppleScriptFallbackUsesChromiumTabAPI() {
        let context = BrowserAutomationSupport.activeTabContext(bundleId: "com.operasoftware.Opera") { source in
            XCTAssertTrue(source.contains("tell application id \"com.operasoftware.opera\""))
            XCTAssertTrue(source.contains("title of active tab of front window"))
            XCTAssertTrue(source.contains("URL of active tab of front window"))
            return "Standup\u{1F}https://meet.google.com/abc-defg-hij"
        }

        XCTAssertEqual(context?.windowTitle, "Standup - Opera")
        XCTAssertEqual(context?.browserURL, "https://meet.google.com/abc-defg-hij")
    }

    func testFirefoxIsNotAppleScriptTabScannable() {
        XCTAssertNil(BrowserAutomationSupport.scriptSource(for: "org.mozilla.firefox"))
        XCTAssertFalse(BrowserAutomationSupport.allScriptableBrowserBundleIDs().contains("org.mozilla.firefox"))
    }

    func testSafariAppleScriptFallbackUsesFrontDocument() {
        let context = BrowserAutomationSupport.activeTabContext(bundleId: "com.apple.Safari") { source in
            XCTAssertTrue(source.contains("tell application id \"com.apple.safari\""))
            XCTAssertTrue(source.contains("name of front document"))
            XCTAssertTrue(source.contains("URL of front document"))
            return "Apple\u{1F}https://apple.com"
        }

        XCTAssertEqual(context?.windowTitle, "Apple - Safari")
        XCTAssertEqual(context?.browserURL, "https://apple.com")
    }

    func testFallbackContextSkipsWhenAXAlreadyProvidedTitleAndURL() {
        let context = BrowserAutomationSupport.fallbackContext(
            bundleId: "com.brave.Browser",
            currentWindowTitle: "Threads",
            currentURL: "https://threads.net"
        )

        XCTAssertNil(context)
    }

    func testParseTabContextRejectsMalformedOutput() {
        XCTAssertNil(BrowserAutomationSupport.parseTabContext("Threads only"))
        XCTAssertNil(BrowserAutomationSupport.parseTabContext("\u{1F}"))
    }

    func testParseTabContextNormalizesBareURLs() {
        let context = BrowserAutomationSupport.parseTabContext("Threads\u{1F}threads.net")

        XCTAssertEqual(context?.windowTitle, "Threads")
        XCTAssertEqual(context?.browserURL, "https://threads.net")
    }

    func testAllTabContextsBuildsNoPromptTabScanScript() {
        let contexts = BrowserAutomationSupport.allTabContexts(
            bundleId: "com.google.Chrome",
            allowUserPrompt: true
        ) { source in
            XCTAssertTrue(source.contains("resonant_all_browser_tabs"))
            XCTAssertTrue(source.contains("repeat with browserWindow in windows"))
            XCTAssertTrue(source.contains("repeat with tabRef in tabs of browserWindow"))
            return [
                "Inbox\u{1F}https://mail.google.com/mail/u/0/#inbox",
                "Team sync\u{1F}https://meet.google.com/abc-defg-hij",
            ].joined(separator: "\n")
        }

        XCTAssertEqual(
            contexts,
            [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Inbox",
                    browserURL: "https://mail.google.com/mail/u/0/#inbox"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Team sync",
                    browserURL: "https://meet.google.com/abc-defg-hij"
                ),
            ]
        )
    }

    func testPauseSupportedMediaTabsBuildsChromiumTabScanScript() {
        let pausedTabs = BrowserAutomationSupport.pauseSupportedMediaTabs(bundleId: "com.google.Chrome") { source in
            XCTAssertTrue(source.contains("resonant_media_pause_supported_tabs"))
            XCTAssertTrue(source.contains("repeat with browserWindow in windows"))
            XCTAssertTrue(source.contains("repeat with tabRef in tabs of browserWindow"))
            XCTAssertTrue(source.contains("execute tabRef javascript"))
            return "https://www.youtube.com/watch?v=abc123\nhttps://soundcloud.com/example/set"
        }

        XCTAssertEqual(
            pausedTabs,
            [
                BrowserAutomationSupport.MediaTabSession(browserURL: "https://www.youtube.com/watch?v=abc123"),
                BrowserAutomationSupport.MediaTabSession(browserURL: "https://soundcloud.com/example/set"),
            ]
        )
    }

    func testResumeMediaTabTargetsSpecificSafariURL() {
        let resumed = BrowserAutomationSupport.resumeMediaTab(
            bundleId: "com.apple.Safari",
            browserURL: "https://www.youtube.com/watch?v=abc123"
        ) { source in
            XCTAssertTrue(source.contains("resonant_media_resume_matching_url"))
            XCTAssertTrue(source.contains("set targetURL to \"https://www.youtube.com/watch?v=abc123\""))
            XCTAssertTrue(source.contains("do JavaScript"))
            return "ok"
        }

        XCTAssertTrue(resumed)
    }

    func testGeneratedScriptsIncludeExplicitTimeout() {
        _ = BrowserAutomationSupport.activeTabContext(
            bundleId: "com.google.Chrome",
            allowUserPrompt: true
        ) { source in
            XCTAssertTrue(source.contains("with timeout of "))
            XCTAssertTrue(source.contains("end timeout"))
            return "Doc\u{1F}https://example.com"
        }

        _ = BrowserAutomationSupport.allTabContexts(
            bundleId: "com.apple.Safari",
            allowUserPrompt: true
        ) { source in
            XCTAssertTrue(source.contains("with timeout of "))
            XCTAssertTrue(source.contains("end timeout"))
            XCTAssertTrue(source.contains("deadlineDate"))
            return ""
        }

        _ = BrowserAutomationSupport.mediaPlaybackState(bundleId: "com.google.Chrome") { source in
            XCTAssertTrue(source.contains("with timeout of "))
            XCTAssertTrue(source.contains("end timeout"))
            return "paused"
        }

        _ = BrowserAutomationSupport.pauseSupportedMediaTabs(bundleId: "com.apple.Safari") { source in
            XCTAssertTrue(source.contains("with timeout of "))
            XCTAssertTrue(source.contains("end timeout"))
            XCTAssertTrue(source.contains("deadlineDate"))
            return ""
        }

        _ = BrowserAutomationSupport.resumeMediaTab(
            bundleId: "com.google.Chrome",
            browserURL: "https://example.com"
        ) { source in
            XCTAssertTrue(source.contains("with timeout of "))
            XCTAssertTrue(source.contains("end timeout"))
            XCTAssertTrue(source.contains("deadlineDate"))
            return "noop"
        }
    }

    func testBoundedSerialExecutorTimesOutAndSkipsInFlightPileup() async {
        let executor = BoundedSerialExecutor(label: "BrowserAutomationSupportTests.executor")
        let entered = expectation(description: "first operation entered")
        let release = DispatchSemaphore(value: 0)
        let secondRan = OSAllocatedUnfairLock(initialState: false)

        let firstTask = Task.detached {
            executor.run(timeout: 0.05) {
                entered.fulfill()
                release.wait()
                return "first"
            }
        }
        await fulfillment(of: [entered], timeout: 5)

        let secondResult = executor.run(timeout: 0.5) {
            secondRan.withLock { $0 = true }
            return "second"
        }
        XCTAssertNil(secondResult)
        XCTAssertFalse(secondRan.withLock { $0 })

        let firstResult = await firstTask.value
        XCTAssertNil(firstResult)

        release.signal()
        executor.waitForIdleForTesting()

        let recovered = executor.run(timeout: 0.5) { "recovered" }
        XCTAssertEqual(recovered, "recovered")
    }

    func testSharedExecutorSerializesBackgroundAndInteractiveWithoutDroppingInteractive() async {
        final class ConcurrencyTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var activeCount = 0
            private var _maxConcurrent = 0
            private var _interactiveStarted = false

            func enter(isInteractive: Bool = false) {
                lock.withLock {
                    activeCount += 1
                    _maxConcurrent = max(_maxConcurrent, activeCount)
                    if isInteractive {
                        _interactiveStarted = true
                    }
                }
            }

            func exit() {
                lock.withLock {
                    activeCount -= 1
                }
            }

            var maxConcurrent: Int {
                lock.withLock { _maxConcurrent }
            }

            var interactiveStarted: Bool {
                lock.withLock { _interactiveStarted }
            }
        }

        let executor = BoundedSerialExecutor(
            label: "BrowserAutomationSupportTests.shared",
            dropsWhenBusy: true
        )
        let tracker = ConcurrencyTracker()

        let bgEntered = expectation(description: "background entered")
        let bgRelease = DispatchSemaphore(value: 0)
        let bgTask = Task.detached {
            executor.run(timeout: 5.0, busyPolicy: .dropWhenBusy) {
                tracker.enter()
                defer { tracker.exit() }
                bgEntered.fulfill()
                bgRelease.wait()
                return "bg"
            }
        }
        await fulfillment(of: [bgEntered], timeout: 5)

        let droppedBgRan = expectation(description: "second background call dropped")
        droppedBgRan.isInverted = true
        let droppedBg = executor.run(timeout: 0.5, busyPolicy: .dropWhenBusy) {
            droppedBgRan.fulfill()
            return "dropped-bg"
        }
        XCTAssertNil(droppedBg)

        // Interactive call waits behind active background work instead of running concurrently or dropping.
        let interactiveEntered = expectation(description: "first interactive entered")
        let interactiveRelease = DispatchSemaphore(value: 0)
        let firstInteractive = Task.detached {
            executor.run(timeout: 5.0, busyPolicy: .waitWhenBusy) {
                tracker.enter(isInteractive: true)
                defer { tracker.exit() }
                interactiveEntered.fulfill()
                interactiveRelease.wait()
                return "interactive-1"
            }
        }
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(tracker.interactiveStarted)

        bgRelease.signal()
        await fulfillment(of: [interactiveEntered], timeout: 5)

        let droppedWhileInteractiveRan = expectation(description: "background call dropped while interactive busy")
        droppedWhileInteractiveRan.isInverted = true
        let droppedWhileInteractive = executor.run(timeout: 0.5, busyPolicy: .dropWhenBusy) {
            droppedWhileInteractiveRan.fulfill()
            return "dropped-during-interactive"
        }
        XCTAssertNil(droppedWhileInteractive)

        let secondInteractive = Task.detached {
            executor.run(timeout: 5.0, busyPolicy: .waitWhenBusy) {
                tracker.enter(isInteractive: true)
                defer { tracker.exit() }
                return "interactive-2"
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        interactiveRelease.signal()

        let bgResult = await bgTask.value
        let firstInteractiveOut = await firstInteractive.value
        let secondInteractiveOut = await secondInteractive.value
        XCTAssertEqual(bgResult, "bg")
        XCTAssertEqual(firstInteractiveOut, "interactive-1")
        XCTAssertEqual(secondInteractiveOut, "interactive-2")
        executor.waitForIdleForTesting()
        XCTAssertEqual(tracker.maxConcurrent, 1)
        await fulfillment(of: [droppedBgRan, droppedWhileInteractiveRan], timeout: 0.05)
    }

    func testRunAfterAdmittingRetainsResultPastAdmissionDeadlineAndSkipsWhenAdmissionTimesOut() async {
        let executor = BoundedSerialExecutor(
            label: "BrowserAutomationSupportTests.admittedMutation",
            dropsWhenBusy: false
        )

        // Once admitted, slow completion past admissionTimeout still returns its result.
        let opEntered = expectation(description: "slow mutation admitted")
        let opRelease = DispatchSemaphore(value: 0)
        let admittedTask = Task.detached {
            executor.runAfterAdmitting(admissionTimeout: 0.03) {
                opEntered.fulfill()
                opRelease.wait()
                return "paused-tab"
            }
        }
        await fulfillment(of: [opEntered], timeout: 5)
        try? await Task.sleep(for: .milliseconds(80))
        opRelease.signal()
        let admittedResult = await admittedTask.value
        XCTAssertEqual(admittedResult, "paused-tab")

        // When admission itself times out, the queued mutation is never executed.
        let holderEntered = expectation(description: "holder entered")
        let holderRelease = DispatchSemaphore(value: 0)
        let holderTask = Task.detached {
            executor.run(timeout: 5.0) {
                holderEntered.fulfill()
                holderRelease.wait()
                return "holder"
            }
        }
        await fulfillment(of: [holderEntered], timeout: 5)

        let lateEntered = expectation(description: "late mutation must not run")
        lateEntered.isInverted = true
        let timedOutResult = await Task.detached {
            executor.runAfterAdmitting(admissionTimeout: 0.03) {
                lateEntered.fulfill()
                return "late"
            }
        }.value
        XCTAssertNil(timedOutResult)

        holderRelease.signal()
        let holderResult = await holderTask.value
        XCTAssertEqual(holderResult, "holder")
        executor.waitForIdleForTesting()
        await fulfillment(of: [lateEntered], timeout: 0.05)
    }

    func testDropWhenBusyRejectsBargeInWhileIdleWithWaitingInteractiveCaller() async {
        final class HandoffState: @unchecked Sendable {
            private let lock = NSLock()
            private var didPauseOnce = false
            private var events: [String] = []

            func tryClaimFirstPause() -> Bool {
                lock.withLock {
                    guard !didPauseOnce else { return false }
                    didPauseOnce = true
                    return true
                }
            }

            func record(_ event: String) {
                lock.withLock {
                    events.append(event)
                }
            }

            var recordedEvents: [String] {
                lock.withLock { events }
            }
        }

        let state = HandoffState()
        let idleWindowEntered = expectation(description: "executor became idle before waking waiting interactive caller")
        let allowPriorityWake = DispatchSemaphore(value: 0)
        let executor = BoundedSerialExecutor(
            label: "BrowserAutomationSupportTests.priorityHandoff",
            dropsWhenBusy: true,
            onIdleBeforePriorityWakeForTesting: {
                if state.tryClaimFirstPause() {
                    idleWindowEntered.fulfill()
                    allowPriorityWake.wait()
                }
            }
        )

        let bgEntered = expectation(description: "first background entered")
        let bgRelease = DispatchSemaphore(value: 0)
        let bg1 = Task.detached {
            executor.run(timeout: 5.0, busyPolicy: .dropWhenBusy) {
                state.record("bg1")
                bgEntered.fulfill()
                bgRelease.wait()
                return "bg1"
            }
        }
        await fulfillment(of: [bgEntered], timeout: 5)

        let interactive = Task.detached {
            executor.run(timeout: 5.0, busyPolicy: .waitWhenBusy) {
                state.record("interactive")
                return "interactive"
            }
        }

        let deadline = Date(timeIntervalSinceNow: 5)
        while executor.waitingPriorityCountForTesting < 1 && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(executor.waitingPriorityCountForTesting, 1)

        bgRelease.signal()
        await fulfillment(of: [idleWindowEntered], timeout: 5)

        let bargedRan = expectation(description: "barge-in dropWhenBusy must not run while interactive caller is waiting")
        bargedRan.isInverted = true
        let barged = executor.run(timeout: 0.05, busyPolicy: .dropWhenBusy) {
            state.record("barged")
            bargedRan.fulfill()
            return "barged"
        }
        XCTAssertNil(barged)

        allowPriorityWake.signal()
        let bg1Result = await bg1.value
        let interactiveResult = await interactive.value
        XCTAssertEqual(bg1Result, "bg1")
        XCTAssertEqual(interactiveResult, "interactive")
        executor.waitForIdleForTesting()
        XCTAssertEqual(state.recordedEvents, ["bg1", "interactive"])
        await fulfillment(of: [bargedRan], timeout: 0.05)
    }
}
