import Defaults
import XCTest
import os
@testable import Resonant

@MainActor
final class MicrophoneRoutingIntegrationTests: XCTestCase {
    func testRefreshKeepsDurablePreferenceAcrossDisconnectReconnectAndLidChanges() async {
        await withSavedSettings { settings in
            let mac = AudioInputDevice(id: "test-mac", name: "Mac", isSystemDefault: true, isBuiltIn: true)
            let desk = AudioInputDevice(id: "test-desk", name: "Desk", isSystemDefault: false, isBuiltIn: false)
            let hardware = OSAllocatedUnfairLock(initialState: (devices: [mac, desk], closed: false))
            let manager = AudioInputDeviceManager(
                deviceProvider: { hardware.withLock { $0.devices } },
                lidStateProvider: { hardware.withLock { $0.closed } }, observeHardware: false
            )
            let state = AppState(audioInputDeviceManager: manager)
            defer { state.shutdown() }
            settings.microphoneSelection = .device(desk.id)
            settings.microphonePriorityUIDs = [mac.id, desk.id]
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.activeInputDeviceName, "Desk")

            hardware.withLock { $0.devices = [mac] }
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.activeInputDeviceName, "Mac")
            XCTAssertTrue(state.inputRoutingUsesFallback)
            XCTAssertEqual(settings.inputDeviceUID, desk.id)
            XCTAssertEqual(Defaults[.inputDeviceUID], desk.id)

