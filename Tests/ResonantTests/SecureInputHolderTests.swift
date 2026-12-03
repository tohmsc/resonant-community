import XCTest
@testable import Resonant

final class SecureInputHolderTests: XCTestCase {
    func testReadsHolderPIDFromConsoleSession() {
        let sessions: [[String: Any]] = [
            ["kCGSSessionUserNameKey": "someone"],
            ["kCGSSessionUserNameKey": "someone", "kCGSSessionSecureInputPID": NSNumber(value: 406)],
        ]
        XCTAssertEqual(SecureInputHolder.secureInputPID(consoleUsers: sessions), 406)
        XCTAssertNil(SecureInputHolder.secureInputPID(consoleUsers: [["kCGSSessionUserNameKey": "someone"]]))
        XCTAssertNil(SecureInputHolder.secureInputPID(consoleUsers: nil))
    }

    func testLoginWindowMessageSuggestsLockOrLogout() {
        let message = SecureInputHolder.blockedPasteMessage(holder: .init(pid: 406, name: "loginwindow"))
        XCTAssertTrue(message.contains("Lock and unlock"))
        XCTAssertFalse(message.contains("loginwindow"))
    }

    func testAppHolderIsNamed() {
        let message = SecureInputHolder.blockedPasteMessage(holder: .init(pid: 10, name: "Terminal"))
        XCTAssertTrue(message.hasPrefix("Terminal has Secure Keyboard Entry on"))
    }
}
