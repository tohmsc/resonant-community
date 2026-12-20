import AVFoundation
import os
import XCTest
@testable import Resonant

final class AudioCuePlayerTests: XCTestCase {

    // MARK: - Buffer synthesis

    func testSynthesizesFiniteVolumeScaledBuffersForAllCuesAndFadesChordTails() throws {
        let player = AudioCuePlayer(driver: MockEngineDriver(), coldStartSettleMs: 10)
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
        )

        let allKinds: [AudioCuePlayer.CueKind] = [
            .start, .stop, .lock, .success, .warning, .error,
            .commandStart, .memoStart, .memoStop,
            .agentStart, .agentSuccess, .agentFailure,
        ]

        for kind in allKinds {
            let fullBuf = try XCTUnwrap(player.makeBuffer(for: kind, format: format, volume: 0.8), "\(kind)")
            let halfBuf = try XCTUnwrap(player.makeBuffer(for: kind, format: format, volume: 0.4), "\(kind)")
            let zeroBuf = try XCTUnwrap(player.makeBuffer(for: kind, format: format, volume: 0.0), "\(kind)")

            XCTAssertGreaterThan(fullBuf.frameLength, 0, "\(kind) frameLength")
            XCTAssertEqual(fullBuf.frameLength, halfBuf.frameLength)

            let fullSamples = UnsafeBufferPointer(
                start: try XCTUnwrap(fullBuf.floatChannelData?[0]),
                count: Int(fullBuf.frameLength)
            )
            let halfSamples = UnsafeBufferPointer(
                start: try XCTUnwrap(halfBuf.floatChannelData?[0]),
                count: Int(halfBuf.frameLength)
            )
            let zeroSamples = UnsafeBufferPointer(
                start: try XCTUnwrap(zeroBuf.floatChannelData?[0]),
                count: Int(zeroBuf.frameLength)
            )

            XCTAssertTrue(fullSamples.allSatisfy(\.isFinite), "\(kind) finite")
            let fullPeak = fullSamples.reduce(Float(0)) { max($0, abs($1)) }
            let halfPeak = halfSamples.reduce(Float(0)) { max($0, abs($1)) }
            let zeroPeak = zeroSamples.reduce(Float(0)) { max($0, abs($1)) }

            XCTAssertGreaterThan(fullPeak, 0.02, "\(kind) audible")
            XCTAssertLessThanOrEqual(fullPeak, 1.0, "\(kind) bounded")
            XCTAssertEqual(halfPeak, fullPeak * 0.5, accuracy: 0.001, "\(kind) volume scaling")
            XCTAssertEqual(zeroPeak, 0, accuracy: 1e-6, "\(kind) silent at zero volume")

            if kind == .lock || kind == .success || kind == .warning {
                let tailCount = min(44, Int(fullBuf.frameLength))
                let tailPeak = fullSamples.suffix(tailCount).reduce(Float(0)) { max($0, abs($1)) }
                XCTAssertLessThan(tailPeak, 0.05, "\(kind) chord tail fades smoothly")
            }
        }
    }

    func testAllEightBundledWavCuesLoadConvertScaleAndFadeCleanlyAt44100And48000Hz() throws {
        let player = AudioCuePlayer(driver: MockEngineDriver(), coldStartSettleMs: 10)
        let bundledKinds: [(AudioCuePlayer.CueKind, String, Double)] = [
            (.start, "cue_start", 0.085),
            (.stop, "cue_stop", 0.065),
            (.success, "cue_paste", 0.065),
            (.error, "cue_error", 0.440),
            (.lock, "cue_lock", 0.140),
            (.commandStart, "cue_command_start", 0.150),
            (.memoStart, "cue_memo_start", 0.190),
            (.memoStop, "cue_memo_stop", 0.105),
        ]

        for sampleRate in [44_100.0, 48_000.0, 96_000.0] {
            let format = try XCTUnwrap(
                AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
            )

            for (kind, expectedResource, expectedDurationSec) in bundledKinds {
                XCTAssertEqual(AudioCuePlayer.bundledResourceName(for: kind), expectedResource)
                let resolvedURL = AppResources.resourceURL(
                    forResource: expectedResource,
                    withExtension: "wav",
                    subdirectory: "Sounds",
                    inBundleNamed: AppResources.appBundleName
                )
                XCTAssertNotNil(resolvedURL, "Expected bundled WAV \(expectedResource).wav to resolve via AppResources")

                // loadBundledBuffer proves we decoded the WAV asset (not procedural fallback).
                let fullBuf = try XCTUnwrap(
                    player.loadBundledBuffer(for: kind, format: format, volume: 1.0),
                    "\(kind) @ \(sampleRate) Hz must load from bundled WAV"
                )
                let halfBuf = try XCTUnwrap(
                    player.loadBundledBuffer(for: kind, format: format, volume: 0.5),
                    "\(kind) @ \(sampleRate) Hz half volume"
                )
                let zeroBuf = try XCTUnwrap(
                    player.loadBundledBuffer(for: kind, format: format, volume: 0.0),
                    "\(kind) @ \(sampleRate) Hz zero volume"
                )

                let actualDurationSec = Double(fullBuf.frameLength) / sampleRate
                XCTAssertEqual(actualDurationSec, expectedDurationSec, accuracy: 0.015, "\(kind) @ \(sampleRate) Hz duration")
                XCTAssertEqual(fullBuf.frameLength, halfBuf.frameLength)

                let fullSamples = UnsafeBufferPointer(
                    start: try XCTUnwrap(fullBuf.floatChannelData?[0]),
                    count: Int(fullBuf.frameLength)
                )
                let halfSamples = UnsafeBufferPointer(
                    start: try XCTUnwrap(halfBuf.floatChannelData?[0]),
                    count: Int(halfBuf.frameLength)
                )
                let zeroSamples = UnsafeBufferPointer(
                    start: try XCTUnwrap(zeroBuf.floatChannelData?[0]),
                    count: Int(zeroBuf.frameLength)
                )

                XCTAssertTrue(fullSamples.allSatisfy(\.isFinite), "\(kind) @ \(sampleRate) Hz finite")
                let fullPeak = fullSamples.reduce(Float(0)) { max($0, abs($1)) }
                let halfPeak = halfSamples.reduce(Float(0)) { max($0, abs($1)) }
                let zeroPeak = zeroSamples.reduce(Float(0)) { max($0, abs($1)) }

                // Curated WAVs are gain-staged around -14..-12 dBFS (~0.20..0.25 linear at vol=1.0).
                XCTAssertGreaterThan(fullPeak, 0.15, "\(kind) @ \(sampleRate) Hz audible peak")
                XCTAssertLessThanOrEqual(fullPeak, 0.35, "\(kind) @ \(sampleRate) Hz calm peak")
                XCTAssertEqual(halfPeak, fullPeak * 0.5, accuracy: 0.001, "\(kind) @ \(sampleRate) Hz volume scaling")
                XCTAssertEqual(zeroPeak, 0, accuracy: 1e-6, "\(kind) @ \(sampleRate) Hz silent at zero volume")

                // Tail fades cleanly to exact 0 at the end of the buffer.
                XCTAssertEqual(try XCTUnwrap(fullSamples.last), 0, accuracy: 1e-6, "\(kind) @ \(sampleRate) Hz last sample zero")
                let tailCount = min(Int(sampleRate * 0.002), Int(fullBuf.frameLength))
                let tailPeak = fullSamples.suffix(tailCount).reduce(Float(0)) { max($0, abs($1)) }
                XCTAssertLessThan(tailPeak, 0.01, "\(kind) @ \(sampleRate) Hz tail fades smoothly to zero")
            }
        }
    }

    func testMissingAndCorruptBundledWavsFallBackGracefullyToSynthesis() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let bundledKinds: [AudioCuePlayer.CueKind] = [
            .start, .stop, .success, .error, .lock, .commandStart, .memoStart, .memoStop,
        ]

        // Missing resource falls back cleanly to procedural synthesis.
        let missingPlayer = AudioCuePlayer(
            driver: MockEngineDriver(),
            coldStartSettleMs: 10,
            resourceURLProvider: { _ in nil }
        )
        for kind in bundledKinds {
            XCTAssertNil(missingPlayer.loadBundledBuffer(for: kind, format: format, volume: 0.8), "\(kind) missing")
            let fallback = try XCTUnwrap(missingPlayer.makeBuffer(for: kind, format: format, volume: 0.8), "\(kind) fallback")
            let samples = UnsafeBufferPointer(
                start: try XCTUnwrap(fallback.floatChannelData?[0]),
                count: Int(fallback.frameLength)
            )
            XCTAssertTrue(samples.allSatisfy(\.isFinite))
            let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
            XCTAssertGreaterThan(peak, 0.02, "\(kind) fallback audible")
            XCTAssertLessThanOrEqual(peak, 1.0, "\(kind) fallback bounded")
        }

        // Unreadable/corrupt WAV file also falls back cleanly.
        let corruptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("corrupt-cue-\(UUID().uuidString).wav")
        try Data("not-a-valid-wav".utf8).write(to: corruptURL)
        defer { try? FileManager.default.removeItem(at: corruptURL) }

        let corruptPlayer = AudioCuePlayer(
            driver: MockEngineDriver(),
            coldStartSettleMs: 10,
            resourceURLProvider: { _ in corruptURL }
        )
        XCTAssertNil(corruptPlayer.loadBundledBuffer(for: .start, format: format, volume: 0.8))
        let corruptFallback = try XCTUnwrap(corruptPlayer.makeBuffer(for: .start, format: format, volume: 0.8))
        XCTAssertGreaterThan(corruptFallback.frameLength, 0)
    }

    // MARK: - Cold start, prewarm, generation guard & recovery

    func testDisabledAndZeroVolumeDoNotTouchDriver() {
        let driver = MockEngineDriver()
        let player = AudioCuePlayer(driver: driver, coldStartSettleMs: 10)
        var dispatched: [AudioCuePlayer.CueKind] = []
        player.onCueDispatched = { kind, _ in dispatched.append(kind) }

        player.enabled = false
        player.volume = 0.7
        player.playStart()
        player.prewarm()

        player.enabled = true
        player.volume = 0
        player.playSuccess()

        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertTrue(dispatched.isEmpty)
        XCTAssertEqual(driver.ensureRunningCalls, 0)
        XCTAssertEqual(driver.playedBuffersCount, 0)
    }

    func testColdStartDoesNotDropFirstCueAndPrewarmPlaysImmediately() {
        let driver = MockEngineDriver()
        let player = AudioCuePlayer(driver: driver, coldStartSettleMs: 25)
        let firstPlayed = expectation(description: "first cue played after cold-start settle")
        driver.onPlay = { count in
            if count == 1 { firstPlayed.fulfill() }
        }

        // First cue starts the engine cold (.justStarted) and must still play.
        player.playStart()
        wait(for: [firstPlayed], timeout: 1.0)
        XCTAssertEqual(driver.playedBuffersCount, 1)

        // Second cue hits warm running engine and plays immediately.
        let secondPlayed = expectation(description: "second cue played immediately on warm engine")
        driver.onPlay = { count in
            if count == 2 { secondPlayed.fulfill() }
        }
        player.playSuccess()
        wait(for: [secondPlayed], timeout: 1.0)
        XCTAssertEqual(driver.playedBuffersCount, 2)
    }

    func testCueImmediatelyAfterPrewarmWaitsForSettleDeadline() {
        let driver = MockEngineDriver()
        let settleMs = 60
        let player = AudioCuePlayer(driver: driver, coldStartSettleMs: settleMs)
        let played = expectation(description: "cue after prewarm honors settle deadline")
        let startedAt = DispatchTime.now()
        var elapsedNs: UInt64 = 0
        driver.onPlay = { _ in
            elapsedNs = DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds
            played.fulfill()
        }

        player.prewarm()
        player.playStart()
        wait(for: [played], timeout: 1.0)
        XCTAssertEqual(driver.playedBuffersCount, 1)
        // Must have waited through the bulk of the 60ms cold-start settle window
        // rather than playing immediately when ensureRunning() returned .alreadyRunning.
        XCTAssertGreaterThanOrEqual(Double(elapsedNs) / 1_000_000.0, 35.0)
    }

    func testRapidCuesDuringColdStartSettleSupersedeEarlierCue() {
        let driver = MockEngineDriver()
        let player = AudioCuePlayer(driver: driver, coldStartSettleMs: 40)
        let played = expectation(description: "only latest cue plays")
        driver.onPlay = { _ in played.fulfill() }

        player.playStart()
        player.playStop()

        wait(for: [played], timeout: 1.0)
        // Wait past settle window to confirm the superseded cue did not also fire.
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertEqual(driver.playedBuffersCount, 1)
    }

    func testConfigurationChangeRebuildsEngineAndPreservesPendingColdStartCue() {
        let driver = MockEngineDriver()
        let player = AudioCuePlayer(driver: driver, coldStartSettleMs: 35)
        let played = expectation(description: "cue replays cleanly after config change rebuild")
        driver.onPlay = { _ in played.fulfill() }

        player.playStart()
        // Wait briefly so ensureRunning() has returned .justStarted and scheduled the settle play.
        Thread.sleep(forTimeInterval: 0.01)
        driver.simulateConfigurationChange()

        wait(for: [played], timeout: 1.0)
        XCTAssertGreaterThanOrEqual(driver.tearDownCalls, 1)
        XCTAssertEqual(driver.playedBuffersCount, 1)
    }

    func testExceptionDuringPlayTearsDownAndRecoversCleanly() {
        let driver = MockEngineDriver()
        driver.startResults = [.alreadyRunning, .justStarted]
        driver.playExceptions = [
            NSException(name: .genericException, reason: "simulated CoreAudio graph glitch", userInfo: nil),
            nil,
        ]
        let player = AudioCuePlayer(driver: driver, coldStartSettleMs: 15)
        let recovered = expectation(description: "cue recovered after exception teardown")
        driver.onPlay = { count in
            if count == 2 { recovered.fulfill() }
        }

        player.playSuccess()
        wait(for: [recovered], timeout: 1.0)
        XCTAssertEqual(driver.tearDownCalls, 1)
        XCTAssertEqual(driver.playedBuffersCount, 2)
    }

    // MARK: - AppState cue wiring

    @MainActor
    func testAppStateDispatchesStartLockStopAndSuccessCuesForDictationAndPaste() async throws {
        try await withSavedCueSettings { settings in
            settings.soundsEnabled = true
            settings.soundsVolume = 0.65
            settings.hotkeyMode = .hold
            settings.hotMicEnabled = false
            settings.duckSystemAudioWhileRecording = false
            settings.autoPasteEnabled = true
            settings.copyToClipboardEnabled = true
            settings.autoSendEnabled = false
            settings.onboardingCompleted = true

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AudioCueAppState-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let model = StubCueTranscriber(id: "stub-cue", displayName: "Stub Cue", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("resonant-cue-test-\(UUID().uuidString)"))
            var nextVerification: DeliveryVerification = .verified
            let pasteManager = PasteManager(
                pasteboard: pasteboard,
                recoveryClipboardHoldDuration: .milliseconds(10),
                pasteOperation: { text, _ in
                    let didDeliver = nextVerification == .verified || nextVerification == .unverifiable
                    return PasteManager.DeliveryOutcome(
                        delivered: didDeliver,
                        sent: false,
                        receipt: nil,
                        requestedText: text,
                        effectiveInsertedText: didDeliver ? text : nil,
                        verification: nextVerification,
                        copiedToClipboard: false
                    )
                }
            )
            let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
            await dataStore.setup()
            let appState = AppState(
                audioInputDeviceManager: AudioInputDeviceManager(
                    deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
                ),
                modelRegistry: registry,
                dataStore: dataStore,
                activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
                archiveWriter: ArchiveWriter(appSupportRoot: root),
                recoveryStore: RecoveryStore(rootURL: root),
                pasteManager: pasteManager
            )
            appState.authManager.onActiveSessionChanged = nil
            appState.memoManager.supportRootOverrideForTesting = root
            appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
            appState.pauseHotMicForDictationStartOverrideForTesting = {}
            appState.startDictationRecordingOverrideForTesting = { _ in }
            defer { appState.shutdown() }

            var dispatched: [AudioCuePlayer.CueKind] = []
            appState.audioCuePlayer.onCueDispatched = { kind, _ in
                dispatched.append(kind)
            }

            // 1. Start -> Lock -> Cancel sequence
            await appState.startDictation()
            await appState.lockCurrentRecording()
            await appState.cancelRecording(reason: "test_done", shouldTrackCancellation: false)
            XCTAssertEqual(dispatched, [.start, .lock, .stop])

            // 2. Verified paste plays .success
            dispatched.removeAll()
            nextVerification = .verified
            let verifiedResult = TranscriptionResult(
                text: "Hello world", rawTranscript: "Hello world", duration: 1.5,
                captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
                targetApp: nil, targetBundleId: nil, windowTitle: nil, browserURL: nil,
                codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
            )
            await appState.handleDictationResultForTesting(
                verifiedResult,
                startingAuthSessionID: appState.authManager.activeSessionID
            )
            XCTAssertEqual(dispatched, [.success])

            // 3. Unverifiable delivery (terminals/Electron without AX readback) with delivered=true
            // counts as successful paste feedback; .unverified suppresses cues and .failed plays .warning (never .success).
            dispatched.removeAll()
            nextVerification = .unverifiable
            await appState.handleDictationResultForTesting(
                verifiedResult,
                startingAuthSessionID: appState.authManager.activeSessionID
            )
            XCTAssertEqual(dispatched, [.success])

            dispatched.removeAll()
            nextVerification = .unverified
            await appState.handleDictationResultForTesting(
                verifiedResult,
                startingAuthSessionID: appState.authManager.activeSessionID
            )
            XCTAssertEqual(dispatched, [])

            dispatched.removeAll()
            nextVerification = .failed
            await appState.handleDictationResultForTesting(
                verifiedResult,
                startingAuthSessionID: appState.authManager.activeSessionID
            )
            XCTAssertEqual(dispatched, [.warning])

            dispatched.removeAll()
            nextVerification = .verified
            await appState.pasteLastDictationForRecovery()
            XCTAssertEqual(dispatched, [.success])

            // 4. Disabling sounds suppresses all cues
            dispatched.removeAll()
            settings.soundsEnabled = false
            await appState.startDictation()
            await appState.lockCurrentRecording()
            await appState.cancelRecording(reason: "test_muted", shouldTrackCancellation: false)
            await appState.handleDictationResultForTesting(
                verifiedResult,
                startingAuthSessionID: appState.authManager.activeSessionID
            )
            XCTAssertTrue(dispatched.isEmpty)
        }
    }

    @MainActor
    func testAppStateDispatchesCommandStartMemoStartAndMemoStopCues() async throws {
        try await withSavedCueSettings { settings in
            settings.soundsEnabled = true
            settings.soundsVolume = 0.65
            settings.hotkeyMode = .hold
            settings.hotMicEnabled = false
            settings.duckSystemAudioWhileRecording = false
            settings.onboardingCompleted = true

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AudioCueModes-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let model = StubCueTranscriber(id: "stub-cue-modes", displayName: "Stub Cue Modes", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [model],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
            await dataStore.setup()
            let appState = AppState(
                audioInputDeviceManager: AudioInputDeviceManager(
                    deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
                ),
                modelRegistry: registry,
                dataStore: dataStore,
                activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
                archiveWriter: ArchiveWriter(appSupportRoot: root),
                recoveryStore: RecoveryStore(rootURL: root)
            )
            appState.authManager.onActiveSessionChanged = nil
            appState.memoManager.supportRootOverrideForTesting = root
            appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
            appState.commandModelReadyOverrideForTesting = true
            appState.startCommandRecordingOverrideForTesting = { _ in }
            appState.pauseHotMicForDictationStartOverrideForTesting = {}
            appState.startDictationRecordingOverrideForTesting = { _ in }
            appState.pauseHotMicForMemoStartOverrideForTesting = {}
            appState.startMemoRecordingOverrideForTesting = { _ in }
            defer { appState.shutdown() }

            var dispatched: [AudioCuePlayer.CueKind] = []
            appState.audioCuePlayer.onCueDispatched = { kind, _ in
                dispatched.append(kind)
            }

            // Command mode entry dispatches .commandStart (not .start).
            await appState.startCommandMode()
            XCTAssertEqual(dispatched, [.commandStart])
            await appState.cancelRecording(reason: "test_command_done", shouldTrackCancellation: false)

            // Promoting an already-recording unlocked dictation to Memo dispatches .memoStart.
            dispatched.removeAll()
            await appState.startDictation()
            let promoted = await appState.promoteActiveDictationToMemo()
            XCTAssertTrue(promoted)
            XCTAssertEqual(dispatched, [.start, .memoStart])
            await appState.cancelRecording(reason: "test_promoted_memo_done", shouldTrackCancellation: false)

            // Memo mode entry dispatches .memoStart and memo end dispatches .memoStop (not .start / .stop).
            let memoClipURL = root.appendingPathComponent("memo-clip.wav")
            let bundledCueURL = try XCTUnwrap(
                AppResources.resourceURL(
                    forResource: "cue_memo_stop",
                    withExtension: "wav",
                    subdirectory: "Sounds",
                    inBundleNamed: AppResources.appBundleName
                )
            )
            try FileManager.default.copyItem(at: bundledCueURL, to: memoClipURL)
            appState.dictationManager.acquireRecordingOverride = { memoClipURL }

            dispatched.removeAll()
            await appState.startMemo()
            XCTAssertEqual(dispatched, [.memoStart])
            await appState.endMemo()
            XCTAssertTrue(
                dispatched.contains(.memoStop),
                "Expected endMemo() to dispatch .memoStop, got \(dispatched)"
            )
            XCTAssertFalse(
                dispatched.contains(.stop),
                "Expected endMemo() not to dispatch generic .stop, got \(dispatched)"
            )
        }
    }

    @MainActor
    func testTriggerSyncedStartAndLockCoordinationWithHotkeyManager() async throws {
        try await withSavedCueSettings { settings in
            settings.soundsEnabled = true
            settings.soundsVolume = 0.65
            settings.hotkeyMode = .hold
            settings.hotkeyHoldLockEnabled = true
            settings.hotkeyDoubleTapLockEnabled = false
            settings.hotMicEnabled = false
            settings.duckSystemAudioWhileRecording = false
            settings.aiCommandsEnabled = true
            settings.onboardingCompleted = true

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AudioCueTriggerSync-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let model = StubCueTranscriber(id: "stub-cue-trigger", displayName: "Stub Cue Trigger", downloaded: true, loaded: true)
            let appState = await makeIsolatedCueAppState(root: root, models: [model])
            appState.bindHotkeyCallbacksForTesting()
            appState.hotkeyManager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            defer {
                appState.hotkeyManager.teardown()
                appState.shutdown()
            }

            var dispatched: [AudioCuePlayer.CueKind] = []
            appState.audioCuePlayer.onCueDispatched = { kind, _ in
                dispatched.append(kind)
            }

            // 1. Hold-mode trigger down dispatches .start immediately before 250ms command grace,
            //    and never replays .start once the capture reaches recording.
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [.start])
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.start])
            appState.hotkeyManager.debugSimulateTriggerUp()
            await appState.cancelRecording(reason: "test_hold_done", shouldTrackCancellation: false)
            appState.hotkeyManager.resetAllState(cancelQueue: true)

            // 2. Space -> Fn (starting already locked) dispatches ONLY [.lock] immediately
            //    on trigger-down and never .start or a duplicate .lock.
            dispatched.removeAll()
            appState.hotkeyManager.debugSimulateSpaceKeyDown()
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [.lock])
            XCTAssertTrue(appState.notchCoordinator.recordingLocked)
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.lock])
            appState.hotkeyManager.debugSimulateSpaceKeyUp()
            appState.hotkeyManager.debugSimulateTriggerUp()
            await appState.cancelRecording(reason: "test_space_first_done", shouldTrackCancellation: false)
            appState.hotkeyManager.resetAllState(cancelQueue: true)

            // 3. Fn down -> Space down during 250ms pre-start grace dispatches .start on Fn,
            //    .lock immediately on Space, and replays neither once capture becomes active.
            dispatched.removeAll()
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [.start])
            appState.hotkeyManager.debugSimulateSpaceKeyDown()
            XCTAssertEqual(dispatched, [.start, .lock])
            XCTAssertTrue(appState.notchCoordinator.recordingLocked)
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.start, .lock])
            appState.hotkeyManager.debugSimulateSpaceKeyUp()
            appState.hotkeyManager.debugSimulateTriggerUp()
            await appState.cancelRecording(reason: "test_fn_then_space_done", shouldTrackCancellation: false)
            appState.hotkeyManager.resetAllState(cancelQueue: true)

            // 4a. Locking during activeStartPreflight dispatches .lock once and does not replay at start.
            dispatched.removeAll()
            var lockedDuringPreflight = false
            appState.beforeRejectNewCapturePreflightForTesting = {
                await appState.lockCurrentRecording()
                lockedDuringPreflight = true
            }
            let preflightLockTask = Task { await appState.startDictation() }
            await waitForCueCondition { lockedDuringPreflight }
            XCTAssertEqual(dispatched, [.lock])
            await preflightLockTask.value
            XCTAssertEqual(dispatched, [.lock])
            appState.beforeRejectNewCapturePreflightForTesting = nil
            await appState.cancelRecording(reason: "test_preflight_lock_done", shouldTrackCancellation: false)

            // 4b. Locking during isStartingRecording dispatches .lock immediately and does not replay when isRecording flips true.
            dispatched.removeAll()
            var allowStartToFinish = false
            appState.pauseHotMicForDictationStartOverrideForTesting = {
                while !allowStartToFinish {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            let startingLockTask = Task { await appState.startDictation() }
            await waitForCueCondition { appState.isStartingRecordingForTesting }
            XCTAssertEqual(dispatched, [.start])
            await appState.lockCurrentRecording()
            XCTAssertEqual(dispatched, [.start, .lock])
            allowStartToFinish = true
            await startingLockTask.value
            XCTAssertEqual(dispatched, [.start, .lock])
            appState.pauseHotMicForDictationStartOverrideForTesting = {}
            await appState.cancelRecording(reason: "test_starting_lock_done", shouldTrackCancellation: false)

            // 5. Cancelled speculative press clears start-cue tracking so a subsequent press plays .start again.
            dispatched.removeAll()
            settings.hotkeyDoubleTapLockEnabled = true
            appState.hotkeyManager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: true
            )
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [.start])
            appState.hotkeyManager.debugSimulateTriggerUp()
            appState.hotkeyManager.debugSimulateOtherKeyDown(keyCode: 0)
            try? await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(appState.notchCoordinator.state, .idle)
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [.start, .start])
            appState.hotkeyManager.debugSimulateTriggerUp()
            appState.hotkeyManager.debugSimulateOtherKeyDown(keyCode: 0)
            appState.hotkeyManager.resetAllState(cancelQueue: true)

            // 6. Toggle mode does not dispatch .start on speculative key-down, and plays .start once on start.
            dispatched.removeAll()
            settings.hotkeyMode = .toggle
            settings.hotkeyDoubleTapLockEnabled = false
            appState.hotkeyManager.debugConfigure(trigger: .rightOption, mode: .toggle)
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [])
            appState.hotkeyManager.debugSimulateTriggerUp()
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.start])
            await appState.cancelRecording(reason: "test_toggle_done", shouldTrackCancellation: false)
            appState.hotkeyManager.resetAllState(cancelQueue: true)

            // 7. Blocked start condition (no model downloaded) suppresses speculative .start cue on trigger-down.
            let unreadyModel = StubCueTranscriber(id: "stub-unready", displayName: "Stub Unready", downloaded: false, loaded: false)
            let blockedAppState = await makeIsolatedCueAppState(root: root, models: [unreadyModel])
            blockedAppState.bindHotkeyCallbacksForTesting()
            blockedAppState.hotkeyManager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            defer {
                blockedAppState.hotkeyManager.teardown()
                blockedAppState.shutdown()
            }
            var blockedDispatched: [AudioCuePlayer.CueKind] = []
            blockedAppState.audioCuePlayer.onCueDispatched = { kind, _ in
                blockedDispatched.append(kind)
            }
            settings.hotkeyMode = .hold
            blockedAppState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(blockedDispatched, [])
            blockedAppState.hotkeyManager.resetAllState(cancelQueue: true)
        }
    }

    @MainActor
    func testHotMicActiveDefersStartAndLockCuesUntilRecordingOpens() async throws {
        try await withSavedCueSettings { settings in
            settings.soundsEnabled = true
            settings.soundsVolume = 0.65
            settings.hotkeyMode = .hold
            settings.hotkeyHoldLockEnabled = true
            settings.hotkeyDoubleTapLockEnabled = false
            settings.hotMicEnabled = true
            settings.duckSystemAudioWhileRecording = false
            settings.aiCommandsEnabled = true
            settings.onboardingCompleted = true

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AudioCueHotMic-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let model = StubCueTranscriber(id: "stub-cue-hotmic", displayName: "Stub Cue HotMic", downloaded: true, loaded: true)
            let appState = await makeIsolatedCueAppState(root: root, models: [model])
            appState.bindHotkeyCallbacksForTesting()
            appState.hotkeyManager.debugConfigure(
                trigger: .fn,
                mode: .hold,
                holdToTalkLockEnabled: true,
                doubleTapLockEnabled: false
            )
            defer {
                appState.hotkeyManager.teardown()
                appState.shutdown()
            }

            var dispatched: [AudioCuePlayer.CueKind] = []
            appState.audioCuePlayer.onCueDispatched = { kind, _ in
                dispatched.append(kind)
            }

            // 1. Locked hold while Hot Mic is active: visual overlay updates immediately,
            //    but .lock cue waits until Hot Mic pauses and recording actually opens.
            var allowPauseFinish = false
            appState.pauseHotMicForDictationStartOverrideForTesting = {
                while !allowPauseFinish {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertTrue(
                {
                    if case .recording = appState.notchCoordinator.state { return true }
                    return false
                }()
            )
            XCTAssertEqual(dispatched, [])

            appState.hotkeyManager.debugSimulateSpaceKeyDown()
            XCTAssertTrue(appState.notchCoordinator.recordingLocked)
            XCTAssertEqual(dispatched, [])

            await waitForCueCondition { appState.isStartingRecordingForTesting }
            XCTAssertEqual(dispatched, [])

            allowPauseFinish = true
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.lock])

            appState.hotkeyManager.debugSimulateSpaceKeyUp()
            appState.hotkeyManager.debugSimulateTriggerUp()
            await appState.cancelRecording(reason: "test_hotmic_locked_done", shouldTrackCancellation: false)
            appState.hotkeyManager.resetAllState(cancelQueue: true)

            // 2. Unlocked hold while Hot Mic is active: .start cue is suppressed until recording opens.
            dispatched.removeAll()
            allowPauseFinish = false
            appState.hotkeyManager.debugSimulateTriggerDown()
            XCTAssertEqual(dispatched, [])
            await waitForCueCondition { appState.isStartingRecordingForTesting }
            XCTAssertEqual(dispatched, [])
            allowPauseFinish = true
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.start])
            appState.hotkeyManager.debugSimulateTriggerUp()
            await appState.cancelRecording(reason: "test_hotmic_unlocked_done", shouldTrackCancellation: false)
            appState.hotkeyManager.resetAllState(cancelQueue: true)
        }
    }

    @MainActor
    func testDeniedOrMissingMicrophoneSuppressesEarlyStartCueAndPreservesGuidancePolicy() async throws {
        try await withSavedCueSettings { settings in
            settings.soundsEnabled = true
            settings.soundsVolume = 0.65
            settings.hotkeyMode = .hold
            settings.hotMicEnabled = false
            settings.duckSystemAudioWhileRecording = false
            settings.onboardingCompleted = true

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AudioCueMicAuth-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let mockMic = AudioInputDevice(
                id: "mock-mic-1",
                name: "Mock Built-in Mic",
                isSystemDefault: true,
                isBuiltIn: true
            )
            let deviceBox = OSAllocatedUnfairLock<[AudioInputDevice]>(initialState: [mockMic])
            let deviceManager = AudioInputDeviceManager(
                deviceProvider: { deviceBox.withLock { $0 } },
                lidStateProvider: { false },
                observeHardware: false
            )
            await deviceManager.refresh()

            var authStatus: AVAuthorizationStatus = .denied
            let model = StubCueTranscriber(id: "stub-cue-auth", displayName: "Stub Cue Auth", downloaded: true, loaded: true)
            let appState = await makeIsolatedCueAppState(
                root: root,
                models: [model],
                audioInputDeviceManager: deviceManager,
                audioAuthorizationStatusProvider: { authStatus }
            )
            defer { appState.shutdown() }

            var nextStartError: Error? = AudioRecorderError.microphonePermissionDenied
            appState.startDictationRecordingOverrideForTesting = { _ in
                if let nextStartError {
                    throw nextStartError
                }
            }

            var dispatched: [AudioCuePlayer.CueKind] = []
            appState.audioCuePlayer.onCueDispatched = { kind, _ in
                dispatched.append(kind)
            }

            // 1. First denied permission: no .start cue, only .error from strip presentation.
            await appState.startDictation()
            XCTAssertEqual(dispatched, [.error])

            // 2. Second consecutive denied permission: guidance policy suppresses .error and no .start plays.
            dispatched.removeAll()
            await appState.startDictation()
            XCTAssertEqual(dispatched, [])

            // 3. .notDetermined permission: no early .start while opening, then [.start] once open confirms.
            dispatched.removeAll()
            authStatus = .notDetermined
            nextStartError = nil
            var allowStartFinish = false
            appState.pauseHotMicForDictationStartOverrideForTesting = {
                while !allowStartFinish {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            let notDeterminedTask = Task { await appState.startDictation() }
            await waitForCueCondition { appState.isStartingRecordingForTesting }
            XCTAssertEqual(dispatched, [])
            allowStartFinish = true
            await notDeterminedTask.value
            await waitForCueCondition { appState.isRecording }
            XCTAssertEqual(dispatched, [.start])
            appState.pauseHotMicForDictationStartOverrideForTesting = {}
            await appState.cancelRecording(reason: "test_not_determined_done", shouldTrackCancellation: false)

            // 4. Missing input device: no .start cue, only .error; connecting mic restores [.start].
            dispatched.removeAll()
            authStatus = .authorized
            deviceBox.withLock { $0 = [] }
            await deviceManager.refresh()
            nextStartError = AudioRecorderError.noInputDevice
            await appState.startDictation()
            XCTAssertEqual(dispatched, [.error])

            dispatched.removeAll()
            deviceBox.withLock { $0 = [mockMic] }
            await deviceManager.refresh()
            nextStartError = nil
            await appState.startDictation()
            XCTAssertEqual(dispatched, [.start])
            await appState.cancelRecording(reason: "test_mic_recovered_done", shouldTrackCancellation: false)
        }
    }

    @MainActor
    func testScreenLockSuppressedCancellationAndDeferredStopRespectAudioRestoration() async throws {
        try await withSavedCueSettings { settings in
            settings.soundsEnabled = true
            settings.soundsVolume = 0.65
            settings.hotkeyMode = .hold
            settings.hotMicEnabled = false
            settings.duckSystemAudioWhileRecording = true
            settings.aiDictationCleanupEnabled = false
            settings.autoPasteEnabled = false
            settings.copyToClipboardEnabled = false
            settings.onboardingCompleted = true

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("AudioCueDuckStop-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            struct FakeAudioState {
                var volume: Float32 = 0.8
                var blockRestore = false
                var restoreEntered = false
            }
            let audioState = OSAllocatedUnfairLock<FakeAudioState>(initialState: FakeAudioState())
            let restoreSemaphore = DispatchSemaphore(value: 0)
            defer { restoreSemaphore.signal() }

            let duckController = SystemOutputAudioController(
                defaultOutputDeviceIDProvider: { 42 },
                getVolume: { _ in audioState.withLock { $0.volume } },
                setVolume: { _, volume in
                    let shouldBlock = audioState.withLock { state in
                        let block = state.blockRestore && volume > 0.2
                        if block {
                            state.restoreEntered = true
                        }
                        return block
                    }
                    if shouldBlock {
                        _ = restoreSemaphore.wait(timeout: .now() + .seconds(2))
                    }
                    audioState.withLock { $0.volume = volume }
                    return true
                }
            )

            let model = StubCueTranscriber(
                id: "stub-cue-duck",
                displayName: "Stub Cue Duck",
                downloaded: true,
                loaded: true,
                transcript: "Hello world"
            )
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("resonant-duck-stop-\(UUID().uuidString)"))
            let pasteManager = PasteManager(pasteboard: pasteboard)
            let appState = await makeIsolatedCueAppState(
                root: root,
                models: [model],
                pasteManager: pasteManager,
                systemOutputAudioController: duckController
            )
            defer { appState.shutdown() }

            var dispatched: [AudioCuePlayer.CueKind] = []
            appState.audioCuePlayer.onCueDispatched = { kind, _ in
                dispatched.append(kind)
            }

            // 1. Screen-lock suppression captured at cancellation stays silent even if suppression releases before restore completes.
            await appState.startDictation()
            await waitForCueCondition { audioState.withLock { $0.volume <= 0.16 } }
            audioState.withLock {
                $0.blockRestore = true
                $0.restoreEntered = false
            }
            appState.runawayGuard.suppressStopCueCount += 1
            await appState.cancelRecording(reason: "screen_locked", shouldTrackCancellation: false)
            await waitForCueCondition { audioState.withLock { $0.restoreEntered } }
            appState.runawayGuard.suppressStopCueCount = max(0, appState.runawayGuard.suppressStopCueCount - 1)
            XCTAssertEqual(dispatched, [.start])

            audioState.withLock { $0.blockRestore = false }
            restoreSemaphore.signal()
            await waitForCueCondition { audioState.withLock { $0.volume >= 0.79 } }
            try? await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(dispatched, [.start])
            XCTAssertEqual(Double(audioState.withLock { $0.volume }), 0.8, accuracy: 0.001)

            // 2. Retroactive deferStopCue waits until BOTH transcription succeeds AND volume restores.
            let clipURL = root.appendingPathComponent("deferred-stop-clip.wav")
            try writeSpeechLikeTestWav(to: clipURL)
            appState.dictationManager.acquireRecordingOverride = { clipURL }

            dispatched.removeAll()
            audioState.withLock {
                $0.blockRestore = false
                $0.restoreEntered = false
            }
            await appState.startDictation()
            await waitForCueCondition { audioState.withLock { $0.volume <= 0.16 } }
            XCTAssertEqual(dispatched, [.start])

            audioState.withLock {
                $0.blockRestore = true
                $0.restoreEntered = false
            }
            await appState.endDictation(effectiveEndUptime: ProcessInfo.processInfo.systemUptime - 0.05)
            await waitForCueCondition { audioState.withLock { $0.restoreEntered } }
            XCTAssertEqual(dispatched, [.start])
            XCTAssertLessThan(audioState.withLock { $0.volume }, 0.2)

            audioState.withLock { $0.blockRestore = false }
            restoreSemaphore.signal()
            await waitForCueCondition {
                audioState.withLock { $0.volume >= 0.79 } && dispatched.contains(.stop)
            }
            XCTAssertEqual(dispatched, [.start, .stop])
        }
    }

    // MARK: - Helpers

    @MainActor
    private func makeIsolatedCueAppState(
        root: URL,
        models: [StubCueTranscriber],
        audioInputDeviceManager: AudioInputDeviceManager? = nil,
        pasteManager: PasteManager? = nil,
        systemOutputAudioController: SystemOutputAudioController? = nil,
        audioAuthorizationStatusProvider: (() -> AVAuthorizationStatus)? = nil
    ) async -> AppState {
        let registry = ModelRegistry(
            adapters: models,
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Cue-\(UUID().uuidString).store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: audioInputDeviceManager ?? AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root),
            pasteManager: pasteManager,
            systemOutputAudioController: systemOutputAudioController,
            audioAuthorizationStatusProvider: audioAuthorizationStatusProvider
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        appState.pauseHotMicForDictationStartOverrideForTesting = {}
        appState.startDictationRecordingOverrideForTesting = { _ in }
        appState.pauseHotMicForMemoStartOverrideForTesting = {}
        appState.startMemoRecordingOverrideForTesting = { _ in }
        return appState
    }

    @MainActor
    private func waitForCueCondition(
        timeout: Duration = .seconds(2),
        _ predicate: () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate(), "Timed out waiting for cue test condition")
    }

    @MainActor
    private func withSavedCueSettings(_ body: (SettingsManager) async throws -> Void) async throws {
        let settings = SettingsManager.shared
        let soundsEnabled = settings.soundsEnabled
        let soundsVolume = settings.soundsVolume
        let hotkeyMode = settings.hotkeyMode
        let hotkeyHoldLockEnabled = settings.hotkeyHoldLockEnabled
        let hotkeyDoubleTapLockEnabled = settings.hotkeyDoubleTapLockEnabled
        let hotMicEnabled = settings.hotMicEnabled
        let duckSystemAudioWhileRecording = settings.duckSystemAudioWhileRecording
        let aiDictationCleanupEnabled = settings.aiDictationCleanupEnabled
        let aiCommandsEnabled = settings.aiCommandsEnabled
        let autoPasteEnabled = settings.autoPasteEnabled
        let copyToClipboardEnabled = settings.copyToClipboardEnabled
        let autoSendEnabled = settings.autoSendEnabled
        let onboardingCompleted = settings.onboardingCompleted
        defer {
            settings.soundsEnabled = soundsEnabled
            settings.soundsVolume = soundsVolume
            settings.hotkeyMode = hotkeyMode
            settings.hotkeyHoldLockEnabled = hotkeyHoldLockEnabled
            settings.hotkeyDoubleTapLockEnabled = hotkeyDoubleTapLockEnabled
            settings.hotMicEnabled = hotMicEnabled
            settings.duckSystemAudioWhileRecording = duckSystemAudioWhileRecording
            settings.aiDictationCleanupEnabled = aiDictationCleanupEnabled
            settings.aiCommandsEnabled = aiCommandsEnabled
            settings.autoPasteEnabled = autoPasteEnabled
            settings.copyToClipboardEnabled = copyToClipboardEnabled
            settings.autoSendEnabled = autoSendEnabled
            settings.onboardingCompleted = onboardingCompleted
        }
        try await body(settings)
    }

    private func writeSpeechLikeTestWav(to url: URL) throws {
        let sampleRate = 16_000.0
        let totalFrames = AVAudioFrameCount(0.8 * sampleRate)
        let format = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames))
        buffer.frameLength = totalFrames
        let channelData = try XCTUnwrap(buffer.floatChannelData?[0])
        let activeStart = Int(0.2 * sampleRate)
        let activeEnd = Int(0.65 * sampleRate)
        for i in 0..<Int(totalFrames) {
            if i >= activeStart && i < activeEnd {
                let t = Double(i) / sampleRate
                channelData[i] = Float(0.35 * sin(2 * .pi * 220 * t))
            } else {
                channelData[i] = 0
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

private final class MockEngineDriver: AudioCuePlayer.EngineDriver {
    private let lock = NSLock()
    private var running = false
    private var format: AVAudioFormat?
    private var activeID: UUID?

    var startResults: [AudioCuePlayer.EngineStartResult] = []
    var playExceptions: [NSException?] = []
    var ensureRunningCalls = 0
    var tearDownCalls = 0
    var playedBuffersCount = 0
    var onPlay: ((Int) -> Void)?

    var onConfigurationChange: ((UUID?) -> Void)?

    var cueFormat: AVAudioFormat? {
        lock.withLock { format }
    }

    var isRunning: Bool {
        lock.withLock { running }
    }

    func ensureRunning() -> AudioCuePlayer.EngineStartResult {
        lock.withLock {
            ensureRunningCalls += 1
            if format == nil {
                format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
            }
            if activeID == nil {
                activeID = UUID()
            }
            let result: AudioCuePlayer.EngineStartResult
            if !startResults.isEmpty {
                result = startResults.removeFirst()
            } else {
                result = running ? .alreadyRunning : .justStarted
            }
            running = (result != .failed)
            return result
        }
    }

    func play(buffer: AVAudioPCMBuffer) -> NSException? {
        let (exception, count, callback) = lock.withLock { () -> (NSException?, Int, ((Int) -> Void)?) in
            playedBuffersCount += 1
            let exc = playExceptions.isEmpty ? nil : playExceptions.removeFirst()
            return (exc, playedBuffersCount, onPlay)
        }
        callback?(count)
        return exception
    }

    @discardableResult
    func tearDown(matchingID: UUID?) -> Bool {
        lock.withLock {
            if let matchingID, activeID != matchingID {
                return false
            }
            tearDownCalls += 1
            running = false
            format = nil
            activeID = nil
            return true
        }
    }

    func simulateConfigurationChange() {
        let id = lock.withLock { activeID }
        onConfigurationChange?(id)
    }
}

private final class StubCueTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Stub cue transcriber"
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 1
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true

    private let lock = NSLock()
    private var downloaded: Bool
    private var loaded: Bool
    private let transcript: String

    var isDownloaded: Bool { lock.withLock { downloaded } }
    var isLoaded: Bool { lock.withLock { loaded } }

    init(id: String, displayName: String, downloaded: Bool, loaded: Bool, transcript: String = "") {
        self.id = id
        self.displayName = displayName
        self.downloaded = downloaded
        self.loaded = loaded
        self.transcript = transcript
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        lock.withLock { downloaded = true }
    }

    func load() async throws {
        lock.withLock { loaded = true }
    }

    func transcribe(audioURL: URL, language: String?) async throws -> String { transcript }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { transcript }
    func unload() { lock.withLock { loaded = false } }
    func purgeDownloadedModel() { lock.withLock { downloaded = false; loaded = false } }
}
