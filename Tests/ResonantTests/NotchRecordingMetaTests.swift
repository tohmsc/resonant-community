import AppKit
import CoreGraphics
import XCTest
@testable import Resonant

@MainActor
final class NotchRecordingMetaTests: XCTestCase {
    func testRecordingHoldLabelCoversEveryGestureAndMode() {
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .dictation, locked: false, hotkey: "fn", hotkeyMode: .hold),
            "Holding fn"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .dictation, locked: true, hotkey: "fn", hotkeyMode: .hold),
            "Hands-free · fn to stop",
            "Fn+Space locks the recording"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .dictation, locked: false, hotkey: "fn", hotkeyMode: .toggle),
            "Tap fn to stop"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .dictation, locked: false, hotkey: "Option", hotkeyMode: .toggle),
            "Tap Option to stop"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .dictation, locked: true, hotkey: "fn", hotkeyMode: .toggle),
            "Hands-free · fn to stop"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .memo, locked: false, hotkey: "fn", hotkeyMode: .hold),
            "Memo · holding fn ⌃"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .memo, locked: true, hotkey: "fn", hotkeyMode: .hold),
            "Memo · hands-free · fn to stop",
            "Fn+Ctrl+Space locks the memo recording"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .memo, locked: false, hotkey: "fn", hotkeyMode: .toggle),
            "Memo · holding fn ⌃"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .command, locked: false, hotkey: "fn", hotkeyMode: .hold),
            "Command · holding fn ⇧"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .command, locked: false, hotkey: "Option", hotkeyMode: .hold),
            "Command · holding fn ⇧"
        )
        XCTAssertEqual(
            NotchCoordinator.recordingHoldLabel(mode: .command, locked: true, hotkey: "fn", hotkeyMode: .hold),
            "Command · hands-free · fn to stop"
        )
        XCTAssertEqual(
            BottomDictationPill.recordingHoldLabel(mode: .dictation, locked: true, hotkey: "fn", hotkeyMode: .hold, layout: .compact),
            "fn to stop"
        )
        XCTAssertEqual(
            BottomDictationPill.recordingHoldLabel(mode: .dictation, locked: true, hotkey: "fn", hotkeyMode: .hold, layout: .classic),
            "Hands-free · fn to stop"
        )
        XCTAssertEqual(
            BottomDictationPill.recordingHoldLabel(mode: .memo, locked: true, hotkey: "fn", hotkeyMode: .hold, layout: .compact),
            "Memo · fn to stop"
        )
        XCTAssertEqual(
            BottomDictationPill.recordingHoldLabel(mode: .command, locked: true, hotkey: "fn", hotkeyMode: .hold, layout: .compact),
            "Command · fn to stop"
        )
    }

    func testKeycapTokenizerParsesChords() {
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Holding fn", hotkey: "fn"),
            [.text("Holding"), .keycap("fn")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Hands-free · fn to stop", hotkey: "fn"),
            [.text("Hands-free ·"), .keycap("fn"), .text("to stop")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Tap Option to stop", hotkey: "Option"),
            [.text("Tap"), .keycap("Option"), .text("to stop")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Memo · holding fn ⌃", hotkey: "fn"),
            [.text("Memo · holding"), .keycap("fn"), .keycap("⌃")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Command · holding fn ⇧", hotkey: "Option"),
            [.text("Command · holding"), .keycap("fn"), .keycap("⇧")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Holding Right Opt", hotkey: "Right Opt"),
            [.text("Holding"), .keycap("Right Opt")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("  Holding   fn  ", hotkey: "fn"),
            [.text("Holding"), .keycap("fn")]
        )
        XCTAssertEqual(
            RecordingKeycapTokenizer.tokenize("Locked. Keep talking…", hotkey: nil),
            [.text("Locked. Keep talking…")]
        )
    }

    func testDictationFlowStateIncludesCommandModeAndKeepsBottomPillParity() {
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.recording(mode: .dictation, level: 0, elapsed: 0)))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.recording(mode: .memo, level: 0, elapsed: 0)))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.recording(mode: .command, level: 0, elapsed: 0)))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.command(stage: .listening(level: 0.2, elapsed: 1))))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.command(stage: .thinking(status: "Running agent command..."))))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.command(stage: .result(text: "Done", success: true))))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.processing(progress: 0.5, stage: "Transcribing…")))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.done(text: "Pasted!")))
        XCTAssertTrue(NotchCoordinator.isDictationFlowState(.error(message: "Failed", subtype: .generic)))

        XCTAssertFalse(NotchCoordinator.isDictationFlowState(.idle))
        XCTAssertFalse(NotchCoordinator.isDictationFlowState(.notice(.init(title: "Update"))))
        XCTAssertFalse(NotchCoordinator.isDictationFlowState(.hotMic(level: 0.1, liveText: "hello")))

        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        coordinator.dictationAtBottom = true

        coordinator.setState(.recording(mode: .command, level: 0.3, elapsed: 0.5))
        XCTAssertEqual(coordinator.voiceMode, "command")
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .compact)

        coordinator.setState(.command(stage: .listening(level: 0.3, elapsed: 1)))
        XCTAssertEqual(coordinator.voiceMode, "command")
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .compact)

        coordinator.setState(.hotMic(level: 0.2, liveText: "hey"))
        XCTAssertEqual(coordinator.presentationStyle(for: .notch), .minimal)
    }

    func testMicIsReadWhenRecordingStartsAndIssueIsKeptForTheMenuBar() {
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        var mic = "MacBook Pro Microphone"
        coordinator.micInfoProvider = {
            RecordingMicrophoneInfo(name: mic, reason: nil, isFallback: false)
        }
        coordinator.showError("No sound from Yeti", subtype: .microphone)
        XCTAssertEqual(coordinator.recentIssue()?.subtype, .microphone)
        XCTAssertNil(coordinator.recentIssue(now: Date().addingTimeInterval(16 * 60)), "old problems drop out of the menu")

        coordinator.setState(.recording(mode: .dictation, level: 0, elapsed: 0))
        XCTAssertEqual(coordinator.recordingMicName, "MacBook Pro Microphone")
        XCTAssertNil(coordinator.recentIssue(), "a new recording supersedes the last problem")
        mic = "AirPods Pro"
        coordinator.setState(.recording(mode: .dictation, level: 0.5, elapsed: 1))
        XCTAssertEqual(coordinator.recordingMicName, "MacBook Pro Microphone", "the mic is read once per recording")
        coordinator.setState(.idle)
        XCTAssertNil(coordinator.recordingMicName)
    }

    func testCommandThinkingToListeningReadsMicrophoneOnce() {
        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        var providerCallCount = 0
        coordinator.micInfoProvider = {
            providerCallCount += 1
            return RecordingMicrophoneInfo(name: "Yeti", reason: "Selected in Settings", isFallback: false)
        }

        coordinator.setState(.command(stage: .thinking(status: "Running agent command...")))
        XCTAssertEqual(providerCallCount, 1)
        XCTAssertEqual(coordinator.recordingMicInfo?.name, "Yeti")

        coordinator.setState(.command(stage: .listening(level: 0.25, elapsed: 0)))
        XCTAssertEqual(providerCallCount, 1, "transitioning from command thinking to listening keeps the session mic")
        XCTAssertEqual(coordinator.recordingMicInfo?.name, "Yeti")

        coordinator.setState(.command(stage: .result(text: "Done", success: true)))
        XCTAssertNil(coordinator.recordingMicInfo)
    }

    func testMicInfoTooltipAndMidSessionFallbackUpdate() {
        XCTAssertNil(
            RecordingMicrophoneInfo.make(
                name: nil,
                selection: .automatic,
                usesFallback: false,
                unavailableDeviceName: nil,
                isSystemDefault: true
            )
        )

        XCTAssertEqual(
            RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false).tooltip,
            "Built-in Mic"
        )
        XCTAssertEqual(
            RecordingMicrophoneInfo(name: "Built-in Mic", reason: "", isFallback: false).tooltip,
            "Built-in Mic"
        )

        let namedFallback = RecordingMicrophoneInfo.make(
            name: "MacBook Pro Microphone",
            selection: .device("yeti-uid"),
            usesFallback: true,
            unavailableDeviceName: "Yeti",
            isSystemDefault: true
        )
        XCTAssertEqual(namedFallback?.reason, "Fallback (Yeti unavailable)")
        XCTAssertEqual(namedFallback?.isFallback, true)
        XCTAssertEqual(namedFallback?.tooltip, "MacBook Pro Microphone — Fallback (Yeti unavailable)")

        let genericFallback = RecordingMicrophoneInfo.make(
            name: "MacBook Pro Microphone",
            selection: .device("yeti-uid"),
            usesFallback: true,
            unavailableDeviceName: nil,
            isSystemDefault: true
        )
        XCTAssertEqual(genericFallback?.reason, "Fallback microphone")
        XCTAssertEqual(genericFallback?.isFallback, true)
        XCTAssertEqual(genericFallback?.tooltip, "MacBook Pro Microphone — Fallback microphone")

        let selected = RecordingMicrophoneInfo.make(
            name: "Yeti",
            selection: .device("yeti-uid"),
            usesFallback: false,
            unavailableDeviceName: nil,
            isSystemDefault: false
        )
        XCTAssertEqual(selected?.reason, "Selected in Settings")
        XCTAssertEqual(selected?.isFallback, false)
        XCTAssertEqual(selected?.tooltip, "Yeti — Selected in Settings")

        let systemDefault = RecordingMicrophoneInfo.make(
            name: "MacBook Pro Microphone",
            selection: .systemDefault,
            usesFallback: false,
            unavailableDeviceName: nil,
            isSystemDefault: true
        )
        XCTAssertEqual(systemDefault?.reason, "System default")
        XCTAssertEqual(systemDefault?.isFallback, false)

        let autoSystem = RecordingMicrophoneInfo.make(
            name: "MacBook Pro Microphone",
            selection: .automatic,
            usesFallback: false,
            unavailableDeviceName: nil,
            isSystemDefault: true
        )
        XCTAssertEqual(autoSystem?.reason, "Automatic (system default)")
        XCTAssertEqual(autoSystem?.isFallback, false)

        let autoPriority = RecordingMicrophoneInfo.make(
            name: "Yeti",
            selection: .automatic,
            usesFallback: false,
            unavailableDeviceName: nil,
            isSystemDefault: false
        )
        XCTAssertEqual(autoPriority?.reason, "Automatic priority")
        XCTAssertEqual(autoPriority?.isFallback, false)

        let coordinator = NotchCoordinator()
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        var currentInfo = selected
        coordinator.micInfoProvider = { currentInfo }
        XCTAssertNil(coordinator.recordingMicInfo)

        coordinator.setState(.recording(mode: .dictation, level: 0.1, elapsed: 0))
        XCTAssertEqual(coordinator.recordingMicInfo?.name, "Yeti")
        XCTAssertEqual(coordinator.recordingMicInfo?.reason, "Selected in Settings")
        XCTAssertEqual(coordinator.recordingMicInfo?.isFallback, false)
        XCTAssertEqual(coordinator.recordingMicInfo?.tooltip, "Yeti — Selected in Settings")

        currentInfo = autoPriority
        coordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 1))
        XCTAssertEqual(coordinator.recordingMicInfo?.name, "Yeti")

        coordinator.updateRecordingMicrophone(namedFallback)
        XCTAssertEqual(coordinator.recordingMicInfo?.name, "MacBook Pro Microphone")
        XCTAssertEqual(coordinator.recordingMicInfo?.reason, "Fallback (Yeti unavailable)")
        XCTAssertEqual(coordinator.recordingMicInfo?.isFallback, true)
        XCTAssertEqual(coordinator.recordingMicInfo?.tooltip, "MacBook Pro Microphone — Fallback (Yeti unavailable)")

        coordinator.setState(.idle)
        XCTAssertNil(coordinator.recordingMicInfo)
    }

    func testSilenceTrackerDimsAfterTwoSecondsAndRecoversOnSpeech() {
        XCTAssertEqual(RecordingSilenceTracker.silenceThreshold, 0.025, accuracy: 0.0001)
        XCTAssertEqual(RecordingSilenceTracker.wakeThreshold, 0.04, accuracy: 0.0001)
        XCTAssertEqual(RecordingSilenceTracker.dimDelay, 2.0, accuracy: 0.0001)
        XCTAssertEqual(RecordingSilenceTracker.wakeDuration, 0.15, accuracy: 0.0001)

        var tracker = RecordingSilenceTracker()
        XCTAssertFalse(tracker.isDimmed)

        tracker.beginSession(at: 10.0)
        XCTAssertFalse(tracker.isDimmed)

        tracker.record(level: 0.01, at: 11.5)
        tracker.evaluate(at: 11.9)
        XCTAssertFalse(tracker.isDimmed)

        tracker.evaluate(at: 12.1)
        XCTAssertTrue(tracker.isDimmed)

        tracker.record(level: 0.05, at: 12.50)
        XCTAssertTrue(tracker.isDimmed)
        tracker.record(level: 0.05, at: 12.60)
        XCTAssertTrue(tracker.isDimmed)
        tracker.record(level: 0.05, at: 12.66)
        XCTAssertFalse(tracker.isDimmed)

        tracker.record(level: 0.0, at: 14.0)
        XCTAssertFalse(tracker.isDimmed)

        tracker.evaluate(at: 14.70)
        XCTAssertTrue(tracker.isDimmed)

        tracker.reset()
        XCTAssertFalse(tracker.isDimmed)

        var now: TimeInterval = 100.0
        let coordinator = NotchCoordinator()
        coordinator.uptimeProvider = { now }
        coordinator.silenceCheckSleep = nil
        defer { coordinator.setState(.idle) }
        XCTAssertFalse(coordinator.isAudioInputSilent)

        coordinator.setState(.recording(mode: .dictation, level: 0, elapsed: 0))
        XCTAssertFalse(coordinator.isAudioInputSilent)

        now = 101.5
        coordinator.setState(.recording(mode: .dictation, level: 0.01, elapsed: 1.5))
        XCTAssertFalse(coordinator.isAudioInputSilent)

        now = 102.1
        coordinator.setState(.recording(mode: .dictation, level: 0.01, elapsed: 2.1))
        XCTAssertTrue(coordinator.isAudioInputSilent)

        now = 102.50
        coordinator.setState(.recording(mode: .dictation, level: 0.15, elapsed: 2.5))
        XCTAssertTrue(coordinator.isAudioInputSilent)

        now = 102.66
        coordinator.setState(.recording(mode: .dictation, level: 0.15, elapsed: 2.66))
        XCTAssertFalse(coordinator.isAudioInputSilent)

        now = 104.70
        coordinator.setState(.recording(mode: .dictation, level: 0, elapsed: 4.7))
        XCTAssertTrue(coordinator.isAudioInputSilent)

        coordinator.setState(.idle)
        XCTAssertFalse(coordinator.isAudioInputSilent)
    }

    func testSilenceTrackerHysteresisRejectsBriefSpikesAndDeadBandNoise() {
        var tracker = RecordingSilenceTracker()
        tracker.beginSession(at: 10.0)

        // Awake dead-band [0.025, 0.04) still resets the silence timer.
        XCTAssertFalse(tracker.record(level: 0.03, at: 11.5))
        XCTAssertFalse(tracker.evaluate(at: 13.0))
        XCTAssertTrue(tracker.evaluate(at: 13.6))

        // Dimmed dead-band [0.025, 0.04) never starts wake or clears dimmed state.
        XCTAssertTrue(tracker.record(level: 0.035, at: 14.0))
        XCTAssertNil(tracker.wakeStartedAt)
        XCTAssertTrue(tracker.record(level: 0.035, at: 14.5))
        XCTAssertTrue(tracker.evaluate(at: 14.5))

        // Brief spike >= 0.04 resets if level drops back below wakeThreshold before 150 ms.
        XCTAssertTrue(tracker.record(level: 0.05, at: 15.00))
        XCTAssertTrue(tracker.record(level: 0.05, at: 15.10))
        XCTAssertTrue(tracker.record(level: 0.03, at: 15.12))
        XCTAssertNil(tracker.wakeStartedAt)

        // Sustained >= 0.04 for >= 150 ms un-dims cleanly.
        XCTAssertTrue(tracker.record(level: 0.05, at: 15.20))
        XCTAssertTrue(tracker.record(level: 0.05, at: 15.30))
        XCTAssertFalse(tracker.record(level: 0.05, at: 15.36))
    }

    func testBottomPillGeometryPlacesAboveDockAndConvertsHitRect() {
        let visibleFrame = CGRect(x: 0, y: 76, width: 1512, height: 868)
        let panelSize = BottomDictationPillController.panelSize
        XCTAssertEqual(panelSize, CGSize(width: 600, height: 210))
        XCTAssertEqual(BottomDictationPillController.shadowBottomPadding, 12)

        let shadowBottomReach = BottomDictationPillController.shadowOffsetY
            + (2 * BottomDictationPillController.shadowRadius)
        XCTAssertLessThanOrEqual(shadowBottomReach, BottomDictationPillController.shadowBleed)
        XCTAssertLessThanOrEqual(
            BottomDictationPillController.shadowBleed,
            BottomDictationPillController.shadowBottomPadding
        )
        XCTAssertLessThanOrEqual(
            shadowBottomReach + BottomDictationPillController.insertionOffsetY,
            BottomDictationPillController.shadowBottomPadding
        )
        XCTAssertLessThanOrEqual(
            BottomDictationPillController.shadowBleed,
            (panelSize.width - 520) / 2
        )

        let origin = BottomDictationPillController.panelOrigin(for: visibleFrame)
        XCTAssertEqual(origin, CGPoint(x: 456, y: 76))

        let customOrigin = BottomDictationPillController.panelOrigin(
            for: CGRect(x: 1920, y: 40, width: 1440, height: 860),
            panelSize: panelSize,
            bottomMargin: 24
        )
        XCTAssertEqual(customOrigin, CGPoint(x: 2340, y: 64))

        let pillFrameInHost = CGRect(x: 150, y: 158, width: 300, height: 40)
        let viewRect = BottomDictationPillController.pillRectInAppKitView(
            pillFrameInTopLeftHost: pillFrameInHost,
            containerHeight: panelSize.height
        )
        XCTAssertEqual(viewRect, CGRect(x: 150, y: 12, width: 300, height: 40))
        XCTAssertEqual(
            BottomDictationPillController.pillRectInAppKitView(
                pillFrameInTopLeftHost: .zero,
                containerHeight: panelSize.height
            ),
            .zero
        )
    }

    func testBottomPillPointerOutsideWhileInteractiveReturnsToClickThroughAndHidesTooltips() {
        let enterOutcome = BottomDictationPillController.evaluatePointerMove(
            currentlyIgnoringMouseEvents: true,
            pointerInsidePill: true
        )
        XCTAssertEqual(
            enterOutcome,
            BottomDictationPillController.PointerMoveOutcome(
                ignoresMouseEvents: false,
                shouldRefreshTrackingArea: true,
                shouldHideTooltips: false
            )
        )

        let stayOutsideOutcome = BottomDictationPillController.evaluatePointerMove(
            currentlyIgnoringMouseEvents: true,
            pointerInsidePill: false
        )
        XCTAssertEqual(
            stayOutsideOutcome,
            BottomDictationPillController.PointerMoveOutcome(
                ignoresMouseEvents: true,
                shouldRefreshTrackingArea: false,
                shouldHideTooltips: false
            )
        )

        let exitOutcome = BottomDictationPillController.evaluatePointerMove(
            currentlyIgnoringMouseEvents: false,
            pointerInsidePill: false
        )
        XCTAssertEqual(
            exitOutcome,
            BottomDictationPillController.PointerMoveOutcome(
                ignoresMouseEvents: true,
                shouldRefreshTrackingArea: false,
                shouldHideTooltips: true
            )
        )

        let stayInsideOutcome = BottomDictationPillController.evaluatePointerMove(
            currentlyIgnoringMouseEvents: false,
            pointerInsidePill: true
        )
        XCTAssertEqual(
            stayInsideOutcome,
            BottomDictationPillController.PointerMoveOutcome(
                ignoresMouseEvents: false,
                shouldRefreshTrackingArea: false,
                shouldHideTooltips: false
            )
        )
    }

    func testAlwaysActiveHoverNSViewReportsHoverFalseWhenRemovedFromWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView = container

        let hoverView = AlwaysActiveHoverNSView(frame: NSRect(x: 10, y: 10, width: 60, height: 24))
        container.addSubview(hoverView)
        XCTAssertNotNil(hoverView.window)

        var recordedTransitions: [(hovered: Bool, rect: CGRect)] = []
        hoverView.onHoverStateChanged = { hovered, rect in
            recordedTransitions.append((hovered, rect))
        }
        hoverView.debugSetHovered(true)

        hoverView.removeFromSuperview()

        XCTAssertNil(hoverView.window)
        XCTAssertEqual(recordedTransitions.count, 1)
        XCTAssertEqual(recordedTransitions.first?.hovered, false)
        XCTAssertEqual(recordedTransitions.first?.rect, .zero)

        hoverView.removeFromSuperview()
        XCTAssertEqual(recordedTransitions.count, 1)
        window.contentView = nil
    }

    func testBottomPillVisibleLiveTextPreservesShortTextAndKeepsNewestWordsOnOverflow() {
        let short = "Hello from MacBook Air"
        XCTAssertEqual(
            BottomDictationPill.visibleLiveText(short, maxWidth: 412, maxLines: 2),
            short
        )

        let whitespaceNormalized = "First   line\nsecond\tline"
        XCTAssertEqual(
            BottomDictationPill.visibleLiveText(whitespaceNormalized, maxWidth: 412, maxLines: 2),
            "First line second line"
        )

        // Two-line transcript that still fits stays completely visible.
        let twoLine = "On the pill design on the MacBook Air I see the live transcript text clearly across two full lines"
        XCTAssertEqual(
            BottomDictationPill.visibleLiveText(twoLine, maxWidth: 412, maxLines: 2),
            twoLine
        )

        // Long dictation overflows two lines: trims oldest words with a leading ellipsis and keeps the newest words.
        let long = (1...40).map { "word\($0)" }.joined(separator: " ")
        let visible = BottomDictationPill.visibleLiveText(long, maxWidth: 412, maxLines: 2)
        XCTAssertTrue(visible.hasPrefix("\u{2026}"), "overflowing live text should start with an ellipsis")
        XCTAssertTrue(visible.hasSuffix("word39 word40"), "newest spoken words must remain visible")
        XCTAssertFalse(visible.contains("word1 "), "oldest words should be trimmed from the head")
        XCTAssertLessThan(visible.count, long.count)

        // Single unbroken token wider than two lines falls back to character tailing without crashing.
        let giantToken = String(repeating: "a", count: 240) + "END"
        let visibleToken = BottomDictationPill.visibleLiveText(giantToken, maxWidth: 200, maxLines: 2)
        XCTAssertTrue(visibleToken.hasPrefix("\u{2026}"))
        XCTAssertTrue(visibleToken.hasSuffix("END"))
        XCTAssertLessThan(visibleToken.count, giantToken.count)
    }

    func testNotchOverlayIsSuppressedWhenDictationUsesExternalIndicator() {
        // Explicit hide always suppresses the notch.
        XCTAssertTrue(
            NotchWindowManager.shouldSuppressNotchOverlay(
                notchHidden: true,
                dictationIndicatorStyle: .notch,
                meetingIndicatorStyle: .notch,
                isMeetingRecording: true,
                isHotMicActive: true
            )
        )

        // Top Notch dictation keeps the notch active when not hidden.
        XCTAssertFalse(
            NotchWindowManager.shouldSuppressNotchOverlay(
                notchHidden: false,
                dictationIndicatorStyle: .notch,
                meetingIndicatorStyle: .screenEdge,
                isMeetingRecording: false,
                isHotMicActive: false
            )
        )

        // Every external dictation indicator hides the notch by default.
        for style in DictationIndicatorStyle.allCases where style != .notch {
            XCTAssertTrue(
                NotchWindowManager.shouldSuppressNotchOverlay(
                    notchHidden: false,
                    dictationIndicatorStyle: style,
                    meetingIndicatorStyle: .screenEdge,
                    isMeetingRecording: false,
                    isHotMicActive: false
                ),
                "\(style.rawValue) should suppress the top notch when dictation has its own indicator"
            )
            // Even if meetings are configured for Top Notch, idle stays notch-free until a meeting actually records.
            XCTAssertTrue(
                NotchWindowManager.shouldSuppressNotchOverlay(
                    notchHidden: false,
                    dictationIndicatorStyle: style,
                    meetingIndicatorStyle: .notch,
                    isMeetingRecording: false,
                    isHotMicActive: false
                )
            )
            // Active meeting using Top Notch temporarily restores the notch ears.
            XCTAssertFalse(
                NotchWindowManager.shouldSuppressNotchOverlay(
                    notchHidden: false,
                    dictationIndicatorStyle: style,
                    meetingIndicatorStyle: .notch,
                    isMeetingRecording: true,
                    isHotMicActive: false
                )
            )
            // Active Hot Mic also restores the notch while listening.
            XCTAssertFalse(
                NotchWindowManager.shouldSuppressNotchOverlay(
                    notchHidden: false,
                    dictationIndicatorStyle: style,
                    meetingIndicatorStyle: .screenEdge,
                    isMeetingRecording: false,
                    isHotMicActive: true
                )
            )
        }
    }

    func testBottomPillScreenIndexConvertsQuartzWindowBoundsAcrossDisplays() {
        let primary = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let external = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        let primaryMaxY = primary.maxY

        // Window on primary display (Quartz top-left y=40, h=900 -> Cocoa y=42).
        XCTAssertEqual(
            BottomDictationPillController.screenIndex(
                forQuartzWindowBounds: CGRect(x: 100, y: 40, width: 1200, height: 900),
                primaryScreenMaxY: primaryMaxY,
                screenFrames: [primary, external]
            ),
            0
        )

        // Fullscreen window on external display to the right (Quartz x=1512, y=-458, w=2560, h=1440).
        XCTAssertEqual(
            BottomDictationPillController.screenIndex(
                forQuartzWindowBounds: CGRect(x: 1512, y: -458, width: 2560, height: 1440),
                primaryScreenMaxY: primaryMaxY,
                screenFrames: [primary, external]
            ),
            1
        )
    }

    func testBottomPillResolvesModelDownloadAndLoadingStates() {
        let downloading = BottomDictationPillController.resolveModelDownloadState(
            onboardingCompleted: true,
            activeModelDisplayName: "Cohere Transcribe (Beta)",
            preparationState: .downloading(progress: 0.42),
            isDownloading: true,
            downloadProgress: 0.42,
            downloadPhase: .downloading,
            activePreparationSource: .settings,
            meetingDownloadKind: nil,
            meetingDownloadProgress: 0
        )
        XCTAssertEqual(
            downloading,
            BottomPillModelDownloadState(
                modelName: "Cohere Transcribe",
                statusText: "Downloading Cohere Transcribe…",
                detailText: nil,
                progress: 0.42,
                isLoading: false
            )
        )

        // Switching to a downloaded model in Settings shows loading inside the pill.
        let settingsLoading = BottomDictationPillController.resolveModelDownloadState(
            onboardingCompleted: true,
            activeModelDisplayName: "Parakeet Ultra",
            preparationState: .loading,
            isDownloading: true,
            downloadProgress: 1,
            downloadPhase: .finalizing,
            activePreparationSource: .settings,
            meetingDownloadKind: nil,
            meetingDownloadProgress: 0
        )
        XCTAssertEqual(
            settingsLoading,
            BottomPillModelDownloadState(
                modelName: "Parakeet Ultra",
                statusText: "Loading Parakeet Ultra…",
                detailText: nil,
                progress: nil,
                isLoading: true
            )
        )

        // Quiet app-launch warmup does not pop up the download pill.
        XCTAssertNil(
            BottomDictationPillController.resolveModelDownloadState(
                onboardingCompleted: true,
                activeModelDisplayName: "Parakeet Ultra",
                preparationState: .loading,
                isDownloading: true,
                downloadProgress: 1,
                downloadPhase: .finalizing,
                activePreparationSource: .appLaunch,
                meetingDownloadKind: nil,
                meetingDownloadProgress: 0
            )
        )

        // Meeting model download appears when no dictation model download is active.
        let meetingDownload = BottomDictationPillController.resolveModelDownloadState(
            onboardingCompleted: true,
            activeModelDisplayName: "Parakeet Ultra",
            preparationState: .ready,
            isDownloading: false,
            downloadProgress: 1,
            downloadPhase: .downloading,
            activePreparationSource: nil,
            meetingDownloadKind: .qwen3,
            meetingDownloadProgress: 0.65
        )
        XCTAssertEqual(meetingDownload?.modelName, "Qwen3 ASR")
        XCTAssertEqual(meetingDownload?.progress, 0.65)
        XCTAssertEqual(meetingDownload?.isLoading, false)
    }

    func testShouldDeferMouseUpRecheckOnlyWhenReleasedButtonIsStillPressed() {
        XCTAssertFalse(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .leftMouseUp,
                currentPressedButtons: 0
            )
        )
        XCTAssertTrue(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .leftMouseUp,
                currentPressedButtons: 1 << 0
            )
        )
        XCTAssertFalse(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .leftMouseUp,
                currentPressedButtons: 1 << 1
            )
        )
        XCTAssertTrue(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .leftMouseUp,
                currentPressedButtons: (1 << 0) | (1 << 1)
            )
        )
        XCTAssertTrue(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .rightMouseUp,
                currentPressedButtons: 1 << 1
            )
        )
        XCTAssertTrue(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .otherMouseUp,
                buttonNumber: 3,
                currentPressedButtons: 1 << 3
            )
        )
        XCTAssertFalse(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .otherMouseUp,
                buttonNumber: 3,
                currentPressedButtons: 1 << 0
            )
        )
        XCTAssertFalse(
            IndicatorOverlayWindowSupport.shouldDeferMouseUpRecheck(
                for: .leftMouseDragged,
                currentPressedButtons: 1 << 0
            )
        )
    }

    func testRecheckDeferredMouseUpReArmsOnClearAndIgnoresHeldButton() async {
        var pressedButtons = 1 << 0
        var waiting = true
        var releasedCount = 0

        await IndicatorOverlayWindowSupport.recheckDeferredMouseUp(
            isStillWaiting: { waiting },
            pressedButtons: { pressedButtons },
            onReleased: { releasedCount += 1 }
        )
        XCTAssertEqual(releasedCount, 0)

        let task = Task { @MainActor in
            await IndicatorOverlayWindowSupport.recheckDeferredMouseUp(
                isStillWaiting: { waiting },
                pressedButtons: { pressedButtons },
                onReleased: { releasedCount += 1 }
            )
        }
        await Task.yield()
        pressedButtons = 0
        await task.value
        XCTAssertEqual(releasedCount, 1)

        waiting = false
        pressedButtons = 0
        releasedCount = 0
        await IndicatorOverlayWindowSupport.recheckDeferredMouseUp(
            isStillWaiting: { waiting },
            pressedButtons: { pressedButtons },
            onReleased: { releasedCount += 1 }
        )
        XCTAssertEqual(releasedCount, 0)
    }

    func testNotchRetractionStaleCompletionDoesNotBlankReopenedPanel() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to host NotchWindowManager")
        let settings = SettingsManager.shared
        let savedNotchHidden = settings.notchHidden
        let savedIdleVisible = settings.notchIdleVisible
        let savedStyle = settings.dictationIndicatorStyle
        let savedMeetingStyle = settings.meetingIndicatorStyle
        let savedOverlayMode = settings.overlayMode
        let savedModel = settings.selectedModelId
        defer {
            settings.notchHidden = savedNotchHidden
            settings.notchIdleVisible = savedIdleVisible
            settings.dictationIndicatorStyle = savedStyle
            settings.meetingIndicatorStyle = savedMeetingStyle
            settings.overlayMode = savedOverlayMode
            settings.selectedModelId = savedModel
        }

        settings.dictationIndicatorStyle = .notch
        settings.notchHidden = false
        settings.notchIdleVisible = false
        settings.overlayMode = .panel

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotchRetractionGen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = NotchMetaStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")
        let registry = ModelRegistry(
            adapters: [stub],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.select(id: stub.id, persistSelection: false)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        defer { appState.shutdown() }

        try await registry.prepareActive(source: .appLaunch)
        let notchManager = NotchWindowManager(coordinator: appState.notchCoordinator, appState: appState)
        notchManager.disableDevelopmentScreenshotModeForTesting = true
        notchManager.setup()
        defer { notchManager.teardown() }

        let panel = try XCTUnwrap(notchManager.panelForTesting)
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(20))
            if panel.isVisible && panel.alphaValue == 0 {
                break
            }
        }
        XCTAssertEqual(panel.alphaValue, 0, accuracy: 0.01, "idle panel with notchIdleVisible = false should start retracted")
        let retractedGeneration = notchManager.retractionAnimationGenerationForTesting

        // Open notch for recording, wait until interactive & visible, then apply a stale completion.
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.3, elapsed: 1))
        for _ in 0..<30 where !(panel.alphaValue == 1 && !panel.ignoresMouseEvents) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertGreaterThan(notchManager.retractionAnimationGenerationForTesting, retractedGeneration)

        notchManager.applyRetractionCompletionForTesting(generation: retractedGeneration)
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01, "stale retraction completion must never blank a reopened notch")
        XCTAssertFalse(panel.ignoresMouseEvents)

        // Return to idle, let the retraction animation start (420 ms shrink delay), then reopen mid-animation.
        appState.notchCoordinator.setState(.idle)
        try await Task.sleep(for: .milliseconds(460))
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.4, elapsed: 2))
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(panel.alphaValue, 1, accuracy: 0.01, "reopening during slide-out must stay visible after animation finishes")
        XCTAssertFalse(panel.ignoresMouseEvents)

        // When actually idle and retracted, applying the current generation does complete retraction.
        appState.notchCoordinator.setState(.idle)
        try await Task.sleep(for: .milliseconds(720))
        notchManager.applyRetractionCompletionForTesting(
            generation: notchManager.retractionAnimationGenerationForTesting
        )
        XCTAssertEqual(panel.alphaValue, 0, accuracy: 0.01)
        XCTAssertTrue(panel.ignoresMouseEvents)
    }
}

private final class NotchMetaStubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Notch test transcriber"
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 1
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    var isDownloaded: Bool { true }
    var isLoaded: Bool { true }

    init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func unload() {}
    func purgeDownloadedModel() {}
}
