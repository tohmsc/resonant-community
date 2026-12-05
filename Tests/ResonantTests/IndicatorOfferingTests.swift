import XCTest
@testable import Resonant

/// This version offers one look: the Glass pill and the glass meeting tab.
/// The other indicators are parked, not deleted.
@MainActor
final class IndicatorOfferingTests: XCTestCase {
    private var wasGlassOnly = false

    override func setUp() async throws {
        wasGlassOnly = IndicatorOffering.glassOnly
    }

    override func tearDown() async throws {
        IndicatorOffering.glassOnly = wasGlassOnly
    }

    func testGlassOnlyResolvesEveryChoiceToTheGlassPill() {
        IndicatorOffering.glassOnly = true
        for style in DictationIndicatorStyle.allCases {
            XCTAssertEqual(IndicatorOffering.dictationStyle(style), .bottomPill)
        }
        for layout in BottomPillLayout.allCases {
            XCTAssertEqual(IndicatorOffering.pillLayout(layout), .glass)
        }
        for style in MeetingIndicatorStyle.allCases {
            XCTAssertEqual(IndicatorOffering.meetingStyle(style), .screenEdge)
        }
    }

    func testTurningItOffBringsEveryChoiceBack() {
        IndicatorOffering.glassOnly = false
        for style in DictationIndicatorStyle.allCases {
            XCTAssertEqual(IndicatorOffering.dictationStyle(style), style)
        }
        for layout in BottomPillLayout.allCases {
            XCTAssertEqual(IndicatorOffering.pillLayout(layout), layout)
        }
        for style in MeetingIndicatorStyle.allCases {
            XCTAssertEqual(IndicatorOffering.meetingStyle(style), style)
        }
    }

    func testSettingsRefuseAParkedIndicatorWhileGlassOnly() {
        let settings = SettingsManager.shared
        let before = (settings.dictationIndicatorStyle, settings.bottomPillLayout, settings.meetingIndicatorStyle)
        defer {
            IndicatorOffering.glassOnly = false
            settings.dictationIndicatorStyle = before.0
            settings.bottomPillLayout = before.1
            settings.meetingIndicatorStyle = before.2
        }
        IndicatorOffering.glassOnly = true
        settings.dictationIndicatorStyle = .caretDot
        settings.bottomPillLayout = .classic
        settings.meetingIndicatorStyle = .notch
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)
        XCTAssertEqual(settings.bottomPillLayout, .glass)
        XCTAssertEqual(settings.meetingIndicatorStyle, .screenEdge)
    }
}
