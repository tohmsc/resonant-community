import AppKit
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import Resonant

@MainActor
final class FilePanelPresenterTests: XCTestCase {

    private final class FakeAsyncFilePanel: AsyncFilePanel {
        var selectedURL: URL?
        private(set) var sheetHostWindows: [NSWindow] = []
        private(set) var modelessCallCount = 0
        private(set) var focusCallCount = 0
        private(set) var cancelCallCount = 0
        private(set) var cancelledHostWindows: [NSWindow?] = []
        var completeSynchronouslyOnCancel = false

        private var completion: (@MainActor (NSApplication.ModalResponse) -> Void)?

        init(selectedURL: URL? = nil) {
            self.selectedURL = selectedURL
        }

        func beginSheet(
            for window: NSWindow,
            completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
        ) {
            sheetHostWindows.append(window)
            completion = completionHandler
        }

        func beginModeless(
            completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
        ) {
            modelessCallCount += 1
            completion = completionHandler
        }

        func focusActivePanel() {
            focusCallCount += 1
        }

        func cancelActivePanel(for hostWindow: NSWindow?) {
            cancelCallCount += 1
            cancelledHostWindows.append(hostWindow)
            if completeSynchronouslyOnCancel {
                complete(with: .cancel)
            }
        }

        func complete(with response: NSApplication.ModalResponse) {
            let handler = completion
            completion = nil
            handler?(response)
        }
    }

