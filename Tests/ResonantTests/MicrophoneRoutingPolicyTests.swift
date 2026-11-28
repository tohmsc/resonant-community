import XCTest
@testable import Resonant

final class MicrophoneRoutingPolicyTests: XCTestCase {
    private let builtIn = AudioInputDevice(id: "mac", name: "MacBook Microphone", isSystemDefault: true, isBuiltIn: true)
    private let desk = AudioInputDevice(id: "desk", name: "Z Desk Mic", isSystemDefault: false, isBuiltIn: false)
    private let webcam = AudioInputDevice(id: "cam", name: "A Webcam", isSystemDefault: false, isBuiltIn: false)
    private let virtual = AudioInputDevice(id: "loop", name: "Loopback", isSystemDefault: false, isBuiltIn: false, isVirtual: true)

    private func route(_ devices: [AudioInputDevice], selection: MicrophoneSelection = .automatic,
                       priority: [String] = ["desk", "mac", "cam"], closed: Bool = false,
                       excluding: Set<String> = []) -> [String] {
        MicrophoneRoutingPolicy.candidates(devices: devices, selection: selection,
            priorityUIDs: priority, lidClosed: closed, excluding: excluding).map(\.id)
    }

    func testDisconnectAndReconnectPreservePreferredSelection() {
        let selection = MicrophoneSelection.device("desk")
        XCTAssertEqual(route([desk, builtIn, webcam], selection: selection).first, "desk")
        XCTAssertEqual(route([builtIn, webcam], selection: selection).first, "mac")
        XCTAssertEqual(route([webcam, builtIn, desk], selection: selection).first, "desk")
        XCTAssertEqual(selection, .device("desk"))
    }

    func testClosedLidChoosesRankedExternalInsteadOfAlphabeticalWebcam() {
        XCTAssertEqual(route([webcam, builtIn, desk], priority: ["mac", "desk", "cam"], closed: true).first, "desk")
    }

    func testOpeningLidRestoresPriorityRatherThanAlwaysChoosingInternalMic() {
        XCTAssertEqual(route([desk, builtIn], priority: ["mac", "desk"], closed: false).first, "mac")
        XCTAssertEqual(route([desk, builtIn], priority: ["desk", "mac"], closed: false).first, "desk")
    }

    func testExplicitInternalMicFallsBackWhileClosedAndReturnsWhenOpen() {
        XCTAssertEqual(route([builtIn, desk], selection: .device("mac"), closed: true), ["desk"])
        XCTAssertEqual(route([builtIn, desk], selection: .device("mac")).first, "mac")
    }

    func testNoExternalMicInClamshellReturnsNoRouteEvenWithVirtualDevice() {
        XCTAssertTrue(route([builtIn, virtual], closed: true).isEmpty)
    }

    func testNewDefaultWebcamCannotJumpAheadOfSavedOrder() {
        var newDefault = webcam
        newDefault = AudioInputDevice(id: newDefault.id, name: newDefault.name, isSystemDefault: true, isBuiltIn: false)
        let order = MicrophoneRoutingPolicy.remembering(devices: [newDefault, desk], priorityUIDs: ["desk", "mac"])
        XCTAssertEqual(order, ["desk", "mac", "cam"])
        XCTAssertEqual(route([newDefault, desk], priority: order).first, "desk")
    }

    func testFollowMacOSIsDistinctFromAutomaticPriority() {
        XCTAssertEqual(route([builtIn, desk]).first, "desk")
        XCTAssertEqual(route([builtIn, desk], selection: .systemDefault).first, "mac")
        XCTAssertEqual(route([builtIn, desk], selection: .systemDefault, closed: true).first, "desk")
    }

    func testVirtualMicRequiresExplicitSelectionEvenIfDefaultOrRanked() {
        let loop = AudioInputDevice(id: "loop", name: "Loop", isSystemDefault: true, isBuiltIn: false, isVirtual: true)
        XCTAssertEqual(route([loop, desk], priority: ["loop", "desk"]), ["desk"])
        XCTAssertEqual(route([loop, desk], selection: .systemDefault), ["desk"])
        XCTAssertEqual(route([loop, desk], selection: .device("loop")), ["loop", "desk"])
        XCTAssertEqual(route([desk], selection: .device("loop")), ["desk"])
    }

    func testContinuityIPhoneRequiresExplicitSelectionEvenWhenMacOSDefault() {
        let iPhone = AudioInputDevice(id: "phone", name: "TMS Microphone", isSystemDefault: true, isBuiltIn: false, isContinuity: true)
        let mac = AudioInputDevice(id: "mac", name: builtIn.name, isSystemDefault: false, isBuiltIn: true)
        XCTAssertEqual(route([iPhone, mac], priority: ["phone", "mac"]), ["mac"])
        XCTAssertEqual(route([iPhone, mac], selection: .systemDefault), ["mac"])
        XCTAssertTrue(route([iPhone, mac], closed: true).isEmpty)
        XCTAssertEqual(route([iPhone, mac], selection: .device("phone")), ["phone", "mac"])
    }

    func testRememberingPrunesPreviouslyRankedContinuityDevice() {
        let iPhone = AudioInputDevice(id: "phone", name: "TMS Microphone", isSystemDefault: true, isBuiltIn: false, isContinuity: true)
        XCTAssertEqual(MicrophoneRoutingPolicy.remembering(devices: [iPhone, builtIn], priorityUIDs: []), ["mac"])
        XCTAssertEqual(MicrophoneRoutingPolicy.remembering(devices: [iPhone, desk], priorityUIDs: ["phone", "mac"]), ["mac", "desk"])
    }

    func testUnavailableDeviceAndFailedStartupAreExcludedFromFallback() {
        var unavailable = desk
        unavailable.isAvailable = false
        XCTAssertEqual(route([unavailable, builtIn]).first, "mac")
        XCTAssertEqual(route([desk, builtIn, webcam], excluding: ["desk", "mac"]), ["cam"])
    }

    func testDiscoveryPreservesDisconnectedEntriesAndDeduplicatesUIDs() {
        XCTAssertEqual(MicrophoneRoutingPolicy.remembering(devices: [desk, virtual],
            priorityUIDs: ["mac", "desk", "desk"]), ["mac", "desk"])
    }

    func testIdenticallyNamedMicrophonesRemainDistinct() {
        let second = AudioInputDevice(id: "other-desk", name: desk.name, isSystemDefault: false, isBuiltIn: false)
        XCTAssertEqual(route([desk, second], priority: [second.id, desk.id]), [second.id, desk.id])
    }

    func testLegacyLidFallbackMigratesBackToUserPreference() {
        XCTAssertEqual(MicrophoneRoutingPolicy.restoredSelection(selectedUID: "cam", clamshellUID: "cam", previousUID: "mac"), "mac")
        XCTAssertNil(MicrophoneRoutingPolicy.restoredSelection(selectedUID: "cam", clamshellUID: "cam", previousUID: nil))
        XCTAssertEqual(MicrophoneRoutingPolicy.restoredSelection(selectedUID: "desk", clamshellUID: "cam", previousUID: "mac"), "desk")
    }
}
