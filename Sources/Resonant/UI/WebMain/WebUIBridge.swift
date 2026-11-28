import AppKit
import Foundation
import Observation
import WebKit

/// Answers `window.webkit.messageHandlers.resonant.postMessage({method, params})`
/// with a JSON string, and pushes events (`feed.changed`, `meeting.changed`, …)
/// through `window.__resonantPush`.
///
/// One bridge serves one surface. Its lifecycle (what it observes, which
/// level timers run, when it is finished) is decided by a pure
/// `WebSurfaceLifecycleStateMachine`; the host window reports visibility with
/// `setVisible(_:)` and ends it with `tearDown()`. The bridge holds `AppState`
/// weakly and is registered with WebKit through a
/// `WeakScriptMessageHandlerProxy`, so neither keeps the other alive.
@MainActor
final class WebUIBridge: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {

    /// Which window this bridge serves; each only answers the methods it needs.
    typealias Surface = WebSurfaceLifecycleStateMachine.Surface

    struct BridgeError: LocalizedError, Equatable, Sendable {
        let errorDescription: String?
    }

    private(set) weak var appState: AppState?
    weak var webView: WKWebView?
    let surface: Surface
    private(set) var lifecycle: WebSurfaceLifecycleStateMachine

    var openLegacyTab: ((SettingsTab) -> Void)?
    /// Floating companion only: "dock" | "dock-open" | "detect" | "panel" | "close".
    var onCompanionMode: ((String) -> Void)?
    /// Called when the page reports `app.ready` (its push listeners are
    /// installed), so the host can replay state the page may have missed.
    var onReady: (() -> Void)?

    /// The in-flight sign-in, so closing the window or "Cancel" stops it.
    /// `nonisolated(unsafe)`: only set on the main actor; `deinit` (nonisolated)
    /// may still cancel it, and `Task.cancel()` is thread-safe.
    nonisolated(unsafe) var authAttempt: Task<AuthResult, Error>?

    /// Installed app icons by bundle id (`nil` = not installed), for `icons.native`.
    var iconCache: [String: String?] = [:]

    // Mutated only on the main actor; read by the nonisolated `deinit` to
    // invalidate timers and remove observers if the bridge is released
    // without `tearDown()`.
    nonisolated(unsafe) private(set) var micLevelTimer: Timer?
    nonisolated(unsafe) private(set) var meetingLevelTimer: Timer?
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []

    init(appState: AppState?, surface: Surface) {
        self.appState = appState
        self.surface = surface
        self.lifecycle = WebSurfaceLifecycleStateMachine(surface: surface)
        super.init()
    }

    deinit {
        WebHostTeardown.invalidate([micLevelTimer, meetingLevelTimer].compactMap { $0 })
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        authAttempt?.cancel()
    }

    /// The app state for a request, or a bridge error once it is gone.
    func requireAppState() throws -> AppState {
        guard let appState else { throw BridgeError(errorDescription: "App state unavailable") }
        return appState
    }