    private func makeTestWindow(title: String = "Test") -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.title = title
        return window
    }

    // MARK: - SheetHostDescriptor

    func testSheetHostDescriptorEligibilityRules() {
        XCTAssertTrue(FilePanelPresenter.SheetHostDescriptor(isVisible: true).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: false).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: true, isMiniaturized: true).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: true, isOnActiveSpace: false).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: true, hasAttachedSheet: true).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: true, isPanel: true).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: true, isTitled: false).isEligible)
        XCTAssertFalse(FilePanelPresenter.SheetHostDescriptor(isVisible: true, isNormalLevel: false).isEligible)
    }

    // MARK: - Sheet vs modeless routing

    func testPrefersEligibleSheetHostWindowAndReturnsSelectedURL() async {
        let preferred = makeTestWindow(title: "Main")
        let fallback = makeTestWindow(title: "Fallback")
        var activations = 0
        var broughtFront: [NSWindow] = []

        let presenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === preferred || $0 === fallback },
            fallbackWindows: { [fallback] },
            activateApp: { activations += 1 },
            bringHostWindowFront: { broughtFront.append($0) },
            notificationCenter: NotificationCenter()
        )

        let expectedURL = URL(fileURLWithPath: "/tmp/example-recording.m4a")
        let panel = FakeAsyncFilePanel(selectedURL: expectedURL)

        let task = Task { @MainActor in
            await presenter.presentOutcome(panel, preferredWindow: preferred)
        }
        await Task.yield()

        XCTAssertTrue(presenter.isPresenting)
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(broughtFront.count, 1)
        XCTAssertTrue(broughtFront.first === preferred)
        XCTAssertEqual(panel.sheetHostWindows.count, 1)
        XCTAssertTrue(panel.sheetHostWindows.first === preferred)
        XCTAssertEqual(panel.modelessCallCount, 0)

        panel.complete(with: .OK)
        let result = await task.value
        XCTAssertEqual(result, .selected(expectedURL))
        XCTAssertFalse(presenter.isPresenting)
    }

    func testIneligiblePreferredWindowFallsBackToModelessWithoutStealingOtherWindow() async {
        let preferredBusyWindow = makeTestWindow(title: "Busy")
        let otherWindow = makeTestWindow(title: "Other")
        var broughtFront: [NSWindow] = []

        let presenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === otherWindow },
            fallbackWindows: { [otherWindow] },
            activateApp: {},
            bringHostWindowFront: { broughtFront.append($0) },
            notificationCenter: NotificationCenter()
        )

        let panel = FakeAsyncFilePanel(selectedURL: URL(fileURLWithPath: "/tmp/file.wav"))
        let task = Task { @MainActor in
            await presenter.presentOutcome(panel, preferredWindow: preferredBusyWindow)
        }
        await Task.yield()

        XCTAssertEqual(panel.sheetHostWindows.count, 0)
        XCTAssertEqual(panel.modelessCallCount, 1)
        XCTAssertTrue(broughtFront.isEmpty)

        panel.complete(with: .cancel)
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(presenter.isPresenting)
    }

    func testNilPreferredWindowUsesFirstEligibleFallbackThenModeless() async {
        let ineligible = makeTestWindow(title: "Hidden")
        let eligible = makeTestWindow(title: "VisibleMain")

        let presenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === eligible },
            fallbackWindows: { [ineligible, eligible] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )

        let url1 = URL(fileURLWithPath: "/tmp/first.txt")
        let panel1 = FakeAsyncFilePanel(selectedURL: url1)
        let t1 = Task { @MainActor in
            await presenter.presentOutcome(panel1, preferredWindow: nil)
        }
        await Task.yield()
        XCTAssertEqual(panel1.sheetHostWindows.count, 1)
        XCTAssertTrue(panel1.sheetHostWindows.first === eligible)
        panel1.complete(with: .OK)
        let r1 = await t1.value
        XCTAssertEqual(r1, .selected(url1))

        let modelessPresenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [ineligible] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )
        let panel2 = FakeAsyncFilePanel()
        let t2 = Task { @MainActor in
            await modelessPresenter.presentOutcome(panel2, preferredWindow: nil)
        }
        await Task.yield()
        XCTAssertEqual(panel2.sheetHostWindows.count, 0)
        XCTAssertEqual(panel2.modelessCallCount, 1)
        panel2.complete(with: .cancel)
        let r2 = await t2.value
        XCTAssertEqual(r2, .cancelled)
    }

    // MARK: - Host window close, re-entrancy, cancellation & responsiveness

    func testClosingSheetHostWindowResumesSessionAndUnblocksFuturePanels() async {
        let center = NotificationCenter()
        let hostWindow = makeTestWindow(title: "Main")
        let otherWindow = makeTestWindow(title: "Unrelated")
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === hostWindow },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: center
        )

        let panel1 = FakeAsyncFilePanel(selectedURL: URL(fileURLWithPath: "/tmp/backup.resonantbackup"))
        let task1 = Task { @MainActor in
            await presenter.presentOutcome(panel1, preferredWindow: hostWindow)
        }
        await Task.yield()
        XCTAssertTrue(presenter.isPresenting)

        // Closing an unrelated window must not cancel the active sheet.
        center.post(name: NSWindow.willCloseNotification, object: otherWindow)
        XCTAssertTrue(presenter.isPresenting)
        XCTAssertEqual(panel1.cancelCallCount, 0)

        // Programmatically closing hostWindow (e.g. ⌘Q closeToMenuBar) does not invoke
        // beginSheetModal's completion handler; the willClose observer must unwedge the session.
        center.post(name: NSWindow.willCloseNotification, object: hostWindow)
        let outcome1 = await task1.value
        XCTAssertEqual(outcome1, .cancelled)
        XCTAssertEqual(panel1.cancelCallCount, 1)
        XCTAssertTrue((panel1.cancelledHostWindows.first ?? nil) === hostWindow)
        XCTAssertFalse(presenter.isPresenting)

        // A late AppKit completion from the closed sheet must be ignored.
        panel1.complete(with: .OK)
        XCTAssertFalse(presenter.isPresenting)

        // Future file panels must work normally after the window reopens.
        let url2 = URL(fileURLWithPath: "/tmp/second.m4a")
        let panel2 = FakeAsyncFilePanel(selectedURL: url2)
        let task2 = Task { @MainActor in
            await presenter.presentOutcome(panel2, preferredWindow: hostWindow)
        }
        await Task.yield()
        XCTAssertTrue(presenter.isPresenting)
        panel2.complete(with: .OK)
        let outcome2 = await task2.value
        XCTAssertEqual(outcome2, .selected(url2))
        XCTAssertFalse(presenter.isPresenting)
    }

    func testReentrantPresentationReturnsAlreadyPresentingDistinctFromCancel() async {
        var activations = 0
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: { activations += 1 },
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )

        let url1 = URL(fileURLWithPath: "/tmp/first.m4a")
        let url3 = URL(fileURLWithPath: "/tmp/third.m4a")
        let first = FakeAsyncFilePanel(selectedURL: url1)
        let second = FakeAsyncFilePanel(selectedURL: URL(fileURLWithPath: "/tmp/second.m4a"))
        let third = FakeAsyncFilePanel(selectedURL: url3)

        let firstTask = Task { @MainActor in
            await presenter.presentOutcome(first)
        }
        await Task.yield()

        XCTAssertTrue(presenter.isPresenting)
        let secondResult = await presenter.presentOutcome(second)
        XCTAssertEqual(secondResult, .alreadyPresenting)
        XCTAssertEqual(second.modelessCallCount, 0)
        XCTAssertEqual(first.focusCallCount, 1)
        XCTAssertEqual(activations, 2)

        first.complete(with: .OK)
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult, .selected(url1))
        XCTAssertFalse(presenter.isPresenting)

        let thirdTask = Task { @MainActor in
            await presenter.presentOutcome(third)
        }
        await Task.yield()
        XCTAssertEqual(third.modelessCallCount, 1)
        third.complete(with: .OK)
        let thirdResult = await thirdTask.value
        XCTAssertEqual(thirdResult, .selected(url3))
    }

    func testTaskCancellationCancelsActivePanelAndIgnoresLateCompletion() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )

        let cancelledPanel = FakeAsyncFilePanel()
        let task = Task { @MainActor in
            await presenter.presentOutcome(cancelledPanel)
        }
        await Task.yield()
        XCTAssertTrue(presenter.isPresenting)

        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(cancelledPanel.cancelCallCount, 1)
        XCTAssertFalse(presenter.isPresenting)

        // Start a fresh presentation and fire a late completion from the old cancelled panel;
        // it must not interfere with the new session.
        let nextURL = URL(fileURLWithPath: "/tmp/next.txt")
        let nextPanel = FakeAsyncFilePanel(selectedURL: nextURL)
        let nextTask = Task { @MainActor in
            await presenter.presentOutcome(nextPanel)
        }
        await Task.yield()
        XCTAssertTrue(presenter.isPresenting)

        cancelledPanel.complete(with: .OK)
        XCTAssertTrue(presenter.isPresenting)

        nextPanel.complete(with: .OK)
        let nextOutcome = await nextTask.value
        XCTAssertEqual(nextOutcome, .selected(nextURL))
        XCTAssertFalse(presenter.isPresenting)
    }

    func testSynchronousCompletionInsideCancelDoesNotDoubleResume() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )

        let panel = FakeAsyncFilePanel()
        panel.completeSynchronouslyOnCancel = true

        let task = Task { @MainActor in
            await presenter.presentOutcome(panel)
        }
        await Task.yield()

        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(panel.cancelCallCount, 1)
        XCTAssertFalse(presenter.isPresenting)
    }

    func testPreCancelledTaskDoesNotPresentPanel() async {
        var activations = 0
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: { activations += 1 },
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )

        let panel = FakeAsyncFilePanel()
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await presenter.presentOutcome(panel)
        }
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(activations, 0)
        XCTAssertEqual(panel.modelessCallCount, 0)
        XCTAssertEqual(panel.cancelCallCount, 0)
        XCTAssertFalse(presenter.isPresenting)
    }

    func testMainQueueAndMainActorStayResponsiveWhilePanelIsOpen() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )
        let panel = FakeAsyncFilePanel()
        let panelTask = Task { @MainActor in
            await presenter.presentOutcome(panel)
        }
        await Task.yield()
        XCTAssertTrue(presenter.isPresenting)

        // Sentry's AppHangTracker pings DispatchQueue.main; prove it runs uninterrupted while open.
        let mainQueuePinged = expectation(description: "DispatchQueue.main services work while panel is open")
        DispatchQueue.main.async {
            mainQueuePinged.fulfill()
        }
        await fulfillment(of: [mainQueuePinged], timeout: 1.0)

        panel.complete(with: .cancel)
        let outcome = await panelTask.value
        XCTAssertEqual(outcome, .cancelled)
    }

    func testPanelDisplayFailureAndMissingURLReturnFailedNotCancelled() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )

        let abortedPanel = FakeAsyncFilePanel(selectedURL: URL(fileURLWithPath: "/tmp/ignored.txt"))
        let abortTask = Task { @MainActor in await presenter.presentOutcome(abortedPanel) }
        await Task.yield()
        abortedPanel.complete(with: .abort)
        let abortOutcome = await abortTask.value
        XCTAssertEqual(abortOutcome, .failed(FilePanelPresenter.panelFailedErrorDescription))
        XCTAssertThrowsError(try WebUIBridge.unwrapFilePanelOutcome(abortOutcome)) { error in
            XCTAssertEqual((error as? WebUIBridge.BridgeError)?.errorDescription, FilePanelPresenter.panelFailedErrorDescription)
        }

        let nilURLPanel = FakeAsyncFilePanel(selectedURL: nil)
        let nilURLTask = Task { @MainActor in await presenter.presentOutcome(nilURLPanel) }
        await Task.yield()
        nilURLPanel.complete(with: .OK)
        let nilURLOutcome = await nilURLTask.value
        XCTAssertEqual(nilURLOutcome, .failed(FilePanelPresenter.panelFailedErrorDescription))
    }

    func testPresentFailureAlertUsesSheetWhenWindowEligibleAndModelessPanelWithoutWindow() {
        let hostWindow = makeTestWindow(title: "Main")
        var sheetCalls: [(NSAlert, NSWindow)] = []
        var modelessCalls: [(String, String)] = []

        let sheetPresenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === hostWindow },
            fallbackWindows: { [hostWindow] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter(),
            presentAlertSheet: { alert, window in sheetCalls.append((alert, window)) },
            presentModelessAlert: { title, message in modelessCalls.append((title, message)) }
        )

        sheetPresenter.presentFailureAlert(title: "Export Failed", message: "Disk full")
        XCTAssertEqual(sheetCalls.count, 1)
        XCTAssertEqual(sheetCalls.first?.0.messageText, "Export Failed")
        XCTAssertEqual(sheetCalls.first?.0.informativeText, "Disk full")
        XCTAssertTrue(sheetCalls.first?.1 === hostWindow)
        XCTAssertTrue(modelessCalls.isEmpty)

        let noWindowPresenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter(),
            presentAlertSheet: { alert, window in sheetCalls.append((alert, window)) },
            presentModelessAlert: { title, message in modelessCalls.append((title, message)) }
        )

        noWindowPresenter.presentFailureAlert(title: "Export Failed", message: "Read-only volume")
        XCTAssertEqual(sheetCalls.count, 1)
        XCTAssertEqual(modelessCalls.count, 1)
        XCTAssertEqual(modelessCalls.first?.0, "Export Failed")
        XCTAssertEqual(modelessCalls.first?.1, "Read-only volume")
    }

    func testDismissActivePanelsCancelsOpenModelessPanel() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )
        let modelessPanel = FakeAsyncFilePanel(selectedURL: URL(fileURLWithPath: "/tmp/diag.txt"))
        let task = Task { @MainActor in await presenter.presentOutcome(modelessPanel) }
        await Task.yield()
        XCTAssertTrue(presenter.isPresenting)

        // Simulates ⌘Q closeToMenuBar dismissing active modeless dialogs.
        presenter.dismissActivePanels()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(modelessPanel.cancelCallCount, 1)
        XCTAssertFalse(presenter.isPresenting)
    }

    func testDismissDuringDiagnosticsCollectionPreventsLateSavePanel() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )
        var presentedPanelCount = 0
        let outcome = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: presenter,
            collect: { minutes in
                // Simulate ⌘Q closeToMenuBar firing while diagnostic logs are still being collected.
                presenter.dismissActivePanels()
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(),
                    summary: "test",
                    entries: [],
                    logCollectionError: nil,
                    windowMinutes: minutes,
                    redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentedPanelCount += 1
                return .selected(URL(fileURLWithPath: "/tmp/should-not-open.txt"))
            }
        )
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(presentedPanelCount, 0)
    }

    func testClosingHostWindowViaRedButtonOrCmdWDuringDiagnosticsCollectionPreventsLatePanel() async {
        let center = NotificationCenter()
        let hostWindow = makeTestWindow(title: "Main")
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === hostWindow },
            fallbackWindows: { [hostWindow] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: center
        )
        var presentedPanelCount = 0
        let outcome = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: presenter,
            collect: { minutes in
                // Simulate closing the main window with red button / ⌘W (not ⌘Q) mid-collection.
                center.post(name: NSWindow.willCloseNotification, object: hostWindow)
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(),
                    summary: "test",
                    entries: [],
                    logCollectionError: nil,
                    windowMinutes: minutes,
                    redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentedPanelCount += 1
                return .selected(URL(fileURLWithPath: "/tmp/should-not-open.txt"))
            }
        )
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(presentedPanelCount, 0)
    }

    func testPreparationTokenCapturedBeforeTaskStartCancelsOnPreStartDismissOrWindowClose() async {
        let center = NotificationCenter()
        let hostWindow = makeTestWindow(title: "Main")
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { $0 === hostWindow },
            fallbackWindows: { [hostWindow] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: center
        )

        // Case 1: ⌘Q fires after menu click but BEFORE the deferred Task starts.
        let tokenBeforeQuit = presenter.beginPreparation(preferredWindow: nil)
        presenter.dismissActivePanels()
        var collectCalls = 0
        var presentCalls = 0
        let outcomeAfterQuit = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: presenter,
            preparationToken: tokenBeforeQuit,
            collect: { minutes in
                collectCalls += 1
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(), summary: "test", entries: [],
                    logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentCalls += 1
                return .selected(URL(fileURLWithPath: "/tmp/should-not-open.txt"))
            }
        )
        XCTAssertEqual(outcomeAfterQuit, .cancelled)
        XCTAssertEqual(collectCalls, 0)
        XCTAssertEqual(presentCalls, 0)

        // Case 2: Host window starts INELIGIBLE for a sheet (e.g. attached sheet or miniaturized),
        // then closes before/during log collection; the token still observes it and aborts cleanly.
        let ineligibleHostPresenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [hostWindow] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: center
        )
        let tokenWithIneligibleHost = ineligibleHostPresenter.beginPreparation(preferredWindow: nil)
        let outcomeAfterIneligibleClose = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: ineligibleHostPresenter,
            preparationToken: tokenWithIneligibleHost,
            collect: { minutes in
                center.post(name: NSWindow.willCloseNotification, object: hostWindow)
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(), summary: "test", entries: [],
                    logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentCalls += 1
                return .selected(URL(fileURLWithPath: "/tmp/should-not-open.txt"))
            }
        )
        XCTAssertEqual(outcomeAfterIneligibleClose, .cancelled)
        XCTAssertEqual(presentCalls, 0)
    }

    func testDuplicateDiagnosticExportsCoalesceAndOtherPanelSupersedesInFlightPreparation() async throws {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in }
        )

        // 1. Pre-start duplicate click (Help menu clicked twice before either Task runs):
        let token1 = presenter.beginPreparation(preferredWindow: nil)
        let token2 = presenter.beginPreparation(preferredWindow: nil)

        var collectCount = 0
        var presentCount = 0
        var releaseFirstCollect: CheckedContinuation<Void, Never>?

        let firstTask = Task { @MainActor in
            await SupportDiagnostics.exportReportInteractively(
                windowMinutes: 5,
                presenter: presenter,
                preparationToken: token1,
                collect: { minutes in
                    collectCount += 1
                    await withCheckedContinuation { continuation in
                        releaseFirstCollect = continuation
                    }
                    return SupportDiagnostics.DiagnosticReport(
                        generatedAt: Date(), summary: "test", entries: [],
                        logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                    )
                },
                presentPanel: { _ in
                    presentCount += 1
                    return .cancelled
                }
            )
        }

        // Wait until first collection is suspended in flight.
        while releaseFirstCollect == nil {
            await Task.yield()
        }

        // Duplicate pre-captured token returns .cancelled without running a second collect.
        let duplicatePreCaptured = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: presenter,
            preparationToken: token2,
            collect: { minutes in
                collectCount += 1
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(), summary: "dup", entries: [],
                    logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentCount += 1
                return .cancelled
            }
        )
        XCTAssertEqual(duplicatePreCaptured, .cancelled)

        // Duplicate in-flight call (no pre-captured token, e.g. Settings button double-click) also coalesces.
        let duplicateInFlight = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: presenter,
            collect: { minutes in
                collectCount += 1
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(), summary: "dup2", entries: [],
                    logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentCount += 1
                return .cancelled
            }
        )
        XCTAssertEqual(duplicateInFlight, .cancelled)
        XCTAssertEqual(collectCount, 1)

        // Finish first export — it opens the save panel cleanly.
        releaseFirstCollect?.resume()
        releaseFirstCollect = nil
        let firstOutcome = await firstTask.value
        XCTAssertEqual(firstOutcome, .cancelled)
        XCTAssertEqual(presentCount, 1)

        // 2. Another panel (e.g. Backup Export / Import Audio) opens while diagnostic export is preparing:
        // the new panel wins immediately, and the stale diagnostic export cancels silently instead of
        // producing a delayed spurious "Another file dialog is already open" error.
        let supersededTask = Task { @MainActor in
            await SupportDiagnostics.exportReportInteractively(
                windowMinutes: 5,
                presenter: presenter,
                collect: { minutes in
                    collectCount += 1
                    await withCheckedContinuation { continuation in
                        releaseFirstCollect = continuation
                    }
                    return SupportDiagnostics.DiagnosticReport(
                        generatedAt: Date(), summary: "stale", entries: [],
                        logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                    )
                },
                presentPanel: { _ in
                    presentCount += 1
                    return .cancelled
                }
            )
        }
        while releaseFirstCollect == nil {
            await Task.yield()
        }

        let otherPanel = FakeAsyncFilePanel()
        let selectedURL = URL(fileURLWithPath: "/tmp/backup.zip")
        otherPanel.selectedURL = selectedURL
        let otherTask = Task { @MainActor in
            await presenter.presentOutcome(otherPanel, preferredWindow: nil)
        }
        while otherPanel.modelessCallCount == 0 {
            await Task.yield()
        }
        // Release the superseded diagnostic export while the other panel is still open.
        releaseFirstCollect?.resume()
        releaseFirstCollect = nil
        let supersededOutcome = await supersededTask.value
        XCTAssertEqual(supersededOutcome, .cancelled)
        XCTAssertEqual(presentCount, 1)

        otherPanel.complete(with: .OK)
        let otherOutcome = await otherTask.value
        XCTAssertEqual(otherOutcome, .selected(selectedURL))
    }

    func testDiagnosticExportFailsFastWhileAnotherPanelIsOpenWithoutCollectingLogs() async {
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in }
        )
        let openPanel = FakeAsyncFilePanel()
        let openTask = Task { @MainActor in
            await presenter.presentOutcome(openPanel, preferredWindow: nil)
        }
        while openPanel.modelessCallCount == 0 {
            await Task.yield()
        }

        var collectCount = 0
        var presentCount = 0
        let outcome = await SupportDiagnostics.exportReportInteractively(
            windowMinutes: 5,
            presenter: presenter,
            collect: { minutes in
                collectCount += 1
                return SupportDiagnostics.DiagnosticReport(
                    generatedAt: Date(), summary: "should-not-run", entries: [],
                    logCollectionError: nil, windowMinutes: minutes, redactedForHIPAA: false
                )
            },
            presentPanel: { _ in
                presentCount += 1
                return .cancelled
            }
        )
        XCTAssertEqual(outcome, .alreadyPresenting)
        XCTAssertEqual(collectCount, 0)
        XCTAssertEqual(presentCount, 0)
        XCTAssertEqual(openPanel.focusCallCount, 1)

        openPanel.complete(with: .cancel)
        _ = await openTask.value
    }

    func testQueuedFilePanelRPCsDroppedWhenWindowClosesBeforeTaskRuns() async {
        let appState = AppState()
        let bridge = WebUIBridge(appState: appState, surface: .main)
        var presentedCount = 0
        bridge.presentFilePanelHandler = { _, _ in
            presentedCount += 1
            return .cancelled
        }

        for rpc in [WebUIBridge.RPCMethod.appExportDiagnostics, .meetingsImportAudio, .backupExportLocal, .backupImportLocal, .commandsPickFolder] {
            bridge.setVisible(true)
            let replied = expectation(description: "reply for \(rpc.rawValue)")
            var replyError: String?
            bridge.enqueueScriptRPC(rpc, params: [:]) { _, err in
                replyError = err
                replied.fulfill()
            }
            // Close the window before the queued MainActor task executes.
            bridge.setVisible(false)
            await fulfillment(of: [replied], timeout: 5)
            XCTAssertEqual(replyError, WeakScriptMessageHandlerProxy.unavailableMessage, rpc.rawValue)
        }
        XCTAssertEqual(presentedCount, 0)
    }

    // MARK: - Call-site wiring

    func testSupportDiagnosticsExportUsesAsyncPanelHandlerAndDistinguishesBusy() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cancelledOutcome = await SupportDiagnostics.exportReportInteractively(windowMinutes: 5, presentPanel: { panel in
            XCTAssertEqual(panel.title, "Export Diagnostic Report")
            XCTAssertEqual(panel.allowedContentTypes, [.plainText])
            return .cancelled
        })
        XCTAssertEqual(cancelledOutcome, .cancelled)

        let busyOutcome = await SupportDiagnostics.exportReportInteractively(windowMinutes: 5, presentPanel: { _ in
            return .alreadyPresenting
        })
        XCTAssertEqual(busyOutcome, .alreadyPresenting)

        let failedOutcome = await SupportDiagnostics.exportReportInteractively(windowMinutes: 5, presentPanel: { _ in
            return .failed(FilePanelPresenter.panelFailedErrorDescription)
        })
        XCTAssertEqual(failedOutcome, .failed(FilePanelPresenter.panelFailedErrorDescription))

        let destination = tempDir.appendingPathComponent("diag.txt")
        let savedOutcome = await SupportDiagnostics.exportReportInteractively(windowMinutes: 5, presentPanel: { panel in
            XCTAssertTrue(panel.nameFieldStringValue.hasSuffix(".txt"))
            return .selected(destination)
        })
        XCTAssertEqual(savedOutcome, .saved(destination))
        let contents = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(contents.contains("Resonant Diagnostic Report"))
    }

    func testWebUIBridgeFilePanelRPCsRouteThroughAsyncHandler() async throws {
        let appState = AppState()
        let bridge = WebUIBridge(appState: appState, surface: .main)
        var capturedTitles: [String] = []
        var capturedAllowDirs: [Bool] = []

        bridge.presentFilePanelHandler = { panel, _ in
            capturedTitles.append(panel.title)
            if let openPanel = panel as? NSOpenPanel {
                capturedAllowDirs.append(openPanel.canChooseDirectories)
                if openPanel.canChooseDirectories {
                    return .selected(URL(fileURLWithPath: "/tmp/chosen-folder"))
                }
            }
            return .cancelled
        }

        let importRes = try await bridge.handle(method: "meetings.importAudio", params: [:])
        let importData = try JSONEncoder().encode(importRes)
        let importJSON = try JSONSerialization.jsonObject(with: importData) as? [String: Any]
        XCTAssertEqual(importJSON?["ok"] as? Bool, false)

        let exportRes = try await bridge.handle(method: "backup.exportLocal", params: [:])
        let exportData = try JSONEncoder().encode(exportRes)
        let exportJSON = try JSONSerialization.jsonObject(with: exportData) as? [String: Any]
        XCTAssertEqual(exportJSON?["cancelled"] as? Bool, true)

        let importBackupRes = try await bridge.handle(method: "backup.importLocal", params: [:])
        let importBackupData = try JSONEncoder().encode(importBackupRes)
        let importBackupJSON = try JSONSerialization.jsonObject(with: importBackupData) as? [String: Any]
        XCTAssertEqual(importBackupJSON?["cancelled"] as? Bool, true)

        let folderRes = try await bridge.handle(method: "commands.pickFolder", params: [:])
        let folderData = try JSONEncoder().encode(folderRes)
        let folderJSON = try JSONSerialization.jsonObject(with: folderData) as? [String: Any]
        XCTAssertEqual(folderJSON?["path"] as? String, "/tmp/chosen-folder")

        XCTAssertEqual(capturedTitles.prefix(3), [
            "Import Meeting Recording",
            "Export Resonant Backup",
            "Import Resonant Backup",
        ])
        XCTAssertEqual(capturedAllowDirs, [false, false, true])
    }

    func testWebUIBridgeFilePanelRPCsThrowBusyErrorWhenAnotherDialogIsOpen() async {
        let appState = AppState()
        let bridge = WebUIBridge(appState: appState, surface: .main)
        bridge.presentFilePanelHandler = { _, _ in .alreadyPresenting }

        for method in ["meetings.importAudio", "backup.exportLocal", "backup.importLocal", "commands.pickFolder", "app.exportDiagnostics"] {
            do {
                _ = try await bridge.handle(method: method, params: [:])
                XCTFail("Expected BridgeError for busy file panel on \(method)")
            } catch let error as WebUIBridge.BridgeError {
                XCTAssertEqual(error.errorDescription, FilePanelPresenter.busyErrorDescription, method)
            } catch {
                XCTFail("Unexpected error type on \(method): \(error)")
            }
        }
    }

    func testWebUIBridgeExportDiagnosticsPropagatesCancelAndBusy() async throws {
        let appState = AppState()
        let bridge = WebUIBridge(appState: appState, surface: .main)
        var receivedTitle: String?
        bridge.presentFilePanelHandler = { panel, _ in
            receivedTitle = panel.title
            return .cancelled
        }

        let cancelled = try await bridge.handle(method: "app.exportDiagnostics", params: [:])
        let data = try JSONEncoder().encode(cancelled)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["ok"] as? Bool, false)
        XCTAssertEqual(receivedTitle, "Export Diagnostic Report")

        // Verify real FilePanelPresenter -> WebUIBridge.unwrapFilePanelOutcome busy error end-to-end.
        let presenter = FilePanelPresenter(
            sheetHostEligibility: { _ in false },
            fallbackWindows: { [] },
            activateApp: {},
            bringHostWindowFront: { _ in },
            notificationCenter: NotificationCenter()
        )
        let openPanel = FakeAsyncFilePanel(selectedURL: URL(fileURLWithPath: "/tmp/a.txt"))
        let secondPanel = FakeAsyncFilePanel()
        let firstTask = Task { @MainActor in await presenter.presentOutcome(openPanel) }
        await Task.yield()

        let busyOutcome = await presenter.presentOutcome(secondPanel)
        XCTAssertThrowsError(try WebUIBridge.unwrapFilePanelOutcome(busyOutcome)) { error in
            XCTAssertEqual((error as? WebUIBridge.BridgeError)?.errorDescription, FilePanelPresenter.busyErrorDescription)
        }
        openPanel.complete(with: .OK)
        let firstOutcome = await firstTask.value
        XCTAssertEqual(try WebUIBridge.unwrapFilePanelOutcome(firstOutcome), openPanel.selectedURL)
    }

    // MARK: - Source-level regression guard (APPLE-IOS-147)

    /// Strips `//` and nested `/* ... */` Swift comments while respecting single-line,
    /// multiline (`"""`), and extended-delimiter (`#"..."#`) string literals so `/*` or `//`
    /// inside strings never swallows subsequent code.
    ///
    /// When `stripStringContents` is `false`, string literal contents are preserved so
    /// interpolations like `"\(panel.runModal())"` remain visible. When `true`, non-newline
    /// string body characters (outside `\(...)` interpolations) are replaced with spaces
    /// (keeping 1:1 character offsets) so braces inside strings cannot spoof scope tracking.
    private static func stripSwiftComments(from source: String, stripStringContents: Bool = false) -> String {
        enum State {
            case code
            case string(hashes: Int, multiline: Bool)
            case regex(hashes: Int)
        }

        var result = ""
        result.reserveCapacity(source.count)
        let chars = Array(source)
        let count = chars.count
        var i = 0
        var blockDepth = 0
        var stack: [State] = [.code]
        var interpolationParenDepth: [Int] = []

        func hasPrefix(_ offset: Int, _ char: Character, times: Int) -> Bool {
            guard offset + times <= count else { return false }
            for k in 0..<times where chars[offset + k] != char { return false }
            return true
        }

        func appendStringChar(_ ch: Character) {
            if stripStringContents && ch != "\n" {
                for _ in 0..<ch.utf16.count {
                    result.append(" ")
                }
            } else {
                result.append(ch)
            }
        }

        while i < count {
            if blockDepth > 0 {
                if i + 1 < count && chars[i] == "/" && chars[i + 1] == "*" {
                    blockDepth += 1
                    i += 2
                } else if i + 1 < count && chars[i] == "*" && chars[i + 1] == "/" {
                    blockDepth -= 1
                    i += 2
                } else {
                    if chars[i] == "\n" { result.append("\n") }
                    i += 1
                }
                continue
            }

            switch stack.last ?? .code {
            case .code:
                if i + 1 < count && chars[i] == "/" && chars[i + 1] == "/" {
                    while i < count && chars[i] != "\n" { i += 1 }
                    continue
                }
                if i + 1 < count && chars[i] == "/" && chars[i + 1] == "*" {
                    blockDepth = 1
                    i += 2
                    continue
                }
                if chars[i] == "(" && !interpolationParenDepth.isEmpty {
                    interpolationParenDepth[interpolationParenDepth.count - 1] += 1
                    result.append(chars[i])
                    i += 1
                    continue
                }
                if chars[i] == ")" && !interpolationParenDepth.isEmpty {
                    interpolationParenDepth[interpolationParenDepth.count - 1] -= 1
                    result.append(chars[i])
                    i += 1
                    if interpolationParenDepth.last == 0 {
                        interpolationParenDepth.removeLast()
                        _ = stack.popLast()
                    }
                    continue
                }
                // Check for raw/normal string (`#*"""` / `#*"`) or extended regex literal (`#+/`)
                var hashes = 0
                while i + hashes < count && chars[i + hashes] == "#" {
                    hashes += 1
                }
                let q = i + hashes
                if q < count && chars[q] == "\"" {
                    let multiline = hasPrefix(q, "\"", times: 3)
                    let tokenLen = hashes + (multiline ? 3 : 1)
                    for k in 0..<tokenLen { result.append(chars[i + k]) }
                    stack.append(.string(hashes: hashes, multiline: multiline))
                    i += tokenLen
                    continue
                }
                if hashes > 0 && q < count && chars[q] == "/" {
                    let tokenLen = hashes + 1
                    for k in 0..<tokenLen { result.append(chars[i + k]) }
                    stack.append(.regex(hashes: hashes))
                    i += tokenLen
                    continue
                }
                result.append(chars[i])
                i += 1

            case .regex(let hashes):
                if chars[i] == "\\" && i + 1 < count {
                    appendStringChar(chars[i])
                    appendStringChar(chars[i + 1])
                    i += 2
                    continue
                }
                if chars[i] == "/" && hasPrefix(i + 1, "#", times: hashes) {
                    let tokenLen = 1 + hashes
                    for k in 0..<tokenLen { result.append(chars[i + k]) }
                    _ = stack.popLast()
                    i += tokenLen
                    continue
                }
                appendStringChar(chars[i])
                i += 1

            case .string(let hashes, let multiline):
                // Escape sequence `\#*...` (including string interpolation `\#*(`)
                if chars[i] == "\\" && hasPrefix(i + 1, "#", times: hashes) {
                    let afterHashes = i + 1 + hashes
                    if afterHashes < count && chars[afterHashes] == "(" {
                        let tokenLen = 1 + hashes + 1
                        for k in 0..<tokenLen { result.append(chars[i + k]) }
                        stack.append(.code)
                        interpolationParenDepth.append(1)
                        i += tokenLen
                        continue
                    }
                    let tokenLen = min(count - i, 1 + hashes + 1)
                    for k in 0..<tokenLen { appendStringChar(chars[i + k]) }
                    i += tokenLen
                    continue
                }
                if multiline {
                    if hasPrefix(i, "\"", times: 3) && hasPrefix(i + 3, "#", times: hashes) {
                        let tokenLen = 3 + hashes
                        for k in 0..<tokenLen { result.append(chars[i + k]) }
                        _ = stack.popLast()
                        i += tokenLen
                        continue
                    }
                } else {
                    if chars[i] == "\"" && hasPrefix(i + 1, "#", times: hashes) {
                        let tokenLen = 1 + hashes
                        for k in 0..<tokenLen { result.append(chars[i + k]) }
                        _ = stack.popLast()
                        i += tokenLen
                        continue
                    }
                }
                appendStringChar(chars[i])
                i += 1
            }
        }
        return result
    }

    /// Scans any Swift source file for forbidden `runModal` usage (including tear-offs like
    /// `let run = panel.runModal`, string-comment tricks like `let glob = "/*"`, string
    /// interpolations like `"\(panel.runModal())"`, `NSAlert` type shadowing, and factory-returned panels).
    /// Only direct local `alert.runModal()` inside `Sources/Resonant/App/AppDelegate.swift`
    /// where `alert` is bound by `let alert = NSAlert()` inside one of the 5 explicitly allowlisted
    /// `AppDelegate` member functions is allowlisted.
    private static func fileContainsForbiddenRunModal(relativePath: String, source: String) -> Bool {
        let code = stripSwiftComments(from: source, stripStringContents: false)
        let nsAlertShadowPattern = try! NSRegularExpression(pattern: #"\b(?:typealias|class|struct|enum)\s+NSAlert\b"#)
        let fullRange = NSRange(code.startIndex..<code.endIndex, in: code)
        if nsAlertShadowPattern.firstMatch(in: code, range: fullRange) != nil {
            return true
        }

        let runModalToken = try! NSRegularExpression(pattern: #"\brunModal\b"#)
        let matches = runModalToken.matches(in: code, range: fullRange)
        guard !matches.isEmpty else { return false }

        guard relativePath == "Sources/Resonant/App/AppDelegate.swift",
              !code.contains("NSOpenPanel"),
              !code.contains("NSSavePanel") else {
            return true
        }

        let allowedAlertCall = try! NSRegularExpression(pattern: #"(?<![.\w])alert\.runModal\s*\(\s*\)"#)
        let allowedMatches = allowedAlertCall.matches(in: code, range: fullRange)
        guard allowedMatches.count == matches.count,
              matches.allSatisfy({ token in
                  allowedMatches.contains { NSIntersectionRange($0.range, token.range).length == token.range.length }
              }) else {
            return true
        }

        // Verify every `alert.runModal()` in Sources/Resonant/App/AppDelegate.swift is:
        // 1. Bound by an immutable `let alert = NSAlert()` (no `var`, no `: AnyObject` erasure,
        //    so direct, tuple, and `inout` reassignments are impossible in Swift) in the SAME
        //    lexical block (no intervening `{` or shadowing binding).
        // 2. Inside one of the 5 explicitly allowlisted dev/pre-launch member functions owned
        //    directly by `class AppDelegate` or `extension AppDelegate` (never a nested local
        //    `func` or another type, and at most one `alert.runModal()` per allowlisted function).
        // Uses `stripStringContents: true` so braces inside strings/regexes cannot spoof scope.
        let allowedAppDelegateAlertFunctions: Set<String> = [
            "verifyDevTelemetryPipeline",
            "sendDevTestSentryException",
            "triggerDevTestCrash",
            "presentInstallLocationWarningIfNeeded",
            "presentInstallFailure",
        ]
        let structural = stripSwiftComments(from: source, stripStringContents: true)
        let structuralNS = structural as NSString
        let strictLetAlertPattern = try! NSRegularExpression(pattern: #"^\s*let\s+alert\s*=\s*NSAlert\s*\(\s*\)\s*$"#)
        let anyAlertDeclPattern = try! NSRegularExpression(pattern: #"\b(?:let|var)\s+alert\b"#)
        let alertShadowPattern = try! NSRegularExpression(pattern: #"\b(?:for|case\s+let|catch\s+let|if\s+let|guard\s+let|if\s+case\s+let|guard\s+case\s+let|while\s+case\s+let)\s+alert\b|\balert\b[^\n;]*\bin\b"#)
        let funcDeclPattern = try! NSRegularExpression(pattern: #"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\b"#)
        let appDelegateOwnerPattern = try! NSRegularExpression(pattern: #"\b(?:class|extension)\s+AppDelegate\b"#)

        var seenAllowedFunctions: Set<String> = []

        for match in allowedMatches {
            let prefix = structuralNS.substring(to: match.range.location)
            let lines = prefix.components(separatedBy: .newlines)
            var foundNSAlertBinding = false
            var enclosingFunctionName: String?
            var funcHeaderLineIndex: Int?
            var braceBalance = 0 // closing '}' increments, opening '{' decrements while walking backward

            for (revOffset, line) in lines.reversed().enumerated() {
                let lineIndex = lines.count - 1 - revOffset
                for ch in line.reversed() {
                    if ch == "}" {
                        braceBalance += 1
                    } else if ch == "{" {
                        braceBalance -= 1
                        if !foundNSAlertBinding && braceBalance < 0 {
                            return true
                        }
                        if braceBalance < -1 {
                            return true
                        }
                    }
                }
                let lineRange = NSRange(line.startIndex..<line.endIndex, in: line)
                if !foundNSAlertBinding {
                    if braceBalance == 0 {
                        if alertShadowPattern.firstMatch(in: line, range: lineRange) != nil {
                            return true
                        }
                        if strictLetAlertPattern.firstMatch(in: line, range: lineRange) != nil {
                            foundNSAlertBinding = true
                        } else if anyAlertDeclPattern.firstMatch(in: line, range: lineRange) != nil {
                            return true
                        }
                    }
                    if funcDeclPattern.firstMatch(in: line, range: lineRange) != nil {
                        return true
                    }
                } else if braceBalance == -1,
                          let fnMatch = funcDeclPattern.firstMatch(in: line, range: lineRange) {
                    enclosingFunctionName = (line as NSString).substring(with: fnMatch.range(at: 1))
                    funcHeaderLineIndex = lineIndex
                    break
                }
            }

            guard foundNSAlertBinding,
                  let fnName = enclosingFunctionName,
                  let headerIdx = funcHeaderLineIndex,
                  allowedAppDelegateAlertFunctions.contains(fnName),
                  seenAllowedFunctions.insert(fnName).inserted else {
                return true
            }

            // Confirm the enclosing function is a direct member of `class AppDelegate` or
            // `extension AppDelegate` (brace depth before the `func` header must be 1, and
            // the enclosing depth-0 declaration opening that `{` must be `AppDelegate`).
            var depthBeforeFunc = 0
            var depthZeroOwnerLine: String?
            for idx in 0..<headerIdx {
                let line = lines[idx]
                let depthAtLineStart = depthBeforeFunc
                for ch in line {
                    if ch == "{" { depthBeforeFunc += 1 }
                    else if ch == "}" { depthBeforeFunc -= 1 }
                }
                if depthAtLineStart == 0 && depthBeforeFunc == 1 {
                    depthZeroOwnerLine = line
                }
            }
            guard depthBeforeFunc == 1,
                  let ownerLine = depthZeroOwnerLine else {
                return true
            }
            let ownerRange = NSRange(ownerLine.startIndex..<ownerLine.endIndex, in: ownerLine)
            if appDelegateOwnerPattern.firstMatch(in: ownerLine, range: ownerRange) == nil {
                return true
            }
        }
        return false
    }

    func testRunModalScannerCatchesTearOffsFactoryCallersAndStringTricks() {
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/AnyFile.swift",
            source: """
                let savePanel = NSSavePanel()
                _ = savePanel.runModal()
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/TearOff.swift",
            source: """
                let panel = NSSavePanel()
                let run = panel.runModal
                _ = run()
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/CallerWithoutPanelTypeName.swift",
            source: """
                let panel = makeOpenPanel()
                _ = panel.runModal()
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/StringSlashStarTrick.swift",
            source: """
                let glob = "/*"
                let panel = makeOpenPanel()
                panel.runModal()
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/RawStringSlashStarTrick.swift",
            source: #"""
                let raw = #"/* not a comment"#
                let panel = makeOpenPanel()
                panel.runModal()
                """#
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/ExtendedRegexSlashStarTrick.swift",
            source: #"""
                let re = #/a/*x/#
                let panel = makeOpenPanel()
                panel.runModal()
                """#
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/EscapedRegexDelimiterTrick.swift",
            source: #"""
                let re = #/a\/#/*x/#
                let panel = makeOpenPanel()
                panel.runModal()
                """#
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/InterpolationCall.swift",
            source: #"""
                let s = "\(makeOpenPanel().runModal())"
                """#
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/AppModal.swift",
            source: """
                let dialog = makeSavePanel()
                _ = NSApp.runModal(for: dialog)
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/Support/PanelShadow.swift",
            source: """
                extension AppDelegate {
                    typealias NSAlert = NSOpenPanel
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func sneaky() {
                        let alert = makeOpenPanel()
                        alert.runModal()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func sneakyReassign() {
                        var alert: AnyObject = NSAlert()
                        alert = makeOpenPanel()
                        alert.runModal()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func sneakyClosureShadow() {
                        let alert = NSAlert()
                        [makeOpenPanel()].forEach { alert in
                            alert.runModal()
                        }
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func sneakyStringBraceShadow() {
                        let alert = NSAlert()
                        if case let alert? = Optional(makeOpenPanel()) {
                            let braces = "}"
                            alert.runModal()
                        }
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                final class AppDelegate {
                    func presentInstallFailure() {
                        let alert = NSAlert()
                        let s = "😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀😀"
                        [makeOpenPanel()].forEach { alert
                            in
                            alert.runModal()
                        }
                    }
                }
                """
        ))
        XCTAssertFalse(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/Support/FilePanelPresenter.swift",
            source: """
                // Never call savePanel.runModal() or panel.runModal on NSSavePanel.
                /* NSOpenPanel().runModal() */
                let panel = NSSavePanel()
                await FilePanelPresenter.shared.presentOutcome(panel)
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func exportDiagnosticReport() {
                        let alert = NSAlert()
                        alert.messageText = "Could Not Export Diagnostic Report"
                        alert.runModal()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func presentInstallFailure() {
                        var alert: AnyObject = NSAlert()
                        var other: AnyObject = NSAlert()
                        (alert, other) = (makeOpenPanel(), other)
                        _ = alert.runModal()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func presentInstallFailure() {
                        let alert = NSAlert()
                        _ = self.alert.runModal()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func exportDiagnosticReport() {
                        func presentInstallFailure() {
                            let alert = NSAlert()
                            alert.runModal()
                        }
                        presentInstallFailure()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                final class OtherType {
                    func presentInstallFailure() {
                        let alert = NSAlert()
                        alert.runModal()
                    }
                }
                """
        ))
        XCTAssertTrue(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/Support/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func presentInstallFailure() {
                        let alert = NSAlert()
                        alert.runModal()
                    }
                }
                """
        ))
        XCTAssertFalse(Self.fileContainsForbiddenRunModal(
            relativePath: "Sources/Resonant/App/AppDelegate.swift",
            source: """
                class AppDelegate {
                    func presentInstallFailure() {
                        let alert = NSAlert()
                        alert.messageText = "Could Not Move Resonant"
                        alert.runModal()
                    }
                }
                """
        ))
    }

    func testNoFilePanelCallsRunModalInAppSources() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourcesDir = repoRoot.appendingPathComponent("Sources/Resonant", isDirectory: true)
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sourcesDir, includingPropertiesForKeys: nil))

        var violations: [String] = []
        let rootPrefix = repoRoot.path.hasSuffix("/") ? repoRoot.path : repoRoot.path + "/"
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            let relPath = fileURL.path.hasPrefix(rootPrefix) ? String(fileURL.path.dropFirst(rootPrefix.count)) : fileURL.lastPathComponent
            if Self.fileContainsForbiddenRunModal(relativePath: relPath, source: text) {
                violations.append(relPath)
            }
        }

        XCTAssertTrue(
            violations.isEmpty,
            "NSSavePanel/NSOpenPanel must use async FilePanelPresenter instead of runModal() (APPLE-IOS-147): \(violations)"
        )
    }
}
