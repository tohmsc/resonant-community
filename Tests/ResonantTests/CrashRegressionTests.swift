import ApplicationServices
import CoreML
import XCTest
@testable import Resonant

/// Pins the fixes for crash groups reported in Sentry (`apple-ios`). Each test
/// feeds the input that used to trap.
final class CrashRegressionTests: XCTestCase {
    // MARK: - APPLE-IOS-HA / TH: non-finite AX geometry

    func testFrameBucketMatchesPreviousFormulaForOrdinaryGeometry() {
        let position = CGPoint(x: 812, y: 455)
        let size = CGSize(width: 640, height: 38)
        let previous = [
            Int((position.x / 80).rounded()),
            Int((position.y / 80).rounded()),
            Int((size.width / 80).rounded()),
            Int((size.height / 40).rounded()),
        ].map(String.init).joined(separator: ":")

        XCTAssertEqual(AXGeometry.frameBucket(position: position, size: size), previous)
        // Off-screen-left element on a secondary display; -0.5 rounds away from zero.
        XCTAssertEqual(
            AXGeometry.frameBucket(position: CGPoint(x: -1_710, y: -40), size: CGSize(width: 0, height: 0)),
            "-21:-1:0:0"
        )
    }

    func testFrameBucketRejectsValuesThatUsedToTrap() {
        let size = CGSize(width: 640, height: 38)
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: CGFloat.nan, y: 10), size: size))
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: 10, y: CGFloat.infinity), size: size))
        XCTAssertNil(AXGeometry.frameBucket(position: .zero, size: CGSize(width: -CGFloat.infinity, height: 1)))
        XCTAssertNil(AXGeometry.frameBucket(position: .zero, size: CGSize(width: 1, height: CGFloat.nan)))
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: 1e30, y: 0), size: size))
    }

    func testRoundedIntIsNilWhereIntWouldTrap() {
        XCTAssertEqual(AXGeometry.roundedInt(12.5), 13)
        XCTAssertEqual(AXGeometry.roundedInt(-0.4), 0)
        XCTAssertNil(AXGeometry.roundedInt(.nan))
        XCTAssertNil(AXGeometry.roundedInt(.infinity))
        XCTAssertNil(AXGeometry.roundedInt(CGFloat(Double(Int.max) * 2)))
    }

    func testAXValueDecodingDropsNonFiniteGeometry() {
        var nanPoint = CGPoint(x: CGFloat.nan, y: 4)
        var point = CGPoint(x: 3, y: 4)
        var infiniteSize = CGSize(width: 5, height: CGFloat.infinity)
        var size = CGSize(width: 5, height: 6)

        XCTAssertNil(AXGeometry.point(from: AXValueCreate(.cgPoint, &nanPoint)))
        XCTAssertEqual(AXGeometry.point(from: AXValueCreate(.cgPoint, &point)), point)
        XCTAssertNil(AXGeometry.size(from: AXValueCreate(.cgSize, &infiniteSize)))
        XCTAssertEqual(AXGeometry.size(from: AXValueCreate(.cgSize, &size)), size)

        // A value of the wrong AX type, or no AXValue at all, is not geometry.
        XCTAssertNil(AXGeometry.point(from: AXValueCreate(.cgSize, &size)))
        XCTAssertNil(AXGeometry.size(from: "not geometry" as NSString))
        XCTAssertNil(AXGeometry.point(from: nil))
    }

    // MARK: - APPLE-IOS-YN / Y9: AX walks into our own process

    func testTreeWalkNeverVisitsOwnProcess() {
        let ownApplication = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var visited = 0

        ContextExtractor.walkTree(element: ownApplication, depth: 0, maxDepth: 4) { _ in
            visited += 1
            return true
        }

        XCTAssertEqual(visited, 0)
        XCTAssertTrue(ContextExtractor.isOwnProcess(ProcessInfo.processInfo.processIdentifier))
        XCTAssertFalse(ContextExtractor.isOwnProcess(1))
    }

    // MARK: - APPLE-IOS-YH: system-defined event payloads

    func testSystemDefinedKeyDataKeepsLowBitsOfWideData1() {
        // Fn/Globe key-down packed in the low 32 bits, with high bits set:
        // `Int32(data1)` trapped on this.
        let data1 = Int(bitPattern: 0x0000_0001_00B3_0A00)
        let rawData = HotkeyManager.systemDefinedKeyData(data1)

        XCTAssertEqual(rawData, 0x00B3_0A00)
        XCTAssertEqual(UInt16((rawData & 0xFFFF_0000) >> 16), 0xB3)
        XCTAssertEqual(UInt8((rawData & 0x0000_FF00) >> 8), 0x0A)
    }

    func testSystemDefinedKeyDataMatchesPreviousDecodingInInt32Range() {
        for data1 in [0, 0x00B3_0A00, 0x003F_0B00, -1, Int(Int32.min), Int(Int32.max)] {
            XCTAssertEqual(
                HotkeyManager.systemDefinedKeyData(data1),
                UInt32(bitPattern: Int32(data1)),
                "data1 \(data1)"
            )
        }
    }

    func testEventKeyCodeOutsideUInt16MatchesNoKey() {
        XCTAssertEqual(HotkeyManager.eventKeyCode(49), 49)
        XCTAssertEqual(HotkeyManager.eventKeyCode(63), 63)
        XCTAssertEqual(HotkeyManager.eventKeyCode(-1), .max)
        XCTAssertEqual(HotkeyManager.eventKeyCode(70_000), .max)
    }

    // MARK: - APPLE-IOS-J6: Qwen3 on macOS 27

    @available(macOS 15, *)
    func testQwen3StaysOffTheGPUOnMacOS27() {
        func units(_ major: Int) -> MLComputeUnits {
            Qwen3AsrModels.defaultComputeUnits(
                operatingSystemVersion: OperatingSystemVersion(majorVersion: major, minorVersion: 0, patchVersion: 1)
            )
        }

        XCTAssertEqual(units(15), .all)
        XCTAssertEqual(units(26), .all)
        XCTAssertEqual(units(27), .cpuAndNeuralEngine)
        XCTAssertEqual(units(28), .cpuAndNeuralEngine)
    }
}
