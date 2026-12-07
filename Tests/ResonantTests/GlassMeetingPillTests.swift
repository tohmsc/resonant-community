import XCTest
@testable import Resonant

@MainActor
final class GlassMeetingPillTests: XCTestCase {
    func testHostsMeetingIndicatorOnlyInGlassBottomPillAndScreenEdgeMode() {
        XCTAssertTrue(
            BottomDictationPillController.hostsMeetingIndicator(
                dictationStyle: .bottomPill,
                bottomPillLayout: .glass,
                meetingStyle: .screenEdge,
                notchHidden: false
            )
        )
        XCTAssertFalse(
            BottomDictationPillController.hostsMeetingIndicator(
                dictationStyle: .bottomPill,
                bottomPillLayout: .classic,
                meetingStyle: .screenEdge,
                notchHidden: false
            )
        )
        XCTAssertFalse(
            BottomDictationPillController.hostsMeetingIndicator(
                dictationStyle: .notch,
                bottomPillLayout: .glass,
                meetingStyle: .screenEdge,
                notchHidden: false
            )
        )
        XCTAssertFalse(
            BottomDictationPillController.hostsMeetingIndicator(
                dictationStyle: .bottomPill,
                bottomPillLayout: .glass,
                meetingStyle: .notch,
                notchHidden: false
            )
        )
        // Resolved notchHidden falls back to .screenEdge, so Glass pill hosts it then too.
        XCTAssertTrue(
            BottomDictationPillController.hostsMeetingIndicator(
                dictationStyle: .bottomPill,
                bottomPillLayout: .glass,
                meetingStyle: .notch,
                notchHidden: true
            )
        )
    }

    func testResolveMeetingStateCoversStartingRecordingWarningPausedAndError() {
        let starting = BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: true,
            phase: .starting,
            title: "Sync",
            errorMessage: nil,
            errorSubtype: nil,
            audioHealthMessage: nil,
            audioHealthSubtype: nil,
            isRecorderStarting: true,
            isRecorderRecording: false,
            isRecorderPaused: false,
            canRetryFailedMeeting: false
        )
        XCTAssertEqual(starting, .starting(title: "Sync"))
        XCTAssertEqual(starting?.isCapturing, true)
        XCTAssertEqual(starting?.showsTrailingStop, true)

