import AVFoundation
import Foundation
import os
import SwiftData
import XCTest
@testable import Resonant

final class DictationRunawayGuardTests: XCTestCase {

    // MARK: - Pure state machine: initial silence, noise bed, and typing rejection

    func testDigitalSilenceWarnsAndTriggersAtInitialTimeout() {
        var guardState = DictationRunawayGuard(startedUptime: 100)

        for step in 0..<450 {
            let t = 100 + Double(step) * 0.1
            guardState.recordLevel(0, at: t)
        }
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertEqual(guardState.evaluate(at: 144.9), .active)
        XCTAssertEqual(
            guardState.evaluate(at: 145.0),
            .warning(reason: .initialSilence, secondsRemaining: 15)
        )
        XCTAssertEqual(
            guardState.evaluate(at: 159.1),
            .warning(reason: .initialSilence, secondsRemaining: 1)
        )
        XCTAssertEqual(
            guardState.evaluate(at: 160.0),
            .trigger(reason: .initialSilence)
        )
        XCTAssertFalse(DictationRunawayGuard.TriggerReason.initialSilence.shouldPreserveSpeechForDictation)
    }

    func testSteadyLoudNoiseBedDoesNotCountAsSpeech() {
        var guardState = DictationRunawayGuard(startedUptime: 50)
        // Steady AC/fan room bed around -42 dB (0.30 +/- 0.015) from tick 0.
        for step in 0..<600 {
            let t = 50 + Double(step) * 0.1
            let level: Float = 0.30 + (step.isMultiple(of: 2) ? 0.015 : -0.015)
            guardState.recordLevel(level, at: t)
        }
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertEqual(
            guardState.evaluate(at: 110.0),
            .trigger(reason: .initialSilence)
        )
    }

    func testConstantClippedMicDoesNotCountAsSpeech() {
        var guardState = DictationRunawayGuard(startedUptime: 10)
        for step in 0..<600 {
            guardState.recordLevel(1.0, at: 10 + Double(step) * 0.1)
        }
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertEqual(
            guardState.evaluate(at: 70.0),
            .trigger(reason: .initialSilence)
        )
    }

