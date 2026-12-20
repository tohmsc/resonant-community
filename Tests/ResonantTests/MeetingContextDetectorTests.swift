import XCTest
@testable import Resonant

@MainActor
final class MeetingContextDetectorTests: XCTestCase {

    func testDetectMeetingRecognizesGoogleMeetBrowserURL() {
        var context = ContextExtractor.Context()
        context.appName = "Arc"
        context.bundleId = "company.thebrowser.Browser"
        context.windowTitle = "Weekly sync"
        context.browserURL = "https://meet.google.com/abc-defg-hij"

        let detectedMeeting = MeetingContextDetector.detectMeeting(from: context)

        XCTAssertEqual(detectedMeeting?.app.name, "Google Meet")
        XCTAssertEqual(detectedMeeting?.browserURL, context.browserURL)
        XCTAssertTrue(detectedMeeting?.autoStartEligible == true)
    }

    func testDetectMeetingRejectsGoogleMeetLandingPage() {
        var context = ContextExtractor.Context()
        context.appName = "Arc"
        context.bundleId = "company.thebrowser.Browser"
        context.windowTitle = "Google Meet"
        context.browserURL = "https://meet.google.com/landing"

        XCTAssertNil(MeetingContextDetector.detectMeeting(from: context))
    }

    func testDetectMeetingRecognizesSlackHuddleFromTitleEvidence() {
        var context = ContextExtractor.Context()
        context.appName = "Slack"
        context.bundleId = "com.tinyspeck.slackmacgap"
        context.windowTitle = "Engineering Huddle"
        context.visibleTextSnippets = ["Leave huddle", "Mute"]

        let detectedMeeting = MeetingContextDetector.detectMeeting(from: context)

        XCTAssertEqual(detectedMeeting?.app.name, "Slack Huddle")
        XCTAssertTrue(detectedMeeting?.autoStartEligible == true)
    }

    func testDetectMeetingRejectsGenericSlackWorkspaceWindow() {
        var context = ContextExtractor.Context()
        context.appName = "Slack"
        context.bundleId = "com.tinyspeck.slackmacgap"
        context.windowTitle = "Resonant"
        context.visibleTextSnippets = ["Threads", "Later", "Canvas"]

        XCTAssertNil(MeetingContextDetector.detectMeeting(from: context))
    }

    func testDetectMeetingRecognizesMessagingAppCalls() {
        let cases = [
            (appName: "Messenger", bundleID: "com.facebook.archon", expectedName: "Messenger Call"),
            (appName: "WhatsApp", bundleID: "net.whatsapp.WhatsApp", expectedName: "WhatsApp Call"),
            (appName: "Telegram", bundleID: "ru.keepcoder.Telegram", expectedName: "Telegram Call"),
            (appName: "Signal", bundleID: "org.whispersystems.signal-desktop", expectedName: "Signal Call"),
            (appName: "Skype", bundleID: "com.skype.skype", expectedName: "Skype Call"),
            (appName: "Viber", bundleID: "com.viber.osx", expectedName: "Viber Call"),
            (appName: "LINE", bundleID: "jp.naver.line.mac", expectedName: "LINE Call"),
            (appName: "WeChat", bundleID: "com.tencent.xinWeChat", expectedName: "WeChat Call"),
        ]

        for appCase in cases {
            var context = ContextExtractor.Context()
            context.appName = appCase.appName
            context.bundleId = appCase.bundleID
            context.windowTitle = "Alex"
            context.visibleTextSnippets = ["2 participants", "Mute", "End call"]

            let detectedMeeting = MeetingContextDetector.detectMeeting(from: context)

            XCTAssertEqual(detectedMeeting?.app.name, appCase.expectedName)
            XCTAssertTrue(detectedMeeting?.autoStartEligible == true)
        }
    }

    func testDetectMeetingRejectsGenericWhatsAppChat() {
        var context = ContextExtractor.Context()
        context.appName = "WhatsApp"
        context.bundleId = "net.whatsapp.WhatsApp"
        context.windowTitle = "Alex"
        context.visibleTextSnippets = ["Chats", "Status", "Call me later"]

        XCTAssertNil(MeetingContextDetector.detectMeeting(from: context))
    }

    func testDetectMeetingRecognizesMessagingCallInBrowser() {
        let cases = [
            (url: "https://web.whatsapp.com/", expectedName: "WhatsApp Call"),
            (url: "https://web.telegram.org/a/", expectedName: "Telegram Call"),
            (url: "https://app.slack.com/client/T123/C456", expectedName: "Slack Huddle"),
            (url: "https://discord.com/channels/1/2", expectedName: "Discord Call"),
            (url: "https://chat.google.com/room/abc", expectedName: "Google Chat Call"),
            (url: "https://www.messenger.com/t/123", expectedName: "Messenger Call"),
            (url: "https://www.facebook.com/messages/t/123", expectedName: "Messenger Call"),
            (url: "https://www.instagram.com/direct/t/123", expectedName: "Instagram Call"),
            (url: "https://web.skype.com/", expectedName: "Skype Call"),
        ]

        for appCase in cases {
            var context = ContextExtractor.Context()
            context.appName = "Arc"
            context.bundleId = "company.thebrowser.Browser"
            context.windowTitle = appCase.expectedName
            context.browserURL = appCase.url
            context.visibleTextSnippets = ["Alex", "2 speakers", "Mute", "End call"]

            let detectedMeeting = MeetingContextDetector.detectMeeting(from: context)

            XCTAssertEqual(detectedMeeting?.app.name, appCase.expectedName)
            XCTAssertEqual(detectedMeeting?.browserURL, context.browserURL)
            XCTAssertTrue(detectedMeeting?.autoStartEligible == true)
        }
    }

    func testDetectMeetingRecognizesWorkMeetingBrowserURLs() {
        let cases = [
            (url: "https://v.ringcentral.com/join/123456", expectedName: "RingCentral"),
            (url: "https://global.gotomeeting.com/join/123456789", expectedName: "GoTo Meeting"),
            (url: "https://meet.goto.com/team-sync", expectedName: "GoTo Meeting"),
            (url: "https://meet.jit.si/team-sync", expectedName: "Jitsi Meet"),
            (url: "https://8x8.vc/team/sync", expectedName: "Jitsi Meet"),
            (url: "https://whereby.com/team-sync", expectedName: "Whereby"),
            (url: "https://app.chime.aws/meetings/123456", expectedName: "Amazon Chime"),
            (url: "https://meeting.zoho.com/meeting/join?key=abc", expectedName: "Zoho Meeting"),
            (url: "https://meetings.dialpad.com/team-sync", expectedName: "Dialpad Meetings"),
        ]

        for appCase in cases {
            var context = ContextExtractor.Context()
            context.appName = "Arc"
            context.bundleId = "company.thebrowser.Browser"
            context.windowTitle = appCase.expectedName
            context.browserURL = appCase.url

            let detectedMeeting = MeetingContextDetector.detectMeeting(from: context)

            XCTAssertEqual(detectedMeeting?.app.name, appCase.expectedName)
            XCTAssertEqual(detectedMeeting?.browserURL, context.browserURL)
            XCTAssertTrue(detectedMeeting?.autoStartEligible == true)
        }
    }