        let recordingWithWarning = BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: true,
            phase: .recording,
            title: "Sync",
            errorMessage: nil,
            errorSubtype: nil,
            audioHealthMessage: "Not hearing the other side",
            audioHealthSubtype: .meetingSystemAudio,
            isRecorderStarting: false,
            isRecorderRecording: true,
            isRecorderPaused: true,
            canRetryFailedMeeting: false
        )
        XCTAssertEqual(
            recordingWithWarning,
            .recording(
                title: "Sync",
                isPaused: true,
                healthWarning: "Not hearing the other side",
                healthSubtype: .meetingSystemAudio
            )
        )
        XCTAssertEqual(recordingWithWarning?.isCapturing, true)
        XCTAssertEqual(recordingWithWarning?.showsTrailingStop, false)

        let savingState = BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: true,
            phase: .processing,
            title: "Sync",
            errorMessage: nil,
            errorSubtype: nil,
            audioHealthMessage: nil,
            audioHealthSubtype: nil,
            isRecorderStarting: false,
            isRecorderRecording: false,
            isRecorderPaused: false,
            canRetryFailedMeeting: false
        )
        XCTAssertEqual(savingState, .saving(title: "Sync"))
        XCTAssertEqual(savingState?.isCapturing, false)
        XCTAssertEqual(savingState?.showsTrailingStop, false)

        let savedState = BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: true,
            phase: .saved,
            title: "Sync",
            errorMessage: nil,
            errorSubtype: nil,
            audioHealthMessage: nil,
            audioHealthSubtype: nil,
            isRecorderStarting: false,
            isRecorderRecording: false,
            isRecorderPaused: false,
            canRetryFailedMeeting: false,
            lastSavedWordCount: 42,
            alreadyOpened: true
        )
        XCTAssertEqual(savedState, .saved(title: "Sync", wordCount: 42, alreadyOpened: true))
        XCTAssertEqual(savedState?.isCapturing, false)
        XCTAssertEqual(savedState?.showsTrailingStop, false)
        XCTAssertEqual(BottomDictationPill.meetingSavedLabel(wordCount: 42), "Meeting saved")
        XCTAssertEqual(BottomDictationPill.meetingSavedLabel(wordCount: 0), "No speech captured")

        let errorState = BottomDictationPillController.resolveMeetingState(
            hostsMeetingIndicator: true,
            phase: .error,
            title: "Sync",
            errorMessage: "Microphone isn't responding",
            errorSubtype: .microphone,
            audioHealthMessage: nil,
            audioHealthSubtype: nil,
            isRecorderStarting: false,
            isRecorderRecording: false,
            isRecorderPaused: false,
            canRetryFailedMeeting: true
        )
        XCTAssertEqual(
            errorState,
            .error(
                message: "Microphone isn't responding",
                subtype: .microphone,
                canRetry: true
            )
        )
        XCTAssertEqual(errorState?.isCapturing, false)
        XCTAssertEqual(errorState?.showsTrailingStop, false)

        // Returns nil when Glass pill does not host meetings.
        XCTAssertNil(
            BottomDictationPillController.resolveMeetingState(
                hostsMeetingIndicator: false,
                phase: .recording,
                title: "Sync",
                errorMessage: nil,
                errorSubtype: nil,
                audioHealthMessage: nil,
                audioHealthSubtype: nil,
                isRecorderStarting: false,
                isRecorderRecording: true,
                isRecorderPaused: false,
                canRetryFailedMeeting: false
            )
        )
    }

    func testShouldPresentShowsActiveMeetingBeforeDictationModelLoads() {
        XCTAssertTrue(
            BottomDictationPillController.shouldPresent(
                style: .bottomPill,
                state: .idle,
                showsLearningPrompt: false,
                isOverlayReadyForPresentation: false,
                hasModelDownloadState: false,
                hasActiveMeeting: true
            )
        )
        XCTAssertFalse(
            BottomDictationPillController.shouldPresent(
                style: .bottomPill,
                state: .idle,
                showsLearningPrompt: false,
                isOverlayReadyForPresentation: false,
                hasModelDownloadState: false,
                hasActiveMeeting: false
            )
        )
        XCTAssertFalse(
            BottomDictationPillController.shouldPresent(
                style: .notch,
                state: .idle,
                showsLearningPrompt: false,
                isOverlayReadyForPresentation: false,
                hasModelDownloadState: false,
                hasActiveMeeting: true
            )
        )
    }

    func testMenuGeometryTrailingOffsetShiftsMicMenuAwayFromStopButton() {
        let base = GlassPillMenuGeometry(
            zone: .mic,
            pillSize: CGSize(width: 210, height: 34),
            menuSize: CGSize(width: 233, height: 62)
        )
        let shifted = GlassPillMenuGeometry(
            zone: .mic,
            pillSize: CGSize(width: 210, height: 34),
            menuSize: CGSize(width: 233, height: 62),
            trailingOffset: GlassPillMetrics.disc + GlassPillMetrics.gap
        )
        let delta = GlassPillMetrics.disc + GlassPillMetrics.gap
        XCTAssertEqual(base.anchor.midX - shifted.anchor.midX, delta, accuracy: 0.01)
        XCTAssertEqual(base.menuRect.maxX - shifted.menuRect.maxX, delta, accuracy: 0.01)
    }

    func testDrawsGlassRowAndMenuScopeForMeetingAndDictationMorphing() {
        let meeting = GlassPillMeetingState.recording(
            title: "Call",
            isPaused: false,
            healthWarning: nil,
            healthSubtype: nil
        )
        XCTAssertTrue(BottomDictationPill.drawsGlassRow(layout: .glass, state: .idle, activity: nil, meetingState: meeting))
        XCTAssertFalse(BottomDictationPill.drawsGlassRow(layout: .classic, state: .idle, activity: nil, meetingState: meeting))

        XCTAssertEqual(
            BottomDictationPill.glassMenuScope(for: .idle, activity: nil, showsCard: false, meetingState: meeting),
            .meeting(.recording)
        )
        // Starting dictation mid-meeting switches menu scope back to dictation listening seamlessly.
        XCTAssertEqual(
            BottomDictationPill.glassMenuScope(
                for: .recording(mode: .dictation, level: 0, elapsed: 0),
                activity: nil,
                showsCard: false,
                meetingState: meeting
            ),
            .row(.listening)
        )
    }

    func testListeningFromResolveCoversOnlineCallRoomModeAndHealthWarnings() {
        let onlineCall = GlassPillListeningFrom.resolve(
            micName: "Shure MV7",
            captureMode: .onlineCall,
            systemDeviceName: "MacBook Pro Speakers",
            detectedAppName: "Zoom",
            healthSubtype: nil,
            hasHealthWarning: false
        )
        XCTAssertEqual(onlineCall.micLabel, "Shure MV7")
        XCTAssertEqual(onlineCall.micStatus, .active)
        XCTAssertEqual(onlineCall.systemLabel, "MacBook Pro Speakers")
        XCTAssertEqual(onlineCall.systemStatus, .active)

        let appFallback = GlassPillListeningFrom.resolve(
            micName: "   ",
            captureMode: .onlineCall,
            systemDeviceName: nil,
            detectedAppName: "Google Meet",
            healthSubtype: nil,
            hasHealthWarning: false
        )
        XCTAssertEqual(appFallback.micLabel, "System Default")
        XCTAssertEqual(appFallback.systemLabel, "System · Google Meet")
        XCTAssertEqual(appFallback.systemStatus, .active)

        let genericSystemFallback = GlassPillListeningFrom.resolve(
            micName: nil,
            captureMode: .onlineCall,
            systemDeviceName: nil,
            detectedAppName: nil,
            healthSubtype: nil,
            hasHealthWarning: false
        )
        XCTAssertEqual(genericSystemFallback.micLabel, "System Default")
        XCTAssertEqual(genericSystemFallback.systemLabel, "System audio")
        XCTAssertEqual(genericSystemFallback.systemStatus, .active)

        let roomMode = GlassPillListeningFrom.resolve(
            micName: "MacBook Pro Microphone",
            captureMode: .room,
            systemDeviceName: "MacBook Pro Speakers",
            detectedAppName: "Zoom",
            healthSubtype: nil,
            hasHealthWarning: false
        )
        XCTAssertEqual(roomMode.systemLabel, "Mic only (Room)")
        XCTAssertEqual(roomMode.systemStatus, .disabled)

        let micSilent = GlassPillListeningFrom.resolve(
            micName: "AirPods Pro",
            captureMode: .onlineCall,
            systemDeviceName: "AirPods Pro",
            detectedAppName: nil,
            healthSubtype: .microphone,
            hasHealthWarning: true
        )
        XCTAssertEqual(micSilent.micLabel, "Mic silent")
        XCTAssertEqual(micSilent.micStatus, .silentWarning)
        XCTAssertEqual(micSilent.systemStatus, .active)

        let systemSilent = GlassPillListeningFrom.resolve(
            micName: "AirPods Pro",
            captureMode: .onlineCall,
            systemDeviceName: "AirPods Pro",
            detectedAppName: "Zoom",
            healthSubtype: .meetingSystemAudio,
            hasHealthWarning: true
        )
        XCTAssertEqual(systemSilent.micStatus, .active)
        XCTAssertEqual(systemSilent.systemLabel, "Not heard")
        XCTAssertEqual(systemSilent.systemStatus, .silentWarning)
    }

    func testMeetingMicsMenuFitsInsidePillPanelAndGooHeadroom() {
        let listeningFrom = GlassPillListeningFrom.resolve(
            micName: "MacBook Pro Microphone",
            captureMode: .onlineCall,
            systemDeviceName: "AirPods Pro",
            detectedAppName: "Zoom",
            healthSubtype: nil,
            hasHealthWarning: false
        )
        let makeOption: (Int) -> MicSwitcherOption = { index in
            MicSwitcherOption(id: "mic-\(index)", name: "Microphone \(index)", isSelected: index == 0)
        }

        let zeroOptions = GlassPillMenuContent.meetingMics([], listeningFrom: listeningFrom)
        XCTAssertEqual(
            zeroOptions.size.height,
            2 * GlassPillMenuGeometry.padding + GlassPillMenuContent.listeningHeaderHeight,
            accuracy: 0.01
        )

        let threeOptions = GlassPillMenuContent.meetingMics((0..<3).map(makeOption), listeningFrom: listeningFrom)
        let sixOptions = GlassPillMenuContent.meetingMics((0..<6).map(makeOption), listeningFrom: listeningFrom)
        XCTAssertEqual(threeOptions.size, sixOptions.size)
        XCTAssertLessThanOrEqual(
            sixOptions.size.height + GlassPillMenuGeometry.gap,
            GlassPillGooShape.topMargin
        )
        XCTAssertLessThanOrEqual(
            sixOptions.size.height
                + GlassPillMenuGeometry.gap
                + GlassPillMetrics.height
                + BottomDictationPillController.shadowBottomPadding,
            BottomDictationPillController.panelSize.height
        )
    }

    func testMeetingQuickBarFitsMinimalHeightAndWidth() {
        let quickBar = GlassPillMenuContent.meetingQuickBar(isPaused: false, isNotesOpen: false)
        XCTAssertEqual(
            quickBar.size,
            CGSize(width: GlassPillMenuContent.quickBarWidth, height: GlassPillMetrics.height)
        )
        XCTAssertEqual(quickBar.size, CGSize(width: 200, height: 34))
        XCTAssertLessThanOrEqual(
            quickBar.size.height + GlassPillMenuGeometry.gap,
            GlassPillGooShape.topMargin
        )
        XCTAssertLessThanOrEqual(
            quickBar.size.height
                + GlassPillMenuGeometry.gap
                + GlassPillMetrics.height
                + BottomDictationPillController.shadowBottomPadding,
            BottomDictationPillController.panelSize.height
        )
    }

    func testFloatingNotesWindowPolicyClampsPinsPersistsAndResolvesMultiDisplay() {
        let screen = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let secondaryScreen = CGRect(x: 1400, y: 0, width: 1920, height: 1080)
        let defaultFrame = MeetingFloatingNotesWindowPolicy.defaultFrame(visibleScreen: screen)
        XCTAssertEqual(defaultFrame.size, MeetingFloatingNotesWindowPolicy.defaultSize)
        XCTAssertEqual(defaultFrame.minY, screen.minY + MeetingFloatingNotesWindowPolicy.bottomClearance, accuracy: 0.5)
        XCTAssertEqual(defaultFrame.maxX, screen.maxX - MeetingFloatingNotesWindowPolicy.edgeMargin, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(defaultFrame.minX, screen.minX)
        XCTAssertLessThanOrEqual(defaultFrame.maxX, screen.maxX)

        let clamped = MeetingFloatingNotesWindowPolicy.clampedFrame(
            CGRect(x: -400, y: 2000, width: 120, height: 90),
            visibleScreen: screen
        )
        XCTAssertEqual(clamped.minX, screen.minX)
        XCTAssertEqual(clamped.maxY, screen.maxY)
        XCTAssertEqual(clamped.width, MeetingFloatingNotesWindowPolicy.minSize.width)
        XCTAssertEqual(clamped.height, MeetingFloatingNotesWindowPolicy.minSize.height)

        let encoded = MeetingFloatingNotesWindowPolicy.encodeFrame(CGRect(x: 1620, y: 120, width: 320, height: 240))
        let decoded = MeetingFloatingNotesWindowPolicy.decodeFrame(encoded)
        XCTAssertEqual(decoded, CGRect(x: 1620, y: 120, width: 320, height: 240))
        XCTAssertNil(MeetingFloatingNotesWindowPolicy.decodeFrame("bad"))
        XCTAssertNil(MeetingFloatingNotesWindowPolicy.decodeFrame("10,20,0,100"))

        XCTAssertEqual(
            MeetingFloatingNotesWindowPolicy.targetScreenFrame(
                savedFrame: decoded,
                screens: [screen, secondaryScreen],
                fallbackScreen: screen
            ),
            secondaryScreen
        )
        XCTAssertEqual(
            MeetingFloatingNotesWindowPolicy.targetScreenFrame(
                savedFrame: nil,
                screens: [screen, secondaryScreen],
                fallbackScreen: screen
            ),
            screen
        )

        XCTAssertEqual(MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: true), .floating)
        XCTAssertEqual(MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: false), .normal)
        XCTAssertLessThan(
            MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: false).rawValue,
            MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: true).rawValue
        )
        XCTAssertLessThan(
            MeetingFloatingNotesWindowPolicy.windowLevel(isPinned: true).rawValue,
            NSWindow.Level.popUpMenu.rawValue
        )
        XCTAssertLessThan(
            NSWindow.Level.popUpMenu.rawValue,
            BottomDictationPillController.panelWindowLevel.rawValue
        )
    }

    func testFloatingNotesResolveTitlePrioritizesCustomThenCalendarThenDateFallback() {
        let fixedDate = Date(timeIntervalSince1970: 1_796_558_400) // Dec 2026
        let enUS = Locale(identifier: "en_US")

        let custom = MeetingFloatingNotesWindowPolicy.resolveTitle(
            suggestedTitle: "  Q3 Design Review\nNotes  ",
            calendarTitle: "Weekly Sync",
            startedAt: fixedDate,
            locale: enUS
        )
        XCTAssertEqual(custom.text, "Q3 Design Review Notes")
        XCTAssertFalse(custom.isDateFallback)

        let calendar = MeetingFloatingNotesWindowPolicy.resolveTitle(
            suggestedTitle: "   ",
            calendarTitle: "Product Sync",
            startedAt: fixedDate,
            locale: enUS
        )
        XCTAssertEqual(calendar.text, "Product Sync")
        XCTAssertFalse(calendar.isDateFallback)

        let fallback = MeetingFloatingNotesWindowPolicy.resolveTitle(
            suggestedTitle: nil,
            calendarTitle: "\n ",
            startedAt: fixedDate,
            locale: enUS
        )
        XCTAssertTrue(fallback.isDateFallback)
        XCTAssertFalse(fallback.text.isEmpty)
        // Date fallback must exclude year and clock time.
        XCTAssertFalse(fallback.text.contains("2026"))
        XCTAssertFalse(fallback.text.contains(":"))

        XCTAssertNil(MeetingFloatingNotesWindowPolicy.normalizeEditableTitle("  \n \t "))
        let overlong = String(repeating: "a", count: 100)
        XCTAssertEqual(MeetingFloatingNotesWindowPolicy.normalizeEditableTitle(overlong)?.count, 80)
    }

    func testFloatingNotesBulletEditorKeyboardAndPasteTransitions() {
        func apply(_ text: String, _ edit: FloatingNotesBulletEditor.Edit) -> String {
            (text as NSString).replacingCharacters(in: edit.replaceRange, with: edit.replacement)
        }

        // Typing space after `*` converts to `- `.
        let starEdit = FloatingNotesBulletEditor.editForSpaceAfterStar(
            in: "  *",
            selection: NSRange(location: 3, length: 0)
        )
        XCTAssertNotNil(starEdit)
        if let starEdit {
            XCTAssertEqual(apply("  *", starEdit), "  - ")
            XCTAssertEqual(starEdit.newSelection, NSRange(location: 4, length: 0))
        }

        // Return inside a non-empty bullet continues at the same level, splitting trailing text.
        let splitReturn = FloatingNotesBulletEditor.editForReturn(
            in: "  - hello world",
            selection: NSRange(location: 9, length: 0)
        )
        XCTAssertNotNil(splitReturn)
        if let splitReturn {
            XCTAssertEqual(apply("  - hello world", splitReturn), "  - hello\n  -  world")
            XCTAssertEqual(splitReturn.newSelection, NSRange(location: 14, length: 0))
        }

        // Return on empty nested bullet outdents one level; at level 0 exits list cleanly.
        let nestedEmptyReturn = FloatingNotesBulletEditor.editForReturn(
            in: "- parent\n  - ",
            selection: NSRange(location: 13, length: 0)
        )
        XCTAssertNotNil(nestedEmptyReturn)
        if let nestedEmptyReturn {
            XCTAssertEqual(apply("- parent\n  - ", nestedEmptyReturn), "- parent\n- ")
        }
        let rootEmptyReturn = FloatingNotesBulletEditor.editForReturn(
            in: "- parent\n- ",
            selection: NSRange(location: 11, length: 0)
        )
        XCTAssertNotNil(rootEmptyReturn)
        if let rootEmptyReturn {
            XCTAssertEqual(apply("- parent\n- ", rootEmptyReturn), "- parent\n")
        }

        // Backspace at bullet prefix keeps text on level 0 without joining line above.
        let bsLevel1 = FloatingNotesBulletEditor.editForBackspace(
            in: "- a\n  - b",
            selection: NSRange(location: 8, length: 0)
        )
        XCTAssertNotNil(bsLevel1)
        if let bsLevel1 {
            XCTAssertEqual(apply("- a\n  - b", bsLevel1), "- a\n- b")
        }
        let bsLevel0 = FloatingNotesBulletEditor.editForBackspace(
            in: "- a\n- b",
            selection: NSRange(location: 6, length: 0)
        )
        XCTAssertNotNil(bsLevel0)
        if let bsLevel0 {
            XCTAssertEqual(apply("- a\n- b", bsLevel0), "- a\nb")
            XCTAssertEqual(bsLevel0.newSelection, NSRange(location: 4, length: 0))
        }

        // Tab is swallowed on plain lines, indents bullets clamped to parent + 1 and max level 2.
        XCTAssertEqual(
            FloatingNotesBulletEditor.editForTab(in: "plain line", selection: NSRange(location: 5, length: 0), isBacktab: false),
            .swallow
        )
        // Top-level first bullet cannot indent deeper when no bullet above.
        XCTAssertEqual(
            FloatingNotesBulletEditor.editForTab(in: "- root", selection: NSRange(location: 3, length: 0), isBacktab: false),
            .swallow
        )
        let indentChild = FloatingNotesBulletEditor.editForTab(
            in: "- parent\n- child",
            selection: NSRange(location: 12, length: 0),
            isBacktab: false
        )
        if case .apply(let edit) = indentChild {
            XCTAssertEqual(apply("- parent\n- child", edit), "- parent\n  - child")
        } else {
            XCTFail("Expected child bullet to indent")
        }

        // Toggle bullets on/off.
        let toggledOn = FloatingNotesBulletEditor.editForToggleBullets(
            in: "alpha\nbeta",
            selection: NSRange(location: 0, length: 10)
        )
        XCTAssertEqual(apply("alpha\nbeta", toggledOn), "- alpha\n- beta")
        let toggledOff = FloatingNotesBulletEditor.editForToggleBullets(
            in: "- alpha\n- beta",
            selection: NSRange(location: 0, length: 14)
        )
        XCTAssertEqual(apply("- alpha\n- beta", toggledOff), "alpha\nbeta")

        // Paste normalizes *, bullet, en-dash prefixes and tabs cleanly.
        let pasted = FloatingNotesBulletEditor.normalizePastedPlainText("• one\r\n\t* two\r\n\t\t– three\nplain\ttext")
        XCTAssertEqual(pasted, "- one\n  - two\n    - three\nplain  text")
    }
}
