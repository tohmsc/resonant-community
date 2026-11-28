import CoreAudio
import XCTest
@testable import Resonant

final class MeetingMicrophoneAutoDetectionTests: XCTestCase {

    private let builtInDefault = AudioInputDevice(
        id: "builtin-mic",
        name: "MacBook Pro Microphone",
        isSystemDefault: true,
        isBuiltIn: true
    )
    private let airPods = AudioInputDevice(
        id: "airpods-pro",
        name: "AirPods Pro",
        isSystemDefault: false,
        isBuiltIn: false
    )
    private let usbMic = AudioInputDevice(
        id: "usb-shure",
        name: "Shure MV7",
        isSystemDefault: false,
        isBuiltIn: false
    )
    private let continuityMic = AudioInputDevice(
        id: "iphone-continuity",
        name: "iPhone Microphone",
        isSystemDefault: false,
        isBuiltIn: false,
        isContinuity: true
    )
    private let blackHole = AudioInputDevice(
        id: "BlackHole2ch_UID",
        name: "BlackHole 2ch",
        isSystemDefault: false,
        isBuiltIn: false,
        isVirtual: true
    )

    // MARK: - CoreAudio running device filtering

    func testRunningInputDeviceFilterDropsVirtualAndAggregateWhenPhysicalIsRunning() {
        let running = [
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "BlackHole2ch_UID",
                name: "BlackHole 2ch",
                transportType: kAudioDeviceTransportTypeVirtual
            ),
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "CADefaultDeviceAggregate-1234",
                name: "CADefaultDeviceAggregate",
                transportType: kAudioDeviceTransportTypeAggregate
            ),
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "usb-shure",
                name: "Shure MV7",
                transportType: kAudioDeviceTransportTypeUSB
            ),
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "airpods-pro",
                name: "AirPods Pro",
                transportType: kAudioDeviceTransportTypeBluetooth
            ),
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "airpods-pro",
                name: "AirPods Pro",
                transportType: kAudioDeviceTransportTypeBluetooth
            ),
        ]

        let filtered = CoreAudioMeetingAudioSignalSource.filterRunningInputDeviceUIDs(running)
        XCTAssertEqual(filtered, ["airpods-pro", "usb-shure"])
    }

    func testRunningInputDeviceFilterFallsBackToVirtualWhenNothingPhysicalIsRunning() {
        let running = [
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "CADefaultDeviceAggregate-1",
                name: "CADefaultDeviceAggregate",
                transportType: kAudioDeviceTransportTypeAggregate
            ),
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "BlackHole2ch_UID",
                name: "BlackHole 2ch",
                transportType: kAudioDeviceTransportTypeVirtual
            ),
        ]

        let filtered = CoreAudioMeetingAudioSignalSource.filterRunningInputDeviceUIDs(running)
        XCTAssertEqual(filtered, ["BlackHole2ch_UID", "CADefaultDeviceAggregate-1"])
    }

    func testRunningInputDeviceFilterDetectsVirtualLoopbackByNameEvenWithoutTransportType() {
        let running = [
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "custom-loop",
                name: "Loopback Audio",
                transportType: nil
            ),
            CoreAudioMeetingAudioSignalSource.RunningInputDeviceInfo(
                uid: "builtin-mic",
                name: "MacBook Pro Microphone",
                transportType: nil
            ),
        ]

        let filtered = CoreAudioMeetingAudioSignalSource.filterRunningInputDeviceUIDs(running)
        XCTAssertEqual(filtered, ["builtin-mic"])
    }

    // MARK: - Meeting microphone resolution priority

    func testExplicitUserSelectedMicrophoneWinsEvenWhenAnotherPhysicalMicIsRunning() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            selectedUID: usbMic.id,
            useSelectedMicrophone: true,
            runningDeviceUIDs: [airPods.id]
        )

        XCTAssertEqual(resolved?.id, usbMic.id)
    }

    func testDisconnectedExplicitSelectionFallsBackToActivelyRunningPhysicalMic() {
        var disconnectedUSB = usbMic
        disconnectedUSB.isAvailable = false

        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods, disconnectedUSB],
            defaultUID: builtInDefault.id,
            selectedUID: disconnectedUSB.id,
            useSelectedMicrophone: true,
            runningDeviceUIDs: [airPods.id]
        )

        XCTAssertEqual(resolved?.id, airPods.id)
    }

    func testAutoModePicksActivelyRunningPhysicalMicOverNonRunningSystemDefault() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            selectedUID: usbMic.id,
            useSelectedMicrophone: false,
            runningDeviceUIDs: [airPods.id]
        )

        XCTAssertEqual(resolved?.id, airPods.id)
    }

    func testAutoModePrefersRunningExternalHeadsetOverRunningBuiltInDefault() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods],
            defaultUID: builtInDefault.id,
            selectedUID: nil,
            useSelectedMicrophone: false,
            runningDeviceUIDs: [builtInDefault.id, airPods.id]
        )

        XCTAssertEqual(resolved?.id, airPods.id)
    }

    func testAutoModePrefersSystemDefaultWhenMultipleExternalMicsAreRunning() {
        let usbAsDefault = AudioInputDevice(
            id: usbMic.id,
            name: usbMic.name,
            isSystemDefault: true,
            isBuiltIn: false
        )
        let builtInNonDefault = AudioInputDevice(
            id: builtInDefault.id,
            name: builtInDefault.name,
            isSystemDefault: false,
            isBuiltIn: true
        )

        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInNonDefault, airPods, usbAsDefault],
            defaultUID: usbAsDefault.id,
            selectedUID: nil,
            useSelectedMicrophone: false,
            runningDeviceUIDs: [airPods.id, usbAsDefault.id]
        )

        XCTAssertEqual(resolved?.id, usbAsDefault.id)
    }

    func testAutoModeIgnoresRunningVirtualDeviceAndFallsBackToSystemDefault() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, blackHole],
            defaultUID: builtInDefault.id,
            selectedUID: nil,
            useSelectedMicrophone: false,
            runningDeviceUIDs: [blackHole.id]
        )

        XCTAssertEqual(resolved?.id, builtInDefault.id)
    }

    func testAutoModeFallsBackToSystemDefaultWhenNothingIsRunning() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            selectedUID: usbMic.id,
            useSelectedMicrophone: false,
            runningDeviceUIDs: []
        )

        XCTAssertEqual(resolved?.id, builtInDefault.id)
    }

    func testAutoModeSkipsBuiltInWhenLidClosed() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods],
            defaultUID: builtInDefault.id,
            selectedUID: nil,
            useSelectedMicrophone: false,
            runningDeviceUIDs: [builtInDefault.id],
            lidClosed: true
        )

        XCTAssertEqual(resolved?.id, airPods.id)
    }

    func testResolveMeetingMicrophoneExcludesFailedRunningMicInFavorOfHealthyFallback() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            selectedUID: nil,
            useSelectedMicrophone: false,
            runningDeviceUIDs: [usbMic.id],
            excluding: [usbMic.id]
        )

        XCTAssertEqual(resolved?.id, builtInDefault.id)
    }

    func testPriorityOrderSelectedMicrophoneHonorsSavedPriorityOrderOverRunningMic() {
        let resolved = AudioInputDeviceManager.resolveMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            selectedUID: nil,
            useSelectedMicrophone: true,
            runningDeviceUIDs: [airPods.id],
            priorityUIDs: [usbMic.id, builtInDefault.id, airPods.id],
            selection: .automatic
        )

        XCTAssertEqual(resolved?.id, usbMic.id)
    }

    // MARK: - Mid-session auto re-routing

    func testAutoSwitchNeverOverridesExplicitUserSelection() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: true,
            currentMicrophoneUID: usbMic.id,
            previousRunningDeviceUIDs: [usbMic.id],
            currentRunningDeviceUIDs: [usbMic.id, airPods.id],
            micIsSilent: true
        )

        XCTAssertNil(switched)
    }

    func testAutoSwitchRoutesToNewlyActivePhysicalInputDevice() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: false,
            currentMicrophoneUID: builtInDefault.id,
            previousRunningDeviceUIDs: [builtInDefault.id],
            currentRunningDeviceUIDs: [builtInDefault.id, airPods.id],
            micIsSilent: false
        )

        XCTAssertEqual(switched?.id, airPods.id)
    }

    func testAutoSwitchRoutesWhenDifferentExternalMicStartsDuringMeeting() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: false,
            currentMicrophoneUID: usbMic.id,
            previousRunningDeviceUIDs: [usbMic.id],
            currentRunningDeviceUIDs: [usbMic.id, airPods.id],
            micIsSilent: false
        )

        XCTAssertEqual(switched?.id, airPods.id)
    }

    func testAutoSwitchIgnoresNewlyRunningVirtualLoopbackDevice() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, blackHole],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: false,
            currentMicrophoneUID: builtInDefault.id,
            previousRunningDeviceUIDs: [builtInDefault.id],
            currentRunningDeviceUIDs: [builtInDefault.id, blackHole.id],
            micIsSilent: false
        )

        XCTAssertNil(switched)
    }

    func testAutoSwitchReRoutesSilentCurrentMicToOtherRunningPhysicalMic() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, airPods, usbMic],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: false,
            currentMicrophoneUID: usbMic.id,
            previousRunningDeviceUIDs: [usbMic.id, airPods.id],
            currentRunningDeviceUIDs: [usbMic.id, airPods.id],
            micIsSilent: true
        )

        XCTAssertEqual(switched?.id, airPods.id)
    }

    func testAutoSwitchDoesNotSwitchWhenOnlyCurrentMicIsRunningEvenIfSilent() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, airPods],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: false,
            currentMicrophoneUID: builtInDefault.id,
            previousRunningDeviceUIDs: [builtInDefault.id],
            currentRunningDeviceUIDs: [builtInDefault.id],
            micIsSilent: true
        )

        XCTAssertNil(switched)
    }

    func testAutoSwitchPrefersExternalMicOverContinuityWhenBothStart() {
        let switched = AudioInputDeviceManager.resolveAutoSwitchMeetingMicrophone(
            devices: [builtInDefault, continuityMic, airPods],
            defaultUID: builtInDefault.id,
            useSelectedMicrophone: false,
            currentMicrophoneUID: builtInDefault.id,
            previousRunningDeviceUIDs: [builtInDefault.id],
            currentRunningDeviceUIDs: [builtInDefault.id, continuityMic.id, airPods.id],
            micIsSilent: false
        )

        XCTAssertEqual(switched?.id, airPods.id)
    }

    @MainActor
    func testMeetingRecorderManagerTracksActiveMicrophoneUIDInitiallyNil() {
        let manager = MeetingRecorderManager()
        XCTAssertNil(manager.activeMicrophoneUID)
        XCTAssertNil(manager.activeMicrophoneName)
    }
}