    // MARK: Requests

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard !lifecycle.isTornDown else {
            replyHandler(nil, WeakScriptMessageHandlerProxy.unavailableMessage)
            return
        }
        guard message.frameInfo.isMainFrame, WebMainWindow.isTrustedPage(message.frameInfo.request.url) else {
            replyHandler(nil, "Untrusted page")
            return
        }
        receiveScriptMessage(body: message.body, replyHandler: replyHandler)
    }

    /// Validates a request body from a trusted page (method, surface, params
    /// envelope) and queues it. Split from `userContentController` so tests
    /// can drive it without a real `WKScriptMessage`.
    func receiveScriptMessage(
        body rawBody: Any,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard let body = rawBody as? [String: Any], let method = body["method"] as? String else {
            replyHandler(nil, "Malformed request")
            return
        }
        guard let rpc = RPCMethod(rawValue: method), surface.allows(rpc) else {
            replyHandler(nil, "Unknown method \(method)")
            return
        }
        let params: [String: Any]
        do {
            params = try BridgeParams.extractParams(from: body)
        } catch {
            replyHandler(nil, error.localizedDescription)
            return
        }
        enqueueScriptRPC(rpc, params: params, replyHandler: replyHandler)
    }

    /// Runs a page request on a later main-actor turn and always replies.
    ///
    /// Requests that start a sign-in attempt must still belong to the window
    /// they came from: the surface's visible generation is captured on
    /// receipt, and the request is dropped if the window closed (or closed and
    /// reopened) before it runs, so an attempt queued just before
    /// `.authWindowClosedWhileUnauthenticated` can't start afterwards. Every
    /// request is dropped once the bridge is torn down.
    func enqueueScriptRPC(
        _ rpc: RPCMethod,
        params: [String: Any],
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        guard !lifecycle.isTornDown else {
            replyHandler(nil, WeakScriptMessageHandlerProxy.unavailableMessage)
            return
        }
        let receiptGeneration = lifecycle.observationGeneration
        if rpc.requiresCurrentVisibleGeneration, !lifecycle.isVisible {
            replyHandler(nil, WeakScriptMessageHandlerProxy.unavailableMessage)
            return
        }
        Task { @MainActor [weak self] in
            guard let self, !self.lifecycle.isTornDown else {
                replyHandler(nil, WeakScriptMessageHandlerProxy.unavailableMessage)
                return
            }
            if rpc.requiresCurrentVisibleGeneration {
                guard self.lifecycle.isCurrent(generation: receiptGeneration) else {
                    replyHandler(nil, WeakScriptMessageHandlerProxy.unavailableMessage)
                    return
                }
            }
            do {
                let result = try await self.handle(rpc, params: params)
                replyHandler(try Self.json(result), nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    func handle(method: String, params: [String: Any]) async throws -> any Encodable {
        guard let rpc = RPCMethod(rawValue: method) else {
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
        return try await handle(rpc, params: params)
    }

    func handle(_ rpc: RPCMethod, params: [String: Any]) async throws -> any Encodable {
        switch rpc {
        case .homeSnapshot, .settingsGet, .settingsSet, .itemCopy, .itemDelete,
             .appOpenLegacy, .appExportDiagnostics, .appReady, .windowDrag, .windowZoom,
             .importSources, .importRun, .iconsDomains, .iconsNative:
            return try await handleHomeAndFeed(rpc, params: params)
        case .meetingsToday, .meetingsRecord, .meetingsJoinAndRecord, .meetingsDismiss, .meetingsStop,
             .meetingsJoin, .meetingsStartRoom, .meetingsKeepRecording, .meetingsPause, .meetingsBookmark,
             .meetingsSelectMic, .meetingsAudioSettings, .meetingsRecipes, .meetingsAsk, .meetingsNotes,
             .companionMode:
            return try await handleMeetings(rpc, params: params)
        case .meetingsDetail:
            return try await meetingDetail(params: params)
        case .meetingsOpenInCalendar:
            return try await openMeetingInCalendar(params: params)
        case .meetingsRevealFile:
            return try await revealMeetingFile(params: params)
        case .meetingsOpenAudio:
            return try await openMeetingAudio(params: params)
        case .calendarState:
            return try await calendarState()
        case .calendarConnect:
            return try await connectCalendar()
        case .calendarOpenAccounts:
            Self.openInternetAccounts()
            return OK(ok: true)
        case .orgCreateFolder, .orgRenameFolder, .orgDeleteFolder, .orgAddToFolder,
             .orgRemoveFromFolder, .orgSetTags, .orgAutoTag:
            return try handleOrganization(method: rpc.rawValue, params: params)
        case .authProviders, .authState, .authCancel, .authOpenAccount, .authClose,
             .authOAuth, .authPassword, .authVerifyEmail, .authResendVerification,
             .authSendCode, .authVerifyCode:
            return try await handleAuth(method: rpc.rawValue, params: params)
        case .clipboardWrite, .mcpStatus, .mcpSetEnabled, .mcpRefresh, .mcpRegister, .mcpCheck,
             .settingsFull, .settingsUpdate, .dictionaryList, .dictionaryAdd, .dictionaryDelete,
             .vaultInfo, .vaultReveal:
            return try await handleSettingsAndMCP(method: rpc.rawValue, params: params)
        case .backupExportLocal, .backupImportLocal, .supportSubmit:
            return try await handleCloudBackup(method: rpc.rawValue, params: params)
        case .modelsList, .modelsSelectDictation, .modelsDownloadDictation, .modelsDeleteDictation,
             .modelsSelectMeeting, .modelsDownloadMeeting, .modelsDownloadSpeaker:
            return try await handleModels(method: rpc.rawValue, params: params)
        case .aiStatus, .aiUpdate, .aiClearKey, .aiTest:
            return try await handleAI(method: rpc.rawValue, params: params)
        }
    }

    // MARK: Lifecycle

    /// The host window was shown (`true`) or closed, miniaturized or ordered
    /// out (`false`). Observers and level timers only run while visible.
    func setVisible(_ visible: Bool) {
        if visible {
            // Audio may have started or stopped while hidden (nothing was
            // observing). Refresh the facts first so `.show` starts or skips
            // the level timers from current state, not a stale snapshot.
            syncAudioFacts()
            apply(.show)
        } else {
            apply(.hide)
        }
    }

    /// Ends the bridge for good: observers and timers stop, a sign-in attempt
    /// is cancelled, and later requests get "Bridge unavailable".
    func tearDown() {
        apply(.tearDown)
        onCompanionMode = nil
        onReady = nil
        openLegacyTab = nil
    }

    /// Floating companion only: stream meeting audio (you and them) while recording.
    var streamsMeetingLevels: Bool {
        get { lifecycle.streamsMeetingLevels }
        set { apply(.streamsMeetingLevelsChanged(newValue)) }
    }

    /// Feeds the state machine the live audio facts it gates the level timers on.
    func syncAudioFacts() {
        guard !lifecycle.isTornDown, let appState else { return }
        switch surface {
        case .main:
            apply(.dictationAudioActiveChanged(activeAudioState(of: appState).active))
        case .companion:
            apply(.meetingRecordingChanged(appState.meetingCompanionState.phase == .recording))
        case .auth:
            break
        }
    }

    private func apply(_ event: WebSurfaceLifecycleStateMachine.Event) {
        let commands = lifecycle.handle(event)
        for command in commands {
            execute(command)
        }
    }

    private func execute(_ command: WebSurfaceLifecycleStateMachine.Command) {
        switch command {
        case .startObservers(let topics, let generation):
            startObservers(topics, generation: generation)
        case .stopObservers:
            stopObservers()
        case .setMicLevelTimer(let running):
            setMicLevelTimer(running: running)
        case .setMeetingLevelTimer(let running):
            setMeetingLevelTimer(running: running)
        case .pushMicLevelZero:
            deliver("mic.level", payload: Level(level: 0, active: false, source: nil, micName: nil))
        case .pushRefreshAll:
            refreshAll()
        case .cancelAuthAttempt:
            cancelAuthAttempt()
        }
    }

    // MARK: Observers

    private func startObservers(_ topics: Set<WebSurfaceLifecycleStateMachine.ObserverTopic>, generation: UInt64) {
        removeNotificationObservers()
        if topics.contains(.organization) {
            let token = NotificationCenter.default.addObserver(forName: .organizationChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation) else { return }
                    self.push("feed.changed", payload: nil)
                }
            }
            notificationTokens.append(token)
        }
        if topics.contains(.authClose) {
            // Closing the sign-in window mid-attempt must not sign the user in
            // later. Runs synchronously inside the post, before the window
            // reports itself hidden.
            let token = NotificationCenter.default.addObserver(forName: .authWindowClosedWhileUnauthenticated, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.cancelAuthAttempt()
                }
            }
            notificationTokens.append(token)
        }
        if topics.contains(.feed) { observeFeed(generation: generation) }
        if topics.contains(.recording) { observeRecording(generation: generation) }
        if topics.contains(.meetings) { observeMeetings(generation: generation) }
        if topics.contains(.mcp) { observeMCP(generation: generation) }
        if topics.contains(.models) { observeModels(generation: generation) }
    }

    /// Observation callbacks can't be unregistered; the generation bump that
    /// came with this command makes any still armed ignore themselves.
    private func stopObservers() {
        removeNotificationObservers()
    }

    private func removeNotificationObservers() {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens = []
    }

    // Every `onChange` checks its generation before touching `AppState`, so a
    // callback armed before a hide or tear-down neither pushes nor re-arms.

    private func observeFeed(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.feedManager.version
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation) else { return }
                self.push("feed.changed", payload: nil)
                self.observeFeed(generation: generation)
            }
        }
    }

    private func observeRecording(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.isRecording
            _ = appState.currentMode
            _ = appState.notchCoordinator.recordingMicName
            _ = appState.activeInputDeviceName
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                self.push("recording.changed", payload: self.recordingState(of: appState))
                self.syncAudioFacts()
                self.observeRecording(generation: generation)
            }
        }
    }

    private func observeMeetings(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.meetingCompanionState.phase
            _ = appState.meetingCompanionState.title
            _ = appState.meetingCompanionState.detectedURL
            _ = appState.meetingCompanionState.detectedEventID
            _ = appState.meetingCompanionState.statusDetail
            _ = appState.meetingCompanionState.audioHealthMessage
            _ = appState.meetingCompanionState.errorMessage
            _ = appState.meetingCalendarDataVersion
            _ = appState.meetingAutoStopDeadline
            // Read the manager every time, even when nil. AppState sets it
            // once at launch and doesn't publish it (@ObservationIgnored), so
            // if it is still nil here, the next companion phase change
            // (tracked above) re-arms this and attaches to it.
            let manager = appState.meetingRecorderManager
            if let manager {
                // Pause/resume, mic switches and write-up progress from
                // anywhere (menu bar, native panel), not only from this page.
                _ = manager.isRecording
                _ = manager.isPaused
                _ = manager.activeMicrophoneName
                _ = manager.activeMicrophoneUID
                _ = manager.notepad.isProcessing
                _ = manager.notepad.processingStages
                // Notes typed in one window (main or floating panel) reach the other.
                _ = manager.notepad.liveNotes
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation) else { return }
                self.push("meeting.changed", payload: nil)
                self.syncAudioFacts()
                self.observeMeetings(generation: generation)
            }
        }
    }

    private func observeMCP(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.settingsManager.mcpServerEnabled
            _ = appState.mcpManager.isActive
            _ = appState.mcpManager.registeredClients
            _ = appState.mcpManager.lastCheckedAt
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                self.push("mcp.changed", payload: self.mcpStatus(appState: appState))
                self.observeMCP(generation: generation)
            }
        }
    }

    /// Brings a visible page up to date after it was hidden or re-shown.
    func refreshAll() {
        guard lifecycle.isVisible, let appState else { return }
        let topics = lifecycle.activeTopics
        if topics.contains(.feed) { push("feed.changed", payload: nil) }
        if topics.contains(.meetings) { push("meeting.changed", payload: nil) }
        if topics.contains(.recording) { push("recording.changed", payload: recordingState(of: appState)) }
        if topics.contains(.mcp) { push("mcp.changed", payload: mcpStatus(appState: appState)) }
        if topics.contains(.models) { push("models.changed", payload: modelsSnapshot(appState: appState)) }
        syncAudioFacts()
    }

    // MARK: Audio levels

    struct ActiveAudioState {
        let active: Bool
        let source: String?
        let micName: String?
        let rawLevel: Float
    }

    struct MeetingLevels: Encodable, Equatable {
        let me: Double
        let them: Double
    }

    func activeAudioState(of appState: AppState) -> ActiveAudioState {
        if appState.isRecording {
            let source = appState.currentMode == .memo ? "memo" : "dictation"
            let micName = appState.notchCoordinator.recordingMicName ?? appState.activeInputDeviceName
            return ActiveAudioState(
                active: true,
                source: source,
                micName: micName,
                rawLevel: appState.notchCoordinator.audioLevel
            )
        }
        if let manager = appState.meetingRecorderManager, manager.isRecording {
            let active = !manager.isPaused
            return ActiveAudioState(
                active: active,
                source: active ? "meeting" : nil,
                micName: manager.activeMicrophoneName,
                rawLevel: active ? manager.micLevel : 0
            )
        }
        return ActiveAudioState(active: false, source: nil, micName: nil, rawLevel: 0)
    }

    func recordingState(of appState: AppState) -> RecordingState {
        let recording = appState.isRecording
        let audio = activeAudioState(of: appState)
        return RecordingState(
            isRecording: recording,
            startedAt: recording ? appState.recordingStartedAt.map { Self.iso.string(from: $0) } : nil,
            source: audio.source,
            micName: audio.micName
        )
    }

    /// While dictating, recording a memo, or recording an unpaused meeting,
    /// stream the mic level so the top-right hole lights with the real voice,
    /// about 15 times a second.
    private func setMicLevelTimer(running: Bool) {
        micLevelTimer?.invalidate()
        micLevelTimer = nil
        guard running else { return }
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            // Scheduled on the main run loop below.
            MainActor.assumeIsolated {
                self?.micLevelTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        micLevelTimer = timer
    }

    private func micLevelTick() {
        guard lifecycle.isMicLevelTimerRunning else { return }
        guard let appState else {
            apply(.dictationAudioActiveChanged(false))
            return
        }
        let sample = activeAudioState(of: appState)
        guard sample.active else {
            apply(.dictationAudioActiveChanged(false))
            return
        }
        push("mic.level", payload: Level(
            level: Self.perceptualMicLevel(sample.rawLevel),
            active: true,
            source: sample.source,
            micName: sample.micName
        ))
    }

    private func setMeetingLevelTimer(running: Bool) {
        meetingLevelTimer?.invalidate()
        meetingLevelTimer = nil
        guard running else { return }
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.meetingLevelTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        meetingLevelTimer = timer
    }

    private func meetingLevelTick() {
        guard lifecycle.isMeetingLevelTimerRunning, let manager = appState?.meetingRecorderManager else { return }
        let round2 = { (v: Float) in (Double(max(0, min(1, v))) * 100).rounded() / 100 }
        push("meeting.level", payload: MeetingLevels(me: round2(manager.micLevel), them: round2(manager.systemLevel)))
    }

    // MARK: Push

    struct CompanionModePayload: Encodable, Equatable {
        let mode: String
    }

    /// Sends an event to the page while the surface is visible on screen.
    func push(_ name: String, payload: (any Encodable)?) {
        guard lifecycle.isVisible, webView?.window?.isVisible == true else { return }
        deliver(name, payload: payload)
    }

    /// Sends an event regardless of visibility (a hidden page still needs to
    /// hear the mic went quiet); never after tear-down.
    private func deliver(_ name: String, payload: (any Encodable)?) {
        guard !lifecycle.isTornDown, let webView else { return }
        let payloadJSON = payload.flatMap { try? Self.json($0) } ?? "null"
        webView.evaluateJavaScript("window.__resonantPush && window.__resonantPush(\(Self.jsString(name)), \(payloadJSON))")
    }

    // MARK: Navigation

    /// Keep the window on the app bundle; open any other link in the browser.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        // about:blank is the "bundle missing" placeholder; it gets no bridge access.
        if WebMainWindow.isTrustedPage(url) || url.absoluteString == "about:blank" {
            decisionHandler(.allow)
        } else {
            if url.scheme == "https" || url.scheme == "http" { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        }
    }
}

