import AppKit
import Defaults
import Metal
import XCTest
@testable import Resonant

@MainActor
final class MicroDictationIndicatorTests: XCTestCase {

    func testIndicatorStyleCatalogAndClassification() {
        let styles = DictationIndicatorStyle.allCases
        XCTAssertEqual(styles.count, 9)
        XCTAssertEqual(
            styles.map(\.rawValue),
            [
                "notch",
                "bottomPill",
                "glassOrb",
                "caretDot",
                "bezelSlit",
                "menuBarGlyph",
                "leftMarginSliver",
                "cornerChamfer",
                "windowCornerPip",
            ]
        )

        XCTAssertFalse(DictationIndicatorStyle.notch.usesExternalDictationSurface)
        for style in styles where style != .notch {
            XCTAssertTrue(style.usesExternalDictationSurface, "\(style.rawValue) should yield top notch for dictation")
        }

        XCTAssertFalse(DictationIndicatorStyle.notch.usesFloatingMicroPanel)
        XCTAssertFalse(DictationIndicatorStyle.bottomPill.usesFloatingMicroPanel)
        XCTAssertFalse(DictationIndicatorStyle.menuBarGlyph.usesFloatingMicroPanel)
        XCTAssertTrue(DictationIndicatorStyle.caretDot.usesFloatingMicroPanel)
        XCTAssertTrue(DictationIndicatorStyle.bezelSlit.usesFloatingMicroPanel)
        XCTAssertTrue(DictationIndicatorStyle.leftMarginSliver.usesFloatingMicroPanel)
        XCTAssertTrue(DictationIndicatorStyle.cornerChamfer.usesFloatingMicroPanel)
        XCTAssertTrue(DictationIndicatorStyle.windowCornerPip.usesFloatingMicroPanel)
        XCTAssertTrue(DictationIndicatorStyle.glassOrb.usesFloatingMicroPanel)

        XCTAssertEqual(DictationIndicatorStyle.glassOrb.displayName, "Glass Orb")
        XCTAssertEqual(DictationIndicatorStyle.glassOrb.shortName, "Glass Orb")
        XCTAssertEqual(DictationIndicatorStyle.glassOrb.sizeLabel, "24–44 pt")

        // Only the caret dot and window pip follow a moving anchor.
        XCTAssertEqual(styles.filter(\.tracksDynamicAnchor), [.caretDot, .windowCornerPip])
    }

    func testSettingsManagerBidirectionalIndicatorSyncAndFlush() {
        let settings = SettingsManager.shared
        let suite = AppDefaults.suite
        let originalStyle = settings.dictationIndicatorStyle
        let originalBottom = settings.dictationIndicatorAtBottom
        defer {
            settings.dictationIndicatorStyle = originalStyle
            settings.dictationIndicatorAtBottom = originalBottom
            settings.persistUserDefaultsBackedValues()
        }

        settings.dictationIndicatorStyle = .caretDot
        XCTAssertFalse(settings.dictationIndicatorAtBottom)
        XCTAssertEqual(suite.string(forKey: "dictationIndicatorStyle"), "caretDot")

        settings.dictationIndicatorStyle = .bottomPill
        XCTAssertTrue(settings.dictationIndicatorAtBottom)
        XCTAssertEqual(suite.string(forKey: "dictationIndicatorStyle"), "bottomPill")

        settings.dictationIndicatorAtBottom = false
        XCTAssertEqual(settings.dictationIndicatorStyle, .notch)

        settings.dictationIndicatorAtBottom = true
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)

