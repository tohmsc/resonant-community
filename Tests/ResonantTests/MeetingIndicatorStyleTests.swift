import XCTest
@testable import Resonant

/// Where a recording meeting shows itself (screen-edge tab or notch ears), the
/// short microphone label both indicators use, the notch ears' geometry and
/// the setting's round trip through SettingsManager and the WebUI bridge.
@MainActor
final class MeetingIndicatorStyleTests: XCTestCase {

    // MARK: Style

    func testCatalogAndDefault() {
        XCTAssertEqual(MeetingIndicatorStyle.allCases.map(\.rawValue), ["screenEdge", "notch"])
        XCTAssertEqual(MeetingIndicatorStyle.defaultStyle, .screenEdge)
        XCTAssertEqual(MeetingIndicatorStyle.screenEdge.displayName, "Screen Edge")
        XCTAssertEqual(MeetingIndicatorStyle.notch.displayName, "Top Notch")
    }

    func testHiddenNotchFallsBackToTheScreenEdge() {
        XCTAssertEqual(MeetingIndicatorStyle.notch.resolved(notchHidden: false), .notch)
        XCTAssertEqual(MeetingIndicatorStyle.notch.resolved(notchHidden: true), .screenEdge)
        XCTAssertEqual(MeetingIndicatorStyle.screenEdge.resolved(notchHidden: true), .screenEdge)
    }

    func testExactlyOneIndicatorWhileCapturing() {
        for style in MeetingIndicatorStyle.allCases {
            for notchHidden in [false, true] {
                let notch = style.showsNotchIndicator(notchHidden: notchHidden, isCapturing: true)
                let edge = style.showsEdgeTab(notchHidden: notchHidden, isCapturing: true)
                XCTAssertNotEqual(notch, edge, "\(style) notchHidden=\(notchHidden)")
            }
        }
        XCTAssertTrue(MeetingIndicatorStyle.notch.showsNotchIndicator(notchHidden: false, isCapturing: true))
        XCTAssertFalse(MeetingIndicatorStyle.notch.showsNotchIndicator(notchHidden: true, isCapturing: true))
        XCTAssertFalse(MeetingIndicatorStyle.screenEdge.showsNotchIndicator(notchHidden: false, isCapturing: true))
    }

    func testEdgeTabStaysWhenNothingIsCaptured() {
        // Detected, starting, writing up and saved all keep the companion tab.
        for style in MeetingIndicatorStyle.allCases {
            XCTAssertTrue(style.showsEdgeTab(notchHidden: false, isCapturing: false))
            XCTAssertFalse(style.showsNotchIndicator(notchHidden: false, isCapturing: false))
        }
    }

    // MARK: Microphone label

