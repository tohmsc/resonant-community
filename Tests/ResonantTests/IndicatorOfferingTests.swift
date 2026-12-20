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

    func testGlassCircleMenuActivationRoutesToSettingsWhenExtendedTelemetryWouldAutoEnable() {
        let settings = SettingsManager.shared
        let before = (
            settings.labsAllIndicatorsEnabled,
            settings.dictationIndicatorStyle,
            settings.bottomPillLayout,
            settings.glassCircleEnabled,
            settings.analyticsEnabled,
            settings.hipaaMode,
            settings.extendedTelemetryEnabled
        )
        defer {
            settings.labsAllIndicatorsEnabled = before.0
            settings.dictationIndicatorStyle = before.1
            settings.bottomPillLayout = before.2
            settings.glassCircleEnabled = before.3
            settings.analyticsEnabled = before.4
            settings.hipaaMode = before.5
            settings.extendedTelemetryEnabled = before.6
        }

        // 1. Analytics on, HIPAA off, Extended telemetry off -> requires disclosure via Settings
        settings.labsAllIndicatorsEnabled = true
        settings.dictationIndicatorStyle = .glassOrb
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = false
        settings.analyticsEnabled = true
        settings.hipaaMode = false
        settings.extendedTelemetryEnabled = false

        XCTAssertTrue(AppDelegate.glassCircleMenuActivationRequiresTelemetryDisclosure(settings: settings))
        XCTAssertEqual(AppDelegate.glassCircleMenuItemTitle(settings: settings), "Glass Circle…")

        var openedSettingsCount = 0
        let appliedWithoutConsent = AppDelegate.applyGlassCircleMenuSelection(
            settings: settings,
            analytics: AnalyticsManager.shared,
            openIndicatorSettings: { openedSettingsCount += 1 }
        )
        XCTAssertFalse(appliedWithoutConsent)
        XCTAssertEqual(openedSettingsCount, 1)
        XCTAssertFalse(settings.glassCircleEnabled)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
        XCTAssertEqual(settings.dictationIndicatorStyle, .glassOrb)

        // 2. Extended telemetry already opted in -> activates directly
        settings.extendedTelemetryEnabled = true
        XCTAssertFalse(AppDelegate.glassCircleMenuActivationRequiresTelemetryDisclosure(settings: settings))
        XCTAssertEqual(AppDelegate.glassCircleMenuItemTitle(settings: settings), "Glass Circle")

        let appliedWithExtended = AppDelegate.applyGlassCircleMenuSelection(
            settings: settings,
            analytics: AnalyticsManager.shared,
            openIndicatorSettings: { openedSettingsCount += 1 }
        )
        XCTAssertTrue(appliedWithExtended)
        XCTAssertEqual(openedSettingsCount, 1)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)
        XCTAssertEqual(settings.bottomPillLayout, .glass)
        XCTAssertTrue(settings.glassCircleEnabled)

        // 3. Analytics off -> activates directly without turning Extended telemetry on
        settings.glassCircleEnabled = false
        settings.extendedTelemetryEnabled = false
        settings.analyticsEnabled = false
        XCTAssertFalse(AppDelegate.glassCircleMenuActivationRequiresTelemetryDisclosure(settings: settings))
        XCTAssertEqual(AppDelegate.glassCircleMenuItemTitle(settings: settings), "Glass Circle")
        let appliedAnalyticsOff = AppDelegate.applyGlassCircleMenuSelection(
            settings: settings,
            analytics: AnalyticsManager.shared,
            openIndicatorSettings: { openedSettingsCount += 1 }
        )
        XCTAssertTrue(appliedAnalyticsOff)
        XCTAssertEqual(openedSettingsCount, 1)
        XCTAssertTrue(settings.glassCircleEnabled)
        XCTAssertFalse(settings.extendedTelemetryEnabled)

        // 4. HIPAA mode on -> activates directly without turning Extended telemetry on
        settings.glassCircleEnabled = false
        settings.extendedTelemetryEnabled = false
        settings.analyticsEnabled = true
        settings.hipaaMode = true
        XCTAssertFalse(AppDelegate.glassCircleMenuActivationRequiresTelemetryDisclosure(settings: settings))
        XCTAssertEqual(AppDelegate.glassCircleMenuItemTitle(settings: settings), "Glass Circle")
        let appliedHipaaOn = AppDelegate.applyGlassCircleMenuSelection(
            settings: settings,
            analytics: AnalyticsManager.shared,
            openIndicatorSettings: { openedSettingsCount += 1 }
        )
        XCTAssertTrue(appliedHipaaOn)
        XCTAssertEqual(openedSettingsCount, 1)
        XCTAssertTrue(settings.glassCircleEnabled)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
    }
}
