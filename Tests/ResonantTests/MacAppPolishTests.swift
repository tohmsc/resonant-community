import AppKit
import Defaults
import Foundation
import XCTest
@testable import Resonant

@MainActor
final class MacAppPolishTests: XCTestCase {

    // MARK: - Main Menu

    private final class DummyMenuTarget: NSObject {
        @objc func checkForUpdates() {}
        @objc func openSettings() {}
        @objc func openSupport() {}
        @objc func exportDiagnosticReport() {}
        @objc func closeToMenuBar(_ sender: Any?) {}
        @objc func togglePinCirclePosition() {}
        @objc func resetCirclePosition() {}
        @objc func resetPillPosition() {}
        @objc func togglePinIndicatorToThisScreen(_ sender: Any?) {}
        @objc func selectFollowActiveScreen() {}
        @objc func selectIndicatorDisplay(_ sender: Any?) {}
    }

    func testMainMenuBuilderCreatesStandardMacOSMenusAndShortcuts() {
        let target = DummyMenuTarget()
        let built = MainMenuBuilder.build(
            appName: "Resonant",
            actions: MainMenuBuilder.Actions(
                checkForUpdates: #selector(DummyMenuTarget.checkForUpdates),
                openSettings: #selector(DummyMenuTarget.openSettings),
                openSupport: #selector(DummyMenuTarget.openSupport),
                exportDiagnosticReport: #selector(DummyMenuTarget.exportDiagnosticReport),
                closeToMenuBar: #selector(DummyMenuTarget.closeToMenuBar(_:)),
                target: target,
                togglePinCirclePosition: #selector(DummyMenuTarget.togglePinCirclePosition),
                resetCirclePosition: #selector(DummyMenuTarget.resetCirclePosition),
                resetPillPosition: #selector(DummyMenuTarget.resetPillPosition),
                togglePinIndicatorToThisScreen: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )

        let submenuTitles = built.mainMenu.items.compactMap { $0.submenu?.title }
        XCTAssertEqual(submenuTitles, ["Resonant", "File", "Edit", "Window", "Help"])

        let appMenu = try! XCTUnwrap(built.mainMenu.items[0].submenu)
        XCTAssertTrue(appMenu.items.contains {
            $0.title == "About Resonant" && $0.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:))
        })
        XCTAssertTrue(appMenu.items.contains {
            $0.title == "Check for Updates…" && $0.action == #selector(DummyMenuTarget.checkForUpdates)
        })
        XCTAssertTrue(appMenu.items.contains {
            $0.title == "Settings…" && $0.keyEquivalent == "," && $0.action == #selector(DummyMenuTarget.openSettings)
        })
        XCTAssertTrue(appMenu.items.contains {
            $0.title == "Hide Resonant" && $0.keyEquivalent == "h" && $0.action == #selector(NSApplication.hide(_:))
        })
        XCTAssertTrue(appMenu.items.contains {
            $0.title == "Hide Others"
                && $0.keyEquivalent == "h"
                && $0.keyEquivalentModifierMask == [.command, .option]
                && $0.action == #selector(NSApplication.hideOtherApplications(_:))
        })
        // ⌘Q closes to the menu bar (Granola-style); ⌥⌘Q, its Option
        // alternate, really quits.
        let closeItem = try! XCTUnwrap(appMenu.items.first { $0.keyEquivalent == "q" && $0.keyEquivalentModifierMask == [.command] })
        XCTAssertEqual(closeItem.title, "Close Resonant")
        XCTAssertEqual(closeItem.action, #selector(DummyMenuTarget.closeToMenuBar(_:)))
        XCTAssertTrue(closeItem.target === target)
        let quitItem = try! XCTUnwrap(appMenu.items.first { $0.action == #selector(NSApplication.terminate(_:)) })
        XCTAssertEqual(quitItem.title, "Quit Resonant Completely")
        XCTAssertEqual(quitItem.keyEquivalent, "q")
        XCTAssertEqual(quitItem.keyEquivalentModifierMask, [.command, .option])
        XCTAssertTrue(quitItem.isAlternate)
        XCTAssertEqual(appMenu.index(of: quitItem), appMenu.index(of: closeItem) + 1)

        let fileMenu = try! XCTUnwrap(built.mainMenu.items[1].submenu)
        XCTAssertTrue(fileMenu.items.contains {
            $0.title == "Close Window" && $0.keyEquivalent == "w" && $0.action == #selector(NSWindow.performClose(_:))
        })

        let editMenu = try! XCTUnwrap(built.mainMenu.items[2].submenu)
        XCTAssertTrue(editMenu.items.contains { $0.title == "Undo" && $0.keyEquivalent == "z" })
        XCTAssertTrue(editMenu.items.contains {
            $0.title == "Redo" && $0.keyEquivalent == "z" && $0.keyEquivalentModifierMask == [.command, .shift]
        })
        XCTAssertTrue(editMenu.items.contains { $0.title == "Copy" && $0.keyEquivalent == "c" })
        XCTAssertTrue(editMenu.items.contains { $0.title == "Paste" && $0.keyEquivalent == "v" })
        XCTAssertTrue(editMenu.items.contains { $0.title == "Select All" && $0.keyEquivalent == "a" })

        XCTAssertIdentical(built.windowsMenu, built.mainMenu.items[3].submenu)
        XCTAssertTrue(built.windowsMenu.items.contains {
            $0.title == "Minimize" && $0.keyEquivalent == "m" && $0.action == #selector(NSWindow.performMiniaturize(_:))
        })
        XCTAssertTrue(built.windowsMenu.items.contains {
            $0.title == "Zoom" && $0.action == #selector(NSWindow.performZoom(_:))
        })
        XCTAssertTrue(built.windowsMenu.items.contains {
            $0.title == "Pin Circle Position"
                && $0.action == #selector(DummyMenuTarget.togglePinCirclePosition)
                && $0.target === target
        })
        XCTAssertTrue(built.windowsMenu.items.contains {
            $0.title == "Reset Circle Position"
                && $0.action == #selector(DummyMenuTarget.resetCirclePosition)
                && $0.target === target
        })
        XCTAssertTrue(built.windowsMenu.items.contains {
            $0.title == "Bring All to Front" && $0.action == #selector(NSApplication.arrangeInFront(_:))
        })
        let resetWindowItem = try! XCTUnwrap(built.windowsMenu.items.first { $0.title == "Reset Pill Position" })
        XCTAssertEqual(resetWindowItem.action, #selector(DummyMenuTarget.resetPillPosition))
        XCTAssertTrue(resetWindowItem.target === target)
        let pinScreenWindowItem = try! XCTUnwrap(built.windowsMenu.items.first { $0.title == "Pin Indicator to This Screen" })
        XCTAssertEqual(pinScreenWindowItem.action, #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:)))
        XCTAssertTrue(pinScreenWindowItem.target === target)
        let displayWindowItem = try! XCTUnwrap(built.windowsMenu.items.first {
            $0.identifier == MainMenuBuilder.indicatorDisplayMenuItemIdentifier
        })
        XCTAssertEqual(displayWindowItem.title, "Indicator Display")
        XCTAssertNotNil(displayWindowItem.submenu)

        XCTAssertIdentical(built.helpMenu, built.mainMenu.items[4].submenu)
        XCTAssertTrue(built.helpMenu.items.contains {
            $0.title == "Resonant Help & Support" && $0.action == #selector(DummyMenuTarget.openSupport)
        })
        XCTAssertTrue(built.helpMenu.items.contains {
            $0.title == "Export Diagnostic Report…" && $0.action == #selector(DummyMenuTarget.exportDiagnosticReport)
        })
    }

    // MARK: - Settings & Help commands

    private func makeAppState() -> AppState {
        AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
    }

    func testSettingsCommandFromHomeOpensPreferredSidebarTab() {
        let state = makeAppState()
        state.selectedSettingsTab = .appearance
        state.selectedSettingsTab = .home
        state.isShowingSettings = false

        let tab = state.resolveSettingsCommandTab()

        XCTAssertEqual(tab, .appearance)
        XCTAssertEqual(state.selectedSettingsTab, .appearance)
        XCTAssertTrue(state.isShowingSettings)
    }

    func testSettingsCommandKeepsOpenNestedSettingsPageAndBackTarget() {
        let state = makeAppState()
        state.selectedSettingsTab = .meetingSettings
        state.pendingSettingsBackTarget = .meetingSettings
        state.selectedSettingsTab = .meetingAdvanced
        state.isShowingSettings = true
        XCTAssertEqual(state.settingsBackTarget, .meetingSettings)

        let tab = state.resolveSettingsCommandTab()

        XCTAssertEqual(tab, .meetingAdvanced)
        XCTAssertEqual(state.selectedSettingsTab, .meetingAdvanced)
        XCTAssertEqual(state.settingsBackTarget, .meetingSettings)
        XCTAssertTrue(state.isShowingSettings)
    }

    func testHelpCommandFallsBackToSupportContactUntilOnboardingCompletes() {
        XCTAssertEqual(
            AppRuntimeSupportActions.helpDestination(onboardingCompleted: false),
            .external(URL(string: "mailto:team@onresonant.com")!)
        )
        XCTAssertEqual(
            AppRuntimeSupportActions.helpDestination(onboardingCompleted: true),
            .supportTab
        )
    }

    func testSettingsWindowAutosaveNameIsStable() {
        XCTAssertEqual(WebMainWindowController.windowFrameAutosaveName, "ResonantWebMainWindow")
    }

    func testStatusItemAutosaveNameIsStable() {
        XCTAssertEqual(AppDelegate.statusItemAutosaveName, "ResonantStatusItem")
    }

    // MARK: - Sparkle Beta Channel Policy

    func testUpdateChannelPolicyMatchesBetaOptIn() {
        XCTAssertEqual(UpdateChannelPolicy.allowedChannels(betaTesterEnabled: false), [])
        XCTAssertEqual(UpdateChannelPolicy.allowedChannels(betaTesterEnabled: true), ["beta"])
    }

    func testBetaTestersNeverSilentlyStageUpdates() {
        // Sparkle cannot cancel an install staged for quit, so a beta tester
        // who opts out must not have one waiting.
        XCTAssertFalse(UpdateChannelPolicy.automaticallyDownloadsUpdates(
            betaTesterEnabled: true, allowsAutomaticUpdates: true
        ))
        XCTAssertFalse(UpdateChannelPolicy.automaticallyDownloadsUpdates(
            betaTesterEnabled: true, allowsAutomaticUpdates: false
        ))
    }

    func testStableInstallsKeepSilentUpdateDownloadsWhenSparkleAllowsThem() {
        XCTAssertTrue(UpdateChannelPolicy.automaticallyDownloadsUpdates(
            betaTesterEnabled: false, allowsAutomaticUpdates: true
        ))
        XCTAssertFalse(UpdateChannelPolicy.automaticallyDownloadsUpdates(
            betaTesterEnabled: false, allowsAutomaticUpdates: false
        ))
    }

    // MARK: - Install Location (~/Applications support)

    func testInstallLocationAcceptsSystemAndUserApplicationsDirectories() {
        let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let userApps = URL(fileURLWithPath: "/Users/example/Applications", isDirectory: true)

        let systemBundle = systemApps.appendingPathComponent("Resonant.app", isDirectory: true)
        let userBundle = userApps.appendingPathComponent("Resonant.app", isDirectory: true)
        let siblingPrefixBundle = URL(fileURLWithPath: "/Applications2/Resonant.app", isDirectory: true)
        let downloadsBundle = URL(fileURLWithPath: "/Users/example/Downloads/Resonant.app", isDirectory: true)
        let translocatedBundle = URL(
            fileURLWithPath: "/private/var/folders/xx/AppTranslocation/1234/d/Resonant.app",
            isDirectory: true
        )

        XCTAssertNil(AppRuntime.installLocationIssue(
            for: systemBundle,
            bundleIdentifier: "com.resonance.resonant",
            hasValidMainBundle: true,
            isReadOnlyVolume: false,
            volumeName: nil,
            systemApplicationsURL: systemApps,
            userApplicationsURL: userApps
        ))

        XCTAssertNil(AppRuntime.installLocationIssue(
            for: userBundle,
            bundleIdentifier: "com.resonance.resonant",
            hasValidMainBundle: true,
            isReadOnlyVolume: false,
            volumeName: nil,
            systemApplicationsURL: systemApps,
            userApplicationsURL: userApps
        ))

        if case .outsideApplications = AppRuntime.installLocationIssue(
            for: siblingPrefixBundle,
            bundleIdentifier: "com.resonance.resonant",
            hasValidMainBundle: true,
            isReadOnlyVolume: false,
            volumeName: nil,
            systemApplicationsURL: systemApps,
            userApplicationsURL: userApps
        ) {
            // Expected
        } else {
            XCTFail("Expected /Applications2/Resonant.app to be rejected as outsideApplications")
        }

        if case .outsideApplications = AppRuntime.installLocationIssue(
            for: downloadsBundle,
            bundleIdentifier: "com.resonance.resonant",
            hasValidMainBundle: true,
            isReadOnlyVolume: false,
            volumeName: nil,
            systemApplicationsURL: systemApps,
            userApplicationsURL: userApps
        ) {
            // Expected
        } else {
            XCTFail("Expected Downloads bundle to be rejected as outsideApplications")
        }

        if case .appTranslocation = AppRuntime.installLocationIssue(
            for: translocatedBundle,
            bundleIdentifier: "com.resonance.resonant",
            hasValidMainBundle: true,
            isReadOnlyVolume: false,
            volumeName: nil,
            systemApplicationsURL: systemApps,
            userApplicationsURL: userApps
        ) {
            // Expected
        } else {
            XCTFail("Expected translocated bundle to return .appTranslocation")
        }
    }

    func testPreferredInstallApplicationsDirectoryFallsBackToUserApplicationsWhenSystemNotWritable() {
        let systemApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let userApps = URL(fileURLWithPath: "/Users/example/Applications", isDirectory: true)

        XCTAssertEqual(
            AppRuntime.preferredInstallApplicationsDirectory(
                systemApplicationsURL: systemApps,
                userApplicationsURL: userApps,
                isWritable: { _ in true }
            ),
            systemApps
        )

        XCTAssertEqual(
            AppRuntime.preferredInstallApplicationsDirectory(
                systemApplicationsURL: systemApps,
                userApplicationsURL: userApps,
                isWritable: { _ in false }
            ),
            userApps
        )
    }

    // MARK: - Model Cache Backup Exclusion

    func testModelCacheBackupExclusionSetsResourceValueAndRespectsPresenceCheck() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-backup-exclusion-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let missingDir = tempRoot.appendingPathComponent("MissingModels", isDirectory: true)
        XCTAssertFalse(ModelCacheBackupExclusion.excludeIfPresent(missingDir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingDir.path))

        let modelsDir = tempRoot.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        XCTAssertTrue(ModelCacheBackupExclusion.excludeDirectory(modelsDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelsDir.path))

        let values = try modelsDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testFirstSpeakerModelDownloadExcludesMissingSharedCache() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-speaker-exclusion-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let preparers: [(name: String, prepare: (URL) -> URL)] = [
            ("room", { MeetingSpeakerDiarizer.prepareModelsDirectoryForDownload($0) }),
            ("call", { MeetingNemotronDiarizer.prepareModelsDirectoryForDownload($0) }),
        ]
        for (name, prepare) in preparers {
            let cache = tempRoot.appendingPathComponent("\(name)/FluidAudio/Models", isDirectory: true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))

            let prepared = prepare(cache)

            XCTAssertEqual(prepared, cache)
            let values = try cache.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, name)
        }
    }

    // MARK: - Diagnostic Report Export

    func testDiagnosticReportFormattingSanitizationAndFilePermissions() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_764_144_000) // 2025-11-26T08:00:00Z
        XCTAssertEqual(
            SupportDiagnostics.defaultExportFilename(at: fixedDate),
            "Resonant-Diagnostics-20251126-080000.txt"
        )