// MARK: - RPC methods

extension WebUIBridge {

    /// Every method the Swift side answers. `WebUI/src/bridge.ts` exports the
    /// same list as `BRIDGE_METHODS`; `WebUI/src/__tests__/contract.test.ts`
    /// checks the two sets are equal.
    enum RPCMethod: String, CaseIterable, Sendable {
        case homeSnapshot = "home.snapshot"
        case settingsGet = "settings.get"
        case settingsSet = "settings.set"
        case settingsFull = "settings.full"
        case settingsUpdate = "settings.update"
        case itemCopy = "item.copy"
        case itemDelete = "item.delete"
        case clipboardWrite = "clipboard.write"
        case appOpenLegacy = "app.openLegacy"
        case appExportDiagnostics = "app.exportDiagnostics"
        case appReady = "app.ready"
        case windowDrag = "window.drag"
        case windowZoom = "window.zoom"
        case meetingsToday = "meetings.today"
        case meetingsRecord = "meetings.record"
        case meetingsJoinAndRecord = "meetings.joinAndRecord"
        case meetingsStop = "meetings.stop"
        case meetingsDismiss = "meetings.dismiss"
        case meetingsJoin = "meetings.join"
        case meetingsStartRoom = "meetings.startRoom"
        case meetingsPause = "meetings.pause"
        case meetingsKeepRecording = "meetings.keepRecording"
        case meetingsBookmark = "meetings.bookmark"
        case meetingsSelectMic = "meetings.selectMic"
        case meetingsAudioSettings = "meetings.audioSettings"
        case meetingsDetail = "meetings.detail"
        case meetingsOpenInCalendar = "meetings.openInCalendar"
        case meetingsRevealFile = "meetings.revealFile"
        case meetingsOpenAudio = "meetings.openAudio"
        case meetingsRecipes = "meetings.recipes"
        case meetingsAsk = "meetings.ask"
        case meetingsNotes = "meetings.notes"
        case calendarState = "calendar.state"
        case calendarConnect = "calendar.connect"
        case calendarOpenAccounts = "calendar.openAccounts"
        case companionMode = "companion.mode"
        case importSources = "import.sources"
        case importRun = "import.run"
        case iconsDomains = "icons.domains"
        case iconsNative = "icons.native"
        case orgCreateFolder = "org.createFolder"
        case orgRenameFolder = "org.renameFolder"
        case orgDeleteFolder = "org.deleteFolder"
        case orgAddToFolder = "org.addToFolder"
        case orgRemoveFromFolder = "org.removeFromFolder"
        case orgSetTags = "org.setTags"
        case orgAutoTag = "org.autoTag"
        case authProviders = "auth.providers"
        case authState = "auth.state"
        case authCancel = "auth.cancel"
        case authOpenAccount = "auth.openAccount"
        case authClose = "auth.close"
        case authOAuth = "auth.oauth"
        case authPassword = "auth.password"
        case authVerifyEmail = "auth.verifyEmail"
        case authResendVerification = "auth.resendVerification"
        case authSendCode = "auth.sendCode"
        case authVerifyCode = "auth.verifyCode"
        case mcpStatus = "mcp.status"
        case mcpSetEnabled = "mcp.setEnabled"
        case mcpRefresh = "mcp.refresh"
        case mcpCheck = "mcp.check"
        case mcpRegister = "mcp.register"
        case dictionaryList = "dictionary.list"
        case dictionaryAdd = "dictionary.add"
        case dictionaryDelete = "dictionary.delete"
        case vaultInfo = "vault.info"
        case vaultReveal = "vault.reveal"
        case backupExportLocal = "backup.exportLocal"
        case backupImportLocal = "backup.importLocal"
        case supportSubmit = "support.submit"
        case modelsList = "models.list"
        case modelsSelectDictation = "models.selectDictation"
        case modelsDownloadDictation = "models.downloadDictation"
        case modelsDeleteDictation = "models.deleteDictation"
        case modelsSelectMeeting = "models.selectMeeting"
        case modelsDownloadMeeting = "models.downloadMeeting"
        case modelsDownloadSpeaker = "models.downloadSpeaker"
        case aiStatus = "ai.status"
        case aiUpdate = "ai.update"
        case aiClearKey = "ai.clearKey"
        case aiTest = "ai.test"

