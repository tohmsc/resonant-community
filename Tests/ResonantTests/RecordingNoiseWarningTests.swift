import SwiftUI
import XCTest
@testable import Resonant

/// A loud room is said once, outside the indicator, then carried by the mic
/// glyph until you are heard. It never takes the text slot.
@MainActor
final class RecordingNoiseWarningTests: XCTestCase {
    private var spoken: [String] = []

    override func setUp() async throws {
        spoken = []
    }

    private static func window(_ levels: [Float]) -> RecordingLevelWindow {
        var window = RecordingLevelWindow()
        levels.forEach { window.append($0) }
        return window
    }

    private static let loudBed = window(Array(repeating: 0.30, count: 18))
    private static let speechOverBed = window(Array(repeating: 0.30, count: 12) + [0.55, 0.6, 0.5])

    private func recordingCoordinator() -> NotchCoordinator {
        let coordinator = NotchCoordinator()
        coordinator.voiceOverAnnouncer = VoiceOverAnnouncer(
            isEnabled: { true },
            poster: { [weak self] message, _ in self?.spoken.append(message) }
        )
        coordinator.setState(.recording(mode: .dictation, level: 0.3, elapsed: 1.8))
        spoken = []
        return coordinator
    }

    // MARK: - Detection

    func testALoudBedBringsTheNoticeOutAndLeavesTheTextSlotAlone() {
        let coordinator = recordingCoordinator()
        let label = coordinator.modeLabel
        let notchSize = coordinator.preferredSize(for: .notch)

        coordinator.warnIfNoisy(Self.loudBed)

        XCTAssertTrue(coordinator.noiseWarning.isAnnouncing)
        XCTAssertNil(coordinator.recordingHint)
        XCTAssertNil(coordinator.effectiveRecordingHint)
        XCTAssertEqual(coordinator.modeLabel, label)
        XCTAssertEqual(coordinator.preferredSize(for: .notch), notchSize, "the notch does not grow a row")
        XCTAssertNil(MinimalStrip.belowNotchRow(
            mode: "listening",
            statusText: "Listening...",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: nil,
            recordingHint: coordinator.effectiveRecordingHint
        ))
    }