            hardware.withLock { $0.devices = [desk, mac] }
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.activeInputDeviceName, "Desk")
            XCTAssertFalse(state.inputRoutingUsesFallback)
            XCTAssertNil(state.inputRoutingMessage)

            settings.microphoneSelection = .automatic
            hardware.withLock { $0.closed = true }
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.activeInputDeviceName, "Desk")
            XCTAssertEqual(settings.microphoneSelection, .automatic)
            XCTAssertEqual(Defaults[.microphonePriorityUIDs], [mac.id, desk.id])
            hardware.withLock { $0.closed = false }
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.activeInputDeviceName, "Mac")
        }
    }

    func testPreferenceEditDuringRecordingDoesNotRelabelTheActiveCapture() async {
        await withSavedSettings { settings in
            let desk = AudioInputDevice(id: "test-desk", name: "Desk", isSystemDefault: true, isBuiltIn: false)
            let webcam = AudioInputDevice(id: "test-webcam", name: "Webcam", isSystemDefault: false, isBuiltIn: false)
            let manager = AudioInputDeviceManager(deviceProvider: { [desk, webcam] }, lidStateProvider: { false }, observeHardware: false)
            let state = AppState(audioInputDeviceManager: manager)
            defer { state.shutdown() }
            settings.microphoneSelection = .device(desk.id)
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            state.isRecording = true
            settings.microphoneSelection = .device(webcam.id)
            state.didChangeInputSelection()
            XCTAssertEqual(state.activeInputDeviceName, "Desk")
            XCTAssertEqual(state.resolvedInputDevice?.id, webcam.id)
            await manager.refresh()
            state.isRecording = false
        }
    }

    func testMissingExplicitDeviceNeverSilentlyResolvesToDefaultHardware() {
        XCTAssertNil(AudioInputDeviceManager.resolveCaptureDevice(uid: "resonant-test-nonexistent-microphone"))
    }

    func testDisconnectedSelectedMicrophoneDoesNotBlameUnavailableMicInDictationFailures() async {
        await withSavedSettings { settings in
            let mac = AudioInputDevice(id: "BuiltInMicrophoneDevice", name: "MacBook Air Microphone", isSystemDefault: true, isBuiltIn: true)
            let yeti = AudioInputDevice(id: "yeti-uid", name: "Yeti Stereo Microphone", isSystemDefault: false, isBuiltIn: false)
            let hardware = OSAllocatedUnfairLock(initialState: (devices: [yeti, mac], closed: false))
            let manager = AudioInputDeviceManager(
                deviceProvider: { hardware.withLock { $0.devices } },
                lidStateProvider: { hardware.withLock { $0.closed } },
                observeHardware: false
            )
            let state = AppState(audioInputDeviceManager: manager)
            defer { state.shutdown() }
            settings.microphoneSelection = .device(yeti.id)
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.activeInputDeviceName, "Yeti Stereo Microphone")

            // Unplug Yeti: routing defaults to MacBook Air Microphone.
            hardware.withLock { $0.devices = [mac] }
            await manager.refresh()
            state.refreshAudioInputStatus(rescanHardware: false)
            XCTAssertEqual(state.resolvedInputDevice?.id, mac.id)
            XCTAssertEqual(state.activeInputDeviceName, "MacBook Air Microphone")
            XCTAssertTrue(state.inputRoutingUsesFallback)
            XCTAssertEqual(state.fallbackUnavailableDeviceName, "Yeti Stereo Microphone")

            let emptyFailure = state.softAudioFailurePresentation(for: DictationError.emptyTranscription)
            XCTAssertEqual(emptyFailure.subtype, .transcription)
            XCTAssertEqual(emptyFailure.message, "No speech recognized from MacBook Air Microphone.")
            XCTAssertFalse(emptyFailure.message.contains("Yeti"))
            let emptyIssue = notchIssuePresentation(message: emptyFailure.message, subtype: emptyFailure.subtype)
            XCTAssertEqual(emptyIssue.title, "No speech detected")
            XCTAssertEqual(emptyIssue.detail, "Check MacBook Air Microphone, then try again.")

            let missedSpeech = state.softAudioFailurePresentation(for: DictationError.speechDetectedButNoText)
            XCTAssertEqual(missedSpeech.subtype, .transcription)
            XCTAssertEqual(missedSpeech.message, "Speech was detected from MacBook Air Microphone, but no text was produced.")
            XCTAssertFalse(missedSpeech.message.contains("Yeti"))
            let missedIssue = notchIssuePresentation(message: missedSpeech.message, subtype: missedSpeech.subtype)
            XCTAssertEqual(missedIssue.title, "Transcription missed speech")
        }
    }

    func testStartFallbackAllowsDeviceOpenErrorsButNotCancellationOrPermissionDenied() {
        XCTAssertTrue(AppState.shouldFallbackToAnotherMicrophone(after: AudioRecorderError.startFailed))
        XCTAssertTrue(AppState.shouldFallbackToAnotherMicrophone(after: AudioRecorderError.noInputDevice))
        XCTAssertTrue(AppState.shouldFallbackToAnotherMicrophone(
            after: NSError(domain: "AVFoundationErrorDomain", code: -11814)
        ))
        XCTAssertTrue(AppState.shouldFallbackToAnotherMicrophone(
            after: NSError(domain: NSOSStatusErrorDomain, code: -10851)
        ))
        XCTAssertFalse(AppState.shouldFallbackToAnotherMicrophone(after: CancellationError()))
        XCTAssertFalse(AppState.shouldFallbackToAnotherMicrophone(after: AudioRecorderError.microphonePermissionDenied))
        XCTAssertFalse(AppState.shouldFallbackToAnotherMicrophone(after: AudioRecorderError.finishFailed("interrupted")))
        XCTAssertFalse(AppState.shouldFallbackToAnotherMicrophone(
            after: NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        ))
    }

    private func withSavedSettings(_ body: (SettingsManager) async -> Void) async {
        let settings = SettingsManager.shared
        let selection = settings.microphoneSelection
        let followSystem = settings.followSystemMicrophone
        let priorities = settings.microphonePriorityUIDs
        let names = settings.microphoneDeviceNames
        let lowLatency = settings.lowLatencyMode
        defer {
            settings.microphoneSelection = selection
            settings.followSystemMicrophone = followSystem
            settings.microphonePriorityUIDs = priorities
            settings.microphoneDeviceNames = names
            settings.lowLatencyMode = lowLatency
        }
        settings.lowLatencyMode = false
        settings.microphonePriorityUIDs = []
        settings.microphoneDeviceNames = [:]
        await body(settings)
    }
}
