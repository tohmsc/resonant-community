import Foundation
import XCTest
@testable import Resonant

@MainActor
final class AppLaunchCoordinatorTests: XCTestCase {

    func testCompletePostWindowLaunchWiresSynchronouslyAndReturnsWithoutBlockingOnSlowTasks() async {
        let coordinator = AppLaunchCoordinator()
        var wiredSynchronously = false

        var maintenanceStarted = false
        var modelStarted = false
        var meetingStarted = false
        var maintenanceFinished = false
        var modelFinished = false
        var meetingFinished = false

        var maintenanceGate: CheckedContinuation<Void, Never>?
        var modelGate: CheckedContinuation<Void, Never>?
        var meetingGate: CheckedContinuation<Void, Never>?

        coordinator.completePostWindowLaunch(
            wireObserversAndServices: {
                wiredSynchronously = true
            },
            runMaintenance: {
                maintenanceStarted = true
                await withCheckedContinuation { continuation in
                    maintenanceGate = continuation
                }
                maintenanceFinished = true
            },
            runModelPreparation: {
                modelStarted = true
                await withCheckedContinuation { continuation in
                    modelGate = continuation
                }
                modelFinished = true
            },
            runMeetingBootstrap: {
                meetingStarted = true
                await withCheckedContinuation { continuation in
                    meetingGate = continuation
                }
                meetingFinished = true
            }
        )

        XCTAssertTrue(wiredSynchronously, "Observers and services must wire synchronously before returning")
        XCTAssertTrue(coordinator.hasActiveTasks)

        // Yield until all three background launch tasks reach their continuations.
        for _ in 0..<20 where !(maintenanceStarted && modelStarted && meetingStarted) {
            await Task.yield()
        }
        XCTAssertTrue(maintenanceStarted)
        XCTAssertTrue(modelStarted)
        XCTAssertTrue(meetingStarted)
        XCTAssertFalse(maintenanceFinished)
        XCTAssertFalse(modelFinished)
        XCTAssertFalse(meetingFinished)

        maintenanceGate?.resume()
        modelGate?.resume()
        meetingGate?.resume()

        await coordinator.maintenanceTask?.value
        await coordinator.modelPreparationTask?.value
        await coordinator.meetingBootstrapTask?.value

        XCTAssertTrue(maintenanceFinished)
        XCTAssertTrue(modelFinished)
        XCTAssertTrue(meetingFinished)
        XCTAssertFalse(coordinator.hasActiveTasks)
    }

    func testCancelAllCancelsAllInFlightLaunchTasks() async {
        let coordinator = AppLaunchCoordinator()

        var maintenanceCancelled = false
        var modelCancelled = false
        var meetingCancelled = false

        let maintenanceEntered = expectation(description: "maintenance started")
        let modelEntered = expectation(description: "model preparation started")
        let meetingEntered = expectation(description: "meeting bootstrap started")

        let maintenanceExited = expectation(description: "maintenance exited")
        let modelExited = expectation(description: "model preparation exited")
        let meetingExited = expectation(description: "meeting bootstrap exited")

        coordinator.completePostWindowLaunch(
            wireObserversAndServices: {},
            runMaintenance: {
                maintenanceEntered.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                maintenanceCancelled = Task.isCancelled
                maintenanceExited.fulfill()
            },
            runModelPreparation: {
                modelEntered.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                modelCancelled = Task.isCancelled
                modelExited.fulfill()
            },
            runMeetingBootstrap: {
                meetingEntered.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                meetingCancelled = Task.isCancelled
                meetingExited.fulfill()
            }
        )

        await fulfillment(of: [maintenanceEntered, modelEntered, meetingEntered], timeout: 2.0)

        coordinator.cancelAll()
        XCTAssertFalse(coordinator.hasActiveTasks)

        await fulfillment(of: [maintenanceExited, modelExited, meetingExited], timeout: 2.0)
        XCTAssertTrue(maintenanceCancelled)
        XCTAssertTrue(modelCancelled)
        XCTAssertTrue(meetingCancelled)
    }

    func testCompletePostWindowLaunchIsNoOpAfterShutdown() {
        let coordinator = AppLaunchCoordinator()
        coordinator.cancelAll()

        var didWire = false
        var didRunMaintenance = false
        var didRunModel = false
        var didRunMeeting = false

        coordinator.completePostWindowLaunch(
            wireObserversAndServices: { didWire = true },
            runMaintenance: { didRunMaintenance = true },
            runModelPreparation: { didRunModel = true },
            runMeetingBootstrap: { didRunMeeting = true }
        )

        XCTAssertFalse(didWire)
        XCTAssertFalse(didRunMaintenance)
        XCTAssertFalse(didRunModel)
        XCTAssertFalse(didRunMeeting)
        XCTAssertFalse(coordinator.hasActiveTasks)
    }