        let sanitized = SupportDiagnostics.sanitizeLogMessage("transcript: my secret medical note")
        XCTAssertTrue(sanitized.contains("[Redacted]"))
        XCTAssertFalse(sanitized.contains("secret medical note"))

        let sanitizedMeetingURL = SupportDiagnostics.sanitizeLogMessage(
            "detectMeeting=browser_tab url=https://us02web.zoom.us/j/987654321?pwd=topsecretpasscode#join"
        )
        XCTAssertTrue(sanitizedMeetingURL.contains("https://us02web.zoom.us/[Redacted]"))
        XCTAssertFalse(sanitizedMeetingURL.contains("987654321"))
        XCTAssertFalse(sanitizedMeetingURL.contains("topsecretpasscode"))

        let sanitizedCredentialsURL = SupportDiagnostics.sanitizeLogMessage(
            "opened https://alice:secret@meet.google.com/abc-defg-hij"
        )
        XCTAssertTrue(sanitizedCredentialsURL.contains("https://meet.google.com/[Redacted]"))
        XCTAssertFalse(sanitizedCredentialsURL.contains("alice"))
        XCTAssertFalse(sanitizedCredentialsURL.contains("secret"))
        XCTAssertFalse(sanitizedCredentialsURL.contains("abc-defg-hij"))