    func testOrdinaryTypingBurstsDoNotCountAsSpeech() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        // Quiet-room baseline 0.02 with keyboard clicks (0.35-0.45) occurring
        // twice inside every 0.6s window (e.g., ticks 0 and 3 of each 6-tick
        // cycle, or brief 2-tick clusters separated by quiet ticks).
        for step in 0..<600 {
            let t = Double(step) * 0.1
            let phase = step % 6
            let level: Float
            if phase == 1 {
                level = 0.38
            } else if phase == 2 {
                level = 0.42
            } else {
                level = 0.02
            }
            guardState.recordLevel(level, at: t)
        }
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertEqual(
            guardState.evaluate(at: 60.0),
            .trigger(reason: .initialSilence)
        )
    }

    func testRapidContinuousTypingSuppressedByKeyboardActivityDoesNotCountAsSpeech() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        guardState.recordLevel(0.02, at: 0.0)
        // Even if rapid laptop typing keeps every single 100 ms tick loud,
        // `suppressSpeechDetection: true` resets consecutive active ticks.
        for step in 1..<600 {
            guardState.recordLevel(0.45, at: Double(step) * 0.1, suppressSpeechDetection: true)
        }
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertEqual(
            guardState.evaluate(at: 60.0),
            .trigger(reason: .initialSilence)
        )
    }

    func testDuplicateSameTimestampTicksCannotFakeSpeechBurst() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        guardState.recordLevel(0.01, at: 1.0)
        // Four nearly identical-timestamp spikes (< 40 ms spacing) count as one tick.
        guardState.recordLevel(0.45, at: 2.00)
        guardState.recordLevel(0.45, at: 2.01)
        guardState.recordLevel(0.45, at: 2.02)
        guardState.recordLevel(0.45, at: 2.03)
        XCTAssertFalse(guardState.hasDetectedSpeech)
    }

    // MARK: - Pure state machine: speech detection & sustained post-speech silence

    func testQuietSustainedSpeechCountsAsSpeechAndExtendsToSustainedTimeout() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        for step in 0..<10 {
            guardState.recordLevel(0.0, at: Double(step) * 0.1)
        }
        // Four consecutive 100 ms ticks at -54 dB (0.10-0.11) = ~400 ms spoken word.
        guardState.recordLevel(0.10, at: 1.0)
        guardState.recordLevel(0.11, at: 1.1)
        guardState.recordLevel(0.11, at: 1.2)
        guardState.recordLevel(0.10, at: 1.3)

        XCTAssertTrue(guardState.hasDetectedSpeech)
        XCTAssertEqual(guardState.lastSpeechUptime, 1.3)
        // 60 s initial timeout no longer applies; still active at 120 s.
        XCTAssertEqual(guardState.evaluate(at: 120.0), .active)
        // Warns at 150 s of post-speech silence (1.3 + 150 = 151.3).
        XCTAssertEqual(
            guardState.evaluate(at: 151.3),
            .warning(reason: .sustainedSilence, secondsRemaining: 30)
        )
        // Triggers at 180 s of post-speech silence (1.3 + 180 = 181.3) and preserves speech.
        XCTAssertEqual(
            guardState.evaluate(at: 181.3),
            .trigger(reason: .sustainedSilence)
        )
        XCTAssertTrue(DictationRunawayGuard.TriggerReason.sustainedSilence.shouldPreserveSpeechForDictation)
    }

    func testContinuousSpeechOverLoudBedNeverTriggersBeforeMaxDuration() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        // Simulate 15 minutes of continuous dictation over a 0.30 AC noise bed
        // (matching legitimate 7-75 min dictations in Resonant.store / PostHog).
        for second in 0..<900 {
            let base = Double(second)
            // 5 voiced ticks (500 ms phrase) + 5 pause ticks per second.
            for sub in 0..<10 {
                let t = base + Double(sub) * 0.1
                let level: Float = (sub < 5) ? 0.52 : 0.30
                guardState.recordLevel(level, at: t)
            }
            XCTAssertEqual(
                guardState.evaluate(at: base + 0.9),
                .active,
                "Continuous speech must not trigger runaway guard at \(second)s"
            )
        }
        XCTAssertTrue(guardState.hasDetectedSpeech)
    }

    func testSpeechResumptionDuringWarningResetsToActive() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        guardState.recordLevel(0.01, at: 0.1)
        for offset in 0..<4 {
            guardState.recordLevel(0.32, at: 1.0 + Double(offset) * 0.1)
        }
        XCTAssertTrue(guardState.hasDetectedSpeech)

        // Quiet until warning fires after 150 s (30 s remaining).
        for step in 14..<1520 {
            guardState.recordLevel(0.01, at: Double(step) * 0.1)
        }
        XCTAssertEqual(
            guardState.evaluate(at: 155.0),
            .warning(reason: .sustainedSilence, secondsRemaining: 27)
        )

        // User speaks a word (400 ms) at 156 s -> resets immediately to `.active`.
        for offset in 0..<4 {
            guardState.recordLevel(0.30, at: 156.0 + Double(offset) * 0.1)
        }
        XCTAssertEqual(guardState.evaluate(at: 156.4), .active)
        XCTAssertEqual(guardState.lastSpeechUptime, 156.3)
    }

    func testMaxDurationCeilingTriggersAndPrioritizesSoonestWarning() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        guardState.recordLevel(0.02, at: 7_149.0)
        for offset in 0..<4 {
            guardState.recordLevel(0.48, at: 7_149.2 + Double(offset) * 0.1)
        }
        XCTAssertEqual(
            guardState.evaluate(at: 7_150.0),
            .warning(reason: .maxDuration, secondsRemaining: 50)
        )
        XCTAssertEqual(
            guardState.evaluate(at: 7_200.0),
            .trigger(reason: .maxDuration)
        )
        XCTAssertTrue(DictationRunawayGuard.TriggerReason.maxDuration.shouldPreserveSpeechForDictation)
    }

    func testNonFiniteInputsAndOutOfOrderUptimesDoNotTrapOrCorruptState() {
        var guardState = DictationRunawayGuard(startedUptime: 100)
        guardState.recordLevel(.nan, at: 101)
        guardState.recordLevel(.infinity, at: 102)
        guardState.recordLevel(-.infinity, at: 103)
        guardState.recordLevel(0.5, at: .nan)
        guardState.recordLevel(0.5, at: 50) // earlier than start
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertEqual(guardState.evaluate(at: .nan), .active)
        XCTAssertEqual(guardState.evaluate(at: 160), .trigger(reason: .initialSilence))
    }

    // MARK: - IOKit sleep power gate

    @MainActor
    func testSleepPowerGateHoldsAllowPowerChangeUntilAsyncCleanupCompletes() async throws {
        let gate = SystemSleepPowerGate(acknowledgeTimeout: .seconds(5))
        var allowCount = 0
        var releaseCleanup: CheckedContinuation<Void, Never>?
        let cleanupStarted = expectation(description: "sleep cleanup started")
        let allowCalled = expectation(description: "IOAllowPowerChange called")

        gate.start(
            onWillSleep: { allowPowerChange in
                Task { @MainActor in
                    cleanupStarted.fulfill()
                    await withCheckedContinuation { continuation in
                        releaseCleanup = continuation
                    }
                    allowPowerChange()
                }
            },
            onDidWake: {}
        )
        defer { gate.stop() }

        gate.beginSleepWait {
            allowCount += 1
            allowCalled.fulfill()
        }

        await fulfillment(of: [cleanupStarted], timeout: 1)
        // Sleep must stay held while cleanup is in progress.
        XCTAssertEqual(allowCount, 0)

        releaseCleanup?.resume()
        await fulfillment(of: [allowCalled], timeout: 1)
        XCTAssertEqual(allowCount, 1)
    }

    @MainActor
    func testSleepPowerGateBoundedTimeoutPreventsStallingSystemSleep() async throws {
        let gate = SystemSleepPowerGate(acknowledgeTimeout: .milliseconds(60))
        var allowCount = 0
        let allowCalled = expectation(description: "timeout released sleep hold")
        var leakedCallback: (@MainActor () -> Void)?

        gate.start(
            onWillSleep: { allowPowerChange in
                // Deliberately never call allowPowerChange to simulate stalled cleanup.
                leakedCallback = allowPowerChange
            },
            onDidWake: {}
        )
        defer { gate.stop() }

        gate.beginSleepWait {
            allowCount += 1
            allowCalled.fulfill()
        }

        await fulfillment(of: [allowCalled], timeout: 1)
        XCTAssertEqual(allowCount, 1)
        // Late invocation after timeout must be a single-shot no-op.
        leakedCallback?()
        XCTAssertEqual(allowCount, 1)
    }

    // MARK: - AppState lifecycle integration tests

    private final class StubReadyTranscriber: Transcriber, @unchecked Sendable {
        let id = "stub-ready-transcriber"
        let displayName = "Stub Ready"
        let description = "Stub"
        var isLoaded = true
        var isDownloaded = true
        let requiresDownload = false
        let downloadSizeBytes: Int64 = 0
        let modelURL: URL? = nil
        let supportedLanguageCodes: Set<String> = ["en"]
        let supportsAutoLanguageDetection = true

        func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
        func load() async throws { isLoaded = true }
        func unload() { isLoaded = false }
        func purgeDownloadedModel() { isDownloaded = false; isLoaded = false }
        func transcribe(audioURL: URL, language: String?) async throws -> String { "stub transcript" }
        func transcribe(audioSamples: [Float], language: String?) async throws -> String { "stub transcript" }
    }

    @MainActor
    private func makeIsolatedAppState(root: URL) async -> (AppState, Resonant.DataStore) {
        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: root)
        let stub = StubReadyTranscriber()
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: recoveryStore
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        appState.runawayGuard.isUserActivelyTyping = { false }
        appState.startDictationRecordingOverrideForTesting = { _ in }
        appState.startMemoRecordingOverrideForTesting = { _ in }
        appState.startCommandRecordingOverrideForTesting = { _ in }
        return (appState, dataStore)
    }

    @MainActor
    private func installActiveCaptureMarker(for appState: AppState, root: URL) async {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recovery = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(),
            audioPath: root.appendingPathComponent("capture.caf").path,
            targetAppName: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: "Draft",
            browserURL: nil
        )
        _ = await RecoveryStore(rootURL: root).saveActiveCapture(recovery)
        appState.activeCaptureRecoveryIDForTesting = recovery.id
    }

    @MainActor
    func testAppStateRunawayInitialSilenceAutoCancelsDictationAndShowsNotice() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-runaway-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 1_000
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)
        appState.runawayGuard.configuration = DictationRunawayGuard.Configuration(
            initialSilenceTimeout: 10,
            initialSilenceWarningLead: 4,
            sustainedSilenceTimeout: 20,
            sustainedSilenceWarningLead: 5,
            maxDuration: 100,
            maxDurationWarningLead: 10,
            minimumSpeechLevel: 0.05,
            speechMarginAboveFloor: 0.09,
            speechDynamicsThreshold: 0.13,
            requiredConsecutiveActiveTicks: 4,
            minimumActiveTickSpacingSeconds: 0.04,
            maximumConsecutiveTickGapSeconds: 0.35
        )

        await appState.startDictation(triggerUptime: clock)
        XCTAssertTrue(appState.isRecording)
        XCTAssertNotNil(appState.runawayGuard.guardState)
        let gen = appState.runawayGuard.generation

        // Advance to warning lead (4s left).
        clock = 1_006
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        XCTAssertTrue(appState.isRecording)
        XCTAssertEqual(
            appState.notchCoordinator.effectiveRecordingHint,
            "No voice detected — cancelling in 4s"
        )

        // Advance past timeout -> auto-cancels via decoupled trigger task and presents notice.
        clock = 1_010
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        await appState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertNil(appState.runawayGuard.guardState)
        XCTAssertNil(appState.notchCoordinator.effectiveRecordingHint)
        XCTAssertEqual(
            appState.notchCoordinator.state,
            .notice(
                NotchOverlayState.Notice(
                    title: "Recording stopped",
                    detail: "No voice detected for 1 minute",
                    icon: "mic.slash"
                )
            )
        )
    }

    @MainActor
    func testAppStateToggleModeAndCommandModeSuppressTypingNoiseWithoutLocking() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-runaway-typing-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotkeyMode = appState.settingsManager.hotkeyMode
        appState.settingsManager.hotkeyMode = .toggle
        defer { appState.settingsManager.hotkeyMode = previousHotkeyMode }

        var clock: TimeInterval = 300
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)
        appState.runawayGuard.isUserActivelyTyping = { true }
        appState.runawayGuard.configuration = DictationRunawayGuard.Configuration(
            initialSilenceTimeout: 10,
            initialSilenceWarningLead: 4,
            sustainedSilenceTimeout: 20,
            sustainedSilenceWarningLead: 5,
            maxDuration: 100,
            maxDurationWarningLead: 10,
            minimumSpeechLevel: 0.05,
            speechMarginAboveFloor: 0.09,
            speechDynamicsThreshold: 0.13,
            requiredConsecutiveActiveTicks: 4,
            minimumActiveTickSpacingSeconds: 0.04,
            maximumConsecutiveTickGapSeconds: 0.35
        )

        // Ordinary `.toggle` dictation does NOT set `currentCaptureUsesPersistentPresentation`,
        // yet active typing must still be suppressed from registering as speech.
        await appState.startDictation(triggerUptime: clock)
        XCTAssertTrue(appState.isRecording)
        XCTAssertFalse(appState.currentCaptureUsesPersistentPresentation)
        let gen = appState.runawayGuard.generation

        for step in 1...100 {
            clock = 300 + Double(step) * 0.1
            appState.recordRunawayGuardLevel(0.45)
        }
        XCTAssertEqual(appState.runawayGuard.guardState?.hasDetectedSpeech, false)
        // Elevated ticks during typing are flagged so spoken-while-typing
        // captures route through non-pasting finalization rather than blind discard.
        XCTAssertEqual(appState.runawayGuard.guardState?.hadSuppressedAudioAboveFloor, true)

        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        await appState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(appState.isRecording)

        // Command mode also suppresses typing noise without persistent presentation.
        appState.settingsManager.hotkeyMode = .hold
        clock = 600
        await appState.startCommandMode()
        XCTAssertTrue(appState.isRecording)
        let cmdGen = appState.runawayGuard.generation
        for step in 1...100 {
            clock = 600 + Double(step) * 0.1
            appState.recordRunawayGuardLevel(0.45)
        }
        XCTAssertEqual(appState.runawayGuard.guardState?.hasDetectedSpeech, false)
        await appState.evaluateRunawayGuardTick(expectedGeneration: cmdGen)
        await appState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(appState.isRecording)
    }

    @MainActor
    func testAppStateSustainedSilenceShowsSavingHintAndSuppressesAutoPasteInResult() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-runaway-save-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, dataStore) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 500
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)
        appState.runawayGuard.configuration = DictationRunawayGuard.Configuration(
            initialSilenceTimeout: 10,
            initialSilenceWarningLead: 4,
            sustainedSilenceTimeout: 20,
            sustainedSilenceWarningLead: 5,
            maxDuration: 100,
            maxDurationWarningLead: 10,
            minimumSpeechLevel: 0.05,
            speechMarginAboveFloor: 0.09,
            speechDynamicsThreshold: 0.13,
            requiredConsecutiveActiveTicks: 4,
            minimumActiveTickSpacingSeconds: 0.04,
            maximumConsecutiveTickGapSeconds: 0.35
        )

        await appState.startDictation(triggerUptime: clock)
        let gen = appState.runawayGuard.generation

        // Establish speech (4 consecutive ticks).
        clock = 500.0
        appState.recordRunawayGuardLevel(0.01)
        for offset in 0..<4 {
            clock = 500.5 + Double(offset) * 0.1
            appState.recordRunawayGuardLevel(0.35)
        }
        XCTAssertEqual(appState.runawayGuard.guardState?.hasDetectedSpeech, true)

        // Advance to sustained-silence warning lead (5s left -> hint says "saving").
        clock = 516.0
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        XCTAssertEqual(
            appState.notchCoordinator.effectiveRecordingHint,
            "No voice detected — saving in 5s"
        )

        // Speech resumes -> clears our warning hint without touching unrelated hints.
        for offset in 0..<4 {
            clock = 516.5 + Double(offset) * 0.1
            appState.recordRunawayGuardLevel(0.36)
        }
        XCTAssertNil(appState.notchCoordinator.runawayWarningHint)
        appState.notchCoordinator.recordingHint = "Microphone reconnected."
        clock = 517.5
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        XCTAssertEqual(appState.notchCoordinator.recordingHint, "Microphone reconnected.")
        XCTAssertEqual(appState.notchCoordinator.effectiveRecordingHint, "Microphone reconnected.")

        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)

        // Verify `handleResult(..., suppressAutoPaste: true)` preserves speech in
        // History without auto-pasting even when `autoPasteEnabled` is true.
        let previousAutoPaste = appState.settingsManager.autoPasteEnabled
        appState.settingsManager.autoPasteEnabled = true
        defer { appState.settingsManager.autoPasteEnabled = previousAutoPaste }

        let result = TranscriptionResult(
            text: "Remember to send the quarterly update.",
            rawTranscript: "Remember to send the quarterly update",
            duration: 12.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: "stale selection that must not be transformed",
            selectedRange: nil,
            targetApp: "T3 Code",
            targetBundleId: "com.t3tools.t3code",
            windowTitle: nil,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: [],
            transcriptionLanguage: "en"
        )
        await appState.handleDictationResultForTesting(
            result,
            keepWorkflowVisible: true,
            captureRecoveryID: nil,
            shouldPersistAudio: false,
            startingAuthSessionID: appState.authManager.activeSessionID,
            suppressAutoPaste: true
        )

        let saved = dataStore.fetch(
            FetchDescriptor<DictationEntry>(
                sortBy: [SortDescriptor(\.date, order: .reverse)]
            )
        )
        XCTAssertEqual(saved.first?.text, "Remember to send the quarterly update.")
        XCTAssertEqual(saved.first?.autoPasted, false)
        XCTAssertTrue(appState.runawayGuard.lastAutoStopSavedToHistory)

        // A superseded-session result must NOT flip `lastAutoStopSavedToHistory`.
        appState.runawayGuard.lastAutoStopSavedToHistory = false
        await appState.handleDictationResultForTesting(
            result,
            keepWorkflowVisible: true,
            captureRecoveryID: nil,
            shouldPersistAudio: false,
            startingAuthSessionID: UUID(),
            suppressAutoPaste: true
        )
        XCTAssertFalse(appState.runawayGuard.lastAutoStopSavedToHistory)
    }

    @MainActor
    func testAppStateRealWatchdogTaskFiresUncancelledTriggerAndClosesCapture() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-real-watchdog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 1_000
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .milliseconds(20)
        appState.runawayGuard.configuration = DictationRunawayGuard.Configuration(
            initialSilenceTimeout: 10,
            initialSilenceWarningLead: 4,
            sustainedSilenceTimeout: 20,
            sustainedSilenceWarningLead: 5,
            maxDuration: 100,
            maxDurationWarningLead: 10,
            minimumSpeechLevel: 0.05,
            speechMarginAboveFloor: 0.09,
            speechDynamicsThreshold: 0.13,
            requiredConsecutiveActiveTicks: 4,
            minimumActiveTickSpacingSeconds: 0.04,
            maximumConsecutiveTickGapSeconds: 0.35
        )

        await appState.startDictation(triggerUptime: clock)
        XCTAssertTrue(appState.isRecording)

        // Establish speech so the watchdog takes the auto-save (endDictation) path.
        clock = 1_000.0
        appState.recordRunawayGuardLevel(0.01)
        for offset in 0..<4 {
            clock = 1_000.2 + Double(offset) * 0.1
            appState.recordRunawayGuardLevel(0.40)
        }
        XCTAssertEqual(appState.runawayGuard.guardState?.hasDetectedSpeech, true)

        // Jump clock past sustained silence and let the REAL watchdogTask fire.
        clock = 1_025.0
        let deadline = Date().addingTimeInterval(2.0)
        while appState.runawayGuard.activeTriggerTask == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let triggerTask = try XCTUnwrap(appState.runawayGuard.activeTriggerTask)
        // Decoupled trigger task must NOT be cancelled when watchdogTask disarms.
        XCTAssertFalse(triggerTask.isCancelled)
        await triggerTask.value
        XCTAssertFalse(appState.isRecording)
    }

    @MainActor
    func testAppStateSleepWaitsForOrdinaryCancellationDrainBarrierBeforeAllow() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-escape-drain-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }

        // Simulate an ordinary Escape cancellation mid-flight (past clearing
        // `isRecording` but before recorder teardown finishes).
        appState.runawayGuard.beginCancellationDrain()
        let allowFired = expectation(description: "allowPowerChange waits for ordinary cancel drain")
        var didAllow = false

        appState.handleSystemWillSleep {
            didAllow = true
            allowFired.fulfill()
        }

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(didAllow)

        appState.runawayGuard.endCancellationDrain()
        await fulfillment(of: [allowFired], timeout: 1.5)
        XCTAssertTrue(didAllow)
    }

    @MainActor
    func testAppStateLockClaimDefeatsQueuedReleaseAndVetoesPreRoll() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-lock-release-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        appState.audioRecorder.captureSink.arm(expiresAfter: 3)

        // Lock synchronously claims cancellation and vetoes/disarms pre-roll.
        appState.handleScreenLocked()
        XCTAssertTrue(appState.runawayGuard.pendingLockCancellation)
        XCTAssertTrue(appState.runawayGuard.preRollVetoLock.withLock { $0 })

        // A queued hotkey release arriving before the lock task runs must yield
        // instead of finalizing/delivering while locked.
        await appState.endDictation()
        XCTAssertTrue(appState.isRecording) // release yielded to pending lock cancel

        await appState.runawayGuard.screenLockCancellationTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.runawayGuard.pendingLockCancellation)
        appState.handleScreenUnlocked()
        XCTAssertFalse(appState.runawayGuard.preRollVetoLock.withLock { $0 })
    }

    @MainActor
    func testAppStateInitialScreenLockProbeBlocksLockedLaunchUntilUnlock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-initial-lock-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }

        // While initial probe is pending, starts and pre-roll are blocked.
        let gate = DispatchSemaphore(value: 0)
        appState.startInitialScreenLockProbe {
            gate.wait()
            return InitialSessionLockSnapshot(isScreenLocked: true, isSessionResigned: false)
        }
        XCTAssertTrue(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertTrue(appState.runawayGuard.preRollVetoLock.withLock { $0 })
        await appState.startDictation()
        XCTAssertFalse(appState.isRecording)

        // Probe resolves locked -> starts remain rejected until unlock.
        gate.signal()
        await appState.runawayGuard.initialLockProbeTask?.value
        XCTAssertTrue(appState.runawayGuard.isScreenLocked)
        XCTAssertFalse(appState.runawayGuard.isInitialLockStatePending)
        await appState.startDictation()
        XCTAssertFalse(appState.isRecording)

        // Unlock -> starts admitted again.
        appState.handleScreenUnlocked()
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testAppStateSleepClaimDefeatsQueuedReleaseAndCloseDrainHoldsAllow() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-release-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startCommandMode()
        XCTAssertTrue(appState.isRecording)

        // Sleep synchronously claims the capture; queued release must yield.
        appState.prepareForSystemSleep()
        XCTAssertTrue(appState.runawayGuard.pendingSleepCancellation)
        await appState.endCommandMode()
        XCTAssertTrue(appState.isRecording) // release yielded to sleep cancel

        await appState.finishSystemSleepPreparation(stillOwnsTransition: { true })
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.runawayGuard.pendingSleepCancellation)

        // Wake up and verify CaptureCloseDrainToken holds sleep until completed.
        appState.handleSystemDidWake()
        let token = appState.runawayGuard.beginCaptureCloseDrain()
        let allowFired = expectation(description: "allowPowerChange waits for normal stop close drain")
        var didAllow = false
        appState.handleSystemWillSleep {
            didAllow = true
            allowFired.fulfill()
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(didAllow)

        token.complete()
        token.complete() // single-shot idempotent
        await fulfillment(of: [allowFired], timeout: 1.5)
        XCTAssertTrue(didAllow)
    }

    @MainActor
    func testAppStateLockRejectsMemoPromotionAndDeferredWatchdogRespectsMemoPromotion() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-promo-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 1_000
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)
        appState.runawayGuard.configuration = DictationRunawayGuard.Configuration(
            initialSilenceTimeout: 10,
            initialSilenceWarningLead: 4,
            sustainedSilenceTimeout: 20,
            sustainedSilenceWarningLead: 5,
            maxDuration: 100,
            maxDurationWarningLead: 10,
            minimumSpeechLevel: 0.05,
            speechMarginAboveFloor: 0.09,
            speechDynamicsThreshold: 0.13,
            requiredConsecutiveActiveTicks: 4,
            minimumActiveTickSpacingSeconds: 0.04,
            maximumConsecutiveTickGapSeconds: 0.35
        )

        // 1. Lock synchronously rejects queued memo promotion.
        await appState.startDictation(triggerUptime: clock)
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        let promotedWhileLocked = await appState.promoteActiveDictationToMemo()
        XCTAssertFalse(promotedWhileLocked)
        await appState.runawayGuard.screenLockCancellationTask?.value
        XCTAssertFalse(appState.isRecording)
        appState.handleScreenUnlocked()

        // 2. If memo promotion lands during the 1-turn handoff before the
        // decoupled watchdog trigger task runs, the promoted memo survives.
        clock = 2_000
        await appState.startDictation(triggerUptime: clock)
        let gen = appState.runawayGuard.generation
        clock = 2_015
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        let triggerTask = try XCTUnwrap(appState.runawayGuard.activeTriggerTask)
        // Promote before triggerTask executes on MainActor.
        let promoted = await appState.promoteActiveDictationToMemo()
        XCTAssertTrue(promoted)
        await triggerTask.value
        XCTAssertTrue(appState.isRecording)
        XCTAssertEqual(appState.currentMode, .memo)
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testAppStateSystemSleepWaitsForInFlightLockCancellationAndQuiescenceBeforeAllow() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-lock-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)

        // Simulate a real in-flight lock cancellation holding an open capture
        // quiescence task when `willSleep` arrives immediately afterward.
        var releaseLockQuiescence: CheckedContinuation<Void, Never>?
        let quiescenceEntered = expectation(description: "lock quiescence entered")
        var quiescenceFinished = false
        appState.captureCancellationQuiescenceTask = Task { @MainActor in
            quiescenceEntered.fulfill()
            await withCheckedContinuation { continuation in
                releaseLockQuiescence = continuation
            }
            quiescenceFinished = true
            appState.captureCancellationQuiescenceTask = nil
        }

        await fulfillment(of: [quiescenceEntered], timeout: 1)

        // Trigger lock cancellation first, then immediately system sleep.
        appState.handleScreenLocked()
        let allowFired = expectation(description: "allowPowerChange fires after lock quiescence finishes")
        var didAllowPowerChange = false
        var quiescenceFinishedWhenAllowed = false

        appState.handleSystemWillSleep {
            didAllowPowerChange = true
            quiescenceFinishedWhenAllowed = quiescenceFinished
            allowFired.fulfill()
        }

        // Sleep must stay held while lock-owned cancellation & quiescence are in flight.
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(appState.isSystemSleeping)
        XCTAssertFalse(didAllowPowerChange)

        // Release the quiescence barrier -> sleep completes and invokes allowPowerChange.
        releaseLockQuiescence?.resume()
        await fulfillment(of: [allowFired], timeout: 2)
        XCTAssertTrue(didAllowPowerChange)
        XCTAssertTrue(quiescenceFinishedWhenAllowed)
        XCTAssertFalse(appState.isRecording)
        XCTAssertNil(appState.runawayGuard.sleepCancellationTask)
        XCTAssertNil(appState.runawayGuard.screenLockCancellationTask)
        XCTAssertEqual(appState.runawayGuard.suppressStopCueCount, 0)
        XCTAssertEqual(appState.notchCoordinator.state, .idle)
    }

    @MainActor
    func testAppStateDuplicateIOKitThenNSWorkspaceSleepStillInvokesAllowImmediately() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-dup-allow-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)

        let allowFired = expectation(description: "IOKit allowPowerChange fires promptly even after NSWorkspace duplicate")
        var allowCount = 0

        // IOKit SystemWillSleep arrives first with a real allow callback,
        // immediately followed by NSWorkspace.willSleepNotification (nil callback)
        // before the first queued task runs.
        appState.handleSystemWillSleep {
            allowCount += 1
            allowFired.fulfill()
        }
        appState.handleSystemWillSleep(allowPowerChange: nil)

        // Must complete promptly (well under the 5s IOKit safety timeout).
        await fulfillment(of: [allowFired], timeout: 1.0)
        XCTAssertEqual(allowCount, 1)
        XCTAssertFalse(appState.isRecording)
        XCTAssertTrue(appState.runawayGuard.pendingSleepPowerCallbacks.isEmpty)
    }

    @MainActor
    func testAppStateSystemSleepCancelsActiveMemoCapture() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-memo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startMemo()
        XCTAssertTrue(appState.isRecording)
        // Memos do not arm the silence watchdog, only sleep cancels them.
        XCTAssertNil(appState.runawayGuard.guardState)

        appState.prepareForSystemSleep()
        await appState.finishSystemSleepPreparation(stillOwnsTransition: { true })

        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(appState.notchCoordinator.state, .idle)
    }

    @MainActor
    func testAppStateScreenLockBlocksQueuedStartsCancelsNonMemoAndPreservesMemo() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-lock-guard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        // 1. Lock BEFORE start (queued hotkey race): dictation, command, and new memo starts must be rejected.
        appState.handleScreenLocked()
        XCTAssertTrue(appState.runawayGuard.isScreenOrSessionLocked)
        await appState.startDictation()
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isStartingRecording)
        await appState.startCommandMode()
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isInCommandMode)
        await appState.startMemo()
        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isStartingRecording)

        // 2. Unlock restores dictation starts.
        appState.handleScreenUnlocked()
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)

        // 3. Locking mid-dictation cancels the active dictation cleanly.
        appState.handleScreenLocked()
        await appState.runawayGuard.screenLockCancellationTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(appState.runawayGuard.suppressStopCueCount, 0)

        // 4. Session-resigned and screen-locked flags track independently.
        appState.handleSessionDidResignActive()
        appState.handleScreenUnlocked()
        XCTAssertTrue(appState.runawayGuard.isScreenOrSessionLocked)
        await appState.startDictation()
        XCTAssertFalse(appState.isRecording)
        appState.handleSessionDidBecomeActive()
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)

        // 5. Active memo is intentionally preserved across screen lock.
        await appState.startMemo()
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenUnlocked()
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testAppStatePromotingDictationToMemoDisarmsSilenceGuard() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-promote-memo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 200
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation(triggerUptime: clock)
        XCTAssertNotNil(appState.runawayGuard.guardState)
        let gen = appState.runawayGuard.generation

        let promoted = await appState.promoteActiveDictationToMemo()
        XCTAssertTrue(promoted)
        XCTAssertNil(appState.runawayGuard.guardState)

        clock = 500
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        XCTAssertTrue(appState.isRecording)
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testAppStateDuplicateSleepAndScreenLockNotificationsDrainCleanly() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-dup-lifecycle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        appState.handleSessionDidResignActive()
        await appState.runawayGuard.screenLockCancellationTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(appState.runawayGuard.suppressStopCueCount, 0)
        appState.handleScreenUnlocked()
        appState.handleSessionDidBecomeActive()

        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        appState.prepareForSystemSleep()
        appState.prepareForSystemSleep()
        await appState.finishSystemSleepPreparation(stillOwnsTransition: { true })
        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(appState.runawayGuard.suppressStopCueCount, 0)
    }

    @MainActor
    func testAppStatePreRollSpeechAndPartialTranscriptPreserveToHistoryInsteadOfDiscarding() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-preroll-partial-preserve-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 500
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)

        // 1. Speech captured in pre-roll BEFORE armRunawayGuard preserves dictation
        // at initial-silence timeout (routes to endDictation instead of cancelRecording).
        appState.audioRecorder.captureSink.arm()
        let speechSamples = [Int16](repeating: 8_000, count: 1_600)
        speechSamples.withUnsafeBufferPointer { buffer in
            appState.audioRecorder.captureSink.append(buffer, arrivalUptime: clock)
        }
        await appState.startDictation(triggerUptime: clock)
        XCTAssertTrue(appState.isRecording)
        let session1 = try XCTUnwrap(appState.dictationSession)
        let gen1 = appState.runawayGuard.generation
        // Room goes silent (noise floor 0.02, pre-roll peak ~0.8).
        for _ in 1...10 {
            clock += 0.1
            appState.recordRunawayGuardLevel(0.02)
        }
        XCTAssertEqual(appState.runawayGuard.guardState?.hasPreArmAudioAboveFloor, true)
        // Warning at 50s (10s left) must announce "saving", not "cancelling".
        clock = 550
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen1)
        XCTAssertEqual(appState.notchCoordinator.effectiveRecordingHint, "No voice detected — saving in 10s")

        clock = 561
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen1)
        await appState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertNotEqual(session1.phase, .cancelled)
        appState.audioRecorder.captureSink.disarm()

        // 2. Quiet pre-roll matching room noise still takes the destructive cancel path.
        let rootQuiet = root.appendingPathComponent("quiet", isDirectory: true)
        let (quietAppState, _) = await makeIsolatedAppState(root: rootQuiet)
        defer { quietAppState.runawayGuard.sleepPowerGate?.stop() }
        var quietClock: TimeInterval = 800
        quietAppState.runawayGuard.uptimeProvider = { quietClock }
        quietAppState.runawayGuard.tickInterval = .seconds(3600)
        quietAppState.audioRecorder.captureSink.arm()
        let quietSamples = [Int16](repeating: 20, count: 1_600)
        quietSamples.withUnsafeBufferPointer { buffer in
            quietAppState.audioRecorder.captureSink.append(buffer, arrivalUptime: quietClock)
        }
        await quietAppState.startDictation(triggerUptime: quietClock)
        let sessionQuiet = try XCTUnwrap(quietAppState.dictationSession)
        let genQuiet = quietAppState.runawayGuard.generation
        for _ in 1...10 {
            quietClock += 0.1
            quietAppState.recordRunawayGuardLevel(0.02)
        }
        XCTAssertEqual(quietAppState.runawayGuard.guardState?.hasPreArmAudioAboveFloor, false)
        quietClock = 861
        await quietAppState.evaluateRunawayGuardTick(expectedGeneration: genQuiet)
        await quietAppState.runawayGuard.activeTriggerTask?.value
        XCTAssertEqual(sessionQuiet.phase, .cancelled)
        quietAppState.audioRecorder.captureSink.disarm()

        // 3. A partial transcript upgrades initial-silence (60s) to sustained-silence (180s)
        // and routes to non-pasting finalization instead of discarding.
        let rootPartial = root.appendingPathComponent("partial", isDirectory: true)
        let (partialAppState, _) = await makeIsolatedAppState(root: rootPartial)
        defer { partialAppState.runawayGuard.sleepPowerGate?.stop() }
        var partialClock: TimeInterval = 1_000
        partialAppState.runawayGuard.uptimeProvider = { partialClock }
        partialAppState.runawayGuard.tickInterval = .seconds(3600)
        await partialAppState.startDictation(triggerUptime: partialClock)
        let session2 = try XCTUnwrap(partialAppState.dictationSession)
        let gen2 = partialAppState.runawayGuard.generation
        partialAppState.noteRunawayGuardTranscriptSpeech("hello from partial")
        // At 65s (past 60s initial silence), still active because partial marked speech.
        partialClock = 1_065
        await partialAppState.evaluateRunawayGuardTick(expectedGeneration: gen2)
        XCTAssertTrue(partialAppState.isRecording)
        // At 181s (past 180s sustained silence), finalizes rather than cancelling.
        partialClock = 1_181
        await partialAppState.evaluateRunawayGuardTick(expectedGeneration: gen2)
        await partialAppState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(partialAppState.isRecording)
        XCTAssertNotEqual(session2.phase, .cancelled)
    }

    @MainActor
    func testAppStateDelayedIdleSleepCleanupNeverCancelsPostWakeCapture() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-delayed-sleep-postwake-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        // Prior screen lock completes and clears its stored task reference.
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        await appState.runawayGuard.screenLockCancellationTask?.value
        XCTAssertNil(appState.runawayGuard.screenLockCancellationTask)
        appState.handleScreenUnlocked()

        // Even if an active cancellation drain is still finishing when idle sleep arrives,
        // waking up and starting a brand-new dictation must never be cancelled by that drain.
        let drainToken = appState.runawayGuard.beginCaptureCloseDrain()
        appState.prepareForSystemSleep()
        XCTAssertNotNil(appState.runawayGuard.sleepCancellationTask)
        XCTAssertFalse(appState.runawayGuard.pendingSleepCancellation)

        // Wake immediately and start a new capture before the old drain completes.
        appState.handleSystemDidWake()
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)

        drainToken.complete()
        await appState.runawayGuard.sleepCancellationTask?.value
        XCTAssertTrue(appState.isRecording)
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testAppStateInitialSessionResignedLaunchUnblocksOnSessionBecomeActive() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-initial-resigned-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        appState.startInitialScreenLockProbe {
            InitialSessionLockSnapshot(isScreenLocked: false, isSessionResigned: true)
        }
        await appState.runawayGuard.initialLockProbeTask?.value
        XCTAssertFalse(appState.runawayGuard.isScreenLocked)
        XCTAssertTrue(appState.runawayGuard.isSessionResigned)
        XCTAssertTrue(appState.runawayGuard.isScreenOrSessionLocked)
        await appState.startDictation()
        XCTAssertFalse(appState.isRecording)

        // Switching back to the user session without a separate screen-unlock
        // notification must re-enable capture and clear the pre-roll veto.
        appState.handleSessionDidBecomeActive()
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertFalse(appState.runawayGuard.preRollVetoLock.withLock { $0 })
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testAppStateRunawayWarningOverridesLiveTranscriptOnOriginalNotchAndRestoresOnSpeech() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-warning-notch-visibility-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 300
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation(triggerUptime: clock)
        let gen = appState.runawayGuard.generation
        appState.noteRunawayGuardTranscriptSpeech("earlier spoken words")
        appState.notchCoordinator.recordingLiveText = "earlier spoken words"

        // Advance into the 30-second sustained-silence countdown window (155s of 180s).
        clock = 455
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)

        XCTAssertEqual(
            appState.notchCoordinator.runawayWarningHint,
            "No voice detected — saving in 25s"
        )
        XCTAssertEqual(
            appState.notchCoordinator.effectiveRecordingHint,
            "No voice detected — saving in 25s"
        )
        // Fresh preview updates and low-audio meter clears must NOT hide the countdown.
        appState.notchCoordinator.recordingHint = nil
        appState.notchCoordinator.recordingLiveText = "fresh preview text"
        XCTAssertNil(appState.notchCoordinator.effectiveNotchRecordingLiveText)

        let belowRow = MinimalStrip.belowNotchRow(
            mode: "listening",
            statusText: "Listening",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: appState.notchCoordinator.effectiveNotchRecordingLiveText,
            recordingHint: appState.notchCoordinator.effectiveRecordingHint
        )
        XCTAssertEqual(
            belowRow,
            MinimalStrip.BelowNotchRow(text: "No voice detected — saving in 25s", isHint: true)
        )

        // Command-listening 10 Hz state updates must also preserve the countdown.
        appState.notchCoordinator.setState(.command(stage: .listening(level: 0.04, elapsed: 50)))
        XCTAssertEqual(
            appState.notchCoordinator.effectiveRecordingHint,
            "No voice detected — saving in 25s"
        )
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.04, elapsed: 155))

        // Resuming with NEW spoken text clears the warning and reveals live text again.
        clock = 456
        appState.noteRunawayGuardTranscriptSpeech("continuing now")
        XCTAssertNil(appState.notchCoordinator.runawayWarningHint)
        XCTAssertEqual(appState.notchCoordinator.effectiveNotchRecordingLiveText, "fresh preview text")

        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    func testUnchangedRepeatedTranscriptDoesNotDefeatSustainedSilenceTimeout() {
        var guardState = DictationRunawayGuard(startedUptime: 100)
        // Initial spoken phrase at t = 105.
        guardState.noteTranscriptSpeech("send the weekly summary", at: 105)
        XCTAssertTrue(guardState.hasDetectedSpeech)
        XCTAssertEqual(guardState.lastSpeechUptime, 105)

        // Batch live preview re-emits the exact same transcript every 2s during silence.
        for elapsed in stride(from: 2, through: 170, by: 2) {
            guardState.noteTranscriptSpeech("send the weekly summary", at: 105 + Double(elapsed))
        }
        XCTAssertEqual(guardState.lastSpeechUptime, 105)
        XCTAssertEqual(
            guardState.evaluate(at: 105 + 170),
            .warning(reason: .sustainedSilence, secondsRemaining: 10)
        )
        for elapsed in stride(from: 172, through: 178, by: 2) {
            guardState.noteTranscriptSpeech("send the weekly summary", at: 105 + Double(elapsed))
        }
        XCTAssertEqual(
            guardState.evaluate(at: 105 + 181),
            .trigger(reason: .sustainedSilence)
        )

        // New decoded text genuinely advances lastSpeechUptime.
        guardState.noteTranscriptSpeech("send the weekly summary now", at: 290)
        XCTAssertEqual(guardState.lastSpeechUptime, 290)
        XCTAssertEqual(guardState.evaluate(at: 291), .active)
    }

    func testShortPostArmWordTriggersAtInitialSilenceButPreservesForFinalization() {
        var guardState = DictationRunawayGuard(startedUptime: 100)
        // Quiet room baseline.
        for step in 0..<10 {
            guardState.recordLevel(0.02, at: 100 + Double(step) * 0.1)
        }
        // Brief 3-tick spoken word ("yes", ~300 ms) — below 4-tick extension bar.
        for step in 0..<3 {
            guardState.recordLevel(0.35, at: 102 + Double(step) * 0.1)
        }
        XCTAssertFalse(guardState.hasDetectedSpeech)
        XCTAssertTrue(guardState.hadPostArmAudioAboveFloor)
        // Still fires at the 60s initial-silence bar (doesn't stretch to 3 min),
        // but routes through non-pasting finalization instead of discarding.
        XCTAssertEqual(guardState.evaluate(at: 160), .trigger(reason: .initialSilence))
        XCTAssertTrue(guardState.shouldPreserveSpeechForDictation(for: .initialSilence))
    }

    @MainActor
    func testAppStateLifecycleHandlersSynchronouslyCancelPendingPreflight() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-preflight-sync-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }

        // 1. Sleep synchronously marks pending preflight cancelled before yielding.
        let sleepPreflightID = UUID()
        appState.activeStartPreflight = AppState.PendingStartPreflight(
            id: sleepPreflightID,
            mode: .dictation,
            lockRequested: false
        )
        appState.prepareForSystemSleep()
        XCTAssertEqual(appState.activeStartPreflight?.cancelled, true)
        XCTAssertEqual(appState.activeStartPreflight?.releaseRequested, true)
        appState.handleSystemDidWake()
        await appState.runawayGuard.sleepCancellationTask?.value
        appState.activeStartPreflight = nil

        // 2. Screen lock synchronously marks pending preflight cancelled before yielding.
        let lockPreflightID = UUID()
        appState.activeStartPreflight = AppState.PendingStartPreflight(
            id: lockPreflightID,
            mode: .command,
            lockRequested: false
        )
        appState.handleScreenLocked()
        XCTAssertEqual(appState.activeStartPreflight?.cancelled, true)
        XCTAssertEqual(appState.activeStartPreflight?.releaseRequested, true)
        appState.handleScreenUnlocked()
        await appState.runawayGuard.screenLockCancellationTask?.value
    }

    @MainActor
    func testAppStateLiveSessionBecomeActiveDoesNotDiscardPendingStartupScreenLock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-split-startup-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }

        let gate = DispatchSemaphore(value: 0)
        appState.startInitialScreenLockProbe {
            gate.wait()
            return InitialSessionLockSnapshot(isScreenLocked: true, isSessionResigned: false)
        }

        // Session activation arrives while startup probe is still in flight;
        // screen-lock state is still pending so starts & pre-roll must stay blocked.
        appState.handleSessionDidBecomeActive()
        XCTAssertFalse(appState.runawayGuard.isInitialSessionActivePending)
        XCTAssertTrue(appState.runawayGuard.isInitialScreenLockPending)
        XCTAssertTrue(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertTrue(appState.runawayGuard.preRollVetoLock.withLock { $0 })

        // Probe finishes with screen locked -> must NOT be discarded by session activation.
        gate.signal()
        await appState.runawayGuard.initialLockProbeTask?.value
        XCTAssertFalse(appState.runawayGuard.isInitialScreenLockPending)
        XCTAssertTrue(appState.runawayGuard.isScreenLocked)
        XCTAssertTrue(appState.runawayGuard.isScreenOrSessionLocked)
        await appState.startDictation()
        XCTAssertFalse(appState.isRecording)

        // Unlock finally unblocks.
        appState.handleScreenUnlocked()
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertFalse(appState.runawayGuard.preRollVetoLock.withLock { $0 })
    }

    func testRetryableDictationCapturePreservesSuppressAutoPasteFlag() {
        let url = URL(fileURLWithPath: "/tmp/retry-test.caf")
        let defaultCapture = AppState.RetryableDictationCapture(
            url: url,
            duration: 12,
            captureRecoveryID: nil,
            shouldPersistAudio: false,
            targetBundleId: nil
        )
        XCTAssertFalse(defaultCapture.suppressAutoPaste)

        let historyOnlyCapture = AppState.RetryableDictationCapture(
            url: url,
            duration: 12,
            captureRecoveryID: nil,
            shouldPersistAudio: false,
            targetBundleId: nil,
            suppressAutoPaste: true
        )
        XCTAssertTrue(historyOnlyCapture.suppressAutoPaste)
    }

    func testShortWordOnFirstMeterTickPreservesForFinalizationWhileSteadyNoiseCancels() {
        // 1. Short 3-tick word starting on the VERY FIRST meter tick before any
        // quiet baseline has settled must still preserve for finalization at 60s.
        var firstTickWord = DictationRunawayGuard(startedUptime: 100)
        firstTickWord.recordLevel(0.34, at: 100.0)
        firstTickWord.recordLevel(0.36, at: 100.1)
        firstTickWord.recordLevel(0.31, at: 100.2)
        for step in 0..<40 {
            firstTickWord.recordLevel(0.02, at: 101.0 + Double(step) * 0.1)
        }
        XCTAssertFalse(firstTickWord.hasDetectedSpeech)
        XCTAssertEqual(firstTickWord.evaluate(at: 160), .trigger(reason: .initialSilence))
        XCTAssertTrue(firstTickWord.shouldPreserveSpeechForDictation(for: .initialSilence))

        // 2. Steady loud noise bed (0.42) from tick 1 still cancels without preserving.
        var steadyBed = DictationRunawayGuard(startedUptime: 100)
        for step in 0..<40 {
            steadyBed.recordLevel(0.42, at: 100.0 + Double(step) * 0.1)
        }
        XCTAssertFalse(steadyBed.hasDetectedSpeech)
        XCTAssertEqual(steadyBed.evaluate(at: 160), .trigger(reason: .initialSilence))
        XCTAssertFalse(steadyBed.shouldPreserveSpeechForDictation(for: .initialSilence))
    }

    @MainActor
    func testAppStateStaleLockClaimDuringHotMicRestoreDoesNotSwallowNewMemoRelease() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-stale-lock-claim-memo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.tickInterval = .seconds(3600)

        // Hold screen-lock cancellation open during active-capture cleanup
        // after `isRecording` is already false so the old lock claim is alive.
        var enteredClearCapture = false
        var releaseClearCapture: CheckedContinuation<Void, Never>?
        appState.beforeClearOwnedActiveCaptureForTesting = {
            guard !enteredClearCapture else { return }
            enteredClearCapture = true
            await withCheckedContinuation { continuation in
                releaseClearCapture = continuation
            }
        }
        defer { appState.beforeClearOwnedActiveCaptureForTesting = nil }

        await appState.startDictation()
        await installActiveCaptureMarker(for: appState, root: root)
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        appState.handleScreenUnlocked()

        let deadline = Date().addingTimeInterval(2.0)
        while !enteredClearCapture && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(enteredClearCapture)
        // Old lock claim is still alive while awaiting capture marker cleanup.
        XCTAssertTrue(appState.runawayGuard.pendingLockCancellation)
        XCTAssertFalse(appState.isRecording)

        // Start + release a brand-new memo preflight while the old lock
        // cancellation is still finishing capture cleanup.
        appState.activeStartPreflight = AppState.PendingStartPreflight(
            id: UUID(),
            mode: .memo,
            lockRequested: false
        )
        XCTAssertFalse(appState.hasPendingLifecycleCancellationForCurrentCapture)
        await appState.endMemo()
        XCTAssertEqual(appState.activeStartPreflight?.releaseRequested, true)
        appState.activeStartPreflight = nil

        releaseClearCapture?.resume()
        await appState.runawayGuard.screenLockCancellationTask?.value
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertFalse(appState.runawayGuard.pendingLockCancellation)
    }

    @MainActor
    func testExpandedNotchCommandListeningStatusSurfacesRunawayCountdown() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.command(stage: .listening(level: 0.02, elapsed: 45)))
        XCTAssertEqual(coordinator.commandListeningStatusText, "Listening for command...")

        coordinator.runawayWarningHint = "No voice detected — cancelling in 12s"
        XCTAssertEqual(
            coordinator.commandListeningStatusText,
            "No voice detected — cancelling in 12s"
        )
        XCTAssertEqual(
            coordinator.modeLabel,
            "No voice detected — cancelling in 12s"
        )

        // 10 Hz command-listening updates keep the countdown intact.
        coordinator.setState(.command(stage: .listening(level: 0.05, elapsed: 46)))
        XCTAssertEqual(
            coordinator.commandListeningStatusText,
            "No voice detected — cancelling in 12s"
        )
    }

    @MainActor
    func testAppStateFailedStartupSessionQueryRetriesAndPreservesLiveEvents() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-startup-probe-retry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Transient nil query stays fail-closed, retries, and auto-unblocks once
        // WindowServer returns an unlocked active session.
        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }

        let attempts = OSAllocatedUnfairLock(initialState: 0)
        appState.startInitialScreenLockProbe(retryDelay: .milliseconds(15)) {
            let count = attempts.withLock { state -> Int in
                state += 1
                return state
            }
            if count == 1 { return nil }
            return InitialSessionLockSnapshot(isScreenLocked: false, isSessionResigned: false)
        }
        await appState.runawayGuard.initialLockProbeTask?.value
        XCTAssertGreaterThanOrEqual(attempts.withLock { $0 }, 2)
        XCTAssertFalse(appState.runawayGuard.isInitialLockStatePending)
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertFalse(appState.runawayGuard.preRollVetoLock.withLock { $0 })

        // 2. If a live screen-lock event arrives while retrying after a nil query,
        // the eventual retry resolves only the still-pending session field and
        // preserves the newer live screen-lock state.
        let root2 = root.appendingPathComponent("live-merge", isDirectory: true)
        let (appState2, _) = await makeIsolatedAppState(root: root2)
        defer { appState2.runawayGuard.sleepPowerGate?.stop() }

        let gate = DispatchSemaphore(value: 0)
        let attempts2 = OSAllocatedUnfairLock(initialState: 0)
        appState2.startInitialScreenLockProbe(retryDelay: .milliseconds(15)) {
            let count = attempts2.withLock { state -> Int in
                state += 1
                return state
            }
            if count == 1 { return nil }
            gate.wait()
            return InitialSessionLockSnapshot(isScreenLocked: false, isSessionResigned: false)
        }
        // Wait for attempt 1 (nil) and then deliver live screen lock before attempt 2 returns.
        let deadline = Date().addingTimeInterval(2.0)
        while attempts2.withLock({ $0 }) < 1 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        appState2.handleScreenLocked()
        gate.signal()
        await appState2.runawayGuard.initialLockProbeTask?.value
        XCTAssertTrue(appState2.runawayGuard.isScreenLocked)
        XCTAssertFalse(appState2.runawayGuard.isSessionResigned)
        XCTAssertFalse(appState2.runawayGuard.isInitialLockStatePending)
        XCTAssertTrue(appState2.runawayGuard.isScreenOrSessionLocked)
    }

    func testRisingNoiseFloorCannotReverseLatchedPreservationOfFirstWord() {
        var guardState = DictationRunawayGuard(startedUptime: 100)
        // Brief word on ticks 1-3 before any baseline settles.
        guardState.recordLevel(0.34, at: 100.0)
        guardState.recordLevel(0.36, at: 100.1)
        guardState.recordLevel(0.31, at: 100.2)
        // Room settles quietly at 0.02 -> preservation latches.
        for step in 0..<40 {
            guardState.recordLevel(0.02, at: 101.0 + Double(step) * 0.1)
        }
        XCTAssertTrue(guardState.hasLatchedPeakAudioAboveFloor)

        // From t=38s onward, background gradually rises to 0.32 (above 0.36 - 0.09 = 0.27).
        for step in 0..<220 {
            let progress = Float(step) / 219.0
            let risingFloor = 0.02 + progress * 0.30
            guardState.recordLevel(risingFloor, at: 138.0 + Double(step) * 0.1)
        }
        XCTAssertEqual(guardState.evaluate(at: 160.0), .trigger(reason: .initialSilence))
        XCTAssertTrue(guardState.shouldPreserveSpeechForDictation(for: .initialSilence))
    }

    @MainActor
    func testAppStateVoicedChunkWrittenJustBeforeTimeoutPreservesCaptureWithoutMeterTick() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-late-sink-onset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 200
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)

        appState.audioRecorder.captureSink.arm()
        defer { appState.audioRecorder.captureSink.disarm() }
        await appState.startDictation(triggerUptime: clock)
        let session = try XCTUnwrap(appState.dictationSession)
        let gen = appState.runawayGuard.generation

        for step in 0..<20 {
            clock = 201.0 + Double(step) * 0.1
            appState.recordRunawayGuardLevel(0.02)
        }
        // User starts speaking just before 60s timeout — captureSink records the
        // voiced chunk before the next 100ms meter tick fires.
        clock = 259.95
        let voicedChunk = [Int16](repeating: 7_500, count: 1_600)
        voicedChunk.withUnsafeBufferPointer { buffer in
            appState.audioRecorder.captureSink.append(buffer, arrivalUptime: clock)
        }
        clock = 260.0
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        await appState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertNotEqual(session.phase, .cancelled)
    }

    @MainActor
    func testMicroIndicatorCalloutSurfacesRunawayCountdownAcrossFloatingStylesAndCommandMode() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.02, elapsed: 155))
        coordinator.recordingLiveText = "earlier words"
        coordinator.runawayWarningHint = "No voice detected — saving in 25s"

        // Glass Orb prioritizes countdown over live text.
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForCoordinator(coordinator, style: .glassOrb),
            .live("No voice detected — saving in 25s")
        )
        // Caret Dot (tiny floating style) also surfaces the countdown.
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForCoordinator(coordinator, style: .caretDot),
            .live("No voice detected — saving in 25s")
        )
        // Command listening on floating micro indicators also surfaces the countdown.
        coordinator.setState(.command(stage: .listening(level: 0.02, elapsed: 48)))
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForCoordinator(coordinator, style: .caretDot),
            .live("No voice detected — saving in 25s")
        )
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForCoordinator(coordinator, style: .glassOrb),
            .live("No voice detected — saving in 25s")
        )
        // Once countdown clears, normal resolution resumes.
        coordinator.runawayWarningHint = nil
        coordinator.setState(.recording(mode: .dictation, level: 0.3, elapsed: 156))
        coordinator.recordingLiveText = "resumed words"
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForCoordinator(coordinator, style: .glassOrb),
            .live("resumed words")
        )
        XCTAssertNil(
            MicroIndicatorCalloutContent.resolveForCoordinator(coordinator, style: .caretDot)
        )
    }

    func testSinkPeakBurstLatchesPreservationAcrossRisingNoiseFloorWarningToTrigger() {
        var guardState = DictationRunawayGuard(startedUptime: 100)
        // Room floor at 0.18.
        for step in 0..<20 {
            guardState.recordLevel(0.18, at: 100.0 + Double(step) * 0.1)
        }
        // Short audio burst averages 0.2365 on the meter (below 0.18 + 0.09 = 0.27)
        // while the capture sink recorded a 0.32 chunk peak (above 0.27).
        guardState.recordLevel(0.2365, at: 103.0)
        guardState.observeSinkPeak(0.32)
        XCTAssertTrue(guardState.hasLatchedPeakAudioAboveFloor)
        XCTAssertEqual(
            guardState.evaluate(at: 145.0),
            .warning(reason: .initialSilence, secondsRemaining: 15)
        )
        XCTAssertTrue(guardState.shouldPreserveSpeechForDictation(for: .initialSilence, currentSinkPeakLevel: 0.32))

        // Noise floor rises gradually to 0.29 (so 0.32 < 0.29 + 0.09 = 0.38).
        for step in 0..<140 {
            let progress = Float(step) / 139.0
            let risingFloor = 0.18 + progress * 0.11
            guardState.recordLevel(risingFloor, at: 145.5 + Double(step) * 0.1)
            guardState.observeSinkPeak(0.32)
        }
        // Trigger at 60s must stay on the "saving" preservation path, never flipping to cancel.
        XCTAssertEqual(guardState.evaluate(at: 160.0), .trigger(reason: .initialSilence))
        XCTAssertTrue(guardState.shouldPreserveSpeechForDictation(for: .initialSilence, currentSinkPeakLevel: 0.32))
    }

    @MainActor
    func testIndicatorVisualizationRouterRefreshesActiveAdapterOnRunawayWarningChange() async throws {
        final class SpyAdapter: IndicatorVisualizationAdapter {
            let style: DictationIndicatorStyle = .glassOrb
            let capabilities: IndicatorVisualizationCapabilities = .floatingMicroOwner
            var isVisible: Bool = false
            var renderCount = 0

            func setup() {}
            func teardown() {}
            func render(snapshot: IndicatorVisualizationSnapshot, isActiveForSelection: Bool) {
                if isActiveForSelection { renderCount += 1 }
            }
            func indicatorAnchor() -> (rect: CGRect, edge: FloatingTooltipEdge)? { nil }
            func repositionForDisplayChange() {}
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-router-warning-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousStyle = appState.settingsManager.dictationIndicatorStyle
        appState.settingsManager.dictationIndicatorStyle = .glassOrb
        defer { appState.settingsManager.dictationIndicatorStyle = previousStyle }

        // Set recording state BEFORE router.setup() so no asynchronous state
        // transition render is queued when we capture the baseline count.
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.01, elapsed: 40))

        let spy = SpyAdapter()
        let router = IndicatorVisualizationRouter(
            appState: appState,
            coordinator: appState.notchCoordinator,
            adapters: [spy]
        )
        router.setup()
        defer { router.teardown() }

        try await Task.sleep(for: .milliseconds(50))
        let baselineRenders = spy.renderCount

        // Changing ONLY `runawayWarningHint` (with no state/liveText change) must
        // wake the router and re-render the active adapter.
        appState.notchCoordinator.runawayWarningHint = "No voice detected — cancelling in 15s"
        let deadline = Date().addingTimeInterval(2.0)
        while spy.renderCount == baselineRenders && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(spy.renderCount, baselineRenders)
    }

    @MainActor
    func testGlassCircleAndMenuBarGlyphSurfaceRunawayCountdownWithLivePreviewDisabled() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .dictation, level: 0.01, elapsed: 48))
        coordinator.runawayWarningHint = "No voice detected — cancelling in 12s"

        // Glass Circle surfaces the countdown even when live transcript preview is OFF.
        let circleChannel = coordinator.glassCircleTranscriptChannel(liveTranscriptPreviewEnabled: false)
        XCTAssertTrue(circleChannel.enabled)
        XCTAssertEqual(circleChannel.text, "No voice detected — cancelling in 12s")

        // Menu Bar Glyph resolves the countdown for both dictation and command listening.
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForMenuBarWarning(
                state: coordinator.state,
                runawayWarningHint: coordinator.runawayWarningHint
            ),
            .live("No voice detected — cancelling in 12s")
        )
        coordinator.setState(.command(stage: .listening(level: 0.01, elapsed: 48)))
        XCTAssertEqual(
            MicroIndicatorCalloutContent.resolveForMenuBarWarning(
                state: coordinator.state,
                runawayWarningHint: coordinator.runawayWarningHint
            ),
            .live("No voice detected — cancelling in 12s")
        )

        // Clearing the warning restores Glass Circle's disabled preview state and hides menu bar warning.
        coordinator.runawayWarningHint = nil
        let clearedChannel = coordinator.glassCircleTranscriptChannel(liveTranscriptPreviewEnabled: false)
        XCTAssertFalse(clearedChannel.enabled)
        XCTAssertNil(clearedChannel.text)
        XCTAssertNil(
            MicroIndicatorCalloutContent.resolveForMenuBarWarning(
                state: coordinator.state,
                runawayWarningHint: coordinator.runawayWarningHint
            )
        )
    }

    @MainActor
    func testAppStateLatePartialTranscriptDuringTriggerHandoffPreventsDestructiveCancellation() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-late-partial-handoff-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        var clock: TimeInterval = 400
        appState.runawayGuard.uptimeProvider = { clock }
        appState.runawayGuard.tickInterval = .seconds(3600)

        await appState.startDictation(triggerUptime: clock)
        let session = try XCTUnwrap(appState.dictationSession)
        let gen = appState.runawayGuard.generation

        for step in 0..<10 {
            clock = 401.0 + Double(step) * 0.1
            appState.recordRunawayGuardLevel(0.02)
        }
        // Timeout fires with zero speech evidence so far and schedules activeTriggerTask.
        clock = 461.0
        await appState.evaluateRunawayGuardTick(expectedGeneration: gen)
        XCTAssertNotNil(appState.runawayGuard.activeTriggerTask)

        // Before activeTriggerTask executes, a partial transcript arrives from audio
        // recorded right before the deadline.
        appState.noteRunawayGuardTranscriptSpeech("late decoded word")

        await appState.runawayGuard.activeTriggerTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertNotEqual(session.phase, .cancelled)
    }

    func testRecurringShortSpokenWordsKeepRecordingActivePastOneMinute() {
        var guardState = DictationRunawayGuard(startedUptime: 0)
        // Dictating one short ~300 ms word per second ("one, two, three...") for 60s.
        for second in 0..<60 {
            for tick in 0..<10 {
                let t = Double(second) + Double(tick) * 0.1
                let level: Float = (tick >= 2 && tick <= 4) ? 0.36 : 0.02
                guardState.recordLevel(level, at: t)
            }
        }
        XCTAssertTrue(guardState.hasDetectedSpeech)
        XCTAssertEqual(guardState.evaluate(at: 60.0), .active)
    }

    func testCaptureSinkPublishesVoicedPeakBeforeDiskWriteFlushCompletes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sink-peak-before-flush-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sink = DictationCaptureSink()
        let enteredFlush = DispatchSemaphore(value: 0)
        let releaseFlush = DispatchSemaphore(value: 0)
        let appendFinished = DispatchSemaphore(value: 0)
        sink.onBeforeDiskWriteForTesting = {
            enteredFlush.signal()
            releaseFlush.wait()
        }

        let url = root.appendingPathComponent("capture.caf")
        let token = try sink.beginRecording(to: url)

        var guardState = DictationRunawayGuard(startedUptime: 100)
        for step in 0..<10 {
            guardState.recordLevel(0.02, at: 100 + Double(step) * 0.1)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            // 1,600 Int16 samples = 3,200 bytes -> hits flushThresholdBytes inside writer.append.
            let voiced = [Int16](repeating: 8_000, count: 1_600)
            voiced.withUnsafeBufferPointer { buffer in
                sink.append(buffer, arrivalUptime: 159.98)
            }
            appendFinished.signal()
        }

        XCTAssertEqual(enteredFlush.wait(timeout: .now() + 2), .success)
        // While disk flush is STILL blocked, the sink must already publish the
        // voiced chunk peak so a concurrent 60s timeout preserves instead of cancelling.
        let peakDuringBlockedFlush = AudioRecorder.normalizedAudioPower(sink.currentCapturePeakPowerDb)
        XCTAssertGreaterThan(peakDuringBlockedFlush, 0.5)
        XCTAssertTrue(
            guardState.shouldPreserveSpeechForDictation(
                for: .initialSilence,
                currentSinkPeakLevel: peakDuringBlockedFlush
            )
        )

        releaseFlush.signal()
        XCTAssertEqual(appendFinished.wait(timeout: .now() + 2), .success)
        sink.onBeforeDiskWriteForTesting = nil
        _ = sink.finish(token)
    }

    @MainActor
    func testAppStateScreenLockDoesNotResumeHotMicWhileLockedAndDefersUntilUnlock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-hotmic-lock-defer-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var resumeCount = 0
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCount += 1
        }

        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)

        // Lock screen AND resign session -> cancellation completes, Hot Mic stays paused.
        appState.handleScreenLocked()
        appState.handleSessionDidResignActive()
        await appState.runawayGuard.screenLockCancellationTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(resumeCount, 0)

        // Clearing only screen lock while session is still resigned must NOT resume Hot Mic.
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(resumeCount, 0)

        // Once both lock flags clear, deferred Hot Mic restoration runs.
        appState.handleSessionDidBecomeActive()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(resumeCount, 1)
    }

    @MainActor
    func testIdleScreenLockRetiresHotMicAndSuppressesLowLatencyWarmUp() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-idle-lock-bg-mic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousLowLatency = appState.settingsManager.lowLatencyMode
        appState.settingsManager.lowLatencyMode = true
        defer { appState.settingsManager.lowLatencyMode = previousLowLatency }

        var stopCount = 0
        appState.runawayGuard.stopHotMicAction = { _ in
            stopCount += 1
        }

        // No dictation is active, yet locking the screen must retire Hot Mic
        // and suppress low-latency persistent warm-up.
        XCTAssertFalse(appState.isRecording)
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        XCTAssertEqual(stopCount, 1)

        // Calling activateLowLatencyMode() while locked must stay suppressed.
        appState.activateLowLatencyMode()
        XCTAssertFalse(appState.isLowLatencyReady)

        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
    }

    @MainActor
    func testSleepThenLockedWakeThenUnlockRestartsStoppedHotMic() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-locked-wake-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var startCount = 0
        appState.runawayGuard.startHotMicAction = { _ in
            startCount += 1
            return true
        }
        appState.runawayGuard.stopHotMicAction = { _ in }

        // Sleep stops Hot Mic (isPaused == false, isActive == false).
        // System wakes while screen is locked -> Hot Mic must NOT start yet
        // (stop right before workspaceSyncEngine.start() in isolated test env).
        appState.handleScreenLocked()
        appState.prepareForSystemSleep()
        await appState.finishSystemSleepPreparation(stillOwnsTransition: { true })
        appState.prepareForSystemWake()
        var wakeChecks = 0
        await appState.finishSystemWakePreparation(stillOwnsTransition: {
            wakeChecks += 1
            return wakeChecks <= 3
        })
        XCTAssertEqual(startCount, 0)
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)

        // Unlock -> deferred restore starts the stopped, enabled Hot Mic.
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCount, 1)
    }

    @MainActor
    func testRedundantUnlockCoalescesInFlightResumeAndInterveningLockJoinsBeforeRetry() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-unlock-coalesce-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }

        var resumeCalls = 0
        var activeResumes = 0
        var maxConcurrentResumes = 0
        var releaseFirstResume: CheckedContinuation<Void, Never>?
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
            activeResumes += 1
            maxConcurrentResumes = max(maxConcurrentResumes, activeResumes)
            defer { activeResumes -= 1 }
            if resumeCalls == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirstResume = continuation
                }
            }
        }

        // 1. Lock -> unlock #1 suspends inside resume. Redundant unlock #2
        // (sessionDidBecomeActive) must coalesce without cancelling unlock #1.
        appState.handleScreenLocked()
        appState.handleScreenUnlocked()
        let deadline = Date().addingTimeInterval(2.0)
        while releaseFirstResume == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let firstTask = try XCTUnwrap(appState.runawayGuard.deferredHotMicResumeTask)
        appState.handleSessionDidBecomeActive()
        XCTAssertFalse(firstTask.isCancelled)
        XCTAssertEqual(resumeCalls, 1)

        // 2. Genuine intervening lock cancels task #1, and unlock #3 joins
        // task #1 before invoking resume #2 (never running two resumes at once).
        appState.handleScreenLocked()
        XCTAssertTrue(firstTask.isCancelled)
        appState.handleScreenUnlocked()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(resumeCalls, 1) // still waiting for cancelled task #1 to finish

        releaseFirstResume?.resume()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(resumeCalls, 2)
        XCTAssertEqual(maxConcurrentResumes, 1)
    }

    @MainActor
    func testScreenLockAndSleepVetoWarmSessionRetention() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-warm-retain-veto-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }

        XCTAssertTrue(appState.audioRecorder.shouldRetainWarmSession())

        // Screen lock during a finishing dictation vetoes promoting the
        // capture session to a warm session in `cleanupCaptureResources`.
        appState.handleScreenLocked()
        XCTAssertFalse(appState.audioRecorder.shouldRetainWarmSession())
        appState.handleScreenUnlocked()
        XCTAssertTrue(appState.audioRecorder.shouldRetainWarmSession())

        // Fast user switching also vetoes warm-session retention.
        appState.handleSessionDidResignActive()
        XCTAssertFalse(appState.audioRecorder.shouldRetainWarmSession())
        appState.handleSessionDidBecomeActive()
        XCTAssertTrue(appState.audioRecorder.shouldRetainWarmSession())

        // System sleep vetoes warm-session retention until wake.
        appState.prepareForSystemSleep()
        XCTAssertFalse(appState.audioRecorder.shouldRetainWarmSession())
        appState.prepareForSystemWake()
        XCTAssertTrue(appState.audioRecorder.shouldRetainWarmSession())
    }

    @MainActor
    func testUnlockDuringPreservedMemoRestartsHotMicWhenMemoEnds() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-memo-unlock-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var stopCount = 0
        var startCount = 0
        appState.runawayGuard.stopHotMicAction = { state in
            stopCount += 1
            state.hotMicPausedForTesting = false
        }
        appState.runawayGuard.startHotMicAction = { _ in
            startCount += 1
            return true
        }

        // Memo is recording with Hot Mic paused. Screen lock preserves the
        // memo while stopping Hot Mic (clearing isPaused).
        await appState.startMemo()
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        XCTAssertEqual(stopCount, 1)
        XCTAssertTrue(appState.isRecording)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Unlock while memo is still recording must NOT start Hot Mic yet,
        // and must retain the pending restart flag until the memo ends.
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCount, 0)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Memo ends -> endMemo schedules deferred Hot Mic restart once.
        await appState.endMemo()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(startCount, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Subsequent idle resume does not double-start Hot Mic.
        let second = await appState.resumeHotMicAfterDictation()
        XCTAssertFalse(second)
        XCTAssertEqual(startCount, 1)
    }

    @MainActor
    func testCancelledUnlockAndLifecycleEpochProtectHotMicSetting() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-hotmic-cancel-epoch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        let epoch0 = appState.runawayGuard.hotMicLifecycleEpoch
        appState.handleScreenLocked()
        let epoch1 = appState.runawayGuard.hotMicLifecycleEpoch
        XCTAssertGreaterThan(epoch1, epoch0)

        appState.handleScreenUnlocked()
        appState.handleSessionDidResignActive()
        let epoch2 = appState.runawayGuard.hotMicLifecycleEpoch
        XCTAssertGreaterThan(epoch2, epoch1)

        appState.handleSessionDidBecomeActive()
        appState.prepareForSystemSleep()
        let epoch3 = appState.runawayGuard.hotMicLifecycleEpoch
        XCTAssertGreaterThan(epoch3, epoch2)
        appState.prepareForSystemWake()

        // A cancelled startHotMic task must never disable hotMicEnabled or
        // surface a spurious failure error.
        let cancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await appState.startHotMic()
        }
        await cancelledTask.value
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        if case .error = appState.notchCoordinator.state {
            XCTFail("Cancelled startHotMic should not show an error state")
        }
    }

    @MainActor
    func testSecondLockUnlockDuringHeldCancellationDoesNotDeadlock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-double-lock-no-deadlock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var stopCount = 0
        var startCount = 0
        appState.runawayGuard.stopHotMicAction = { _ in
            stopCount += 1
        }
        appState.runawayGuard.startHotMicAction = { _ in
            startCount += 1
            return true
        }

        var enteredClearCapture = false
        var releaseClearCapture: CheckedContinuation<Void, Never>?
        appState.beforeClearOwnedActiveCaptureForTesting = {
            guard !enteredClearCapture else { return }
            enteredClearCapture = true
            await withCheckedContinuation { continuation in
                releaseClearCapture = continuation
            }
        }
        defer { appState.beforeClearOwnedActiveCaptureForTesting = nil }

        // 1. Start dictation, lock #1, and pause cancellation inside capture cleanup.
        await appState.startDictation()
        await installActiveCaptureMarker(for: appState, root: root)
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        let deadline = Date().addingTimeInterval(2.0)
        while !enteredClearCapture && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(enteredClearCapture)

        // 2. Unlock #1 reaches `await lockTask.value`, then Lock #2 + Unlock #2
        // arrive while cancellation is still paused.
        appState.handleScreenUnlocked()
        try await Task.sleep(for: .milliseconds(30))
        appState.handleScreenLocked()
        appState.handleScreenUnlocked()

        // 3. Releasing capture cleanup must finish cleanly without deadlocking
        // between cancellation, lock #2 stop, and unlock #1/#2 tasks.
        releaseClearCapture?.resume()
        await appState.runawayGuard.screenLockCancellationTask?.value
        await appState.runawayGuard.lockBackgroundMicTask?.value
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertFalse(appState.isRecording)
        XCTAssertFalse(appState.isFinishingCapture)
        XCTAssertFalse(appState.runawayGuard.isLifecycleCancellationInFlight)
        XCTAssertEqual(stopCount, 2)
        XCTAssertEqual(startCount, 1)

        // A new dictation can start cleanly right afterwards.
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        await appState.cancelRecording(reason: "test_cleanup", shouldTrackCancellation: false)
    }

    @MainActor
    func testMemoStartingDuringUnlockHotMicDiscoveryKeepsRestartPendingUntilMemoEnds() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-memo-during-unlock-discovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }

        var attempts = 0
        var releaseFirstDiscovery: CheckedContinuation<Void, Never>?
        appState.runawayGuard.startHotMicAction = { state in
            attempts += 1
            if attempts == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirstDiscovery = continuation
                }
                // Simulate `startHotMic()` bailing after discovery because
                // admission was lost to the newly started memo.
                return state.allowsBackgroundMicrophoneActivation
            }
            return state.allowsBackgroundMicrophoneActivation
        }

        // 1. Lock -> Unlock suspends in Hot Mic device discovery.
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        appState.handleScreenUnlocked()
        let deadline = Date().addingTimeInterval(2.0)
        while releaseFirstDiscovery == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(attempts, 1)

        // 2. Start a memo while discovery is in flight; discovery finishes and
        // bails without activating Hot Mic. Restart flag must stay pending.
        await appState.startMemo()
        XCTAssertTrue(appState.isRecording)
        releaseFirstDiscovery?.resume()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // 3. When the memo ends, deferred Hot Mic restart runs and succeeds.
        await appState.endMemo()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertFalse(appState.isRecording)
        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testMeetingBecomingIdleConsumesPendingDeferredHotMicRestart() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-meeting-idle-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }
        var attempts = 0
        appState.runawayGuard.startHotMicAction = { _ in
            attempts += 1
            return true
        }

        // Lock sets the pending restart flag while Hot Mic is enabled.
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // While locked (admission blocked), meeting idle callback must not
        // clear the pending flag or start Hot Mic.
        appState.handleMeetingCaptureStateBecameIdle()
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Simulate unlock having already run while a meeting was finalizing,
        // leaving `needsHotMicRestartAfterLock` set once unlocked & idle.
        appState.runawayGuard.isScreenLocked = false
        appState.handleMeetingCaptureStateBecameIdle()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testCancelledUnlockReturningTrueDoesNotClearNextLockRestartFlag() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-cancelled-unlock-flag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }

        var attempts = 0
        var releaseFirstStart: CheckedContinuation<Void, Never>?
        appState.runawayGuard.startHotMicAction = { _ in
            attempts += 1
            if attempts == 1 {
                await withCheckedContinuation { continuation in
                    releaseFirstStart = continuation
                }
                // Simulate `startHotMic()` returning true because the engine
                // paused for a newly started memo before the second lock arrived.
                return true
            }
            return true
        }

        // 1. Lock #1 -> Unlock #1 suspends inside Hot Mic startup.
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        appState.handleScreenUnlocked()
        let deadline = Date().addingTimeInterval(2.0)
        while releaseFirstStart == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(attempts, 1)

        // 2. Memo starts, then Lock #2 arrives while Unlock #1 is still suspended.
        await appState.startMemo()
        XCTAssertTrue(appState.isRecording)
        appState.handleScreenLocked()
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // 3. Cancelled Unlock #1 unwinds returning `true`; it must NOT clear
        // Lock #2's `needsHotMicRestartAfterLock` flag.
        releaseFirstStart?.resume()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // 4. Unlock #2 occurs while the memo is still recording; once the memo
        // ends, Hot Mic cleanly restarts.
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        await appState.endMemo()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(attempts, 2)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testFailedMeetingStartRestartsPendingHotMicAfterSuppressionClears() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-failed-meeting-start-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }
        var attempts = 0
        appState.runawayGuard.startHotMicAction = { _ in
            attempts += 1
            return true
        }

        // Lock + unlock while a meeting start is in flight inside
        // `startMeetingRecording()` (holding `hasMeetingWarmUpStartupSuppression`),
        // then fail/cancel meeting startup. `onCaptureStateBecameIdle` fires
        // while suppression is still active; the outer defer must restart Hot Mic
        // after clearing suppression.
        let meetingManager = try XCTUnwrap(appState.meetingRecorderManager)
        var enteredStart = false
        var releaseStart: CheckedContinuation<Void, Never>?
        meetingManager.debugOnStartSessionEntered = {
            await MainActor.run {
                enteredStart = true
            }
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    releaseStart = continuation
                }
            }
        }
        defer { meetingManager.debugOnStartSessionEntered = nil }

        let startTask = Task { @MainActor in
            await appState.startMeetingRecording()
        }
        let deadline = Date().addingTimeInterval(2.0)
        while (!enteredStart || releaseStart == nil) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(enteredStart)
        XCTAssertTrue(meetingManager.isStartingSession)

        // Lock + unlock while meeting startup is active.
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Cancel/fail meeting startup -> recorder fires `onCaptureStateBecameIdle`
        // before `startMeetingRecording`'s defer clears startup suppression, and
        // the defer then consumes the pending Hot Mic restart.
        startTask.cancel()
        releaseStart?.resume()
        await startTask.value
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertFalse(meetingManager.isStartingSession)
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testMeetingStartingDuringUnlockHotMicPauseResumesPausedEngineWhenMeetingBecomesIdle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-meeting-pause-unlock-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }

        var startCalls = 0
        var resumeCalls = 0
        var releasePause: CheckedContinuation<Void, Never>?
        appState.runawayGuard.startHotMicAction = { state in
            startCalls += 1
            // Simulate a meeting starting while `hotMicManager.start()` was
            // loading: `retireHotMicAfterAdmissionLoss()` marks Hot Mic paused
            // and suspends inside `HotMicManager.pause()` awaiting reset.
            state.hotMicPausedForTesting = true
            await withCheckedContinuation { continuation in
                releasePause = continuation
            }
            return state.hotMicManager.isActive || !state.settingsManager.hotMicEnabled
        }
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
        }

        // 1. Lock -> Unlock enters `startHotMicAction` and suspends inside pause.
        appState.handleScreenLocked()
        await appState.runawayGuard.lockBackgroundMicTask?.value
        appState.handleScreenUnlocked()
        let deadline = Date().addingTimeInterval(2.0)
        while releasePause == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(startCalls, 1)
        XCTAssertTrue(appState.runawayGuard.isExecutingDeferredHotMicResume)

        // 2. While `pause()` is still suspended, the meeting startup fails and
        // delivers `handleMeetingCaptureStateBecameIdle()`. It records a retry.
        appState.handleMeetingCaptureStateBecameIdle()
        XCTAssertTrue(appState.runawayGuard.needsDeferredHotMicRetryAfterActiveRun)
        XCTAssertEqual(resumeCalls, 0)

        // 3. Releasing `pause()` lets the first unlock task finish; its defer
        // automatically schedules the retry, which resumes the paused engine.
        let firstTask = appState.runawayGuard.deferredHotMicResumeTask
        releasePause?.resume()
        await firstTask?.value
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCalls, 1)
        XCTAssertEqual(resumeCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
        XCTAssertFalse(appState.runawayGuard.needsDeferredHotMicRetryAfterActiveRun)
    }

    @MainActor
    func testPausedEngineRetryInterruptedByFailedMeetingResumesWhenPauseFinishes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-paused-retry-meeting-fail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        let meetingManager = try XCTUnwrap(appState.meetingRecorderManager)
        var resumeCalls = 0
        var retireCalls = 0
        var startCalls = 0
        var releaseRetirePause: CheckedContinuation<Void, Never>?

        appState.runawayGuard.stopHotMicAction = { _ in }
        appState.runawayGuard.startHotMicAction = { _ in
            startCalls += 1
            return true
        }
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
            if resumeCalls == 1 {
                // Simulate a meeting starting while the paused engine is resuming,
                // revoking background mic admission right before post-resume check.
                meetingManager.debugBeginSyntheticRecordingForTesting()
            }
        }
        appState.runawayGuard.retireHotMicAfterAdmissionLossAction = { _ in
            retireCalls += 1
            await withCheckedContinuation { continuation in
                releaseRetirePause = continuation
            }
        }

        // 1. Start deferred restoration with a paused engine and pending flag.
        appState.runawayGuard.needsHotMicRestartAfterLock = true
        appState.handleScreenUnlocked()

        let deadline = Date().addingTimeInterval(2.0)
        while releaseRetirePause == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(resumeCalls, 1)
        XCTAssertEqual(retireCalls, 1)
        XCTAssertTrue(appState.runawayGuard.isExecutingDeferredHotMicResume)

        // 2. While `retireHotMicAfterAdmissionLoss` (`pause()`) is suspended,
        // the meeting fails/stops and delivers `handleMeetingCaptureStateBecameIdle()`.
        await meetingManager.discardSession()
        XCTAssertTrue(appState.allowsBackgroundMicrophoneActivation)
        XCTAssertTrue(appState.runawayGuard.needsDeferredHotMicRetryAfterActiveRun)

        // 3. Releasing pause lets `resumeHotMicAfterDictation` return false,
        // preserving `needsHotMicRestartAfterLock` so the defer retries and
        // resumes the paused engine cleanly.
        let firstTask = appState.runawayGuard.deferredHotMicResumeTask
        releaseRetirePause?.resume()
        await firstTask?.value
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertEqual(resumeCalls, 2)
        XCTAssertEqual(retireCalls, 1)
        XCTAssertEqual(startCalls, 0)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
        XCTAssertFalse(appState.runawayGuard.needsDeferredHotMicRetryAfterActiveRun)
    }

    @MainActor
    func testInitialScreenLockProbeUnlockedBeforeModelReadyUnblocksCaptureWithoutDisablingHotMic() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-probe-before-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let emptyRegistry = ModelRegistry(adapters: [])
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: emptyRegistry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        XCTAssertFalse(appState.modelRegistry.activeIsReady)
        appState.startInitialScreenLockProbe(retryDelay: .milliseconds(10)) {
            InitialSessionLockSnapshot(isScreenLocked: false, isSessionResigned: false)
        }
        await appState.runawayGuard.initialLockProbeTask?.value

        // Session is immediately unblocked for local capture, and Hot Mic
        // remains enabled for post-window model preparation instead of being
        // disabled prematurely by an early launch probe.
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertFalse(appState.runawayGuard.preRollVetoLock.withLock { $0 })
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
    }

    @MainActor
    func testUnlockAfterLockedStartupProbeBeforeModelReadyPreservesHotMicEnabled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-unlock-after-locked-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let emptyRegistry = ModelRegistry(adapters: [])
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: emptyRegistry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        // 1. Startup probe resolves locked while launch model preparation has
        // not started yet (e.g., slow Keychain hydration).
        XCTAssertFalse(appState.modelRegistry.activeIsReady)
        appState.startInitialScreenLockProbe(retryDelay: .milliseconds(10)) {
            InitialSessionLockSnapshot(isScreenLocked: true, isSessionResigned: false)
        }
        await appState.runawayGuard.initialLockProbeTask?.value
        await appState.runawayGuard.lockBackgroundMicTask?.value
        XCTAssertTrue(appState.runawayGuard.isScreenLocked)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // 2. Live screen unlock before model preparation starts must NOT call
        // `startHotMic()` and flip `hotMicEnabled = false`.
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertFalse(appState.runawayGuard.isScreenOrSessionLocked)
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        if case .error = appState.notchCoordinator.state {
            XCTFail("Unlock before launch model readiness must not show a Hot Mic error")
        }
    }

    @MainActor
    func testInterruptedSettingsHotMicStartRecordsPendingRestartForCaptureEnd() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-settings-hotmic-interrupted-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var deferredStartCalls = 0
        appState.runawayGuard.startHotMicAction = { _ in
            deferredStartCalls += 1
            return true
        }

        // Start a dictation so background microphone admission is revoked,
        // then call `startHotMic()` directly (as Settings does when toggled on).
        await appState.startDictation()
        XCTAssertTrue(appState.isRecording)
        XCTAssertFalse(appState.allowsBackgroundMicrophoneActivation)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)

        await appState.startHotMic()
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)
        XCTAssertEqual(deferredStartCalls, 0)

        // Ending/cancelling dictation consumes the pending restart and starts Hot Mic.
        await appState.cancelRecording(reason: "user_escape", shouldTrackCancellation: false)
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(deferredStartCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testSettingsHotMicRetiredAfterMeetingAlreadyFailedResumesImmediately() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-settings-retire-reopened-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var resumeCalls = 0
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
        }

        // Simulate Settings `startHotMic()` finishing `retireHotMicAfterAdmissionLoss()`
        // AFTER a failed meeting already delivered `handleMeetingCaptureStateBecameIdle()`
        // and reopened `allowsBackgroundMicrophoneActivation`.
        XCTAssertTrue(appState.allowsBackgroundMicrophoneActivation)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)

        await appState.runawayGuard.retireHotMicAfterAdmissionLossAction(appState)
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertEqual(resumeCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testWakeBeforeLaunchModelReadyPreservesHotMicEnabled() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-wake-before-model-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let emptyRegistry = ModelRegistry(adapters: [])
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: emptyRegistry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        XCTAssertFalse(appState.modelRegistry.activeIsReady)
        appState.prepareForSystemSleep()
        appState.prepareForSystemWake()
        var wakeChecks = 0
        await appState.finishSystemWakePreparation(stillOwnsTransition: {
            wakeChecks += 1
            return wakeChecks <= 3
        })

        // Waking into an unlocked session before launch model preparation starts
        // must preserve `hotMicEnabled` and show no error.
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        if case .error = appState.notchCoordinator.state {
            XCTFail("Wake before launch model readiness must not show a Hot Mic error")
        }
    }

    @MainActor
    func testSleepWakeDuringModelSwitchRestartsHotMicOnceWhenModelBecomesReady() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-sleep-model-switch-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = false
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var startCalls = 0
        appState.runawayGuard.stopHotMicAction = { _ in }
        appState.runawayGuard.startHotMicAction = { _ in
            startCalls += 1
            return true
        }

        // 1. Sleep + wake + unlock while the selected model is still downloading/unloaded.
        XCTAssertFalse(appState.modelRegistry.activeIsReady)
        appState.handleScreenLocked()
        appState.prepareForSystemSleep()
        appState.prepareForSystemWake()
        var wakeChecks = 0
        await appState.finishSystemWakePreparation(stillOwnsTransition: {
            wakeChecks += 1
            return wakeChecks <= 3
        })
        appState.handleScreenUnlocked()
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertEqual(startCalls, 0)
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // 2. Selected model finishes preparing -> onPreparationFinished consumes
        // the pending restart and activates Hot Mic exactly once.
        try await registry.prepareActive(source: .settings)
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertTrue(appState.modelRegistry.activeIsReady)
        XCTAssertEqual(startCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testClearWorkspaceWithUnreadyModelDefersHotMicUntilModelBecomesReady() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-clear-workspace-model-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = false
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var startCalls = 0
        appState.runawayGuard.startHotMicAction = { _ in
            startCalls += 1
            return true
        }

        // Workspace cleanup finishes while the switched model is still downloading:
        // `restoreHotMicIfModelReadyOrDefer` must record a pending restart.
        XCTAssertFalse(appState.modelRegistry.activeIsReady)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
        await appState.restoreHotMicIfModelReadyOrDefer()
        XCTAssertEqual(startCalls, 0)
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // When model preparation completes, Hot Mic activates exactly once.
        try await registry.prepareActive(source: .settings)
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testUnlockedWakeUsesSingleHotMicStartOwnerAndDoesNotPublishListeningBeforeActive() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-unlocked-wake-single-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = false
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var startCalls = 0
        var releaseStart: CheckedContinuation<Void, Never>?
        appState.runawayGuard.startHotMicAction = { _ in
            startCalls += 1
            await withCheckedContinuation { continuation in
                releaseStart = continuation
            }
            return true
        }

        // Sleep sets pending restart; unlocked wake runs `finishSystemWakePreparation`.
        appState.prepareForSystemSleep()
        appState.prepareForSystemWake()
        var wakeChecks = 0
        await appState.finishSystemWakePreparation(stillOwnsTransition: {
            wakeChecks += 1
            return wakeChecks <= 3
        })

        let deadline = Date().addingTimeInterval(2.0)
        while releaseStart == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Only the single deferred start runs; `publishHotMicListeningIfActive()`
        // must not publish `.hotMic` or clear the flag while `isActive` is false.
        XCTAssertEqual(startCalls, 1)
        XCTAssertFalse(appState.publishHotMicListeningIfActive())
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Must not publish .hotMic before hotMicManager.isActive is true")
        }

        releaseStart?.resume()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testOrdinaryMeetingPausingHotMicResumesWhenMeetingBecomesIdle() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-ordinary-meeting-paused-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        let meetingManager = try XCTUnwrap(appState.meetingRecorderManager)
        var resumeCalls = 0
        var startCalls = 0
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
        }
        appState.runawayGuard.startHotMicAction = { _ in
            startCalls += 1
            return true
        }

        // Ordinary meeting pauses Hot Mic without any lock/sleep and records
        // the pending restart while meeting is active.
        meetingManager.debugBeginSyntheticRecordingForTesting()
        appState.noteHotMicStartInterruptedByAdmissionLoss()
        await appState.restoreHotMicIfModelReadyOrDefer()
        XCTAssertEqual(resumeCalls, 0)
        XCTAssertEqual(startCalls, 0)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Meeting finishes and becomes idle -> paused Hot Mic resumes once.
        await meetingManager.discardSession()
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(resumeCalls, 1)
        XCTAssertEqual(startCalls, 0)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testSleepAndLockClearStaleHotMicNotchStateBeforeWakeOrUnlock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-clear-stale-hotmic-notch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = false
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        appState.runawayGuard.stopHotMicAction = { _ in }

        // 1. Lock clears `.hotMic` notch state immediately.
        appState.notchCoordinator.setState(.hotMic(level: 0.4, liveText: "prior text"))
        appState.handleScreenLocked()
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Screen lock must clear stale .hotMic notch state")
        }
        appState.handleScreenUnlocked()

        // 2. Sleep clears `.hotMic` notch state, and waking while the model is
        // still unready must not leave `.hotMic` visible.
        appState.notchCoordinator.setState(.hotMic(level: 0.5, liveText: "prior text"))
        appState.prepareForSystemSleep()
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("System sleep must clear stale .hotMic notch state")
        }
        appState.prepareForSystemWake()
        var wakeChecks = 0
        await appState.finishSystemWakePreparation(stillOwnsTransition: {
            wakeChecks += 1
            return wakeChecks <= 3
        })
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Wake while model is unready must not display stale .hotMic notch state")
        }
    }

    @MainActor
    func testMeetingEndingWithUnreadyModelDefersPausedHotMicUntilModelBecomesReady() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-meeting-unready-paused-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = false
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        let meetingManager = try XCTUnwrap(appState.meetingRecorderManager)
        var resumeCalls = 0
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
        }

        // Meeting pauses Hot Mic, then user switches to a model still downloading.
        // Discarding the meeting must NOT resume the paused engine until the model is ready.
        meetingManager.debugBeginSyntheticRecordingForTesting()
        appState.noteHotMicStartInterruptedByAdmissionLoss()
        await meetingManager.discardSession()
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertEqual(resumeCalls, 0)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Once model preparation finishes, the paused engine resumes cleanly once.
        try await registry.prepareActive(source: .settings)
        await appState.runawayGuard.deferredHotMicResumeTask?.value

        XCTAssertEqual(resumeCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testHotMicDoneConfirmationFallbackYieldsToIdleAfterLock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-hotmic-done-fallback-lock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.stopHotMicAction = { _ in }

        // Trigger Hot Mic confirmation banner ("Copied!") with fallback to `.hotMic`,
        // then lock the screen before the auto-dismiss timer fires.
        appState.notchCoordinator.showDone(
            "Copied!",
            timeout: .milliseconds(30),
            fallback: .hotMic(level: 0, liveText: "")
        )
        appState.handleScreenLocked()
        try await Task.sleep(for: .milliseconds(100))

        // Auto-dismiss fallback must land on `.idle`, never restoring `.hotMic` while locked.
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Hot Mic confirmation fallback must not restore .hotMic after lock")
        }
        XCTAssertEqual(appState.notchCoordinator.state, .idle)
    }

    @MainActor
    func testModelSwitchDuringHotMicResumeRetiresAndRestoresWhenNewModelReady() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-model-switch-during-resume-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = true
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        appState.hotMicPausedForTesting = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var resumeCalls = 0
        appState.resumeHotMicAfterDictationOverrideForTesting = {
            resumeCalls += 1
            if resumeCalls == 1 {
                // Model switches to an undownloaded model while resume is awaiting device discovery.
                stub.isLoaded = false
            }
        }

        // 1. Resume begins with model ready, loses readiness mid-await -> retires
        // and keeps pending restart without publishing `.hotMic`.
        let firstResumed = await appState.resumeHotMicAfterDictation()
        XCTAssertFalse(firstResumed)
        XCTAssertEqual(resumeCalls, 1)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Must not publish .hotMic when model became unready mid-resume")
        }

        // 2. New model finishes preparing -> resumes Hot Mic once and clears flag.
        try await registry.prepareActive(source: .settings)
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(resumeCalls, 2)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testQueuedHotMicUpdateDuringErrorHoldLandsOnIdleAfterLock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-queued-hotmic-error-lock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.stopHotMicAction = { _ in }

        // Show an error (holds the notch for ~1.6s), queue a `.hotMic` update
        // during the hold, then lock the screen before the hold expires.
        appState.notchCoordinator.showError("Temporary error", subtype: .generic)
        appState.notchCoordinator.setState(.hotMic(level: 0.3, liveText: "stale update"))
        appState.handleScreenLocked()

        // Wait past the 1.6s error minimum display window so the deferred request fires.
        try await Task.sleep(for: .milliseconds(1_850))

        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Queued .hotMic update released after lock must land on .idle")
        }
        XCTAssertEqual(appState.notchCoordinator.state, .idle)
    }

    @MainActor
    func testHotMicManagerAdmissionHookBlocksActivationDuringModelDownloadAndLock() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-hotmic-manager-admission-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = true
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        // Unlocked, awake, enabled, and model ready -> HotMicManager may open the mic.
        XCTAssertTrue(appState.hotMicManager.shouldAllowMicrophoneActivation())

        // Switching to an undownloaded model revokes HotMicManager engine activation
        // before `setupAudioEngineOffMain` / `engine.start()` can open the microphone.
        stub.isLoaded = false
        XCTAssertFalse(appState.hotMicManager.shouldAllowMicrophoneActivation())
        stub.isLoaded = true
        XCTAssertTrue(appState.hotMicManager.shouldAllowMicrophoneActivation())

        // Screen lock and system sleep also revoke HotMicManager engine activation.
        appState.handleScreenLocked()
        XCTAssertFalse(appState.hotMicManager.shouldAllowMicrophoneActivation())
        appState.handleScreenUnlocked()
        XCTAssertTrue(appState.hotMicManager.shouldAllowMicrophoneActivation())

        appState.prepareForSystemSleep()
        XCTAssertFalse(appState.hotMicManager.shouldAllowMicrophoneActivation())
        appState.prepareForSystemWake()
        XCTAssertTrue(appState.hotMicManager.shouldAllowMicrophoneActivation())
    }

    @MainActor
    func testHotMicHardwareActivationTokenRevokesOffMainStartAndTapOnLockSleepAndPause() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-hotmic-hw-token-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (appState, _) = await makeIsolatedAppState(root: root)
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        appState.runawayGuard.stopHotMicAction = { _ in }
        appState.runawayGuard.startHotMicAction = { _ in false }

        let tokenBeforeLock = appState.hotMicManager.makeHardwareActivationToken()
        XCTAssertTrue(tokenBeforeLock.isPermitted)
        XCTAssertNoThrow(try tokenBeforeLock.ensurePermitted())

        // Screen lock revokes the token off-main immediately before `stop()` even runs.
        appState.handleScreenLocked()
        XCTAssertFalse(tokenBeforeLock.isPermitted)
        XCTAssertThrowsError(try tokenBeforeLock.ensurePermitted()) { error in
            XCTAssertTrue(error is CancellationError)
        }

        // Even after unlock, the stale pre-lock token remains permanently revoked.
        appState.handleScreenUnlocked()
        XCTAssertFalse(tokenBeforeLock.isPermitted)

        // A fresh post-unlock token is valid until pause or sleep revokes it.
        let tokenAfterUnlock = appState.hotMicManager.makeHardwareActivationToken()
        XCTAssertTrue(tokenAfterUnlock.isPermitted)
        await appState.hotMicManager.pause()
        XCTAssertFalse(tokenAfterUnlock.isPermitted)

        let tokenBeforeSleep = appState.hotMicManager.makeHardwareActivationToken()
        XCTAssertTrue(tokenBeforeSleep.isPermitted)
        appState.prepareForSystemSleep()
        XCTAssertFalse(tokenBeforeSleep.isPermitted)
        appState.prepareForSystemWake()
        XCTAssertFalse(tokenBeforeSleep.isPermitted)

        // Revocation `CancellationError` must never surface as a fatal Hot Mic failure.
        let currentGen = appState.hotMicManager.lifecycleGeneration
        XCTAssertFalse(
            appState.hotMicManager.canProceedAfterEngineStartFailure(
                CancellationError(),
                generation: currentGen
            )
        )
    }

    @MainActor
    func testHotMicRouteRestartAdmissionLossExitsActiveAndResumesWhenModelReady() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-hotmic-route-restart-loss-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = StubReadyTranscriber()
        stub.isLoaded = true
        let registry = ModelRegistry(adapters: [stub])
        registry.select(id: stub.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var restartStarts = 0
        appState.runawayGuard.startHotMicAction = { _ in
            restartStarts += 1
            return true
        }

        // Simulate selecting an undownloaded model during a route-change restart:
        // admission is lost, so Hot Mic exits active state, clears `.hotMic`,
        // preserves `hotMicEnabled = true`, and records a pending restart.
        stub.isLoaded = false
        appState.hotMicManager.finishRestartAdmissionLoss()
        XCTAssertFalse(appState.hotMicManager.isActive)
        XCTAssertTrue(appState.settingsManager.hotMicEnabled)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)
        if case .hotMic = appState.notchCoordinator.state {
            XCTFail("Admission-lost route restart must clear .hotMic notch state")
        }

        // When the new model finishes preparing, Hot Mic restores automatically.
        try await registry.prepareActive(source: .settings)
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(restartStarts, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }

    @MainActor
    func testLaunchModelSwitchCancellingInitialPrepStillRestoresEnabledHotMic() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-launch-switch-hotmic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = Resonant.DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stubA = StubReadyTranscriber()
        stubA.isLoaded = false
        let registry = ModelRegistry(adapters: [stubA])
        registry.select(id: stubA.id, persistSelection: false)

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] },
                lidStateProvider: { false },
                observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        defer { appState.runawayGuard.sleepPowerGate?.stop() }
        let previousHotMicEnabled = appState.settingsManager.hotMicEnabled
        appState.settingsManager.hotMicEnabled = true
        defer { appState.settingsManager.hotMicEnabled = previousHotMicEnabled }

        var startCalls = 0
        appState.runawayGuard.startHotMicAction = { _ in
            startCalls += 1
            return true
        }

        // Ordering A: initial launch prep exits with `prepared == false` (cancelled by
        // model switch) while the newly chosen model is still loading -> records pending
        // intent and restores once the new model finishes preparing.
        appState.noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: true)
        XCTAssertTrue(appState.runawayGuard.needsHotMicRestartAfterLock)
        XCTAssertNil(appState.runawayGuard.deferredHotMicResumeTask)
        XCTAssertEqual(startCalls, 0)

        try await registry.prepareActive(source: .settings)
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCalls, 1)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)

        // Ordering B: the newly chosen model already finished preparing before the
        // cancelled launch waiter resumed -> schedules immediate restoration.
        appState.noteHotMicStartInterruptedByAdmissionLoss(scheduleIfAdmissionReopened: true)
        await appState.runawayGuard.deferredHotMicResumeTask?.value
        XCTAssertEqual(startCalls, 2)
        XCTAssertFalse(appState.runawayGuard.needsHotMicRestartAfterLock)
    }
}