        /// Methods that start a sign-in attempt, or act on the window that sent
        /// them (close it, cancel its sign-in, change the companion's layout,
        /// zoom or drag it). They only run if the window is still showing the
        /// same visible generation it had when the request arrived (see
        /// `enqueueScriptRPC`), so a request from a closed window never
        /// affects a reopened one.
        var requiresCurrentVisibleGeneration: Bool {
            switch self {
            case .authOAuth, .authPassword, .authVerifyEmail, .authResendVerification, .authSendCode, .authVerifyCode,
                 .authClose, .authCancel, .companionMode, .windowZoom, .windowDrag:
                return true
            default:
                return false
            }
        }
    }
}

extension WebSurfaceLifecycleStateMachine.Surface {

    /// Methods every surface answers: page start-up, window chrome and app icons.
    static let sharedMethods: Set<WebUIBridge.RPCMethod> = [.appReady, .windowDrag, .windowZoom, .iconsNative]

    func allows(_ rpc: WebUIBridge.RPCMethod) -> Bool {
        if Self.sharedMethods.contains(rpc) { return true }
        let method = rpc.rawValue
        switch self {
        case .main: return !method.hasPrefix("auth.") && rpc != .companionMode
        case .companion: return method.hasPrefix("meetings.") || rpc == .companionMode || rpc == .appOpenLegacy
        case .auth: return method.hasPrefix("auth.")
        }
    }

