import AppKit
import Foundation

/// Outcome of presenting an async `NSSavePanel` / `NSOpenPanel`.
enum FilePanelOutcome: Equatable, Sendable {
    case selected(URL)
    case cancelled
    case alreadyPresenting
    case failed(String)
}

/// Abstraction over `NSSavePanel` / `NSOpenPanel` async presentation so file pickers
/// never run synchronous modal loops (`runModal()`) on `@MainActor`.
@MainActor
protocol AsyncFilePanel: AnyObject {
    var selectedURL: URL? { get }
    func beginSheet(
        for window: NSWindow,
        completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    )
    func beginModeless(
        completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    )
    func focusActivePanel()
    func cancelActivePanel(for hostWindow: NSWindow?)
}

extension NSSavePanel: AsyncFilePanel {
    var selectedURL: URL? { url }

    func beginSheet(
        for window: NSWindow,
        completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        beginSheetModal(for: window) { response in
            if Thread.isMainThread {
                MainActor.assumeIsolated { completionHandler(response) }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { completionHandler(response) }
                }
            }
        }
    }

    func beginModeless(
        completionHandler: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        begin { response in
            if Thread.isMainThread {
                MainActor.assumeIsolated { completionHandler(response) }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { completionHandler(response) }
                }
            }
        }
    }

    func focusActivePanel() {
        makeKeyAndOrderFront(nil)
    }

    func cancelActivePanel(for hostWindow: NSWindow?) {
        if let hostWindow, hostWindow.attachedSheet === self {
            hostWindow.endSheet(self, returnCode: .cancel)
        } else {
            cancel(nil)
        }
    }
}

/// Modeless warning dialog used when no eligible app window is open to host an `NSAlert` sheet,
/// avoiding synchronous `alert.runModal()` loops that starve `DispatchQueue.main` / `@MainActor`.
@MainActor
private final class NonBlockingAlertPanel: NSPanel {
    override func cancelOperation(_ sender: Any?) {
        close()
    }

    static func make(title: String, message: String) -> NonBlockingAlertPanel {
        let panel = NonBlockingAlertPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 156),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.level = .floating

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 156))
        let iconView = NSImageView(frame: NSRect(x: 20, y: 84, width: 48, height: 48))
        iconView.image = NSImage(named: NSImage.cautionName)
        content.addSubview(iconView)

        let titleField = NSTextField(labelWithString: title)
        titleField.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        titleField.frame = NSRect(x: 82, y: 112, width: 318, height: 20)
        content.addSubview(titleField)

        let messageField = NSTextField(wrappingLabelWithString: message)
        messageField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        messageField.frame = NSRect(x: 82, y: 54, width: 318, height: 52)
        content.addSubview(messageField)

        let okButton = NSButton(title: "OK", target: panel, action: #selector(NSWindow.performClose(_:)))
        okButton.bezelStyle = .rounded
        okButton.keyEquivalent = "\r"
        okButton.frame = NSRect(x: 320, y: 14, width: 80, height: 32)
        content.addSubview(okButton)

        panel.contentView = content
        panel.center()
        return panel
    }
}

/// Presents `NSSavePanel` / `NSOpenPanel` asynchronously without blocking `@MainActor`
/// or `DispatchQueue.main`.
///
/// Using synchronous modal loops spins `NSModalPanelRunLoopMode` on the main thread,
/// starving `@MainActor` tasks and triggering Sentry `App Hanging` reports (`APPLE-IOS-147`)
/// whenever a user spends more than 2 seconds in a file dialog.
@MainActor
final class FilePanelPresenter {
    static let shared = FilePanelPresenter()
    static let busyErrorDescription = "Another file dialog is already open. Finish or close it first."
    static let panelFailedErrorDescription = "Could not open the file dialog."

    struct SheetHostDescriptor: Equatable, Sendable {
        let isVisible: Bool
        let isMiniaturized: Bool
        let isOnActiveSpace: Bool
        let hasAttachedSheet: Bool
        let isPanel: Bool
        let isTitled: Bool
        let isNormalLevel: Bool

        @MainActor
        init(window: NSWindow) {
            self.isVisible = window.isVisible
            self.isMiniaturized = window.isMiniaturized
            self.isOnActiveSpace = window.isOnActiveSpace
            self.hasAttachedSheet = window.attachedSheet != nil
            self.isPanel = window is NSPanel
            self.isTitled = window.styleMask.contains(.titled)
            self.isNormalLevel = window.level == .normal
        }