    func testCanHostMeetingRecognizesNativeAppsAndBrowsers() {
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "us.zoom.xos"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "com.facebook.archon"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "net.whatsapp.WhatsApp"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "ru.keepcoder.Telegram"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "org.whispersystems.signal-desktop"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "com.skype.skype"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "com.viber.osx"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "jp.naver.line.mac"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "com.tencent.xinWeChat"))
        XCTAssertTrue(MeetingContextDetector.canHostMeeting(bundleID: "company.thebrowser.browser"))
        XCTAssertFalse(MeetingContextDetector.canHostMeeting(bundleID: "com.apple.TextEdit"))
    }

    @MainActor
    func testShouldPromptSuppressesRepeatWithinCooldown() async {
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: SettingsManager.shared,
            audioSignalSource: MockMeetingAudioSignalSource(),
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        var promptCount = 0
        detector.onMeetingDetected = { _ in
            promptCount += 1
        }

        let now = Date(timeIntervalSince1970: 10_000)
        let zoomMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly sync",
            browserURL: "https://zoom.us/j/123456789",
            calendarHint: nil,
            autoStartEligible: true
        )
        let teamsMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.microsoft.teams2", name: "Microsoft Teams"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )

        await detector.deliverPromptIfNeeded(for: zoomMeeting, now: now)
        XCTAssertEqual(promptCount, 1)

        await detector.deliverPromptIfNeeded(for: zoomMeeting, now: now.addingTimeInterval(60))
        XCTAssertEqual(promptCount, 1, "Same call within 15-minute cooldown must stay suppressed")

        await detector.deliverPromptIfNeeded(for: teamsMeeting, now: now.addingTimeInterval(60))
        XCTAssertEqual(promptCount, 2, "Distinct app/call must still prompt within another call's cooldown")

        await detector.deliverPromptIfNeeded(for: zoomMeeting, now: now.addingTimeInterval(16 * 60))
        XCTAssertEqual(promptCount, 3, "Expired 15-minute cooldown must allow re-prompting")
    }

    func testLifecycleSignalTreatsBackgroundNativeMissAsAmbiguous() {
        let expected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly sync",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        var context = ContextExtractor.Context()
        context.appName = "Zoom"
        context.bundleId = "us.zoom.xos"
        context.windowTitle = "Home"
        context.visibleTextSnippets = ["Team Chat", "Phone", "Schedule"]

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: context,
                expected: expected,
                isFrontmostApp: false
            ),
            .ambiguous
        )
    }

    func testLifecycleSignalTreatsBackgroundBrowserMissAsWeakEndSignalWhenTrackingMeetingURL() {
        let expected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        var context = ContextExtractor.Context()
        context.appName = "Arc"
        context.bundleId = "company.thebrowser.Browser"
        context.windowTitle = "Inbox"
        context.browserURL = "https://mail.google.com/mail/u/0/#inbox"

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: context,
                expected: expected,
                isFrontmostApp: false
            ),
            .weakEndSignal
        )
    }

    func testLifecycleSignalTreatsFrontmostMissAsWeakEndSignal() {
        let expected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly sync",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        var context = ContextExtractor.Context()
        context.appName = "zoom.us"
        context.bundleId = "us.zoom.xos"
        context.windowTitle = "Zoom Workplace"
        context.visibleTextSnippets = ["Home", "Team Chat", "Phone"]

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: context,
                expected: expected,
                isFrontmostApp: true
            ),
            .weakEndSignal
        )
    }

    func testLifecycleSignalRecognizesExplicitMeetingEnd() {
        let expected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        var context = ContextExtractor.Context()
        context.appName = "Arc"
        context.bundleId = "company.thebrowser.Browser"
        context.windowTitle = "Meeting ended"
        context.browserURL = "https://meet.google.com/abc-defg-hij"
        context.visibleTextSnippets = ["You left the meeting"]

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: context,
                expected: expected,
                isFrontmostApp: false
            ),
            .strongEndSignal
        )
    }

    func testLifecycleSignalRecognizesGoogleMeetLandingPageAsMeetingEnd() {
        let expected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        var context = ContextExtractor.Context()
        context.appName = "Arc"
        context.bundleId = "company.thebrowser.Browser"
        context.windowTitle = "Google Meet"
        context.browserURL = "https://meet.google.com/landing"

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: context,
                expected: expected,
                isFrontmostApp: false
            ),
            .strongEndSignal
        )
    }

    func testMicrophoneInactivityAutoStopRequiresEndEvidence() {
        XCTAssertTrue(
            MeetingContextDetector.shouldAutoStopAfterMicrophoneInactivity(.weakEndSignal)
        )
        XCTAssertTrue(
            MeetingContextDetector.shouldAutoStopAfterMicrophoneInactivity(.strongEndSignal)
        )
        XCTAssertFalse(
            MeetingContextDetector.shouldAutoStopAfterMicrophoneInactivity(.ambiguous)
        )
        XCTAssertFalse(
            MeetingContextDetector.shouldAutoStopAfterMicrophoneInactivity(
                .active(
                    MeetingContextDetector.DetectedMeeting(
                        app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
                        windowTitle: "Weekly sync",
                        browserURL: nil,
                        calendarHint: nil,
                        autoStartEligible: true
                    )
                )
            )
        )
    }

    func testBestCalendarHintPrefersMatchingConferenceURL() {
        let detectedMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        let hints = [
            MeetingCalendarHint(
                title: "1:1",
                startDate: .distantPast,
                endDate: .distantFuture,
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "1:1 zoom"
            ),
            MeetingCalendarHint(
                title: "Weekly sync",
                startDate: .distantPast,
                endDate: .distantFuture,
                conferencingURL: "https://meet.google.com/abc-defg-hij",
                searchableText: "weekly sync google meet"
            ),
        ]

        XCTAssertEqual(
            MeetingContextDetector.bestCalendarHint(for: detectedMeeting, hints: hints)?.title,
            "Weekly sync"
        )
    }

    func testCalendarSuggestsMeetingEndedAfterScheduledEndGracePeriod() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: Date(timeIntervalSince1970: 100),
                endDate: Date(timeIntervalSince1970: 200),
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertFalse(
            MeetingContextDetector.calendarSuggestsMeetingEnded(
                meeting,
                now: Date(timeIntervalSince1970: 799)
            )
        )
        XCTAssertTrue(
            MeetingContextDetector.calendarSuggestsMeetingEnded(
                meeting,
                now: Date(timeIntervalSince1970: 801)
            )
        )
    }

    func testShouldAutoStartRequiresStrongEvidenceWithoutCalendarMatch() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly sync",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false
        )

        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(meeting))
    }

    func testShouldAutoStartAllowsCalendarMatchedPromptOnlyMeeting() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: .distantPast,
                endDate: .distantFuture,
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertTrue(MeetingContextDetector.shouldAutoStart(meeting))
    }

    func testShouldAutoStartRequiresConferenceLinkForCalendarOnlyAutoStart() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: .distantPast,
                endDate: .distantFuture,
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(meeting))
    }

    func testShouldPromptImmediatelyForActiveGoogleMeetURL() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )

        XCTAssertTrue(MeetingContextDetector.shouldPromptImmediately(meeting))
    }

    func testShouldPromptImmediatelyRejectsCalendarOnlyPrompt() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: MeetingCalendarHint(
                title: "Weekly sync",
                startDate: .distantPast,
                endDate: .distantFuture,
                conferencingURL: "https://meet.google.com/abc-defg-hij",
                searchableText: "weekly sync google meet"
            ),
            autoStartEligible: false
        )

        XCTAssertFalse(MeetingContextDetector.shouldPromptImmediately(meeting))
    }

    func testCalendarAutomationPrimedRequiresScheduledWindowAndLink() {
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: Date(timeIntervalSince1970: 100),
                endDate: Date(timeIntervalSince1970: 200),
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertTrue(
            MeetingContextDetector.isCalendarAutomationPrimed(
                meeting,
                now: Date(timeIntervalSince1970: 110)
            )
        )
        XCTAssertFalse(
            MeetingContextDetector.isCalendarAutomationPrimed(
                meeting,
                now: Date(timeIntervalSince1970: 2_000)
            )
        )
    }

    func testMarkedAutoRecordDoesNotStartCalendarOnlyBeforeScheduledStart() {
        let now = Date(timeIntervalSince1970: 1_000)
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer call",
            browserURL: "https://zoom.us/j/123",
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: now.addingTimeInterval(60),
                endDate: now.addingTimeInterval(1_860),
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertFalse(
            MeetingContextDetector.shouldStartMarkedAutoRecord(
                meeting,
                hasRuntimeMeetingSignal: false,
                now: now
            )
        )
    }

    func testMarkedAutoRecordStartsCalendarOnlyAtScheduledStart() {
        let now = Date(timeIntervalSince1970: 1_000)
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer call",
            browserURL: "https://zoom.us/j/123",
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: now,
                endDate: now.addingTimeInterval(1_800),
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertTrue(
            MeetingContextDetector.shouldStartMarkedAutoRecord(
                meeting,
                hasRuntimeMeetingSignal: false,
                now: now
            )
        )
    }

    func testMarkedAutoRecordRequiresRuntimeSignalForPromptOnlyCallSurface() {
        let now = Date(timeIntervalSince1970: 1_000)
        let meeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                title: "Customer call",
                startDate: now.addingTimeInterval(60),
                endDate: now.addingTimeInterval(1_860),
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer call zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertFalse(
            MeetingContextDetector.shouldStartMarkedAutoRecord(
                meeting,
                hasRuntimeMeetingSignal: false,
                now: now
            )
        )
        XCTAssertTrue(
            MeetingContextDetector.shouldStartMarkedAutoRecord(
                meeting,
                hasRuntimeMeetingSignal: true,
                now: now
            )
        )
    }

    func testDetectMeetingRecognizesPromptOnlyZoomWindowWithoutAutoStartEvidence() {
        var context = ContextExtractor.Context()
        context.appName = "zoom.us"
        context.bundleId = "us.zoom.xos"
        context.windowTitle = "Weekly sync"
        context.visibleTextSnippets = ["Weekly sync", "Join meeting"]

        let detectedMeeting = MeetingContextDetector.detectMeeting(from: context)

        XCTAssertEqual(detectedMeeting?.app.name, "Zoom")
        XCTAssertFalse(detectedMeeting?.autoStartEligible == true)
    }

    func testPromptSignatureStaysStableForSameMeetingURLWhenQueryChanges() {
        let firstMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij?authuser=1",
            calendarHint: nil,
            autoStartEligible: true
        )
        let secondMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync (2)",
            browserURL: "https://meet.google.com/abc-defg-hij?pli=1#details",
            calendarHint: nil,
            autoStartEligible: true
        )

        XCTAssertEqual(firstMeeting.promptSignature, secondMeeting.promptSignature)
        XCTAssertEqual(firstMeeting.promptSuppressionKey, secondMeeting.promptSuppressionKey)
    }

    func testPromptSignaturePrefersCalendarEventIdentityOverTitleChanges() {
        let firstMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer sync",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                id: "calendar-event-123",
                title: "Customer sync",
                startDate: .distantPast,
                endDate: .distantFuture,
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer sync zoom"
            ),
            autoStartEligible: false
        )
        let secondMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Renamed window title",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                id: "calendar-event-123",
                title: "Customer sync follow-up",
                startDate: .distantPast,
                endDate: .distantFuture,
                conferencingURL: "https://zoom.us/j/123",
                searchableText: "customer sync follow-up zoom"
            ),
            autoStartEligible: false
        )

        XCTAssertEqual(firstMeeting.promptSignature, secondMeeting.promptSignature)
        XCTAssertEqual(firstMeeting.promptSuppressionKey, secondMeeting.promptSuppressionKey)
    }

    func testCalendarPromptSuppressionIgnoresDetectionSurfaceForSameEvent() {
        let hint = MeetingCalendarHint(
            id: "calendar-event-123",
            title: "Customer sync",
            startDate: .distantPast,
            endDate: .distantFuture,
            conferencingURL: "https://zoom.us/j/123",
            searchableText: "customer sync zoom"
        )
        let calendarOnlyMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer sync",
            browserURL: "https://zoom.us/j/123",
            calendarHint: hint,
            autoStartEligible: false
        )
        let zoomMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer sync",
            browserURL: nil,
            calendarHint: hint,
            autoStartEligible: false
        )

        XCTAssertEqual(calendarOnlyMeeting.promptSignature, zoomMeeting.promptSignature)
        XCTAssertEqual(calendarOnlyMeeting.promptSuppressionKey, zoomMeeting.promptSuppressionKey)
        XCTAssertEqual(zoomMeeting.promptSuppressionKey, "calendar|calendar-event-123")
    }

    func testLifecycleIdentityMatchesCalendarOnlyPromotionForSameEvent() {
        let hint = MeetingCalendarHint(
            id: "calendar-event-123",
            title: "Customer sync",
            startDate: .distantPast,
            endDate: .distantFuture,
            conferencingURL: "https://zoom.us/j/123",
            searchableText: "customer sync zoom"
        )
        let calendarOnlyMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer sync",
            browserURL: "https://zoom.us/j/123",
            calendarHint: hint,
            autoStartEligible: false
        )
        let promotedMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer sync",
            browserURL: nil,
            calendarHint: hint,
            autoStartEligible: true
        )

        XCTAssertTrue(calendarOnlyMeeting.matchesLifecycleIdentity(of: promotedMeeting))
        XCTAssertTrue(promotedMeeting.matchesLifecycleIdentity(of: calendarOnlyMeeting))
    }

    func testLifecycleIdentityKeepsDifferentCalendarEventsSeparateAcrossApps() {
        let firstHint = MeetingCalendarHint(
            id: "calendar-event-123",
            title: "Customer sync",
            startDate: .distantPast,
            endDate: .distantFuture,
            conferencingURL: "https://zoom.us/j/123",
            searchableText: "customer sync zoom"
        )
        let secondHint = MeetingCalendarHint(
            id: "calendar-event-456",
            title: "Customer sync",
            startDate: .distantPast,
            endDate: .distantFuture,
            conferencingURL: "https://zoom.us/j/456",
            searchableText: "customer sync zoom"
        )
        let calendarOnlyMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer sync",
            browserURL: "https://zoom.us/j/123",
            calendarHint: firstHint,
            autoStartEligible: false
        )
        let promotedMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer sync",
            browserURL: nil,
            calendarHint: secondHint,
            autoStartEligible: true
        )

        XCTAssertFalse(calendarOnlyMeeting.matchesLifecycleIdentity(of: promotedMeeting))
    }

    func testURLPromptSuppressionIgnoresBrowserBundleForSameMeetingURL() {
        let arcMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "company.thebrowser.Browser", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij?authuser=1",
            calendarHint: nil,
            autoStartEligible: true
        )
        let safariMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.apple.Safari", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij?pli=1#details",
            calendarHint: nil,
            autoStartEligible: true
        )

        XCTAssertEqual(arcMeeting.promptSignature, safariMeeting.promptSignature)
        XCTAssertEqual(arcMeeting.promptSuppressionKey, safariMeeting.promptSuppressionKey)
        XCTAssertEqual(arcMeeting.promptSuppressionKey, "url|https://meet.google.com/abc-defg-hij")
    }

    @MainActor
    func testShouldSuppressDismissedPromptOnlyForMatchingKeyBeforeExpiry() {
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: SettingsManager.shared,
            audioSignalSource: MockMeetingAudioSignalSource(),
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        let now = Date(timeIntervalSince1970: 1_000)
        let dismissedMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Event A",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                id: "abc",
                title: "Event A",
                startDate: now,
                endDate: now.addingTimeInterval(600),
                searchableText: "event a"
            ),
            autoStartEligible: true
        )
        let otherCalendarMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Event B",
            browserURL: nil,
            calendarHint: MeetingCalendarHint(
                id: "different",
                title: "Event B",
                startDate: now,
                endDate: now.addingTimeInterval(600),
                searchableText: "event b"
            ),
            autoStartEligible: true
        )

        detector.recordPromptDismissal(for: dismissedMeeting, now: now)
        XCTAssertTrue(
            detector.shouldSuppressDismissedPrompt(for: dismissedMeeting, now: now.addingTimeInterval(300))
        )
        XCTAssertFalse(
            detector.shouldSuppressDismissedPrompt(for: otherCalendarMeeting, now: now.addingTimeInterval(300))
        )
        XCTAssertFalse(
            detector.shouldSuppressDismissedPrompt(for: dismissedMeeting, now: now.addingTimeInterval(3 * 60 * 60))
        )
    }

    func testActiveMeetingScanIsPrimedByCameraEvenBeforeMicrophoneDebounce() {
        XCTAssertTrue(
            MeetingContextDetector.shouldScanForActiveMeeting(
                isMicrophoneDetectionReady: false,
                isCameraActive: true,
                isCalendarHintsEnabled: false
            )
        )
    }

    func testActiveMeetingScanWaitsWhenNoRuntimeOrCalendarSignalExists() {
        XCTAssertFalse(
            MeetingContextDetector.shouldScanForActiveMeeting(
                isMicrophoneDetectionReady: false,
                isCameraActive: false,
                isCalendarHintsEnabled: false
            )
        )
    }

    func testCalendarOnlyMeetingPrefersInProgressHint() {
        let now = Date(timeIntervalSince1970: 1_000)
        let hints = [
            MeetingCalendarHint(
                id: "later",
                title: "Later meeting",
                startDate: now.addingTimeInterval(1_800),
                endDate: now.addingTimeInterval(3_600),
                searchableText: "later meeting"
            ),
            MeetingCalendarHint(
                id: "active",
                title: "In-person sync",
                startDate: now.addingTimeInterval(-300),
                endDate: now.addingTimeInterval(1_500),
                searchableText: "in-person sync"
            ),
        ]

        let detectedMeeting = MeetingContextDetector.calendarOnlyMeeting(from: hints, now: now)

        XCTAssertEqual(detectedMeeting?.calendarHint?.id, "active")
        XCTAssertEqual(
            detectedMeeting?.app.bundleID,
            MeetingContextDetector.calendarOnlyBundleID
        )
        XCTAssertFalse(detectedMeeting?.autoStartEligible == true)
    }

    func testCalendarOnlyLifecyclePromotesToMatchingRealCallDuringScheduledWindow() {
        let hint = MeetingCalendarHint(
            id: "calendar-event-123",
            title: "Customer call",
            startDate: Date(timeIntervalSince1970: 100),
            endDate: Date(timeIntervalSince1970: 200),
            conferencingURL: "https://zoom.us/j/123",
            searchableText: "customer call zoom"
        )
        let calendarOnlyMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer call",
            browserURL: "https://zoom.us/j/123",
            calendarHint: hint,
            autoStartEligible: false
        )
        let zoomMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )

        XCTAssertTrue(
            MeetingContextDetector.shouldPromoteCalendarOnlyLifecycle(
                from: calendarOnlyMeeting,
                to: zoomMeeting,
                now: Date(timeIntervalSince1970: 110)
            )
        )
    }

    func testCalendarOnlyLifecycleDoesNotPromoteOutsideScheduledWindow() {
        let hint = MeetingCalendarHint(
            id: "calendar-event-123",
            title: "Customer call",
            startDate: Date(timeIntervalSince1970: 100),
            endDate: Date(timeIntervalSince1970: 200),
            conferencingURL: "https://zoom.us/j/123",
            searchableText: "customer call zoom"
        )
        let calendarOnlyMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(
                bundleID: MeetingContextDetector.calendarOnlyBundleID,
                name: "Scheduled meeting"
            ),
            windowTitle: "Customer call",
            browserURL: "https://zoom.us/j/123",
            calendarHint: hint,
            autoStartEligible: false
        )
        let zoomMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Customer call",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )

        XCTAssertFalse(
            MeetingContextDetector.shouldPromoteCalendarOnlyLifecycle(
                from: calendarOnlyMeeting,
                to: zoomMeeting,
                now: Date(timeIntervalSince1970: 1_000)
            )
        )
    }

    func testCalendarPromptTriggerDateUsesNinetySecondLeadTime() {
        let now = Date(timeIntervalSince1970: 1_000)
        let event = makeCalendarEvent(
            startDate: now.addingTimeInterval(600),
            endDate: now.addingTimeInterval(2_400),
            conferencingURL: "https://meet.google.com/abc-defg-hij"
        )

        XCTAssertEqual(
            MeetingPromptNotifier.calendarPromptTriggerDate(for: event, now: now),
            event.startDate.addingTimeInterval(-MeetingPromptNotifier.calendarPromptLeadTime)
        )
    }

    func testCalendarPromptTriggerDateRequiresConferenceURL() {
        let now = Date(timeIntervalSince1970: 1_000)
        let event = makeCalendarEvent(
            startDate: now.addingTimeInterval(600),
            endDate: now.addingTimeInterval(2_400),
            conferencingURL: nil
        )

        XCTAssertNil(MeetingPromptNotifier.calendarPromptTriggerDate(for: event, now: now))
    }

    // MARK: - Per-process CoreAudio microphone fallback & Airc browser automation

    func testBrowserAutomationIncludesAircBrowser() {
        var executedActiveScript: String?
        let context = BrowserAutomationSupport.activeTabContext(
            bundleId: "com.aircbrowser.Airc",
            allowUserPrompt: true
        ) { script in
            executedActiveScript = script
            return "Weekly sync\u{1F}https://meet.google.com/abc-defg-hij"
        }

        XCTAssertEqual(context?.windowTitle, "Weekly sync - Airc")
        XCTAssertEqual(context?.browserURL, "https://meet.google.com/abc-defg-hij")
        XCTAssertTrue(executedActiveScript?.contains("com.aircbrowser.airc") == true)

        var executedAllTabsScript: String?
        let tabs = BrowserAutomationSupport.allTabContexts(
            bundleId: "com.aircbrowser.Airc",
            allowUserPrompt: true
        ) { script in
            executedAllTabsScript = script
            return "GitHub\u{1F}https://github.com\nMeet\u{1F}https://meet.google.com/abc-defg-hij"
        }

        XCTAssertEqual(tabs.count, 2)
        XCTAssertEqual(tabs[1].browserURL, "https://meet.google.com/abc-defg-hij")
        XCTAssertTrue(executedAllTabsScript?.contains("com.aircbrowser.airc") == true)
    }

    func testCanonicalCallAppBundleIDMapsHelpersAndExcludesNonCallApps() {
        XCTAssertEqual(
            MeetingContextDetector.canonicalCallAppBundleID(forMicProcessBundleID: "com.aircbrowser.Airc.helper"),
            "com.aircbrowser.airc"
        )
        XCTAssertEqual(
            MeetingContextDetector.canonicalCallAppBundleID(forMicProcessBundleID: "com.microsoft.teams2.modulehost"),
            "com.microsoft.teams2"
        )
        XCTAssertEqual(
            MeetingContextDetector.canonicalCallAppBundleID(forMicProcessBundleID: "us.zoom.caphost"),
            "us.zoom.xos"
        )
        XCTAssertEqual(
            MeetingContextDetector.canonicalCallAppBundleID(forMicProcessBundleID: "ru.keepcoder.Telegram"),
            "ru.keepcoder.telegram"
        )
        // Longest browser prefix wins so Chrome Canary helper maps to Canary, not stable Chrome.
        XCTAssertEqual(
            MeetingContextDetector.canonicalCallAppBundleID(forMicProcessBundleID: "com.google.chrome.canary.helper"),
            "com.google.chrome.canary"
        )

        let excluded = [
            "com.resonance.resonant",
            "com.resonance.resonant.dev",
            "com.granola.app",
            "com.granola.app.helper",
            "tv.tella.Tella",
            "pl.maketheweb.cleanshotx",
            "com.apple.replayd",
            "com.loom.desktop",
            "com.obsproject.obs-studio",
            "com.apple.VoiceMemos",
            "com.superduper.superwhisper",
            "com.example.unknownapp",
        ]
        for bundleID in excluded {
            XCTAssertNil(
                MeetingContextDetector.canonicalCallAppBundleID(forMicProcessBundleID: bundleID),
                "Expected \(bundleID) to be excluded from mic-based call detection"
            )
        }
    }

    func testDetectMeetingFromActiveMicProcessesIsAskOnlyAndPrefersNativeCallApps() {
        let aircOnly = MeetingContextDetector.detectMeetingFromActiveMicProcesses(
            ["com.aircbrowser.Airc.helper", "tv.tella.Tella", "com.granola.app.helper"],
            calendarHints: []
        )
        XCTAssertEqual(aircOnly?.app.bundleID, "com.aircbrowser.airc")
        XCTAssertEqual(aircOnly?.app.name, "Airc Call")
        XCTAssertEqual(aircOnly?.autoStartEligible, false)
        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(aircOnly!))

        let telegramOnly = MeetingContextDetector.detectMeetingFromActiveMicProcesses(
            ["ru.keepcoder.Telegram"],
            calendarHints: []
        )
        XCTAssertEqual(telegramOnly?.app.bundleID, "ru.keepcoder.telegram")
        XCTAssertEqual(telegramOnly?.app.name, "Telegram Call")
        XCTAssertEqual(telegramOnly?.autoStartEligible, false)
        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(telegramOnly!))

        // Native call app takes precedence over generic browser when both hold the mic.
        let both = MeetingContextDetector.detectMeetingFromActiveMicProcesses(
            ["com.aircbrowser.Airc.helper", "com.microsoft.teams2.modulehost"],
            calendarHints: []
        )
        XCTAssertEqual(both?.app.bundleID, "com.microsoft.teams2")
        XCTAssertEqual(both?.app.name, "Teams")
        XCTAssertEqual(both?.autoStartEligible, false)

        // Even with a matching scheduled Teams calendar event + conferencing URL,
        // per-process mic fallback must remain strictly ask-only (never auto-start).
        let now = Date(timeIntervalSince1970: 1_000)
        let teamsHint = MeetingCalendarHint(
            id: "teams-event-1",
            title: "Weekly Teams Sync",
            startDate: now.addingTimeInterval(-60),
            endDate: now.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://teams.microsoft.com/l/meetup-join/123",
            searchableText: "weekly teams sync https://teams.microsoft.com/l/meetup-join/123"
        )
        let teamsMicFallback = MeetingContextDetector.detectMeetingFromActiveMicProcesses(
            ["com.microsoft.teams2.modulehost"],
            calendarHints: [teamsHint]
        )
        XCTAssertEqual(teamsMicFallback?.app.bundleID, "com.microsoft.teams2")
        XCTAssertEqual(teamsMicFallback?.calendarHint?.id, "teams-event-1")
        XCTAssertEqual(teamsMicFallback?.isMicOnlyFallback, true)
        XCTAssertEqual(teamsMicFallback?.autoStartEligible, false)
        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(teamsMicFallback!))
        XCTAssertFalse(
            MeetingContextDetector.shouldStartMarkedAutoRecord(
                teamsMicFallback!,
                hasRuntimeMeetingSignal: true,
                now: now
            )
        )

        // Excluded apps alone never trigger a meeting prompt.
        XCTAssertNil(
            MeetingContextDetector.detectMeetingFromActiveMicProcesses(
                ["tv.tella.Tella", "pl.maketheweb.cleanshotx", "com.granola.app.helper", "com.resonance.resonant.dev"],
                calendarHints: []
            )
        )
    }

    func testLifecycleSignalKeepsActiveWhileTrackedAppHoldsMicAndEndsWhenReleased() {
        let aircMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.aircbrowser.airc", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )

        // User switched to another tab in Airc (not a Meet URL), but Airc helper still holds the mic.
        var otherTab = ContextExtractor.Context()
        otherTab.appName = "Airc"
        otherTab.bundleId = "com.aircbrowser.airc"
        otherTab.windowTitle = "GitHub"
        otherTab.browserURL = "https://github.com/resonantcom/parakeet-swift"

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: otherTab,
                expected: aircMeeting,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true
            ),
            .active(aircMeeting)
        )

        // Once Airc releases the mic on that non-Meet tab, lifecycle reports a weak end signal.
        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: otherTab,
                expected: aircMeeting,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )

        // Explicit "You left the meeting" page still reports strong end even if mic hasn't dropped yet.
        var endedTab = ContextExtractor.Context()
        endedTab.appName = "Airc"
        endedTab.bundleId = "com.aircbrowser.airc"
        endedTab.windowTitle = "You left the meeting"
        endedTab.browserURL = "https://meet.google.com/landing"

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: endedTab,
                expected: aircMeeting,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true
            ),
            .strongEndSignal
        )

        // Background mic-only native call stays active while holding mic, then emits weakEndSignal on release.
        let micOnlyTelegram = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "ru.keepcoder.telegram", name: "Telegram Call"),
            windowTitle: nil,
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false,
            isMicOnlyFallback: true
        )
        var idleTelegram = ContextExtractor.Context()
        idleTelegram.appName = "Telegram"
        idleTelegram.bundleId = "ru.keepcoder.Telegram"
        idleTelegram.windowTitle = "Saved Messages"

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: idleTelegram,
                expected: micOnlyTelegram,
                isFrontmostApp: false,
                isTrackedAppHoldingMic: true
            ),
            .active(micOnlyTelegram)
        )
        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: idleTelegram,
                expected: micOnlyTelegram,
                isFrontmostApp: false,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )
    }

    func testIsBundleIDHoldingMicrophoneMatchesHelperBundleIDs() {
        XCTAssertTrue(
            MeetingContextDetector.isBundleIDHoldingMicrophone(
                "com.aircbrowser.airc",
                activeMicProcessBundleIDs: ["com.aircbrowser.Airc.helper"]
            )
        )
        XCTAssertTrue(
            MeetingContextDetector.isBundleIDHoldingMicrophone(
                "com.microsoft.teams2",
                activeMicProcessBundleIDs: ["com.microsoft.teams2.modulehost"]
            )
        )
        XCTAssertFalse(
            MeetingContextDetector.isBundleIDHoldingMicrophone(
                "com.aircbrowser.airc",
                activeMicProcessBundleIDs: ["tv.tella.Tella"]
            )
        )
    }

    func testMicOnlyFallbackPreservedAcrossNotificationRoundTripAndCalendarRebind() {
        let now = Date(timeIntervalSince1970: 2_000)
        let telegramMicOnly = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "ru.keepcoder.telegram", name: "Telegram Call"),
            windowTitle: nil,
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false,
            isMicOnlyFallback: true
        )

        let userInfo = MeetingPromptNotifier.notificationUserInfo(for: telegramMicOnly)
        let decoded = MeetingPromptNotifier.detectedMeeting(from: userInfo)
        XCTAssertEqual(decoded?.app.bundleID, "ru.keepcoder.telegram")
        XCTAssertEqual(decoded?.isMicOnlyFallback, true)

        var idleBackgroundTelegram = ContextExtractor.Context()
        idleBackgroundTelegram.appName = "Telegram"
        idleBackgroundTelegram.bundleId = "ru.keepcoder.Telegram"
        idleBackgroundTelegram.windowTitle = "Chats"

        // Accepted notification meeting still ends cleanly when Telegram releases the mic in background.
        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: idleBackgroundTelegram,
                expected: decoded!,
                isFrontmostApp: false,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )

        // Non-mic-only meeting round-trips with isMicOnlyFallback == false.
        let standardMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Google Meet"),
            windowTitle: "Standup",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        let decodedStandard = MeetingPromptNotifier.detectedMeeting(
            from: MeetingPromptNotifier.notificationUserInfo(for: standardMeet)
        )
        XCTAssertEqual(decodedStandard?.isMicOnlyFallback, false)

        // Calendar rebind preserves isMicOnlyFallback, keeps auto-start disabled, and preserves weakEndSignal.
        let calendarHint = MeetingCalendarHint(
            id: "cal-rebind-1",
            title: "Telegram Check-in",
            startDate: now.addingTimeInterval(-60),
            endDate: now.addingTimeInterval(1_800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            searchableText: "telegram check-in https://meet.google.com/abc-defg-hij"
        )
        let rebound = decoded!.replacingCalendarHint(calendarHint)
        XCTAssertEqual(rebound.isMicOnlyFallback, true)
        XCTAssertEqual(rebound.calendarHint?.id, "cal-rebind-1")
        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(rebound))
        XCTAssertFalse(
            MeetingContextDetector.shouldStartMarkedAutoRecord(
                rebound,
                hasRuntimeMeetingSignal: true,
                now: now
            )
        )
        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: idleBackgroundTelegram,
                expected: rebound,
                isFrontmostApp: false,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )
    }

    func testDifferentBrowserMeetingInFrontTabDoesNotHijackTrackedCall() {
        let roomA = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.aircbrowser.airc", name: "Google Meet"),
            windowTitle: "Meet - aaa-bbbb-ccc",
            browserURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarHint: nil,
            autoStartEligible: true
        )

        var roomBContext = ContextExtractor.Context()
        roomBContext.appName = "Airc"
        roomBContext.bundleId = "com.aircbrowser.airc"
        roomBContext.windowTitle = "Meet - xxx-yyyy-zzz"
        roomBContext.browserURL = "https://meet.google.com/xxx-yyyy-zzz"

        // Switching to a different Meet room must not report `.active(roomB)`.
        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: roomBContext,
                expected: roomA,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )

        // If Room A tab is closed and only Room B is open, tab inspection confirms Room A closed
        // even while Airc holds the mic for Room B.
        let closedMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Meet - xxx-yyyy-zzz",
                    browserURL: "https://meet.google.com/xxx-yyyy-zzz"
                )
            ],
            appName: "Airc",
            bundleID: "com.aircbrowser.airc",
            expected: roomA
        )
        XCTAssertEqual(closedMatch, .expectedTabClosed)
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: roomBContext,
                expected: roomA,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: closedMatch
            ),
            .weakEndSignal
        )

        // If Room A is still open in a background tab while Room B is frontmost, keep tracking Room A.
        let backgroundMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Meet - xxx-yyyy-zzz",
                    browserURL: "https://meet.google.com/xxx-yyyy-zzz"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Meet - aaa-bbbb-ccc",
                    browserURL: "https://meet.google.com/aaa-bbbb-ccc"
                ),
            ],
            appName: "Airc",
            bundleID: "com.aircbrowser.airc",
            expected: roomA
        )
        guard case .activeMeeting(let matchedRoomA) = backgroundMatch else {
            return XCTFail("Expected background Room A tab to match, got \(backgroundMatch)")
        }
        XCTAssertEqual(matchedRoomA.browserURL, "https://meet.google.com/aaa-bbbb-ccc")
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: roomBContext,
                expected: roomA,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: backgroundMatch
            ),
            .active(matchedRoomA)
        )
    }

    func testBackgroundBrowserMessagingCallStaysActiveWhileTabAndMicPersist() {
        let discordCall = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Discord Call"),
            windowTitle: "Discord | #standup",
            browserURL: "https://discord.com/channels/123/456",
            calendarHint: nil,
            autoStartEligible: true
        )

        var docsContext = ContextExtractor.Context()
        docsContext.appName = "Google Chrome"
        docsContext.bundleId = "com.google.chrome"
        docsContext.windowTitle = "Notes - Google Docs"
        docsContext.browserURL = "https://docs.google.com/document/d/123"

        // Background Discord tab for the tracked channel lacks AX controls, so tab matching
        // returns expectedTabStillOpenWithoutCallUI.
        let openMessagingTab = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Notes - Google Docs",
                    browserURL: "https://docs.google.com/document/d/123"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Discord | #standup",
                    browserURL: "https://discord.com/channels/123/456"
                ),
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: discordCall
        )
        XCTAssertEqual(openMessagingTab, .expectedTabStillOpenWithoutCallUI)

        // While Chrome holds the mic, the background Discord call stays active.
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: docsContext,
                expected: discordCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: openMessagingTab
            ),
            .active(discordCall)
        )

        // Once Chrome releases the mic, even if the idle Discord tab stays open, lifecycle reports weakEndSignal.
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: docsContext,
                expected: discordCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false,
                browserTabMatch: openMessagingTab
            ),
            .weakEndSignal
        )

        // An unrelated idle Discord channel tab must not keep a closed Discord channel call alive
        // even if another tab holds Chrome's mic.
        let differentChannelTab = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Mic Test",
                    browserURL: "https://mictests.com/"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Discord | #general",
                    browserURL: "https://discord.com/channels/123/789"
                ),
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: discordCall
        )
        XCTAssertEqual(differentChannelTab, .expectedTabClosed)
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: docsContext,
                expected: discordCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: differentChannelTab
            ),
            .weakEndSignal
        )

        // Switching to a Google Meet tab after closing Discord must not hijack the tracked Discord call.
        var meetTab = ContextExtractor.Context()
        meetTab.appName = "Google Chrome"
        meetTab.bundleId = "com.google.chrome"
        meetTab.windowTitle = "Meet - abc-defg-hij"
        meetTab.browserURL = "https://meet.google.com/abc-defg-hij"

        let closedDiscordWithMeetOpen = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Meet - abc-defg-hij",
                    browserURL: "https://meet.google.com/abc-defg-hij"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: discordCall
        )
        XCTAssertEqual(closedDiscordWithMeetOpen, .expectedTabClosed)
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: meetTab,
                expected: discordCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: closedDiscordWithMeetOpen
            ),
            .weakEndSignal
        )
    }

    func testUnrelatedGoogleMeetLandingTabDoesNotStopLiveZoomWebCall() {
        let zoomWebCall = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Zoom"),
            windowTitle: "Zoom Meeting",
            browserURL: "https://us02web.zoom.us/wc/join/123456789",
            calendarHint: nil,
            autoStartEligible: true
        )

        var meetLandingTab = ContextExtractor.Context()
        meetLandingTab.appName = "Google Chrome"
        meetLandingTab.bundleId = "com.google.chrome"
        meetLandingTab.windowTitle = "You left the meeting - Google Meet"
        meetLandingTab.browserURL = "https://meet.google.com/landing"

        // Unrelated Meet /landing page must not emit strongEndSignal for a tracked Zoom call.
        XCTAssertNotEqual(
            MeetingContextDetector.lifecycleSignal(
                for: meetLandingTab,
                expected: zoomWebCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true
            ),
            .strongEndSignal
        )

        // With the Zoom tab still open in the background, lifecycle stays active.
        let zoomTabMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "You left the meeting - Google Meet",
                    browserURL: "https://meet.google.com/landing"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Zoom Meeting",
                    browserURL: "https://us02web.zoom.us/wc/join/123456789"
                ),
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: zoomWebCall
        )
        guard case .activeMeeting(let matchedZoom) = zoomTabMatch else {
            return XCTFail("Expected background Zoom tab to match, got \(zoomTabMatch)")
        }
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: meetLandingTab,
                expected: zoomWebCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: zoomTabMatch
            ),
            .active(matchedZoom)
        )
    }

    func testExplicitForegroundEndScreenOverridesDuplicateBackgroundTab() {
        let meetCall = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.aircbrowser.airc", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )

        var endedForeground = ContextExtractor.Context()
        endedForeground.appName = "Airc"
        endedForeground.bundleId = "com.aircbrowser.airc"
        endedForeground.windowTitle = "You left the meeting"
        endedForeground.browserURL = "https://meet.google.com/landing"

        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: endedForeground,
                expected: meetCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: .activeMeeting(meetCall)
            ),
            .strongEndSignal
        )

        // Opening meet.google.com/landing ("Google Meet", no end text) in a second tab while
        // the original room is still open AND holding the mic must keep the live call active.
        var genericLandingTab = ContextExtractor.Context()
        genericLandingTab.appName = "Airc"
        genericLandingTab.bundleId = "com.aircbrowser.airc"
        genericLandingTab.windowTitle = "Google Meet"
        genericLandingTab.browserURL = "https://meet.google.com/landing"

        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: genericLandingTab,
                expected: meetCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: .activeMeeting(meetCall)
            ),
            .active(meetCall)
        )

        // Opening meet.google.com/landing with Automation off (.unreadable) while Chrome still holds
        // the mic must also keep the live Meet recording active until the mic is released.
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: genericLandingTab,
                expected: meetCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: .unreadable
            ),
            .active(meetCall)
        )
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: genericLandingTab,
                expected: meetCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false,
                browserTabMatch: .unreadable
            ),
            .strongEndSignal
        )

        // Once the browser releases the mic (or the original room tab closes), /landing emits strongEndSignal.
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: genericLandingTab,
                expected: meetCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false,
                browserTabMatch: .activeMeeting(meetCall)
            ),
            .strongEndSignal
        )
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: genericLandingTab,
                expected: meetCall,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: .expectedTabClosed
            ),
            .strongEndSignal
        )
    }

    func testEndedBackgroundSlackHuddleAndDifferentTelegramWebChatsDoNotStayActive() {
        let slackHuddle = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Slack Huddle"),
            windowTitle: "Huddle - #engineering - Slack",
            browserURL: "https://app.slack.com/client/T123/C456",
            calendarHint: nil,
            autoStartEligible: true
        )

        // A background Slack tab titled "Huddle ended" must be treated as closed, not active,
        // and must not be detected as an active meeting during initial discovery either.
        var endedSlackContext = ContextExtractor.Context()
        endedSlackContext.appName = "Google Chrome"
        endedSlackContext.bundleId = "com.google.chrome"
        endedSlackContext.windowTitle = "Huddle ended"
        endedSlackContext.browserURL = "https://app.slack.com/client/T123/C456"
        XCTAssertNil(MeetingContextDetector.detectMeeting(from: endedSlackContext))

        let endedHuddleMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Huddle ended",
                    browserURL: "https://app.slack.com/client/T123/C456"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: slackHuddle
        )
        XCTAssertEqual(endedHuddleMatch, .expectedTabClosed)

        // An ended Slack huddle in another channel (C789) must not stop a live huddle in C456.
        var endedOtherChannelSlack = ContextExtractor.Context()
        endedOtherChannelSlack.appName = "Google Chrome"
        endedOtherChannelSlack.bundleId = "com.google.chrome"
        endedOtherChannelSlack.windowTitle = "Huddle ended"
        endedOtherChannelSlack.browserURL = "https://app.slack.com/client/T123/C789"

        let liveC456Tab = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Huddle ended",
                    browserURL: "https://app.slack.com/client/T123/C789"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Slack - #engineering",
                    browserURL: "https://app.slack.com/client/T123/C456"
                ),
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: slackHuddle
        )
        XCTAssertEqual(liveC456Tab, .expectedTabStillOpenWithoutCallUI)
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: endedOtherChannelSlack,
                expected: slackHuddle,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: liveC456Tab
            ),
            .active(slackHuddle)
        )

        // Query-identified Zoho rooms (meetingId=111 vs meetingId=222) must compare as distinct calls,
        // while incidental tracking params (&utm_source=calendar) on the same room must still match.
        let zohoRoom111 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Zoho Meeting"),
            windowTitle: "Zoho Meeting",
            browserURL: "https://meeting.zoho.com/join?meetingId=111",
            calendarHint: nil,
            autoStartEligible: true
        )
        let zohoRoom222 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Zoho Meeting"),
            windowTitle: "Zoho Meeting",
            browserURL: "https://meeting.zoho.com/join?meetingId=222",
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertNotEqual(zohoRoom111.promptSuppressionKey, zohoRoom222.promptSuppressionKey)
        XCTAssertNotEqual(zohoRoom111.promptSignature, zohoRoom222.promptSignature)
        var zohoRoom222Context = ContextExtractor.Context()
        zohoRoom222Context.appName = "Google Chrome"
        zohoRoom222Context.bundleId = "com.google.chrome"
        zohoRoom222Context.windowTitle = "Zoho Meeting"
        zohoRoom222Context.browserURL = "https://meeting.zoho.com/join?meetingId=222"

        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: zohoRoom222Context,
                expected: zohoRoom111,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )

        let zohoSameRoomWithUTM = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Zoho Meeting",
                    browserURL: "https://meeting.zoho.com/join?meetingId=111&utm_source=calendar"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: zohoRoom111
        )
        guard case .activeMeeting = zohoSameRoomWithUTM else {
            return XCTFail("Expected Zoho room 111 with incidental utm_source to stay matched, got \(zohoSameRoomWithUTM)")
        }

        // Zoho rooms identified by ?key=abc vs ?key=def must compare as distinct calls,
        // while incidental params like &utm_keyword=calendar must not split the same room.
        let zohoKeyABC = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Zoho Meeting"),
            windowTitle: "Zoho Meeting",
            browserURL: "https://meeting.zoho.com/meeting/join?key=abc",
            calendarHint: nil,
            autoStartEligible: true
        )
        var zohoKeyDEFContext = ContextExtractor.Context()
        zohoKeyDEFContext.appName = "Google Chrome"
        zohoKeyDEFContext.bundleId = "com.google.chrome"
        zohoKeyDEFContext.windowTitle = "Zoho Meeting"
        zohoKeyDEFContext.browserURL = "https://meeting.zoho.com/meeting/join?key=def"
        XCTAssertEqual(
            MeetingContextDetector.lifecycleSignal(
                for: zohoKeyDEFContext,
                expected: zohoKeyABC,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )
        let zohoKeyWithUTMKeyword = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Zoho Meeting",
                    browserURL: "https://meeting.zoho.com/meeting/join?key=abc&utm_keyword=calendar"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: zohoKeyABC
        )
        guard case .activeMeeting = zohoKeyWithUTMKeyword else {
            return XCTFail("Expected Zoho key=abc with utm_keyword to stay matched, got \(zohoKeyWithUTMKeyword)")
        }

        // An ordinary Slack channel named #disconnect with no call UI must not trigger Slack Huddle detection.
        var slackDisconnectChannel = ContextExtractor.Context()
        slackDisconnectChannel.appName = "Google Chrome"
        slackDisconnectChannel.bundleId = "com.google.chrome"
        slackDisconnectChannel.windowTitle = "disconnect | Engineering | Slack"
        slackDisconnectChannel.browserURL = "https://app.slack.com/client/T123/C456"
        XCTAssertNil(MeetingContextDetector.detectMeeting(from: slackDisconnectChannel))

        // An unreadable foreground URL titled "Meeting ended" must not emit strongEndSignal
        // for a live background Google Meet call whose tab is open and holding the mic.
        let liveMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        var unreadableEndedTitleTab = ContextExtractor.Context()
        unreadableEndedTitleTab.appName = "Google Chrome"
        unreadableEndedTitleTab.bundleId = "com.google.chrome"
        unreadableEndedTitleTab.windowTitle = "Meeting ended"
        unreadableEndedTitleTab.browserURL = ""
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: unreadableEndedTitleTab,
                expected: liveMeet,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: .activeMeeting(liveMeet)
            ),
            .active(liveMeet)
        )

        // Slack channel scrollback containing an older "Huddle ended" message alongside live
        // huddle controls ("Leave huddle", "Unmute") OR two call controls ("Camera", "Share screen")
        // must both detect as active AND stay active during lifecycle checks.
        var liveSlackWithHistory = ContextExtractor.Context()
        liveSlackWithHistory.appName = "Google Chrome"
        liveSlackWithHistory.bundleId = "com.google.chrome"
        liveSlackWithHistory.windowTitle = "general | Slack"
        liveSlackWithHistory.browserURL = "https://app.slack.com/client/T123/C456"
        liveSlackWithHistory.visibleTextSnippets = ["Huddle ended", "Leave huddle", "Unmute"]
        XCTAssertEqual(MeetingContextDetector.detectMeeting(from: liveSlackWithHistory)?.app.name, "Slack Huddle")

        var liveSlackTwoControls = ContextExtractor.Context()
        liveSlackTwoControls.appName = "Google Chrome"
        liveSlackTwoControls.bundleId = "com.google.chrome"
        liveSlackTwoControls.windowTitle = "general | Slack"
        liveSlackTwoControls.browserURL = "https://app.slack.com/client/T123/C456"
        liveSlackTwoControls.visibleTextSnippets = ["Huddle ended", "Camera", "Share screen"]
        XCTAssertEqual(MeetingContextDetector.detectMeeting(from: liveSlackTwoControls)?.app.name, "Slack Huddle")
        if case .active = MeetingContextDetector.resolveLifecycleSignal(
            for: liveSlackTwoControls,
            expected: slackHuddle,
            isFrontmostApp: true,
            isTrackedAppHoldingMic: true
        ) {
            // Expected active
        } else {
            XCTFail("Expected live Slack huddle with Camera + Share screen controls to remain active")
        }

        // Prose chat text alongside "Huddle ended" (including "I had to leave huddle early" or
        // short sentences "Camera broke" / "Microphone failed") must NOT count as live AX buttons.
        for proseSnippets in [
            ["Huddle ended", "My microphone and camera were off"],
            ["Huddle ended", "I had to leave huddle early"],
            ["Huddle ended", "Camera broke", "Microphone failed"],
        ] {
            var endedSlackWithProse = ContextExtractor.Context()
            endedSlackWithProse.appName = "Google Chrome"
            endedSlackWithProse.bundleId = "com.google.chrome"
            endedSlackWithProse.windowTitle = "general | Slack"
            endedSlackWithProse.browserURL = "https://app.slack.com/client/T123/C456"
            endedSlackWithProse.visibleTextSnippets = proseSnippets
            XCTAssertNil(MeetingContextDetector.detectMeeting(from: endedSlackWithProse))
            XCTAssertEqual(
                MeetingContextDetector.resolveLifecycleSignal(
                    for: endedSlackWithProse,
                    expected: slackHuddle,
                    isFrontmostApp: true,
                    isTrackedAppHoldingMic: false
                ),
                .strongEndSignal
            )
        }

        // Joining a Zoom meeting in the browser redirects /j/<id> -> /wc/join/<id>; both must share
        // the same lifecycle identity AND prompt suppression/signature keys so "Not now" is preserved.
        let zoomJoinInvite = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Zoom"),
            windowTitle: "Zoom",
            browserURL: "https://us02web.zoom.us/j/12345678901",
            calendarHint: nil,
            autoStartEligible: true
        )
        let zoomWebClientMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Zoom"),
            windowTitle: "Zoom Web Client",
            browserURL: "https://us02web.zoom.us/wc/join/12345678901",
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertEqual(zoomJoinInvite.promptSuppressionKey, zoomWebClientMeeting.promptSuppressionKey)
        XCTAssertEqual(zoomJoinInvite.promptSignature, zoomWebClientMeeting.promptSignature)
        let zoomSameMeetingWebClient = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Zoom Web Client",
                    browserURL: "https://us02web.zoom.us/wc/join/12345678901"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: zoomJoinInvite
        )
        guard case .activeMeeting = zoomSameMeetingWebClient else {
            return XCTFail("Expected Zoom /wc/join/12345678901 to match /j/12345678901, got \(zoomSameMeetingWebClient)")
        }
        let zoomDifferentMeeting = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Zoom Web Client",
                    browserURL: "https://us02web.zoom.us/wc/join/99999999999"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: zoomJoinInvite
        )
        XCTAssertEqual(zoomDifferentMeeting, .expectedTabClosed)

        // "Huddle ended — disconnected" must NOT match the "disconnect" control button via substring.
        var disconnectedSlack = ContextExtractor.Context()
        disconnectedSlack.appName = "Google Chrome"
        disconnectedSlack.bundleId = "com.google.chrome"
        disconnectedSlack.windowTitle = "Huddle ended — disconnected"
        disconnectedSlack.browserURL = "https://app.slack.com/client/T123/C456"
        XCTAssertNil(MeetingContextDetector.detectMeeting(from: disconnectedSlack))
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: disconnectedSlack,
                expected: slackHuddle,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false
            ),
            .strongEndSignal
        )

        // An unrelated tab titled "Meeting ended" must not terminate a mic-only browser recording
        // while the browser still holds the mic.
        let micOnlyChrome = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Chrome Call"),
            windowTitle: nil,
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false,
            isMicOnlyFallback: true
        )
        var unrelatedEndedTitleTab = ContextExtractor.Context()
        unrelatedEndedTitleTab.appName = "Google Chrome"
        unrelatedEndedTitleTab.bundleId = "com.google.chrome"
        unrelatedEndedTitleTab.windowTitle = "Meeting ended"
        unrelatedEndedTitleTab.browserURL = "https://mail.google.com/mail/u/0/#inbox"

        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: unrelatedEndedTitleTab,
                expected: micOnlyChrome,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true
            ),
            .active(micOnlyChrome)
        )
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: unrelatedEndedTitleTab,
                expected: micOnlyChrome,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: false
            ),
            .weakEndSignal
        )

        // Opening an unrelated Google Meet pre-join tab must not hijack a mic-only browser recording.
        var unrelatedMeetPreJoin = ContextExtractor.Context()
        unrelatedMeetPreJoin.appName = "Google Chrome"
        unrelatedMeetPreJoin.bundleId = "com.google.chrome"
        unrelatedMeetPreJoin.windowTitle = "Meet - abc-defg-hij"
        unrelatedMeetPreJoin.browserURL = "https://meet.google.com/abc-defg-hij"
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: unrelatedMeetPreJoin,
                expected: micOnlyChrome,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true
            ),
            .active(micOnlyChrome)
        )

        // A partially readable browser tab list (one tab has nil browserURL) must return .unreadable
        // so browser mic ownership still keeps a live Google Meet call active.
        let partialTabListMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Inbox - Gmail",
                    browserURL: "https://mail.google.com/mail/u/0/#inbox"
                ),
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Google Meet",
                    browserURL: nil
                ),
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: liveMeet
        )
        XCTAssertEqual(partialTabListMatch, .unreadable)
        var mailTab = ContextExtractor.Context()
        mailTab.appName = "Google Chrome"
        mailTab.bundleId = "com.google.chrome"
        mailTab.windowTitle = "Inbox - Gmail"
        mailTab.browserURL = "https://mail.google.com/mail/u/0/#inbox"
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: mailTab,
                expected: liveMeet,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: partialTabListMatch
            ),
            .active(liveMeet)
        )

        // When AppleScript reports an unreadable-tab sentinel alongside a readable mail tab,
        // allTabSnapshot marks hadUnreadableTabs = true and lifecycle returns .unreadable instead
        // of falsely treating the live room as closed.
        var generatedAllTabsScript: String?
        let snapshotWithError = BrowserAutomationSupport.allTabSnapshot(
            bundleId: "com.google.chrome",
            allowUserPrompt: true
        ) { script in
            generatedAllTabsScript = script
            return "Inbox - Gmail\u{1F}https://mail.google.com/mail/u/0/#inbox\n\(BrowserAutomationSupport.unreadableTabSentinel)"
        }
        XCTAssertTrue(generatedAllTabsScript?.contains("if (not tabReadError)") == true)
        XCTAssertTrue(generatedAllTabsScript?.contains(BrowserAutomationSupport.unreadableTabSentinel) == true)
        XCTAssertTrue(snapshotWithError.hadUnreadableTabs)
        XCTAssertEqual(snapshotWithError.tabs.count, 1)
        let matchWithError = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: snapshotWithError.tabs,
            hadUnreadableTabs: snapshotWithError.hadUnreadableTabs,
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: liveMeet
        )
        XCTAssertEqual(matchWithError, .unreadable)
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: mailTab,
                expected: liveMeet,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: matchWithError
            ),
            .active(liveMeet)
        )

        // A readable Chrome internal tab (chrome://newtab/), a local file:// tab, and a web
        // recorder tab containing LF (\n), \u{2028}, or U+001F in its title must NOT mark
        // the snapshot unreadable or fabricate https://file:// URLs.
        let snapshotWithNewTab = BrowserAutomationSupport.allTabSnapshot(
            bundleId: "com.google.chrome",
            allowUserPrompt: true
        ) { _ in
            [
                "New Tab\u{1F}chrome://newtab/",
                "Report\u{1F}file:///tmp/report.html",
                "Voice\n\u{2028}\u{1F}Recorder\u{1F}https://recorder.example.com/",
            ].joined(separator: "\n")
        }
        XCTAssertFalse(snapshotWithNewTab.hadUnreadableTabs)
        XCTAssertEqual(snapshotWithNewTab.readableTabCount, 3)
        XCTAssertEqual(snapshotWithNewTab.tabs.count, 1)
        XCTAssertEqual(snapshotWithNewTab.tabs[0].browserURL, "https://recorder.example.com/")

        // Google Chat space IDs are case-sensitive in fragments (#chat/space/AAAAAbCdEfg vs AAAAAbCdefg).
        let googleChatSpaceA = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Google Chat Call"),
            windowTitle: "Google Chat",
            browserURL: "https://chat.google.com/u/0/#chat/space/AAAAAbCdEfg",
            calendarHint: nil,
            autoStartEligible: true
        )
        let googleChatSpaceBMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Google Chat",
                    browserURL: "https://chat.google.com/u/0/#chat/space/AAAAAbCdefg"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: googleChatSpaceA
        )
        XCTAssertEqual(googleChatSpaceBMatch, .expectedTabClosed)
        let closedWithNewTabMatch = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: snapshotWithNewTab.tabs,
            readableTabCount: snapshotWithNewTab.readableTabCount,
            hadUnreadableTabs: snapshotWithNewTab.hadUnreadableTabs,
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: liveMeet
        )
        XCTAssertEqual(closedWithNewTabMatch, .expectedTabClosed)
        var recorderTab = ContextExtractor.Context()
        recorderTab.appName = "Google Chrome"
        recorderTab.bundleId = "com.google.chrome"
        recorderTab.windowTitle = "Voice Recorder"
        recorderTab.browserURL = "https://recorder.example.com/"
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: recorderTab,
                expected: liveMeet,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: closedWithNewTabMatch
            ),
            .weakEndSignal
        )

        // Telegram Web chats are distinguished by URL fragment (#-100111 vs #-100222).
        let telegramCall = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Telegram Call"),
            windowTitle: "Telegram Web",
            browserURL: "https://web.telegram.org/k/#-100111",
            calendarHint: nil,
            autoStartEligible: true
        )

        let sameTelegramChat = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Telegram Web",
                    browserURL: "https://web.telegram.org/k/#-100111"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: telegramCall
        )
        XCTAssertEqual(sameTelegramChat, .expectedTabStillOpenWithoutCallUI)

        let differentTelegramChat = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: [
                BrowserAutomationSupport.TabContext(
                    windowTitle: "Telegram Web",
                    browserURL: "https://web.telegram.org/k/#-100222"
                )
            ],
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: telegramCall
        )
        XCTAssertEqual(differentTelegramChat, .expectedTabClosed)
    }

    func testBrowserTabScanDeadlineMarksSnapshotIncompleteAndKeepsMeetingUnreadable() throws {
        var generatedScript: String?
        let snapshot = BrowserAutomationSupport.allTabSnapshot(
            bundleId: "com.google.chrome",
            allowUserPrompt: true
        ) { script in
            generatedScript = script
            return "Docs - Example\u{1F}https://docs.example.com/guide\n\(BrowserAutomationSupport.unreadableTabSentinel)"
        }

        let script = try XCTUnwrap(generatedScript)
        XCTAssertFalse(script.contains("if (current date) >= deadlineDate then exit repeat"))
        let normalizedScript = script
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        let expectedDeadlineBlock = """
        if (current date) >= deadlineDate then
        set end of tabContexts to "\(BrowserAutomationSupport.unreadableTabSentinel)"
        exit repeat
        end if
        """
        XCTAssertEqual(normalizedScript.components(separatedBy: expectedDeadlineBlock).count - 1, 2)

        XCTAssertEqual(snapshot.tabs.count, 1)
        XCTAssertTrue(snapshot.hadUnreadableTabs)

        let liveMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Google Meet"),
            windowTitle: "Meet - abc-defg-hij",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        let match = MeetingContextDetector.matchBrowserTabsForLifecycle(
            tabContexts: snapshot.tabs,
            hadUnreadableTabs: snapshot.hadUnreadableTabs,
            appName: "Google Chrome",
            bundleID: "com.google.chrome",
            expected: liveMeet
        )
        XCTAssertEqual(match, .unreadable)

        var unrelatedTab = ContextExtractor.Context()
        unrelatedTab.appName = "Google Chrome"
        unrelatedTab.bundleId = "com.google.chrome"
        unrelatedTab.windowTitle = "Docs - Example"
        unrelatedTab.browserURL = "https://docs.example.com/guide"
        XCTAssertEqual(
            MeetingContextDetector.resolveLifecycleSignal(
                for: unrelatedTab,
                expected: liveMeet,
                isFrontmostApp: true,
                isTrackedAppHoldingMic: true,
                browserTabMatch: match
            ),
            .active(liveMeet)
        )
    }

    @MainActor
    func testReleasingPrimaryMicOwnerFailsOverCurrentMeetingToRemainingCallApp() async {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(
            initialActive: false,
            initialProcesses: ["com.microsoft.teams2.modulehost", "com.google.Chrome.helper"]
        )
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        defer { detector.stop() }

        var promptedBundleIDs: [String] = []
        detector.onMeetingDetected = { meeting in
            promptedBundleIDs.append(meeting.app.bundleID)
        }

        detector.start()
        let pickedTeams = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting?.app.bundleID == "com.microsoft.teams2"
        }
        XCTAssertTrue(pickedTeams, "Expected Teams to take initial mic-only fallback precedence")
        XCTAssertEqual(detector.currentMeeting?.isMicOnlyFallback, true)

        // Teams releases mic while Chrome continues holding mic; detector must fail over to Chrome.
        audioSource.emitProcesses(["com.google.Chrome.helper"])
        let failedOverToChrome = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting?.app.bundleID == "com.google.chrome"
        }
        XCTAssertTrue(failedOverToChrome, "Expected currentMeeting to fail over to Chrome after Teams releases mic")
        XCTAssertEqual(detector.currentMeeting?.isMicOnlyFallback, true)
        XCTAssertTrue(promptedBundleIDs.contains("com.google.chrome"))
    }

    @MainActor
    func testActivatingResonantDoesNotEraseNotNowDismissalForActiveMicOnlyCall() async {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = false
        settings.meetingAutoStartEnabled = true
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(
            initialActive: false,
            initialProcesses: ["ru.keepcoder.Telegram"]
        )
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        defer { detector.stop() }

        var promptCount = 0
        detector.onMeetingDetected = { _ in
            promptCount += 1
        }

        detector.start()
        let detectedTelegram = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting?.app.bundleID == "ru.keepcoder.telegram"
        }
        XCTAssertTrue(detectedTelegram)
        let telegramMeeting = detector.currentMeeting!
        XCTAssertEqual(promptCount, 0, "No prompt yet so repromptCooldown cannot mask a cleared dismissal")

        // User dismisses the prompt, then activates Resonant (current process) while Telegram still holds mic.
        detector.recordPromptDismissal(for: telegramMeeting)
        settings.meetingJoinPromptEnabled = true
        await detector.evaluate(NSRunningApplication.current)

        XCTAssertEqual(detector.currentMeeting?.app.bundleID, "ru.keepcoder.telegram")
        await detector.reevaluateDetection()
        XCTAssertEqual(promptCount, 0, "Activating Resonant must not erase Not now dismissal for active mic-only call")

        // Once Telegram actually releases the mic, currentMeeting and dismissal both clear so a future call prompts.
        audioSource.emitProcesses([])
        let cleared = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting == nil
        }
        XCTAssertTrue(cleared)

        audioSource.emitProcesses(["ru.keepcoder.Telegram"])
        let repromptedOnNextCall = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            promptCount == 1
        }
        XCTAssertTrue(repromptedOnNextCall, "A new Telegram call after mic release should prompt again")
    }

    func testYouLeftTheMeetingDoesNotDetectAsActiveMeeting() {
        var context = ContextExtractor.Context()
        context.appName = "Google Chrome"
        context.bundleId = "com.google.Chrome"
        context.windowTitle = "Meet - abc-defg-hij"
        context.browserURL = "https://meet.google.com/abc-defg-hij"
        context.visibleTextSnippets = ["You left the meeting", "Rejoin", "Return to home screen"]

        XCTAssertNil(MeetingContextDetector.detectMeeting(from: context))
    }

    @MainActor
    func testRecordedMeetingRejoinClearsSignatureCooldownWhilePreservingExplicitDismissal() async throws {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(
            initialActive: false,
            initialProcesses: ["ru.keepcoder.Telegram"]
        )
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        defer { detector.stop() }

        var promptCount = 0
        detector.onMeetingDetected = { _ in
            promptCount += 1
        }

        detector.start()
        let firstPrompted = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            promptCount == 1 && detector.currentMeeting != nil
        }
        XCTAssertTrue(firstPrompted)

        // Simulate recording starting for the detected meeting, then leaving & rejoining the call within the 15m window.
        detector.markMeetingRecorded(for: detector.currentMeeting)
        audioSource.emitProcesses([])
        let dropped = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting == nil
        }
        XCTAssertTrue(dropped)

        audioSource.emitProcesses(["ru.keepcoder.Telegram"])
        let secondPrompted = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            promptCount == 2
        }
        XCTAssertTrue(secondPrompted, "Rejoining a previously recorded call must bypass the 15-minute prompt cooldown")

        // Explicit "Not now" dismissal must stay suppressed even if clearPromptCooldown() runs.
        let rejoinedMeeting = try XCTUnwrap(detector.currentMeeting)
        detector.recordPromptDismissal(for: rejoinedMeeting)
        detector.clearPromptCooldown()
        audioSource.emitProcesses(["ru.keepcoder.Telegram"])
        await detector.reevaluateDetection()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(promptCount, 2, "Explicit Not now dismissal must remain suppressed after clearPromptCooldown")
    }

    @MainActor
    func testOnDetectedMeetingClearedIgnoresSelfFocusAndFiresWhenCallLeaves() async throws {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(
            initialActive: false,
            initialProcesses: ["ru.keepcoder.Telegram"]
        )
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        defer { detector.stop() }

        var clearedCount = 0
        detector.onDetectedMeetingCleared = {
            clearedCount += 1
        }

        detector.start()
        let detected = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting != nil
        }
        XCTAssertTrue(detected)
        XCTAssertEqual(clearedCount, 0)

        await detector.evaluate(NSRunningApplication.current)
        XCTAssertEqual(clearedCount, 0, "Focusing Resonant itself must not fire onDetectedMeetingCleared")

        audioSource.emitProcesses([])
        let cleared = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting == nil && clearedCount == 1
        }
        XCTAssertTrue(cleared, "onDetectedMeetingCleared must fire once the detected call leaves")
    }

    @MainActor
    private func waitUntil(
        timeoutNanoseconds: UInt64,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testDetectMeetingMarksPreJoinLobbyAndDisablesAutoStart() {
        var lobbyContext = ContextExtractor.Context()
        lobbyContext.appName = "Google Chrome"
        lobbyContext.bundleId = "com.google.Chrome"
        lobbyContext.windowTitle = "Meet - abc-defg-hij"
        lobbyContext.browserURL = "https://meet.google.com/abc-defg-hij"
        lobbyContext.visibleTextSnippets = ["Ready to join?", "Ask to join"]

        let lobbyMeeting = MeetingContextDetector.detectMeeting(from: lobbyContext)
        XCTAssertTrue(lobbyMeeting?.isPreJoinLobby == true)
        XCTAssertTrue(lobbyMeeting?.autoStartEligible == false)
        if let lobbyMeeting {
            XCTAssertFalse(MeetingContextDetector.shouldAutoStart(lobbyMeeting))
        } else {
            XCTFail("Expected lobby meeting detection")
        }

        var liveContext = lobbyContext
        liveContext.visibleTextSnippets = ["Leave call", "Mute", "Participants (3)"]
        let liveMeeting = MeetingContextDetector.detectMeeting(from: liveContext)
        XCTAssertTrue(liveMeeting?.isPreJoinLobby == false)
        XCTAssertTrue(liveMeeting?.autoStartEligible == true)
        if let liveMeeting {
            XCTAssertTrue(MeetingContextDetector.shouldAutoStart(liveMeeting))
        } else {
            XCTFail("Expected live meeting detection")
        }
    }

    func testShouldAutoStartPrecedenceForLiveCalendarOnlyAndLobbyMeetings() {
        let liveMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertTrue(MeetingContextDetector.shouldAutoStart(liveMeet))

        let calendarPlaceholder = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: MeetingContextDetector.calendarOnlyBundleID, name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/abc-defg-hij",
            calendarHint: MeetingCalendarHint(
                id: "evt-1",
                title: "Weekly sync",
                startDate: Date(),
                endDate: Date().addingTimeInterval(1800),
                conferencingURL: "https://meet.google.com/abc-defg-hij",
                calendarName: "Work",
                searchableText: "weekly sync google meet"
            ),
            autoStartEligible: true
        )
        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(calendarPlaceholder))

        let preJoin = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Zoom Meeting",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false,
            isPreJoinLobby: true
        )
        XCTAssertFalse(MeetingContextDetector.shouldAutoStart(preJoin))
    }

    func testActiveSpeakerParserExtractsParticipantCountAndCallSurface() {
        let aloneCandidates = [
            MeetingActiveSpeakerParser.AXTextCandidate(
                role: "AXButton",
                title: "Leave call",
                value: nil,
                description: nil,
                help: nil
            ),
            MeetingActiveSpeakerParser.AXTextCandidate(
                role: "AXStaticText",
                title: "Participants (1)",
                value: nil,
                description: nil,
                help: nil
            ),
        ]
        let count = MeetingActiveSpeakerParser.extractParticipantCount(from: aloneCandidates)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(
            MeetingActiveSpeakerParser.classifyCallSurface(from: aloneCandidates, participantCount: count),
            .aloneInCall
        )

        let liveCandidates = [
            MeetingActiveSpeakerParser.AXTextCandidate(
                role: "AXButton",
                title: "Mute",
                value: nil,
                description: nil,
                help: nil
            ),
            MeetingActiveSpeakerParser.AXTextCandidate(
                role: "AXStaticText",
                title: "3 participants",
                value: nil,
                description: nil,
                help: nil
            ),
        ]
        let liveCount = MeetingActiveSpeakerParser.extractParticipantCount(from: liveCandidates)
        XCTAssertEqual(liveCount, 3)
        XCTAssertEqual(
            MeetingActiveSpeakerParser.classifyCallSurface(from: liveCandidates, participantCount: liveCount),
            .inCall
        )

        let postCallCandidates = [
            MeetingActiveSpeakerParser.AXTextCandidate(
                role: "AXStaticText",
                title: "You left the meeting",
                value: nil,
                description: nil,
                help: nil
            ),
        ]
        XCTAssertEqual(
            MeetingActiveSpeakerParser.classifyCallSurface(from: postCallCandidates, participantCount: nil),
            .postCall
        )
    }

    func testDetectorReportsRecentAudioDeviceSwitchFromAudioSource() {
        let settings = SettingsManager.shared
        let audioSource = MockMeetingAudioSignalSource()
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )

        let switchAt = Date(timeIntervalSince1970: 10_000)
        XCTAssertFalse(detector.hadRecentAudioDeviceSwitch(within: 8, now: switchAt))

        audioSource.setTopologyChangeAt(switchAt)
        XCTAssertTrue(detector.hadRecentAudioDeviceSwitch(within: 8, now: switchAt.addingTimeInterval(5)))
        XCTAssertFalse(detector.hadRecentAudioDeviceSwitch(within: 8, now: switchAt.addingTimeInterval(10)))
    }

    func testBestCalendarHintDisambiguatesBackToBackCallsAndRejectsConflictingRooms() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        let earlyMeetHint = MeetingCalendarHint(
            id: "evt-1000",
            title: "10am Google Meet",
            startDate: now.addingTimeInterval(-1800),
            endDate: now.addingTimeInterval(-10),
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            searchableText: "10am google meet"
        )
        let nextMeetHint = MeetingCalendarHint(
            id: "evt-1030",
            title: "10:30 Google Meet",
            startDate: now.addingTimeInterval(-10),
            endDate: now.addingTimeInterval(1800),
            conferencingURL: "https://meet.google.com/xyz-uvwx-rst",
            searchableText: "10:30 google meet"
        )
        let detectedNextMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Meet - xyz-uvwx-rst",
            browserURL: "https://meet.google.com/xyz-uvwx-rst",
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertEqual(
            MeetingContextDetector.bestCalendarHint(
                for: detectedNextMeet,
                hints: [earlyMeetHint, nextMeetHint],
                now: now
            )?.id,
            "evt-1030"
        )

        // Different Meet room URL on same host must not match the earlier calendar event.
        let unscheduledMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Meet - qrs-tuvw-xyz",
            browserURL: "https://meet.google.com/qrs-tuvw-xyz",
            calendarHint: nil,
            autoStartEligible: true
        )
        let activeEarlyHint = MeetingCalendarHint(
            id: "evt-1000-active",
            title: "Google Meet Call",
            startDate: now.addingTimeInterval(-300),
            endDate: now.addingTimeInterval(1500),
            conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
            searchableText: "google meet call"
        )
        XCTAssertNil(
            MeetingContextDetector.bestCalendarHint(
                for: unscheduledMeet,
                hints: [activeEarlyHint],
                now: now
            )
        )

        // Back-to-back native Zoom calls without room URLs break ties by uncompleted & closest start.
        let earlyZoom = MeetingCalendarHint(
            id: "zoom-a",
            title: "Zoom Sync A",
            startDate: now.addingTimeInterval(-1800),
            endDate: now.addingTimeInterval(120),
            conferencingURL: nil,
            searchableText: "zoom sync a"
        )
        let nextZoom = MeetingCalendarHint(
            id: "zoom-b",
            title: "Zoom Sync B",
            startDate: now.addingTimeInterval(15),
            endDate: now.addingTimeInterval(1800),
            conferencingURL: nil,
            searchableText: "zoom sync b"
        )
        let genericZoom = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Zoom Meeting",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertEqual(
            MeetingContextDetector.bestCalendarHint(
                for: genericZoom,
                hints: [earlyZoom, nextZoom],
                now: now,
                completedEventIDs: ["zoom-a"]
            )?.id,
            "zoom-b"
        )
    }

    func testIsSameCallDetectsConflictingRoomURLsAndDistinctNativeTitles() {
        let meetA = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/aaa-bbbb-ccc",
            calendarHint: MeetingCalendarHint(
                id: "same-evt",
                title: "Weekly sync",
                startDate: Date(),
                endDate: Date().addingTimeInterval(1800),
                conferencingURL: "https://meet.google.com/aaa-bbbb-ccc",
                searchableText: "weekly sync google meet"
            ),
            autoStartEligible: true
        )
        let meetB = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Weekly sync",
            browserURL: "https://meet.google.com/xyz-uvwx-rst",
            calendarHint: meetA.calendarHint,
            autoStartEligible: true
        )
        XCTAssertFalse(meetA.isSameCall(as: meetB))

        let teamsA = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.microsoft.teams2", name: "Microsoft Teams"),
            windowTitle: "Design Review | Microsoft Teams",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        let teamsB = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.microsoft.teams2", name: "Microsoft Teams"),
            windowTitle: "1:1 Sync | Microsoft Teams",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        let teamsGeneric = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.microsoft.teams2", name: "Microsoft Teams"),
            windowTitle: "Microsoft Teams",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertFalse(teamsA.isSameCall(as: teamsB))
        XCTAssertTrue(teamsA.isSameCall(as: teamsGeneric))
    }

    @MainActor
    func testWindowTitleTicksAndAlternatingSignalsDoNotSpamCallNotifications() async {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(
            initialActive: false,
            initialProcesses: []
        )
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        defer { detector.stop() }

        var promptCount = 0
        detector.onMeetingDetected = { _ in
            promptCount += 1
        }
        detector.start()

        // Ticking window titles every second on a browser messaging call (no room URL) must prompt once.
        for second in 1...5 {
            var whatsappContext = ContextExtractor.Context()
            whatsappContext.appName = "Google Chrome"
            whatsappContext.bundleId = "com.google.Chrome"
            whatsappContext.windowTitle = "WhatsApp (00:0\(second))"
            whatsappContext.browserURL = "https://web.whatsapp.com/"
            whatsappContext.visibleTextSnippets = ["Alex", "Mute", "End call"]
            await detector.evaluateExtractedContext(whatsappContext)
        }
        XCTAssertEqual(promptCount, 1, "Ticking call timer in window title must not re-prompt every second")

        // Same Chrome bundle holding mic fallback after switching to an unrelated tab must not prompt a second time.
        audioSource.emitProcesses(["com.google.Chrome.helper"])
        try? await Task.sleep(for: .milliseconds(100))
        var gmailContext = ContextExtractor.Context()
        gmailContext.appName = "Google Chrome"
        gmailContext.bundleId = "com.google.Chrome"
        gmailContext.windowTitle = "Inbox"
        gmailContext.browserURL = "https://mail.google.com/mail/u/0/#inbox"
        await detector.evaluateExtractedContext(gmailContext)
        XCTAssertEqual(promptCount, 1, "Fallback mic sighting for already-prompted browser call must stay suppressed")

        // Switching back to WhatsApp tab or dismissing and switching apps must not clear dismissal or spam.
        let activeMeeting = try? XCTUnwrap(detector.currentMeeting)
        if let activeMeeting {
            detector.recordPromptDismissal(for: activeMeeting)
        }
        await detector.evaluateExtractedContext(gmailContext)
        var whatsappTick6 = ContextExtractor.Context()
        whatsappTick6.appName = "Google Chrome"
        whatsappTick6.bundleId = "com.google.Chrome"
        whatsappTick6.windowTitle = "WhatsApp (00:06)"
        whatsappTick6.browserURL = "https://web.whatsapp.com/"
        whatsappTick6.visibleTextSnippets = ["Alex", "Mute", "End call"]
        await detector.evaluateExtractedContext(whatsappTick6)
        XCTAssertEqual(promptCount, 1, "Dismissal and cooldown must persist across tab switches")
    }

    func testPromptSignatureIgnoresVolatileWindowTitleInNativeAndMessagingCalls() {
        let zoom1 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Zoom Meeting 00:01",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        let zoom2 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Zoom Meeting 00:02 - Alex speaking",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertEqual(zoom1.promptSignature, zoom2.promptSignature)

        let slack1 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Slack Huddle"),
            windowTitle: "Huddle - #eng (00:10)",
            browserURL: "https://app.slack.com/client/T1/C1",
            calendarHint: nil,
            autoStartEligible: true
        )
        let slack2 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.chrome", name: "Slack Huddle"),
            windowTitle: "Huddle - #eng (00:11)",
            browserURL: "https://app.slack.com/client/T1/C1",
            calendarHint: nil,
            autoStartEligible: true
        )
        XCTAssertEqual(slack1.promptSignature, slack2.promptSignature)
    }

    @MainActor
    func testAlternatingAppsAndDismissedGoogleMeetSuppressesMicFallback() async throws {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(
            initialActive: false,
            initialProcesses: ["com.google.Chrome.helper"]
        )
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        defer { detector.stop() }

        var promptCount = 0
        detector.onMeetingDetected = { _ in
            promptCount += 1
        }
        detector.start()

        var meetContext = ContextExtractor.Context()
        meetContext.appName = "Google Chrome"
        meetContext.bundleId = "com.google.Chrome"
        meetContext.windowTitle = "Weekly Sync"
        meetContext.browserURL = "https://meet.google.com/abc-defg-hij"
        await detector.evaluateExtractedContext(meetContext)
        XCTAssertEqual(promptCount, 1)

        // Dismiss the Meet prompt, then allow mic-only fallback to run as user switches to another tab.
        let dismissedMeet = try XCTUnwrap(detector.currentMeeting)
        detector.recordPromptDismissal(for: dismissedMeet)

        try? await Task.sleep(for: .milliseconds(100))
        var docsContext = ContextExtractor.Context()
        docsContext.appName = "Google Chrome"
        docsContext.bundleId = "com.google.Chrome"
        docsContext.windowTitle = "Notes"
        docsContext.browserURL = "https://docs.google.com/document/d/123"
        await detector.evaluateExtractedContext(docsContext)
        XCTAssertEqual(promptCount, 1, "Dismissing Meet URL must also suppress Chrome mic-only fallback while mic is held")
    }

    @MainActor
    func testBackToBackCalendarEventsSharingRoomURLAreNotCrossSuppressed() async {
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: SettingsManager.shared,
            audioSignalSource: MockMeetingAudioSignalSource(),
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        var promptedEventIDs: [String?] = []
        detector.onMeetingDetected = { meeting in
            promptedEventIDs.append(meeting.calendarHint?.id)
        }

        let now = Date(timeIntervalSince1970: 20_000)
        let roomURL = "https://zoom.us/j/555666777"
        let event1 = MeetingCalendarHint(
            id: "evt-1",
            title: "1:1 with Alex",
            startDate: now,
            endDate: now.addingTimeInterval(1800),
            conferencingURL: roomURL,
            searchableText: "1:1 with alex"
        )
        let event2 = MeetingCalendarHint(
            id: "evt-2",
            title: "1:1 with Sam",
            startDate: now.addingTimeInterval(1800),
            endDate: now.addingTimeInterval(3600),
            conferencingURL: roomURL,
            searchableText: "1:1 with sam"
        )
        let meeting1 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Zoom Meeting",
            browserURL: roomURL,
            calendarHint: event1,
            autoStartEligible: true
        )
        let meeting2 = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Zoom Meeting",
            browserURL: roomURL,
            calendarHint: event2,
            autoStartEligible: true
        )
        let bareRoomSighting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Zoom"),
            windowTitle: "Zoom",
            browserURL: roomURL,
            calendarHint: nil,
            autoStartEligible: true
        )

        detector.recordPromptDismissal(for: meeting1, now: now)
        await detector.deliverPromptIfNeeded(for: bareRoomSighting, now: now.addingTimeInterval(30))
        XCTAssertTrue(promptedEventIDs.isEmpty, "Bare URL sighting belonging to dismissed event 1 stays suppressed")

        await detector.deliverPromptIfNeeded(for: meeting2, now: now.addingTimeInterval(60))
        XCTAssertEqual(promptedEventIDs, ["evt-2"], "Distinct calendar event 2 sharing the same Zoom room URL must still prompt")

        await detector.deliverPromptIfNeeded(for: meeting2, now: now.addingTimeInterval(90))
        XCTAssertEqual(promptedEventIDs, ["evt-2"], "Event 2 stays on its own cooldown after prompting")
    }

    @MainActor
    func testMicOnlyFallbackCooldownExpiresAfterMicrophoneReleaseForSubsequentMeetCall() async throws {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(initialActive: true, initialProcesses: [])
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 80_000_000
        )
        defer { detector.stop() }

        var promptedURLs: [String?] = []
        detector.onMeetingDetected = { meeting in
            promptedURLs.append(meeting.browserURL)
        }
        detector.start()

        // 1. Chrome holds the microphone with no recognizable meeting tab -> mic-only fallback prompts.
        audioSource.emitProcesses(["com.google.Chrome.helper"])
        let firstPrompted = await waitUntil(timeoutNanoseconds: 1_500_000_000) {
            promptedURLs.count == 1
        }
        XCTAssertTrue(firstPrompted)
        XCTAssertEqual(detector.currentMeeting?.isMicOnlyFallback, true)

        // 2. Chrome releases the microphone -> fallback-derived bundle cooldown must clear.
        audioSource.emitProcesses([])
        let cleared = await waitUntil(timeoutNanoseconds: 1_000_000_000) {
            detector.currentMeeting == nil
        }
        XCTAssertTrue(cleared)

        // 3. Shortly after, Chrome starts a real Google Meet call holding the mic -> must prompt!
        audioSource.emitProcesses(["com.google.Chrome.helper"])
        var meetContext = ContextExtractor.Context()
        meetContext.appName = "Google Chrome"
        meetContext.bundleId = "com.google.Chrome"
        meetContext.windowTitle = "Sprint Review"
        meetContext.browserURL = "https://meet.google.com/new-room-xyz"
        await detector.evaluateExtractedContext(meetContext)
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(promptedURLs.count, 2)
        XCTAssertEqual(promptedURLs.last ?? nil, "https://meet.google.com/new-room-xyz")

        // 4. Releasing the mic after a real Meet room must STILL preserve that room's stable URL cooldown.
        audioSource.emitProcesses([])
        try? await Task.sleep(for: .milliseconds(50))
        await detector.evaluateExtractedContext(meetContext)
        XCTAssertEqual(promptedURLs.count, 2)
    }

    @MainActor
    func testNativeCallWithoutURLOrCalendarRepromptsAfterMicrophoneRelease() async {
        let settings = SettingsManager.shared
        let previousRecording = settings.meetingRecordingEnabled
        let previousPrompt = settings.meetingJoinPromptEnabled
        let previousAutoStart = settings.meetingAutoStartEnabled
        let previousCalendar = settings.meetingUseCalendarHints
        defer {
            settings.meetingRecordingEnabled = previousRecording
            settings.meetingJoinPromptEnabled = previousPrompt
            settings.meetingAutoStartEnabled = previousAutoStart
            settings.meetingUseCalendarHints = previousCalendar
        }
        settings.meetingRecordingEnabled = true
        settings.meetingJoinPromptEnabled = true
        settings.meetingAutoStartEnabled = false
        settings.meetingUseCalendarHints = false

        let audioSource = MockMeetingAudioSignalSource(initialActive: false, initialProcesses: [])
        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: settings,
            audioSignalSource: audioSource,
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 5_000_000_000
        )
        defer { detector.stop() }

        var promptCount = 0
        detector.onMeetingDetected = { _ in
            promptCount += 1
        }
        detector.start()

        let nativeZoomCall = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            windowTitle: "Weekly sync",
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: true
        )

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        audioSource.emitProcesses(["us.zoom.xos"])
        try? await Task.sleep(for: .milliseconds(50))
        await detector.deliverPromptIfNeeded(for: nativeZoomCall, now: now)
        XCTAssertEqual(promptCount, 1)

        await detector.deliverPromptIfNeeded(for: nativeZoomCall, now: now.addingTimeInterval(60))
        XCTAssertEqual(promptCount, 1, "Same native call holding mic stays on cooldown")

        audioSource.emitProcesses([])
        try? await Task.sleep(for: .milliseconds(80))
        audioSource.emitProcesses(["us.zoom.xos"])
        try? await Task.sleep(for: .milliseconds(50))
        await detector.deliverPromptIfNeeded(for: nativeZoomCall, now: now.addingTimeInterval(180))
        XCTAssertEqual(promptCount, 2, "Second native Zoom call after mic release must prompt immediately")
    }

    @MainActor
    func testCalendarOnlyDismissalAndCooldownAssociateBrowserBundleAgainstMicFallback() async {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let roomURL = "https://meet.google.com/cal-room-1"
        let hint = MeetingCalendarHint(
            id: "evt-cal-1",
            title: "Design Review",
            startDate: now,
            endDate: now.addingTimeInterval(3600),
            conferencingURL: roomURL,
            calendarName: "Work",
            searchableText: "design review"
        )
        let calendarOnlyMeeting = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: MeetingContextDetector.calendarOnlyBundleID, name: "Google Meet"),
            windowTitle: "Design Review",
            browserURL: roomURL,
            calendarHint: hint,
            autoStartEligible: false
        )
        let chromeMeet = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Chrome"),
            windowTitle: "Meet - cal-room-1",
            browserURL: roomURL,
            calendarHint: nil,
            autoStartEligible: true
        )
        let chromeMicFallback = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Chrome"),
            windowTitle: nil,
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false,
            isMicOnlyFallback: true
        )

        // Part A: Dismissal on calendar-only placeholder -> visible Meet -> unreadable Docs mic fallback.
        let dismissalDetector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: SettingsManager.shared,
            audioSignalSource: MockMeetingAudioSignalSource(),
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        var dismissalPrompts = 0
        dismissalDetector.onMeetingDetected = { _ in dismissalPrompts += 1 }
        dismissalDetector.recordPromptDismissal(for: calendarOnlyMeeting, now: now)
        await dismissalDetector.deliverPromptIfNeeded(for: chromeMeet, now: now.addingTimeInterval(30))
        await dismissalDetector.deliverPromptIfNeeded(for: chromeMicFallback, now: now.addingTimeInterval(60))
        XCTAssertEqual(dismissalPrompts, 0, "Dismissed calendar call associated with Chrome must stay suppressed across unreadable Docs fallback")

        // Part B: Cooldown on calendar-only placeholder -> visible Meet -> unreadable Docs mic fallback.
        let cooldownDetector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: SettingsManager.shared,
            audioSignalSource: MockMeetingAudioSignalSource(),
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        var cooldownPrompts = 0
        cooldownDetector.onMeetingDetected = { _ in cooldownPrompts += 1 }
        await cooldownDetector.deliverPromptIfNeeded(for: calendarOnlyMeeting, now: now)
        await cooldownDetector.deliverPromptIfNeeded(for: chromeMeet, now: now.addingTimeInterval(30))
        await cooldownDetector.deliverPromptIfNeeded(for: chromeMicFallback, now: now.addingTimeInterval(60))
        XCTAssertEqual(cooldownPrompts, 1, "Prompted calendar call associated with Chrome must keep unreadable Docs fallback on cooldown")
    }

    func testDismissingRecurringCalendarOccurrenceDoesNotSuppressSiblingOccurrence() async {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        // Occurrence A ends at t0 + 30m and is dismissed at t0 + 5m, so its suppression
        // deadline is max(t0 + 20m, t0 + 40m) = t0 + 40m. Check overlapping Occurrence B at t0 + 35m.
        let tB = t0.addingTimeInterval(35 * 60)
        let sharedURL = "https://meet.google.com/rec-sync-abc"
        let hintA = MeetingCalendarHint(
            id: "ev-recurring",
            title: "Daily Standup",
            startDate: t0,
            endDate: t0.addingTimeInterval(30 * 60),
            conferencingURL: sharedURL,
            searchableText: "daily standup"
        )
        let hintB = MeetingCalendarHint(
            id: "ev-recurring",
            title: "Daily Standup",
            startDate: tB,
            endDate: tB.addingTimeInterval(30 * 60),
            conferencingURL: sharedURL,
            searchableText: "daily standup"
        )
        let occACal = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: MeetingContextDetector.calendarOnlyBundleID, name: "Scheduled meeting"),
            windowTitle: "Daily Standup",
            browserURL: sharedURL,
            calendarHint: hintA,
            autoStartEligible: false
        )
        let occBCal = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: MeetingContextDetector.calendarOnlyBundleID, name: "Scheduled meeting"),
            windowTitle: "Daily Standup",
            browserURL: sharedURL,
            calendarHint: hintB,
            autoStartEligible: false
        )
        let occBChrome = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Meet - rec-sync-abc",
            browserURL: sharedURL,
            calendarHint: hintB,
            autoStartEligible: true
        )

        let detector = MeetingContextDetector(
            contextExtractor: ContextExtractor(),
            settingsManager: SettingsManager.shared,
            audioSignalSource: MockMeetingAudioSignalSource(),
            cameraSignalSource: MockMeetingCameraSignalSource(),
            calendarHintSource: EmptyMeetingCalendarHintSource(),
            runningApplications: { .init(applications: [], frontmostBundleID: nil) },
            audioDetectionDebounceNanoseconds: 10_000_000
        )
        var prompts = 0
        detector.onMeetingDetected = { _ in prompts += 1 }

        // Dismiss Occurrence A at t0 + 5m (suppression active through t0 + 40m, overlapping Occurrence B at t0 + 35m).
        detector.recordPromptDismissal(for: occACal, now: t0.addingTimeInterval(5 * 60))

        XCTAssertTrue(detector.shouldSuppressDismissedPrompt(for: occACal, now: tB))
        XCTAssertFalse(detector.shouldSuppressDismissedPrompt(for: occBCal, now: tB))
        XCTAssertFalse(detector.shouldSuppressDismissedPrompt(for: occBChrome, now: tB))

        await detector.deliverPromptIfNeeded(for: occBChrome, now: tB)
        XCTAssertEqual(prompts, 1)

        XCTAssertFalse(AppState.shouldCancelInFlightAutomaticStart(
            isRecording: false,
            isStartingSession: true,
            startOrigin: .automatic,
            recordingOriginOverride: nil,
            isDismissed: detector.shouldSuppressDismissedPrompt(for: occBChrome, now: tB)
        ))
    }

    private final class MockMeetingAudioSignalSource: MeetingAudioSignalSource, @unchecked Sendable {
        private let lock = NSLock()
        private var active: Bool
        private var processes: [String]
        private var topologyChangeAt: Date?
        private let signalContinuation: AsyncStream<Bool>.Continuation
        private let processContinuation: AsyncStream<[String]>.Continuation

        let signals: AsyncStream<Bool>
        let activeProcessBundleIDSignals: AsyncStream<[String]>

        init(initialActive: Bool = false, initialProcesses: [String] = []) {
            self.active = initialActive
            self.processes = initialProcesses

            var sCont: AsyncStream<Bool>.Continuation!
            self.signals = AsyncStream { sCont = $0 }
            self.signalContinuation = sCont

            var pCont: AsyncStream<[String]>.Continuation!
            self.activeProcessBundleIDSignals = AsyncStream { pCont = $0 }
            self.processContinuation = pCont
        }

        func currentValue() -> Bool {
            lock.withLock { active }
        }

        func currentActiveProcessBundleIDs() -> [String] {
            lock.withLock { processes }
        }

        func lastDeviceTopologyChangeAt() -> Date? {
            lock.withLock { topologyChangeAt }
        }

        func setTopologyChangeAt(_ date: Date?) {
            lock.withLock { topologyChangeAt = date }
        }

        func emitProcesses(_ bundleIDs: [String]) {
            lock.withLock { processes = bundleIDs }
            processContinuation.yield(bundleIDs)
        }
    }

    private final class MockMeetingCameraSignalSource: MeetingCameraSignalSource, @unchecked Sendable {
        let signals: AsyncStream<Bool> = AsyncStream { _ in }
        func currentValue() -> Bool { false }
    }

    private final class EmptyMeetingCalendarHintSource: MeetingCalendarHintSource {
        var authorizationStatus: MeetingCalendarAuthorizationStatus { .notDetermined }
        func requestAuthorizationIfNeeded(userInitiated: Bool) async -> Bool { false }
        func activeMeetingHints(now: Date) async -> [MeetingCalendarHint] { [] }
        func calendarEvents(from startDate: Date, to endDate: Date) async -> [MeetingCalendarEvent] { [] }
    }

    private func makeCalendarEvent(
        startDate: Date,
        endDate: Date,
        conferencingURL: String?
    ) -> MeetingCalendarEvent {
        MeetingCalendarEvent(
            id: "event-123",
            title: "Customer call",
            startDate: startDate,
            endDate: endDate,
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: conferencingURL,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: false
        )
    }
}