    /// Unknown method names are answered by no surface.
    func allows(_ method: String) -> Bool {
        guard let rpc = WebUIBridge.RPCMethod(rawValue: method) else { return false }
        return allows(rpc)
    }
}

// MARK: - Typed params

/// Decodes a request's `params` into a `Decodable` type. Malformed input
/// (values JSON can't carry, missing required keys, wrong types) throws a
/// `BridgeError` instead of trapping; `NSNull` decodes as `nil`.
enum BridgeParams {

    static let malformedMessage = "Malformed parameters"

    /// The `params` of a request body: absent or `null` is no params; an
    /// object is the params; anything else (string, array, number, bool,
    /// Date, …) is malformed.
    static func extractParams(from body: [String: Any]) throws -> [String: Any] {
        guard let raw = body["params"], !(raw is NSNull) else { return [:] }
        guard let params = raw as? [String: Any] else {
            throw WebUIBridge.BridgeError(errorDescription: malformedMessage)
        }
        return params
    }

    static func decode<T: Decodable>(_ type: T.Type, from params: [String: Any]) throws -> T {
        try decode(type, from: params, errorDescription: malformedMessage)
    }

    static func decode<T: Decodable>(_ type: T.Type, from params: [String: Any], errorDescription: String) throws -> T {
        // `JSONSerialization.data` raises an Objective-C exception (a crash)
        // on anything that isn't valid JSON, e.g. a JS Date or NaN, so check
        // first. Non-finite numbers are rejected by hand too rather than
        // trusting `isValidJSONObject` with them.
        guard !containsNonFiniteNumber(params),
              JSONSerialization.isValidJSONObject(params),
              let data = try? JSONSerialization.data(withJSONObject: params)
        else {
            throw WebUIBridge.BridgeError(errorDescription: errorDescription)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw WebUIBridge.BridgeError(errorDescription: errorDescription)
        }
    }

    /// NaN or ±infinity anywhere in a dictionary/array tree.
    static func containsNonFiniteNumber(_ value: Any) -> Bool {
        switch value {
        case let dictionary as [String: Any]:
            return dictionary.values.contains(where: containsNonFiniteNumber)
        case let array as [Any]:
            return array.contains(where: containsNonFiniteNumber)
        case let number as NSNumber:
            return !number.doubleValue.isFinite
        default:
            return false
        }
    }
}
