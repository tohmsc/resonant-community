import AppKit
import CoreGraphics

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

            if targetPID != nil {
                return false
            }
        }

        return false
    }
}

@MainActor
final class MeetingScratchpadWindowController {

    private weak var companionState: MeetingCompanionState?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var deferredFullScreenRecheckTask: Task<Void, Never>?

    weak var appState: AppState?
    private lazy var webCompanion = WebMeetingCompanionController()

    private(set) var pendingStartDetected: (() -> Void)?
    private(set) var pendingDismissDetected: (() -> Void)?

    struct WebActions {
        var startRoomMode: (() -> Void)?
        var togglePause: () -> Void
        var addBookmark: () -> Void
        var selectMicrophone: (String?) -> Void
        var openAudioSettings: () -> Void
    }
    private(set) var webActions: WebActions?

    var isVisible: Bool { webCompanion.isVisible }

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

        guard let appState else { return }
        let mode: WebMeetingCompanionController.Mode = state.phase == .detecting ? .detect : (state.isExpanded ? .panel : .dock)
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
    }

    func setExpanded(_ expanded: Bool, animated: Bool = true, userInitiated: Bool = false) {
        if userInitiated {
            companionState?.applyUserExpandedChoice(expanded)
        } else {
            companionState?.isExpanded = expanded
        }
        let detecting = companionState?.phase == .detecting
        webCompanion.setMode(expanded ? .panel : (detecting ? .detect : .dock), animated: animated)
    }

    /// Re-applies the meeting indicator style to the edge tab (hidden while
    /// the notch carries a recording meeting). The panel and detect card stay.
    func refreshEdgeTabVisibility() {
        webCompanion.refreshTabVisibility()
    }

    func close() {
        removeFullScreenObservers()
        pendingStartDetected = nil
        pendingDismissDetected = nil
        webActions = nil
        webCompanion.close()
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
}