        let report = SupportDiagnostics.DiagnosticReport(
            generatedAt: fixedDate,
            summary: "App: 0.1.105 (1)",
            entries: [
                SupportDiagnostics.LogEntry(
                    timestamp: fixedDate,
                    category: "AudioRecorder",
                    level: "ERROR",
                    message: "Input device disconnected"
                ),
            ],
            logCollectionError: nil,
            windowMinutes: 30,
            redactedForHIPAA: false
        )
        let formatted = report.formattedText()
        XCTAssertTrue(formatted.contains("Resonant Diagnostic Report"))
        XCTAssertTrue(formatted.contains("App: 0.1.105 (1)"))
        XCTAssertTrue(formatted.contains("[ERROR] [AudioRecorder] Input device disconnected"))

        let hipaaReport = SupportDiagnostics.DiagnosticReport(
            generatedAt: fixedDate,
            summary: "App: 0.1.105 (1)",
            entries: [],
            logCollectionError: nil,
            windowMinutes: 30,
            redactedForHIPAA: true
        )
        XCTAssertTrue(hipaaReport.formattedText().contains("HIPAA mode is enabled"))

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-diag-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        try SupportDiagnostics.writeReport(report, to: tempFile)
        let savedText = try String(contentsOf: tempFile, encoding: .utf8)
        XCTAssertEqual(savedText, formatted)

