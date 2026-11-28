import AppKit
import CoreGraphics
import SwiftUI

enum FullScreenFrontmostDetector {
    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
    ]

    /// True when a normal-layer app window fills the entire display bounds
    /// (covering the menu bar / dock area, as in macOS Full-Screen Spaces or
    /// borderless full-screen presentations/video).
    nonisolated static func isWindowFrameFullScreen(
        _ windowBounds: CGRect,
        screenFrame: CGRect
    ) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }
        let tolerance: CGFloat = 2
        return windowBounds.width >= screenFrame.width - tolerance
            && windowBounds.height >= screenFrame.height - tolerance
    }

    @MainActor
    static func isFullScreenAppOnTop(
        ownBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> Bool? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return false }

        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let ownPID = ProcessInfo.processInfo.processIdentifier

        // When the user clicks the floating companion panel itself, Resonant
        // becomes frontmost briefly; check whether the underlying space is
        // still full-screen rather than falsely expanding.
        let isOwnAppFrontmost = frontmostApp?.processIdentifier == ownPID
            || (ownBundleIdentifier != nil && frontmostApp?.bundleIdentifier == ownBundleIdentifier)

        let targetPID: pid_t?
        if isOwnAppFrontmost {
            targetPID = nil
        } else if let frontmostApp,
                  let bundleID = frontmostApp.bundleIdentifier,
                  !ignoredBundleIDs.contains(bundleID) {
            targetPID = frontmostApp.processIdentifier
        } else {
            targetPID = nil
        }

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        for entry in infoList {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0 else {
                continue
            }
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID else {
                continue
            }
            if let targetPID, pid != targetPID {
                continue
            }
            if let alpha = entry[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 100,
                  bounds.height > 100 else {
                continue
            }

            if screens.contains(where: { isWindowFrameFullScreen(bounds, screenFrame: $0.frame) }) {
                return true
            }

            // If we inspected the frontmost app's topmost normal window and it
            // isn't full screen, no need to scan lower windows behind it.
            if targetPID != nil {
                return false
            }
        }

        return false
    }
}

@MainActor
final class MeetingScratchpadWindowController {

    private enum Layout {
        static let expandedWidth: CGFloat = 420
        static let expandedMinHeight: CGFloat = 540
        static let collapsedPillWidth: CGFloat = 156
        static let collapsedPillHeight: CGFloat = 38
        static let collapsedShadowPad: CGFloat = 20
        static let collapsedWidth: CGFloat = collapsedPillWidth + collapsedShadowPad * 2
        static let collapsedHeight: CGFloat = collapsedPillHeight + collapsedShadowPad * 2
        static let toastWidth: CGFloat = 352
        static let toastHeight: CGFloat = 128
        static let edgeInset: CGFloat = 16
    }

    private var window: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private weak var companionState: MeetingCompanionState?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var deferredFullScreenRecheckTask: Task<Void, Never>?

    /// The floating companion in the new design. On by default and independent
    /// of the web main window, so it appears over any app whenever a meeting is
    /// detected or recording, like Granola. Opt out with
    /// `defaults write <suite> webMeetingCompanionDisabled -bool YES`.
    weak var appState: AppState?
    private lazy var webCompanion = WebMeetingCompanionController()
    private var usesWebCompanion: Bool { WebMeetingCompanion.isEnabled && appState != nil }

    /// Detection-prompt actions for the web UI's Record / Not now, so a
    /// detected meeting starts with its lifecycle context like the old panel.
    private(set) var pendingStartDetected: (() -> Void)?
    private(set) var pendingDismissDetected: (() -> Void)?

    /// The rest of the old panel's controls, for the web companion: Room Mode
    /// (mic only) on a detected meeting, pause/resume, bookmarks, and choosing
    /// the meeting microphone.
    struct WebActions {
        var startRoomMode: (() -> Void)?
        var togglePause: () -> Void
        var addBookmark: () -> Void
        var selectMicrophone: (String?) -> Void
        var openAudioSettings: () -> Void
    }
    private(set) var webActions: WebActions?

    var isVisible: Bool { usesWebCompanion ? webCompanion.isVisible : (window?.isVisible ?? false) }

