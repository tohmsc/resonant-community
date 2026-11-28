import XCTest
@testable import Resonant

final class SystemLoadLevelTests: XCTestCase {

    func testNominalThermalStateWithoutLowPowerModeIsNominal() {
        XCTAssertEqual(
            SystemLoadLevel.resolve(thermalState: .nominal, isLowPowerModeEnabled: false),
            .nominal
        )
    }

    func testLowPowerModeAloneIsConstrained() {
        XCTAssertEqual(
            SystemLoadLevel.resolve(thermalState: .nominal, isLowPowerModeEnabled: true),
            .constrained
        )
    }

    func testFairThermalStateIsConstrained() {
        XCTAssertEqual(
            SystemLoadLevel.resolve(thermalState: .fair, isLowPowerModeEnabled: false),
            .constrained
        )
    }

    func testSeriousAndCriticalThermalStatesAreCritical() {
        XCTAssertEqual(
            SystemLoadLevel.resolve(thermalState: .serious, isLowPowerModeEnabled: false),
            .critical
        )
        XCTAssertEqual(
            SystemLoadLevel.resolve(thermalState: .critical, isLowPowerModeEnabled: true),
            .critical
        )
    }

    func testAnimationIntervalStretchesWithLoad() {
        let nominal = 1.0 / 15.0
        XCTAssertEqual(SystemLoadLevel.nominal.animationInterval(nominal), nominal)
        XCTAssertEqual(SystemLoadLevel.constrained.animationInterval(nominal), nominal * 2)
        XCTAssertEqual(SystemLoadLevel.critical.animationInterval(nominal), nominal * 4)
    }

    func testOnlyCriticalLoadShedsOptionalWork() {
        XCTAssertTrue(SystemLoadLevel.nominal.allowsLiveTranscriptPreview)
        XCTAssertTrue(SystemLoadLevel.constrained.allowsLiveTranscriptPreview)
        XCTAssertFalse(SystemLoadLevel.critical.allowsLiveTranscriptPreview)

        XCTAssertTrue(SystemLoadLevel.constrained.allowsAmbientPolling)
        XCTAssertFalse(SystemLoadLevel.critical.allowsAmbientPolling)
    }
}