        init(
            isVisible: Bool,
            isMiniaturized: Bool = false,
            isOnActiveSpace: Bool = true,
            hasAttachedSheet: Bool = false,
            isPanel: Bool = false,
            isTitled: Bool = true,
            isNormalLevel: Bool = true
        ) {
            self.isVisible = isVisible
            self.isMiniaturized = isMiniaturized
            self.isOnActiveSpace = isOnActiveSpace
            self.hasAttachedSheet = hasAttachedSheet
            self.isPanel = isPanel
            self.isTitled = isTitled
            self.isNormalLevel = isNormalLevel
        }

        var isEligible: Bool {
            isVisible
                && !isMiniaturized
                && isOnActiveSpace
                && !hasAttachedSheet
                && !isPanel
                && isTitled
                && isNormalLevel
        }
    }

    @MainActor
    private final class ActiveSession {
        let id = UUID()
        var panel: (any AsyncFilePanel)?
        weak var hostWindow: NSWindow?
        var hostWindowCloseObserver: NSObjectProtocol?
        var continuation: CheckedContinuation<FilePanelOutcome, Never>?
        var didStartPresentation = false
        var cancelHandler: (@MainActor () -> Void)?

        init(panel: any AsyncFilePanel) {
            self.panel = panel
        }
    }

    private var activeSession: ActiveSession?
    private weak var activePreparationToken: PreparationToken?
    private var modelessAlertPanels: [ObjectIdentifier: (panel: NSWindow, observer: NSObjectProtocol)] = [:]
    private(set) var dismissalGeneration: UInt64 = 0
    private let sheetHostEligibility: @MainActor (NSWindow) -> Bool
    private let fallbackWindows: @MainActor () -> [NSWindow]
    private let activateApp: @MainActor () -> Void
    private let bringHostWindowFront: @MainActor (NSWindow) -> Void
    private let notificationCenter: NotificationCenter
    private let presentAlertSheet: @MainActor (NSAlert, NSWindow) -> Void
    private let presentModelessAlert: (@MainActor (String, String) -> Void)?