    func testShortMicrophoneNameDropsFillerWords() {
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("MacBook Pro Microphone"), "MacBook Pro")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("External Microphone"), "External Mic")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Elgato Wave:3 Mic"), "Elgato Wave:3")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("  Elgato Wave:3   Microphone Array "), "Elgato Wave:3")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Built-in Microphone (Built-in)"), "Built-in Mic")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("USB Microphone Array"), "USB Mic")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Shure MV7+ (2)"), "Shure MV7+")
    }

    func testShortMicrophoneNameDropsTheOwner() {
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Tobias\u{2019}s AirPods Pro"), "AirPods Pro")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Tobias's AirPods Pro"), "AirPods Pro")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Tim\u{2019}s iPhone Microphone"), "iPhone")
    }

    func testShortMicrophoneNameNeverEmpties() {
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Microphone"), "Microphone")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("(USB)"), "(USB)")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("  Mic  "), "Mic")
        XCTAssertNil(MeetingIndicatorLabel.shortMicrophoneName(nil))
        XCTAssertNil(MeetingIndicatorLabel.shortMicrophoneName("   "))
    }

    func testShortMicrophoneNameTruncatesAtWordBreaks() {
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Logitech BRIO 4K Stream Edition"), "Logitech BRIO\u{2026}")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("ZoomAudioDevice"), "ZoomAudioDevi\u{2026}")
        XCTAssertEqual(MeetingIndicatorLabel.shortMicrophoneName("Jabra Evolve2 85 Headset", maxLength: 11), "Jabra\u{2026}")
        for name in ["Logitech BRIO 4K Stream Edition", "Jabra Evolve2 85 Headset", "A very long mic name indeed"] {
            let label = MeetingIndicatorLabel.shortMicrophoneName(name)
            XCTAssertLessThanOrEqual(label?.count ?? 0, MeetingIndicatorLabel.defaultMicrophoneLength, name)
            let earLabel = MeetingIndicatorLabel.shortMicrophoneName(name, maxLength: NotchSizes.meetingEarMicrophoneLength)
            XCTAssertLessThanOrEqual(earLabel?.count ?? 0, NotchSizes.meetingEarMicrophoneLength, name)
        }
    }

    func testTruncated() {
        XCTAssertEqual(MeetingIndicatorLabel.truncated("AirPods", maxLength: 14), "AirPods")
        XCTAssertEqual(MeetingIndicatorLabel.truncated("abcdefghij", maxLength: 5), "abcd\u{2026}")
        XCTAssertEqual(MeetingIndicatorLabel.truncated("Studio, Display", maxLength: 9), "Studio\u{2026}")
    }

    // MARK: Time and VoiceOver

    func testElapsed() {
        XCTAssertEqual(MeetingIndicatorLabel.elapsed(0), "0:00")
        XCTAssertEqual(MeetingIndicatorLabel.elapsed(59.9), "0:59")
        XCTAssertEqual(MeetingIndicatorLabel.elapsed(247), "4:07")
        XCTAssertEqual(MeetingIndicatorLabel.elapsed(3_847), "1:04:07")
        XCTAssertEqual(MeetingIndicatorLabel.elapsed(-5), "0:00")
        XCTAssertEqual(MeetingIndicatorLabel.elapsed(.nan), "0:00")
    }

    func testAccessibilityLabelNamesTheFullMicAndSystemAudio() {
        XCTAssertEqual(
            MeetingIndicatorLabel.accessibilityLabel(elapsed: 247, isPaused: false, microphoneName: "Tobias’s AirPods Pro", capturesSystemAudio: true),
            "Recording meeting, 4:07, Tobias’s AirPods Pro and system audio"
        )
        XCTAssertEqual(
            MeetingIndicatorLabel.accessibilityLabel(elapsed: 60, isPaused: true, microphoneName: "Studio Mic", capturesSystemAudio: false),
            "Meeting recording paused, 1:00, Studio Mic only"
        )
        XCTAssertEqual(
            MeetingIndicatorLabel.accessibilityLabel(elapsed: 1, isPaused: false, microphoneName: nil, capturesSystemAudio: true),
            "Recording meeting, 0:01, System audio"
        )
    }

    // MARK: Notch ears

    func testMeetingStripStaysInsideTheMenuBar() {
        let closed = CGSize(width: 185, height: 32)
        let size = NotchSizes.meetingStripSize(for: closed)
        XCTAssertEqual(size.width, 185 + NotchSizes.meetingEarWidth * 2, accuracy: 0.001)
        XCTAssertEqual(size.height, 33, accuracy: 0.001)

        // Both ears get the same room, and the notch gap plus the ears fill the
        // strip inside its side padding exactly.
        let ear = NotchSizes.meetingEarContentWidth(for: closed)
        let padding = NotchSizes.minimalStripHorizontalPadding(for: closed)
        XCTAssertEqual(ear * 2 + closed.width + padding * 2, size.width, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(ear, 80, "room for a dot and 1:04:07, or a glyph, an 11-character mic name and a speaker")
    }

    func testCoordinatorSizesTheEarsAndKeepsThemOpenWhenIdle() {
        let coordinator = NotchCoordinator()
        let closed = currentClosedNotchSize()

        XCTAssertFalse(coordinator.showsMeetingStrip)
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .compact)

        coordinator.isMeetingRecording = true
        XCTAssertTrue(coordinator.showsMeetingStrip)
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .minimal)
        XCTAssertEqual(coordinator.preferredSize(for: .notch), NotchSizes.meetingStripSize(for: closed))

        // A dictation drawn in the notch takes it over, then hands it back.
        coordinator.setState(.recording(mode: .dictation, level: 0.3, elapsed: 1))
        XCTAssertFalse(coordinator.showsMeetingStrip)
        coordinator.showDone("Pasted!")
        XCTAssertTrue(coordinator.showsMeetingStrip, "the ears come back instead of the notch closing")
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .minimal)
        coordinator.setState(.idle)
        XCTAssertTrue(coordinator.showsMeetingStrip)
    }

    func testEarsStayWhileDictationIsDrawnElsewhere() {
        let coordinator = NotchCoordinator()
        coordinator.isMeetingRecording = true
        coordinator.dictationAtBottom = true

        coordinator.setState(.recording(mode: .dictation, level: 0.3, elapsed: 1))
        XCTAssertTrue(coordinator.showsMeetingStrip)
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .minimal)

        coordinator.isMeetingRecording = false
        XCTAssertFalse(coordinator.showsMeetingStrip)
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .compact)
    }

    func testMenuBarGlyphErrorsStillTakeTheNotchOverTheEars() {
        let coordinator = NotchCoordinator()
        coordinator.isMeetingRecording = true
        coordinator.dictationAtBottom = true
        coordinator.dictationUsesMicroIndicator = true
        coordinator.dictationMicroIndicatorShowsIssues = false

        coordinator.showError("Couldn't paste", subtype: .paste)
        XCTAssertFalse(coordinator.showsMeetingStrip)
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .minimal)
        XCTAssertGreaterThanOrEqual(coordinator.preferredSize(for: .notch).width, 460)
    }

    // MARK: Setting

    func testSettingRoundTripsThroughDefaults() {
        let settings = SettingsManager.shared
        let suite = AppDefaults.suite
        let original = settings.meetingIndicatorStyle
        defer {
            settings.meetingIndicatorStyle = original
            settings.persistUserDefaultsBackedValues()
        }

        settings.meetingIndicatorStyle = .notch
        XCTAssertEqual(suite.string(forKey: "meetingIndicatorStyle"), "notch")
        settings.meetingIndicatorStyle = .screenEdge
        XCTAssertEqual(suite.string(forKey: "meetingIndicatorStyle"), "screenEdge")

        settings.meetingIndicatorStyle = .notch
        suite.set("screenEdge", forKey: "meetingIndicatorStyle")
        settings.persistUserDefaultsBackedValues()
        XCTAssertEqual(suite.string(forKey: "meetingIndicatorStyle"), "notch")

        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("meetingIndicatorStyle"))
    }

    func testChangingTheStylePostsOnceAndOnlyOnChange() {
        let settings = SettingsManager.shared
        let original = settings.meetingIndicatorStyle
        defer { settings.meetingIndicatorStyle = original }
        settings.meetingIndicatorStyle = .screenEdge

        // Posted synchronously; a second post for the same value over-fulfills.
        let changed = XCTNSNotificationExpectation(name: .meetingIndicatorStyleChanged)
        changed.expectedFulfillmentCount = 2
        changed.assertForOverFulfill = true

        settings.meetingIndicatorStyle = .notch
        settings.meetingIndicatorStyle = .notch
        settings.meetingIndicatorStyle = .screenEdge
        settings.meetingIndicatorStyle = .screenEdge
        wait(for: [changed], timeout: 1)
    }

    func testWebUIBridgePatch() {
        let settings = SettingsManager.shared
        let original = settings.meetingIndicatorStyle
        defer { settings.meetingIndicatorStyle = original }

        WebUIBridge.applySettingsPatch(["meetingIndicatorStyle": "notch"], to: settings)
        XCTAssertEqual(settings.meetingIndicatorStyle, .notch)

        // Unknown values from a newer page are ignored, not reset.
        WebUIBridge.applySettingsPatch(["meetingIndicatorStyle": "hologram"], to: settings)
        XCTAssertEqual(settings.meetingIndicatorStyle, .notch)

        WebUIBridge.applySettingsPatch(["meetingIndicatorStyle": "screenEdge"], to: settings)
        XCTAssertEqual(settings.meetingIndicatorStyle, .screenEdge)
    }
}
