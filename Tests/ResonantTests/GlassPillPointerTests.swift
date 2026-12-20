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
                pointerInsidePill: inside
            )
            ignoring = outcome.ignoresMouseEvents
            XCTAssertEqual(ignoring, !inside)
        }
        let left = BottomDictationPillController.evaluatePointerMove(
            currentlyIgnoringMouseEvents: false,
            pointerInsidePill: false
        )
        XCTAssertTrue(left.ignoresMouseEvents, "clicks outside pass through again")
        XCTAssertTrue(left.shouldHideTooltips)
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

    func testPointerMovesUseCachedScreenTopologyUntilInvalidated() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to put the panel on")
        let settings = SettingsManager.shared
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedPinned = settings.pinnedDisplayId
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.pinnedDisplayId = savedPinned
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.pinnedDisplayId = nil

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlassPillTopologyCache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = ModelRegistry(
            adapters: [PointerStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")],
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
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })
        try await registry.prepareActive(source: .appLaunch)

        var topologyQueries = 0
        let sampleEntry = BottomDictationPillController.ScreenTopologyEntry(
            displayID: NSScreen.screens[0].displayID,
            frame: NSScreen.screens[0].frame,
            visibleFrame: NSScreen.screens[0].visibleFrame
        )
        let controller = BottomDictationPillController(
            coordinator: appState.notchCoordinator,
            appState: appState,
            screenTopologyProvider: {
                topologyQueries += 1
                return [sampleEntry]
            }
        )
        var pointer = CGPoint(x: sampleEntry.frame.midX, y: sampleEntry.frame.midY)
        controller.pointerLocationProvider = { pointer }
        controller.setup()
        defer {
            controller.teardown()
            appState.shutdown()
        }

        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        for _ in 0..<40 where !(controller.isPanelVisibleForTesting && !controller.pillFrameInHostForTesting.isEmpty) {
            try await Task.sleep(for: .milliseconds(15))
        }
        try XCTSkipUnless(controller.isPanelVisibleForTesting, "the panel could not be shown here")

        let queriesBeforeMoves = topologyQueries
        for offset in 0..<20 {
            pointer = CGPoint(x: sampleEntry.frame.midX + CGFloat(offset), y: sampleEntry.frame.midY)
            controller.handlePointerMoved()
        }
        XCTAssertEqual(topologyQueries, max(1, queriesBeforeMoves))
        let countAfterMoves = topologyQueries

        controller.repositionForDisplayChange()
        controller.handlePointerMoved()
        XCTAssertEqual(topologyQueries, countAfterMoves + 1)
    }

    // MARK: - Dragging & Positioning

    func testBottomPillGeometryDefaultClampingSnapAndFlip() {
        let visible = CGRect(x: 0, y: 76, width: 1440, height: 860)
        let glassSize = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)

        let defaultPlacement = BottomPillGeometry.resolvePlacement(
            normalized: BottomPillGeometry.defaultPosition,
            referencePillSize: glassSize,
            visibleFrame: visible
        )
        XCTAssertEqual(defaultPlacement.menuDirection, .above)
        XCTAssertEqual(defaultPlacement.panelOrigin, BottomDictationPillController.panelOrigin(for: visible))
        XCTAssertTrue(BottomPillGeometry.isDefaultPosition(BottomPillGeometry.defaultPosition))
        XCTAssertFalse(BottomPillGeometry.isDefaultPosition(CGPoint(x: 0.25, y: 0)))

        XCTAssertEqual(BottomPillGeometry.clampedNormalized(CGPoint(x: -1, y: 2)), CGPoint(x: 0, y: 1))
        XCTAssertEqual(
            BottomPillGeometry.clampedNormalized(CGPoint(x: CGFloat.nan, y: CGFloat.infinity)),
            BottomPillGeometry.defaultPosition
        )

        let travel = BottomPillGeometry.travelRect(pillSize: glassSize, visibleFrame: visible)
        XCTAssertEqual(
            BottomPillGeometry.snapped(CGPoint(x: 0.01, y: 0.49), travelSize: travel.size),
            CGPoint(x: 0, y: 0.5)
        )
        XCTAssertEqual(
            BottomPillGeometry.snapped(CGPoint(x: 0.99, y: 0.99), travelSize: travel.size),
            CGPoint(x: 1, y: 1)
        )
        XCTAssertEqual(
            BottomPillGeometry.snapped(CGPoint(x: 0.30, y: 0.72), travelSize: travel.size),
            CGPoint(x: 0.30, y: 0.72)
        )

        // Top-right flips hover menus below and limits right overhang to stay onscreen.
        let topRight = BottomPillGeometry.resolvePlacement(
            normalized: CGPoint(x: 1, y: 1),
            referencePillSize: glassSize,
            visibleFrame: visible
        )
        XCTAssertEqual(topRight.menuDirection, .below)
        XCTAssertEqual(topRight.pillRect.maxX, visible.maxX - BottomPillGeometry.edgeInset)
        XCTAssertEqual(topRight.pillRect.maxY, visible.maxY - BottomPillGeometry.edgeInset)
        XCTAssertEqual(
            topRight.availableRightOverhang,
            BottomPillGeometry.edgeInset - BottomPillGeometry.menuScreenInset
        )

        // Wide card parked on the left edge stays clamped inside the visible frame.
        let wideCard = BottomPillGeometry.resolvePlacement(
            normalized: CGPoint(x: 0, y: 0),
            referencePillSize: glassSize,
            actualPillSize: CGSize(width: 440, height: 120),
            visibleFrame: visible
        )
        XCTAssertEqual(wideCard.pillRect.minX, visible.minX + BottomPillGeometry.edgeInset)
        XCTAssertEqual(wideCard.pillRect.minY, visible.minY + BottomPillGeometry.edgeInset)
    }

    func testGlassMenuGeometryBelowAndClampedOverhangAndMirroredOutline() {
        let pillSize = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let menuSize = CGSize(
            width: GlassPillMenuGeometry.width,
            height: GlassPillMenuGeometry.menuHeight(rows: 3)
        )

        let geometry = GlassPillMenuGeometry(
            zone: .model,
            pillSize: pillSize,
            menuSize: menuSize,
            availableLeftOverhang: 4,
            availableRightOverhang: 800
        )
        XCTAssertEqual(geometry.menuRect.minY, -(GlassPillMenuGeometry.gap + menuSize.height))
        XCTAssertEqual(geometry.menuRect.minX, -4)

        let rightEdge = GlassPillMenuGeometry(
            zone: .model,
            pillSize: pillSize,
            menuSize: menuSize,
            availableLeftOverhang: 800,
            availableRightOverhang: 4
        )
        XCTAssertEqual(rightEdge.menuRect.maxX, pillSize.width + 4)

        let blob = GlassPillBlob.settled(GlassPillMenuPlacement(geometry))
        let reveal = blob.reveal(edge: .below)
        XCTAssertEqual(reveal.edge, .below)
        XCTAssertEqual(reveal.rowOpacity(0, of: 3), 1, accuracy: 0.001)
        XCTAssertEqual(reveal.rowOffset(0, of: 3), 0, accuracy: 0.001)

        let partial = GlassPillBlob(placement: GlassPillMenuPlacement(geometry), rise: 0.45, spread: 0.5)
        let partialReveal = partial.reveal(edge: .below)
        XCTAssertGreaterThanOrEqual(partialReveal.rowOpacity(0, of: 3), partialReveal.rowOpacity(2, of: 3))
        XCTAssertLessThanOrEqual(partialReveal.rowOffset(2, of: 3), 0)

        let shapeBounds = CGRect(
            x: 0,
            y: 0,
            width: pillSize.width + 2 * GlassPillGooShape.sideMargin,
            height: pillSize.height + GlassPillGooShape.topMargin
        )
        let shape = GlassPillGooShape(
            cornerRadius: GlassPillMetrics.cornerRadius,
            blob: blob,
            margins: .pillBelow,
            edge: .below
        )
        let pathBounds = shape.path(in: shapeBounds).cgPath.boundingBoxOfPath
        XCTAssertGreaterThan(pathBounds.maxY, pillSize.height + GlassPillMenuGeometry.gap)
        XCTAssertLessThanOrEqual(pathBounds.minY, 1)

        let litBounds = GlassPillSurface.litBounds(
            in: shapeBounds.size,
            blob: blob,
            margins: .pillBelow,
            edge: .below
        )
        XCTAssertGreaterThan(litBounds.maxY, pillSize.height + GlassPillMenuGeometry.gap)
    }

    func testBottomPillGeometryRoundTripsNonReferenceSizesAndZeroTravelFallback() {
        let visible = CGRect(x: 0, y: 76, width: 1440, height: 860)
        let glassRef = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)

        // Zero travel length must fall back to each axis's own default (0.5, 0).
        XCTAssertEqual(
            BottomPillGeometry.snapped(CGPoint(x: 0.25, y: 0.75), travelSize: .zero),
            BottomPillGeometry.defaultPosition
        )

        // Working row (89x34) and wide card (440x120) must round-trip without drift.
        let cases: [(CGSize, CGPoint)] = [
            (CGSize(width: 89, height: 34), CGPoint(x: 312, y: 240)),
            (CGSize(width: 440, height: 120), CGPoint(x: 256, y: 200)),
            // Near top edge (.below anchoring matches maxY rather than minY).
            (CGSize(width: 440, height: 120), CGPoint(x: 256, y: visible.maxY - BottomPillGeometry.edgeInset - 120)),
        ]
        for (actualSize, dropOrigin) in cases {
            let droppedRect = CGRect(origin: dropOrigin, size: actualSize)
            let refOrigin = BottomPillGeometry.referenceOrigin(
                forActualPillRect: droppedRect,
                referencePillSize: glassRef,
                visibleFrame: visible
            )
            let normalized = BottomPillGeometry.normalized(
                pillOrigin: refOrigin,
                pillSize: glassRef,
                visibleFrame: visible
            )
            let resolved = BottomPillGeometry.resolvePlacement(
                normalized: normalized,
                referencePillSize: glassRef,
                actualPillSize: actualSize,
                visibleFrame: visible
            )
            XCTAssertEqual(resolved.pillRect.origin.x, dropOrigin.x, accuracy: 1)
            XCTAssertEqual(resolved.pillRect.origin.y, dropOrigin.y, accuracy: 1)
        }
    }

    func testSettingsManagerPersistsAndClampsBottomPillPosition() {
        let settings = SettingsManager.shared
        let saved = settings.bottomPillPosition
        defer { settings.bottomPillPosition = saved }

        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("bottomPillPositionX"))
        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("bottomPillPositionY"))

        settings.bottomPillPosition = CGPoint(x: 1.4, y: -0.3)
        XCTAssertEqual(settings.bottomPillPosition, CGPoint(x: 1, y: 0))

        settings.bottomPillPosition = CGPoint(x: 0.25, y: 0.75)
        settings.persistUserDefaultsBackedValues()
        XCTAssertEqual(AppDefaults.suite.double(forKey: "bottomPillPositionX"), 0.25, accuracy: 0.0001)
        XCTAssertEqual(AppDefaults.suite.double(forKey: "bottomPillPositionY"), 0.75, accuracy: 0.0001)
    }

    func testDraggingPillMovesPersistsAndResetRestoresDefault() async throws {
        try await withLivePill { pill in
            try await pill.settle { !pill.controller.pillBodyFrameInHostForTesting.isEmpty }
            let body = pill.controller.pillBodyFrameInHostForTesting
            let initialOrigin = pill.panel.frame.origin

            pill.drag(
                from: CGPoint(x: body.midX, y: body.midY),
                byScreenDelta: CGPoint(x: -140, y: 180)
            )
            try await pill.settle {
                !BottomPillGeometry.isDefaultPosition(SettingsManager.shared.bottomPillPosition)
            }
            XCTAssertFalse(BottomPillGeometry.isDefaultPosition(SettingsManager.shared.bottomPillPosition))
            XCTAssertNotEqual(pill.panel.frame.origin, initialOrigin)
            XCTAssertFalse(pill.controller.isDraggingForTesting)

            pill.appState.resetBottomPillPosition()
            try await pill.settle {
                abs(pill.panel.frame.origin.x - initialOrigin.x) <= 1
                    && abs(pill.panel.frame.origin.y - initialOrigin.y) <= 1
            }
            XCTAssertTrue(BottomPillGeometry.isDefaultPosition(SettingsManager.shared.bottomPillPosition))
            XCTAssertEqual(pill.panel.frame.origin.x, initialOrigin.x, accuracy: 1)
            XCTAssertEqual(pill.panel.frame.origin.y, initialOrigin.y, accuracy: 1)
        }
    }

    func testDraggingFromOpenHoverMenuDoesNotMovePill() async throws {
        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let disc = try XCTUnwrap(hover.pointerMap.zones[.model])
            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            try await pill.settle { !hover.pointerMap.menu.isEmpty }

            let initialOrigin = pill.panel.frame.origin
            let menu = hover.pointerMap.menu
            let menuRow = CGPoint(x: menu.midX, y: menu.minY + GlassPillMenuGeometry.padding + 12)
            pill.drag(from: menuRow, byScreenDelta: CGPoint(x: 90, y: 120))
            XCTAssertEqual(pill.panel.frame.origin, initialOrigin)
            XCTAssertFalse(pill.controller.isDraggingForTesting)
        }
    }

    func testDraggingPillToTopFlipsMenuDirectionBelowAndPicksRow() async throws {
        try await withLivePill { pill in
            try await pill.settle { !pill.controller.pillBodyFrameInHostForTesting.isEmpty }
            let body = pill.controller.pillBodyFrameInHostForTesting
            let screen = try XCTUnwrap(pill.panel.screen ?? NSScreen.main)
            let dragY = screen.visibleFrame.maxY - pill.panel.frame.minY + 100

            pill.drag(
                from: CGPoint(x: body.midX, y: body.midY),
                byScreenDelta: CGPoint(x: 0, y: dragY)
            )
            try await pill.settle {
                pill.controller.menuDirectionForTesting == .below
                    && !pill.controller.isDraggingForTesting
                    && (pill.controller.glassHoverForTesting.pointerMap.zones[.model]?.maxY ?? .infinity)
                        < pill.panel.frame.height / 2
            }
            XCTAssertEqual(pill.controller.menuDirectionForTesting, .below)

            let hover = pill.controller.glassHoverForTesting
            let disc = try XCTUnwrap(hover.pointerMap.zones[.model])
            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            XCTAssertTrue(hover.isOpen)
            XCTAssertEqual(hover.zone, .model)

            try await pill.settle {
                hover.isOpen && !hover.isAnimating && !hover.pointerMap.menu.isEmpty
            }
            XCTAssertTrue(hover.isOpen)
            XCTAssertFalse(hover.isAnimating)
            XCTAssertFalse(hover.pointerMap.menu.isEmpty)
            let menu = hover.pointerMap.menu
            XCTAssertGreaterThan(menu.minY, disc.maxY)

            let target = CGPoint(
                x: menu.midX,
                y: menu.minY + GlassPillMenuGeometry.gap + GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowHeight * 1.5
            )
            pill.move(to: target)
            XCTAssertTrue(hover.isOpen)
            pill.click(at: target)
            try await pill.settle { pill.registry.active?.id == "cohere-transcribe-q8" }
            XCTAssertEqual(pill.registry.active?.id, "cohere-transcribe-q8")
        }
    }

    func testDisconnectedPinnedDisplayKeepsCrossDisplayDropOnTargetScreen() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to put the panel on")
        let settings = SettingsManager.shared
        let savedModel = settings.selectedModelId
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedCircle = settings.glassCircleEnabled
        let savedLivePreview = settings.liveTranscriptPreviewEnabled
        let savedPosition = settings.bottomPillPosition
        let savedPinned = settings.pinnedDisplayId
        defer {
            settings.selectedModelId = savedModel
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.glassCircleEnabled = savedCircle
            settings.liveTranscriptPreviewEnabled = savedLivePreview
            settings.bottomPillPosition = savedPosition
            settings.pinnedDisplayId = savedPinned
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = false
        settings.liveTranscriptPreviewEnabled = false
        settings.bottomPillPosition = BottomPillGeometry.defaultPosition
        settings.pinnedDisplayId = 9_999_999
        try XCTSkipUnless(settings.bottomPillLayout == .glass, "the Glass layout is not offered")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlassPillDisconnectedPin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = ModelRegistry(
            adapters: [PointerStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")],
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

        let real = NSScreen.screens[0]
        let primary = BottomDictationPillController.ScreenTopologyEntry(
            displayID: real.displayID,
            frame: real.frame,
            visibleFrame: real.visibleFrame
        )
        let secondary = BottomDictationPillController.ScreenTopologyEntry(
            displayID: 9_999_991,
            frame: real.frame.offsetBy(dx: real.frame.width, dy: 0),
            visibleFrame: real.visibleFrame.offsetBy(dx: real.frame.width, dy: 0)
        )
        let controller = BottomDictationPillController(
            coordinator: coordinator,
            appState: appState,
            screenTopologyProvider: { [primary, secondary] }
        )
        controller.pointerLocationProvider = { CGPoint(x: -10_000, y: -10_000) }
        controller.setup()
        defer {
            controller.teardown()
            appState.shutdown()
        }
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        coordinator.recordingLocked = true

        let panel = try XCTUnwrap(controller.panelForTesting)
        let pill = LivePill(
            controller: controller,
            coordinator: coordinator,
            registry: registry,
            appState: appState,
            panel: panel
        )
        controller.pointerLocationProvider = { [unowned pill] in pill.pointer }
        try await pill.settle {
            controller.isPanelVisibleForTesting && !controller.pillBodyFrameInHostForTesting.isEmpty
        }
        try XCTSkipUnless(controller.isPanelVisibleForTesting, "the panel could not be shown here")

        let body = controller.pillBodyFrameInHostForTesting
        pill.drag(
            from: CGPoint(x: body.midX, y: body.midY),
            byScreenDelta: CGPoint(x: primary.frame.width, y: 120)
        )
        try await pill.settle {
            !controller.isDraggingForTesting && panel.frame.midX >= secondary.visibleFrame.minX
        }
        XCTAssertGreaterThanOrEqual(panel.frame.midX, secondary.visibleFrame.minX)

        // Subsequent updates while pointer rests on primary must keep the pill on secondary.
        let panelOriginAfterDrop = panel.frame.origin
        pill.pointer = CGPoint(x: primary.frame.minX + 10, y: primary.frame.minY + 10)
        settings.bottomPillPosition = CGPoint(x: 0.6, y: 0.4)
        try await pill.settle { panel.frame.origin != panelOriginAfterDrop }
        XCTAssertGreaterThanOrEqual(panel.frame.midX, secondary.visibleFrame.minX)
    }

    func testBottomPillGeometrySeamAwareDragAcrossDisplays() {
        let left = BottomPillGeometry.DragScreenBounds(
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 835)
        )
        let right = BottomPillGeometry.DragScreenBounds(
            frame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1440, y: 40, width: 1440, height: 835)
        )
        let pillSize = CGSize(width: 180, height: 34)

        // Crossing the right seam of `left` is unclamped in X while outer edges stay clamped.
        let crossingRight = BottomPillGeometry.clampedDragPillOrigin(
            CGPoint(x: 1380, y: 200),
            pillSize: pillSize,
            screen: left,
            allScreens: [left, right]
        )
        XCTAssertEqual(crossingRight.x, 1380)

        let outerLeft = BottomPillGeometry.clampedDragPillOrigin(
            CGPoint(x: -50, y: 200),
            pillSize: pillSize,
            screen: left,
            allScreens: [left, right]
        )
        XCTAssertEqual(outerLeft.x, left.visibleFrame.minX + BottomPillGeometry.edgeInset)

        // Crossing the left seam of `right` is unclamped in X while outer right edge clamps.
        let crossingLeft = BottomPillGeometry.clampedDragPillOrigin(
            CGPoint(x: 1400, y: 200),
            pillSize: pillSize,
            screen: right,
            allScreens: [left, right]
        )
        XCTAssertEqual(crossingLeft.x, 1400)

        let outerRight = BottomPillGeometry.clampedDragPillOrigin(
            CGPoint(x: 2800, y: 200),
            pillSize: pillSize,
            screen: right,
            allScreens: [left, right]
        )
        XCTAssertEqual(outerRight.x, right.visibleFrame.maxX - BottomPillGeometry.edgeInset - pillSize.width)

        // Misaligned seam: only Y coordinates spanning the neighbor's height unlock X across the seam.
        let raisedRight = BottomPillGeometry.DragScreenBounds(
            frame: CGRect(x: 1440, y: 450, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1440, y: 450, width: 1440, height: 875)
        )
        let outsideSeamSpan = BottomPillGeometry.clampedDragPillOrigin(
            CGPoint(x: 1380, y: 100),
            pillSize: pillSize,
            screen: left,
            allScreens: [left, raisedRight]
        )
        XCTAssertEqual(outsideSeamSpan.x, left.visibleFrame.maxX - BottomPillGeometry.edgeInset - pillSize.width)

        let insideSeamSpan = BottomPillGeometry.clampedDragPillOrigin(
            CGPoint(x: 1380, y: 600),
            pillSize: pillSize,
            screen: left,
            allScreens: [left, raisedRight]
        )
        XCTAssertEqual(insideSeamSpan.x, 1380)

        // Circle and Orb reuse the same span-gated seam clamping with their own edge insets.
        let circleSize = CGSize(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
        let circleAcross = BottomPillGeometry.clampedDragOrigin(
            CGPoint(x: 1430.5, y: 200),
            size: circleSize,
            edgeInset: GlassCircleMetrics.edgeInset,
            screen: left,
            allScreens: [left, right],
            roundCoordinates: false
        )
        XCTAssertEqual(circleAcross.x, 1430.5)
        let circleClamped = BottomPillGeometry.clampedDragOrigin(
            CGPoint(x: -5, y: 200),
            size: circleSize,
            edgeInset: GlassCircleMetrics.edgeInset,
            screen: left,
            allScreens: [left, right],
            roundCoordinates: false
        )
        XCTAssertEqual(circleClamped.x, left.visibleFrame.minX + GlassCircleMetrics.edgeInset)

        let orbSize = CGSize(width: 32, height: 32)
        let orbAcross = BottomPillGeometry.clampedDragOrigin(
            CGPoint(x: 1425, y: 200),
            size: orbSize,
            edgeInset: GlassOrbGeometry.edgeInset,
            screen: left,
            allScreens: [left, right]
        )
        XCTAssertEqual(orbAcross.x, 1425)
        let orbClamped = BottomPillGeometry.clampedDragOrigin(
            CGPoint(x: -5, y: 200),
            size: orbSize,
            edgeInset: GlassOrbGeometry.edgeInset,
            screen: left,
            allScreens: [left, right]
        )
        XCTAssertEqual(orbClamped.x, left.visibleFrame.minX + GlassOrbGeometry.edgeInset)
    }

    func testDraggingPinnedAndUnpinnedPillAcrossDisplaysUpdatesPinnedDisplay() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to put the panel on")
        let settings = SettingsManager.shared
        let savedModel = settings.selectedModelId
        let savedStyle = settings.dictationIndicatorStyle
        let savedLayout = settings.bottomPillLayout
        let savedCircle = settings.glassCircleEnabled
        let savedLivePreview = settings.liveTranscriptPreviewEnabled
        let savedPosition = settings.bottomPillPosition
        let savedPinned = settings.pinnedDisplayId
        defer {
            settings.selectedModelId = savedModel
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.glassCircleEnabled = savedCircle
            settings.liveTranscriptPreviewEnabled = savedLivePreview
            settings.bottomPillPosition = savedPosition
            settings.pinnedDisplayId = savedPinned
        }

        let real = NSScreen.screens[0]
        let primary = BottomDictationPillController.ScreenTopologyEntry(
            displayID: real.displayID,
            frame: real.frame,
            visibleFrame: real.visibleFrame
        )
        let secondaryID: CGDirectDisplayID = 9_999_992
        let secondary = BottomDictationPillController.ScreenTopologyEntry(
            displayID: secondaryID,
            frame: real.frame.offsetBy(dx: real.frame.width, dy: 0),
            visibleFrame: real.visibleFrame.offsetBy(dx: real.frame.width, dy: 0)
        )

        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = false
        settings.liveTranscriptPreviewEnabled = false
        settings.bottomPillPosition = BottomPillGeometry.defaultPosition
        settings.pinnedDisplayId = nil
        try XCTSkipUnless(settings.bottomPillLayout == .glass, "the Glass layout is not offered")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GlassPillCrossDrag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = ModelRegistry(
            adapters: [PointerStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")],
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

        let controller = BottomDictationPillController(
            coordinator: coordinator,
            appState: appState,
            screenTopologyProvider: { [primary, secondary] }
        )
        controller.pointerLocationProvider = { CGPoint(x: -10_000, y: -10_000) }
        controller.setup()
        defer {
            controller.teardown()
            appState.shutdown()
        }
        coordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        coordinator.recordingLocked = true

        let panel = try XCTUnwrap(controller.panelForTesting)
        let pill = LivePill(
            controller: controller,
            coordinator: coordinator,
            registry: registry,
            appState: appState,
            panel: panel
        )
        controller.pointerLocationProvider = { [unowned pill] in pill.pointer }
        try await pill.settle {
            controller.isPanelVisibleForTesting && !controller.pillBodyFrameInHostForTesting.isEmpty
        }
        try XCTSkipUnless(controller.isPanelVisibleForTesting, "the panel could not be shown here")

        // 1. Same-screen drag while unpinned keeps pinnedDisplayId == nil.
        let body1 = controller.pillBodyFrameInHostForTesting
        pill.drag(
            from: CGPoint(x: body1.midX, y: body1.midY),
            byScreenDelta: CGPoint(x: 40, y: 60)
        )
        try await pill.settle { !controller.isDraggingForTesting }
        XCTAssertNil(settings.pinnedDisplayId)

        // 2. Cross-screen drag while unpinned (Follow Active Screen) moves the pill without switching global pin mode.
        let body2 = controller.pillBodyFrameInHostForTesting
        pill.drag(
            from: CGPoint(x: body2.midX, y: body2.midY),
            byScreenDelta: CGPoint(x: primary.frame.width, y: 0)
        )
        try await pill.settle {
            !controller.isDraggingForTesting && panel.frame.midX >= secondary.visibleFrame.minX
        }
        XCTAssertNil(settings.pinnedDisplayId)
        XCTAssertGreaterThanOrEqual(panel.frame.midX, secondary.visibleFrame.minX)

        // 3. Cross-screen drag while already pinned moves back to primary and updates pinnedDisplayId.
        settings.pinnedDisplayId = Int(secondaryID)
        let body3 = controller.pillBodyFrameInHostForTesting
        pill.drag(
            from: CGPoint(x: body3.midX, y: body3.midY),
            byScreenDelta: CGPoint(x: -primary.frame.width, y: 0)
        )
        try await pill.settle {
            !controller.isDraggingForTesting && settings.pinnedDisplayId == Int(primary.displayID)
        }
        XCTAssertEqual(settings.pinnedDisplayId, Int(primary.displayID))
        XCTAssertLessThan(panel.frame.midX, secondary.visibleFrame.minX)

        // 4. Unpinned grab on right side released just past seam lands on destination's left edge (not opposite right edge).
        settings.pinnedDisplayId = nil
        let body4 = controller.pillBodyFrameInHostForTesting
        pill.drag(
            from: CGPoint(x: body4.midX, y: body4.midY),
            byScreenDelta: CGPoint(x: primary.frame.maxX - panel.frame.midX - 110, y: 0)
        )
        try await pill.settle { !controller.isDraggingForTesting }
        let positionedBody = controller.pillBodyFrameInHostForTesting
        let rightGrabCanvasX = max(positionedBody.midX, positionedBody.maxX - 8)
        let grabScreenX = panel.frame.minX + rightGrabCanvasX
        let smallStepIntoSecondary = primary.frame.maxX - grabScreenX + 12
        pill.drag(
            from: CGPoint(x: rightGrabCanvasX, y: positionedBody.midY),
            byScreenDelta: CGPoint(x: smallStepIntoSecondary, y: 0)
        )
        try await pill.settle { !controller.isDraggingForTesting }
        XCTAssertNil(settings.pinnedDisplayId)
        XCTAssertGreaterThanOrEqual(panel.frame.midX, secondary.visibleFrame.minX)
        XCTAssertLessThan(panel.frame.midX, secondary.visibleFrame.midX)
    }

    func testMicroIndicatorResolveDropScreenPrefersOverlapAndNearestOverUnrelatedPrimary() {
        let unrelatedPrimary = MicroScreenSnapshot(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 835)
        )
        let leftSecondary = MicroScreenSnapshot(
            displayID: 2,
            frame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 1440, y: 40, width: 1440, height: 835)
        )
        let raisedTertiary = MicroScreenSnapshot(
            displayID: 3,
            frame: CGRect(x: 2880, y: 450, width: 1440, height: 900),
            visibleFrame: CGRect(x: 2880, y: 450, width: 1440, height: 875)
        )
        // Orb visual rect center lies in the dead-space gap below raisedTertiary,
        // overlapping leftSecondary across x = 2880.
        let seamOverlapRect = CGRect(x: 2864, y: 420, width: 32, height: 32)
        let matchedOverlap = MicroIndicatorAnchorResolver.resolveDropScreen(
            rect: seamOverlapRect,
            screens: [unrelatedPrimary, leftSecondary, raisedTertiary]
        )
        XCTAssertEqual(matchedOverlap?.displayID, leftSecondary.displayID)

        // Point completely in dead space still picks the nearest display rather than unrelatedPrimary.
        let deadSpacePoint = CGRect(x: 2950, y: 380, width: 1, height: 1)
        let matchedNearest = MicroIndicatorAnchorResolver.resolveDropScreen(
            rect: deadSpacePoint,
            screens: [unrelatedPrimary, leftSecondary, raisedTertiary]
        )
        XCTAssertEqual(matchedNearest?.displayID, raisedTertiary.displayID)
    }

    func testDraggingOverPillButtonDoesNotTriggerButtonAction() async throws {
        let settings = SettingsManager.shared
        let savedLabs = settings.labsAllIndicatorsEnabled
        let savedPrimed = settings.primedLanguages
        let savedLanguage = settings.transcriptionLanguage
        defer {
            settings.labsAllIndicatorsEnabled = savedLabs
            settings.primedLanguages = savedPrimed
            settings.transcriptionLanguage = savedLanguage
        }
        settings.labsAllIndicatorsEnabled = true
        settings.primedLanguages = ["en", "es"]
        settings.transcriptionLanguage = "en"

        try await withLivePill { pill in
            settings.bottomPillLayout = .compact
            try XCTSkipUnless(settings.bottomPillLayout == .compact, "Compact layout is not offered")
            try await pill.settle {
                !pill.controller.pillBodyFrameInHostForTesting.isEmpty
                    && pill.controller.pillBodyFrameInHostForTesting.width > 200
            }

            let body = pill.controller.pillBodyFrameInHostForTesting
            let initialOrigin = pill.panel.frame.origin
            let languageButtonPoint = CGPoint(x: body.maxX - 64, y: body.midY)

            pill.click(at: languageButtonPoint)
            try await pill.settle { settings.transcriptionLanguage == "es" }
            XCTAssertEqual(settings.transcriptionLanguage, "es", "clicking the chip toggles language")

            pill.drag(from: languageButtonPoint, byScreenDelta: CGPoint(x: 0, y: 120))
            try await pill.settle { !pill.controller.isDraggingForTesting }
            XCTAssertGreaterThan(pill.panel.frame.origin.y, initialOrigin.y)
            XCTAssertEqual(settings.transcriptionLanguage, "es", "dragging from the chip must not trigger it")
        }
    }

    func testEmptyRegionTwoCentimetersAboveClosedPillRemainsClickThroughAndTracksFullPanel() async throws {
        try await withLivePill { pill in
            let region = pill.controller.hitRegionInHostForTesting
            XCTAssertFalse(region.pill.isEmpty)

            // The tracking container must cover the full 600x210 panel so exiting
            // the pill into transparent panel space fires mouseMoved/mouseExited.
            let contentView = try XCTUnwrap(pill.panel.contentView)
            XCTAssertTrue(contentView.trackingAreas.contains { $0.options.contains(.inVisibleRect) })

            // ~2 cm (~80 pt) above the closed pill, well inside the 600x210 panel.
            let twoCmAbove = CGPoint(x: region.pill.midX, y: max(8, region.pill.minY - 80))
            pill.move(to: twoCmAbove)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            XCTAssertFalse(pill.panel.acceptsMouseMovedEvents)

            // Entering the pill accepts mouse events and enables mouse-moved tracking.
            pill.move(to: CGPoint(x: region.pill.midX, y: region.pill.midY))
            XCTAssertFalse(pill.panel.ignoresMouseEvents)
            XCTAssertTrue(pill.panel.acceptsMouseMovedEvents)

            // Moving back 2 cm above the closed pill immediately restores click-through.
            pill.move(to: twoCmAbove)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            XCTAssertFalse(pill.panel.acceptsMouseMovedEvents)
        }
    }

    func testEmptySideCornersNonInteractiveWordsAndMenuCloseRestoreClickThroughImmediately() async throws {
        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let disc = try XCTUnwrap(hover.pointerMap.zones[.model])
            let region = pill.controller.hitRegionInHostForTesting

            // Open the interactive models menu.
            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            try await pill.settle { !hover.pointerMap.menu.isEmpty }
            let menu = hover.pointerMap.menu
            XCTAssertFalse(pill.panel.ignoresMouseEvents)

            // Side corner beside the pill under the menu overhang is NOT inside pill or menu.
            let sideCorner = CGPoint(x: region.pill.minX - 10, y: region.pill.midY)
            XCTAssertTrue(menu.minX < region.pill.minX, "menu overhangs the pill horizontally")
            pill.move(to: sideCorner)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "empty corner beside pill must pass clicks through")

            // Move up into the open menu row -> interactive; close menu without moving pointer -> immediately click-through.
            let rowPoint = CGPoint(x: menu.midX, y: menu.minY + GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowHeight)
            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            pill.move(to: rowPoint)
            XCTAssertFalse(pill.panel.ignoresMouseEvents)
            hover.close()
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "closing menu while pointer sits above pill must restore click-through immediately")

            // Live words bubble is informational only and must stay click-through above the pill.
            SettingsManager.shared.liveTranscriptPreviewEnabled = true
            pill.coordinator.recordingLiveText = "Testing live words click through"
            try await pill.settle { hover.isOpen && hover.zone == .waveform && !hover.pointerMap.menu.isEmpty }
            let wordsMenu = hover.pointerMap.menu
            let wordsPoint = CGPoint(x: wordsMenu.midX, y: wordsMenu.midY)
            pill.move(to: wordsPoint)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "informational words drop stays click-through")
            pill.move(to: CGPoint(x: region.pill.midX, y: region.pill.midY))
            XCTAssertFalse(pill.panel.ignoresMouseEvents, "pill itself remains interactive")
        }
    }

    func testALoudRoomIsSaidAboveThePillWhichKeepsItsShape() async throws {
        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let noise = pill.coordinator.noiseWarning
            pill.coordinator.recordingLocked = false
            pill.coordinator.setState(.recording(mode: .dictation, level: 0.3, elapsed: 0))
            let body = { pill.controller.pillBodyFrameInHostForTesting }
            try await pill.settle { abs(body().width - GlassPillMetrics.listeningWidth) < 0.5 }

            noise.announce()
            try await pill.settle { hover.isOpen && hover.zone == .waveform && !hover.pointerMap.menu.isEmpty }
            XCTAssertEqual(hover.zone, .waveform)
            XCTAssertEqual(body().width, GlassPillMetrics.listeningWidth, accuracy: 0.5)
            XCTAssertEqual(hover.pointerMap.menu.width, GlassPillMenuContent.noise.size.width, accuracy: 0.5)

            // Resting on the drop holds it; clicks still pass through.
            let menu = hover.pointerMap.menu
            pill.move(to: CGPoint(x: menu.midX, y: menu.minY + 10))
            try await pill.settle { noise.isHovered }
            XCTAssertTrue(noise.isHovered)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            pill.move(to: CGPoint(x: -500, y: -500))
            try await pill.settle { !noise.isHovered }
            XCTAssertFalse(noise.isHovered)

            // Its time is up: the drop flows back, the cue stays.
            noise.expire()
            try await pill.settle { !hover.isOpen }
            XCTAssertFalse(hover.isOpen)
            XCTAssertTrue(noise.isActive)
            XCTAssertEqual(body().width, GlassPillMetrics.listeningWidth, accuracy: 0.5)
        }
    }

    func testNonGlassErrorPillDoesNotBlockTwoCentimetersAboveCard() async throws {
        try await withLivePill { pill in
            SettingsManager.shared.bottomPillLayout = .classic
            pill.coordinator.setState(.error(message: "Microphone access needed", subtype: .microphone))
            try await pill.settle {
                !pill.controller.hitRegionInHostForTesting.pill.isEmpty
                    && pill.controller.hitRegionInHostForTesting.pill.width >= 250
            }
            let card = pill.controller.hitRegionInHostForTesting.pill
            let aboveCard = CGPoint(x: card.midX, y: max(4, card.minY - 75))
            pill.move(to: aboveCard)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "error pill must not force the transparent 600x210 area above it to swallow clicks")

            pill.move(to: CGPoint(x: card.midX, y: card.midY))
            XCTAssertFalse(pill.panel.ignoresMouseEvents, "error card itself remains clickable")

            pill.move(to: aboveCard)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
        }
    }

    func testBottomPillHitRegionExcludesGapUnderOverhangingMenu() {
        let menuHeight = GlassPillMenuGeometry.menuHeight(rows: 3)
        let menuOrigin = CGPoint(x: Self.pill.minX - GlassPillMenuGeometry.overhang, y: Self.pill.minY - GlassPillMenuGeometry.gap - menuHeight)
        let menuBody = CGRect(x: menuOrigin.x, y: menuOrigin.y, width: GlassPillMenuGeometry.width, height: menuHeight)
        let region = BottomPillHitRegion(pill: Self.pill, interactiveMenu: menuBody)

        XCTAssertEqual(region.interactiveNeck.minX, Self.pill.minX, accuracy: 0.001)
        XCTAssertEqual(region.interactiveNeck.maxX, Self.pill.maxX, accuracy: 0.001)

        // Pill, menu body, and overlapping neck are hit-tested.
        XCTAssertTrue(region.contains(CGPoint(x: Self.pill.midX, y: Self.pill.midY), allowsMenu: true))
        XCTAssertTrue(region.contains(CGPoint(x: menuBody.midX, y: menuBody.midY), allowsMenu: true))
        XCTAssertTrue(region.contains(CGPoint(x: Self.pill.midX, y: Self.pill.minY - GlassPillMenuGeometry.gap / 2), allowsMenu: true))

        // Overhanging left & right gap points (between menu.maxY and pill.minY, outside pill X) are excluded.
        let leftGap = CGPoint(x: Self.pill.minX - 6, y: Self.pill.minY - GlassPillMenuGeometry.gap / 2)
        let rightGap = CGPoint(x: Self.pill.maxX + 6, y: Self.pill.minY - GlassPillMenuGeometry.gap / 2)
        XCTAssertTrue(leftGap.x > menuBody.minX)
        XCTAssertTrue(rightGap.x < menuBody.maxX)
        XCTAssertFalse(region.contains(leftGap, allowsMenu: true))
        XCTAssertFalse(region.contains(rightGap, allowsMenu: true))
        XCTAssertFalse(region.contains(CGPoint(x: menuBody.midX, y: menuBody.midY), allowsMenu: false))

        // Bidirectional neck when menu flips below the pill.
        let belowOrigin = CGPoint(x: Self.pill.minX - GlassPillMenuGeometry.overhang, y: Self.pill.maxY + GlassPillMenuGeometry.gap)
        let belowMenuBody = CGRect(x: belowOrigin.x, y: belowOrigin.y, width: GlassPillMenuGeometry.width, height: menuHeight)
        let belowRegion = BottomPillHitRegion(pill: Self.pill, interactiveMenu: belowMenuBody)
        XCTAssertEqual(belowRegion.interactiveNeck.minX, Self.pill.minX, accuracy: 0.001)
        XCTAssertEqual(belowRegion.interactiveNeck.maxX, Self.pill.maxX, accuracy: 0.001)
        XCTAssertTrue(belowRegion.contains(CGPoint(x: Self.pill.midX, y: Self.pill.maxY + GlassPillMenuGeometry.gap / 2), allowsMenu: true))
        XCTAssertTrue(belowRegion.contains(CGPoint(x: belowMenuBody.midX, y: belowMenuBody.midY), allowsMenu: true))
        XCTAssertFalse(belowRegion.contains(CGPoint(x: Self.pill.minX - 6, y: Self.pill.maxY + GlassPillMenuGeometry.gap / 2), allowsMenu: true))
        XCTAssertFalse(belowRegion.contains(CGPoint(x: Self.pill.maxX + 6, y: Self.pill.maxY + GlassPillMenuGeometry.gap / 2), allowsMenu: true))
    }

    func testOverhangingMenuGapPassesClicksThroughAndHideDuringOpenMenuNeverReEnablesInput() async throws {
        let switcher = MicSwitcherPopoverController.shared
        let savedOptions = switcher.optionsProvider
        switcher.optionsProvider = {
            [
                MicSwitcherOption(id: "built-in", name: "MacBook Pro Microphone", isSelected: true),
                MicSwitcherOption(id: "usb-mic", name: "Studio Mic", isSelected: false),
            ]
        }
        defer { switcher.optionsProvider = savedOptions }

        try await withLivePill { pill in
            let hover = pill.controller.glassHoverForTesting
            let disc = try XCTUnwrap(hover.pointerMap.zones[.model])
            let mic = try XCTUnwrap(hover.pointerMap.zones[.mic])

            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            try await pill.settle {
                hover.isOpen && hover.zone == .model && !pill.controller.hitRegionInHostForTesting.interactiveMenu.isEmpty
            }

            let leftRegion = pill.controller.hitRegionInHostForTesting
            XCTAssertFalse(leftRegion.interactiveMenu.isEmpty)
            XCTAssertLessThan(leftRegion.interactiveMenu.minX, leftRegion.pill.minX - 4)
            let leftOverhangGap = CGPoint(
                x: leftRegion.pill.minX - 4,
                y: leftRegion.pill.minY - GlassPillMenuGeometry.gap / 2
            )
            XCTAssertTrue(leftOverhangGap.x > leftRegion.interactiveMenu.minX)
            pill.move(to: leftOverhangGap)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "gap under left menu overhang must remain click-through")

            // Open the .mic menu so the menu overhangs past the right edge of the pill.
            pill.move(to: CGPoint(x: mic.midX, y: mic.midY))
            try await pill.settle {
                hover.isOpen
                    && hover.zone == .mic
                    && pill.controller.hitRegionInHostForTesting.interactiveMenu.maxX > pill.controller.hitRegionInHostForTesting.pill.maxX + 4
            }
            let rightRegion = pill.controller.hitRegionInHostForTesting
            XCTAssertGreaterThan(rightRegion.interactiveMenu.maxX, rightRegion.pill.maxX + 4)
            let rightOverhangGap = CGPoint(
                x: rightRegion.pill.maxX + 4,
                y: rightRegion.pill.minY - GlassPillMenuGeometry.gap / 2
            )
            XCTAssertTrue(rightOverhangGap.x < rightRegion.interactiveMenu.maxX)
            pill.move(to: rightOverhangGap)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "gap under right menu overhang must remain click-through")

            // Re-open menu on the disc so panel is actively interactive, then hide the pill.
            pill.move(to: CGPoint(x: disc.midX, y: disc.midY))
            try await pill.settle { hover.isOpen && !pill.panel.ignoresMouseEvents }
            XCTAssertTrue(hover.isOpen)
            XCTAssertFalse(pill.panel.ignoresMouseEvents)

            pill.coordinator.setState(.idle)
            try await pill.settle { !pill.controller.isPresentedForTesting }
            XCTAssertFalse(pill.controller.isPresentedForTesting)
            XCTAssertFalse(hover.isOpen)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "hiding while pointer sits over an open menu must keep click-through disabled immediately")
        }
    }

    func testExternalDragReleaseOverBottomPillImmediatelyReArmsClickTarget() async throws {
        try await withLivePill { pill in
            var pressedButtons = 0
            pill.controller.pressedMouseButtonsProvider = { pressedButtons }
            let disc = try XCTUnwrap(pill.controller.glassHoverForTesting.pointerMap.zones[.model])

            pressedButtons = 1 << 0
            pill.pointer = pill.screenPoint(CGPoint(x: disc.midX, y: disc.midY))
            pill.controller.handlePointerEvent(type: .leftMouseDragged)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "external drag over pill must not hijack the drag")

            // Delayed older .leftMouseUp or .otherMouseUp while a newer button stays held must never
            // re-enable interactivity during an active external drag.
            pill.controller.handlePointerEvent(type: .leftMouseUp)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "delayed leftMouseUp with live button 0 held must remain click-through")
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(pill.panel.ignoresMouseEvents)

            pressedButtons = 1 << 3
            pill.controller.handlePointerEvent(type: .otherMouseDragged, buttonNumber: 3)
            pill.controller.handlePointerEvent(type: .otherMouseUp, buttonNumber: 3)
            XCTAssertTrue(pill.panel.ignoresMouseEvents, "delayed otherMouseUp with live button 3 held must remain click-through")
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(pill.panel.ignoresMouseEvents)

            // Legitimate release whose monitor tick sees a briefly stale bit still re-arms on a stationary cursor.
            pressedButtons = 1 << 0
            pill.controller.handlePointerEvent(type: .leftMouseUp)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            pressedButtons = 0
            try await pill.settle(timeout: .milliseconds(200)) { !pill.panel.ignoresMouseEvents }
            XCTAssertFalse(pill.panel.ignoresMouseEvents, "releasing external drag over pill re-arms interactivity without moving pointer")

            // Reset outside and confirm a normal release (bit already cleared) re-arms synchronously.
            pill.move(to: CGPoint(x: 8, y: 8))
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            pressedButtons = 1 << 0
            pill.pointer = pill.screenPoint(CGPoint(x: disc.midX, y: disc.midY))
            pill.controller.handlePointerEvent(type: .leftMouseDragged)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            pressedButtons = 0
            pill.controller.handlePointerEvent(type: .leftMouseUp)
            XCTAssertFalse(pill.panel.ignoresMouseEvents)
        }
    }

    func testBottomPillWindowServerRoutesClicksAbovePillToUnderlyingWindow() async throws {
        try await withLivePill { pill in
            let region = pill.controller.hitRegionInHostForTesting
            let receiver = NSWindow(
                contentRect: pill.panel.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            receiver.isReleasedWhenClosed = false
            receiver.backgroundColor = NSColor(white: 0.1, alpha: 0.05)
            receiver.isOpaque = false
            receiver.hasShadow = false
            receiver.ignoresMouseEvents = false
            receiver.level = NSWindow.Level(rawValue: pill.panel.level.rawValue - 1)
            receiver.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            receiver.orderFrontRegardless()
            defer {
                receiver.orderOut(nil)
                receiver.close()
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            let twoCmAboveCanvas = CGPoint(x: region.pill.midX, y: max(8, region.pill.minY - 80))
            let twoCmAboveScreen = pill.screenPoint(twoCmAboveCanvas)
            let pillCenterCanvas = CGPoint(x: region.pill.midX, y: region.pill.midY)
            let pillCenterScreen = pill.screenPoint(pillCenterCanvas)

            // Verify baseline with the indicator ordered out so an indicator bug cannot skip the test.
            pill.panel.orderOut(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let baselineHit = NSWindow.windowNumber(at: twoCmAboveScreen, belowWindowWithWindowNumber: 0)
            try XCTSkipUnless(
                baselineHit == receiver.windowNumber,
                "WindowServer screen test obscured by external overlay window (\(baselineHit) vs \(receiver.windowNumber))"
            )
            pill.panel.orderFrontRegardless()
            pill.panel.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            pill.move(to: twoCmAboveCanvas)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(
                NSWindow.windowNumber(at: twoCmAboveScreen, belowWindowWithWindowNumber: 0),
                receiver.windowNumber,
                "WindowServer must route hits 80 pt above the pill to the underlying window when first shown"
            )

            pill.move(to: pillCenterCanvas)
            XCTAssertFalse(pill.panel.ignoresMouseEvents)
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(
                NSWindow.windowNumber(at: pillCenterScreen, belowWindowWithWindowNumber: 0),
                pill.panel.windowNumber,
                "WindowServer must route hits on the visible pill to the pill panel"
            )

            pill.move(to: twoCmAboveCanvas)
            XCTAssertTrue(pill.panel.ignoresMouseEvents)
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            XCTAssertEqual(
                NSWindow.windowNumber(at: twoCmAboveScreen, belowWindowWithWindowNumber: 0),
                receiver.windowNumber,
                "WindowServer must route hits 80 pt above the closed pill to the underlying window"
            )
        }
    }

    // MARK: - Harness

    @MainActor
    private final class LivePill {
        let controller: BottomDictationPillController
        let coordinator: NotchCoordinator
        let registry: ModelRegistry
        let appState: AppState
        let panel: NSPanel
        var pointer = CGPoint(x: -10_000, y: -10_000)

        init(
            controller: BottomDictationPillController,
            coordinator: NotchCoordinator,
            registry: ModelRegistry,
            appState: AppState,
            panel: NSPanel
        ) {
            self.controller = controller
            self.coordinator = coordinator
            self.registry = registry
            self.appState = appState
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

        func drag(from startCanvas: CGPoint, byScreenDelta delta: CGPoint, steps: Int = 6) {
            move(to: startCanvas)
            let startScreen = screenPoint(startCanvas)
            let downInWindow = CGPoint(x: startCanvas.x, y: panel.frame.height - startCanvas.y)
            let down = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: downInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )!
            panel.sendEvent(down)
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                pointer = CGPoint(x: startScreen.x + delta.x * t, y: startScreen.y + delta.y * t)
                let inWindow = CGPoint(x: pointer.x - panel.frame.minX, y: pointer.y - panel.frame.minY)
                let dragged = NSEvent.mouseEvent(
                    with: .leftMouseDragged,
                    location: inWindow,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: 0,
                    clickCount: 1,
                    pressure: 1
                )!
                panel.sendEvent(dragged)
            }
            let upInWindow = CGPoint(x: pointer.x - panel.frame.minX, y: pointer.y - panel.frame.minY)
            let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: upInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 0
            )!
            panel.sendEvent(up)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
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
        let savedCircle = settings.glassCircleEnabled
        let savedLivePreview = settings.liveTranscriptPreviewEnabled
        let savedPosition = settings.bottomPillPosition
        defer {
            settings.selectedModelId = savedModel
            settings.dictationIndicatorStyle = savedStyle
            settings.bottomPillLayout = savedLayout
            settings.glassCircleEnabled = savedCircle
            settings.liveTranscriptPreviewEnabled = savedLivePreview
            settings.bottomPillPosition = savedPosition
        }
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = false
        settings.liveTranscriptPreviewEnabled = false
        settings.bottomPillPosition = BottomPillGeometry.defaultPosition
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
        let pill = LivePill(
            controller: controller,
            coordinator: coordinator,
            registry: registry,
            appState: appState,
            panel: panel
        )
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

// MARK: - Memory whisper: the drop eases between its widths

extension GlassPillPointerTests {
    private func whisperPlacement(_ whisper: GlassPillWhisper) -> GlassPillMenuPlacement {
        GlassPillMenuPlacement(GlassPillMenuGeometry(
            zone: .waveform,
            pillSize: CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height),
            menuSize: GlassPillMenuContent.whisper(whisper).size
        ))
    }

    func testWhisperHoldsStillUntilItsAnswerResizesTheSameDrop() {
        var prompt = WordLearningPrompt(
            kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
        )
        let row = prompt.whisper
        let spoken = whisperPlacement(GlassPillWhisper(row, isMorphed: false))
        let resolved = whisperPlacement(GlassPillWhisper(row, isMorphed: true))
        let hovered = whisperPlacement(GlassPillWhisper(row, isMorphed: true, isHovered: true))
        XCTAssertEqual(spoken.target, resolved.target, "the morph happens inside a drop that holds still")
        XCTAssertEqual(resolved.target, hovered.target, "Undo is where it was when you reach for it")

        prompt.feedback = .undone(label: "Undone")
        let answered = whisperPlacement(GlassPillWhisper(prompt.whisper))
        XCTAssertLessThan(answered.target.width, resolved.target.width)
        XCTAssertLessThan(answered.target.height, resolved.target.height)
        XCTAssertEqual(answered.target.midX, resolved.target.midX, accuracy: 0.001)

        // The answer: the drop eases down to "Undone" in place.
        var motion = GlassPillMotion()
        motion.snap(open: true)
        motion.resize(from: resolved)
        XCTAssertTrue(motion.resizing)
        XCTAssertEqual(motion.slideOpacity, 1, "the row never dissolves while the drop changes size")
        XCTAssertTrue(motion.blob(toward: answered).steady)
        XCTAssertEqual(motion.placement(toward: answered).target.width, resolved.target.width, accuracy: 0.001)

        for _ in 0..<12 { motion.advance(open: true, dt: 1.0 / 60) }
        XCTAssertLessThan(
            motion.placement(toward: answered).target.width,
            resolved.target.width,
            "it is on its way within 0.2 s"
        )
        for _ in 0..<120 { motion.advance(open: true, dt: 1.0 / 60) }
        XCTAssertFalse(motion.resizing)
        XCTAssertEqual(motion.placement(toward: answered).target.width, answered.target.width, accuracy: 0.001)
        XCTAssertTrue(motion.isSettled(open: true))
    }

    func testWhisperSwellsOutAndIsAbsorbedOnTheDropsOwnSprings() {
        // Out: 0.18 / 0.62 and 0.21 / 0.74. Back: 0.17 / 0.96 and 0.14 / 0.96.
        XCTAssertEqual(GlassPillMotion.openRise.response, 0.18, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.openRise.damping, 0.62, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.openSpread.response, 0.21, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.openSpread.damping, 0.74, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.closeRise.response, 0.17, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.closeRise.damping, 0.96, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.closeSpread.response, 0.14, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.closeSpread.damping, 0.96, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.slideAcross.response, 0.19, accuracy: 0.0001)
        XCTAssertEqual(GlassPillMotion.slideAcross.damping, 0.76, accuracy: 0.0001)

        // The whisper rests over the waveform, opens by itself, and goes
        // back in when its prompt does, well inside the absorb tail.
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.setResting(.waveform)
        XCTAssertTrue(hover.isOpen)
        XCTAssertEqual(hover.zone, .waveform)
        hover.setResting(nil)
        XCTAssertFalse(hover.isOpen)

        var motion = GlassPillMotion()
        motion.snap(open: true)
        var frames = 0
        while !motion.isSettled(open: false), frames < 600 {
            motion.advance(open: false, dt: 1.0 / 120)
            frames += 1
        }
        XCTAssertLessThan(
            Double(frames) / 120,
            MemoryWhisperTimeline.absorbTail,
            "the drop is back in the pill before the pill lets go"
        )
    }
}