    init(
        sheetHostEligibility: @escaping @MainActor (NSWindow) -> Bool = { SheetHostDescriptor(window: $0).isEligible },
        fallbackWindows: @escaping @MainActor () -> [NSWindow] = { [NSApp?.keyWindow, NSApp?.mainWindow].compactMap { $0 } },
        activateApp: @escaping @MainActor () -> Void = { NSApp?.activate() },
        bringHostWindowFront: @escaping @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) },
        notificationCenter: NotificationCenter = .default,
        presentAlertSheet: @escaping @MainActor (NSAlert, NSWindow) -> Void = { alert, window in
            alert.beginSheetModal(for: window) { _ in }
        },
        presentModelessAlert: (@MainActor (String, String) -> Void)? = nil
    ) {
        self.sheetHostEligibility = sheetHostEligibility
        self.fallbackWindows = fallbackWindows
        self.activateApp = activateApp
        self.bringHostWindowFront = bringHostWindowFront
        self.notificationCenter = notificationCenter
        self.presentAlertSheet = presentAlertSheet
        self.presentModelessAlert = presentModelessAlert
    }

    var isPresenting: Bool { activeSession != nil }
    var openModelessAlertCount: Int { modelessAlertPanels.count }

    /// Cancels any active file panel, invalidates in-flight pre-presentation work
    /// (such as diagnostic log collection), and closes any modeless failure alert panels
    /// (called when Resonant closes its windows to park in the menu bar via ⌘Q).
    func dismissActivePanels() {
        dismissalGeneration &+= 1
        activePreparationToken = nil
        activeSession?.cancelHandler?()
        let openAlerts = Array(modelessAlertPanels.values)
        modelessAlertPanels.removeAll()
        for entry in openAlerts {
            notificationCenter.removeObserver(entry.observer)
            entry.panel.close()
        }
    }

    enum PreparationResult<T> {
        case ready(T)
        case cancelled
        case alreadyPresenting
    }

    /// Lifecycle token captured synchronously when a user initiates an async action
    /// (such as Help → Export Diagnostic Report) before spawning a deferred `Task`.
    /// Serializes pre-presentation work against active panels/preparations and observes
    /// `NSWindow.willCloseNotification` on the requesting app window even if that window
    /// is temporarily ineligible to host a sheet (e.g. miniaturized or displaying a sheet).
    @MainActor
    final class PreparationToken {
        fileprivate let startGeneration: UInt64
        fileprivate let rejectedWhilePanelOpen: Bool
        fileprivate var hostClosed = false
        fileprivate var onHostClosed: (@MainActor () -> Void)?
        private let center: NotificationCenter
        private var observer: NSObjectProtocol?

        fileprivate init(
            startGeneration: UInt64,
            anchorWindow: NSWindow?,
            rejectedWhilePanelOpen: Bool,
            notificationCenter: NotificationCenter
        ) {
            self.startGeneration = startGeneration
            self.rejectedWhilePanelOpen = rejectedWhilePanelOpen
            self.center = notificationCenter
            if let anchorWindow {
                self.observer = notificationCenter.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: anchorWindow,
                    queue: nil
                ) { [weak self] _ in
                    let markClosed: @MainActor () -> Void = {
                        guard let self else { return }
                        self.hostClosed = true
                        let callback = self.onHostClosed
                        self.onHostClosed = nil
                        callback?()
                    }
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { markClosed() }
                    } else {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { markClosed() }
                        }
                    }
                }
            }
        }

        func finish() {
            onHostClosed = nil
            if let observer {
                center.removeObserver(observer)
                self.observer = nil
            }
        }

        deinit {
            if let observer {
                center.removeObserver(observer)
            }
        }
    }

    func beginPreparation(preferredWindow: NSWindow? = nil) -> PreparationToken {
        if activeSession != nil {
            return PreparationToken(
                startGeneration: dismissalGeneration,
                anchorWindow: nil,
                rejectedWhilePanelOpen: true,
                notificationCenter: notificationCenter
            )
        }
        if activePreparationToken != nil {
            return PreparationToken(
                startGeneration: dismissalGeneration,
                anchorWindow: nil,
                rejectedWhilePanelOpen: false,
                notificationCenter: notificationCenter
            )
        }
        let anchorWindow = preferredWindow ?? fallbackWindows().first {
            !($0 is NSPanel) && $0.styleMask.contains(.titled) && $0.level == .normal
        }
        let token = PreparationToken(
            startGeneration: dismissalGeneration,
            anchorWindow: anchorWindow,
            rejectedWhilePanelOpen: false,
            notificationCenter: notificationCenter
        )
        activePreparationToken = token
        token.onHostClosed = { [weak self, weak token] in
            if let token, self?.activePreparationToken === token {
                self?.activePreparationToken = nil
            }
        }
        return token
    }

    /// Runs asynchronous preparation work (such as diagnostic log collection) before opening
    /// a file panel, returning `.alreadyPresenting` immediately (without running `work`) if
    /// another file panel is already open, or `.cancelled` if another preparation is already
    /// in flight, the task is cancelled, `dismissActivePanels()` runs (⌘Q), the requesting
    /// app window closes (⌘W / close button), or another panel opens before `work` finishes.
    func runBeforePresentation<T>(
        preferredWindow: NSWindow? = nil,
        token existingToken: PreparationToken? = nil,
        work: @MainActor () async -> T
    ) async -> PreparationResult<T> {
        let token = existingToken ?? beginPreparation(preferredWindow: preferredWindow)
        defer {
            if activePreparationToken === token {
                activePreparationToken = nil
            }
            token.finish()
        }
        guard !Task.isCancelled, !token.hostClosed, dismissalGeneration == token.startGeneration else {
            return .cancelled
        }
        if let existing = activeSession {
            activateApp()
            existing.panel?.focusActivePanel()
            return .alreadyPresenting
        }
        if token.rejectedWhilePanelOpen {
            return .alreadyPresenting
        }
        guard activePreparationToken === token else {
            return .cancelled
        }
        let value = await work()
        guard !Task.isCancelled, !token.hostClosed, dismissalGeneration == token.startGeneration,
              activePreparationToken === token, activeSession == nil else {
            return .cancelled
        }
        return .ready(value)
    }

    func resolveSheetHost(preferred: NSWindow?) -> NSWindow? {
        if let preferred {
            return sheetHostEligibility(preferred) ? preferred : nil
        }
        return fallbackWindows().first { sheetHostEligibility($0) }
    }

    /// Presents a warning alert without blocking `@MainActor` / `DispatchQueue.main`:
    /// attaches an async `NSAlert` sheet when an eligible window is visible, or shows a
    /// modeless panel when Resonant has no open windows (menu-bar mode).
    func presentFailureAlert(title: String, message: String, preferredWindow: NSWindow? = nil) {
        activateApp()
        if let hostWindow = resolveSheetHost(preferred: preferredWindow) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = message
            bringHostWindowFront(hostWindow)
            presentAlertSheet(alert, hostWindow)
            return
        }
        if let presentModelessAlert {
            presentModelessAlert(title, message)
            return
        }
        let panel = NonBlockingAlertPanel.make(title: title, message: message)
        let key = ObjectIdentifier(panel)
        let center = notificationCenter
        let observer = center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: panel,
            queue: nil
        ) { [weak self] _ in
            let cleanup: @MainActor () -> Void = {
                if let entry = self?.modelessAlertPanels.removeValue(forKey: key) {
                    center.removeObserver(entry.observer)
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { cleanup() }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { cleanup() }
                }
            }
        }
        modelessAlertPanels[key] = (panel, observer)
        panel.makeKeyAndOrderFront(nil)
    }

    func presentOutcome(
        _ panel: any AsyncFilePanel,
        preferredWindow: NSWindow? = nil
    ) async -> FilePanelOutcome {
        guard !Task.isCancelled else { return .cancelled }
        if let existing = activeSession {
            activateApp()
            existing.panel?.focusActivePanel()
            return .alreadyPresenting
        }

        let session = ActiveSession(panel: panel)
        activeSession = session
        activePreparationToken = nil
        let center = notificationCenter

        let finish: @MainActor (FilePanelOutcome) -> Void = { [weak self] outcome in
            guard let continuation = session.continuation else { return }
            session.continuation = nil
            if let observer = session.hostWindowCloseObserver {
                center.removeObserver(observer)
                session.hostWindowCloseObserver = nil
            }
            session.panel = nil
            session.hostWindow = nil
            session.cancelHandler = nil
            if self?.activeSession?.id == session.id {
                self?.activeSession = nil
            }
            continuation.resume(returning: outcome)
        }

        let cancelSession: @MainActor () -> Void = {
            guard session.continuation != nil else { return }
            let activePanel = session.panel
            let hostWindow = session.hostWindow
            let started = session.didStartPresentation
            finish(.cancelled)
            if started {
                activePanel?.cancelActivePanel(for: hostWindow)
            }
        }
        session.cancelHandler = cancelSession

        let completeFromPanel: @MainActor (NSApplication.ModalResponse) -> Void = { response in
            switch response {
            case .OK:
                if let url = session.panel?.selectedURL {
                    finish(.selected(url))
                } else {
                    finish(.failed(Self.panelFailedErrorDescription))
                }
            case .cancel:
                finish(.cancelled)
            default:
                finish(.failed(Self.panelFailedErrorDescription))
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                session.continuation = continuation
                if Task.isCancelled {
                    finish(.cancelled)
                    return
                }

                session.didStartPresentation = true
                activateApp()
                if let hostWindow = resolveSheetHost(preferred: preferredWindow) {
                    session.hostWindow = hostWindow
                    // AppKit does not invoke beginSheetModal's completion handler when the
                    // parent window closes programmatically (e.g. ⌘Q closeToMenuBar).
                    session.hostWindowCloseObserver = center.addObserver(
                        forName: NSWindow.willCloseNotification,
                        object: hostWindow,
                        queue: nil
                    ) { _ in
                        if Thread.isMainThread {
                            MainActor.assumeIsolated { cancelSession() }
                        } else {
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated { cancelSession() }
                            }
                        }
                    }
                    bringHostWindowFront(hostWindow)
                    panel.beginSheet(for: hostWindow) { response in
                        completeFromPanel(response)
                    }
                } else {
                    panel.beginModeless { response in
                        completeFromPanel(response)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                cancelSession()
            }
        }
    }

    static func presentShared(_ panel: NSSavePanel) async -> FilePanelOutcome {
        await shared.presentOutcome(panel, preferredWindow: nil)
    }
}

