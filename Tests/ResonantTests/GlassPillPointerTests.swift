import AppKit
import SwiftUI
import XCTest
@testable import Resonant

/// The Glass pill's hover menus must stay open on the way from a part of
/// the pill, across the pill and the neck, into the rows, and a click on a
/// row must pick it. These drive that sequence: the geometry, the hover
/// model, and the real controller, panel and view with a pointer we place.
@MainActor
final class GlassPillPointerTests: XCTestCase {
    // MARK: - Geometry

    private static let pill = CGRect(x: 211.5, y: 164, width: 177.5, height: 34)

    /// The map the view reports for a listening pill at `pill`, with `zone`'s menu out.
    private static func map(open zone: GlassPillZone?, rows: Int = 3) -> GlassPillPointerMap {
        let size = CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: rows))
        var zones: [GlassPillZone: CGRect] = [:]
        for part in [GlassPillZone.model, .waveform, .mic] {
            let anchor = GlassPillMenuGeometry(zone: part, pillSize: pill.size, menuSize: size).anchor
            zones[part] = anchor.offsetBy(dx: pill.minX, dy: pill.minY)
        }
        var map = GlassPillPointerMap(pill: pill, zones: zones)
        if let zone {
            let rect = GlassPillMenuGeometry(zone: zone, pillSize: pill.size, menuSize: size).menuRect
            map.menu = CGRect(
                x: pill.minX + rect.minX,
                y: pill.minY + rect.minY,
                width: rect.width,
                height: rect.height + GlassPillMenuGeometry.gap
            )
        }
        return map
    }

    func testEveryPointOnTheWayFromAPartToItsMenuIsInside() {
        for zone in [GlassPillZone.model, .waveform, .mic] {
            let map = Self.map(open: zone)
            let start = map.zones[zone]!
            XCTAssertEqual(map.target(at: CGPoint(x: start.midX, y: start.midY)), .zone(zone))
            // Straight up from the part to the top row, half a point at a time:
            // the pill's own padding, the neck, the menu. Never a dead zone.
            var y = start.midY
            while y > map.menu.minY + 1 {
                XCTAssertNotEqual(map.target(at: CGPoint(x: start.midX, y: y)), .outside, "\(zone) y=\(y)")
                y -= 0.5
            }
            // And diagonally, to the far end of the top row.
            let far = CGPoint(x: zone == .mic ? map.menu.minX + 8 : map.menu.maxX - 8, y: map.menu.minY + 8)
            for step in 0...200 {
                let t = CGFloat(step) / 200
                let point = CGPoint(x: start.midX + (far.x - start.midX) * t, y: start.midY + (far.y - start.midY) * t)
                // A diagonal may cut the corner beside the pill, below the menu's overhang.
                if point.y >= map.menu.maxY, !map.pill.contains(point) { continue }
                XCTAssertNotEqual(map.target(at: point), .outside, "\(zone) diagonal t=\(t)")
            }
        }
    }

    func testPointerMapTellsPartsFromThePillFromOutside() {
        let map = Self.map(open: .model)
        // Between the model disc and the waveform, and in the pill's padding.
        XCTAssertEqual(map.target(at: CGPoint(x: Self.pill.minX + 31, y: Self.pill.midY)), .inside)
        XCTAssertEqual(map.target(at: CGPoint(x: Self.pill.minX + 17, y: Self.pill.minY + 2)), .inside)
        XCTAssertEqual(map.target(at: CGPoint(x: Self.pill.maxX - 17, y: Self.pill.midY)), .zone(.mic))
        // Off the pill, off the menu.
        XCTAssertEqual(map.target(at: CGPoint(x: Self.pill.minX - 30, y: Self.pill.midY)), .outside)
        XCTAssertEqual(map.target(at: CGPoint(x: Self.pill.midX, y: map.menu.minY - 4)), .outside)
        XCTAssertEqual(map.target(at: CGPoint(x: Self.pill.midX, y: Self.pill.maxY + 3)), .outside)
        // Closed: where the menu was is outside again.
        let closed = Self.map(open: nil)
        XCTAssertEqual(closed.target(at: CGPoint(x: Self.pill.midX, y: Self.pill.minY - 20)), .outside)
    }

    func testPointerMapPreferenceMergesItsParts() {
        var value = GlassPillPointerMapKey.defaultValue
        GlassPillPointerMapKey.reduce(value: &value) { GlassPillPointerMap(zones: [.model: CGRect(x: 1, y: 1, width: 21, height: 21)]) }
        GlassPillPointerMapKey.reduce(value: &value) { GlassPillPointerMap(pill: Self.pill) }
        GlassPillPointerMapKey.reduce(value: &value) { GlassPillPointerMap(zones: [.mic: CGRect(x: 90, y: 1, width: 21, height: 21)]) }
        GlassPillPointerMapKey.reduce(value: &value) { GlassPillPointerMap(menu: .zero) }
        XCTAssertEqual(value.pill, Self.pill)
        XCTAssertEqual(Set(value.zones.keys), [.model, .mic])
        XCTAssertTrue(value.menu.isEmpty)
    }

    func testCanvasPointFlipsScreenCoordinatesIntoThePanel() {
        let panel = CGRect(x: 420, y: 80, width: 600, height: 210)
        // The panel's bottom left on screen is the canvas's bottom left.
        XCTAssertEqual(
            BottomDictationPillController.canvasPoint(mouseInScreen: CGPoint(x: 420, y: 80), panelFrame: panel, containerHeight: 210),
            CGPoint(x: 0, y: 210)
        )
        XCTAssertEqual(
            BottomDictationPillController.canvasPoint(mouseInScreen: CGPoint(x: 648.5, y: 80 + 210 - 181), panelFrame: panel, containerHeight: 210),
            CGPoint(x: 228.5, y: 181)
        )
        // Round trip with the pill rect the tracking area uses.
        let local = BottomDictationPillController.pillRectInAppKitView(pillFrameInTopLeftHost: Self.pill, containerHeight: 210)
        let onScreen = CGPoint(x: panel.minX + local.midX, y: panel.minY + local.midY)
        let canvas = BottomDictationPillController.canvasPoint(mouseInScreen: onScreen, panelFrame: panel, containerHeight: 210)
        XCTAssertEqual(canvas.x, Self.pill.midX, accuracy: 0.001)
        XCTAssertEqual(canvas.y, Self.pill.midY, accuracy: 0.001)
    }

    func testPanelTakesTheMouseForAsLongAsThePointerIsOnThePillOrItsMenu() {
        // Enters the pill, crosses into the menu (inside all the way), leaves.
        var ignoring = true
        for inside in [false, true, true, true, true] {
            let outcome = BottomDictationPillController.evaluatePointerMove(
                currentlyIgnoringMouseEvents: ignoring,
                pointerInsidePill: inside,
                forcesInteractiveForError: false
            )
            ignoring = outcome.ignoresMouseEvents
            XCTAssertEqual(ignoring, !inside)
        }
        let left = BottomDictationPillController.evaluatePointerMove(
            currentlyIgnoringMouseEvents: false,
            pointerInsidePill: false,
            forcesInteractiveForError: false
        )
        XCTAssertTrue(left.ignoresMouseEvents, "clicks outside pass through again")
        XCTAssertTrue(left.shouldClearPointerInside)
    }

    // MARK: - Hover model

    func testMenuStaysOpenFromDiscAcrossThePillAndNeckIntoTheRows() async throws {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.setPointerMap(Self.map(open: nil))
        let disc = Self.map(open: nil).zones[.model]!
        let start = CGPoint(x: disc.midX, y: disc.midY)

        hover.pointerMoved(to: CGPoint(x: 40, y: 40))
        XCTAssertFalse(hover.isOpen)
        hover.pointerMoved(to: start)
        XCTAssertTrue(hover.isOpen, "opens on the same event, no delay")
        XCTAssertEqual(hover.zone, .model)

        // The view answers with the menu's rest rect; the per-view hover of
        // the disc ends as the pointer leaves it. Neither may close the menu.
        hover.hover(.model, true)
        let open = Self.map(open: .model)
        hover.setPointerMap(open)
        let top = open.menu.minY + 18
        var y = start.y
        while y > top {
            y -= 3
            if y < disc.minY { hover.hover(.model, false) }
            hover.pointerMoved(to: CGPoint(x: start.x, y: y))
            XCTAssertTrue(hover.isOpen, "y=\(y)")
            try await Task.sleep(for: .milliseconds(12))
        }
        // Rest on a row for longer than the close grace.
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertTrue(hover.isOpen)
        XCTAssertEqual(hover.zone, .model)

        // Leaving everything closes after the grace beat, not before.
        hover.pointerMoved(to: CGPoint(x: 40, y: 40))
        XCTAssertTrue(hover.isOpen)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertFalse(hover.isOpen)
    }

    func testMenuSurvivesAPointerMoveThatArrivesBeforeTheMenusFrame() async throws {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.setPointerMap(Self.map(open: nil))
        let disc = Self.map(open: nil).zones[.model]!
        hover.pointerMoved(to: CGPoint(x: disc.midX, y: disc.midY))
        // Straight into the neck before the view has reported the menu.
        hover.pointerMoved(to: CGPoint(x: disc.midX, y: Self.pill.minY - 6))
        XCTAssertTrue(hover.isOpen, "the grace beat covers it")
        hover.setPointerMap(Self.map(open: .model))
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertTrue(hover.isOpen, "the menu's frame arrived: the pointer is on its neck")
    }

    func testMovingToAnotherPartSlidesTheDropAndAPartOnlyOpensOnArrival() async throws {
        let hover = GlassPillHoverModel()
        let closed = Self.map(open: nil)
        hover.setPointerMap(closed)
        let model = closed.zones[.model]!
        let mic = closed.zones[.mic]!
        hover.pointerMoved(to: CGPoint(x: model.midX, y: model.midY))
        hover.setPointerMap(Self.map(open: .model))
        // Along the pill, between the parts: still the model's menu.
        hover.pointerMoved(to: CGPoint(x: model.maxX + 3, y: model.midY))
        XCTAssertEqual(hover.zone, .model)
        XCTAssertTrue(hover.isOpen)
        hover.pointerMoved(to: CGPoint(x: mic.midX, y: mic.midY))
        XCTAssertEqual(hover.zone, .mic)
        XCTAssertTrue(hover.isOpen)

        // The state changed under the pointer: the menu goes, and resting or
        // wiggling on the same part does not bring it back by itself.
        hover.close(immediately: true)
        hover.setPointerMap(closed)
        hover.pointerMoved(to: CGPoint(x: mic.midX + 1, y: mic.midY))
        XCTAssertFalse(hover.isOpen)
        XCTAssertNil(hover.zone)
        // Leaving and coming back does.
        hover.pointerMoved(to: CGPoint(x: mic.midX, y: Self.pill.maxY + 30))
        hover.pointerMoved(to: CGPoint(x: mic.midX, y: mic.midY))
        XCTAssertEqual(hover.zone, .mic)
        XCTAssertTrue(hover.isOpen)
    }

    func testPointerElsewhereDoesNotCloseAMenuOpenedWithoutIt() async throws {
        // VoiceOver's "Change microphone" opens the menu with no pointer near.
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.setPointerMap(Self.map(open: nil))
        hover.open(.mic)
        hover.pointerMoved(to: CGPoint(x: 20, y: 20))
        hover.pointerMoved(to: CGPoint(x: 24, y: 22))
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertTrue(hover.isOpen)
    }

    func testAMenuBelongsToItsRowNotToWhatHappensWhileListening() {
        typealias Pill = BottomDictationPill
        let listening = Pill.glassMenuScope(for: .recording(mode: .dictation, level: 0, elapsed: 0), activity: nil, showsCard: false)
        XCTAssertEqual(listening, .row(.listening))
        // Louder, later, another mode's listening row, a follow-up: same row.
        XCTAssertEqual(Pill.glassMenuScope(for: .recording(mode: .dictation, level: 0.9, elapsed: 42), activity: nil, showsCard: false), listening)
        XCTAssertEqual(Pill.glassMenuScope(for: .command(stage: .listening(level: 0.3, elapsed: 2)), activity: nil, showsCard: false), listening)
        // Transcribing and done are other rows; a card or idle has no menu.
        XCTAssertEqual(Pill.glassMenuScope(for: .processing(progress: 0, stage: "Transcribing"), activity: nil, showsCard: false), .row(.working))
        XCTAssertEqual(Pill.glassMenuScope(for: .done(text: "Hi"), activity: nil, showsCard: false), .row(.done))
        XCTAssertEqual(Pill.glassMenuScope(for: .idle, activity: nil, showsCard: false), BottomDictationPill.GlassMenuScope.none)
        XCTAssertEqual(Pill.glassMenuScope(for: .idle, activity: nil, showsCard: true), BottomDictationPill.GlassMenuScope.none)
    }

    // MARK: - The real controller, panel and view

    func testPointerFromDiscIntoTheMenuKeepsItOpenAndAClickPicksTheModel() async throws {
        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let disc = try XCTUnwrap(hover.pointerMap.zones[.model], "the view reported its parts")

            pill.move(to: CGPoint(x: 30, y: 30))
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "click-through away from the pill")
            XCTAssertFalse(hover.isOpen)

            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            XCTAssertFalse(pill.panel.ignoresMouseEvents)
            XCTAssertTrue(hover.isOpen, "opens on the same pointer event")
            XCTAssertEqual(hover.zone, .model)

            try await pill.settle { !hover.pointerMap.menu.isEmpty }
            let menu = hover.pointerMap.menu
            XCTAssertTrue(pill.controller.pillFrameInHostForTesting.contains(menu.insetBy(dx: 1, dy: 1)), "the menu is inside the panel's pointer rect")
            XCTAssertGreaterThan(menu.minY, 0, "and inside the panel")

            // Up through the pill's padding and the neck into the second row,
            // while the things that happen during dictation keep happening.
            let row = CGPoint(
                x: disc.midX + 40,
                y: menu.minY + GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowHeight * 1.5
            )
            let steps = 30
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                pill.coordinator.setState(.recording(mode: .dictation, level: Float((step * 37) % 100) / 100, elapsed: Double(step) * 0.1))
                pill.coordinator.liveMeter.audioLevel = Float((step * 53) % 100) / 100
                if step % 3 == 0 { pill.coordinator.recordingLiveText = String(repeating: "word ", count: step / 3) }
                if step == 8 { pill.coordinator.recordingLiveText = nil }
                if step == 10 || step == 18 { pill.coordinator.recordingLocked.toggle() }
                pill.move(to: CGPoint(x: disc.midX + (row.x - disc.midX) * t, y: disc.midY + (row.y - disc.midY) * t))
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertTrue(hover.isOpen, "step \(step)")
                XCTAssertEqual(hover.zone, .model, "step \(step)")
                XCTAssertFalse(pill.panel.ignoresMouseEvents, "step \(step)")
            }
            // Longer on the row than the close grace, with updates still arriving.
            for step in 0..<12 {
                pill.coordinator.liveMeter.audioLevel = Float(step % 5) / 5
                pill.coordinator.recordingLiveText = "still talking \(step)"
                try await Task.sleep(for: .milliseconds(30))
                pill.move(to: row)
                XCTAssertTrue(hover.isOpen)
                XCTAssertFalse(pill.panel.ignoresMouseEvents)
            }

            // The pill moved a little with the lock; take the row from where the menu is now.
            try await pill.settle { !hover.pointerMap.menu.isEmpty }
            let now = hover.pointerMap.menu
            let target = CGPoint(x: now.midX, y: now.minY + GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowHeight * 1.5)
            pill.move(to: target)
            XCTAssertEqual(pill.registry.active?.id, "parakeet-tdt-0.6b-v3")
            pill.click(at: target)
            try await pill.settle { pill.registry.active?.id == "cohere-transcribe-q8" }
            XCTAssertEqual(pill.registry.active?.id, "cohere-transcribe-q8", "the click reached the row and picked it")
            XCTAssertFalse(hover.isOpen, "picked: the menu goes back")

            // The menu's frame leaves the pointer rect; the pointer is where a
            // row was, so the panel is click-through again.
            try await pill.settle { hover.pointerMap.menu.isEmpty }
            pill.move(to: target)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "clicks pass through where the menu was")
            XCTAssertFalse(hover.isOpen)
        }
    }

    func testMicMenuStaysOpenAndAClickSwitchesTheMic() async throws {
        let switcher = MicSwitcherPopoverController.shared
        let savedOptions = switcher.optionsProvider
        let savedSelect = switcher.onSelect
        defer {
            switcher.optionsProvider = savedOptions
            switcher.onSelect = savedSelect
        }
        var picked: [String] = []
        switcher.optionsProvider = {
            [
                MicSwitcherOption(id: "built-in", name: "MacBook Pro Microphone", isSelected: true),
                MicSwitcherOption(id: "yeti", name: "Yeti Stereo Microphone", isSelected: false),
            ]
        }
        switcher.onSelect = { id in
            picked.append(id)
            return true
        }

        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let mic = try XCTUnwrap(hover.pointerMap.zones[.mic])
            pill.move(to: CGPoint(x: mic.midX, y: mic.midY))
            XCTAssertTrue(hover.isOpen)
            XCTAssertEqual(hover.zone, .mic)
            try await pill.settle { !hover.pointerMap.menu.isEmpty }
            let menu = hover.pointerMap.menu
            let row = CGPoint(x: mic.midX - 60, y: menu.minY + GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowHeight * 1.5)
            for step in 1...20 {
                let t = CGFloat(step) / 20
                pill.coordinator.liveMeter.audioLevel = Float(step % 4) / 4
                pill.move(to: CGPoint(x: mic.midX + (row.x - mic.midX) * t, y: mic.midY + (row.y - mic.midY) * t))
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertTrue(hover.isOpen, "step \(step)")
                XCTAssertFalse(pill.panel.ignoresMouseEvents, "step \(step)")
            }
            pill.click(at: row)
            try await pill.settle { !picked.isEmpty }
            XCTAssertEqual(picked, ["yeti"])
            XCTAssertFalse(hover.isOpen)
        }
    }

    func testMovingAlongThePillSlidesFromTheModelMenuToTheMicMenuAndLeavingCloses() async throws {
        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let model = try XCTUnwrap(hover.pointerMap.zones[.model])
            let mic = try XCTUnwrap(hover.pointerMap.zones[.mic])
            MicSwitcherPopoverController.shared.optionsProvider = {
                [MicSwitcherOption(id: "built-in", name: "MacBook Pro Microphone", isSelected: true)]
            }
            defer { MicSwitcherPopoverController.shared.optionsProvider = nil }

            pill.move(to: CGPoint(x: model.midX, y: model.midY))
            XCTAssertEqual(hover.zone, .model)
            for step in 1...16 {
                let t = CGFloat(step) / 16
                pill.move(to: CGPoint(x: model.midX + (mic.midX - model.midX) * t, y: model.midY))
                try await Task.sleep(for: .milliseconds(15))
                XCTAssertTrue(hover.isOpen, "step \(step)")
                XCTAssertFalse(pill.panel.ignoresMouseEvents)
            }
            XCTAssertEqual(hover.zone, .mic)

            pill.move(to: CGPoint(x: mic.midX + 120, y: mic.midY))
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "off the pill: click-through at once")
            XCTAssertTrue(hover.isOpen, "the menu waits its grace beat")
            try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(150))
            XCTAssertFalse(hover.isOpen)
        }
    }

    // MARK: - Harness

    @MainActor
    private final class LivePill {
        let controller: BottomDictationPillController
        let coordinator: NotchCoordinator
        let registry: ModelRegistry
        let panel: NSPanel
        var pointer = CGPoint(x: -10_000, y: -10_000)

        init(controller: BottomDictationPillController, coordinator: NotchCoordinator, registry: ModelRegistry, panel: NSPanel) {
            self.controller = controller
            self.coordinator = coordinator
            self.registry = registry
            self.panel = panel
        }

        /// A canvas point (top left origin) on screen.
        func screenPoint(_ canvas: CGPoint) -> CGPoint {
            CGPoint(x: panel.frame.minX + canvas.x, y: panel.frame.minY + panel.frame.height - canvas.y)
        }

        /// What the mouse-moved monitors and the tracking area do on a move.
        func move(to canvas: CGPoint) {
            pointer = screenPoint(canvas)
            controller.handlePointerMoved()
        }

        /// A real mouse down and up, through the panel's own event dispatch.
        func click(at canvas: CGPoint) {
            let inWindow = CGPoint(x: canvas.x, y: panel.frame.height - canvas.y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(
                    with: type,
                    location: inWindow,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                )!
                panel.sendEvent(event)
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            }
        }

        func settle(timeout: Duration = .seconds(2), _ condition: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while !condition(), clock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
        }
    }

    /// The real `BottomDictationPillController` with its panel on screen, a
    /// locked dictation in progress, three models on this Mac, and the
    /// pointer wherever the test puts it.
    private func withLivePill(_ body: (LivePill) async throws -> Void) async throws {
        let settings = SettingsManager.shared
        let savedModel = settings.selectedModelId
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedLivePreview = settings.liveTranscriptPreviewEnabled
        defer {
            settings.selectedModelId = savedModel
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.liveTranscriptPreviewEnabled = savedLivePreview
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.liveTranscriptPreviewEnabled = false
        try XCTSkipUnless(settings.bottomPillLayout == .glass, "the Glass layout is not offered")
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to put the panel on")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlassPillPointer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = ModelRegistry(
            adapters: [
                PointerStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3"),
                PointerStubTranscriber(id: "cohere-transcribe-q8", displayName: "Cohere Transcribe"),
                PointerStubTranscriber(id: "qwen3-asr-0.6b", displayName: "Qwen3 ASR"),
            ],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.select(id: "parakeet-tdt-0.6b-v3", persistSelection: false)
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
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
        let coordinator = appState.notchCoordinator
        coordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        try await registry.prepareActive(source: .appLaunch)

        let controller = BottomDictationPillController(coordinator: coordinator, appState: appState)
        controller.pointerLocationProvider = { CGPoint(x: -10_000, y: -10_000) }
        controller.setup()
        defer {
            controller.teardown()
            appState.shutdown()
        }
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        coordinator.recordingLocked = true

        let panel = try XCTUnwrap(controller.panelForTesting)
        let pill = LivePill(controller: controller, coordinator: coordinator, registry: registry, panel: panel)
        controller.pointerLocationProvider = { [unowned pill] in pill.pointer }
        try await pill.settle {
            controller.isPanelVisibleForTesting
                && !controller.pillFrameInHostForTesting.isEmpty
                && controller.glassHoverForTesting.pointerMap.zones[.mic] != nil
        }
        try XCTSkipUnless(controller.isPanelVisibleForTesting, "the panel could not be shown here")
        XCTAssertEqual(registry.active?.id, "parakeet-tdt-0.6b-v3")
        try await body(pill)
    }
}

private final class PointerStubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Pointer test transcriber"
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