        settings.dictationIndicatorStyle = .leftMarginSliver
        suite.set("notch", forKey: "dictationIndicatorStyle")
        settings.persistUserDefaultsBackedValues()
        XCTAssertEqual(suite.string(forKey: "dictationIndicatorStyle"), "leftMarginSliver")
    }

    func testWebUIBridgePatchPrecedenceAndLegacyAtBottomSync() {
        let settings = SettingsManager.shared
        let originalStyle = settings.dictationIndicatorStyle
        let originalBottom = settings.dictationIndicatorAtBottom
        defer {
            settings.dictationIndicatorStyle = originalStyle
            settings.dictationIndicatorAtBottom = originalBottom
        }

        WebUIBridge.applySettingsPatch(["dictationIndicatorStyle": "bezelSlit"], to: settings)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bezelSlit)
        XCTAssertFalse(settings.dictationIndicatorAtBottom)

        // When both keys arrive in one patch, explicit dictationIndicatorStyle wins.
        WebUIBridge.applySettingsPatch([
            "dictationAtBottom": true,
            "dictationIndicatorStyle": "cornerChamfer",
        ], to: settings)
        XCTAssertEqual(settings.dictationIndicatorStyle, .cornerChamfer)
        XCTAssertFalse(settings.dictationIndicatorAtBottom)

        // Legacy callers updating only dictationAtBottom still select bottomPill / notch.
        WebUIBridge.applySettingsPatch(["dictationAtBottom": true], to: settings)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)
        XCTAssertTrue(settings.dictationIndicatorAtBottom)

        WebUIBridge.applySettingsPatch(["dictationAtBottom": false], to: settings)
        XCTAssertEqual(settings.dictationIndicatorStyle, .notch)
        XCTAssertFalse(settings.dictationIndicatorAtBottom)
    }

    func testInitialDictationIndicatorStyleDefaultsToBottomPillAndPreservesSavedChoices() {
        XCTAssertEqual(DictationIndicatorStyle.defaultStyle, .bottomPill)
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "",
                storedLegacyAtBottom: nil
            ),
            .bottomPill
        )
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "notch",
                storedLegacyAtBottom: nil
            ),
            .notch
        )
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "glassOrb",
                storedLegacyAtBottom: true
            ),
            .glassOrb
        )
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "",
                storedLegacyAtBottom: false
            ),
            .notch
        )
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "",
                storedLegacyAtBottom: true
            ),
            .bottomPill
        )
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "futureStyle",
                storedLegacyAtBottom: nil
            ),
            .bottomPill
        )
        XCTAssertEqual(
            SettingsManager.resolvedInitialDictationIndicatorStyle(
                storedStyleRaw: "futureStyle",
                storedLegacyAtBottom: false
            ),
            .notch
        )
    }

    func testAXToAppKitRectConversionOnPrimaryAndSecondaryDisplays() {
        let primaryMaxY: CGFloat = 900
        let axRect = CGRect(x: 240, y: 120, width: 2, height: 18)
        let appKit = MicroIndicatorAnchorResolver.appKitRect(fromAXRect: axRect, primaryScreenMaxY: primaryMaxY)
        XCTAssertEqual(appKit, CGRect(x: 240, y: 762, width: 2, height: 18))

        // Secondary display positioned to the right and partially above primary origin
        let secondaryAX = CGRect(x: 1620, y: -150, width: 2, height: 20)
        let secondaryAppKit = MicroIndicatorAnchorResolver.appKitRect(
            fromAXRect: secondaryAX,
            primaryScreenMaxY: primaryMaxY
        )
        XCTAssertEqual(secondaryAppKit, CGRect(x: 1620, y: 1030, width: 2, height: 20))
    }

    func testPlausibleCaretRectValidation() {
        let screens = [CGRect(x: 0, y: 0, width: 1512, height: 982)]
        XCTAssertTrue(MicroIndicatorAnchorResolver.isPlausibleCaretRect(
            CGRect(x: 300, y: 400, width: 2, height: 18),
            screenFrames: screens
        ))
        XCTAssertFalse(MicroIndicatorAnchorResolver.isPlausibleCaretRect(.zero, screenFrames: screens))
        XCTAssertFalse(MicroIndicatorAnchorResolver.isPlausibleCaretRect(
            CGRect(x: 100, y: 100, width: 640, height: 480),
            screenFrames: screens
        ))
        XCTAssertFalse(MicroIndicatorAnchorResolver.isPlausibleCaretRect(
            CGRect(x: 100, y: 100, width: 2, height: 1),
            screenFrames: screens
        ))
        XCTAssertFalse(MicroIndicatorAnchorResolver.isPlausibleCaretRect(
            CGRect(x: CGFloat.nan, y: 100, width: 2, height: 18),
            screenFrames: screens
        ))
        XCTAssertFalse(MicroIndicatorAnchorResolver.isPlausibleCaretRect(
            CGRect(x: 4000, y: 400, width: 2, height: 18),
            screenFrames: screens
        ))
    }

    func testCaretDotFlipsLeftNearRightScreenEdgeAndStaysClamped() {
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 830)
        let panelSize = CGSize(width: 36, height: 36)

        // Normal middle-of-screen caret places dot to the right (+10 gap)
        let normalCaret = CGRect(x: 500, y: 450, width: 2, height: 18)
        let normalOrigin = MicroIndicatorAnchorResolver.caretDotOrigin(
            caretAppKitRect: normalCaret,
            panelSize: panelSize,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(normalOrigin.x, 502) // 502 + 10 - (36-16)/2 = 502

        // Caret flush near right edge flips the dot left of the caret
        let edgeCaret = CGRect(x: 1425, y: 450, width: 2, height: 18)
        let flippedOrigin = MicroIndicatorAnchorResolver.caretDotOrigin(
            caretAppKitRect: edgeCaret,
            panelSize: panelSize,
            visibleFrame: visibleFrame
        )
        XCTAssertLessThan(flippedOrigin.x, edgeCaret.minX)
        XCTAssertGreaterThanOrEqual(flippedOrigin.x, visibleFrame.minX + 4)
        XCTAssertLessThanOrEqual(flippedOrigin.x + panelSize.width, visibleFrame.maxX - 4)
    }

    func testScreenEdgeAndWindowCornerPipOrigins() {
        let screenFrame = CGRect(x: 100, y: 200, width: 1512, height: 982)
        let visibleFrame = CGRect(x: 100, y: 260, width: 1512, height: 888)

        let slitOrigin = MicroIndicatorAnchorResolver.bezelSlitOrigin(
            screenFrame: screenFrame,
            panelSize: CGSize(width: 72, height: 8)
        )
        XCTAssertEqual(slitOrigin, CGPoint(x: 820, y: 200))

        let sliverOrigin = MicroIndicatorAnchorResolver.leftMarginSliverOrigin(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            panelSize: CGSize(width: 28, height: 42)
        )
        XCTAssertEqual(sliverOrigin, CGPoint(x: 100, y: 683))

        let chamferOrigin = MicroIndicatorAnchorResolver.cornerChamferOrigin(screenFrame: screenFrame)
        XCTAssertEqual(chamferOrigin, CGPoint(x: 100, y: 200))

        let pipOrigin = MicroIndicatorAnchorResolver.windowCornerPipOrigin(
            windowAppKitRect: CGRect(x: 300, y: 350, width: 800, height: 600),
            panelSize: CGSize(width: 36, height: 36),
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(pipOrigin, CGPoint(x: 1058, y: 910))
    }

    func testAIClientLauncherDeepLinkPromptAndTruncationFlags() throws {
        XCTAssertFalse(AIClientLauncher.supportsPromptDeepLink(clientId: "chatgpt"))
        XCTAssertFalse(AIClientLauncher.supportsPromptDeepLink(clientId: "perplexity"))

        for launchOnlyID in ["chatgpt", "perplexity", "raycast", "warp", "vscode"] {
            let res = try XCTUnwrap(
                AIClientLauncher.resolveDeepLink(clientId: launchOnlyID, prompt: "hello", folderPath: "/tmp/proj")
            )
            XCTAssertFalse(res.includesPrompt, "\(launchOnlyID) URL scheme does not carry prompts")
        }

        let cursorShort = try XCTUnwrap(
            AIClientLauncher.resolveDeepLink(clientId: "cursor", prompt: "fix tests", folderPath: nil)
        )
        XCTAssertTrue(cursorShort.includesPrompt)
        XCTAssertFalse(cursorShort.truncated)

        let cursorLong = try XCTUnwrap(
            AIClientLauncher.resolveDeepLink(clientId: "cursor", prompt: String(repeating: "a", count: 7600), folderPath: nil)
        )
        XCTAssertTrue(cursorLong.includesPrompt)
        XCTAssertTrue(cursorLong.truncated)

        let grokLong = try XCTUnwrap(
            AIClientLauncher.resolveDeepLink(clientId: "grokbot", prompt: String(repeating: "a", count: 1100), folderPath: nil)
        )
        XCTAssertTrue(grokLong.includesPrompt)
        XCTAssertTrue(grokLong.truncated)
    }

    func testCommandRoutingNormalizesTrailingSlashesAndRoot() {
        let settings = SettingsManager.shared
        let prevBot = settings.aiCommandDefaultBotId
        let prevFolder = settings.aiCommandDefaultFolder
        let prevBindings = settings.aiCommandFolderBindings
        defer {
            settings.aiCommandDefaultBotId = prevBot
            settings.aiCommandDefaultFolder = prevFolder
            settings.aiCommandFolderBindings = prevBindings
        }

        settings.aiCommandDefaultBotId = "claude-code"
        settings.aiCommandDefaultFolder = ""
        settings.aiCommandFolderBindings = [
            AICommandFolderBinding(id: "root", folderPath: "/", botId: "codex"),
            AICommandFolderBinding(id: "proj", folderPath: "/tmp/resonant-test/", botId: "cursor"),
        ]

        XCTAssertEqual(
            settings.resolveCommandTarget(explicitFolderPath: "/tmp/resonant-test/sub").botId,
            "cursor"
        )
        XCTAssertEqual(
            settings.resolveCommandTarget(explicitFolderPath: "/tmp/resonant-test").botId,
            "cursor"
        )
        XCTAssertEqual(
            settings.resolveCommandTarget(explicitFolderPath: "/Users/example/other").botId,
            "codex"
        )
    }

    func testSettingsPatchAvoidsTransientNotchBounceAndPreservesOnUnknownStyle() {
        let settings = SettingsManager.shared
        let originalStyle = settings.dictationIndicatorStyle
        let originalBottom = settings.dictationIndicatorAtBottom
        defer {
            settings.dictationIndicatorStyle = originalStyle
            settings.dictationIndicatorAtBottom = originalBottom
        }

        settings.dictationIndicatorStyle = .caretDot

        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .dictationIndicatorStyleChanged,
            object: nil,
            queue: .main
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        WebUIBridge.applySettingsPatch([
            "dictationIndicatorStyle": "bezelSlit",
            "dictationAtBottom": false,
        ], to: settings)

        XCTAssertEqual(settings.dictationIndicatorStyle, .bezelSlit)
        XCTAssertEqual(notifications, 1, "switching between two micro styles must not bounce through .notch")

        // Unknown future style names leave the current style intact even with dictationAtBottom: false.
        WebUIBridge.applySettingsPatch([
            "dictationIndicatorStyle": "futureStyleV9",
            "dictationAtBottom": false,
        ], to: settings)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bezelSlit)
    }

    func testNotchCoordinatorExpandsErrorsAndResultsForMicroIndicators() {
        let coordinator = NotchCoordinator()
        coordinator.dictationAtBottom = true
        coordinator.dictationUsesMicroIndicator = true

        coordinator.setState(.recording(mode: .dictation, level: 0.25, elapsed: 1))
        XCTAssertEqual(coordinator.presentationStyle(for: .panel), .compact)

        // The floating styles bring errors out of the indicator (see
        // IndicatorPolishTests); the menu bar glyph still uses the notch.
        coordinator.dictationMicroIndicatorShowsIssues = false
        coordinator.setState(.error(message: "Microphone permission required", subtype: .generic))
        XCTAssertNotEqual(coordinator.presentationStyle(for: .panel), .compact)

        coordinator.setState(.command(stage: .result(text: "No command heard.", success: false)))
        XCTAssertNotEqual(coordinator.presentationStyle(for: .panel), .compact)

        // Classic bottom pill renders its own error/result card, so the notch stays compact.
        coordinator.dictationUsesMicroIndicator = false
        XCTAssertEqual(coordinator.presentationStyle(for: .panel), .compact)
    }

    func testFailedCommandMapsToErrorPhaseAcrossMicroIndicators() {
        let failState = NotchOverlayState.command(stage: .result(text: "No command heard.", success: false))
        let okState = NotchOverlayState.command(stage: .result(text: "Opened Cursor.", success: true))

        XCTAssertEqual(MicroIndicatorPhase.from(failState), .error)
        XCTAssertEqual(MicroIndicatorPhase.from(okState), .done)
        XCTAssertEqual(MenuBarMicroGlyphView.Phase.from(failState), .error)
        XCTAssertEqual(MenuBarMicroGlyphView.Phase.from(okState), .done)
    }

    func testSpanningWindowPicksCornerMonitorAndTier2DotInset() {
        let primary = MicroScreenSnapshot(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 40, width: 1512, height: 910)
        )
        let secondary = MicroScreenSnapshot(
            displayID: 2,
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 40, width: 2560, height: 1370)
        )
        let spanningWindow = CGRect(x: 1400, y: 200, width: 800, height: 600)
        let pipOrigin = MicroIndicatorAnchorResolver.windowCornerPipOrigin(
            windowAppKitRect: spanningWindow,
            panelSize: CGSize(width: 36, height: 36),
            screens: [primary, secondary]
        )
        XCTAssertEqual(pipOrigin, CGPoint(x: 2158, y: 760))

        let tier2Origin = MicroIndicatorAnchorResolver.focusedElementDotOrigin(
            elementAppKitRect: CGRect(x: 100, y: 100, width: 400, height: 200),
            panelSize: CGSize(width: 36, height: 36),
            visibleFrame: primary.visibleFrame
        )
        // Visual 16pt dot sits at panel + 10pt margin: right edge at 494 (500-6), bottom at 106 (100+6).
        XCTAssertEqual(tier2Origin, CGPoint(x: 468, y: 96))
    }

    // MARK: - Glass Orb

    func testGlassOrbPanelSizeAndOpacityClamp() {
        XCTAssertEqual(GlassOrbGeometry.panelSize(for: .small), CGSize(width: 52, height: 52))
        XCTAssertEqual(GlassOrbGeometry.panelSize(for: .medium), CGSize(width: 60, height: 60))
        XCTAssertEqual(GlassOrbGeometry.panelSize(for: .large), CGSize(width: 72, height: 72))
        XCTAssertEqual(
            MicroDictationIndicatorController.panelSize(for: .glassOrb, glassOrbSize: .large),
            CGSize(width: 72, height: 72)
        )
        // Other styles ignore the orb size.
        XCTAssertEqual(
            MicroDictationIndicatorController.panelSize(for: .caretDot, glassOrbSize: .large),
            CGSize(width: 36, height: 36)
        )

        XCTAssertEqual(GlassOrbGeometry.clampedOpacity(0.1), 0.35)
        XCTAssertEqual(GlassOrbGeometry.clampedOpacity(0.7), 0.7)
        XCTAssertEqual(GlassOrbGeometry.clampedOpacity(2), 1)
        XCTAssertEqual(GlassOrbGeometry.clampedOpacity(Double.nan), 1)
    }

    func testGlassOrbPositionRoundTripsAndClampsToScreen() {
        let visible = CGRect(x: 0, y: 40, width: 1512, height: 910)
        let size = GlassOrbGeometry.panelSize(for: .medium)

        // Travel keeps the orb itself (not its 14pt halo) 12pt inside the visible frame.
        let travel = GlassOrbGeometry.travelRect(panelSize: size, visibleFrame: visible)
        XCTAssertEqual(travel, CGRect(x: -2, y: 38, width: 1456, height: 854))

        let bottomCenter = GlassOrbGeometry.origin(normalized: CGPoint(x: 0.5, y: 0), panelSize: size, visibleFrame: visible)
        XCTAssertEqual(bottomCenter, CGPoint(x: 726, y: 38))
        let orb = GlassOrbGeometry.orbRect(inPanelFrame: CGRect(origin: bottomCenter, size: size))
        XCTAssertEqual(orb.midX, visible.midX)
        XCTAssertEqual(orb.minY, visible.minY + GlassOrbGeometry.edgeInset)

        let topRight = GlassOrbGeometry.origin(normalized: CGPoint(x: 1, y: 1), panelSize: size, visibleFrame: visible)
        XCTAssertEqual(topRight, CGPoint(x: 1454, y: 892))
        XCTAssertEqual(GlassOrbGeometry.orbRect(inPanelFrame: CGRect(origin: topRight, size: size)).maxX, visible.maxX - 12)

        XCTAssertEqual(
            GlassOrbGeometry.normalized(origin: bottomCenter, panelSize: size, visibleFrame: visible),
            CGPoint(x: 0.5, y: 0)
        )
        // A stored position from a bigger display, or a corrupt one, stays on screen.
        XCTAssertEqual(GlassOrbGeometry.clampedNormalized(CGPoint(x: -1, y: 2)), CGPoint(x: 0, y: 1))
        XCTAssertEqual(
            GlassOrbGeometry.clampedNormalized(CGPoint(x: CGFloat.nan, y: CGFloat.infinity)),
            GlassOrbGeometry.defaultPosition
        )
        XCTAssertEqual(
            GlassOrbGeometry.clampedDragOrigin(CGPoint(x: -500, y: 5000), panelSize: size, visibleFrame: visible),
            CGPoint(x: -2, y: 892)
        )
    }

    func testGlassOrbSnapsToEdgesCornersAndCentreLines() {
        let travelSize = CGSize(width: 1456, height: 854)

        // 29pt from the left edge and 17pt off the vertical centre: left-edge midpoint.
        XCTAssertEqual(
            GlassOrbGeometry.snapped(CGPoint(x: 0.02, y: 0.48), travelSize: travelSize),
            CGPoint(x: 0, y: 0.5)
        )
        // Near the bottom-right corner on both axes.
        XCTAssertEqual(
            GlassOrbGeometry.snapped(CGPoint(x: 0.985, y: 0.03), travelSize: travelSize),
            CGPoint(x: 1, y: 0)
        )
        // Far from every snap line: left where it was dropped.
        XCTAssertEqual(
            GlassOrbGeometry.snapped(CGPoint(x: 0.3, y: 0.9), travelSize: travelSize),
            CGPoint(x: 0.3, y: 0.9)
        )
        // No room to travel on an axis: centred.
        XCTAssertEqual(
            GlassOrbGeometry.snapped(CGPoint(x: 0.2, y: 0.2), travelSize: CGSize(width: 0, height: 854)).x,
            0.5
        )
    }

    func testGlassOrbHitTestIgnoresHalo() {
        let panel = CGRect(x: 726, y: 38, width: 60, height: 60)
        XCTAssertTrue(GlassOrbGeometry.contains(CGPoint(x: 756, y: 68), panelFrame: panel))
        XCTAssertTrue(GlassOrbGeometry.contains(CGPoint(x: 774, y: 68), panelFrame: panel))
        XCTAssertFalse(GlassOrbGeometry.contains(CGPoint(x: 728, y: 40), panelFrame: panel))
        XCTAssertFalse(GlassOrbGeometry.contains(CGPoint(x: 900, y: 68), panelFrame: panel))
    }

    func testGlassOrbAndPillLayoutSettingsPersistAndPatch() {
        let settings = SettingsManager.shared
        let suite = AppDefaults.suite
        let original = (
            settings.bottomPillLayout,
            settings.glassOrbSize,
            settings.glassOrbTint,
            settings.glassOrbOpacity,
            settings.glassOrbPosition
        )
        defer {
            settings.bottomPillLayout = original.0
            settings.glassOrbSize = original.1
            settings.glassOrbTint = original.2
            settings.glassOrbOpacity = original.3
            settings.glassOrbPosition = original.4
        }

        settings.glassOrbPosition = CGPoint(x: 0.25, y: 1)
        XCTAssertEqual(suite.double(forKey: "glassOrbPositionX"), 0.25)
        XCTAssertEqual(suite.double(forKey: "glassOrbPositionY"), 1)

        WebUIBridge.applySettingsPatch([
            "bottomPillLayout": "minimal",
            "glassOrbSize": "large",
            "glassOrbTint": "violet",
            "glassOrbOpacity": 0.1,
            "glassOrbPositionX": 1.4,
        ], to: settings)
        XCTAssertEqual(settings.bottomPillLayout, .minimal)
        XCTAssertEqual(settings.glassOrbSize, .large)
        XCTAssertEqual(settings.glassOrbTint, .violet)
        XCTAssertEqual(settings.glassOrbOpacity, 0.35)
        XCTAssertEqual(settings.glassOrbPosition, CGPoint(x: 1, y: 1), "x clamps, y is kept")
        XCTAssertEqual(suite.string(forKey: "bottomPillLayout"), "minimal")
        XCTAssertEqual(suite.string(forKey: "glassOrbTint"), "violet")

        // Unknown values from a newer WebUI leave the current choice alone.
        WebUIBridge.applySettingsPatch([
            "bottomPillLayout": "holographic",
            "glassOrbSize": "huge",
            "glassOrbTint": "plaid",
        ], to: settings)
        XCTAssertEqual(settings.bottomPillLayout, .minimal)
        XCTAssertEqual(settings.glassOrbSize, .large)
        XCTAssertEqual(settings.glassOrbTint, .violet)

        for key in ["bottomPillLayout", "glassOrbSize", "glassOrbTint", "glassOrbOpacity", "glassOrbPositionX", "glassOrbPositionY"] {
            XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains(key), "Missing \(key) in defaultsBackedKeys")
        }
    }

    func testBottomPillLayoutsGetCalmerAndNarrower() {
        XCTAssertEqual(BottomPillLayout.allCases, [.compact, .classic, .minimal, .glass])
        let classic = BottomDictationPill.metrics(for: .classic)
        let compact = BottomDictationPill.metrics(for: .compact)
        let minimal = BottomDictationPill.metrics(for: .minimal)
        XCTAssertEqual(classic.minWidth, 300, "Classic keeps the original footprint")
        XCTAssertEqual(classic.leadingPadding, 14)
        XCTAssertEqual(classic.trailingPadding, 14)
        XCTAssertEqual(classic.steadyWidth, 360)
        XCTAssertEqual(classic.steadyHeight, 54)
        XCTAssertEqual(classic.cornerRadius, 18)
        XCTAssertEqual(classic.orbSize, 20)
        XCTAssertEqual(classic.rowSpacing, 10)
        XCTAssertEqual(classic.detailSpacing, 8)
        XCTAssertEqual(compact.minWidth, 168)
        XCTAssertEqual(compact.leadingPadding, 8)
        XCTAssertEqual(compact.trailingPadding, 10)
        XCTAssertEqual(compact.verticalPadding, 6)
        XCTAssertEqual(compact.steadyWidth, 236)
        XCTAssertEqual(compact.steadyHeight, 30)
        XCTAssertEqual(compact.cornerRadius, 15)
        XCTAssertEqual(compact.orbSize, 18)
        XCTAssertEqual(compact.rowSpacing, 7)
        XCTAssertEqual(compact.detailSpacing, 6)
        XCTAssertEqual(minimal.leadingPadding, 7)
        XCTAssertEqual(minimal.trailingPadding, 7)
        XCTAssertEqual(minimal.steadyWidth, 118)
        XCTAssertEqual(minimal.steadyHeight, 30)
        XCTAssertEqual(minimal.cornerRadius, 15)
        XCTAssertEqual(minimal.orbSize, 18)
        XCTAssertEqual(minimal.rowSpacing, 7)
        XCTAssertEqual(minimal.detailSpacing, 6)
        XCTAssertLessThan(compact.minWidth, classic.minWidth)
        XCTAssertLessThan(minimal.minWidth, compact.minWidth)
        XCTAssertLessThan(compact.steadyWidth, classic.steadyWidth)
        XCTAssertLessThan(minimal.steadyWidth, compact.steadyWidth)
        XCTAssertLessThan(compact.steadyHeight, classic.steadyHeight)
        XCTAssertLessThanOrEqual(minimal.steadyHeight, compact.steadyHeight)
        XCTAssertLessThan(compact.liveTextMaxWidth, classic.liveTextMaxWidth)
        XCTAssertLessThanOrEqual(compact.verticalPadding, classic.verticalPadding)

        XCTAssertTrue(BottomDictationPill.usesSteadyFrame(
            for: .recording(mode: .dictation, level: 0.4, elapsed: 1.5),
            showsLearningPrompt: false,
            showsModelDownload: false
        ))
        XCTAssertTrue(BottomDictationPill.usesSteadyFrame(
            for: .processing(progress: 0.5, stage: "Transcribing…"),
            showsLearningPrompt: false,
            showsModelDownload: false
        ))
        XCTAssertTrue(BottomDictationPill.usesSteadyFrame(
            for: .done(text: "Pasted"),
            showsLearningPrompt: false,
            showsModelDownload: false
        ))
        XCTAssertTrue(BottomDictationPill.usesSteadyFrame(
            for: .command(stage: .listening(level: 0.2, elapsed: 0.4)),
            showsLearningPrompt: false,
            showsModelDownload: false
        ))
        XCTAssertFalse(BottomDictationPill.usesSteadyFrame(
            for: .error(message: "Mic failed", subtype: .microphone),
            showsLearningPrompt: false,
            showsModelDownload: false
        ))
        XCTAssertFalse(BottomDictationPill.usesSteadyFrame(
            for: .command(stage: .result(text: "Done", success: true)),
            showsLearningPrompt: false,
            showsModelDownload: false
        ))
    }

    // MARK: - Microphone label

    func testMicLabelCompactNameDropsNoiseAndTruncates() {
        XCTAssertEqual(MicLabelFormatter.compactName("MacBook Pro Microphone"), "MacBook Pro")
        XCTAssertEqual(MicLabelFormatter.compactName("AirPods Pro"), "AirPods Pro")
        XCTAssertEqual(MicLabelFormatter.compactName("Shure MV7 (USB Audio)"), "Shure MV7")
        XCTAssertEqual(MicLabelFormatter.compactName("Yeti Mic"), "Yeti")
        XCTAssertEqual(MicLabelFormatter.compactName("Tobias\u{2019}s AirPods Pro"), "AirPods Pro")
        XCTAssertEqual(MicLabelFormatter.compactName("Sam's MacBook Pro Microphone"), "MacBook Pro")
        XCTAssertEqual(MicLabelFormatter.compactName("  Elgato Wave:3   Microphone Array "), "Elgato Wave:3")
        // A name that would shrink to a generic word keeps a short "Mic" noun.
        XCTAssertEqual(MicLabelFormatter.compactName("External Microphone"), "External Mic")
        XCTAssertEqual(MicLabelFormatter.compactName("Built-in Microphone"), "Built-in Mic")
        XCTAssertEqual(MicLabelFormatter.compactName("USB Microphone Array"), "USB Mic")
        // Nothing but a parenthetical: keep it rather than show nothing.
        XCTAssertEqual(MicLabelFormatter.compactName("(USB)"), "(USB)")
        XCTAssertEqual(MicLabelFormatter.compactName(""), "")
        // Long names end in an ellipsis within the character budget.
        let long = MicLabelFormatter.compactName("Scarlett Solo 4th Gen USB")
        XCTAssertEqual(long, "Scarlett Solo 4th…")
        XCTAssertLessThanOrEqual(long.count, MicLabelFormatter.compactMaxCharacters)
    }

    func testMicShowsOnlyForAProblemWithoutHover() {
        typealias Policy = MicroMicDisplayPolicy
        XCTAssertFalse(Policy.isProblem(nil))
        XCTAssertFalse(Policy.isProblem(RecordingMicrophoneInfo(name: "Yeti", reason: "Selected in Settings", isFallback: false)),
                       "a healthy mic waits for a hover; no timed reveal")
        XCTAssertTrue(Policy.isProblem(RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: "Fallback microphone", isFallback: true)))
        XCTAssertFalse(Policy.isProblem(RecordingMicrophoneInfo(name: "  ", reason: nil, isFallback: true)), "nothing to name")
    }

    func testMicChipNamesTheMicOnlyWhenTheRuleSaysSo() {
        // Bottom pill (classic, the default): always named.
        XCTAssertTrue(MicChipDisplay.name.showsName(isRevealed: false, isFallback: false, hasProblem: false))
        // Notch: glyph plus hover tooltip, named inside only for a problem.
        XCTAssertFalse(MicChipDisplay.glyphUnlessProblem.showsName(isRevealed: true, isFallback: false, hasProblem: false))
        XCTAssertTrue(MicChipDisplay.glyphUnlessProblem.showsName(isRevealed: false, isFallback: true, hasProblem: false))
        XCTAssertTrue(MicChipDisplay.glyphUnlessProblem.showsName(isRevealed: false, isFallback: false, hasProblem: true))
        // Minimal pill: never named in the chip.
        XCTAssertFalse(MicChipDisplay.glyph.showsName(isRevealed: true, isFallback: true, hasProblem: true))
        // Compact pill keeps its own fold.
        XCTAssertTrue(MicChipDisplay.revealThenCollapse.showsName(isRevealed: true, isFallback: false, hasProblem: false))
        XCTAssertFalse(MicChipDisplay.revealThenCollapse.showsName(isRevealed: false, isFallback: false, hasProblem: false))
    }

    @MainActor
    func testMicChipRevealMemorySkipsRepeatForSameMicAndReRevealsOnSwitchOrFallback() {
        RecordingMicChip.resetRevealMemory()
        defer { RecordingMicChip.resetRevealMemory() }

        let builtIn = RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: nil, isFallback: false)
        let airPods = RecordingMicrophoneInfo(name: "AirPods Pro", reason: nil, isFallback: false)
        let fallback = RecordingMicrophoneInfo(name: "MacBook Pro Microphone", reason: "Fallback microphone", isFallback: true)

        XCTAssertTrue(RecordingMicChip.shouldRevealInitially(display: .revealThenCollapse, info: builtIn))
        RecordingMicChip.markRevealedForTesting(builtIn.name)

        // Repeat dictation on the same non-fallback mic starts folded to avoid width pop.
        XCTAssertFalse(RecordingMicChip.shouldRevealInitially(display: .revealThenCollapse, info: builtIn))
        // Fallback still reveals, and switching to a different mic reveals again.
        XCTAssertTrue(RecordingMicChip.shouldRevealInitially(display: .revealThenCollapse, info: fallback))
        XCTAssertTrue(RecordingMicChip.shouldRevealInitially(display: .revealThenCollapse, info: airPods))
        // Non-collapse modes are unaffected by reveal memory.
        XCTAssertTrue(RecordingMicChip.shouldRevealInitially(display: .name, info: builtIn))
        XCTAssertTrue(RecordingMicChip.shouldRevealInitially(display: .glyph, info: builtIn))
    }

    func testTinyIndicatorsGetAHoverTargetTheirOwnSize() {
        let slit = CGRect(x: 722, y: 0, width: 68, height: 2.5)
        let hover = MicroMicDisplayPolicy.hoverRect(around: slit)
        XCTAssertEqual(hover.width, 68, "wide enough already")
        XCTAssertEqual(hover.height, MicroMicDisplayPolicy.minimumHoverSide)
        XCTAssertEqual(hover.midY, slit.midY, accuracy: 0.001)
        let dot = CGRect(x: 100, y: 100, width: 16, height: 16)
        XCTAssertEqual(MicroMicDisplayPolicy.hoverRect(around: dot).size, CGSize(width: 24, height: 24))
        XCTAssertEqual(MicroMicDisplayPolicy.hoverRect(around: .zero), .zero)
    }

    func testMicTooltipSitsOnTheSideWithRoom() {
        typealias Policy = MicroMicDisplayPolicy
        let visible = CGRect(x: 0, y: 40, width: 1512, height: 910)
        let any = CGRect(x: 10, y: 400, width: 16, height: 16)
        XCTAssertEqual(Policy.tooltipEdge(for: .leftMarginSliver, indicator: any, visibleFrame: visible), .right)
        XCTAssertEqual(Policy.tooltipEdge(for: .bezelSlit, indicator: any, visibleFrame: visible), .above)
        XCTAssertEqual(Policy.tooltipEdge(for: .cornerChamfer, indicator: any, visibleFrame: visible), .above)
        XCTAssertEqual(Policy.tooltipEdge(for: .caretDot, indicator: any, visibleFrame: visible), .above)
        XCTAssertEqual(Policy.tooltipEdge(for: .windowCornerPip, indicator: any, visibleFrame: visible), .below)
        XCTAssertEqual(Policy.tooltipEdge(for: .menuBarGlyph, indicator: any, visibleFrame: visible), .below)

        // Glass Orb: follows where it was dropped.
        let orb = CGSize(width: 32, height: 32)
        func orbAt(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(origin: CGPoint(x: x, y: y), size: orb) }
        XCTAssertEqual(Policy.tooltipEdge(for: .glassOrb, indicator: orbAt(740, 52), visibleFrame: visible), .above, "bottom centre")
        XCTAssertEqual(Policy.tooltipEdge(for: .glassOrb, indicator: orbAt(740, 900), visibleFrame: visible), .below, "top centre")
        XCTAssertEqual(Policy.tooltipEdge(for: .glassOrb, indicator: orbAt(12, 480), visibleFrame: visible), .right, "left middle")
        XCTAssertEqual(Policy.tooltipEdge(for: .glassOrb, indicator: orbAt(1468, 480), visibleFrame: visible), .left, "right middle")
        XCTAssertEqual(Policy.tooltipEdge(for: .glassOrb, indicator: orbAt(1468, 52), visibleFrame: visible), .above, "bottom right")
        XCTAssertEqual(Policy.tooltipEdge(for: .glassOrb, indicator: orbAt(740, 52), visibleFrame: nil), .above)
    }

    func testFloatingTooltipIsPlacedOutsideAndNeverClipped() {
        let clamp = CGRect(x: 8, y: 48, width: 1496, height: 894)
        let card = CGSize(width: 120, height: 34)
        let gap = FloatingTooltipPlacement.anchorGap

        // Above a bottom-centre orb, centred on it.
        let orb = CGRect(x: 740, y: 60, width: 32, height: 32)
        let above = FloatingTooltipPlacement.cardOrigin(cardSize: card, anchor: orb, edge: .above, clampRect: clamp)
        XCTAssertEqual(above, CGPoint(x: 696, y: orb.maxY + gap))

        // Beside the left sliver, vertically centred, never over it.
        let sliver = CGRect(x: 0, y: 470, width: 4, height: 36)
        let right = FloatingTooltipPlacement.cardOrigin(cardSize: card, anchor: sliver, edge: .right, clampRect: clamp)
        XCTAssertEqual(right.x, sliver.maxX + gap)
        XCTAssertEqual(right.y, sliver.midY - card.height / 2)

        // A right-edge orb asked for .right flips to .left.
        let edgeOrb = CGRect(x: 1470, y: 470, width: 32, height: 32)
        let flipped = FloatingTooltipPlacement.cardOrigin(cardSize: card, anchor: edgeOrb, edge: .right, clampRect: clamp)
        XCTAssertEqual(flipped.x, edgeOrb.minX - gap - card.width)

        // Below a menu bar item near the top: stays below; a corner chamfer's
        // tooltip slides in from the left edge instead of running off it.
        let menuItem = CGRect(x: 1400, y: 952, width: 38, height: 22)
        let below = FloatingTooltipPlacement.cardOrigin(cardSize: card, anchor: menuItem, edge: .below, clampRect: clamp)
        XCTAssertLessThanOrEqual(below.y, menuItem.minY - gap - card.height)
        XCTAssertLessThanOrEqual(below.y + card.height, clamp.maxY, "kept on screen")
        let chamfer = CGRect(x: 0, y: 0, width: 22, height: 22)
        let chamferTip = FloatingTooltipPlacement.cardOrigin(cardSize: card, anchor: chamfer, edge: .above, clampRect: clamp)
        XCTAssertEqual(chamferTip.x, clamp.minX)
        XCTAssertGreaterThanOrEqual(chamferTip.y, clamp.minY)
        XCTAssertGreaterThan(chamferTip.y, chamfer.maxY, "never covers the chamfer")
    }

    func testOnlyTheSmallClicklessStylesUseTheHoverMonitor() {
        let hoverOnly = DictationIndicatorStyle.allCases.filter { MicroDictationIndicatorController.showsMicOnHoverOnly($0) }
        XCTAssertEqual(Set(hoverOnly), [.caretDot, .windowCornerPip, .bezelSlit, .cornerChamfer])
    }

    func testBottomPillDefaultsToClassic() {
        XCTAssertEqual(BottomPillLayout(rawValue: Defaults.Keys.bottomPillLayout.defaultValue), .classic)
    }

    // MARK: - Caret lag: anchor refresh

    func testAnchorRefreshPolicyBurstsOnActivityAndIdlesOtherwise() {
        typealias Policy = MicroAnchorRefreshPolicy
        XCTAssertTrue(Policy.shouldRefresh(now: 10, lastRefreshAt: nil, lastActivityAt: nil, isMouseButtonDown: false))
        // A window drag: every frame.
        XCTAssertTrue(Policy.shouldRefresh(now: 10, lastRefreshAt: 9.99, lastActivityAt: nil, isMouseButtonDown: true))
        // Just after a caret/scroll/AX event: every frame.
        XCTAssertTrue(Policy.shouldRefresh(now: 10, lastRefreshAt: 9.984, lastActivityAt: 9.7, isMouseButtonDown: false))
        // Quiet: a 100 ms heartbeat, far tighter than the old 250 ms poll.
        XCTAssertFalse(Policy.shouldRefresh(now: 10, lastRefreshAt: 9.95, lastActivityAt: 8, isMouseButtonDown: false))
        XCTAssertTrue(Policy.shouldRefresh(now: 10, lastRefreshAt: 9.85, lastActivityAt: 8, isMouseButtonDown: false))
        XCTAssertLessThan(Policy.idleInterval, 0.25)

        XCTAssertTrue(Policy.needsFullResolve(now: 10, lastFullResolveAt: nil, focusInvalidated: false))
        XCTAssertTrue(Policy.needsFullResolve(now: 10, lastFullResolveAt: 9.99, focusInvalidated: true))
        XCTAssertFalse(Policy.needsFullResolve(now: 10, lastFullResolveAt: 9.5, focusInvalidated: false))
        XCTAssertTrue(Policy.needsFullResolve(now: 10, lastFullResolveAt: 9, focusInvalidated: false))
    }

    func testCaretAnchorTiersFromTrackedReads() {
        let screen = MicroScreenSnapshot(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 40, width: 1512, height: 910)
        )
        let panel = CGSize(width: 36, height: 36)
        let pointer = CGPoint(x: 600, y: 400)

        let caret = MicroIndicatorAnchorResolver.caretAnchor(
            caretAppKitRect: CGRect(x: 300, y: 500, width: 2, height: 18),
            elementAppKitRect: CGRect(x: 100, y: 100, width: 400, height: 200),
            pointer: pointer,
            panelSize: panel,
            screens: [screen],
            fallbackScreen: screen
        )
        XCTAssertEqual(caret?.tier, .caretRange)
        XCTAssertEqual(
            caret?.origin,
            MicroIndicatorAnchorResolver.caretDotOrigin(
                caretAppKitRect: CGRect(x: 300, y: 500, width: 2, height: 18),
                panelSize: panel,
                visibleFrame: screen.visibleFrame
            )
        )

        // A degenerate caret falls back to the focused field's corner.
        let field = MicroIndicatorAnchorResolver.caretAnchor(
            caretAppKitRect: .zero,
            elementAppKitRect: CGRect(x: 100, y: 100, width: 400, height: 200),
            pointer: pointer,
            panelSize: panel,
            screens: [screen],
            fallbackScreen: screen
        )
        XCTAssertEqual(field, CaretAnchorResult(origin: CGPoint(x: 468, y: 96), tier: .focusedElement))

        let fallback = MicroIndicatorAnchorResolver.caretAnchor(
            caretAppKitRect: nil,
            elementAppKitRect: nil,
            pointer: pointer,
            panelSize: panel,
            screens: [screen],
            fallbackScreen: screen
        )
        XCTAssertEqual(fallback?.tier, .pointer)

        // No usable window: the pip goes to the target screen's corner.
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolvedWindowCornerPipOrigin(
                windowAppKitRect: CGRect(x: 0, y: 0, width: 50, height: 50),
                panelSize: panel,
                screens: [screen],
                fallbackScreen: screen
            ),
            MicroIndicatorAnchorResolver.windowCornerPipOrigin(
                windowAppKitRect: screen.visibleFrame,
                panelSize: panel,
                visibleFrame: screen.visibleFrame
            )
        )
    }

    func testGlassOrbOpticsCoversAllTintsAndPhaseOverrides() {
        var absorptions: Set<[Float]> = []
        for tint in GlassOrbTint.allCases {
            let optics = GlassOrbOptics.forTint(tint)
            XCTAssertEqual(optics.isClear, tint == .clear)
            for scalar in [
                optics.absorb.x, optics.absorb.y, optics.absorb.z,
                optics.coreA.x, optics.coreA.y, optics.coreA.z,
                optics.coreB.x, optics.coreB.y, optics.coreB.z,
                optics.caustic.x, optics.caustic.y, optics.caustic.z,
            ] {
                XCTAssertTrue(scalar.isFinite && scalar > 0)
            }
            absorptions.insert([optics.absorb.x, optics.absorb.y, optics.absorb.z])

            // Plain dictation and processing honor the selected glass tint.
            XCTAssertEqual(GlassOrbOptics.resolve(tint: tint, phase: .listening(mode: .dictation)), optics)
            XCTAssertEqual(GlassOrbOptics.resolve(tint: tint, phase: .processing), optics)
        }
        XCTAssertEqual(absorptions.count, GlassOrbTint.allCases.count)

        // Semantic states override the user tint consistently across presets.
        let memoOptics = GlassOrbOptics.resolve(tint: .blue, phase: .listening(mode: .memo))
        let commandOptics = GlassOrbOptics.resolve(tint: .blue, phase: .command)
        let doneOptics = GlassOrbOptics.resolve(tint: .blue, phase: .done)
        let errorOptics = GlassOrbOptics.resolve(tint: .blue, phase: .error)
        XCTAssertNotEqual(memoOptics, GlassOrbOptics.forTint(.blue))
        XCTAssertNotEqual(commandOptics, GlassOrbOptics.forTint(.blue))
        XCTAssertNotEqual(doneOptics, GlassOrbOptics.forTint(.blue))
        XCTAssertNotEqual(errorOptics, GlassOrbOptics.forTint(.blue))
        XCTAssertFalse(memoOptics.isClear || commandOptics.isClear || doneOptics.isClear || errorOptics.isClear)
    }

    func testGlassOrbMetalUniformLayoutAndShaderCompilation() throws {
        XCTAssertEqual(MemoryLayout<GlassOrbUniforms>.stride, 96)
        XCTAssertEqual(MemoryLayout<GlassOrbUniforms>.alignment, 16)

        guard let device = MTLCreateSystemDefaultDevice() else {
            return
        }
        let library = try GlassOrbMetalPipeline.compileLibrary(device: device)
        XCTAssertNotNil(library.makeFunction(name: "glassOrbVertex"))
        XCTAssertNotNil(library.makeFunction(name: "glassOrbFragment"))
    }

    func testDisplayPinningAcrossTargetScreenCaretAndWindowCornerPip() throws {
        let primary = MicroScreenSnapshot(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 40, width: 1512, height: 910)
        )
        let secondary = MicroScreenSnapshot(
            displayID: 2,
            frame: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1512, y: 64, width: 2560, height: 1350)
        )
        let screens = [primary, secondary]
        let panel = CGSize(width: 36, height: 36)

        // Pinned overrides both preferredDisplayID and mouseLocation.
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolveTargetScreen(
                pinnedDisplayId: 1,
                screens: screens,
                mouseLocation: CGPoint(x: 2000, y: 500),
                preferredDisplayID: 2
            ),
            primary
        )
        // Disconnected pinned display falls back to preferredDisplayID -> pointer -> first.
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolveTargetScreen(
                pinnedDisplayId: 999,
                screens: screens,
                mouseLocation: CGPoint(x: 300, y: 500),
                preferredDisplayID: 2
            ),
            secondary
        )
        // Unpinned uses preferredDisplayID, then pointer, then first.
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolveTargetScreen(
                pinnedDisplayId: nil,
                screens: screens,
                mouseLocation: CGPoint(x: 300, y: 500),
                preferredDisplayID: 2
            ),
            secondary
        )
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolveTargetScreen(
                pinnedDisplayId: nil,
                screens: screens,
                mouseLocation: CGPoint(x: 2000, y: 500),
                preferredDisplayID: nil
            ),
            secondary
        )

        // Caret / focused field / pointer ON pinned screen attaches normally.
        let caretOnPrimary = CGRect(x: 300, y: 500, width: 2, height: 18)
        let attachedCaret = try XCTUnwrap(
            MicroIndicatorAnchorResolver.caretAnchor(
                caretAppKitRect: caretOnPrimary,
                elementAppKitRect: nil,
                pointer: CGPoint(x: 2000, y: 500),
                panelSize: panel,
                screens: screens,
                fallbackScreen: primary,
                pinnedScreen: primary
            )
        )
        XCTAssertEqual(attachedCaret.tier, .caretRange)
        XCTAssertEqual(
            attachedCaret.origin,
            MicroIndicatorAnchorResolver.caretDotOrigin(
                caretAppKitRect: caretOnPrimary,
                panelSize: panel,
                visibleFrame: primary.visibleFrame
            )
        )

        // Caret / focused field / pointer ON secondary rests cleanly inside primary.visibleFrame.
        let caretOnSecondary = CGRect(x: 1800, y: 600, width: 2, height: 18)
        let elementOnSecondary = CGRect(x: 1700, y: 500, width: 400, height: 200)
        let offscreenCaret = try XCTUnwrap(
            MicroIndicatorAnchorResolver.caretAnchor(
                caretAppKitRect: caretOnSecondary,
                elementAppKitRect: elementOnSecondary,
                pointer: CGPoint(x: 2000, y: 500),
                panelSize: panel,
                screens: screens,
                fallbackScreen: primary,
                pinnedScreen: primary
            )
        )
        XCTAssertEqual(offscreenCaret.tier, .pointer)
        XCTAssertTrue(primary.visibleFrame.contains(CGPoint(x: offscreenCaret.origin.x + panel.width / 2, y: offscreenCaret.origin.y + panel.height / 2)))

        // Window on pinned screen attaches to its corner; window on secondary falls back to pinned corner.
        let windowOnPrimary = CGRect(x: 200, y: 200, width: 700, height: 500)
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolvedWindowCornerPipOrigin(
                windowAppKitRect: windowOnPrimary,
                panelSize: panel,
                screens: screens,
                fallbackScreen: primary,
                pinnedScreen: primary
            ),
            MicroIndicatorAnchorResolver.windowCornerPipOrigin(
                windowAppKitRect: windowOnPrimary,
                panelSize: panel,
                visibleFrame: primary.visibleFrame
            )
        )
        let windowOnSecondary = CGRect(x: 1700, y: 200, width: 800, height: 600)
        XCTAssertEqual(
            MicroIndicatorAnchorResolver.resolvedWindowCornerPipOrigin(
                windowAppKitRect: windowOnSecondary,
                panelSize: panel,
                screens: screens,
                fallbackScreen: primary,
                pinnedScreen: primary
            ),
            MicroIndicatorAnchorResolver.windowCornerPipOrigin(
                windowAppKitRect: primary.visibleFrame,
                panelSize: panel,
                visibleFrame: primary.visibleFrame
            )
        )
    }

    func testWebUIBridgeDisplayOptionsAndPinnedDisplayPatch() {
        let options = WebUIBridge.displayOptions(from: [
            (id: 1, name: "Studio Display", isPrimary: true),
            (id: 2, name: "  Studio Display ", isPrimary: false),
            (id: 3, name: "   ", isPrimary: false),
        ])
        XCTAssertEqual(
            options,
            [
                WebUIBridge.DisplayOption(id: 1, name: "Studio Display (1)", isPrimary: true),
                WebUIBridge.DisplayOption(id: 2, name: "Studio Display (2)", isPrimary: false),
                WebUIBridge.DisplayOption(id: 3, name: "Display 3", isPrimary: false),
            ]
        )

        let settings = SettingsManager.shared
        let originalPinned = settings.pinnedDisplayId
        defer { settings.pinnedDisplayId = originalPinned }

        WebUIBridge.applySettingsPatch(["pinnedDisplayId": 42], to: settings)
        XCTAssertEqual(settings.pinnedDisplayId, 42)

        // Bool (ObjC NSNumber) and non-positive integers are ignored.
        WebUIBridge.applySettingsPatch(["pinnedDisplayId": true], to: settings)
        XCTAssertEqual(settings.pinnedDisplayId, 42)
        WebUIBridge.applySettingsPatch(["pinnedDisplayId": 0], to: settings)
        XCTAssertEqual(settings.pinnedDisplayId, 42)
        WebUIBridge.applySettingsPatch(["pinnedDisplayId": -7], to: settings)
        XCTAssertEqual(settings.pinnedDisplayId, 42)

        let full = WebUIBridge.makeFullSettings(
            settings: settings,
            mics: [],
            templates: [],
            calendarAuthorized: false,
            isLoggedIn: false,
            availableDisplays: options
        )
        XCTAssertEqual(full.pinnedDisplayId, 42)
        XCTAssertEqual(full.availableDisplays, options)

        WebUIBridge.applySettingsPatch(["pinnedDisplayId": NSNull()], to: settings)
        XCTAssertNil(settings.pinnedDisplayId)
    }

    func testLeftMarginSliverAndGlassOrbRestoreClickThroughImmediatelyOnExit() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to host floating micro panel")
        let settings = SettingsManager.shared
        let savedStyle = settings.dictationIndicatorStyle
        let savedOrbSize = settings.glassOrbSize
        let savedOrbPosition = settings.glassOrbPosition
        let savedModel = settings.selectedModelId
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.glassOrbSize = savedOrbSize
            settings.glassOrbPosition = savedOrbPosition
            settings.selectedModelId = savedModel
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MicroIndicatorClickThrough-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = MicroStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")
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
        settings.dictationIndicatorStyle = .leftMarginSliver
        let controller = MicroDictationIndicatorController(
            coordinator: appState.notchCoordinator,
            appState: appState
        )
        var pointer = CGPoint(x: -10_000, y: -10_000)
        var pressedButtons = 0
        controller.pointerLocationProvider = { pointer }
        controller.pressedMouseButtonsProvider = { pressedButtons }
        controller.setup()
        defer { controller.teardown() }

        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        for _ in 0..<40 where !(controller.isVisible && controller.presentationForTesting.isPresented) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(controller.isVisible, "micro panel must be visible when screen is present and model is loaded")
        let panel = try XCTUnwrap(controller.panelForTesting)

        // Hover sliver and wait past 110 ms widen delay -> panel becomes interactive.
        pointer = CGPoint(x: panel.frame.minX + 2, y: panel.frame.midY)
        controller.handlePointerMoveForTesting()
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(controller.presentationForTesting.isHovered)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.acceptsMouseMovedEvents)

        // Move pointer off the sliver: click-through must return immediately, not after 180 ms.
        pointer = CGPoint(x: panel.frame.minX + 80, y: panel.frame.midY)
        controller.handlePointerMoveForTesting()
        XCTAssertTrue(panel.ignoresMouseEvents, "leaving sliver must restore click-through immediately")
        XCTAssertFalse(panel.acceptsMouseMovedEvents)

        // Switch to Glass Orb and verify halo outside orb circle stays click-through.
        settings.dictationIndicatorStyle = .glassOrb
        try await Task.sleep(for: .milliseconds(80))
        let orbCenter = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        pointer = orbCenter
        controller.handlePointerMoveForTesting()
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.acceptsMouseMovedEvents)

        let haloPoint = CGPoint(x: panel.frame.minX + 2, y: panel.frame.minY + 2)
        pointer = haloPoint
        controller.handlePointerMoveForTesting()
        XCTAssertTrue(panel.ignoresMouseEvents, "transparent halo around Glass Orb must pass clicks through")
        XCTAssertFalse(panel.acceptsMouseMovedEvents)

        // External drag entering Glass Orb stays click-through until leftMouseUp.
        pressedButtons = 1 << 0
        pointer = orbCenter
        controller.handlePointerEventForTesting(type: .leftMouseDragged)
        XCTAssertTrue(panel.ignoresMouseEvents, "held external drag over Glass Orb must remain click-through")
        // Delayed older .leftMouseUp / .otherMouseUp with live button held stays click-through.
        controller.handlePointerEventForTesting(type: .leftMouseUp)
        XCTAssertTrue(panel.ignoresMouseEvents)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(panel.ignoresMouseEvents)

        pressedButtons = 1 << 3
        controller.handlePointerEventForTesting(type: .otherMouseDragged, buttonNumber: 3)
        controller.handlePointerEventForTesting(type: .otherMouseUp, buttonNumber: 3)
        XCTAssertTrue(panel.ignoresMouseEvents)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(panel.ignoresMouseEvents)

        // Legitimate release with briefly stale button bit re-arms stationary cursor once released.
        pressedButtons = 1 << 0
        controller.handlePointerEventForTesting(type: .leftMouseUp)
        XCTAssertTrue(panel.ignoresMouseEvents)
        pressedButtons = 0
        let orbRearmDeadline = ContinuousClock().now + .milliseconds(200)
        while ContinuousClock().now < orbRearmDeadline, panel.ignoresMouseEvents {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(panel.ignoresMouseEvents, "releasing external drag over Glass Orb re-arms mouse acceptance")

        // Normal release (bit already cleared) re-arms synchronously.
        pointer = haloPoint
        controller.handlePointerMoveForTesting()
        XCTAssertTrue(panel.ignoresMouseEvents)
        pressedButtons = 1 << 0
        pointer = orbCenter
        controller.handlePointerEventForTesting(type: .leftMouseDragged)
        XCTAssertTrue(panel.ignoresMouseEvents)
        pressedButtons = 0
        controller.handlePointerEventForTesting(type: .leftMouseUp)
        XCTAssertFalse(panel.ignoresMouseEvents)

        // Hiding while an orb drag is active clears orbDrag and restores click-through.
        pressedButtons = 1 << 0
        controller.beginOrbDragForTesting()
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)
        appState.notchCoordinator.setState(.idle)
        for _ in 0..<40 where controller.presentationForTesting.isPresented {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(
            controller.hasActiveOrbDragForTesting,
            "diag isVisible=\(panel.isVisible) ignoresMouse=\(panel.ignoresMouseEvents) presented=\(controller.presentationForTesting.isPresented) recovery=\(controller.hasPendingStaleOrbDragRecoveryForTesting) pressed=\(pressedButtons)"
        )
        XCTAssertTrue(panel.ignoresMouseEvents)
    }

    func testLeftMarginSliverIgnoresExternalDragAndQueuedMoveAfterDismissal() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to host floating micro panel")
        let settings = SettingsManager.shared
        let savedStyle = settings.dictationIndicatorStyle
        let savedModel = settings.selectedModelId
        let savedOrbPosition = settings.glassOrbPosition
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.selectedModelId = savedModel
            settings.glassOrbPosition = savedOrbPosition
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SliverExternalDrag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = MicroStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")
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
        settings.dictationIndicatorStyle = .leftMarginSliver
        let controller = MicroDictationIndicatorController(
            coordinator: appState.notchCoordinator,
            appState: appState
        )
        var pointer = CGPoint(x: -10_000, y: -10_000)
        var pressedButtons = 0
        controller.pointerLocationProvider = { pointer }
        controller.pressedMouseButtonsProvider = { pressedButtons }
        controller.setup()
        defer { controller.teardown() }

        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        for _ in 0..<40 where !(controller.isVisible && controller.presentationForTesting.isPresented) {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(controller.isVisible)
        let panel = try XCTUnwrap(controller.panelForTesting)
        let sliverPoint = CGPoint(x: panel.frame.minX + 2, y: panel.frame.midY)

        // Holding an external drag across the sliver must not arm hover or accept clicks.
        pressedButtons = 1 << 0
        pointer = sliverPoint
        controller.handlePointerEventForTesting(type: .leftMouseDragged)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(controller.presentationForTesting.isHovered)
        XCTAssertTrue(panel.ignoresMouseEvents)

        // Delayed older .leftMouseUp with live button still held must not arm sliver hover.
        controller.handlePointerEventForTesting(type: .leftMouseUp)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(controller.presentationForTesting.isHovered)
        XCTAssertTrue(panel.ignoresMouseEvents)

        // Legitimate release whose monitor tick sees a briefly stale bit still arms sliver hover after dwell.
        controller.handlePointerEventForTesting(type: .leftMouseUp)
        pressedButtons = 0
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(controller.presentationForTesting.isHovered)
        XCTAssertFalse(panel.ignoresMouseEvents)

        // Queued pointer moves delivered after dismissal (during fade-out while isPresented == false)
        // must leave the fading panel click-through.
        pointer = CGPoint(x: panel.frame.minX + 80, y: panel.frame.midY)
        controller.handlePointerMoveForTesting()
        appState.notchCoordinator.setState(.idle)
        for _ in 0..<40 where controller.presentationForTesting.isPresented {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(controller.presentationForTesting.isPresented)
        pointer = sliverPoint
        controller.handlePointerMoveForTesting()
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertFalse(controller.presentationForTesting.isHovered)
        XCTAssertTrue(panel.ignoresMouseEvents)
    }

    func testGlassOrbQueuedDragPreservesReleaseAndWatchdogRecoversLostMouseUp() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to host floating micro panel")
        let settings = SettingsManager.shared
        let savedStyle = settings.dictationIndicatorStyle
        let savedModel = settings.selectedModelId
        let savedOrbPosition = settings.glassOrbPosition
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.selectedModelId = savedModel
            settings.glassOrbPosition = savedOrbPosition
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrbQueuedRelease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = MicroStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")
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
        settings.dictationIndicatorStyle = .glassOrb
        settings.glassOrbPosition = GlassOrbGeometry.defaultPosition
        let controller = MicroDictationIndicatorController(
            coordinator: appState.notchCoordinator,
            appState: appState
        )
        var pointer = CGPoint(x: -10_000, y: -10_000)
        var pressedButtons = 0
        var pressCount = 0
        controller.pointerLocationProvider = { pointer }
        controller.pressedMouseButtonsProvider = { pressedButtons }
        controller.reduceMotionProvider = { false }
        controller.onOrbPressForTesting = { pressCount += 1 }
        controller.setup()
        defer { controller.teardown() }

        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        for _ in 0..<40 where !(controller.isVisible && controller.presentationForTesting.isPresented) {
            try await Task.sleep(for: .milliseconds(15))
        }
        let panel = try XCTUnwrap(controller.panelForTesting)
        let orbCenter = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        pointer = orbCenter
        controller.handlePointerMoveForTesting()
        XCTAssertFalse(panel.ignoresMouseEvents)

        let windowPoint = CGPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        pressedButtons = 1 << 0
        panel.sendEvent(downEvent)
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)

        // Queued drag arriving after physical release must NOT cancel orbDrag before mouseUp.
        pressedButtons = 0
        controller.handlePointerEventForTesting(type: .leftMouseDragged, isGlobal: false)
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)

        let upEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        )!
        panel.sendEvent(upEvent)
        XCTAssertFalse(
            controller.hasActiveOrbDragForTesting,
            "diag isVisible=\(panel.isVisible) ignoresMouse=\(panel.ignoresMouseEvents) presented=\(controller.presentationForTesting.isPresented) recovery=\(controller.hasPendingStaleOrbDragRecoveryForTesting) pressed=\(pressedButtons)"
        )
        XCTAssertEqual(pressCount, 1)

        // Truly lost mouseUp (no release event delivered) must recover via watchdog + grace without pointer moves.
        pressedButtons = 1 << 0
        controller.beginOrbDragForTesting()
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)
        pointer = CGPoint(x: panel.frame.minX + 2, y: panel.frame.minY + 2)
        pressedButtons = 0
        let deadline = ContinuousClock().now + .milliseconds(600)
        while ContinuousClock().now < deadline, controller.hasActiveOrbDragForTesting || !panel.ignoresMouseEvents {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(
            controller.hasActiveOrbDragForTesting,
            "diag isVisible=\(panel.isVisible) ignoresMouse=\(panel.ignoresMouseEvents) presented=\(controller.presentationForTesting.isPresented) recovery=\(controller.hasPendingStaleOrbDragRecoveryForTesting) pressed=\(pressedButtons)"
        )
        XCTAssertTrue(panel.ignoresMouseEvents)
    }

    func testGlassOrbOlderGlobalMouseUpDoesNotCancelNewActivePress() async throws {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no screen to host floating micro panel")
        let settings = SettingsManager.shared
        let savedStyle = settings.dictationIndicatorStyle
        let savedModel = settings.selectedModelId
        let savedOrbPosition = settings.glassOrbPosition
        defer {
            settings.dictationIndicatorStyle = savedStyle
            settings.selectedModelId = savedModel
            settings.glassOrbPosition = savedOrbPosition
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrbGlobalMouseUp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let stub = MicroStubTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3")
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
        settings.dictationIndicatorStyle = .glassOrb
        settings.glassOrbPosition = GlassOrbGeometry.defaultPosition
        let controller = MicroDictationIndicatorController(
            coordinator: appState.notchCoordinator,
            appState: appState
        )
        var pointer = CGPoint(x: -10_000, y: -10_000)
        var pressedButtons = 0
        var pressCount = 0
        controller.pointerLocationProvider = { pointer }
        controller.pressedMouseButtonsProvider = { pressedButtons }
        controller.reduceMotionProvider = { false }
        controller.onOrbPressForTesting = { pressCount += 1 }
        controller.setup()
        defer { controller.teardown() }

        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        for _ in 0..<40 where !(controller.isVisible && controller.presentationForTesting.isPresented) {
            try await Task.sleep(for: .milliseconds(15))
        }
        let panel = try XCTUnwrap(controller.panelForTesting)
        pointer = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        controller.handlePointerMoveForTesting()
        XCTAssertFalse(panel.ignoresMouseEvents)

        let windowPoint = CGPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
        let downEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        pressedButtons = 1 << 0
        panel.sendEvent(downEvent)
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)

        // An older global .leftMouseUp task running after the new local press started must not
        // arm the 80 ms recovery timer while button 0 is still held, so releasing at ~70 ms and
        // receiving AppKit mouseUp ~20 ms later (~90 ms total) still completes the click.
        controller.handlePointerEventForTesting(type: .leftMouseUp, isGlobal: true)
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)
        XCTAssertFalse(controller.hasPendingStaleOrbDragRecoveryForTesting, "held button must never arm recovery timer")
        try await Task.sleep(for: .milliseconds(70))
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)
        XCTAssertFalse(controller.hasPendingStaleOrbDragRecoveryForTesting)

        // Even if live NSEvent.mouseLocation jumps +20 pt after physical release, a queued .leftMouseDragged
        // near the click site must use event-time coordinates and NOT classify as an orb drag.
        pressedButtons = 0
        pointer = CGPoint(x: panel.frame.midX + 20, y: panel.frame.midY)
        let queuedWindowPoint = CGPoint(x: windowPoint.x + 1, y: windowPoint.y)
        let queuedDragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: queuedWindowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        panel.sendEvent(queuedDragEvent)
        controller.handlePointerEventForTesting(type: .leftMouseDragged, isGlobal: false)
        XCTAssertTrue(controller.hasActiveOrbDragForTesting)
        XCTAssertTrue(controller.hasPendingStaleOrbDragRecoveryForTesting)
        XCTAssertFalse(controller.presentationForTesting.isDragging)

        let upEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: queuedWindowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        )!
        panel.sendEvent(upEvent)
        XCTAssertFalse(
            controller.hasActiveOrbDragForTesting,
            "diag isVisible=\(panel.isVisible) ignoresMouse=\(panel.ignoresMouseEvents) presented=\(controller.presentationForTesting.isPresented) recovery=\(controller.hasPendingStaleOrbDragRecoveryForTesting) pressed=\(pressedButtons)"
        )
        XCTAssertFalse(controller.hasPendingStaleOrbDragRecoveryForTesting)
        XCTAssertEqual(pressCount, 1)

        // Contrast with a real >= 3 pt drag delivered through panel.sendEvent:
        // 1) A trailing queued drag after release must NOT jump to post-release live pointer coordinates.
        // 2) Pressing during the 200 ms snap-back settle animation must stop the animation so a 1 pt
        //    queued drag still measures 1 pt and completes the click instead of converting to a drag.
        appState.notchCoordinator.setState(.recording(mode: .dictation, level: 0.2, elapsed: 1))
        for _ in 0..<40 where !(controller.isVisible && controller.presentationForTesting.isPresented) {
            try await Task.sleep(for: .milliseconds(15))
        }
        pointer = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        controller.handlePointerMoveForTesting()
        XCTAssertFalse(panel.ignoresMouseEvents)

        let dragStartPoint = CGPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
        let dragDownEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: dragStartPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        pressedButtons = 1 << 0
        panel.sendEvent(dragDownEvent)

        let realDragPoint = CGPoint(x: dragStartPoint.x + 24, y: dragStartPoint.y)
        let realDragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: realDragPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        panel.sendEvent(realDragEvent)
        XCTAssertTrue(controller.presentationForTesting.isDragging)
        let originAfterDrag1 = panel.frame.origin

        pressedButtons = 0
        pointer = CGPoint(x: panel.frame.midX + 200, y: panel.frame.midY + 200)
        let trailingDragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: realDragPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        panel.sendEvent(trailingDragEvent)
        XCTAssertEqual(panel.frame.origin.x, originAfterDrag1.x, accuracy: 0.01)
        XCTAssertEqual(panel.frame.origin.y, originAfterDrag1.y, accuracy: 0.01)

        let realDragUpEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: realDragPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        )!
        panel.sendEvent(realDragUpEvent)
        XCTAssertFalse(
            controller.hasActiveOrbDragForTesting,
            "diag isVisible=\(panel.isVisible) ignoresMouse=\(panel.ignoresMouseEvents) presented=\(controller.presentationForTesting.isPresented) recovery=\(controller.hasPendingStaleOrbDragRecoveryForTesting) pressed=\(pressedButtons)"
        )
        XCTAssertFalse(controller.presentationForTesting.isDragging)
        XCTAssertEqual(pressCount, 1)
        XCTAssertEqual(settings.glassOrbPosition.x, GlassOrbGeometry.defaultPosition.x, accuracy: 0.01)

        // Wait briefly into the 200 ms snap-back animation, then press again: settle animation must stop.
        try await Task.sleep(for: .milliseconds(25))
        pointer = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        controller.handlePointerMoveForTesting()
        XCTAssertFalse(panel.ignoresMouseEvents)

        let settleDownPoint = CGPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
        let settleDownEvent = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: settleDownPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        pressedButtons = 1 << 0
        panel.sendEvent(settleDownEvent)
        let stoppedOrigin = panel.frame.origin
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(panel.frame.origin.x, stoppedOrigin.x, accuracy: 0.01)
        XCTAssertEqual(panel.frame.origin.y, stoppedOrigin.y, accuracy: 0.01)

        pressedButtons = 0
        let settleQueuedPoint = CGPoint(x: settleDownPoint.x + 1, y: settleDownPoint.y)
        let settleQueuedDragEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: settleQueuedPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        panel.sendEvent(settleQueuedDragEvent)
        XCTAssertFalse(controller.presentationForTesting.isDragging)

        let settleUpEvent = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: settleQueuedPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        )!
        panel.sendEvent(settleUpEvent)
        XCTAssertFalse(
            controller.hasActiveOrbDragForTesting,
            "diag isVisible=\(panel.isVisible) ignoresMouse=\(panel.ignoresMouseEvents) presented=\(controller.presentationForTesting.isPresented) recovery=\(controller.hasPendingStaleOrbDragRecoveryForTesting) pressed=\(pressedButtons)"
        )
        XCTAssertEqual(pressCount, 2)
    }

    func testMicroIndicatorCalloutIsClickThroughForActionlessIssuesAndInteractiveOnlyWithAction() {
        let content = MicroIndicatorCalloutContent.issue(message: "Couldn't paste", subtype: .paste)
        let actionlessIssue = notchIssuePresentation(
            message: "Copied to clipboard — press ⌘V to paste.",
            subtype: .paste
        )
        XCTAssertNil(actionlessIssue.actionLabel)
        XCTAssertFalse(content.isInteractive(for: actionlessIssue))

        let loadingModelIssue = notchIssuePresentation(
            message: "Loading local model...",
            subtype: .model
        )
        XCTAssertNil(loadingModelIssue.actionLabel)
        XCTAssertFalse(content.isInteractive(for: loadingModelIssue))

        let actionableIssue = notchIssuePresentation(
            message: "Microphone permission required",
            subtype: .microphone
        )
        XCTAssertNotNil(actionableIssue.actionLabel)
        XCTAssertTrue(content.isInteractive(for: actionableIssue))

        let controller = MicroIndicatorCalloutController()
        defer { controller.teardown() }
        let anchor = CGRect(x: 100, y: 100, width: 32, height: 32)

        controller.sync(content, anchor: anchor, edge: .above, issue: actionlessIssue, onAction: {})
        XCTAssertEqual(controller.panelForTesting?.ignoresMouseEvents, true)

        controller.sync(content, anchor: anchor, edge: .above, issue: actionableIssue, onAction: {})
        XCTAssertEqual(controller.panelForTesting?.ignoresMouseEvents, false)

        controller.sync(.live("Hello world"), anchor: anchor, edge: .above, issue: nil, onAction: {})
        XCTAssertEqual(controller.panelForTesting?.ignoresMouseEvents, true)
    }
}