extension WebUIBridge {
    func presentFilePanelOutcome(_ panel: NSSavePanel) async -> FilePanelOutcome {
        if let presentFilePanelHandler {
            return await presentFilePanelHandler(panel, webView?.window)
        }
        return await FilePanelPresenter.shared.presentOutcome(panel, preferredWindow: webView?.window)
    }

    static func unwrapFilePanelOutcome(_ outcome: FilePanelOutcome) throws -> URL? {
        switch outcome {
        case .selected(let url):
            return url
        case .cancelled:
            return nil
        case .alreadyPresenting:
            throw BridgeError(errorDescription: FilePanelPresenter.busyErrorDescription)
        case .failed(let message):
            throw BridgeError(errorDescription: message)
        }
    }

    func presentFilePanel(_ panel: NSSavePanel) async throws -> URL? {
        try Self.unwrapFilePanelOutcome(await presentFilePanelOutcome(panel))
    }

    func exportDiagnostics(appState: AppState) async throws -> OK {
        let wasVisible = lifecycle.isVisible
        let receiptGeneration = lifecycle.observationGeneration
        let outcome = await SupportDiagnostics.exportReportInteractively(
            preferredWindow: webView?.window,
            presentPanel: { [weak self] panel in
                guard let self, !self.lifecycle.isTornDown,
                      (!wasVisible || self.lifecycle.isCurrent(generation: receiptGeneration)) else {
                    return .cancelled
                }
                return await self.presentFilePanelOutcome(panel)
            }
        )
        switch outcome {
        case .saved(let url):
            appState.analyticsManager.capture("support_diagnostics_exported", properties: [
                "surface": "settings_web",
            ])
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return OK(ok: true)
        case .cancelled:
            return OK(ok: false)
        case .alreadyPresenting:
            throw BridgeError(errorDescription: FilePanelPresenter.busyErrorDescription)
        case .failed(let message):
            throw BridgeError(errorDescription: message)
        }
    }
}