        let attributes = try FileManager.default.attributesOfItem(atPath: tempFile.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions, 0o600)
    }

    func testDiagnosticExportRedactsSpokenCommands() {
        let sanitized = SupportDiagnostics.sanitizeLogMessage("Processing command: open my bank statement")
        XCTAssertEqual(sanitized, "Processing command: [Redacted]")

        for label in ["Spoken command", "utterance", "Dictation", "query"] {
            let message = SupportDiagnostics.sanitizeLogMessage("\(label): call mom at five")
            XCTAssertFalse(message.contains("call mom"), label)
            XCTAssertTrue(message.contains("[Redacted]"), label)
        }

        // Route ids and counters are not spoken content and stay readable.
        XCTAssertEqual(
            SupportDiagnostics.sanitizeLogMessage("Processing command with local route: open_app"),
            "Processing command with local route: open_app"
        )
        XCTAssertEqual(
            SupportDiagnostics.sanitizeLogMessage("Processing command with cloud fallback chars=24"),
            "Processing command with cloud fallback chars=24"
        )
    }

    func testDiagnosticExportRedactsMicrophoneAndAudioDeviceNames() {
        let route = SupportDiagnostics.sanitizeLogMessage(
            "Meeting microphone route active name=Jane Doe’s AirPods Pro system_default=false"
        )
        XCTAssertEqual(route, "Meeting microphone route active name=[Redacted] system_default=false")

        let selection = SupportDiagnostics.sanitizeLogMessage(
            "Mic input device selection using AVCaptureSession route=selected input name=Jane's MacBook Pro Microphone"
        )
        XCTAssertFalse(selection.contains("Jane"))
        XCTAssertFalse(selection.contains("MacBook"))
        XCTAssertTrue(selection.contains("route=selected input name=[Redacted]"))

        let clock = SupportDiagnostics.sanitizeLogMessage(
            "System audio capture started (format: 48000.0Hz, 2ch, scope: device, clock: Jane's AirPods Max)"
        )
        XCTAssertFalse(clock.contains("Jane"))
        XCTAssertTrue(clock.contains("scope: device, clock: [Redacted])"))
    }

    func testDiagnosticExportRedactsAccountNameInPaths() {
        let sanitized = SupportDiagnostics.sanitizeLogMessage(
            "Install into /Users/example/Applications failed: permission denied"
        )
        XCTAssertFalse(sanitized.contains("example"))
        XCTAssertTrue(sanitized.contains("/Users/[Redacted]/Applications"))
    }

    func testDiagnosticExportStillRedactsLongFreeTextThatContainsAURL() {
        let words = Array(repeating: "word", count: 24).joined(separator: " ")
        let sanitized = SupportDiagnostics.sanitizeLogMessage("\(words) https://example.com/private/path")
        XCTAssertEqual(sanitized, "[Redacted]")
    }

    func testSpokenCommandsAndDeviceNamesAreNotLoggedPublicly() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = [
            "Sources/Resonant/Features/Meetings/MeetingRecorderManager.swift",
            "Sources/Resonant/Features/Meetings/Audio/MeetingMicrophoneCaptureSource.swift",
            "Sources/Resonant/Features/Meetings/Audio/SystemAudioCapture.swift",
        ]
        let publicContent = try NSRegularExpression(
            pattern: #"\\\((trimmed|command|name|clockName|[A-Za-z.]*localizedName), privacy: \.public\)"#
        )
        for relativePath in sources {
            let text = try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            XCTAssertEqual(
                publicContent.numberOfMatches(in: text, range: range), 0,
                "\(relativePath) logs a spoken command or device name at .public privacy"
            )
        }
    }

    func testDiagnosticReportKeepsOnlyEntriesInsideTheLogWindow() {
        let now = Date(timeIntervalSince1970: 1_764_144_000)
        let since = now.addingTimeInterval(-30 * 60)
        func entry(_ offset: TimeInterval, _ message: String) -> SupportDiagnostics.LogEntry {
            SupportDiagnostics.LogEntry(
                timestamp: now.addingTimeInterval(offset), category: "Test", level: "INFO", message: message
            )
        }
        // The store can ignore its start position and return older entries.
        let source = [
            entry(-60 * 60, "an hour old"),
            entry(-30 * 60 - 1, "just before the window"),
            entry(-30 * 60, "window start"),
            entry(-60, "inside"),
            entry(0, "window end"),
            entry(1, "after now"),
        ]
        var built: [String] = []

        let collected = SupportDiagnostics.collectEntriesInWindow(
            from: source,
            since: since,
            now: now,
            maxEntries: 10,
            date: { $0.timestamp },
            makeEntry: { built.append($0.message); return $0 }
        )

        XCTAssertEqual(collected.map(\.message), ["window start", "inside", "window end"])
        // Entries outside the window are skipped before they are read.
        XCTAssertEqual(built, ["window start", "inside", "window end"])

        XCTAssertTrue(SupportDiagnostics.isWithinReportWindow(since, since: since, now: now))
        XCTAssertTrue(SupportDiagnostics.isWithinReportWindow(now, since: since, now: now))
        XCTAssertFalse(SupportDiagnostics.isWithinReportWindow(since.addingTimeInterval(-1), since: since, now: now))
        XCTAssertFalse(SupportDiagnostics.isWithinReportWindow(now.addingTimeInterval(1), since: since, now: now))
    }

    func testDiagnosticReportKeepsNewestEntriesWhenTheWindowOverflows() {
        let now = Date(timeIntervalSince1970: 1_764_144_000)
        let since = now.addingTimeInterval(-30 * 60)
        let source = (0..<5).map { index in
            SupportDiagnostics.LogEntry(
                timestamp: since.addingTimeInterval(TimeInterval(index)),
                category: "Test", level: "INFO", message: "entry \(index)"
            )
        } + [
            SupportDiagnostics.LogEntry(
                timestamp: now.addingTimeInterval(5), category: "Test", level: "INFO", message: "after now"
            ),
        ]

        let collected = SupportDiagnostics.collectEntriesInWindow(
            from: source, since: since, now: now, maxEntries: 3,
            date: { $0.timestamp }, makeEntry: { $0 }
        )

        XCTAssertEqual(collected.map(\.message), ["entry 2", "entry 3", "entry 4"])
    }

    // MARK: - Settings & Web Routes

    func testShowInDockAndDiagnosticExportAreSearchableAndManaged() {
        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("showInDock"))
        XCTAssertTrue(AppDefaults.managedKeys.contains("showInDock"))

        XCTAssertEqual(SettingsTab.account.webRoute, WebNavigationRoute(screen: "settings", section: "backup"))
        XCTAssertEqual(SettingsTab.support.webRoute, WebNavigationRoute(screen: "settings", section: "backup"))
        XCTAssertEqual(SettingsTab.appearance.webRoute, WebNavigationRoute(screen: "settings", section: "general"))
    }

    func testResetPillPositionMenuItemAndAppStateReset() {
        let target = DummyMenuTarget()
        XCTAssertNil(
            AppDelegate.makeResetPillPositionMenuItem(
                style: .notch,
                position: CGPoint(x: 0.2, y: 0.8),
                target: target,
                action: #selector(DummyMenuTarget.resetPillPosition)
            )
        )
        XCTAssertNil(
            AppDelegate.makeResetPillPositionMenuItem(
                style: .glassOrb,
                position: CGPoint(x: 0.2, y: 0.8),
                target: target,
                action: #selector(DummyMenuTarget.resetPillPosition)
            )
        )
        XCTAssertNil(
            AppDelegate.makeResetPillPositionMenuItem(
                style: .bottomPill,
                glassPillForm: .circle,
                position: CGPoint(x: 0.2, y: 0.8),
                target: target,
                action: #selector(DummyMenuTarget.resetPillPosition)
            )
        )

        let atDefault = AppDelegate.makeResetPillPositionMenuItem(
            style: .bottomPill,
            position: BottomPillGeometry.defaultPosition,
            target: target,
            action: #selector(DummyMenuTarget.resetPillPosition)
        )
        XCTAssertEqual(atDefault?.title, "Reset Pill Position")
        XCTAssertEqual(atDefault?.isEnabled, false)

        let moved = AppDelegate.makeResetPillPositionMenuItem(
            style: .bottomPill,
            position: CGPoint(x: 0.2, y: 0.8),
            target: target,
            action: #selector(DummyMenuTarget.resetPillPosition)
        )
        XCTAssertEqual(moved?.title, "Reset Pill Position")
        XCTAssertEqual(moved?.isEnabled, true)

        let settings = SettingsManager.shared
        let savedPosition = settings.bottomPillPosition
        defer { settings.bottomPillPosition = savedPosition }

        let state = makeAppState()
        settings.bottomPillPosition = CGPoint(x: 0.15, y: 0.9)
        state.resetBottomPillPosition()
        XCTAssertEqual(settings.bottomPillPosition, BottomPillGeometry.defaultPosition)
    }

    func testPinIndicatorToThisScreenMenuItemAndDisplaySubmenu() throws {
        let target = DummyMenuTarget()
        let mainDisplay = AppDelegate.DisplayMenuEntry(id: 101, name: "Built-in Retina Display", isPrimary: true)
        let externalDisplay = AppDelegate.DisplayMenuEntry(id: 202, name: "Studio Display", isPrimary: false)

        let allDisplays = [mainDisplay, externalDisplay]

        // Nil display or single unpinned display yields nil pin item.
        XCTAssertNil(
            AppDelegate.makePinIndicatorToThisScreenMenuItem(
                currentDisplay: nil,
                displays: allDisplays,
                pinnedDisplayId: nil,
                target: target,
                action: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )
        XCTAssertNil(
            AppDelegate.makePinIndicatorToThisScreenMenuItem(
                currentDisplay: mainDisplay,
                displays: [mainDisplay],
                pinnedDisplayId: nil,
                target: target,
                action: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )

        // Single pinned display still exposes the item so the user can unpin.
        let singlePinnedItem = try XCTUnwrap(
            AppDelegate.makePinIndicatorToThisScreenMenuItem(
                currentDisplay: mainDisplay,
                displays: [mainDisplay],
                pinnedDisplayId: 101,
                target: target,
                action: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )
        XCTAssertEqual(singlePinnedItem.state, .on)

        // Unpinned on current display -> unchecked, badge names the current screen.
        let unpinnedItem = try XCTUnwrap(
            AppDelegate.makePinIndicatorToThisScreenMenuItem(
                currentDisplay: externalDisplay,
                displays: allDisplays,
                pinnedDisplayId: nil,
                target: target,
                action: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )
        XCTAssertEqual(unpinnedItem.title, "Pin Indicator to This Screen")
        XCTAssertEqual(unpinnedItem.state, .off)
        XCTAssertEqual(unpinnedItem.representedObject as? Int, 202)
        XCTAssertEqual(unpinnedItem.badge?.stringValue, "Studio Display")

        // Pinned to current display -> checked.
        let pinnedHereItem = try XCTUnwrap(
            AppDelegate.makePinIndicatorToThisScreenMenuItem(
                currentDisplay: externalDisplay,
                displays: allDisplays,
                pinnedDisplayId: 202,
                target: target,
                action: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )
        XCTAssertEqual(pinnedHereItem.state, .on)

        // Pinned to another display -> unchecked for this display.
        let pinnedElsewhereItem = try XCTUnwrap(
            AppDelegate.makePinIndicatorToThisScreenMenuItem(
                currentDisplay: mainDisplay,
                displays: allDisplays,
                pinnedDisplayId: 202,
                target: target,
                action: #selector(DummyMenuTarget.togglePinIndicatorToThisScreen(_:))
            )
        )
        XCTAssertEqual(pinnedElsewhereItem.state, .off)

        // Display selector submenu: hidden when single display & unpinned.
        XCTAssertNil(
            AppDelegate.makeIndicatorDisplayMenuItem(
                displays: [mainDisplay],
                currentDisplayID: 101,
                pinnedDisplayId: nil,
                target: target,
                followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
                selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
            )
        )

        // Pinned to the current display omits duplicate badge (row above already badges it),
        // while keeping "(This Screen)" and checkmark in the submenu.
        let pinnedCurrentDisplayItem = try XCTUnwrap(
            AppDelegate.makeIndicatorDisplayMenuItem(
                displays: allDisplays,
                currentDisplayID: 202,
                pinnedDisplayId: 202,
                target: target,
                followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
                selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
            )
        )
        XCTAssertEqual(pinnedCurrentDisplayItem.title, "Indicator Display")
        XCTAssertNil(pinnedCurrentDisplayItem.badge)
        let sub = try XCTUnwrap(pinnedCurrentDisplayItem.submenu)
        XCTAssertEqual(sub.items.first?.title, "Follow Active Screen")
        XCTAssertEqual(sub.items.first?.state, .off)
        XCTAssertTrue(sub.items.contains { $0.title == "Built-in Retina Display" && $0.state == .off })
        XCTAssertTrue(sub.items.contains {
            $0.title == "Studio Display (This Screen)" && $0.state == .on && ($0.representedObject as? Int) == 202
        })

        // Pinned to a different display keeps the pinned screen badge on Indicator Display.
        let pinnedElsewhereDisplayItem = try XCTUnwrap(
            AppDelegate.makeIndicatorDisplayMenuItem(
                displays: allDisplays,
                currentDisplayID: 101,
                pinnedDisplayId: 202,
                target: target,
                followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
                selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
            )
        )
        XCTAssertEqual(pinnedElsewhereDisplayItem.badge?.stringValue, "Studio Display")

        // Identical monitor names are disambiguated using isPrimary.
        let duplicateA = AppDelegate.DisplayMenuEntry(id: 301, name: "Studio Display", isPrimary: true)
        let duplicateB = AppDelegate.DisplayMenuEntry(id: 302, name: "Studio Display", isPrimary: false)
        let duplicateMenu = try XCTUnwrap(
            AppDelegate.makeIndicatorDisplayMenuItem(
                displays: [duplicateA, duplicateB],
                currentDisplayID: 301,
                pinnedDisplayId: 302,
                target: target,
                followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
                selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
            )
        )
        XCTAssertEqual(duplicateMenu.badge?.stringValue, "Studio Display (2)")
        let duplicateSub = try XCTUnwrap(duplicateMenu.submenu)
        XCTAssertTrue(duplicateSub.items.contains { $0.title == "Studio Display (Primary) (This Screen)" })
        XCTAssertTrue(duplicateSub.items.contains { $0.title == "Studio Display (2)" && $0.state == .on })

        // Disconnected pinned display stays visible even on single display so user can unpin.
        let disconnectedItem = try XCTUnwrap(
            AppDelegate.makeIndicatorDisplayMenuItem(
                displays: [mainDisplay],
                currentDisplayID: 101,
                pinnedDisplayId: 999,
                target: target,
                followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
                selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
            )
        )
        XCTAssertEqual(disconnectedItem.badge?.stringValue, "Disconnected")
        XCTAssertTrue(disconnectedItem.submenu?.items.contains {
            $0.title == "Disconnected Display" && !$0.isEnabled && $0.state == .on
        } == true)

        // Window menu Indicator Display helper hides on single unpinned display and updates on multi-display.
        let windowDisplayItem = NSMenuItem(title: "Indicator Display", action: nil, keyEquivalent: "")
        AppDelegate.updateIndicatorDisplayMenuItem(
            windowDisplayItem,
            displays: [mainDisplay],
            currentDisplayID: 101,
            pinnedDisplayId: nil,
            target: target,
            followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
            selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
        )
        XCTAssertTrue(windowDisplayItem.isHidden)
        AppDelegate.updateIndicatorDisplayMenuItem(
            windowDisplayItem,
            displays: allDisplays,
            currentDisplayID: 101,
            pinnedDisplayId: 202,
            target: target,
            followAction: #selector(DummyMenuTarget.selectFollowActiveScreen),
            selectDisplayAction: #selector(DummyMenuTarget.selectIndicatorDisplay(_:))
        )
        XCTAssertFalse(windowDisplayItem.isHidden)
        XCTAssertEqual(windowDisplayItem.badge?.stringValue, "Studio Display")

        // Choosing Follow Active Screen clears stale glassCircleDisplayID while keeping normalized position.
        let settings = SettingsManager.shared
        let savedPinned = settings.pinnedDisplayId
        let savedCircleDisplay = settings.glassCircleDisplayID
        let savedCirclePos = settings.glassCirclePosition
        defer {
            settings.pinnedDisplayId = savedPinned
            settings.glassCircleDisplayID = savedCircleDisplay
            settings.glassCirclePosition = savedCirclePos
        }
        settings.pinnedDisplayId = 202
        settings.glassCircleDisplayID = 202
        settings.glassCirclePosition = CGPoint(x: 0.8, y: 0.2)
        WebUIBridge.applyIndicatorCustomizationPatch(["pinnedDisplayId": NSNull()], to: settings)
        XCTAssertNil(settings.pinnedDisplayId)
        XCTAssertNil(settings.glassCircleDisplayID)
        XCTAssertEqual(settings.glassCirclePosition, CGPoint(x: 0.8, y: 0.2))
    }
}