private final class MicroStubTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    let displayName: String
    let description = "Micro test transcriber"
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

// MARK: - Memory whisper beside the caret

extension MicroDictationIndicatorTests {
    private func caretWhisper(isMorphed: Bool = true, isHovered: Bool = false) -> GlassPillWhisper {
        GlassPillWhisper(
            WordLearningPrompt(
                kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
            ).whisper,
            isMorphed: isMorphed,
            isHovered: isHovered
        )
    }

    func testCaretWhisperIsA24PointCapsuleThatHugsItsRow() {
        XCTAssertEqual(MemoryWhisperCaretGeometry.height, 24)
        XCTAssertEqual(MemoryWhisperCaretGeometry.gap, 8)
        XCTAssertEqual(MemoryWhisperCaretGeometry.driftDistance, 10)
        XCTAssertEqual(MemoryWhisperCaretGeometry.font.pointSize, 11)

        let spoken = MemoryWhisperCaretGeometry.capsuleSize(for: caretWhisper(isMorphed: false))
        let resolved = MemoryWhisperCaretGeometry.capsuleSize(for: caretWhisper())
        let hovered = MemoryWhisperCaretGeometry.capsuleSize(for: caretWhisper(isHovered: true))
        for size in [spoken, resolved, hovered] {
            XCTAssertEqual(size.height, 24)
            XCTAssertEqual(size.width, size.width.rounded(.up))
        }
        XCTAssertLessThan(spoken.width, resolved.width)
        XCTAssertLessThan(resolved.width, hovered.width)
        XCTAssertGreaterThanOrEqual(
            hovered.width - resolved.width,
            MemoryWhisperCaretGeometry.buttonWidth("Undo") - MemoryWhisperCaretGeometry.horizontalPadding
        )
        // The panel is sized once, for the widest the row gets.
        XCTAssertEqual(MemoryWhisperCaretGeometry.widestCapsuleSize(for: caretWhisper().whisper), hovered)
        XCTAssertEqual(
            MemoryWhisperCaretGeometry.widestCapsuleSize(for: caretWhisper(isMorphed: false).whisper),
            hovered
        )

        // Answered: only "Undone", narrower than the pair.
        var prompt = WordLearningPrompt(
            kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
        )
        prompt.feedback = .undone(label: "Undone")
        let status = MemoryWhisperCaretGeometry.capsuleSize(for: GlassPillWhisper(prompt.whisper, isHovered: true))
        XCTAssertEqual(status.height, 24)
        XCTAssertLessThan(status.width, resolved.width)

        // However long the words, each side is capped.
        let long = GlassPillWhisper(WordLearningPrompt(kind: .autoLearned(pairs: [WordLearningPair(
            spoken: String(repeating: "supercalifragilistic", count: 4),
            written: String(repeating: "Expialidocious", count: 6)
        )])).whisper, isHovered: true)
        XCTAssertLessThanOrEqual(
            MemoryWhisperCaretGeometry.capsuleSize(for: long).width,
            MemoryWhisperCaretGeometry.maxLeadWidth + MemoryWhisperCaretGeometry.maxTextWidth + 120
        )
    }