    func testAQuietRoomOrSpeechNeverWarns() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.window(Array(repeating: 0.01, count: 18)))
        coordinator.warnIfNoisy(Self.speechOverBed)
        coordinator.warnIfNoisy(Self.window([0.3, 0.3, 0.3]))
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)
        XCTAssertEqual(spoken, [])
    }

    func testVoiceOverHearsItOnce() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.noiseWarning.expire()
        coordinator.warnIfNoisy(Self.loudBed)
        XCTAssertEqual(spoken, [RecordingNoiseCopy.spoken])
        XCTAssertEqual(coordinator.noiseWarning.phase, .ambient, "it does not come out a second time")
    }

    // MARK: - Time and pointer

    func testTheNoticeGoesAndTheCueStays() {
        let warning = RecordingNoiseWarning()
        var phases: [RecordingNoiseWarning.Phase] = []
        warning.onPhaseChange = { phases.append($0) }

        warning.announce()
        warning.expire()

        XCTAssertFalse(warning.isAnnouncing)
        XCTAssertTrue(warning.isActive)
        XCTAssertEqual(phases, [.announcing, .ambient])
        XCTAssertGreaterThanOrEqual(RecordingNoiseWarning.visibleDuration, .milliseconds(2800))
        XCTAssertLessThanOrEqual(RecordingNoiseWarning.visibleDuration, .milliseconds(3200))
    }

    func testAPointerOnTheNoticeHoldsItAndLeavingLetsItGo() async throws {
        let warning = RecordingNoiseWarning()
        warning.announce()
        try await Task.sleep(for: .milliseconds(60))
        warning.setHovered(true)
        let paused = warning.remaining
        XCTAssertLessThan(paused, RecordingNoiseWarning.visibleDuration, "the time already shown counts")

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(warning.remaining, paused, "the clock stands still")
        warning.expire()
        XCTAssertTrue(warning.isAnnouncing)

        warning.setHovered(false)
        XCTAssertGreaterThanOrEqual(warning.remaining, RecordingNoiseWarning.exitGrace)
        warning.expire()
        XCTAssertEqual(warning.phase, .ambient)
    }

    func testTheClockEndsTheNoticeByItself() async throws {
        let warning = RecordingNoiseWarning()
        warning.announce()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(6)
        while warning.isAnnouncing, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(warning.phase, .ambient)
    }

    func testAPointerAlreadyThereHoldsTheNoticeFromTheStart() {
        let warning = RecordingNoiseWarning()
        warning.pointer(on: .waveform)
        warning.announce()
        warning.expire()
        XCTAssertTrue(warning.isAnnouncing)
        warning.pointer(on: nil)
        warning.expire()
        XCTAssertEqual(warning.phase, .ambient)
    }

    func testTheMicMenuTakesOverFromTheNoticeAndRepeatsIt() {
        let warning = RecordingNoiseWarning()
        warning.announce()
        warning.pointer(on: .mic)
        XCTAssertEqual(warning.phase, .ambient)

        let mics = [MicSwitcherOption(id: "a", name: "Yeti", isSelected: true)]
        let plain = GlassPillMenuContent.mics(mics, pendingName: nil)
        let noisy = GlassPillMenuContent.mics(mics, pendingName: nil, isNoisy: warning.isActive)
        XCTAssertEqual(noisy.size.height, plain.size.height + GlassPillMenuContent.noteHeight)
        XCTAssertEqual(GlassPillMenuContent.micsNote(pendingName: nil, isNoisy: true), RecordingNoiseCopy.note)
        XCTAssertNil(GlassPillMenuContent.micsNote(pendingName: nil, isNoisy: false))
        XCTAssertNotEqual(
            GlassPillMenuContent.micsNote(pendingName: "AirPods", isNoisy: true),
            RecordingNoiseCopy.note,
            "a mic just picked is the answer to the noise"
        )
    }

    // MARK: - What ends it

    func testSpeakingOverTheBedClearsNoticeAndCue() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.updateNoiseWarning(for: Self.loudBed)
        XCTAssertTrue(coordinator.noiseWarning.isAnnouncing, "the bed alone changes nothing")
        coordinator.updateNoiseWarning(for: Self.speechOverBed)
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)

        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.noiseWarning.expire()
        coordinator.updateNoiseWarning(for: Self.speechOverBed)
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear, "and from the quiet cue")
    }

    func testTheCueGoesWhenTheNoiseStops() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.updateNoiseWarning(for: Self.window(Array(repeating: 0.1, count: 20)))
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)
    }

    func testYourWordsClearIt() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.recordingLiveText = "  "
        XCTAssertTrue(coordinator.noiseWarning.isActive)
        coordinator.recordingLiveText = "hello"
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)
        coordinator.warnIfNoisy(Self.loudBed)
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear, "words are out: there is nothing to warn about")
    }

    func testTheEndOfTheRecordingClearsIt() {
        for expires in [false, true] {
            let coordinator = recordingCoordinator()
            coordinator.warnIfNoisy(Self.loudBed)
            if expires { coordinator.noiseWarning.expire() }
            // Level ticks are still the same recording.
            coordinator.setState(.recording(mode: .dictation, level: 0.31, elapsed: 2))
            XCTAssertTrue(coordinator.noiseWarning.isActive)
            coordinator.setState(.processing(progress: 0, stage: "Transcribing…"))
            XCTAssertEqual(coordinator.noiseWarning.phase, .clear)
        }
    }

    // MARK: - Precedence

    func testTheRunawayCountdownBeatsTheNotice() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.runawayWarningHint = "No voice detected — saving in 25s"
        XCTAssertFalse(coordinator.noiseWarning.isAnnouncing)
        XCTAssertEqual(coordinator.effectiveRecordingHint, "No voice detected — saving in 25s")

        let counting = recordingCoordinator()
        counting.runawayWarningHint = "No voice detected — saving in 25s"
        counting.warnIfNoisy(Self.loudBed)
        XCTAssertEqual(counting.noiseWarning.phase, .ambient)
        XCTAssertEqual(spoken, [])
    }

    func testAMicWarningKeepsTheTextSlotAndEndsTheNotice() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.recordingHint = "Microphone dropped out and was reconnected. A moment may be missing."
        XCTAssertEqual(coordinator.noiseWarning.phase, .ambient)
        coordinator.updateNoiseWarning(for: Self.loudBed)
        XCTAssertNotNil(coordinator.recordingHint, "noise alone does not wipe it")
        coordinator.updateNoiseWarning(for: Self.speechOverBed)
        XCTAssertNil(coordinator.recordingHint)
    }

    func testModelStatusSettlesAnAnnouncingNotice() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        XCTAssertTrue(coordinator.noiseWarning.isAnnouncing)
        coordinator.setModelStatus(PillModelStatus(
            id: UUID(),
            kind: .warmingWhileListening(modelID: "parakeet-v3", modelName: "Parakeet v3")
        ))
        XCTAssertEqual(coordinator.noiseWarning.phase, .ambient)
    }

    func testCommandListeningKeepsWarningAndThinkingClearsIt() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        coordinator.setState(.command(stage: .listening(level: 0.3, elapsed: 2)))
        XCTAssertTrue(coordinator.noiseWarning.isActive)
        coordinator.setState(.command(stage: .thinking(status: "Working")))
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)
    }

    // MARK: - Drawing

    func testWhereEachIndicatorSaysIt() {
        XCTAssertEqual(RecordingNoiseSurface.resolve(style: .bottomPill, layout: .glass), .glassDrop)
        for layout in [BottomPillLayout.classic, .compact, .minimal] {
            XCTAssertEqual(RecordingNoiseSurface.resolve(style: .bottomPill, layout: layout), .card)
        }
        XCTAssertEqual(RecordingNoiseSurface.resolve(style: .notch, layout: .glass), .card)
        XCTAssertEqual(RecordingNoiseSurface.resolve(style: .caretDot, layout: .glass), .unannounced)
    }

    func testTheDropIsOneQuietRowThatHoldsItsWords() {
        let drop = GlassPillMenuContent.noise
        XCTAssertEqual(drop.size.height, GlassPillMetrics.height)
        XCTAssertLessThanOrEqual(drop.size.width, GlassPillMenuContent.wordsMaxWidth)
        XCTAssertTrue(drop.prefersCentredMenu)
        XCTAssertFalse(drop.isInteractive, "clicks pass through to what is behind")

        let words = NSHostingView(
            rootView: Text(RecordingNoiseCopy.title)
                .font(.system(size: 12, weight: .medium))
                .fixedSize()
        )
        XCTAssertLessThanOrEqual(words.fittingSize.width + 2 * GlassPillMenuContent.wordsInset - 1, drop.size.width)
    }

    func testTheListeningPillStays144WideInALoudRoom() {
        let coordinator = recordingCoordinator()
        func width() -> CGFloat {
            let row = HStack(spacing: GlassPillMetrics.gap) {
                GlassPillModelDisc(mark: .vendor(.nvidia))
                GlassPillWaveform(mode: .live, accent: .green).frame(width: GlassPillMetrics.waveformWidth)
                GlassPillRecordingSlot(coordinator: coordinator, glyph: .mic)
            }
            .padding(GlassPillMetrics.inset)
            return NSHostingView(rootView: row).fittingSize.width
        }
        XCTAssertEqual(width(), 144, accuracy: 0.01)
        coordinator.warnIfNoisy(Self.loudBed)
        XCTAssertEqual(width(), 144, accuracy: 0.01)
        coordinator.noiseWarning.expire()
        XCTAssertEqual(width(), 144, accuracy: 0.01)
    }

    func testTheHoverModelSaysWhichMenuThePointerHolds() {
        let hover = GlassPillHoverModel()
        hover.setResting(.waveform)
        XCTAssertNil(hover.heldZone, "out by itself")
        hover.showing(.noise)
        XCTAssertTrue(hover.isReturning(.noise))
        hover.hoverMenu(true)
        XCTAssertEqual(hover.heldZone, .waveform)
        XCTAssertFalse(hover.isReturning(.noise))
        hover.hover(.mic, true)
        XCTAssertEqual(hover.heldZone, .mic)
        hover.close(immediately: true)
        XCTAssertFalse(hover.isHeld)
        XCTAssertNil(hover.heldZone)
    }

    func testMicMenuLatchesNoiseStateWhileOpen() {
        let hover = GlassPillHoverModel()
        hover.open(.mic)
        XCTAssertFalse(hover.micMenuShowsNoise(liveIsNoisy: false))
        XCTAssertFalse(hover.micMenuShowsNoise(liveIsNoisy: true), "noise appearing while open must not shift rows")

        hover.close(immediately: true)
        hover.open(.mic)
        XCTAssertTrue(hover.micMenuShowsNoise(liveIsNoisy: true))
        XCTAssertTrue(hover.micMenuShowsNoise(liveIsNoisy: false), "noise clearing while open must not shift rows")
    }

    func testNoisyMicMenuWithSixDevicesFitsPanelAndTopMarginBothDirections() {
        let options = (0..<6).map { idx in
            MicSwitcherOption(id: "mic-\(idx)", name: "Mic \(idx)", isSelected: idx == 5)
        }
        let visible = GlassPillMenuContent.visibleMicOptions(options, hasNote: true)
        XCTAssertEqual(visible.count, 4)
        XCTAssertTrue(visible.contains(where: { $0.id == "mic-5" && $0.isSelected }))

        let menu = GlassPillMenuContent.mics(options, pendingName: nil, isNoisy: true)
        let pillSize = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let geometry = GlassPillMenuGeometry(zone: .mic, pillSize: pillSize, menuSize: menu.size)
        let dropReach = abs(geometry.menuRect.minY)
        XCTAssertLessThanOrEqual(dropReach, GlassPillGooShape.Margins.pill.top)
        XCTAssertLessThanOrEqual(dropReach, GlassPillGooShape.Margins.pillBelow.bottom)
        XCTAssertLessThanOrEqual(
            dropReach + GlassPillMetrics.height + BottomDictationPillController.shadowBottomPadding,
            BottomDictationPillController.panelSize.height
        )
    }

    func testRecognizedSpeechClearsAndSuppressesNoiseWarningWithoutLiveText() {
        let coordinator = recordingCoordinator()
        coordinator.warnIfNoisy(Self.loudBed)
        XCTAssertTrue(coordinator.noiseWarning.isAnnouncing)
        XCTAssertNil(coordinator.recordingLiveText)

        coordinator.noteRecognizedRecordingSpeech("   ")
        XCTAssertTrue(coordinator.noiseWarning.isAnnouncing)

        coordinator.noteRecognizedRecordingSpeech("hello")
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)
        XCTAssertTrue(coordinator.hasRecognizedRecordingSpeech)

        coordinator.warnIfNoisy(Self.loudBed)
        XCTAssertEqual(coordinator.noiseWarning.phase, .clear)

        coordinator.setState(.processing(progress: 0, stage: "Transcribing…"))
        XCTAssertFalse(coordinator.hasRecognizedRecordingSpeech)
    }

    func testGlassCircleUsesNativeGlassDropAndShowsNoiseCue() {
        XCTAssertEqual(
            RecordingNoiseSurface.resolve(style: .bottomPill, layout: .glass, glassPillForm: .circle),
            .glassDrop
        )
        XCTAssertEqual(
            RecordingNoiseSurface.resolve(style: .bottomPill, layout: .glass, glassPillForm: .capsule),
            .glassDrop
        )
        XCTAssertTrue(GlassCircleMenuContent.noise.isCentred)
        XCTAssertFalse(GlassCircleMenuContent.noise.isInteractive)
        XCTAssertEqual(GlassCircleMenuContent.noise.size, RecordingNoiseLayout.dropSize)

        let model = GlassCirclePresentationModel()
        model.renderedState = .recording(mode: .dictation, level: 0.3, elapsed: 2)
        model.noiseWarningPhase = .announcing
        if case .root(_, _, _, _, _, _, _, let micNoisy) = model.rootMenuContent(isFullMenu: false) {
            XCTAssertTrue(micNoisy)
        } else {
            XCTFail("Expected root menu with ambient mic noise cue")
        }

        // Clearing noise hides the Circle mic footer note without shifting row allocation.
        let options = (0..<6).map { idx in
            MicSwitcherOption(id: "c-mic-\(idx)", name: "Mic \(idx)", isSelected: idx == 5)
        }
        let noisyCircle = GlassCircleMenuContent.mics(options, pendingName: nil, isNoisy: true, reservesNoteSpace: true)
        let clearedCircle = GlassCircleMenuContent.mics(options, pendingName: nil, isNoisy: false, reservesNoteSpace: true)
        XCTAssertEqual(noisyCircle.size, clearedCircle.size)
        XCTAssertNil(GlassPillMenuContent.micsNote(pendingName: nil, isNoisy: false))
    }

    func testClearedNoiseKeepsReservedFooterHeightWhileHidingText() {
        let options = (0..<6).map { idx in
            MicSwitcherOption(id: "r-mic-\(idx)", name: "Mic \(idx)", isSelected: idx == 5)
        }
        let noisy = GlassPillMenuContent.mics(options, pendingName: nil, isNoisy: true, reservesNoteSpace: true)
        let cleared = GlassPillMenuContent.mics(options, pendingName: nil, isNoisy: false, reservesNoteSpace: true)
        XCTAssertEqual(noisy.size, cleared.size)
        XCTAssertEqual(GlassPillMenuContent.micsNote(pendingName: nil, isNoisy: true), RecordingNoiseCopy.note)
        XCTAssertNil(GlassPillMenuContent.micsNote(pendingName: nil, isNoisy: false))
    }

    func testQuietOpenMicMenuDoesNotSuppressAnnouncementForever() {
        let warning = RecordingNoiseWarning()
        warning.syncGlassInteraction(activeZone: .mic, micMenuShowsNoise: false)
        warning.announce()
        XCTAssertEqual(warning.phase, .announcing)
        XCTAssertTrue(warning.isHovered, "paused while quiet mic menu is open")

        warning.syncGlassInteraction(activeZone: nil, micMenuShowsNoise: false)
        XCTAssertFalse(warning.isHovered)
        warning.expire()
        XCTAssertEqual(warning.phase, .ambient)

        let shownWarning = RecordingNoiseWarning()
        shownWarning.syncGlassInteraction(activeZone: .mic, micMenuShowsNoise: true)
        shownWarning.announce()
        XCTAssertEqual(shownWarning.phase, .ambient)
    }

    func testVoiceOverOpenedMicMenuIsNotReplacedByNoiseAnnouncement() {
        let hover = GlassPillHoverModel()
        hover.open(.mic)
        XCTAssertFalse(hover.isHeld)
        XCTAssertEqual(hover.interactiveZone, .mic)

        hover.setResting(.waveform)
        XCTAssertEqual(hover.zone, .mic)
        XCTAssertTrue(hover.isOpen)

        hover.close()
        XCTAssertEqual(hover.zone, .waveform)
        XCTAssertTrue(hover.isOpen)
        XCTAssertTrue(hover.isOpenedByResting)
    }

    func testAnnouncingIntoAlreadyHeldMicMenuSettlesImmediately() {
        let warning = RecordingNoiseWarning()
        warning.pointer(on: .mic)
        warning.announce()
        XCTAssertEqual(warning.phase, .ambient)

        warning.pointer(on: nil)
        XCTAssertEqual(warning.phase, .ambient)
    }

    func testHoveringWaveformThenLeavingRestoresRestingAndAllowsExpiry() async throws {
        let hover = GlassPillHoverModel()
        let warning = RecordingNoiseWarning()
        hover.setResting(.waveform)
        warning.announce()
        warning.syncGlassInteraction(activeZone: hover.interactiveZone, micMenuShowsNoise: false)
        XCTAssertNil(hover.interactiveZone)

        // Hovering the resting waveform directly, then leaving, must restore resting origin.
        hover.hover(.waveform, true)
        warning.syncGlassInteraction(activeZone: hover.interactiveZone, micMenuShowsNoise: false)
        XCTAssertEqual(hover.interactiveZone, .waveform)
        XCTAssertTrue(warning.isHovered)

        hover.hover(.waveform, false)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(60))
        XCTAssertTrue(hover.isOpen)
        XCTAssertTrue(hover.isOpenedByResting)
        XCTAssertNil(hover.interactiveZone)
        warning.syncGlassInteraction(activeZone: hover.interactiveZone, micMenuShowsNoise: false)
        XCTAssertFalse(warning.isHovered)
        warning.expire()
        XCTAssertEqual(warning.phase, .ambient)

        // Returning from another menu to the resting waveform must also restore resting origin.
        warning.clear()
        warning.announce()
        hover.hover(.mic, true)
        XCTAssertEqual(hover.interactiveZone, .mic)

        hover.hover(.mic, false)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(60))
        XCTAssertEqual(hover.zone, .waveform)
        XCTAssertTrue(hover.isOpenedByResting)
        XCTAssertNil(hover.interactiveZone)
        warning.syncGlassInteraction(activeZone: hover.interactiveZone, micMenuShowsNoise: false)
        XCTAssertFalse(warning.isHovered)
        warning.expire()
        XCTAssertEqual(warning.phase, .ambient)
    }

    func testQuietMicCardDefersNoticeUntilDismissal() {
        let popover = MicSwitcherPopoverController.shared
        let savedHover = popover.onCardHoverChanged
        defer {
            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            popover.dismiss()
            popover.onCardHoverChanged = savedHover
        }

        let owner = UUID()
        let info = RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false)
        let anchor = (rect: CGRect(x: 100, y: 100, width: 40, height: 24), edge: FloatingTooltipEdge.above)
        var hoverEvents: [Bool] = []
        popover.onCardHoverChanged = { hoverEvents.append($0) }

        popover.beginHover(info, anchorScreenRect: anchor.rect, edge: anchor.edge, owner: owner)
        XCTAssertTrue(popover.isPresented)
        popover.syncNoiseNotice(.announcing, info: info, anchor: anchor)
        XCTAssertEqual(hoverEvents, [true])
        XCTAssertTrue(popover.isPresented)

        popover.dismiss()
        XCTAssertEqual(hoverEvents, [true, false])
        XCTAssertTrue(popover.isPresented, "deferred notice appears once quiet card closes")

        popover.syncNoiseNotice(.clear, info: info, anchor: anchor)
        XCTAssertFalse(popover.isPresented)

        hoverEvents.removeAll()
        popover.beginHover(info, anchorScreenRect: anchor.rect, edge: anchor.edge, owner: owner)
        popover.syncNoiseNotice(.announcing, info: info, anchor: anchor)
        XCTAssertEqual(hoverEvents, [true])

        popover.syncNoiseNotice(.clear, info: info, anchor: anchor)
        XCTAssertEqual(hoverEvents, [true, false])
        popover.dismiss()
        XCTAssertFalse(popover.isPresented, "cleared noise must not present a stale deferred notice")
    }

    func testMicMenuOnlyDisplaysNoiseFooterWhenOptionsExistAndNoPendingPick() {
        let options = [MicSwitcherOption(id: "mic-1", name: "Built-in Mic", isSelected: true)]
        XCTAssertFalse(GlassPillMenuContent.micsShowsNoiseFooter(options: [], pendingName: nil, isNoisy: true))
        XCTAssertFalse(GlassPillMenuContent.micsShowsNoiseFooter(options: options, pendingName: "Yeti", isNoisy: true))
        XCTAssertFalse(GlassPillMenuContent.micsShowsNoiseFooter(options: options, pendingName: nil, isNoisy: false))
        XCTAssertTrue(GlassPillMenuContent.micsShowsNoiseFooter(options: options, pendingName: nil, isNoisy: true))

        let warning = RecordingNoiseWarning()
        warning.announce()
        warning.syncGlassInteraction(activeZone: .mic, micMenuShowsNoise: false)
        XCTAssertEqual(warning.phase, .announcing, "empty or pending-pick mic menus must not settle the notice")
        XCTAssertTrue(warning.isHovered)
    }

    func testDraggingCancelsDeferredQuietCardNotice() {
        let popover = MicSwitcherPopoverController.shared
        let savedHover = popover.onCardHoverChanged
        defer {
            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            popover.dismiss()
            popover.onCardHoverChanged = savedHover
        }

        let owner = UUID()
        let info = RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false)
        let anchor = (rect: CGRect(x: 100, y: 100, width: 40, height: 24), edge: FloatingTooltipEdge.above)
        var hoverEvents: [Bool] = []
        popover.onCardHoverChanged = { hoverEvents.append($0) }

        popover.beginHover(info, anchorScreenRect: anchor.rect, edge: anchor.edge, owner: owner)
        popover.syncNoiseNotice(.announcing, info: info, anchor: anchor)
        XCTAssertEqual(hoverEvents, [true])

        popover.dismissNotice()
        XCTAssertEqual(hoverEvents, [true, false])

        popover.dismiss()
        XCTAssertFalse(popover.isPresented, "dragging must cancel any deferred notice")
    }

    func testDeferredNotchNoticeUsesExpandedNoiseAnchorOverFallbackAnchor() {
        let closedNotch = CGRect(x: 600, y: 868, width: 200, height: 32)
        let expandedNotch = CGRect(x: 600, y: 828, width: 200, height: 72)
        let adjustedNotch = RecordingNoiseSurface.adjustedAnchor(
            (closedNotch, .below),
            style: .notch,
            openNotchHeight: 72
        )
        XCTAssertEqual(adjustedNotch.rect, expandedNotch)
        XCTAssertEqual(adjustedNotch.edge, .below)

        let adjustedPill = RecordingNoiseSurface.adjustedAnchor(
            (closedNotch, .above),
            style: .bottomPill,
            openNotchHeight: 72
        )
        XCTAssertEqual(adjustedPill.rect, closedNotch)
        XCTAssertEqual(adjustedPill.edge, .above)

        let popover = MicSwitcherPopoverController.shared
        let savedHover = popover.onCardHoverChanged
        let savedFallback = popover.fallbackAnchorProvider
        let savedNoise = popover.noiseAnchorProvider
        defer {
            popover.setIndicatorDragging(false)
            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            popover.dismiss()
            popover.onCardHoverChanged = savedHover
            popover.fallbackAnchorProvider = savedFallback
            popover.noiseAnchorProvider = savedNoise
        }

        let owner = UUID()
        let info = RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false)
        popover.fallbackAnchorProvider = { (closedNotch, .below) }
        popover.noiseAnchorProvider = { (expandedNotch, .below) }

        popover.beginHover(info, anchorScreenRect: expandedNotch, edge: .below, owner: owner)
        popover.syncNoiseNotice(.announcing, info: info, anchor: (expandedNotch, .below))
        popover.dismiss()
        XCTAssertTrue(popover.isPresented)
        XCTAssertEqual(popover.anchorScreenRect, expandedNotch)

        popover.syncNoiseNotice(.clear, info: info, anchor: nil)
        popover.noiseAnchorProvider = { nil }
        popover.beginHover(info, anchorScreenRect: expandedNotch, edge: .below, owner: owner)
        popover.syncNoiseNotice(.announcing, info: info, anchor: (expandedNotch, .below))
        popover.dismiss()
        XCTAssertFalse(popover.isPresented, "nil noise anchor must not fall back to stale geometry")
    }

    func testDragStartingBeforeAnnouncementSuppressesStandaloneNotice() {
        let popover = MicSwitcherPopoverController.shared
        let savedHover = popover.onCardHoverChanged
        let savedNoise = popover.noiseAnchorProvider
        defer {
            popover.setIndicatorDragging(false)
            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            popover.dismiss()
            popover.onCardHoverChanged = savedHover
            popover.noiseAnchorProvider = savedNoise
        }

        let info = RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false)
        let anchor = (rect: CGRect(x: 100, y: 100, width: 40, height: 24), edge: FloatingTooltipEdge.above)
        popover.noiseAnchorProvider = { anchor }

        popover.setIndicatorDragging(true)
        popover.syncNoiseNotice(.announcing, info: info, anchor: anchor)
        XCTAssertFalse(popover.isPresented)

        popover.setIndicatorDragging(false)
        XCTAssertFalse(popover.isPresented)

        popover.syncNoiseNotice(.clear, info: info, anchor: nil)
        popover.syncNoiseNotice(.announcing, info: info, anchor: anchor)
        XCTAssertTrue(popover.isPresented)
    }

    func testLeavingCardSurfaceDismissesStandaloneAndDeferredNotices() {
        let popover = MicSwitcherPopoverController.shared
        let savedHover = popover.onCardHoverChanged
        let savedNoise = popover.noiseAnchorProvider
        defer {
            popover.setIndicatorDragging(false)
            popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
            popover.dismiss()
            popover.onCardHoverChanged = savedHover
            popover.noiseAnchorProvider = savedNoise
        }

        let owner = UUID()
        let info = RecordingMicrophoneInfo(name: "Built-in Mic", reason: nil, isFallback: false)
        let initialAnchor = (rect: CGRect(x: 100, y: 100, width: 120, height: 34), edge: FloatingTooltipEdge.above)
        let movedAnchor = (rect: CGRect(x: 320, y: 140, width: 120, height: 34), edge: FloatingTooltipEdge.above)
        var hoverEvents: [Bool] = []
        popover.onCardHoverChanged = { hoverEvents.append($0) }
        popover.noiseAnchorProvider = { initialAnchor }

        popover.syncNoiseNotice(.announcing, info: info, anchor: initialAnchor)
        XCTAssertTrue(popover.isPresented)
        XCTAssertEqual(popover.anchorScreenRect, initialAnchor.rect)

        popover.syncNoiseSurface(anchor: movedAnchor)
        XCTAssertTrue(popover.isPresented)
        XCTAssertEqual(popover.anchorScreenRect, movedAnchor.rect)

        popover.syncNoiseSurface(anchor: nil)
        XCTAssertFalse(popover.isPresented)
        XCTAssertFalse(popover.hasNoiseNotice)

        popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
        hoverEvents.removeAll()
        popover.beginHover(info, anchorScreenRect: initialAnchor.rect, edge: initialAnchor.edge, owner: owner)
        popover.syncNoiseNotice(.announcing, info: info, anchor: initialAnchor)
        XCTAssertEqual(hoverEvents, [true])
        XCTAssertTrue(popover.hasNoiseNotice)

        popover.syncNoiseSurface(anchor: nil)
        XCTAssertFalse(popover.hasNoiseNotice)
        XCTAssertEqual(hoverEvents, [true, false])

        popover.dismiss()
        XCTAssertFalse(popover.isPresented)

        popover.syncNoiseNotice(.clear, info: nil, anchor: nil)
        popover.syncNoiseNotice(.announcing, info: info, anchor: initialAnchor)
        popover.toggleExpanded()
        XCTAssertTrue(popover.isPresented)
        XCTAssertTrue(popover.isExpanded)
        XCTAssertTrue(popover.hasNoiseNotice)

        popover.syncNoiseSurface(anchor: nil)
        XCTAssertFalse(popover.isPresented)
        XCTAssertFalse(popover.isExpanded)
        XCTAssertFalse(popover.hasNoiseNotice)
    }

    func testClearResetsMicFooterSuppressionForNextRecording() {
        let warning = RecordingNoiseWarning()
        warning.syncGlassInteraction(activeZone: .mic, micMenuShowsNoise: true)
        warning.announce()
        XCTAssertEqual(warning.phase, .ambient)

        warning.clear()
        XCTAssertEqual(warning.phase, .clear)

        warning.announce()
        XCTAssertEqual(warning.phase, .announcing)
    }
}
