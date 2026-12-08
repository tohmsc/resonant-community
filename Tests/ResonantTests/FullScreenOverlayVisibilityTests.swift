import AppKit
import XCTest
@testable import Resonant

@MainActor
final class FullScreenOverlayVisibilityTests: XCTestCase {

    func testOverlayCollectionBehaviorsAllowJoiningAllSpacesAppsAndFullScreen() {
        let floating = IndicatorOverlayWindowSupport.floatingCollectionBehavior
        XCTAssertTrue(floating.contains(.canJoinAllSpaces))
        XCTAssertTrue(floating.contains(.stationary))
        XCTAssertTrue(floating.contains(.fullScreenAuxiliary))
        XCTAssertTrue(floating.contains(.ignoresCycle))
        XCTAssertTrue(floating.contains(.canJoinAllApplications))

        let transient = IndicatorOverlayWindowSupport.transientCollectionBehavior
        XCTAssertTrue(transient.contains(.canJoinAllSpaces))
        XCTAssertTrue(transient.contains(.transient))
        XCTAssertTrue(transient.contains(.fullScreenAuxiliary))
        XCTAssertTrue(transient.contains(.ignoresCycle))
        XCTAssertTrue(transient.contains(.canJoinAllApplications))
    }

    func testConfigureFloatingPanelSetsFloatingAndPreservesCustomLevelAfterFloatingFlag() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.close() }

        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = true
        panel.level = .normal

        IndicatorOverlayWindowSupport.configureFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.panelWindowLevel
        )

        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertEqual(panel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.floating.rawValue)
        XCTAssertEqual(panel.collectionBehavior, IndicatorOverlayWindowSupport.floatingCollectionBehavior)
    }

    func testPresentFloatingPanelInvokesPrePresentationHookAndConfiguresPanel() {
        let previousHook = IndicatorOverlayWindowSupport.beforeOverlayPresentation
        defer { IndicatorOverlayWindowSupport.beforeOverlayPresentation = previousHook }

        let panel = NSPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 80, height: 32),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer {
            panel.orderOut(nil)
            panel.close()
        }

        var hookCallCount = 0
        var levelAtHook = NSWindow.Level.normal
        IndicatorOverlayWindowSupport.beforeOverlayPresentation = {
            hookCallCount += 1
            levelAtHook = panel.level
        }

        IndicatorOverlayWindowSupport.presentFloatingPanel(
            panel,
            level: IndicatorOverlayWindowSupport.calloutWindowLevel,
            collectionBehavior: IndicatorOverlayWindowSupport.transientCollectionBehavior
        )

        XCTAssertEqual(hookCallCount, 1)
        XCTAssertEqual(levelAtHook, .normal)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertEqual(panel.level, IndicatorOverlayWindowSupport.calloutWindowLevel)
        XCTAssertEqual(panel.collectionBehavior, IndicatorOverlayWindowSupport.transientCollectionBehavior)

        IndicatorOverlayWindowSupport.withForcedSpaceReattach {
            IndicatorOverlayWindowSupport.presentFloatingPanel(
                panel,
                level: IndicatorOverlayWindowSupport.panelWindowLevel
            )
        }

        XCTAssertEqual(hookCallCount, 2)
        XCTAssertEqual(panel.level, IndicatorOverlayWindowSupport.panelWindowLevel)
        XCTAssertEqual(panel.collectionBehavior, IndicatorOverlayWindowSupport.floatingCollectionBehavior)
    }

    func testFullScreenActivationPolicyTruthTable() {
        for isParked in [false, true] {
            for isActive in [false, true] {
                for isFullScreen in [false, true] {
                    XCTAssertEqual(
                        FullScreenActivationPolicy.desiredPolicy(
                            showInDock: false,
                            isParkedInMenuBar: isParked,
                            isAppActive: isActive,
                            isFullScreenAppOnTop: isFullScreen
                        ),
                        .accessory
                    )
                }
            }
        }

        for isActive in [false, true] {
            for isFullScreen in [false, true] {
                XCTAssertEqual(
                    FullScreenActivationPolicy.desiredPolicy(
                        showInDock: true,
                        isParkedInMenuBar: true,
                        isAppActive: isActive,
                        isFullScreenAppOnTop: isFullScreen
                    ),
                    .accessory
                )
            }
        }

        XCTAssertEqual(
            FullScreenActivationPolicy.desiredPolicy(
                showInDock: true,
                isParkedInMenuBar: false,
                isAppActive: false,
                isFullScreenAppOnTop: true
            ),
            .accessory
        )
        XCTAssertEqual(
            FullScreenActivationPolicy.desiredPolicy(
                showInDock: true,
                isParkedInMenuBar: false,
                isAppActive: false,
                isFullScreenAppOnTop: false
            ),
            .regular
        )
        XCTAssertEqual(
            FullScreenActivationPolicy.desiredPolicy(
                showInDock: true,
                isParkedInMenuBar: false,
                isAppActive: true,
                isFullScreenAppOnTop: true
            ),
            .regular
        )
        XCTAssertEqual(
            FullScreenActivationPolicy.desiredPolicy(
                showInDock: true,
                isParkedInMenuBar: false,
                isAppActive: true,
                isFullScreenAppOnTop: false
            ),
            .regular
        )
    }

    func testBottomDictationPillSetupConfiguresFullScreenFloatingPanel() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FullScreenPillSetup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: ModelRegistry(
                adapters: [],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        appState.notchCoordinator.voiceOverAnnouncer = VoiceOverAnnouncer(isEnabled: { false })

        let pillController = BottomDictationPillController(
            coordinator: appState.notchCoordinator,
            appState: appState
        )
        pillController.setup()
        defer {
            pillController.teardown()
            appState.shutdown()
        }

        let panel = try XCTUnwrap(pillController.panelForTesting)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertEqual(panel.level, BottomDictationPillController.panelWindowLevel)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllApplications))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    func testWebMeetingCompanionPanelLevelAndCollectionBehavior() {
        XCTAssertEqual(
            WebMeetingCompanionController.panelWindowLevel,
            IndicatorOverlayWindowSupport.panelWindowLevel
        )
        let behavior = WebMeetingCompanionController.panelCollectionBehavior
        XCTAssertTrue(behavior.contains(.canJoinAllApplications))
        XCTAssertTrue(behavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(behavior.contains(.canJoinAllSpaces))
    }
}