    func testCaretWhisperSitsEightPointsAboveTheCaretAndStaysOnScreen() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 860)
        let size = CGSize(width: 150, height: MemoryWhisperCaretGeometry.height)

        // Centred on the caret, 8 pt above it (AppKit: up is +y).
        let caret = CGRect(x: 600, y: 400, width: 2, height: 18)
        let frame = MemoryWhisperCaretGeometry.capsuleFrame(caretRect: caret, capsuleSize: size, visibleFrame: visible)
        XCTAssertEqual(frame.size, size)
        XCTAssertEqual(frame.minY, caret.maxY + 8, accuracy: 0.001)
        XCTAssertEqual(frame.midX, caret.midX, accuracy: 0.001)

        // No room above: 8 pt below instead.
        let high = CGRect(x: 600, y: 836, width: 2, height: 18)
        let below = MemoryWhisperCaretGeometry.capsuleFrame(caretRect: high, capsuleSize: size, visibleFrame: visible)
        XCTAssertEqual(below.maxY, high.minY - 8, accuracy: 0.001)
        XCTAssertEqual(below.midX, high.midX, accuracy: 0.001)

        // At either edge it slides in, never off screen.
        let safe = visible.insetBy(dx: MemoryWhisperCaretGeometry.screenMargin, dy: MemoryWhisperCaretGeometry.screenMargin)
        for x in [CGFloat(0), 4, 1436, 1440] {
            for y in [CGFloat(0), 2, 400, 840, 858] {
                let edge = MemoryWhisperCaretGeometry.capsuleFrame(
                    caretRect: CGRect(x: x, y: y, width: 2, height: 18),
                    capsuleSize: size,
                    visibleFrame: visible
                )
                XCTAssertTrue(safe.contains(edge), "caret (\(x), \(y)) put the capsule at \(edge)")
            }
        }
        // A second display to the right keeps it on that display.
        let second = CGRect(x: 1440, y: 0, width: 2560, height: 1410)
        let onSecond = MemoryWhisperCaretGeometry.capsuleFrame(
            caretRect: CGRect(x: 1442, y: 700, width: 2, height: 20),
            capsuleSize: size,
            visibleFrame: second
        )
        XCTAssertGreaterThanOrEqual(onSecond.minX, second.minX + MemoryWhisperCaretGeometry.screenMargin)

        // The panel leaves room for the shadow and the drift on every side.
        let panel = MemoryWhisperCaretGeometry.panelFrame(forCapsule: frame)
        XCTAssertEqual(panel.midX, frame.midX, accuracy: 0.001)
        XCTAssertEqual(panel.midY, frame.midY, accuracy: 0.001)
        XCTAssertEqual(panel.width, frame.width + 2 * MemoryWhisperCaretGeometry.bleed, accuracy: 0.001)
        XCTAssertEqual(panel.height, frame.height + 2 * MemoryWhisperCaretGeometry.bleed, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(MemoryWhisperCaretGeometry.bleed, MemoryWhisperCaretGeometry.driftDistance)
    }

    func testCaretWhisperDriftsTenPointsTowardTheIndicator() {
        // The pill is straight below: AppKit y falls, so SwiftUI's offset goes down (+).
        let down = MemoryWhisperCaretGeometry.driftOffset(
            from: CGPoint(x: 600, y: 430),
            toward: CGPoint(x: 600, y: 30)
        )
        XCTAssertEqual(down.width, 0, accuracy: 0.001)
        XCTAssertEqual(down.height, 10, accuracy: 0.001)

        // A circle up and to the right: a 3-4-5 triangle, ten points long.
        let diagonal = MemoryWhisperCaretGeometry.driftOffset(
            from: CGPoint(x: 100, y: 100),
            toward: CGPoint(x: 400, y: 500)
        )
        XCTAssertEqual(diagonal.width, 6, accuracy: 0.001)
        XCTAssertEqual(diagonal.height, -8, accuracy: 0.001)
        XCTAssertEqual(hypot(diagonal.width, diagonal.height), 10, accuracy: 0.001)

        // However far the indicator is, the drift is the same ten points.
        let far = MemoryWhisperCaretGeometry.driftOffset(
            from: CGPoint(x: 0, y: 0),
            toward: CGPoint(x: -3000, y: 0)
        )
        XCTAssertEqual(far.width, -10, accuracy: 0.001)
        XCTAssertEqual(far.height, 0, accuracy: 0.001)

        // Nowhere to go: it fades where it is.
        XCTAssertEqual(MemoryWhisperCaretGeometry.driftOffset(from: CGPoint(x: 5, y: 5), toward: nil), .zero)
        XCTAssertEqual(
            MemoryWhisperCaretGeometry.driftOffset(from: CGPoint(x: 5, y: 5), toward: CGPoint(x: 5.2, y: 5.1)),
            .zero
        )
        let custom = MemoryWhisperCaretGeometry.driftOffset(
            from: .zero, toward: CGPoint(x: 0, y: 50), distance: 4
        )
        XCTAssertEqual(custom.height, -4, accuracy: 0.001)

        XCTAssertLessThan(MemoryWhisperCaretGeometry.exitDuration(reduceMotion: true), MemoryWhisperCaretGeometry.exitDuration(reduceMotion: false))
        // The indicator's pulse waits for the drift to arrive.
        XCTAssertGreaterThanOrEqual(
            MemoryWhisperTimeline.caretPulseDelay,
            MemoryWhisperCaretGeometry.exitDuration(reduceMotion: false)
        )
    }

    func testCaretWhisperPanelFollowsThePromptOnTheCaretSurface() async throws {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw XCTSkip("needs a display")
        }
        let notch = NotchCoordinator()
        notch.silenceCheckSleep = nil
        notch.learningWhisperAbsorbTail = 0.05
        let controller = CursorMemoryWhisperPresenter()
        defer { controller.unbind() }
        let caret = CGRect(x: screen.visibleFrame.midX, y: screen.visibleFrame.midY, width: 2, height: 18)
        controller.caretRect = caret
        controller.bind(to: notch)
        XCTAssertFalse(controller.isShowing)

        let prompt = WordLearningPrompt(
            kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")]),
            duration: WordLearningPrompt.passiveWhisperDuration
        )
        // On the indicator's own surface the caret stays quiet.
        notch.presentLearningPrompt(prompt, on: .bottomPill, countdown: WordLearningCountdown(duration: 2.8))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(controller.isShowing)
        notch.clearLearningPrompt()

        notch.presentLearningPrompt(prompt, on: .caret, countdown: WordLearningCountdown(duration: 2.8))
        let shown = Date().addingTimeInterval(3)
        while !controller.isShowing, Date() < shown {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(controller.isShowing)
        XCTAssertEqual(controller.row?.whisper.promptID, prompt.id)

        let widest = MemoryWhisperCaretGeometry.widestCapsuleSize(for: prompt.whisper)
        let expected = MemoryWhisperCaretGeometry.panelFrame(forCapsule: MemoryWhisperCaretGeometry.capsuleFrame(
            caretRect: caret,
            capsuleSize: widest,
            visibleFrame: screen.visibleFrame
        ))
        let panelFrame = try XCTUnwrap(controller.panelFrame)
        XCTAssertEqual(panelFrame.width, expected.width, accuracy: 1)
        XCTAssertEqual(panelFrame.height, expected.height, accuracy: 1)
        XCTAssertEqual(panelFrame.midX, expected.midX, accuracy: 1)
        XCTAssertEqual(panelFrame.midY, expected.midY, accuracy: 1)

        // Hover: Undo comes out inline.
        notch.setLearningPromptHovered(true)
        let hovered = Date().addingTimeInterval(3)
        while controller.row?.isHovered != true, Date() < hovered {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.row?.isHovered, true)

        // Absorbed: the capsule leaves, the indicator takes the pulse.
        notch.clearLearningPrompt(exit: .absorb)
        XCTAssertEqual(notch.learningWhisperAbsorption?.surface, .caret)
        let gone = Date().addingTimeInterval(3)
        while controller.isShowing, Date() < gone {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(controller.isShowing)
    }
}
