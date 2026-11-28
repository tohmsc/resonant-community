import XCTest
@testable import Resonant

/// APPLE-IOS-4X: Text Input Source calls crash off the main queue, so key
/// names asked for elsewhere must not reach them.
@MainActor
final class KeyCodeNamesThreadingTests: XCTestCase {

    // kVK_ISO_Section: not in the fixed name tables, so naming it needs the
    // keyboard layout.
    private let layoutKeyCode: UInt16 = 10

    override func setUp() {
        super.setUp()
        KeyCodeNames.resetTranslatedNamesForTesting()
    }

    override func tearDown() {
        KeyCodeNames.resetTranslatedNamesForTesting()
        super.tearDown()
    }

    func testOffMainWithoutNameFromMainReturnsNil() {
        XCTAssertNil(KeyCodeNames.translateKeyCode(layoutKeyCode, isMainThread: false))
    }

    func testOffMainReusesNameReadOnMain() {
        let onMain = KeyCodeNames.translateKeyCode(layoutKeyCode, isMainThread: true)
        let offMain = KeyCodeNames.translateKeyCode(layoutKeyCode, isMainThread: false)
        XCTAssertEqual(offMain, onMain)
    }

    func testNameFromBackgroundThreadFallsBackToKeyCode() {
        let keyCode = layoutKeyCode
        let finished = expectation(description: "background lookup")
        var name: String?
        DispatchQueue.global(qos: .userInitiated).async {
            name = KeyCodeNames.name(for: keyCode)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(name, "Key \(keyCode)")
    }

    func testFixedNamesDoNotNeedTheLayoutOffMain() {
        let finished = expectation(description: "background lookup")
        var name: String?
        DispatchQueue.global(qos: .userInitiated).async {
            name = KeyCodeNames.name(for: 49)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(name, KeyCodeNames.name(for: 49))
        XCTAssertFalse(name?.hasPrefix("Key ") ?? true)
    }
}
