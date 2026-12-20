import AppKit
import ApplicationServices
import AVFoundation
import Darwin
import LaunchAtLogin
import KeyboardShortcuts
import Observation
import os
import Sparkle
import UserNotifications

/// Resolves which optional Sparkle update channels this install opts into.
enum UpdateChannelPolicy {
    static let betaChannel = "beta"

    static func allowedChannels(betaTesterEnabled: Bool) -> Set<String> {
        betaTesterEnabled ? [betaChannel] : []
    }

    /// Whether Sparkle may download updates in the background and stage them
    /// to install on quit.
    ///
    /// Off for beta testers: Sparkle cannot cancel an update once it is staged
    /// for install-on-quit, so a silently staged beta would still install
    /// after the user leaves the beta program. Beta testers get the standard
    /// update prompt instead and install only when they choose to. Stable
    /// installs keep silent downloads.
    static func automaticallyDownloadsUpdates(
        betaTesterEnabled: Bool,
        allowsAutomaticUpdates: Bool
    ) -> Bool {
        allowsAutomaticUpdates && !betaTesterEnabled
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {

    private static let log = Logger.resonant("AppDelegate")
    static let statusItemAutosaveName: NSStatusItem.AutosaveName = "ResonantStatusItem"

    struct DisplayMenuEntry: Equatable, Sendable {
        let id: Int
        let name: String
        let isPrimary: Bool
    }

    let appState = AppState()
    private let devHarnessSupervisor = DevHarnessSupervisor()
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var isStatusMenuOpen = false
    private var menuBarScreenDisplayID: Int?
    private var updaterController: SPUStandardUpdaterController?
    private var availableUpdateTitle: String?
    private var pendingAutomaticUpdateInstall: (() -> Void)?
    private var didStartUpdater = false
    private var didPresentInstallLocationAlert = false
    private var isDeferringTermination = false
    private let fullScreenPolicySpaceObserver = IndicatorSpaceTransitionObserver()
    private lazy var fullScreenPolicyController = FullScreenActivationPolicyController(
        showInDock: { [weak self] in self?.appState.settingsManager.showInDock ?? false },
        isParkedInMenuBar: { [weak self] in self?.isParkedInMenuBar ?? false },
        isAppActive: { NSApp.isActive },
        currentPolicy: { NSApp.activationPolicy() },
        applyPolicy: { [weak self] policy, preserve in self?.applyActivationPolicy(policy, preserveKeyWindow: preserve) ?? false },
        repositionIndicators: { [weak self] in IndicatorOverlayWindowSupport.withForcedSpaceReattach { self?.appState.repositionAllIndicatorsForDisplayChange() } }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        syncActivationPolicyForFullScreen(repositionIfChanged: false, preserveKeyWindow: false)
        NSWindow.allowsAutomaticWindowTabbing = false
        // Cap all AX calls at 150ms process-wide. Default is 6 seconds, which
        // lets a wedged target (Electron apps especially) stall dictation and
        // paste for multiple seconds. Setting the timeout on the system-wide
        // element applies to every AXUIElement in this process per Apple's
        // AXUIElement.h docs.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
        MainThreadStallMonitor.shared.start()
        SingleInstanceGuard.terminateOlderInstances()
        guard presentInstallLocationWarningIfNeeded() else {
            NSApp.terminate(nil)
            return
        }
        AuthManager.registerPreferredURLSchemeHandler()
        LaunchAtLogin.migrateIfNeeded()
        appState.settingsManager.synchronizeLaunchAtLoginState()
        installMainMenu()
        if AppRuntime.supportsUserNotifications {
            UNUserNotificationCenter.current().delegate = self
            appState.meetingPromptNotifier.configure()
        }

        if AppRuntime.hasValidMainBundle {
            // Defer automatic update checks during onboarding so fresh installs
            // don't immediately show an "update available" prompt.
            let shouldStartImmediately = appState.settingsManager.onboardingCompleted
            didStartUpdater = shouldStartImmediately
            updaterController = SPUStandardUpdaterController(
                startingUpdater: shouldStartImmediately,
                updaterDelegate: self,
                userDriverDelegate: self
            )
            syncAutomaticUpdateDownloads()
            appState.onRelaunchForUpdate = { [weak self] in
                guard let self else { return }
                if let pendingAutomaticUpdateInstall {
                    pendingAutomaticUpdateInstall()
                } else {
                    updaterController?.checkForUpdates(nil)
                }
            }
        }

        appState.onMenuBarRecordingActivityChange = { [weak self] isRecording in
            self?.updateStatusItemIcon(isRecording: isRecording)
            self?.rebuildMenu()
        }
        appState.onLanguageSettingsChange = { [weak self] in
            self?.rebuildMenu()
        }
        NotificationCenter.default.addObserver(
            forName: .languageSettingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildMenu()
            }
        }
        appState.onDeliveryRecoveryChange = { [weak self] in
            guard let self else { return }
            updateStatusItemIcon(isRecording: appState.isRecording || appState.settingsManager.lowLatencyMode)
            rebuildMenu()
        }

        if !didStartUpdater {
            NotificationCenter.default.addObserver(
                forName: .onboardingCompleted,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.startUpdaterIfReady()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .showInDockChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.syncActivationPolicyForFullScreen(repositionIfChanged: false, preserveKeyWindow: true, forceRefresh: true)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .betaTesterEnabledChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Before the update cycle restarts with the new channel set:
                // a beta must never be downloaded and staged silently.
                self.syncAutomaticUpdateDownloads()
                if !self.appState.settingsManager.betaTesterEnabled {
                    // Drop the restart card for a beta offered before the user opted out.
                    self.pendingAutomaticUpdateInstall = nil
                    self.refreshAvailableUpdateState(nil)
                }
                if self.didStartUpdater {
                    self.updaterController?.updater.resetUpdateCycleAfterShortDelay()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .labsFeatureFlagsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildMenu()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .glassCirclePositionResetRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildMenu()
            }
        }

        setupStatusItem()
        IndicatorOverlayWindowSupport.beforeOverlayPresentation = { [weak self] in
            self?.syncActivationPolicyForFullScreen(repositionIfChanged: false, preserveKeyWindow: NSApp.isActive, forceRefresh: false, repositionOnAsyncTransition: true)
        }
        IndicatorOverlayWindowSupport.onFrontmostWindowScreenResolved = { [weak self] in
            self?.appState.repositionAllIndicatorsForDisplayChange()
        }
        fullScreenPolicySpaceObserver.start(
            onTransition: { [weak self] in
                self?.syncActivationPolicyForFullScreen(repositionIfChanged: true, preserveKeyWindow: NSApp.isActive, forceRefresh: true)
            },
            onScreenChange: { [weak self] in
                self?.syncActivationPolicyForFullScreen(repositionIfChanged: true, preserveKeyWindow: NSApp.isActive, forceRefresh: true)
            }
        )
        devHarnessSupervisor.onStateChange = { [weak self] in
            self?.rebuildMenu()
        }
        devHarnessSupervisor.startIfEligible()
        Task { await appState.launch() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard appState.needsDeferredTermination else {
            let quiesced = AppTerminationGate.markTerminating()
            if !quiesced {
                Self.log.error("Native inference teardown did not finish before exit timeout; bypassing C++ static destructors via _exit(0)")
                MainThreadStallMonitor.shared.stop()
                devHarnessSupervisor.stop()
                appState.shutdown()
                Darwin._exit(0)
            }
            return .terminateNow
        }
        if !isDeferringTermination {
            isDeferringTermination = true
            Task { @MainActor [weak self] in
                guard let self else {
                    sender.reply(toApplicationShouldTerminate: true)
                    return
                }
                let readiness = await self.appState.prepareForApplicationTermination(timeout: .seconds(8))
                if readiness.allInferenceQuiesced && !AppTerminationGate.didTeardownTimeOut {
                    sender.reply(toApplicationShouldTerminate: true)
                } else {
                    Self.log.error("Background CoreML inference did not quiesce before exit timeout; bypassing C++ static destructors via _exit(0)")
                    MainThreadStallMonitor.shared.stop()
                    self.devHarnessSupervisor.stop()
                    self.appState.shutdown()
                    Darwin._exit(0)
                }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        fullScreenPolicySpaceObserver.stop()
        fullScreenPolicyController.cancelPendingProbe()
        IndicatorOverlayWindowSupport.beforeOverlayPresentation = nil
        IndicatorOverlayWindowSupport.onFrontmostWindowScreenResolved = nil
        AppTerminationGate.markTerminating()
        MainThreadStallMonitor.shared.stop()
        devHarnessSupervisor.stop()
        appState.shutdown()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        syncActivationPolicyForFullScreen(repositionIfChanged: false, preserveKeyWindow: true)
        appState.refreshRuntimePermissions()
        startUpdaterIfReady()
        if appState.hasPresentedPrimaryWindow {
            Task { await appState.refreshAuthenticationStateFromPersistence() }
        }
        rebuildMenu()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            appState.showPrimaryWindow()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where AuthManager.isAppScheme(url) {
            Task { await appState.handleIncomingURL(url) }
        }
    }

    // MARK: - Status item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = Self.statusItemAutosaveName
        statusItem = item
        guard let button = item.button else { return }
        button.setAccessibilityLabel("Resonant")
        updateStatusItemIcon(isRecording: appState.isRecording)
        let anchorRect: @MainActor () -> CGRect? = { [weak self] in
            IndicatorOverlayWindowSupport.statusBarItemAnchorRect(for: self?.statusItem?.button)
        }
        appState.statusItemAnchorRectProvider = anchorRect
        appState.menuBarGlyphHost = StatusItemGlyphHost(
            attachGlyph: { [weak self] glyph, size in
                guard let self, let statusItem = self.statusItem, let button = statusItem.button else { return }
                statusItem.length = size.width
                StatusItemAppearance(
                    image: nil,
                    title: "",
                    toolTip: "Resonant"
                ).apply(to: button)
                let yOffset = max(0, round((button.bounds.height - size.height) / 2))
                glyph.frame = NSRect(x: 0, y: yOffset, width: size.width, height: size.height)
                glyph.autoresizingMask = [.minYMargin, .maxYMargin]
                if glyph.superview !== button {
                    button.addSubview(glyph)
                }
            },
            detachGlyph: { [weak self] glyph, restoreIcon in
                glyph.removeFromSuperview()
                guard let self else { return }
                self.statusItem?.length = NSStatusItem.variableLength
                if restoreIcon {
                    self.updateStatusItemIcon(
                        isRecording: self.appState.isRecording || self.appState.settingsManager.lowLatencyMode
                    )
                }
            },
            anchorRectProvider: anchorRect
        )

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusMenu = menu
        statusItem?.menu = menu

        rebuildMenu(force: true)
    }

    /// Re-reading CoreAudio here ran on every recording-activity change, i.e.
    /// exactly while the HAL is busy reconfiguring input (APPLE-IOS-R1/X7 hangs).
    /// Hardware listeners keep the device list current; only an opened menu
    /// rescans it.
    func rebuildMenu(rescanAudioHardware: Bool = false, force: Bool = false) {
        guard force || isStatusMenuOpen else { return }
        appState.refreshAudioInputStatus(rescanHardware: rescanAudioHardware)

        let menu = statusMenu ?? NSMenu()
        menu.removeAllItems()

        // A missing permission means dictation is broken, so it leads the menu.
        // Absent entirely when everything is granted.
        let missingPermissions = MissingSystemPermission.current()
        if !missingPermissions.isEmpty {
            let fixPermissionsItem = NSMenuItem(title: "Fix Permissions…", action: nil, keyEquivalent: "")
            fixPermissionsItem.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "Permissions"
            )
            fixPermissionsItem.image?.size = NSSize(width: 14, height: 14)
            fixPermissionsItem.submenu = buildPermissionRepairMenu(missing: missingPermissions)
            menu.addItem(fixPermissionsItem)
            menu.addItem(.separator())
        }

        // The last dictation problem (the notch card has already gone), or no
        // microphone at all: lead with it and its fix, so it can be repaired here.
        let problemItems = buildProblemItems()
        if !problemItems.isEmpty {
            problemItems.forEach(menu.addItem)
            menu.addItem(.separator())
        }

        let homeItem = NSMenuItem(title: "Home", action: #selector(openHome), keyEquivalent: "")
        homeItem.target = self
        homeItem.image = NSImage(systemSymbolName: "house", accessibilityDescription: "Home")
        homeItem.image?.size = NSSize(width: 14, height: 14)
        menu.addItem(homeItem)

        let settingsItem = NSMenuItem(title: "Settings", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let pasteLastTranscriptItem = NSMenuItem(
            title: "Paste last transcript",
            action: #selector(pasteLastTranscript),
            keyEquivalent: "v"
        )
        pasteLastTranscriptItem.target = self
        pasteLastTranscriptItem.setShortcut(for: .pasteLastDictation)
        pasteLastTranscriptItem.isEnabled = appState.canReuseLastDictation
        pasteLastTranscriptItem.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Paste")
        pasteLastTranscriptItem.image?.size = NSSize(width: 14, height: 14)
        menu.addItem(pasteLastTranscriptItem)

        if appState.pendingDeliveryRecoveryID != nil {
            let recoveryItem = NSMenuItem(title: "Dictation saved — copy again", action: #selector(copyPendingDictation), keyEquivalent: "")
            recoveryItem.target = self
            menu.addItem(recoveryItem)
            let openRecoveryItem = NSMenuItem(title: "Open saved dictation", action: #selector(openPendingDictation), keyEquivalent: "")
            openRecoveryItem.target = self
            menu.addItem(openRecoveryItem)
            let dismissRecoveryItem = NSMenuItem(title: "Dismiss dictation reminder", action: #selector(dismissPendingDictationRecovery), keyEquivalent: "")
            dismissRecoveryItem.target = self
            menu.addItem(dismissRecoveryItem)
        }

        // Meeting recording
        if let manager = appState.meetingRecorderManager {
            let meetingItem = NSMenuItem(
                title: manager.isRecording ? "Stop Meeting Recording" : "Start Meeting Recording",
                action: #selector(toggleMeetingRecording),
                keyEquivalent: ""
            )
            meetingItem.target = self
            meetingItem.image = NSImage(systemSymbolName: "video.fill", accessibilityDescription: "Meeting")
            meetingItem.image?.size = NSSize(width: 14, height: 14)
            if manager.isRecording {
                let dot = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
                dot?.size = NSSize(width: 8, height: 8)
                meetingItem.image = dot
            }
            menu.addItem(meetingItem)

            if manager.isRecording {
                let pauseItem = NSMenuItem(
                    title: manager.isPaused ? "Resume Meeting Recording" : "Pause Meeting Recording",
                    action: #selector(toggleMeetingPause),
                    keyEquivalent: ""
                )
                pauseItem.target = self
                pauseItem.image = NSImage(
                    systemSymbolName: manager.isPaused ? "play.fill" : "pause.fill",
                    accessibilityDescription: nil
                )
                pauseItem.image?.size = NSSize(width: 13, height: 13)
                menu.addItem(pauseItem)

                let bookmarkItem = NSMenuItem(
                    title: "Flag Moment",
                    action: #selector(addMeetingBookmarkFromMenuBar),
                    keyEquivalent: ""
                )
                bookmarkItem.target = self
                bookmarkItem.image = NSImage(systemSymbolName: "flag.fill", accessibilityDescription: nil)
                bookmarkItem.image?.size = NSSize(width: 13, height: 13)
                menu.addItem(bookmarkItem)

                let companionItem = NSMenuItem(
                    title: "Open Companion Notepad",
                    action: #selector(openActiveMeetingCompanion),
                    keyEquivalent: ""
                )
                companionItem.target = self
                menu.addItem(companionItem)
            } else {
                if !manager.isStartingSession && !manager.isFinalizing,
                   let continuable = appState.recentContinuableMeetingSync() {
                    let cleanTitle = continuable.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayTitle = cleanTitle.count > 36
                        ? "\(cleanTitle.prefix(35))…"
                        : cleanTitle
                    let continueItem = NSMenuItem(
                        title: "Continue “\(displayTitle)”",
                        action: #selector(continueRecentMeetingFromMenuBar(_:)),
                        keyEquivalent: ""
                    )
                    continueItem.representedObject = continuable.entryID
                    continueItem.target = self
                    continueItem.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Continue meeting")
                    continueItem.image?.size = NSSize(width: 14, height: 14)
                    menu.addItem(continueItem)
                }
                let openMeetingsItem = NSMenuItem(
                    title: "Open Meetings & Notes",
                    action: #selector(openMeetingsTabFromMenuBar),
                    keyEquivalent: ""
                )
                openMeetingsItem.target = self
                menu.addItem(openMeetingsItem)
            }
        }
        menu.addItem(.separator())

        let hotkeyItem = NSMenuItem(title: "Hotkey", action: nil, keyEquivalent: "")
        hotkeyItem.image = NSImage(systemSymbolName: "command.key", accessibilityDescription: "Hotkey")
        hotkeyItem.image?.size = NSSize(width: 14, height: 14)
        hotkeyItem.submenu = buildTriggerMenu()
        // Current values at a glance: which key, held or tapped, and which mic.
        let trigger = appState.settingsManager.hotkeyTrigger
        let keyName = trigger == .fn ? "fn" : trigger.shortName
        hotkeyItem.badge = NSMenuItemBadge(string: appState.settingsManager.hotkeyMode == .toggle ? "Tap \(keyName)" : "Hold \(keyName)")
        menu.addItem(hotkeyItem)

        let microphoneItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        microphoneItem.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Microphone")
        microphoneItem.image?.size = NSSize(width: 14, height: 14)
        microphoneItem.submenu = buildMicrophoneMenu()
        if let micName = appState.resolvedInputDevice?.name {
            microphoneItem.badge = NSMenuItemBadge(string: micName)
        }
        menu.addItem(microphoneItem)

        let indicatorItem = NSMenuItem(title: "Microphone Indicator", action: nil, keyEquivalent: "")
        indicatorItem.image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: "Microphone Indicator")
        indicatorItem.image?.size = NSSize(width: 14, height: 14)
        indicatorItem.badge = NSMenuItemBadge(
            string: appState.settingsManager.glassPillForm == .circle
                ? "Glass Circle"
                : (appState.settingsManager.isGlassOnlyIndicators
                    ? "Glass Pill"
                    : appState.settingsManager.dictationIndicatorStyle.shortName)
        )
        indicatorItem.submenu = buildDictationIndicatorMenu()
        menu.addItem(indicatorItem)

        let displays = currentDisplayMenuEntries()
        let currentDisplay = displays.first { $0.id == menuBarScreenDisplayID }
            ?? currentMenuBarScreen().map { screen in
                DisplayMenuEntry(
                    id: Int(screen.displayID),
                    name: screen.localizedName,
                    isPrimary: screen.displayID == NSScreen.screens.first?.displayID
                )
            }
        if let pinScreenItem = Self.makePinIndicatorToThisScreenMenuItem(
            currentDisplay: currentDisplay,
            displays: displays,
            pinnedDisplayId: appState.settingsManager.pinnedDisplayId,
            target: self,
            action: #selector(togglePinIndicatorToThisScreen(_:))
        ) {
            menu.addItem(pinScreenItem)
        }
        if let displayItem = Self.makeIndicatorDisplayMenuItem(
            displays: displays,
            currentDisplayID: currentDisplay?.id,
            pinnedDisplayId: appState.settingsManager.pinnedDisplayId,
            target: self,
            followAction: #selector(selectFollowActiveScreenFromMenu),
            selectDisplayAction: #selector(selectIndicatorDisplayFromMenu(_:))
        ) {
            menu.addItem(displayItem)
        }

        if appState.settingsManager.glassPillForm == .circle {
            let isPinned = appState.settingsManager.glassCirclePositionPinned
            let pinItem = NSMenuItem(
                title: "Pin Circle Position",
                action: #selector(toggleGlassCirclePositionPinnedFromMenu),
                keyEquivalent: ""
            )
            pinItem.target = self
            pinItem.state = isPinned ? .on : .off
            pinItem.image = NSImage(
                systemSymbolName: isPinned ? "pin.fill" : "pin",
                accessibilityDescription: "Pin Circle Position"
            )
            pinItem.image?.size = NSSize(width: 14, height: 14)
            menu.addItem(pinItem)

            let resetItem = NSMenuItem(
                title: "Reset Circle Position",
                action: #selector(resetGlassCirclePositionFromMenu),
                keyEquivalent: ""
            )
            resetItem.target = self
            resetItem.isEnabled = !appState.settingsManager.isGlassCircleAtHome
            resetItem.image = NSImage(
                systemSymbolName: "arrow.counterclockwise",
                accessibilityDescription: "Reset Circle Position"
            )
            resetItem.image?.size = NSSize(width: 14, height: 14)
            menu.addItem(resetItem)
        } else if let resetPillItem = Self.makeResetPillPositionMenuItem(
            style: appState.settingsManager.dictationIndicatorStyle,
            glassPillForm: appState.settingsManager.glassPillForm,
            position: appState.settingsManager.bottomPillPosition,
            target: self,
            action: #selector(resetPillPosition)
        ) {
            menu.addItem(resetPillItem)
        }

        let languageItem = NSMenuItem(title: "Language", action: nil, keyEquivalent: "")
        languageItem.image = NSImage(systemSymbolName: "globe", accessibilityDescription: "Language")
        languageItem.image?.size = NSSize(width: 14, height: 14)
        languageItem.badge = NSMenuItemBadge(string: Self.menuLanguageBadge(for: appState.settingsManager.transcriptionLanguage))
        languageItem.submenu = buildLanguageMenu()
        menu.addItem(languageItem)
        menu.addItem(.separator())

        if AppRuntime.appEnvironment == .development {
            let harnessItem = NSMenuItem(
                title: "Open Test Harness",
                action: #selector(openDevTestHarness),
                keyEquivalent: ""
            )
            harnessItem.target = self
            harnessItem.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Test Harness")
            harnessItem.image?.size = NSSize(width: 14, height: 14)
            harnessItem.badge = NSMenuItemBadge(string: devHarnessSupervisor.menuBadge)
            menu.addItem(harnessItem)

            let diagnosticsItem = NSMenuItem(title: "Dev Diagnostics", action: nil, keyEquivalent: "")
            diagnosticsItem.image = NSImage(systemSymbolName: "stethoscope", accessibilityDescription: "Dev Diagnostics")
            diagnosticsItem.image?.size = NSSize(width: 14, height: 14)
            diagnosticsItem.submenu = buildDevDiagnosticsMenu()
            menu.addItem(diagnosticsItem)
        }

        let contactSupportItem = NSMenuItem(title: "Contact support", action: #selector(openSupport), keyEquivalent: "")
        contactSupportItem.target = self
        contactSupportItem.image = NSImage(systemSymbolName: "envelope", accessibilityDescription: "Email")
        contactSupportItem.image?.size = NSSize(width: 14, height: 14)
        menu.addItem(contactSupportItem)

        let checkForUpdatesItem = NSMenuItem(
            title: availableUpdateTitle ?? "Check for updates…",
            action: #selector(checkForUpdates),
            keyEquivalent: ""
        )
        checkForUpdatesItem.target = self
        checkForUpdatesItem.isEnabled = updaterController?.updater.canCheckForUpdates ?? false
        menu.addItem(checkForUpdatesItem)

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let versionItem = NSMenuItem(title: "Resonant v\(appVersion)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Resonant", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        if statusMenu == nil {
            menu.delegate = self
            menu.autoenablesItems = false
            statusMenu = menu
        }
        statusItem?.menu = menu
    }

    /// Recording-activity changes call this repeatedly with the same state.
    /// Each image is made once, and unchanged fields are not re-assigned
    /// (APPLE-IOS-R3/10S).
    private func updateStatusItemIcon(isRecording: Bool) {
        guard !(appState.indicatorRouter?.isStyleVisible(.menuBarGlyph) ?? false) else { return }
        guard let button = statusItem?.button else { return }
        let hasPendingRecovery = appState.pendingDeliveryRecoveryID != nil
        // A dictation waiting to be copied again adds no text beside the
        // icon; the tooltip and the menu's recovery items still offer it.
        StatusItemAppearance(
            image: isRecording ? recordingStatusItemImage : idleStatusItemImage,
            title: "",
            toolTip: hasPendingRecovery ? "Dictation saved — open to copy or review" : "Resonant"
        ).apply(to: button)
    }

    /// Made once: re-assigning a new image re-renders the item (APPLE-IOS-R3/10S).
    private let idleStatusItemImage = StatusItemGlyph.image(filled: false)
    private let recordingStatusItemImage = StatusItemGlyph.image(filled: true)

    func menuWillOpen(_ menu: NSMenu) {
        if menu === statusMenu {
            // The menu owns this chord while tracking. Otherwise Carbon can
            // replay the global handler when the menu closes and paste twice.
            isStatusMenuOpen = true
            KeyboardShortcuts.disable(.pasteLastDictation)
            menuBarScreenDisplayID = currentMenuBarScreen().map { Int($0.displayID) }
            appState.refreshRuntimePermissions()
            rebuildMenu(rescanAudioHardware: true, force: true)
        } else if menu === NSApp.windowsMenu {
            refreshWindowMenuIndicatorDisplayItem(in: menu)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === statusMenu {
            isStatusMenuOpen = false
            KeyboardShortcuts.enable(.pasteLastDictation)
        }
    }

    /// A system permission dictation needs that the user has not granted.
    /// Recomputed on every menu open (`menuWillOpen` → `rebuildMenu`) so the
    /// item disappears as soon as the permission is fixed.
    private enum MissingSystemPermission: String, CaseIterable {
        case microphone
        case accessibility
        case inputMonitoring

        var menuTitle: String {
            switch self {
            case .microphone: "Allow Microphone…"
            case .accessibility: "Allow Accessibility…"
            case .inputMonitoring: "Allow Input Monitoring…"
            }
        }

        var isGranted: Bool {
            switch self {
            case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            case .accessibility: AXIsProcessTrusted()
            case .inputMonitoring: CGPreflightListenEventAccess()
            }
        }

        static func current() -> [MissingSystemPermission] {
            allCases.filter { !$0.isGranted }
        }
    }

    private static let microphonePrivacySettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"

    private func buildPermissionRepairMenu(missing: [MissingSystemPermission]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        for permission in missing {
            let item = NSMenuItem(
                title: permission.menuTitle,
                action: #selector(openPermissionSettings(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = permission.rawValue
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let recheckItem = NSMenuItem(
            title: "Re-check permissions",
            action: #selector(refreshPermissions),
            keyEquivalent: ""
        )
        recheckItem.target = self
        menu.addItem(recheckItem)

        return menu
    }

    /// "Last dictation failed" style items with their fix, or "No microphone".
    private func buildProblemItems() -> [NSMenuItem] {
        if let issue = appState.notchCoordinator.recentIssue() {
            let presentation = notchIssuePresentation(
                message: issue.message,
                subtype: issue.subtype,
                offersRetry: appState.canRetryLastFailedDictation
            )
            let item = NSMenuItem(title: presentation.title, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: presentation.icon, accessibilityDescription: "Problem")
            item.image?.size = NSSize(width: 14, height: 14)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let detail = presentation.detail ?? issue.message
            if detail != presentation.title {
                let detailItem = NSMenuItem(title: detail, action: nil, keyEquivalent: "")
                detailItem.isEnabled = false
                submenu.addItem(detailItem)
                submenu.addItem(.separator())
            }
            if let actionLabel = presentation.actionLabel {
                let fix = NSMenuItem(
                    title: presentation.performsRetry ? "Retry last dictation" : actionLabel,
                    action: presentation.performsRetry ? #selector(retryLastDictationFromMenu) : #selector(fixLastIssueFromMenu),
                    keyEquivalent: ""
                )
                fix.target = self
                submenu.addItem(fix)
            }
            if issue.subtype == .microphone {
                let mics = NSMenuItem(title: "Choose microphone", action: nil, keyEquivalent: "")
                mics.submenu = buildMicrophoneMenu()
                submenu.addItem(mics)
            }
            if appState.pendingDeliveryRecoveryID == nil, issue.subtype == .paste, appState.canReuseLastDictation {
                let paste = NSMenuItem(title: "Paste last transcript", action: #selector(pasteLastTranscript), keyEquivalent: "")
                paste.target = self
                submenu.addItem(paste)
            }
            let dismiss = NSMenuItem(title: "Dismiss", action: #selector(dismissLastIssueFromMenu), keyEquivalent: "")
            dismiss.target = self
            submenu.addItem(dismiss)
            item.submenu = submenu
            return [item]
        }
        if appState.audioInputDeviceManager.hasRefreshed, appState.resolvedInputDevice == nil {
            let item = NSMenuItem(title: "No microphone available", action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: "Microphone")
            item.image?.size = NSSize(width: 14, height: 14)
            item.submenu = buildMicrophoneMenu()
            return [item]
        }
        return []
    }

    @objc private func selectDictationIndicatorStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = DictationIndicatorStyle(rawValue: raw) else { return }
        let previous = appState.settingsManager.dictationIndicatorStyle
        if style == .bottomPill {
            disableGlassCircleIfEnabled()
        }
        appState.settingsManager.dictationIndicatorStyle = style
        let next = appState.settingsManager.dictationIndicatorStyle
        if next != previous {
            appState.analyticsManager.recordIndicatorSelection(
                wing: "dictation",
                style: next.rawValue,
                layout: next == .bottomPill ? appState.settingsManager.bottomPillLayout.rawValue : nil,
                previousStyle: previous.rawValue,
                source: "menu_bar"
            )
            appState.analyticsManager.syncLabsTelemetryProperties()
        }
        rebuildMenu()
    }

    static func makeResetPillPositionMenuItem(
        style: DictationIndicatorStyle,
        glassPillForm: GlassPillForm = .capsule,
        position: CGPoint,
        target: AnyObject?,
        action: Selector
    ) -> NSMenuItem? {
        guard style == .bottomPill, glassPillForm != .circle else { return nil }
        let item = NSMenuItem(
            title: "Reset Pill Position",
            action: action,
            keyEquivalent: ""
        )
        item.target = target
        item.image = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: "Reset Pill Position")
        item.image?.size = NSSize(width: 14, height: 14)
        item.isEnabled = !BottomPillGeometry.isDefaultPosition(position)
        return item
    }

    @objc func resetPillPosition() {
        appState.resetBottomPillPosition()
        rebuildMenu()
    }

    private func currentMenuBarScreen() -> NSScreen? {
        let pointerScreen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
        return [pointerScreen, statusItem?.button?.window?.screen, NSScreen.main, NSScreen.screens.first]
            .compactMap { $0 }
            .first
    }

    private func currentDisplayMenuEntries() -> [DisplayMenuEntry] {
        let primaryID = NSScreen.screens.first?.displayID
        return NSScreen.screens.map { screen in
            DisplayMenuEntry(
                id: Int(screen.displayID),
                name: screen.localizedName,
                isPrimary: screen.displayID == primaryID
            )
        }
    }

    static func displayMenuLabel(
        for display: DisplayMenuEntry,
        in displays: [DisplayMenuEntry]
    ) -> String {
        let matching = displays.filter { $0.name == display.name }
        guard matching.count > 1 else { return display.name }
        if display.isPrimary {
            return "\(display.name) (Primary)"
        }
        let nonPrimary = matching.filter { !$0.isPrimary }
        guard let index = nonPrimary.firstIndex(where: { $0.id == display.id }) else {
            return display.name
        }
        let ordinalBase = matching.contains { $0.isPrimary } ? 2 : 1
        return "\(display.name) (\(index + ordinalBase))"
    }

    static func makePinIndicatorToThisScreenMenuItem(
        currentDisplay: DisplayMenuEntry?,
        displays: [DisplayMenuEntry],
        pinnedDisplayId: Int?,
        target: AnyObject?,
        action: Selector
    ) -> NSMenuItem? {
        guard displays.count > 1 || pinnedDisplayId != nil,
              let currentDisplay else { return nil }
        let isPinnedHere = (pinnedDisplayId == currentDisplay.id)
        let item = NSMenuItem(
            title: "Pin Indicator to This Screen",
            action: action,
            keyEquivalent: ""
        )
        item.target = target
        item.state = isPinnedHere ? .on : .off
        item.representedObject = currentDisplay.id
        item.image = NSImage(
            systemSymbolName: isPinnedHere ? "pin.fill" : "pin",
            accessibilityDescription: "Pin Indicator to This Screen"
        )
        item.image?.size = NSSize(width: 14, height: 14)
        item.badge = NSMenuItemBadge(string: displayMenuLabel(for: currentDisplay, in: displays))
        return item
    }

    static func makeIndicatorDisplayMenuItem(
        displays: [DisplayMenuEntry],
        currentDisplayID: Int?,
        pinnedDisplayId: Int?,
        target: AnyObject?,
        followAction: Selector,
        selectDisplayAction: Selector
    ) -> NSMenuItem? {
        guard displays.count > 1 || pinnedDisplayId != nil else { return nil }
        let item = NSMenuItem(title: "Indicator Display", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "display", accessibilityDescription: "Indicator Display")
        item.image?.size = NSSize(width: 14, height: 14)

        let matchedPinned = pinnedDisplayId.flatMap { pid in displays.first { $0.id == pid } }
        if pinnedDisplayId == nil {
            item.badge = NSMenuItemBadge(string: "Follow Active")
        } else if let matchedPinned {
            if matchedPinned.id == currentDisplayID {
                item.badge = nil
            } else {
                item.badge = NSMenuItemBadge(string: displayMenuLabel(for: matchedPinned, in: displays))
            }
        } else {
            item.badge = NSMenuItemBadge(string: "Disconnected")
        }

        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let followItem = NSMenuItem(
            title: "Follow Active Screen",
            action: followAction,
            keyEquivalent: ""
        )
        followItem.target = target
        followItem.state = (pinnedDisplayId == nil) ? .on : .off
        submenu.addItem(followItem)
        submenu.addItem(.separator())

        for display in displays {
            let baseName = displayMenuLabel(for: display, in: displays)
            let suffix = (display.id == currentDisplayID && displays.count > 1) ? " (This Screen)" : ""
            let entry = NSMenuItem(
                title: "\(baseName)\(suffix)",
                action: selectDisplayAction,
                keyEquivalent: ""
            )
            entry.target = target
            entry.representedObject = display.id
            entry.state = (pinnedDisplayId == display.id) ? .on : .off
            submenu.addItem(entry)
        }

        if pinnedDisplayId != nil, matchedPinned == nil {
            let disconnectedItem = NSMenuItem(title: "Disconnected Display", action: nil, keyEquivalent: "")
            disconnectedItem.isEnabled = false
            disconnectedItem.state = .on
            submenu.addItem(disconnectedItem)
        }

        item.submenu = submenu
        return item
    }

    static func updateIndicatorDisplayMenuItem(
        _ item: NSMenuItem,
        displays: [DisplayMenuEntry],
        currentDisplayID: Int?,
        pinnedDisplayId: Int?,
        target: AnyObject?,
        followAction: Selector,
        selectDisplayAction: Selector
    ) {
        guard let built = makeIndicatorDisplayMenuItem(
            displays: displays,
            currentDisplayID: currentDisplayID,
            pinnedDisplayId: pinnedDisplayId,
            target: target,
            followAction: followAction,
            selectDisplayAction: selectDisplayAction
        ) else {
            item.isHidden = true
            item.badge = nil
            item.submenu = nil
            return
        }
        item.isHidden = false
        item.title = built.title
        item.image = built.image
        item.badge = built.badge
        item.submenu = built.submenu
    }

    private func activeWindowScreen() -> NSScreen? {
        [NSApp.keyWindow?.screen, NSApp.mainWindow?.screen, currentMenuBarScreen()]
            .compactMap { $0 }
            .first
    }

    private func refreshWindowMenuIndicatorDisplayItem(in windowsMenu: NSMenu) {
        guard let item = windowsMenu.items.first(where: {
            $0.identifier == MainMenuBuilder.indicatorDisplayMenuItemIdentifier
        }) else {
            return
        }
        let displays = currentDisplayMenuEntries()
        let currentDisplayID = activeWindowScreen().map { Int($0.displayID) }
        Self.updateIndicatorDisplayMenuItem(
            item,
            displays: displays,
            currentDisplayID: currentDisplayID,
            pinnedDisplayId: appState.settingsManager.pinnedDisplayId,
            target: self,
            followAction: #selector(selectFollowActiveScreenFromMenu),
            selectDisplayAction: #selector(selectIndicatorDisplayFromMenu(_:))
        )
    }

    private func activeWindowOrMenuDisplayID() -> Int? {
        if let menuBarScreenDisplayID {
            return menuBarScreenDisplayID
        }
        return activeWindowScreen().map { Int($0.displayID) }
    }

    @objc func togglePinIndicatorToThisScreen(_ sender: NSMenuItem) {
        let targetDisplayID = (sender.representedObject as? Int) ?? activeWindowOrMenuDisplayID()
        guard let targetDisplayID else { return }
        if appState.settingsManager.pinnedDisplayId == targetDisplayID {
            appState.settingsManager.pinnedDisplayId = nil
            appState.settingsManager.glassCircleDisplayID = nil
        } else {
            appState.settingsManager.pinnedDisplayId = targetDisplayID
        }
        appState.repositionAllIndicatorsForDisplayChange()
        rebuildMenu()
    }

    @objc func selectFollowActiveScreenFromMenu() {
        appState.settingsManager.pinnedDisplayId = nil
        appState.settingsManager.glassCircleDisplayID = nil
        appState.repositionAllIndicatorsForDisplayChange()
        rebuildMenu()
    }

    @objc func selectIndicatorDisplayFromMenu(_ sender: NSMenuItem) {
        guard let displayID = sender.representedObject as? Int else { return }
        appState.settingsManager.pinnedDisplayId = displayID
        appState.repositionAllIndicatorsForDisplayChange()
        rebuildMenu()
    }

    @objc private func openLabsSettings() {
        appState.openLabsSettings()
    }

    private func disableGlassCircleIfEnabled() {
        guard appState.settingsManager.glassCircleEnabled else { return }
        appState.settingsManager.glassCircleEnabled = false
        appState.analyticsManager.recordLabsFeatureFlagChanged(
            flag: "glass_circle",
            enabled: false,
            autoEnabledExtendedTelemetry: false
        )
        appState.analyticsManager.syncLabsTelemetryProperties()
    }

    @objc private func selectGlassPillForm() {
        guard appState.settingsManager.glassCircleEnabled else { return }
        disableGlassCircleIfEnabled()
        rebuildMenu()
    }

    static func glassCircleMenuActivationRequiresTelemetryDisclosure(settings: SettingsManager) -> Bool {
        guard !settings.glassCircleEnabled else { return false }
        let prevLabs = settings.currentLabsFlags
        let nextLabs = SettingsManager.LabsFlagsSnapshot(
            allIndicators: prevLabs.allIndicators,
            clearGlassPill: prevLabs.clearGlassPill,
            glassCircle: true,
            liveFieldStreaming: prevLabs.liveFieldStreaming,
            meetingTags: prevLabs.meetingTags,
            smartAutoStop: prevLabs.smartAutoStop
        )
        return SettingsManager.shouldAutoEnableExtendedTelemetry(
            previous: prevLabs,
            next: nextLabs,
            explicitExtendedTelemetryInPatch: false,
            analyticsEnabled: settings.analyticsEnabled,
            hipaaMode: settings.hipaaMode,
            currentExtendedTelemetry: settings.extendedTelemetryEnabled
        )
    }

    static func glassCircleMenuItemTitle(settings: SettingsManager) -> String {
        glassCircleMenuActivationRequiresTelemetryDisclosure(settings: settings)
            ? "Glass Circle…"
            : "Glass Circle"
    }

    @discardableResult
    static func applyGlassCircleMenuSelection(
        settings: SettingsManager,
        analytics: AnalyticsManager,
        openIndicatorSettings: () -> Void
    ) -> Bool {
        guard settings.glassPillForm != .circle else { return false }
        if glassCircleMenuActivationRequiresTelemetryDisclosure(settings: settings) {
            openIndicatorSettings()
            return false
        }
        let previousStyle = settings.dictationIndicatorStyle
        let previousLayout = settings.bottomPillLayout
        let wasEnabled = settings.glassCircleEnabled
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.glassCircleEnabled = true
        var shouldSyncTelemetry = false
        if previousStyle != .bottomPill || previousLayout != .glass {
            analytics.recordIndicatorSelection(
                wing: "dictation",
                style: DictationIndicatorStyle.bottomPill.rawValue,
                layout: BottomPillLayout.glass.rawValue,
                previousStyle: previousStyle.rawValue,
                source: "menu_bar"
            )
            shouldSyncTelemetry = true
        }
        if !wasEnabled {
            analytics.recordLabsFeatureFlagChanged(
                flag: "glass_circle",
                enabled: true,
                autoEnabledExtendedTelemetry: false
            )
            shouldSyncTelemetry = true
        }
        if shouldSyncTelemetry {
            analytics.syncLabsTelemetryProperties()
        }
        return true
    }

    @objc private func selectGlassCircleForm() {
        if Self.applyGlassCircleMenuSelection(
            settings: appState.settingsManager,
            analytics: appState.analyticsManager,
            openIndicatorSettings: { [weak self] in
                self?.appState.openIndicatorSettings(anchor: "sec-glass-form")
            }
        ) {
            rebuildMenu()
        }
    }

    private func makeGlassCircleMenuItem(isCircle: Bool) -> NSMenuItem {
        let needsDisclosure = Self.glassCircleMenuActivationRequiresTelemetryDisclosure(settings: appState.settingsManager)
        let item = NSMenuItem(
            title: Self.glassCircleMenuItemTitle(settings: appState.settingsManager),
            action: #selector(selectGlassCircleForm),
            keyEquivalent: ""
        )
        item.target = self
        item.state = isCircle ? .on : .off
        item.badge = NSMenuItemBadge(string: "Beta")
        if needsDisclosure {
            item.toolTip = "Opens Indicator settings — turning on a Beta feature also turns on Extended telemetry."
        }
        return item
    }

    @objc private func toggleGlassCirclePositionPinnedFromMenu() {
        appState.settingsManager.glassCirclePositionPinned.toggle()
        rebuildMenu()
    }

    @objc private func resetGlassCirclePositionFromMenu() {
        AnalyticsManager.shared.recordGlassCircleReset(source: "menu_bar")
        NotificationCenter.default.post(name: .glassCirclePositionResetRequested, object: "menu_bar")
    }

    private func buildDictationIndicatorMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let isCircle = appState.settingsManager.glassPillForm == .circle
        if appState.settingsManager.isGlassOnlyIndicators {
            let pillItem = NSMenuItem(
                title: "Glass Pill",
                action: #selector(selectGlassPillForm),
                keyEquivalent: ""
            )
            pillItem.target = self
            pillItem.state = isCircle ? .off : .on
            menu.addItem(pillItem)

            menu.addItem(makeGlassCircleMenuItem(isCircle: isCircle))

            menu.addItem(.separator())
            let labsItem = NSMenuItem(
                title: "More indicators in Labs…",
                action: #selector(openLabsSettings),
                keyEquivalent: ""
            )
            labsItem.target = self
            labsItem.image = NSImage(systemSymbolName: "flask", accessibilityDescription: "Labs")
            labsItem.image?.size = NSSize(width: 14, height: 14)
            menu.addItem(labsItem)
            return menu
        }
        let current = appState.settingsManager.dictationIndicatorStyle
        let hasNotchScreen = NSScreen.screens.contains { $0.safeAreaInsets.top > 0 }

        let classicStyles: [DictationIndicatorStyle] = [.notch, .bottomPill, .glassOrb]
        let microStyles: [DictationIndicatorStyle] = [
            .caretDot,
            .bezelSlit,
            .menuBarGlyph,
            .leftMarginSliver,
            .cornerChamfer,
            .windowCornerPip,
        ]

        func addStyleItem(_ style: DictationIndicatorStyle) {
            let title = (style == .notch && !hasNotchScreen) ? "Top Bar" : style.displayName
            let item = NSMenuItem(
                title: title,
                action: #selector(selectDictationIndicatorStyle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = (style == current && !(style == .bottomPill && isCircle)) ? .on : .off
            if let sizeLabel = style.sizeLabel {
                item.badge = NSMenuItemBadge(string: sizeLabel)
            }
            menu.addItem(item)
        }

        for style in classicStyles {
            addStyleItem(style)
            if style == .bottomPill {
                menu.addItem(makeGlassCircleMenuItem(isCircle: isCircle))
            }
        }
        menu.addItem(.separator())
        microStyles.forEach(addStyleItem)
        return menu
    }

    @objc private func fixLastIssueFromMenu() {
        guard let issue = appState.notchCoordinator.recentIssue() else { return }
        appState.performNotchIssueFix(message: issue.message, subtype: issue.subtype)
    }

    @objc private func retryLastDictationFromMenu() {
        appState.notchCoordinator.clearLastIssue()
        Task { @MainActor [appState] in await appState.retryLastFailedDictation() }
    }

    @objc private func dismissLastIssueFromMenu() {
        appState.notchCoordinator.clearLastIssue()
        rebuildMenu()
    }

    private func buildTriggerMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let selectedTrigger = appState.settingsManager.hotkeyTrigger

        var menuTriggers = HotkeyTrigger.presets
        // Include the current custom trigger in the menu if it's not a preset
        if case .custom = selectedTrigger {
            menuTriggers.append(selectedTrigger)
        }

        for trigger in menuTriggers {
            let item = NSMenuItem(title: trigger.displayName, action: #selector(selectTrigger(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = trigger.rawValue
            item.state = selectedTrigger == trigger ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let changeTriggerItem = NSMenuItem(
            title: "Change trigger key…",
            action: #selector(openSettings),
            keyEquivalent: ""
        )
        changeTriggerItem.target = self
        menu.addItem(changeTriggerItem)

        return menu
    }

    private func buildMicrophoneMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let selectedInputUID = appState.settingsManager.inputDeviceUID
        let automaticItem = NSMenuItem(title: "Automatic (Priority Order)", action: #selector(selectAutomaticMicrophone), keyEquivalent: "")
        automaticItem.target = self
        automaticItem.state = appState.settingsManager.microphoneSelection == .automatic ? .on : .off
        menu.addItem(automaticItem)

        let systemDefaultName = appState.audioInputDeviceManager.devices
            .first { $0.isSystemDefault && !$0.requiresExplicitSelection }?.name
        let systemDefaultTitle = if let systemDefaultName {
            "Follow macOS (\(systemDefaultName))"
        } else {
            "Follow macOS"
        }
        let systemDefaultItem = NSMenuItem(
            title: systemDefaultTitle,
            action: #selector(selectSystemDefaultMicrophone),
            keyEquivalent: ""
        )
        systemDefaultItem.target = self
        systemDefaultItem.state = appState.settingsManager.microphoneSelection == .systemDefault ? .on : .off
        menu.addItem(systemDefaultItem)

        if appState.audioInputDeviceManager.devices.isEmpty {
            let emptyStateItem = NSMenuItem(title: "No microphones found", action: nil, keyEquivalent: "")
            emptyStateItem.isEnabled = false
            menu.addItem(emptyStateItem)
        } else {
            for device in appState.audioInputDeviceManager.devices {
                let title = device.isSystemDefault ? "\(device.name) (Default)" : device.name
                let item = NSMenuItem(title: title, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = device.id
                item.state = selectedInputUID == device.id ? .on : .off
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh Microphones", action: #selector(refreshMicrophones), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        return menu
    }

    @objc private func toggleMeetingRecording() {
        Task {
            guard let manager = appState.meetingRecorderManager else { return }
            if manager.isRecording {
                await appState.stopMeetingRecording()
            } else {
                await appState.startMeetingRecording(startOrigin: .menuBar)
            }
            rebuildMenu()
        }
    }

    @objc private func toggleMeetingPause() {
        appState.toggleMeetingPause()
        rebuildMenu()
    }

    @objc private func addMeetingBookmarkFromMenuBar() {
        _ = appState.addMeetingBookmark()
        rebuildMenu()
    }

    @objc private func openActiveMeetingCompanion() {
        appState.showActiveMeetingCompanion()
    }

    @objc private func openMeetingsTabFromMenuBar() {
        appState.showPrimaryWindow(selectedTab: .meetings)
    }

    @objc private func continueRecentMeetingFromMenuBar(_ sender: NSMenuItem) {
        guard let meetingID = sender.representedObject as? UUID else { return }
        Task {
            let started = await appState.continueMeetingRecording(meetingID: meetingID, startOrigin: .menuBar)
            if !started && appState.meetingRecorderManager?.isRecording != true {
                appState.notchCoordinator.showError("Could not continue that meeting recording.")
            }
            rebuildMenu()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if MicrophoneSwitchNotifier.handlesNotification(identifier: notification.request.identifier) {
            completionHandler([.banner, .list])
            return
        }

        if ModelDownloadNotifier.handlesNotification(identifier: notification.request.identifier) {
            completionHandler([.banner, .list, .sound])
            return
        }

        if WordLearnPromptNotifier.isLearnPromptIdentifier(notification.request.identifier) {
            completionHandler([.banner, .list])
            return
        }

        guard notification.request.identifier == MeetingPromptNotifier.requestIdentifier
            || MeetingPromptNotifier.isCalendarPromptIdentifier(notification.request.identifier)
        else {
            completionHandler([])
            return
        }
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor [weak self] in
            defer { completionHandler() }
            guard let self else { return }

            if MicrophoneSwitchNotifier.handlesNotification(identifier: response.notification.request.identifier) {
                if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                    self.appState.showPrimaryWindow(selectedTab: .dictation)
                }
                return
            }

            if ModelDownloadNotifier.handlesNotification(identifier: response.notification.request.identifier) {
                if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                    self.appState.showPrimaryWindow(selectedTab: .models)
                }
                return
            }

            if WordLearnPromptNotifier.isLearnPromptIdentifier(response.notification.request.identifier) {
                self.appState.handleWordLearnPromptResponse(response)
                return
            }

            if MeetingPromptNotifier.isCalendarPromptIdentifier(response.notification.request.identifier) {
                await self.handleCalendarPromptResponse(response)
                return
            }

            guard response.notification.request.identifier == MeetingPromptNotifier.requestIdentifier else {
                return
            }

            if response.actionIdentifier == MeetingPromptNotifier.startRecordingActionIdentifier,
               let detectedMeeting = self.detectedMeeting(from: response.notification) {
                self.appState.analyticsManager.capture("meeting_prompt_accepted", properties: [
                    "app_name": detectedMeeting.app.name,
                    "has_calendar_hint": detectedMeeting.calendarHint != nil
                ])
                let continuingID = (response.notification.request.content.userInfo[MeetingPromptNotifier.userInfoContinuingMeetingIDKey] as? String)
                    .flatMap(UUID.init(uuidString:))
                await self.appState.startFromDetectedPrompt(
                    detectedMeeting,
                    continuingMeetingID: continuingID,
                    showCompanionStarting: false
                )
                self.rebuildMenu()
                return
            }

            if response.actionIdentifier == MeetingPromptNotifier.startNewRecordingActionIdentifier,
               let detectedMeeting = self.detectedMeeting(from: response.notification) {
                self.appState.analyticsManager.capture("meeting_prompt_accepted", properties: [
                    "app_name": detectedMeeting.app.name,
                    "has_calendar_hint": detectedMeeting.calendarHint != nil,
                    "force_new": true
                ])
                await self.appState.startFromDetectedPrompt(
                    detectedMeeting,
                    forceNew: true,
                    showCompanionStarting: false
                )
                self.rebuildMenu()
                return
            }

            if (response.actionIdentifier == MeetingPromptNotifier.skipPromptActionIdentifier
                || response.actionIdentifier == UNNotificationDismissActionIdentifier),
               let detectedMeeting = self.detectedMeeting(from: response.notification) {
                self.appState.dismissMeetingPrompt(for: detectedMeeting)
                return
            }

            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                self.appState.showPrimaryWindow(selectedTab: .meetings)
            }
        }
    }

    private func handleCalendarPromptResponse(_ response: UNNotificationResponse) async {
        guard let detectedMeeting = detectedMeeting(from: response.notification) else { return }

        let actionIdentifier = response.actionIdentifier
        if actionIdentifier == MeetingPromptNotifier.calendarPromptSkipActionIdentifier
            || actionIdentifier == UNNotificationDismissActionIdentifier {
            appState.dismissMeetingPrompt(for: detectedMeeting)
            return
        }

        let shouldOpenCall = actionIdentifier == MeetingPromptNotifier.calendarPromptOpenCallAndStartActionIdentifier
            || actionIdentifier == MeetingPromptNotifier.calendarPromptOpenCallOnlyActionIdentifier
            || actionIdentifier == UNNotificationDefaultActionIdentifier
        if shouldOpenCall {
            _ = openConferenceURL(for: detectedMeeting)
        }

        if actionIdentifier == MeetingPromptNotifier.calendarPromptOpenCallOnlyActionIdentifier {
            appState.dismissMeetingPrompt(for: detectedMeeting)
            return
        }

        guard actionIdentifier == MeetingPromptNotifier.calendarPromptOpenCallAndStartActionIdentifier
            || actionIdentifier == UNNotificationDefaultActionIdentifier
        else {
            return
        }

        appState.analyticsManager.capture("meeting_calendar_prompt_accepted", properties: [
            "app_name": detectedMeeting.app.name,
            "has_calendar_hint": detectedMeeting.calendarHint != nil,
            "opened_call": shouldOpenCall
        ])
        await appState.startMeetingRecording(
            lifecycleMeeting: detectedMeeting,
            recordingOriginOverride: .promptAccepted,
            startOrigin: .calendar
        )
        rebuildMenu()
    }

    private func openConferenceURL(for detectedMeeting: MeetingContextDetector.DetectedMeeting) -> Bool {
        let rawURL = detectedMeeting.calendarHint?.conferencingURL ?? detectedMeeting.browserURL
        guard let url = Self.normalizedConferenceURL(from: rawURL) else { return false }
        NSWorkspace.shared.open(url)
        return true
    }

    private nonisolated static func normalizedConferenceURL(from rawURL: String?) -> URL? {
        guard let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        return URL(string: withScheme)
    }

    private func detectedMeeting(from notification: UNNotification) -> MeetingContextDetector.DetectedMeeting? {
        MeetingPromptNotifier.detectedMeeting(from: notification.request.content.userInfo)
    }

    @objc private func openHome() {
        appState.showPrimaryWindow(selectedTab: .home)
    }

    @objc private func openSettings() {
        appState.showSettingsFromCommand()
    }

    @objc private func openSupport() {
        appState.openHelpAndSupport()
    }

    @objc private func pasteLastTranscript() {
        Task {
            await appState.pasteLastDictationForRecovery()
            rebuildMenu()
        }
    }

    @objc private func copyPendingDictation() { appState.copyPendingDictation() }
    @objc private func openPendingDictation() { appState.openPendingDictation() }
    @objc private func dismissPendingDictationRecovery() { appState.dismissPendingDictationRecovery() }

    @objc private func toggleHotMic() {
        appState.settingsManager.hotMicEnabled.toggle()
        rebuildMenu()
    }

    @objc func checkForUpdates() {
        guard let updaterController else { return }
        updaterController.checkForUpdates(nil)
    }

    /// Starts the Sparkle updater if onboarding is complete but it hasn't been started yet.
    /// Called from both the `.onboardingCompleted` notification and `applicationDidBecomeActive`
    /// to cover the workspace-sync path where onboarding gets marked complete without the notification.
    private func startUpdaterIfReady() {
        guard !didStartUpdater, appState.settingsManager.onboardingCompleted else { return }
        didStartUpdater = true
        try? updaterController?.updater.start()
        syncAutomaticUpdateDownloads()
    }

    /// Applies `UpdateChannelPolicy.automaticallyDownloadsUpdates`. Called at
    /// launch, when the updater starts, and whenever the beta opt-in changes.
    private func syncAutomaticUpdateDownloads() {
        guard let updater = updaterController?.updater else { return }
        let shouldDownloadAutomatically = UpdateChannelPolicy.automaticallyDownloadsUpdates(
            betaTesterEnabled: appState.settingsManager.betaTesterEnabled,
            allowsAutomaticUpdates: updater.allowsAutomaticUpdates
        )
        // Sparkle persists this flag, so a beta tester's `false` must be
        // written explicitly; leaving it alone would keep an earlier `true`.
        if updater.automaticallyDownloadsUpdates != shouldDownloadAutomatically {
            updater.automaticallyDownloadsUpdates = shouldDownloadAutomatically
        }
    }

    private func makeAvailableUpdateTitle(for item: SUAppcastItem) -> String {
        let version = item.displayVersionString
        let build = item.versionString
        if build.isEmpty || build == version {
            return "Update Available: \(version)"
        }
        return "Update Available: \(version) (\(build))"
    }

    private func refreshAvailableUpdateState(
        _ item: SUAppcastItem?,
        phase: AppState.AvailableUpdateInfo.Phase = .available,
        clearsSidebarCard: Bool = true
    ) {
        availableUpdateTitle = item.map(makeAvailableUpdateTitle(for:))
        if let item {
            appState.availableUpdate = AppState.AvailableUpdateInfo(
                version: item.displayVersionString,
                build: item.versionString,
                phase: phase
            )
        } else if clearsSidebarCard {
            pendingAutomaticUpdateInstall = nil
            appState.availableUpdate = nil
        }
        rebuildMenu()
    }

    @objc private func refreshPermissions() {
        appState.requestRuntimePermissions()
        rebuildMenu()
    }

    @objc private func openInputMonitoringSettings() {
        appState.openInputMonitoringSettings()
    }

    @objc private func openAccessibilitySettings() {
        appState.openAccessibilitySettings()
    }

    @objc private func openMicrophoneSettings() {
        guard let url = URL(string: Self.microphonePrivacySettingsURL) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openPermissionSettings(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let permission = MissingSystemPermission(rawValue: rawValue) else {
            return
        }

        switch permission {
        case .microphone: openMicrophoneSettings()
        case .accessibility: openAccessibilitySettings()
        case .inputMonitoring: openInputMonitoringSettings()
        }
    }

    @objc private func refreshMicrophones() {
        appState.refreshAudioInputStatus()
        rebuildMenu()
    }

    @objc private func selectTrigger(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let trigger = HotkeyTrigger(rawValue: rawValue) else {
            return
        }

        appState.selectPrimaryHotkeyTrigger(trigger)
        rebuildMenu()
    }

    @objc private func selectAutomaticMicrophone() {
        appState.settingsManager.microphoneSelection = .automatic
        appState.didChangeInputSelection()
        rebuildMenu()
    }

    @objc private func selectSystemDefaultMicrophone() {
        appState.settingsManager.microphoneSelection = .systemDefault
        appState.didChangeInputSelection()
        rebuildMenu()
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard let deviceID = sender.representedObject as? String else { return }
        appState.settingsManager.inputDeviceUID = deviceID
        appState.didChangeInputSelection()
        rebuildMenu()
    }

    @objc private func selectTranscriptionLanguage(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        appState.setActiveLanguage(code)
        rebuildMenu()
    }

    @objc private func openDictationLanguageSettings() {
        guard appState.settingsManager.onboardingCompleted else {
            appState.onboardingWindowController.show(appState: appState)
            return
        }
        appState.showPrimaryWindow(selectedTab: .dictation)
    }

    private func buildLanguageMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let active = appState.settingsManager.transcriptionLanguage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedActive = active.isEmpty ? "auto" : active
        let primed = appState.settingsManager.primedLanguages

        let autoItem = NSMenuItem(
            title: "Auto-detect",
            action: #selector(selectTranscriptionLanguage(_:)),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoItem.representedObject = "auto"
        autoItem.state = resolvedActive == "auto" ? .on : .off
        menu.addItem(autoItem)

        var listedCodes: [String] = primed
        if listedCodes.isEmpty {
            listedCodes = ["en"]
        }
        if resolvedActive != "auto", !listedCodes.contains(resolvedActive) {
            listedCodes.append(resolvedActive)
        }

        if !listedCodes.isEmpty {
            menu.addItem(.separator())
            for code in listedCodes {
                let item = NSMenuItem(
                    title: Self.menuLanguageTitle(for: code),
                    action: #selector(selectTranscriptionLanguage(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = code
                item.state = resolvedActive == code ? .on : .off
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let configureTitle = primed.count < 2 ? "Configure Primed Languages…" : "Language Settings…"
        let configureItem = NSMenuItem(
            title: configureTitle,
            action: #selector(openDictationLanguageSettings),
            keyEquivalent: ""
        )
        configureItem.target = self
        menu.addItem(configureItem)
        return menu
    }

    private static func menuLanguageBadge(for code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty || normalized == "auto" {
            return "Auto"
        }
        let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
        return base.uppercased()
    }

    private static func menuLanguageTitle(for code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty || normalized == "auto" {
            return "Auto-detect"
        }
        let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
        let name = Locale(identifier: "en_US_POSIX").localizedString(forLanguageCode: base)
            ?? Locale.current.localizedString(forLanguageCode: base)
            ?? base.uppercased()
        return "\(name) (\(base.uppercased()))"
    }

    private func buildDevDiagnosticsMenu() -> NSMenu {
        let submenu = NSMenu(title: "Dev Diagnostics")

        let verifyItem = NSMenuItem(
            title: "Verify Telemetry Pipeline",
            action: #selector(verifyDevTelemetryPipeline),
            keyEquivalent: ""
        )
        verifyItem.target = self
        submenu.addItem(verifyItem)

        let sentryExceptionItem = NSMenuItem(
            title: "Send Test Sentry Exception",
            action: #selector(sendDevTestSentryException),
            keyEquivalent: ""
        )
        sentryExceptionItem.target = self
        submenu.addItem(sentryExceptionItem)

        #if DEBUG
        let stallItem = NSMenuItem(
            title: "Simulate Main-Thread Stall (1.5s)",
            action: #selector(simulateDevMainThreadStall),
            keyEquivalent: ""
        )
        stallItem.target = self
        submenu.addItem(stallItem)

        let crashItem = NSMenuItem(
            title: "Trigger Test Crash (Fatal)…",
            action: #selector(triggerDevTestCrash),
            keyEquivalent: ""
        )
        crashItem.target = self
        submenu.addItem(crashItem)
        #endif

        submenu.addItem(.separator())

        let revealItem = NSMenuItem(
            title: "Reveal Local Telemetry Logs",
            action: #selector(revealLocalTelemetryLogs),
            keyEquivalent: ""
        )
        revealItem.target = self
        submenu.addItem(revealItem)

        return submenu
    }

    @objc private func openDevTestHarness() {
        devHarnessSupervisor.openDashboard()
    }

    @objc private func verifyDevTelemetryPipeline() {
        guard AppRuntime.appEnvironment == .development else { return }
        let settings = appState.settingsManager
        AnalyticsManager.shared.capture("dev_telemetry_self_test", properties: [
            "self_test": true,
            "source": "DevDiagnosticsMenu",
        ])
        AnalyticsManager.shared.flush()
        let sentrySent = SentryManager.shared.captureDevSelfTestEvent()
        LocalTelemetryMirror.shared.flush()

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Dev Telemetry Self-Test"
        alert.informativeText = """
        Environment: \(AppRuntime.appEnvironment.rawValue) (\(AppRuntime.bundleIdentifier))
        PostHog: \(AnalyticsManager.shared.isPostHogConfigured ? "configured" : "NOT configured") · host: \(AnalyticsManager.effectiveHost)
        PostHog ID: \(AnalyticsManager.shared.distinctId ?? "none")
        Sentry: \(SentryManager.shared.isSentryConfigured ? "configured" : "NOT configured") · self-test sent: \(sentrySent ? "yes" : "no")
        Sentry User: \(SentryManager.shared.diagnosticsUserID ?? "off")
        Extended Telemetry: \(settings.effectiveExtendedTelemetryEnabled ? "on" : "off")
        Local Mirror: \(LocalTelemetryMirror.shared.isEnabledForCurrentRuntime(hipaaMode: settings.hipaaMode) ? "on" : "off")
        Mirror Path: \(LocalTelemetryMirror.shared.directoryURL.path)
        """
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }

    @objc private func sendDevTestSentryException() {
        guard AppRuntime.appEnvironment == .development else { return }
        let sent = SentryManager.shared.captureDevSelfTestException()
        LocalTelemetryMirror.shared.flush()

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = sent ? "Test Sentry Exception Sent" : "Sentry Not Active"
        alert.informativeText = sent
            ? "Sent DevTelemetrySelfTestError to Sentry (\(AppRuntime.appEnvironment.sentryEnvironmentName)) and mirrored locally."
            : "Sentry is disabled or missing ResonantSentryDSN; mirrored locally if enabled."
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }

    @objc private func revealLocalTelemetryLogs() {
        guard AppRuntime.appEnvironment == .development else { return }
        let dir = LocalTelemetryMirror.shared.directoryURL
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        NSWorkspace.shared.open(dir)
    }

    #if DEBUG
    @objc private func simulateDevMainThreadStall() {
        guard AppRuntime.appEnvironment == .development else { return }
        Thread.sleep(forTimeInterval: 1.5)
    }

    @objc private func triggerDevTestCrash() {
        guard AppRuntime.appEnvironment == .development else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Trigger Fatal Test Crash?"
        alert.informativeText = "This will immediately crash Resonant Dev to test Sentry crash capture and macOS .ips reporting."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Crash Now")
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn {
            SentryManager.shared.triggerDevTestCrash()
        }
    }

    @objc private func showTestNotch() {
        appState.showTestNotch()
    }
    #endif

    // MARK: - Main menu & Dock visibility

    @discardableResult
    private func applyActivationPolicy(
        _ desiredPolicy: NSApplication.ActivationPolicy,
        preserveKeyWindow: Bool
    ) -> Bool {
        guard NSApp.activationPolicy() != desiredPolicy else { return false }
        let previouslyKeyWindow = preserveKeyWindow ? NSApp.keyWindow : nil
        let applied = NSApp.setActivationPolicy(desiredPolicy)
        guard applied else {
            Self.log.warning("Failed to apply activation policy desiredPolicy=\(desiredPolicy.rawValue, privacy: .public)")
            return false
        }
        appState.indicatorRouter?.handleActivationPolicyChange()
        if let previouslyKeyWindow, previouslyKeyWindow.isVisible {
            NSApp.activate()
            previouslyKeyWindow.makeKeyAndOrderFront(nil)
        }
        return true
    }

    /// Synchronizes the activation policy with Dock preferences and foreign full-screen
    /// Space visibility. Temporarily using `.accessory` while a foreign full-screen app
    /// is frontmost allows floating indicator panels to appear inside that Space without
    /// altering the user's Dock setting on regular desktop Spaces.
    private func syncActivationPolicyForFullScreen(repositionIfChanged: Bool, preserveKeyWindow: Bool, forceRefresh: Bool = false, repositionOnAsyncTransition: Bool = false) {
        fullScreenPolicyController.sync(repositionIfChanged: repositionIfChanged, preserveKeyWindow: preserveKeyWindow, forceRefresh: forceRefresh, repositionOnAsyncTransition: repositionOnAsyncTransition)
    }

    /// Set by ⌘Q: Resonant was put away to the menu bar and gave up its Dock
    /// icon. The next app window that comes forward brings the Dock icon back.
    private var isParkedInMenuBar = false
    private var windowKeyObserver: NSObjectProtocol?

    /// ⌘Q. Close every app window and become a menu-bar-only (accessory) app:
    /// no Dock icon, no app menu, and not listed in Force Quit. Dictation,
    /// meetings and the companion keep running. Quit from the menu bar icon
    /// (or ⌥⌘Q) to really quit.
    @objc func closeToMenuBar(_ sender: Any?) {
        // Mid-onboarding there is nothing to keep running yet.
        guard appState.settingsManager.onboardingCompleted else {
            NSApp.terminate(sender)
            return
        }
        FilePanelPresenter.shared.dismissActivePanels()
        for window in NSApp.windows where Self.isAppWindow(window) && window.isVisible {
            window.close()
        }
        isParkedInMenuBar = true
        fullScreenPolicyController.cancelPendingProbe()
        if NSApp.activationPolicy() != .accessory {
            if NSApp.setActivationPolicy(.accessory) {
                appState.indicatorRouter?.handleActivationPolicyChange()
            }
        }
        // Hand focus back to whatever you were using before Resonant. Not
        // `hide`: that would also hide the notch and the meeting companion.
        NSApp.deactivate()
        observeWindowsComingBackIfNeeded()
    }

    /// A real window (main, settings, onboarding, sign-in), not the notch,
    /// the meeting companion, a menu or a status item.
    private static func isAppWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.styleMask.contains(.titled) && window.level == .normal
    }

    private func observeWindowsComingBackIfNeeded() {
        guard windowKeyObserver == nil else { return }
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let window = note.object as? NSWindow
            Task { @MainActor in
                guard let self, self.isParkedInMenuBar,
                      let window, Self.isAppWindow(window) else { return }
                self.isParkedInMenuBar = false
                self.syncActivationPolicyForFullScreen(repositionIfChanged: false, preserveKeyWindow: true, forceRefresh: true)
            }
        }
    }

    private func installMainMenu() {
        let built = MainMenuBuilder.build(
            appName: "Resonant",
            actions: MainMenuBuilder.Actions(
                checkForUpdates: #selector(checkForUpdates),
                openSettings: #selector(openSettings),
                openSupport: #selector(openSupport),
                exportDiagnosticReport: #selector(exportDiagnosticReport),
                closeToMenuBar: #selector(closeToMenuBar(_:)),
                target: self,
                togglePinCirclePosition: #selector(toggleGlassCirclePositionPinnedFromMenu),
                resetCirclePosition: #selector(resetGlassCirclePositionFromMenu),
                resetPillPosition: #selector(resetPillPosition),
                togglePinIndicatorToThisScreen: #selector(togglePinIndicatorToThisScreen(_:))
            )
        )
        built.windowsMenu.delegate = self
        NSApp.mainMenu = built.mainMenu
        NSApp.windowsMenu = built.windowsMenu
        NSApp.helpMenu = built.helpMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates) {
            return updaterController?.updater.canCheckForUpdates ?? false
        }
        if menuItem.action == #selector(togglePinIndicatorToThisScreen(_:)) {
            let displays = currentDisplayMenuEntries()
            let shouldShow = displays.count > 1 || appState.settingsManager.pinnedDisplayId != nil
            let screen = (statusMenu != nil && menuItem.menu === statusMenu)
                ? currentMenuBarScreen()
                : activeWindowScreen()
            let displayID = screen.map { Int($0.displayID) }
            let matchedEntry = displayID.flatMap { id in displays.first { $0.id == id } }
            menuItem.isHidden = !shouldShow
            menuItem.representedObject = displayID
            menuItem.isEnabled = shouldShow && displayID != nil
            menuItem.state = (displayID != nil && appState.settingsManager.pinnedDisplayId == displayID) ? .on : .off
            if let matchedEntry {
                menuItem.badge = NSMenuItemBadge(string: Self.displayMenuLabel(for: matchedEntry, in: displays))
            } else {
                menuItem.badge = screen.map { NSMenuItemBadge(string: $0.localizedName) }
            }
            return menuItem.isEnabled
        }
        if menuItem.action == #selector(toggleGlassCirclePositionPinnedFromMenu) {
            let isCircle = appState.settingsManager.glassPillForm == .circle
            menuItem.isHidden = !isCircle
            menuItem.state = appState.settingsManager.glassCirclePositionPinned ? .on : .off
            return isCircle
        }
        if menuItem.action == #selector(resetGlassCirclePositionFromMenu) {
            let isCircle = appState.settingsManager.glassPillForm == .circle
            menuItem.isHidden = !isCircle
            return isCircle && !appState.settingsManager.isGlassCircleAtHome
        }
        if menuItem.action == #selector(resetPillPosition) {
            let isPill = appState.settingsManager.dictationIndicatorStyle == .bottomPill
                && appState.settingsManager.glassPillForm != .circle
            menuItem.isHidden = !isPill
            return isPill && !BottomPillGeometry.isDefaultPosition(appState.settingsManager.bottomPillPosition)
        }
        return true
    }

    @objc func exportDiagnosticReport() {
        let token = FilePanelPresenter.shared.beginPreparation(preferredWindow: nil)
        Task { @MainActor in
            let outcome = await SupportDiagnostics.exportReportInteractively(preparationToken: token)
            handleDiagnosticExportOutcome(outcome)
        }
    }

    @objc private func toggleDictationFromMenu() {
        Task {
            if appState.isRecording {
                await appState.endDictation()
            } else {
                await appState.startDictation()
            }
            rebuildMenu()
        }
    }

    private func presentInstallLocationWarningIfNeeded() -> Bool {
        guard !didPresentInstallLocationAlert,
              let issue = AppRuntime.installLocationIssue else {
            return true
        }

        didPresentInstallLocationAlert = true

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = issue.title
        alert.informativeText = issue.message
        alert.addButton(withTitle: "Move & Relaunch")
        alert.addButton(withTitle: "Reveal Current App")
        alert.addButton(withTitle: "Quit")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            installCurrentAppInApplicationsAndRelaunch()
        case .alertSecondButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        default:
            break
        }

        return false
    }

    private func installCurrentAppInApplicationsAndRelaunch() {
        let preferredDirectory = AppRuntime.preferredInstallApplicationsDirectory()
        let candidateDirectories: [URL] = if preferredDirectory.standardizedFileURL == AppRuntime.applicationsDirectoryURL.standardizedFileURL {
            [AppRuntime.applicationsDirectoryURL, AppRuntime.userApplicationsDirectoryURL]
        } else {
            [preferredDirectory]
        }

        var lastError: Error?
        var lastTargetDirectory = preferredDirectory
        var lastDestinationURL = AppRuntime.installedApplicationURL(in: preferredDirectory)

        for targetApplicationsURL in candidateDirectories {
            let destinationURL = AppRuntime.installedApplicationURL(in: targetApplicationsURL)
            lastTargetDirectory = targetApplicationsURL
            lastDestinationURL = destinationURL
            do {
                try installCurrentApp(into: targetApplicationsURL, destinationURL: destinationURL)
                return
            } catch {
                lastError = error
                Self.log.warning(
                    "Install into \(targetApplicationsURL.path, privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        if let lastError {
            presentInstallFailure(
                error: lastError,
                destinationURL: lastDestinationURL,
                applicationsDirectoryURL: lastTargetDirectory
            )
        }
    }

    private func installCurrentApp(into targetApplicationsURL: URL, destinationURL: URL) throws {
        let fileManager = FileManager.default
        let sourceURL = Bundle.main.bundleURL.standardizedFileURL
        let stagingURL = targetApplicationsURL
            .appendingPathComponent(".Resonant.app.installing-\(UUID().uuidString)", isDirectory: true)

        do {
            if !fileManager.fileExists(atPath: targetApplicationsURL.path) {
                try fileManager.createDirectory(at: targetApplicationsURL, withIntermediateDirectories: true)
            }
            terminateInstalledCopies(at: destinationURL)
            try? fileManager.removeItem(at: stagingURL)
            try runInstallTool("/usr/bin/ditto", arguments: [sourceURL.path, stagingURL.path])
            try runInstallTool("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagingURL.path])

            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: stagingURL, to: destinationURL)
            try runInstallTool("/usr/bin/open", arguments: ["-n", destinationURL.path])
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }

    private func terminateInstalledCopies(at destinationURL: URL) {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let destinationPath = destinationURL.standardizedFileURL.path
        let installedCopies = NSRunningApplication
            .runningApplications(withBundleIdentifier: AppRuntime.bundleIdentifier)
            .filter { runningApp in
                runningApp.processIdentifier != currentPID
                    && runningApp.bundleURL?.standardizedFileURL.path == destinationPath
            }

        guard !installedCopies.isEmpty else { return }

        installedCopies.forEach { $0.terminate() }
        for _ in 0..<30 {
            if installedCopies.allSatisfy({ $0.isTerminated }) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        installedCopies.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    private func runInstallTool(_ executablePath: String, arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "com.resonance.resonant.install",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey: "\(URL(fileURLWithPath: executablePath).lastPathComponent) failed with exit code \(process.terminationStatus)."
                ]
            )
        }
    }

    private func presentInstallFailure(
        error: Error,
        destinationURL: URL,
        applicationsDirectoryURL: URL = AppRuntime.applicationsDirectoryURL
    ) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Could Not Move Resonant"
        alert.informativeText = """
        Resonant could not install itself to \(destinationURL.path).

        \(error.localizedDescription)
        """
        alert.addButton(withTitle: "Open Applications")
        alert.addButton(withTitle: "Reveal Current App")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(applicationsDirectoryURL)
        default:
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
    }
}

@MainActor
extension AppDelegate: SPUUpdaterDelegate {
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannelPolicy.allowedChannels(betaTesterEnabled: appState.settingsManager.betaTesterEnabled)
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        captureUpdateEvent("update_found", item: item)
        refreshAvailableUpdateState(item)

        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        refreshAvailableUpdateState(nil)
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        refreshAvailableUpdateState(item, phase: .downloading)
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        captureUpdateEvent("update_downloaded", item: item)
        refreshAvailableUpdateState(item, phase: .preparingToInstall)
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        UpdateAbortTelemetry.shared.noteArchiveDownloadFailed()
        captureUpdateEvent("update_download_failed", item: item, error: error)
        refreshAvailableUpdateState(nil)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        // "No update found" also arrives here; it is a normal check outcome.
        // A failed appcast fetch is reported as a failed check, not an abort.
        guard let report = UpdateAbortTelemetry.shared.report(forAbort: error) else { return }
        appState.analyticsManager.capture(report.event, properties: report.properties)
    }

    func userDidCancelDownload(_ updater: SPUUpdater) {
        refreshAvailableUpdateState(nil)
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        // Only reached for silently downloaded updates, which
        // `syncAutomaticUpdateDownloads` limits to non-beta installs.
        pendingAutomaticUpdateInstall = immediateInstallationBlock
        refreshAvailableUpdateState(item, phase: .readyToRestart)
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        captureUpdateEvent("update_installing", item: nil)
        refreshAvailableUpdateState(nil)
    }

    private func captureUpdateEvent(_ event: String, item: SUAppcastItem?, error: Error? = nil) {
        var properties: [String: Any] = [:]
        if let item {
            properties["target_version"] = item.displayVersionString
            properties["target_build"] = item.versionString
        }
        if let error {
            let nsError = error as NSError
            properties["error_domain"] = nsError.domain
            properties["error_code"] = nsError.code
        }
        appState.analyticsManager.capture(event, properties: properties)
    }
}

@MainActor
extension AppDelegate: @preconcurrency SPUStandardUserDriverDelegate {
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        refreshAvailableUpdateState(update)

        if !state.userInitiated && !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        refreshAvailableUpdateState(nil, clearsSidebarCard: false)
    }

    func standardUserDriverWillFinishUpdateSession() {
        refreshAvailableUpdateState(nil, clearsSidebarCard: false)
    }
}