extension SupportDiagnostics {
    /// Presents a native `NSSavePanel` asynchronously and writes the diagnostic report to the
    /// user-chosen path with `0o600` permissions.
    static func exportReportInteractively(
        windowMinutes: Int = 30,
        preferredWindow: NSWindow? = nil,
        presenter: FilePanelPresenter? = nil,
        preparationToken: FilePanelPresenter.PreparationToken? = nil,
        collect: (@MainActor (Int) async -> DiagnosticReport)? = nil,
        presentPanel: @MainActor (NSSavePanel) async -> FilePanelOutcome = FilePanelPresenter.presentShared
    ) async -> ExportOutcome {
        let activePresenter = presenter ?? FilePanelPresenter.shared
        let report: DiagnosticReport
        switch await activePresenter.runBeforePresentation(
            preferredWindow: preferredWindow,
            token: preparationToken,
            work: {
                if let collect { return await collect(windowMinutes) }
                return await collectReport(windowMinutes: windowMinutes)
            }
        ) {
        case .ready(let collected):
            report = collected
        case .cancelled:
            return .cancelled
        case .alreadyPresenting:
            return .alreadyPresenting
        }
        let panel = NSSavePanel()
        panel.title = "Export Diagnostic Report"
        panel.message = "Save sanitized Resonant diagnostics and recent logs to attach to a support request."
        panel.prompt = "Export"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = defaultExportFilename(at: report.generatedAt)

        return finalizeInteractiveExport(await presentPanel(panel)) { destinationURL in
            try writeReport(report, to: destinationURL)
        }
    }

    static func finalizeInteractiveExport(
        _ outcome: FilePanelOutcome,
        write: (URL) throws -> Void
    ) -> ExportOutcome {
        switch outcome {
        case .selected(let url):
            do {
                try write(url)
                return .saved(url)
            } catch {
                return .failed(error.localizedDescription)
            }
        case .cancelled:
            return .cancelled
        case .alreadyPresenting:
            return .alreadyPresenting
        case .failed(let message):
            return .failed(message)
        }
    }
}

extension AppDelegate {
    func handleDiagnosticExportOutcome(_ outcome: SupportDiagnostics.ExportOutcome) {
        switch outcome {
        case .saved(let url):
            appState.analyticsManager.capture("support_diagnostics_exported", properties: [
                "surface": "help_menu",
            ])
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .cancelled:
            break
        case .alreadyPresenting:
            FilePanelPresenter.shared.presentFailureAlert(
                title: "Could Not Export Diagnostic Report",
                message: FilePanelPresenter.busyErrorDescription
            )
        case .failed(let message):
            FilePanelPresenter.shared.presentFailureAlert(
                title: "Could Not Export Diagnostic Report",
                message: message
            )
        }
    }
}
