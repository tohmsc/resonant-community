import AppKit
import SwiftUI
import XCTest
@testable import Resonant

@MainActor
final class GlassMeetingPillTests: XCTestCase {
    func testSavedMeetingDropsKeepTheirWordsOffTheCurve() {
        for wordCount in [0, 42] {
            let label = BottomDictationPill.meetingSavedLabel(wordCount: wordCount)
            let arrow = wordCount > 0 ? GlassPillMetrics.gap + GlassPillMetrics.glyph : 0
            let needed = GlassPillMenuContent.wordsTextWidth(label) + arrow + 2 * GlassPillMetrics.textInset
            XCTAssertGreaterThanOrEqual(GlassCircleMenuContent.meetingSaved(wordCount: wordCount).size.width, needed, label)
        }
    }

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

    func testResolveMeetingStateHidesCancelledStartupWhileRecorderUnwinds() {
        XCTAssertEqual(
            BottomDictationPillController.resolveMeetingState(
                hostsMeetingIndicator: true,
                phase: .hidden,
                title: "Sync",
                errorMessage: nil,
                errorSubtype: nil,
                audioHealthMessage: nil,
                audioHealthSubtype: nil,
                isRecorderStarting: true,
                isRecorderRecording: false,
                isRecorderPaused: false,
                canRetryFailedMeeting: false,
                isStartCancelled: false
            ),
            .starting(title: "Sync")
        )

        for (phase, isRecording) in [
            (MeetingCompanionState.Phase.hidden, false),
            (.hidden, true),
            (.starting, true),
        ] {
            XCTAssertNil(
                BottomDictationPillController.resolveMeetingState(
                    hostsMeetingIndicator: true,
                    phase: phase,
                    title: "Sync",
                    errorMessage: nil,
                    errorSubtype: nil,
                    audioHealthMessage: nil,
                    audioHealthSubtype: nil,
                    isRecorderStarting: true,
                    isRecorderRecording: isRecording,
                    isRecorderPaused: false,
                    canRetryFailedMeeting: false,
                    isStartCancelled: true
                )
            )
        }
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

    @MainActor
    func testPauseGlyphAndRecordDiscCentering() throws {
        // Standalone pause glyphs at 2x: disc (21x21), quick-bar (8x10), notch (9x9)
        try assertRenderedCenter(
            GlassPillPauseGlyph(color: .white).frame(width: 21, height: 21),
            canvasSize: CGSize(width: 21, height: 21),
            scale: 2.0,
            requireCrispMidRow: true,
            label: "GlassPillPauseGlyph 21x21 @2x"
        )
        try assertRenderedCenter(
            GlassPillPauseGlyph(cornerRadius: 0.5, color: .white).frame(width: 8, height: 10),
            canvasSize: CGSize(width: 8, height: 10),
            scale: 2.0,
            requireCrispMidRow: true,
            label: "GlassPillPauseGlyph quickBar 8x10 @2x"
        )
        try assertRenderedCenter(
            GlassPillPauseGlyph(barWidth: 1.5, barHeight: 7.0, gap: 2.0, cornerRadius: 0.5, color: .white)
                .frame(width: 9, height: 9),
            canvasSize: CGSize(width: 9, height: 9),
            scale: 2.0,
            requireCrispMidRow: true,
            label: "GlassPillPauseGlyph notch 9x9 @2x"
        )

        // 1x snapping keeps left/top pixel-aligned on external displays.
        try assertRenderedCenter(
            GlassPillPauseGlyph(color: .white)
                .frame(width: 21, height: 21)
                .environment(\.displayScale, 1.0),
            canvasSize: CGSize(width: 21, height: 21),
            scale: 1.0,
            maxCenterDriftPx: 1.0,
            requireCrispMidRow: true,
            label: "GlassPillPauseGlyph 21x21 @1x"
        )

        // Full GlassPillMeetingRecordDisc(.paused): segment the inner pause ink across all 3 palettes.
        let pausedPalettes: [(String, GlassPillPalette, Bool)] = [
            ("darkHud", .darkHud, true),
            ("clearDark", .clearDark, true),
            ("clearLight", .clearLight, false),
        ]
        for (name, palette, expectsBrightInk) in pausedPalettes {
            let disc = GlassPillMeetingRecordDisc(phase: .paused)
                .environment(\.glassPillPalette, palette)
            let box = try assertRenderedCenter(
                disc,
                canvasSize: CGSize(width: 21, height: 21),
                scale: 2.0,
                label: "GlassPillMeetingRecordDisc(.paused, \(name))"
            ) { r, g, b, a in
                guard a > 0.50 else { return false }
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                return expectsBrightInk ? lum > 0.50 : lum < 0.30
            }
            XCTAssertEqual(Double(box.width), 12.0, accuracy: 1.0, "\(name) pause ink width should match 6pt @2x")
            XCTAssertEqual(Double(box.height), 16.0, accuracy: 1.0, "\(name) pause ink height should match 8pt @2x")
        }

        // Recording state crimson dot (8x8 pt = 16x16 px @2x) inside the disc.
        let recordingDisc = GlassPillMeetingRecordDisc(phase: .recording)
            .environment(\.glassPillPalette, .darkHud)
        let dotBox = try assertRenderedCenter(
            recordingDisc,
            canvasSize: CGSize(width: 21, height: 21),
            scale: 2.0,
            label: "GlassPillMeetingRecordDisc(.recording)"
        ) { r, g, _, a in
            a > 0.55 && r > 0.70 && g < 0.45
        }
        XCTAssertEqual(Double(dotBox.width), 16.0, accuracy: 1.0, "recording dot width should match 8pt @2x")
        XCTAssertEqual(Double(dotBox.height), 16.0, accuracy: 1.0, "recording dot height should match 8pt @2x")
    }

    func testMeetingQuickBarMenuRectIsCentredWhileAnchorStaysOnZone() {
        let quickBar = GlassPillMenuContent.meetingQuickBar(isPaused: false, isNotesOpen: false)
        XCTAssertTrue(quickBar.prefersCentredMenu)
        XCTAssertFalse(GlassPillMenuContent.models([]).prefersCentredMenu)

        for pillWidth: CGFloat in [178, 185, 196] {
            let geometry = GlassPillMenuGeometry(
                zone: .model,
                pillSize: CGSize(width: pillWidth, height: GlassPillMetrics.height),
                menuSize: quickBar.size,
                centred: false,
                trailingOffset: 0,
                menuCentred: quickBar.prefersCentredMenu
            )

            XCTAssertEqual(geometry.menuRect.midX, pillWidth / 2, accuracy: 0.01)
            XCTAssertLessThanOrEqual(geometry.menuRect.minX, geometry.anchor.minX)
            XCTAssertGreaterThanOrEqual(geometry.menuRect.maxX, geometry.anchor.maxX)
            XCTAssertEqual(geometry.anchor.minX, GlassPillMetrics.inset, accuracy: 0.01)
        }

        // Quick-bar Flag variant fixed slots must fit measured 11pt labels without reflow or clipping.
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let measure: (String) -> CGFloat = { text in
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        XCTAssertLessThanOrEqual(measure("Pause") + 8 + 4 + 6, GlassPillMeetingQuickBar.flagPauseSlotWidth)
        XCTAssertLessThanOrEqual(measure("Resume") + 8 + 4 + 6, GlassPillMeetingQuickBar.flagPauseSlotWidth)
        XCTAssertLessThanOrEqual(measure("Flag") + 10 + 4 + 6, GlassPillMeetingQuickBar.flagButtonSlotWidth)
        XCTAssertLessThanOrEqual(measure("Notes") + 12 + 4 + 6, GlassPillMeetingQuickBar.flagNotesSlotWidth)
        XCTAssertLessThanOrEqual(measure("Stop") + 9 + 4 + 6, GlassPillMeetingQuickBar.flagStopSlotWidth)

        let totalFlagBarInner = GlassPillMeetingQuickBar.flagPauseSlotWidth
            + GlassPillMeetingQuickBar.flagButtonSlotWidth
            + GlassPillMeetingQuickBar.flagNotesSlotWidth
            + GlassPillMeetingQuickBar.flagStopSlotWidth
            + (4 * GlassPillMeetingQuickBar.flagSpacing)
            + GlassPillMeetingQuickBar.dividerWidth
        XCTAssertLessThanOrEqual(
            totalFlagBarInner,
            GlassPillMenuGeometry.width - 2 * GlassPillMenuGeometry.padding + 0.01
        )
    }

    func testFloatingNotesSurfaceAppearanceRemainsSeeThrough() {
        let styles: [GlassPillSurfaceStyle] = [.dark, .clear]
        let lights = [false, true]
        let systemGlassModes = [true, false]

        for style in styles {
            for isLight in lights {
                for usesSystemGlass in systemGlassModes {
                    let resting = FloatingNotesSurfaceAppearance.veilOpacity(
                        style: style,
                        isLight: isLight,
                        usesSystemGlass: usesSystemGlass,
                        isFocusedOrHovered: false
                    )
                    let active = FloatingNotesSurfaceAppearance.veilOpacity(
                        style: style,
                        isLight: isLight,
                        usesSystemGlass: usesSystemGlass,
                        isFocusedOrHovered: true
                    )
                    XCTAssertGreaterThanOrEqual(active - resting, 0.099, "Expected focus/hover veil lift >= 0.10")
                    XCTAssertLessThanOrEqual(active, 0.66, "Expected translucent active veil <= 0.66")

                    if usesSystemGlass {
                        if style == .clear && isLight {
                            XCTAssertGreaterThanOrEqual(resting, 0.38)
                        } else if style == .clear && !isLight {
                            XCTAssertGreaterThanOrEqual(resting, 0.40)
                        } else {
                            XCTAssertGreaterThanOrEqual(resting, 0.44)
                            XCTAssertGreaterThanOrEqual(active, 0.58)
                        }
                    } else {
                        if style == .clear && isLight {
                            XCTAssertGreaterThanOrEqual(resting, 0.42)
                        } else if style == .clear && !isLight {
                            XCTAssertGreaterThanOrEqual(resting, 0.22)
                        } else {
                            XCTAssertGreaterThanOrEqual(resting, 0.32)
                        }
                    }

                    // Accessibility overrides remove see-through lift cleanly.
                    XCTAssertEqual(
                        FloatingNotesSurfaceAppearance.veilOpacity(
                            style: style,
                            isLight: isLight,
                            usesSystemGlass: usesSystemGlass,
                            isFocusedOrHovered: false,
                            reduceTransparency: true
                        ),
                        1.0
                    )
                    XCTAssertEqual(
                        FloatingNotesSurfaceAppearance.veilOpacity(
                            style: style,
                            isLight: isLight,
                            usesSystemGlass: usesSystemGlass,
                            isFocusedOrHovered: true,
                            reduceTransparency: true
                        ),
                        1.0
                    )
                    XCTAssertEqual(
                        FloatingNotesSurfaceAppearance.veilOpacity(
                            style: style,
                            isLight: isLight,
                            usesSystemGlass: usesSystemGlass,
                            isFocusedOrHovered: false,
                            increasedContrast: true
                        ),
                        0.92
                    )
                }
            }
        }
    }

    @MainActor
    func testFloatingNotesControllerFocusLifecycle() {
        let controller = MeetingFloatingNotesWindowController()
        XCTAssertFalse(controller.isWindowKey)
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertTrue(controller.isWindowKey)
        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
        XCTAssertFalse(controller.isWindowKey)
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        XCTAssertTrue(controller.isWindowKey)
        controller.hide(animated: false)
        XCTAssertFalse(controller.isWindowKey)
        controller.closeAndReset(animated: false)
        XCTAssertFalse(controller.isWindowKey)
    }

    @MainActor
    @discardableResult
    private func assertRenderedCenter<V: View>(
        _ view: V,
        canvasSize: CGSize,
        scale: CGFloat,
        maxCenterDriftPx: Double = 0.5,
        requireCrispMidRow: Bool = false,
        label: String,
        inkPredicate: (_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Bool = { _, _, _, a in a > 0.05 }
    ) throws -> (width: Int, height: Int) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        renderer.isOpaque = false
        let cgImage = try XCTUnwrap(renderer.cgImage, "Failed to render \(label)")

        let w = cgImage.width
        let h = cgImage.height
        XCTAssertEqual(w, Int(canvasSize.width * scale))
        XCTAssertEqual(h, Int(canvasSize.height * scale))

        let bpr = w * 4
        var data = [UInt8](repeating: 0, count: h * bpr)
        let ctx = try XCTUnwrap(CGContext(
            data: &data,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let offset = y * bpr + x * 4
                let aByte = data[offset + 3]
                let a = Double(aByte) / 255.0
                let r = a > 0 ? min(1.0, Double(data[offset + 0]) / 255.0 / a) : 0
                let g = a > 0 ? min(1.0, Double(data[offset + 1]) / 255.0 / a) : 0
                let b = a > 0 ? min(1.0, Double(data[offset + 2]) / 255.0 / a) : 0
                if inkPredicate(r, g, b, a) {
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }
        XCTAssertLessThanOrEqual(minX, maxX, "\(label) rendered no visible ink pixels")
        if requireCrispMidRow {
            let midY = (minY + maxY) / 2
            for x in 0..<w {
                let alpha = data[midY * bpr + x * 4 + 3]
                XCTAssertTrue(
                    alpha == 0 || alpha == 255,
                    "\(label) mid-row x=\(x) had soft alpha \(alpha)"
                )
            }
        }
        let bboxMidX = Double(minX + maxX + 1) / 2.0
        let bboxMidY = Double(minY + maxY + 1) / 2.0
        XCTAssertEqual(bboxMidX, Double(w) / 2.0, accuracy: maxCenterDriftPx, "\(label) horizontal bbox center drifted")
        XCTAssertEqual(bboxMidY, Double(h) / 2.0, accuracy: maxCenterDriftPx, "\(label) vertical bbox center drifted")
        return (width: maxX - minX + 1, height: maxY - minY + 1)
    }
}