    deinit {
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func show(
        state: MeetingCompanionState,
        manager: MeetingRecorderManager?,
        notepad: MeetingNotepad,
        onStop: @escaping () -> Void,
        onStartDetected: @escaping () -> Void = {},
        onStartRoomMode: @escaping () -> Void = {},
        onDismissDetected: @escaping () -> Void = {},
        onTogglePause: @escaping () -> Void = {},
        onAddBookmark: @escaping () -> Void = {},
        onUpdateTitle: @escaping (String) -> Void = { _ in },
        onSelectTemplate: @escaping (String) -> Void = { _ in },
        onOpenSavedMeeting: @escaping () -> Void = {},
        microphoneOptions: [AudioInputDevice] = [],
        selectedMicrophoneUID: String? = nil,
        onSelectMicrophone: @escaping (String?) -> Void = { _ in },
        onOpenAudioSettings: @escaping () -> Void = {},
        onClose: (() -> Void)? = nil
    ) {
        companionState = state
        if state.phase == .detecting {
            pendingStartDetected = onStartDetected
            pendingDismissDetected = onDismissDetected
        } else {
            pendingStartDetected = nil
            pendingDismissDetected = nil
        }

        let resolvedOnClose: () -> Void = onClose ?? { [weak self] in self?.close() }
        webActions = WebActions(
            startRoomMode: state.phase == .detecting ? onStartRoomMode : nil,
            togglePause: onTogglePause,
            addBookmark: onAddBookmark,
            selectMicrophone: onSelectMicrophone,
            openAudioSettings: onOpenAudioSettings
        )
        installFullScreenObserversIfNeeded()
        if let isFullScreen = FullScreenFrontmostDetector.isFullScreenAppOnTop() {
            _ = state.applyFullScreenState(isFullScreen)
        }

        if usesWebCompanion, let appState {
            let mode: WebMeetingCompanionController.Mode = state.phase == .detecting ? .detect : (state.isExpanded ? .panel : .dock)
            // While capturing, "close" docks the panel to its edge tab instead of
            // hiding the companion, so the recording stays visible and stoppable.
            // Reads appState through weak self: this closure is stored on the
            // companion's bridge and must not keep AppState alive.
            let webOnClose: () -> Void = { [weak self] in
                guard let self else { return }
                let phase = self.companionState?.phase
                if phase == .recording || phase == .starting || self.appState?.meetingRecorderManager?.isRecording == true {
                    self.setExpanded(false, userInitiated: true)
                } else {
                    resolvedOnClose()
                }
            }
            webCompanion.show(
                appState: appState,
                mode: mode,
                onClose: webOnClose,
                onUserExpandedChoice: { [weak self] expanded in
                    self?.companionState?.applyUserExpandedChoice(expanded)
                }
            )
            return
        }
        let view = MeetingCompanionPanelView(
            state: state,
            manager: manager,
            notepad: notepad,
            onStop: onStop,
            onExpand: { [weak self] in self?.setExpanded(true, userInitiated: true) },
            onCollapse: { [weak self] in self?.setExpanded(false, userInitiated: true) },
            onClose: resolvedOnClose,
            onStartDetected: onStartDetected,
            onStartRoomMode: onStartRoomMode,
            onDismissDetected: onDismissDetected,
            onTogglePause: onTogglePause,
            onAddBookmark: onAddBookmark,
            onUpdateTitle: onUpdateTitle,
            onSelectTemplate: onSelectTemplate,
            onOpenSavedMeeting: onOpenSavedMeeting,
            microphoneOptions: microphoneOptions,
            selectedMicrophoneUID: selectedMicrophoneUID,
            onSelectMicrophone: onSelectMicrophone,
            onOpenAudioSettings: onOpenAudioSettings
        )

        if window == nil {
            let panel = MeetingCompanionPanel(
                contentRect: frame(expanded: state.isExpanded),
                styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
                backing: .buffered,
                defer: false
            )
            panel.title = "Meeting Companion"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = false
            panel.worksWhenModal = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.minSize = CGSize(width: Layout.collapsedWidth, height: Layout.collapsedHeight)
            panel.maxSize = CGSize(width: Layout.expandedWidth, height: NSScreen.main?.visibleFrame.height ?? 900)
            panel.level = .floating
            panel.animationBehavior = .utilityWindow
            panel.isMovableByWindowBackground = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            // The SwiftUI sidebar and collapsed pill draw their own shaped shadows.
            // AppKit's panel shadow is rectangular for this transparent borderless
            // window, which shows up as a faint grey line behind the collapsed pill.
            panel.hasShadow = false
            panel.sharingType = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.setFrameAutosaveName("MeetingCompanionPanel")

            let hostingView = NSHostingView(rootView: AnyView(view))
            hostingView.sizingOptions = []
            hostingView.wantsLayer = true
            hostingView.layer?.backgroundColor = NSColor.clear.cgColor
            hostingView.layer?.isOpaque = false
            panel.contentView = hostingView
            self.hostingView = hostingView
            window = panel
        } else {
            hostingView?.rootView = AnyView(view)
        }

        setExpanded(state.isExpanded, animated: false)
        window?.orderFrontRegardless()
    }

    func setExpanded(_ expanded: Bool, animated: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            companionState?.applyUserExpandedChoice(expanded)
        } else {
            companionState?.isExpanded = expanded
        }
        if usesWebCompanion {
            let detecting = companionState?.phase == .detecting
            webCompanion.setMode(expanded ? .panel : (detecting ? .detect : .dock), animated: animated)
            return
        }
        guard let window else { return }
        window.setFrame(frame(expanded: expanded), display: true, animate: animated)
    }