    func testModelWarmingNotchPolicyDoesNotClobberUnrelatedNoticesOrRecording() {
        XCTAssertTrue(AppState.canUpdateModelWarmingNotchSurface(currentState: .idle))
        XCTAssertTrue(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .notice(NotchOverlayState.Notice(
                    title: AppState.modelWarmingNoticeTitle,
                    detail: "Loading local model · 90%",
                    icon: "hourglass"
                ))
            )
        )

        XCTAssertFalse(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .notice(NotchOverlayState.Notice(
                    title: "History was reset",
                    detail: "Backup kept",
                    icon: "exclamationmark.triangle"
                ))
            )
        )
        XCTAssertFalse(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .notice(NotchOverlayState.Notice(
                    title: "Recovered 1 meeting",
                    detail: "Saved 120 words",
                    icon: "arrow.counterclockwise"
                ))
            )
        )
        XCTAssertFalse(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .recording(mode: .dictation, level: 0.4, elapsed: 1.0)
            )
        )
        XCTAssertFalse(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .processing(progress: 0.5, stage: "Transcribing")
            )
        )
        XCTAssertFalse(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .hotMic(level: 0.1, liveText: "")
            )
        )
        XCTAssertFalse(
            AppState.canUpdateModelWarmingNotchSurface(
                currentState: .error(message: "Failed", subtype: .model)
            )
        )
    }

    func testLaunchModelPreparationFailurePreservesRecordingAndUnrelatedNotices() async {
        struct StubModelError: Error {}

        // 1. Active recording started while model preparation is in flight must not be replaced by error.
        let recordingNotch = NotchCoordinator()
        let recordingResult = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: recordingNotch,
            isShuttingDown: { false },
            showWarming: { _ in
                recordingNotch.showNotice(
                    NotchOverlayState.Notice(title: AppState.modelWarmingNoticeTitle, detail: nil, icon: "hourglass")
                )
            },
            prepareActive: {
                recordingNotch.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1.0))
                throw StubModelError()
            },
            recoverInterruptedCapture: { false },
            isActiveModelReady: { false }
        )
        XCTAssertFalse(recordingResult)
        XCTAssertEqual(recordingNotch.state, .recording(mode: .dictation, level: 0.4, elapsed: 1.0))

        // 2. Recovery notice surfaced after prepareActive failure must not be replaced by error.
        let recoveredNotch = NotchCoordinator()
        let recoveryNotice = NotchOverlayState.Notice(
            title: "Interrupted recording set aside",
            detail: "Saved",
            icon: "exclamationmark.arrow.triangle.2.circlepath"
        )
        let recoveredResult = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: recoveredNotch,
            isShuttingDown: { false },
            showWarming: { _ in
                recoveredNotch.showNotice(
                    NotchOverlayState.Notice(title: AppState.modelWarmingNoticeTitle, detail: nil, icon: "hourglass")
                )
            },
            prepareActive: {
                throw StubModelError()
            },
            recoverInterruptedCapture: {
                recoveredNotch.showNotice(recoveryNotice, timeout: .seconds(7))
                return true
            },
            isActiveModelReady: { false }
        )
        XCTAssertFalse(recoveredResult)
        XCTAssertEqual(recoveredNotch.state, .notice(recoveryNotice))

        // 3. Unrelated notice present during failure must be preserved even if recovery returns false.
        let unrelatedNotch = NotchCoordinator()
        let unrelatedNotice = NotchOverlayState.Notice(
            title: "History was reset",
            detail: "Backup kept",
            icon: "exclamationmark.triangle"
        )
        unrelatedNotch.showNotice(unrelatedNotice, timeout: .seconds(5))
        let unrelatedResult = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: unrelatedNotch,
            isShuttingDown: { false },
            showWarming: { _ in },
            prepareActive: {
                throw StubModelError()
            },
            recoverInterruptedCapture: { false },
            isActiveModelReady: { false }
        )
        XCTAssertFalse(unrelatedResult)
        XCTAssertEqual(unrelatedNotch.state, .notice(unrelatedNotice))

        // 4. Owned model-warming notch transitions to model error when recovery didn't claim it.
        let ownedNotch = NotchCoordinator()
        let ownedResult = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: ownedNotch,
            isShuttingDown: { false },
            showWarming: { _ in
                ownedNotch.showNotice(
                    NotchOverlayState.Notice(title: AppState.modelWarmingNoticeTitle, detail: nil, icon: "hourglass")
                )
            },
            prepareActive: {
                throw StubModelError()
            },
            recoverInterruptedCapture: { false },
            isActiveModelReady: { false }
        )
        XCTAssertFalse(ownedResult)
        XCTAssertEqual(ownedNotch.state, .error(message: "Model failed to load", subtype: .model))

        // 5. Cancellation does not display a model error.
        let cancelledNotch = NotchCoordinator()
        let cancelledResult = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: cancelledNotch,
            isShuttingDown: { false },
            showWarming: { _ in
                cancelledNotch.showNotice(
                    NotchOverlayState.Notice(title: AppState.modelWarmingNoticeTitle, detail: nil, icon: "hourglass")
                )
            },
            prepareActive: {
                throw CancellationError()
            },
            recoverInterruptedCapture: { XCTFail("Should not recover after CancellationError"); return false },
            isActiveModelReady: { false }
        )
        XCTAssertFalse(cancelledResult)
        if case .error = cancelledNotch.state {
            XCTFail("Cancellation must not transition notch to .error")
        }
    }

    func testLaunchModelPreparationWithoutShowWarmingKeepsNotchIdleUntilReady() async {
        let notch = NotchCoordinator()
        notch.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        var stateObservedDuringPrepare: NotchOverlayState?
        var isLoaded = false

        let succeeded = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: notch,
            isShuttingDown: { false },
            prepareActive: {
                stateObservedDuringPrepare = notch.state
                isLoaded = true
            },
            recoverInterruptedCapture: { false },
            isActiveModelReady: { isLoaded }
        )

        XCTAssertTrue(succeeded)
        XCTAssertEqual(stateObservedDuringPrepare, .idle)
        XCTAssertEqual(notch.state, .idle)
    }

    func testLaunchModelPreparationWithShowWarmingShowsReadyBannerAfterWarming() async {
        let notch = NotchCoordinator()
        notch.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        var isLoaded = false

        let succeeded = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: notch,
            isShuttingDown: { false },
            showWarming: { _ in
                notch.showNotice(
                    NotchOverlayState.Notice(title: AppState.modelWarmingNoticeTitle, detail: nil, icon: "hourglass")
                )
            },
            prepareActive: {
                isLoaded = true
            },
            recoverInterruptedCapture: { false },
            isActiveModelReady: { isLoaded }
        )

        XCTAssertTrue(succeeded)
        XCTAssertEqual(notch.state, .done(text: "Local model ready"))
    }

    func testHotMicActivationDefersOnlyWhileOnboardedLaunchModelPreparationIsInFlight() {
        XCTAssertTrue(
            AppState.shouldDeferHotMicActivationUntilLaunchModelReady(
                modelIsReady: false,
                onboardingCompleted: true,
                launchModelPreparationInFlight: true
            )
        )
        XCTAssertFalse(
            AppState.shouldDeferHotMicActivationUntilLaunchModelReady(
                modelIsReady: true,
                onboardingCompleted: true,
                launchModelPreparationInFlight: true
            )
        )
        XCTAssertFalse(
            AppState.shouldDeferHotMicActivationUntilLaunchModelReady(
                modelIsReady: false,
                onboardingCompleted: false,
                launchModelPreparationInFlight: true
            )
        )
        XCTAssertFalse(
            AppState.shouldDeferHotMicActivationUntilLaunchModelReady(
                modelIsReady: false,
                onboardingCompleted: true,
                launchModelPreparationInFlight: false
            )
        )
    }

    func testLaunchModelPreparationFailureSuppressesBannerWhenSelectionChangedBeforeErrorPresentation() async {
        struct StubModelError: Error {}

        let notch = NotchCoordinator()
        var recovered = false
        let result = await AppState.executeOnboardedLaunchModelPreparation(
            notchCoordinator: notch,
            isShuttingDown: { false },
            prepareActive: {
                throw StubModelError()
            },
            recoverInterruptedCapture: {
                recovered = true
                return false
            },
            isActiveModelReady: { true },
            shouldPresentFailure: { false }
        )

        XCTAssertFalse(result)
        XCTAssertTrue(recovered)
        XCTAssertEqual(notch.state, .idle)
    }
}
