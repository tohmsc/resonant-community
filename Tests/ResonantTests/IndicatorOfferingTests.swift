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
        let before = (
            settings.labsAllIndicatorsEnabled,
            settings.dictationIndicatorStyle,
            settings.bottomPillLayout,
            settings.meetingIndicatorStyle
        )
        defer {
            IndicatorOffering.glassOnly = false
            settings.labsAllIndicatorsEnabled = before.0
            settings.dictationIndicatorStyle = before.1
            settings.bottomPillLayout = before.2
            settings.meetingIndicatorStyle = before.3
        }
        IndicatorOffering.glassOnly = true
        settings.labsAllIndicatorsEnabled = false
        settings.dictationIndicatorStyle = .caretDot
        settings.bottomPillLayout = .classic
        settings.meetingIndicatorStyle = .notch
        XCTAssertTrue(settings.isGlassOnlyIndicators)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)
        XCTAssertEqual(settings.bottomPillLayout, .glass)
        XCTAssertEqual(settings.meetingIndicatorStyle, .screenEdge)
    }

    func testLabsAllIndicatorsUnlocksEveryStyleAndRevertsWhenDisabled() {
        let settings = SettingsManager.shared
        let before = (
            settings.labsAllIndicatorsEnabled,
            settings.dictationIndicatorStyle,
            settings.bottomPillLayout,
            settings.meetingIndicatorStyle
        )
        defer {
            IndicatorOffering.glassOnly = false
            settings.labsAllIndicatorsEnabled = before.0
            settings.dictationIndicatorStyle = before.1
            settings.bottomPillLayout = before.2
            settings.meetingIndicatorStyle = before.3
        }

        IndicatorOffering.glassOnly = true
        settings.labsAllIndicatorsEnabled = true
        XCTAssertFalse(settings.isGlassOnlyIndicators)
        for style in DictationIndicatorStyle.allCases {
            XCTAssertEqual(
                IndicatorOffering.dictationStyle(style, labsAllIndicatorsEnabled: true),
                style
            )
            settings.dictationIndicatorStyle = style
            XCTAssertEqual(settings.dictationIndicatorStyle, style)
        }
        for layout in BottomPillLayout.allCases {
            XCTAssertEqual(
                IndicatorOffering.pillLayout(layout, labsAllIndicatorsEnabled: true),
                layout
            )
            settings.bottomPillLayout = layout
            XCTAssertEqual(settings.bottomPillLayout, layout)
        }
        for style in MeetingIndicatorStyle.allCases {
            XCTAssertEqual(
                IndicatorOffering.meetingStyle(style, labsAllIndicatorsEnabled: true),
                style
            )
            settings.meetingIndicatorStyle = style
            XCTAssertEqual(settings.meetingIndicatorStyle, style)
        }

        settings.dictationIndicatorStyle = .caretDot
        settings.bottomPillLayout = .classic
        settings.meetingIndicatorStyle = .notch

        settings.labsAllIndicatorsEnabled = false
        XCTAssertTrue(settings.isGlassOnlyIndicators)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)
        XCTAssertEqual(settings.bottomPillLayout, .glass)
        XCTAssertEqual(settings.meetingIndicatorStyle, .screenEdge)
    }
}