    func close() {
        removeFullScreenObservers()
        pendingStartDetected = nil
        pendingDismissDetected = nil
        webActions = nil
        webCompanion.close()
        window?.orderOut(nil)
        hostingView?.rootView = AnyView(EmptyView())
        companionState?.hide()
    }

    private func installFullScreenObserversIfNeeded() {
        guard workspaceObservers.isEmpty && appObservers.isEmpty else { return }

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let spaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleFullScreenEnvironmentChanged(scheduleFollowUp: true)
            }
        }
        let appObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleFullScreenEnvironmentChanged(scheduleFollowUp: false)
            }
        }
        workspaceObservers = [spaceObserver, appObserver]

        let screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleFullScreenEnvironmentChanged(scheduleFollowUp: false)
            }
        }
        appObservers = [screenObserver]
    }

    private func removeFullScreenObservers() {
        deferredFullScreenRecheckTask?.cancel()
        deferredFullScreenRecheckTask = nil
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        appObservers.removeAll()
    }

    private func handleFullScreenEnvironmentChanged(scheduleFollowUp: Bool) {
        evaluateFullScreenAutoCollapse(animated: true)
        guard scheduleFollowUp else { return }

        deferredFullScreenRecheckTask?.cancel()
        deferredFullScreenRecheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            self?.evaluateFullScreenAutoCollapse(animated: true)
        }
    }

    private func evaluateFullScreenAutoCollapse(animated: Bool) {
        guard isVisible,
              let state = companionState,
              let isFullScreen = FullScreenFrontmostDetector.isFullScreenAppOnTop() else {
            return
        }

        if state.applyFullScreenState(isFullScreen) {
            setExpanded(state.isExpanded, animated: animated, userInitiated: false)
        }
    }

    private final class MeetingCompanionPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private func frame(expanded: Bool) -> NSRect {
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        if expanded {
            let width = min(Layout.expandedWidth, max(340, screenFrame.width - 2 * Layout.edgeInset))
            let height = max(Layout.expandedMinHeight, screenFrame.height - 2 * Layout.edgeInset)
            return NSRect(
                x: screenFrame.maxX - width - Layout.edgeInset,
                y: screenFrame.minY + Layout.edgeInset,
                width: width,
                height: min(height, screenFrame.height - 2 * Layout.edgeInset)
            )
        }

        if companionState?.phase == .detecting {
            return NSRect(
                x: screenFrame.maxX - Layout.toastWidth - Layout.edgeInset,
                y: screenFrame.maxY - Layout.toastHeight - Layout.edgeInset,
                width: Layout.toastWidth,
                height: Layout.toastHeight
            )
        }

        // Pill sits flush near the right edge without hugging past screen bounds.
        return NSRect(
            x: screenFrame.maxX - Layout.collapsedWidth + Layout.collapsedShadowPad - Layout.edgeInset,
            y: screenFrame.midY - Layout.collapsedHeight / 2,
            width: Layout.collapsedWidth,
            height: Layout.collapsedHeight
        )
    }
}
