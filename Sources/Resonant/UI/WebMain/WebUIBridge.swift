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

    var onCompanionMode: ((String) -> Void)?
    /// Called when the page reports `app.ready` (its push listeners are
    /// installed), so the host can replay state the page may have missed.
    var onReady: (() -> Void)?
    /// Queued deep-link route until the main web page finishes `app.ready`.
    var pendingNavigation: WebNavigationRoute?
    var isWebReady = false
    private(set) var missedPushWhileWindowHidden = false

    /// The in-flight sign-in, so closing the window or "Cancel" stops it.
    /// `nonisolated(unsafe)`: only set on the main actor; `deinit` (nonisolated)
    /// may still cancel it, and `Task.cancel()` is thread-safe.
    nonisolated(unsafe) var authAttempt: Task<AuthResult, Error>?

    /// Installed app icons by bundle id (`nil` = not installed), shared across surfaces for `icons.native`.
    static var sharedIconCache: [String: String?] = [:]

    /// Live mic meter and voice-ID enrollment state owned for the active surface.
    var micMonitor: MicrophoneInputLevelMonitor?
    nonisolated(unsafe) var micTestTask: Task<Void, Never>?
    var voiceEnrollmentController: MeetingVoiceProfileEnrollmentController?
    nonisolated(unsafe) var voiceEnrollmentPollTask: Task<Void, Never>?
    nonisolated(unsafe) var onboardingPollTask: Task<Void, Never>?
    var onboardingSession = OnboardingSessionState()
    private var lastInsightsViewTrackedAt: Date?
    private static let insightsViewDebounceSeconds: TimeInterval = 60
    var presentFilePanelHandler: (@MainActor (NSSavePanel, NSWindow?) async -> FilePanelOutcome)?
    // Mutated only on the main actor; read by the nonisolated `deinit` to
    // invalidate timers and remove observers if the bridge is released
    // without `tearDown()`.
    nonisolated(unsafe) private(set) var micLevelTimer: Timer?
    nonisolated(unsafe) private(set) var meetingLevelTimer: Timer?
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []
    private var lastPushedPhotosVersion: UInt64 = 0
    private var lastPushedSuggestionVersion: UInt64 = 0
    private var lastPushedMicLevel: Level?
    private var lastPushedMeetingLevels: MeetingLevels?
    nonisolated(unsafe) private var feedCoalesceTask: Task<Void, Never>?
    nonisolated(unsafe) private var meetingCoalesceTask: Task<Void, Never>?
    nonisolated(unsafe) var modelsThrottleTask: Task<Void, Never>?
    var lastModelPushAt: Date = .distantPast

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
        micTestTask?.cancel()
        voiceEnrollmentPollTask?.cancel()
        onboardingPollTask?.cancel()
        feedCoalesceTask?.cancel()
        meetingCoalesceTask?.cancel()
        modelsThrottleTask?.cancel()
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
                self.recordFeatureUsageIfNeeded(for: rpc)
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
        case .homeSnapshot, .settingsGet, .settingsSet, .uiSetSidebarPrefs,
             .itemCopy, .itemDelete,
             .appExportDiagnostics, .appOpenCommunity, .appReady, .windowDrag, .windowZoom,
             .importSources, .importRun, .iconsDomains, .iconsPeople, .iconsNative,
             .appUpdateState, .appCheckForUpdates, .appRelaunchForUpdate:
            return try await handleHomeAndFeed(rpc, params: params)
        case .meetingsToday, .meetingsRecord, .meetingsJoinAndRecord, .meetingsContinue, .meetingsDismiss, .meetingsSetEventHidden, .meetingsStop,
             .meetingsJoin, .meetingsStartRoom, .meetingsKeepRecording, .meetingsPause, .meetingsBookmark,
             .meetingsSelectMic, .meetingsAudioSettings, .meetingsRecipes, .meetingsSaveRecipe, .meetingsDeleteRecipe,
             .meetingsAsk, .meetingsNotes, .meetingsFileSaved,
             .meetingsCaptureScreenNow, .meetingsScreenImage, .meetingsRequestScreenPermission,
             .meetingsSetScreenCapturePaused,
             .companionMode, .memoRecord, .memoStop:
            return try await handleMeetings(rpc, params: params)
        case .meetingsDetail:
            return try await meetingDetail(params: params)
        case .meetingsOpenInCalendar:
            return try await openMeetingInCalendar(params: params)
        case .meetingsRevealFile:
            return try await revealMeetingFile(params: params)
        case .meetingsOpenAudio:
            return try await openMeetingAudio(params: params)
        case .meetingsUpdate, .meetingsToggleActionItem, .meetingsRenameSpeaker, .meetingsRegenerateNotes,
             .meetingsImportAudio, .templatesList, .templatesSave, .templatesDelete,
             .webhooksDeliveries, .webhooksRetry:
            return try await handleMeetingDetailExtended(method: rpc.rawValue, params: params)
        case .calendarState:
            return try await calendarState()
        case .calendarConnect:
            return try await connectCalendar()
        case .calendarOpenAccounts:
            Self.openInternetAccounts()
            return OK(ok: true)
        case .orgCreateFolder, .orgRenameFolder, .orgDeleteFolder, .orgAddToFolder,
             .orgRemoveFromFolder, .orgSetTags, .orgAutoTag,
             .orgRenameTag, .orgDeleteTag,
             .orgSetPersonCompany, .orgAddCompanyDomain, .orgRemoveCompanyDomain, .orgUndoCompanyLink, .orgMergeCompanies,
             .orgMergePeople, .orgUndoMergePeople, .orgUnmergePersonAlias, .orgDismissPersonMerge,
             .orgSetSelf, .orgHideEntity,
             .orgAddRule, .orgRemoveRule, .orgSetEntityRule, .orgUndoEntityRule,
             .orgDismissFilingSuggestion, .orgDismissRuleOffer, .orgDismissPersonLink,
             .orgSetSidebarOrder, .orgSetHidden:
            return try await handleOrganization(method: rpc.rawValue, params: params)
        case .authProviders, .authState, .authCancel, .authOpenAccount, .authClose,
             .authOAuth, .authPassword, .authVerifyEmail, .authResendVerification,
             .authSendCode, .authVerifyCode:
            return try await handleAuth(method: rpc.rawValue, params: params)
        case .clipboardWrite, .clipboardRead, .mcpStatus, .mcpSetEnabled, .mcpRefresh, .mcpRegister, .mcpCheck, .mcpOpenClient,
             .settingsFull, .settingsUpdate, .dictionaryList, .dictionaryAdd, .dictionaryDelete,
             .vaultInfo, .vaultReveal,
             .micRefresh, .micReorder, .micForget, .micTestStart, .micTestStop,
             .diagnosticsPasteTest, .accountSignIn, .accountSignOut, .onboardingReopen,
             .commandsTargets, .commandsPickFolder, .commandsRun,
             .commandsWebhooksList, .commandsWebhooksSave, .commandsWebhooksDelete, .commandsWebhooksTest,
             .commandsPairingStart, .commandsPairingPending, .commandsPairingCancel:
            return try await handleSettingsAndMCP(method: rpc.rawValue, params: params)
        case .mcpRemoteStatus:
            return try handleRemoteMCPStatus()
        case .mcpRemoteConfigure:
            let p = try BridgeParams.decode(RemoteMCPConfigureParams.self, from: params)
            return try handleRemoteMCPConfigure(p)
        case .mcpRemoteRotateToken:
            return try handleRemoteMCPRotateToken()
        case .mcpRemoteRotatePairingCode:
            return try handleRemoteMCPRotatePairingCode()
        case .mcpRemoteRevokeClient:
            let p = try BridgeParams.decode(RemoteMCPRevokeClientParams.self, from: params)
            return try handleRemoteMCPRevokeClient(p)
        case .backupExportLocal, .backupImportLocal, .supportSubmit:
            return try await handleCloudBackup(method: rpc.rawValue, params: params)
        case .appleNotesStatus, .appleNotesConfigure, .appleNotesSyncAll, .appleNotesSyncMeeting,
             .appleNotesOpenNote, .appleNotesOpenFolder, .appleNotesOpenPrivacy:
            return try await handleAppleNotes(method: rpc.rawValue, params: params)
        case .localSyncStatus, .localSyncSetEnabled, .localSyncStartPairing,
             .localSyncCancelPairing, .localSyncUnpairDevice:
            return try await handleLocalSync(method: rpc.rawValue, params: params)
        case .modelsList, .modelsSelectDictation, .modelsDownloadDictation, .modelsDeleteDictation,
             .modelsSelectMeeting, .modelsDownloadMeeting, .modelsDownloadSpeaker, .modelsEnsureSpeakers,
             .voiceStatus, .voiceMergeSuggestions, .voiceEnrollStart, .voiceEnrollSave, .voiceEnrollCancel,
             .voiceDeleteProfile, .voiceResetVoiceprints:
            return try await handleModels(method: rpc.rawValue, params: params)
        case .aiStatus, .aiUpdate, .aiClearKey, .aiTest:
            return try await handleAI(method: rpc.rawValue, params: params)
        case .smartLinksList, .smartLinksAdd, .smartLinksUpdate, .smartLinksDelete,
             .personalizationStatus, .personalizationSetCloudExamples,
             .personalizationToggleEntity, .personalizationTogglePreference, .personalizationReset:
            return try await handleWritingAndPersonalization(method: rpc.rawValue, params: params)
        case .insightsSnapshot:
            return try await handleInsights(method: rpc.rawValue, params: params)
        case .privacyExcludedApps, .privacyAddExcludedApp, .privacyRemoveExcludedApp,
             .vaultRevealArchive, .workspaceClear,
             .memoryStatus, .memoryRebuild, .memoryClearAndPause, .memoryResume:
            return try await handlePrivacy(method: rpc.rawValue, params: params)
        case .onboardingState, .onboardingSetStep, .onboardingRequestPermission,
             .onboardingSelectTrigger, .onboardingSelectMic, .onboardingDownloadModel,
             .onboardingSkipPractice, .onboardingFinish:
            return try await handleOnboarding(method: rpc.rawValue, params: params)
        }
    }

    // MARK: Navigation

    func navigate(to route: WebNavigationRoute) {
        if isWebReady && push("nav.open", payload: route) {
            pendingNavigation = nil
        } else {
            pendingNavigation = route
        }
    }

    func flushPendingNavigation() {
        if let route = pendingNavigation, push("nav.open", payload: route) {
            pendingNavigation = nil
        }
    }

    // MARK: Lifecycle

    /// The host window was shown (`true`) or closed, miniaturized or ordered
    /// out (`false`). Observers and level timers only run while visible.
    /// Auxiliary Voice ID capture is only cancelled when the window closes
    /// (`cancelAuxiliaryCapture: true`) or the bridge tears down, never on transient occlusion.
    func setVisible(_ visible: Bool, cancelAuxiliaryCapture: Bool = false) {
        if visible {
            // Audio may have started or stopped while hidden (nothing was
            // observing). Refresh the facts first so `.show` starts or skips
            // the level timers from current state, not a stale snapshot.
            syncAudioFacts()
            apply(.show)
        } else {
            if cancelAuxiliaryCapture {
                stopAuxiliaryCaptureAndPolling()
            } else {
                pauseAuxiliaryPollingForHide()
            }
            apply(.hide)
        }
        deliverSurfaceVisibility(lifecycle.isVisible)
    }

    func deliverSurfaceVisibility(_ visible: Bool) {
        guard !lifecycle.isTornDown, let webView else { return }
        let attrOp = visible
            ? "document.documentElement.removeAttribute('data-surface-hidden')"
            : "document.documentElement.setAttribute('data-surface-hidden','')"
        let js = "\(attrOp);window.dispatchEvent(new CustomEvent('resonant:visibility',{detail:{visible:\(visible ? "true" : "false")}}));"
        webView.evaluateJavaScript(js)
    }

    /// Ends the bridge for good: observers and timers stop, a sign-in attempt
    /// is cancelled, and later requests get "Bridge unavailable".
    func tearDown() {
        stopAuxiliaryCaptureAndPolling()
        apply(.tearDown)
        onCompanionMode = nil
        onReady = nil
        pendingNavigation = nil
        isWebReady = false
        missedPushWhileWindowHidden = false
    }

    private func pauseAuxiliaryPollingForHide() {
        micTestTask?.cancel()
        micTestTask = nil
        micMonitor?.stop()
        micMonitor = nil
        voiceEnrollmentPollTask?.cancel()
        voiceEnrollmentPollTask = nil
        onboardingPollTask?.cancel()
        onboardingPollTask = nil
    }

    private func stopAuxiliaryCaptureAndPolling() {
        pauseAuxiliaryPollingForHide()
        if let controller = voiceEnrollmentController {
            Task { @MainActor [weak self] in
                await controller.cancelIfRecording()
                guard let self, !self.lifecycle.isTornDown, let appState = self.appState else { return }
                self.push("voice.enrollState", payload: self.voiceStatusSnapshot(appState: appState))
            }
        }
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
        case .main, .onboarding:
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
        if topics.contains(.organization) || topics.contains(.meetings) {
            let notifyFeed = topics.contains(.organization)
            let notifyMeetings = topics.contains(.meetings)
            let token = NotificationCenter.default.addObserver(forName: .organizationChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation) else { return }
                    if notifyFeed { self.push("feed.changed", payload: nil) }
                    if notifyMeetings { self.push("meeting.changed", payload: nil) }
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
        if topics.contains(.feed) {
            observeFeed(generation: generation)
            observePersonPhotos(generation: generation)
            let suggestionToken = NotificationCenter.default.addObserver(
                forName: .voiceMergeSuggestionsInvalidated,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                    let version = appState.voiceprintSuggestionService.invalidationVersion
                    if self.push("voice.suggestionsChanged", payload: nil) {
                        self.lastPushedSuggestionVersion = version
                    }
                }
            }
            notificationTokens.append(suggestionToken)
        }
        if topics.contains(.recording) { observeRecording(generation: generation) }
        if topics.contains(.meetings) { observeMeetings(generation: generation) }
        if topics.contains(.mcp) {
            observeMCP(generation: generation)
            let token = NotificationCenter.default.addObserver(forName: .remoteMCPStateChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                    self.push("mcp.remoteChanged", payload: self.remoteMCPStatus(appState: appState))
                }
            }
            notificationTokens.append(token)
        }
        if topics.contains(.models) { observeModels(generation: generation) }
        if topics.contains(.updates) { observeUpdates(generation: generation) }
        if topics.contains(.onboarding) { observeOnboarding(generation: generation) }
        if topics.contains(.appleNotes) {
            let token = NotificationCenter.default.addObserver(forName: .appleNotesSyncStateChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                    self.push("appleNotes.changed", payload: self.appleNotesStatus(appState: appState))
                }
            }
            notificationTokens.append(token)
        }
        if topics.contains(.localSync) {
            let token = NotificationCenter.default.addObserver(forName: .localSyncStateChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                    self.push("localSync.changed", payload: self.localSyncStatus(appState: appState))
                }
            }
            notificationTokens.append(token)
        }
        if surface == .main {
            let token = NotificationCenter.default.addObserver(forName: .commandPairingReceived, object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, self.lifecycle.isCurrent(generation: generation),
                          let payload = notification.object as? CommandPairingPayload else { return }
                    self.push("commands.pairing", payload: payload)
                }
            }
            notificationTokens.append(token)
        }
    }

    /// Observation callbacks can't be unregistered; the generation bump that
    /// came with this command makes any still armed ignore themselves.
    private func stopObservers() {
        removeNotificationObservers()
        onboardingPollTask?.cancel()
        onboardingPollTask = nil
        feedCoalesceTask?.cancel()
        feedCoalesceTask = nil
        meetingCoalesceTask?.cancel()
        meetingCoalesceTask = nil
        modelsThrottleTask?.cancel()
        modelsThrottleTask = nil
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
                self.scheduleCoalescedFeedPush(generation: generation)
                self.observeFeed(generation: generation)
            }
        }
    }

    private func scheduleCoalescedFeedPush(generation: UInt64) {
        feedCoalesceTask?.cancel()
        feedCoalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(20))
            guard !Task.isCancelled, let self, self.lifecycle.isCurrent(generation: generation) else { return }
            self.feedCoalesceTask = nil
            self.push("feed.changed", payload: nil)
        }
    }

    private func observePersonPhotos(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.personAvatarManager.photosVersion
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                let version = appState.personAvatarManager.photosVersion
                if self.push("icons.peopleChanged", payload: nil) {
                    self.lastPushedPhotosVersion = version
                }
                self.observePersonPhotos(generation: generation)
            }
        }
    }

    private func observeRecording(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.isRecording
            _ = appState.isStartingRecording
            _ = appState.isInCommandMode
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
            _ = appState.meetingCompanionState.detectedContinuableMeetingID
            _ = appState.meetingCompanionState.detectedContinuableMeetingTitle
            _ = appState.meetingCompanionState.statusDetail
            _ = appState.meetingCompanionState.audioHealthMessage
            _ = appState.meetingCompanionState.errorMessage
            _ = appState.meetingDataVersion
            _ = appState.meetingCalendarDataVersion
            _ = appState.activeMeetingRefinementIDs
            _ = appState.meetingAutoStopDeadline
            _ = appState.meetingAutoStopReason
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
                _ = manager.screenShareActive
                _ = manager.screenSharePresenter
                _ = manager.liveScreenScenes.count
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation) else { return }
                self.syncAudioFacts()
                self.scheduleCoalescedMeetingPush(generation: generation)
                self.observeMeetings(generation: generation)
            }
        }
    }

    private func scheduleCoalescedMeetingPush(generation: UInt64) {
        meetingCoalesceTask?.cancel()
        meetingCoalesceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self, self.lifecycle.isCurrent(generation: generation) else { return }
            self.meetingCoalesceTask = nil
            self.push("meeting.changed", payload: nil)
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

    private func observeUpdates(generation: UInt64) {
        guard lifecycle.isCurrent(generation: generation), let appState else { return }
        withObservationTracking {
            _ = appState.availableUpdate
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.lifecycle.isCurrent(generation: generation), let appState = self.appState else { return }
                self.push("update.changed", payload: self.appUpdateState(appState: appState))
                self.observeUpdates(generation: generation)
            }
        }
    }

    /// Brings a visible page up to date after it was hidden or re-shown.
    func refreshAll() {
        guard lifecycle.isVisible, let appState, (isWebReady || webView == nil) else { return }
        if webView?.window?.isVisible == true {
            missedPushWhileWindowHidden = false
        }
        flushPendingNavigation()
        let topics = lifecycle.activeTopics
        if topics.contains(.feed) {
            push("feed.changed", payload: nil)
            let photosVersion = appState.personAvatarManager.photosVersion
            if photosVersion != lastPushedPhotosVersion, push("icons.peopleChanged", payload: nil) {
                lastPushedPhotosVersion = photosVersion
            }
            let suggestionVersion = appState.voiceprintSuggestionService.invalidationVersion
            if suggestionVersion != lastPushedSuggestionVersion, push("voice.suggestionsChanged", payload: nil) {
                lastPushedSuggestionVersion = suggestionVersion
            }
        }
        if topics.contains(.meetings) { push("meeting.changed", payload: nil) }
        if topics.contains(.recording) { push("recording.changed", payload: recordingState(of: appState)) }
        if topics.contains(.mcp) {
            push("mcp.changed", payload: mcpStatus(appState: appState))
            push("mcp.remoteChanged", payload: remoteMCPStatus(appState: appState))
        }
        if topics.contains(.models) { push("models.changed", payload: modelsSnapshot(appState: appState)) }
        if topics.contains(.updates) { push("update.changed", payload: appUpdateState(appState: appState)) }
        if topics.contains(.onboarding) { push("onboarding.changed", payload: makeOnboardingSnapshot(appState: appState)) }
        if topics.contains(.appleNotes) { push("appleNotes.changed", payload: appleNotesStatus(appState: appState)) }
        if topics.contains(.localSync) { push("localSync.changed", payload: localSyncStatus(appState: appState)) }
        if surface == .main, let controller = voiceEnrollmentController {
            if !controller.isRecording {
                controller.refresh()
            }
            push("voice.enrollState", payload: voiceStatusSnapshot(appState: appState))
            if controller.isRecording {
                startVoiceEnrollmentPolling(appState: appState)
            }
        }
        if surface == .main, let pendingPairing = appState.commandPairingCoordinator.pendingPairing() {
            push("commands.pairing", payload: pendingPairing)
        }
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
        if appState.isRecording || appState.isStartingRecording {
            let source: String
            if appState.currentMode == .command || appState.isInCommandMode {
                source = "command"
            } else if appState.currentMode == .memo {
                source = "memo"
            } else {
                source = "dictation"
            }
            let micName = appState.notchCoordinator.recordingMicName ?? appState.activeInputDeviceName
            return ActiveAudioState(
                active: true,
                source: source,
                micName: micName,
                rawLevel: max(appState.liveAudioLevel, appState.notchCoordinator.audioLevel)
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
        lastPushedMicLevel = nil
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
        let level = Level(
            level: Self.perceptualMicLevel(sample.rawLevel),
            active: true,
            source: sample.source,
            micName: sample.micName
        )
        guard level != lastPushedMicLevel else { return }
        lastPushedMicLevel = level
        push("mic.level", payload: level)
    }

    private func setMeetingLevelTimer(running: Bool) {
        meetingLevelTimer?.invalidate()
        meetingLevelTimer = nil
        lastPushedMeetingLevels = nil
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
        let levels = MeetingLevels(me: round2(manager.micLevel), them: round2(manager.systemLevel))
        guard levels != lastPushedMeetingLevels else { return }
        lastPushedMeetingLevels = levels
        push("meeting.level", payload: levels)
    }

    // MARK: Push

    struct CompanionModePayload: Encodable, Equatable {
        let mode: String
    }

    /// Replays live state if an earlier push occurred while the host window was hidden or unattached.
    func refreshIfMissedPushWhileHidden() {
        guard missedPushWhileWindowHidden, lifecycle.isVisible, webView?.window?.isVisible == true else { return }
        missedPushWhileWindowHidden = false
        refreshAll()
    }

    /// Sends an event to the page while the surface is visible on screen.
    @discardableResult
    func push(_ name: String, payload: (any Encodable)?) -> Bool {
        guard lifecycle.isVisible else { return false }
        guard let win = webView?.window,
              win.isVisible,
              !win.isMiniaturized,
              win.occlusionState.contains(.visible) else {
            missedPushWhileWindowHidden = true
            return false
        }
        deliver(name, payload: payload)
        return true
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
        case clipboardRead = "clipboard.read"
        case appExportDiagnostics = "app.exportDiagnostics"
        case appOpenCommunity = "app.openCommunity"
        case appReady = "app.ready"
        case appUpdateState = "app.updateState"
        case appCheckForUpdates = "app.checkForUpdates"
        case appRelaunchForUpdate = "app.relaunchForUpdate"
        case windowDrag = "window.drag"
        case windowZoom = "window.zoom"
        case meetingsToday = "meetings.today"
        case meetingsRecord = "meetings.record"
        case meetingsJoinAndRecord = "meetings.joinAndRecord"
        case meetingsContinue = "meetings.continue"
        case meetingsStop = "meetings.stop"
        case meetingsDismiss = "meetings.dismiss"
        case meetingsSetEventHidden = "meetings.setEventHidden"
        case meetingsJoin = "meetings.join"
        case meetingsStartRoom = "meetings.startRoom"
        case meetingsKeepRecording = "meetings.keepRecording"
        case meetingsPause = "meetings.pause"
        case meetingsBookmark = "meetings.bookmark"
        case meetingsSelectMic = "meetings.selectMic"
        case meetingsAudioSettings = "meetings.audioSettings"
        case meetingsDetail = "meetings.detail"
        case meetingsOpenInCalendar = "meetings.openInCalendar"
        case meetingsRevealFile = "meetings.revealFile"
        case meetingsOpenAudio = "meetings.openAudio"
        case meetingsRecipes = "meetings.recipes"
        case meetingsSaveRecipe = "meetings.saveRecipe"
        case meetingsDeleteRecipe = "meetings.deleteRecipe"
        case meetingsAsk = "meetings.ask"
        case meetingsNotes = "meetings.notes"
        case meetingsFileSaved = "meetings.fileSaved"
        case meetingsUpdate = "meetings.update"
        case meetingsToggleActionItem = "meetings.toggleActionItem"
        case meetingsRenameSpeaker = "meetings.renameSpeaker"
        case meetingsRegenerateNotes = "meetings.regenerateNotes"
        case meetingsImportAudio = "meetings.importAudio"
        case meetingsCaptureScreenNow = "meetings.captureScreenNow"
        case meetingsScreenImage = "meetings.screenImage"
        case meetingsRequestScreenPermission = "meetings.requestScreenPermission"
        case meetingsSetScreenCapturePaused = "meetings.setScreenCapturePaused"
        case templatesList = "templates.list"
        case templatesSave = "templates.save"
        case templatesDelete = "templates.delete"
        case webhooksDeliveries = "webhooks.deliveries"
        case webhooksRetry = "webhooks.retry"
        case calendarState = "calendar.state"
        case calendarConnect = "calendar.connect"
        case calendarOpenAccounts = "calendar.openAccounts"
        case companionMode = "companion.mode"
        case importSources = "import.sources"
        case importRun = "import.run"
        case iconsDomains = "icons.domains"
        case iconsPeople = "icons.people"
        case iconsNative = "icons.native"
        case orgCreateFolder = "org.createFolder"
        case orgRenameFolder = "org.renameFolder"
        case orgDeleteFolder = "org.deleteFolder"
        case orgAddToFolder = "org.addToFolder"
        case orgRemoveFromFolder = "org.removeFromFolder"
        case orgSetTags = "org.setTags"
        case orgAutoTag = "org.autoTag"
        case orgRenameTag = "org.renameTag"
        case orgDeleteTag = "org.deleteTag"
        case orgSetPersonCompany = "org.setPersonCompany"
        case orgAddCompanyDomain = "org.addCompanyDomain"
        case orgRemoveCompanyDomain = "org.removeCompanyDomain"
        case orgUndoCompanyLink = "org.undoCompanyLink"
        case orgMergeCompanies = "org.mergeCompanies"
        case orgMergePeople = "org.mergePeople"
        case orgUndoMergePeople = "org.undoMergePeople"
        case orgUnmergePersonAlias = "org.unmergePersonAlias"
        case orgDismissPersonMerge = "org.dismissPersonMerge"
        case orgSetSelf = "org.setSelf"
        case orgHideEntity = "org.hideEntity"
        case orgAddRule = "org.addRule"
        case orgRemoveRule = "org.removeRule"
        case orgSetEntityRule = "org.setEntityRule"
        case orgUndoEntityRule = "org.undoEntityRule"
        case orgDismissFilingSuggestion = "org.dismissFilingSuggestion"
        case orgDismissRuleOffer = "org.dismissRuleOffer"
        case orgDismissPersonLink = "org.dismissPersonLink"
        case orgSetSidebarOrder = "org.setSidebarOrder"
        case orgSetHidden = "org.setHidden"
        case uiSetSidebarPrefs = "ui.setSidebarPrefs"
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
        case appleNotesStatus = "appleNotes.status"
        case appleNotesConfigure = "appleNotes.configure"
        case appleNotesSyncAll = "appleNotes.syncAll"
        case appleNotesSyncMeeting = "appleNotes.syncMeeting"
        case appleNotesOpenNote = "appleNotes.openNote"
        case appleNotesOpenFolder = "appleNotes.openFolder"
        case appleNotesOpenPrivacy = "appleNotes.openPrivacy"
        case localSyncStatus = "localSync.status"
        case localSyncSetEnabled = "localSync.setEnabled"
        case localSyncStartPairing = "localSync.startPairing"
        case localSyncCancelPairing = "localSync.cancelPairing"
        case localSyncUnpairDevice = "localSync.unpairDevice"
        case dictionaryList = "dictionary.list"
        case dictionaryAdd = "dictionary.add"
        case dictionaryDelete = "dictionary.delete"
        case vaultInfo = "vault.info"
        case vaultReveal = "vault.reveal"
        case vaultRevealArchive = "vault.revealArchive"
        case backupExportLocal = "backup.exportLocal"
        case backupImportLocal = "backup.importLocal"
        case supportSubmit = "support.submit"
        case mcpOpenClient = "mcp.openClient"
        case mcpRemoteStatus = "mcp.remoteStatus"
        case mcpRemoteConfigure = "mcp.remoteConfigure"
        case mcpRemoteRotateToken = "mcp.remoteRotateToken"
        case mcpRemoteRotatePairingCode = "mcp.remoteRotatePairingCode"
        case mcpRemoteRevokeClient = "mcp.remoteRevokeClient"
        case memoRecord = "memo.record"
        case memoStop = "memo.stop"
        case modelsEnsureSpeakers = "models.ensureSpeakers"
        case commandsRun = "commands.run"
        case commandsPickFolder = "commands.pickFolder"
        case commandsTargets = "commands.targets"
        case commandsWebhooksList = "commands.webhooks.list"
        case commandsWebhooksSave = "commands.webhooks.save"
        case commandsWebhooksDelete = "commands.webhooks.delete"
        case commandsWebhooksTest = "commands.webhooks.test"
        case commandsPairingStart = "commands.pairing.start"
        case commandsPairingPending = "commands.pairing.pending"
        case commandsPairingCancel = "commands.pairing.cancel"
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
        case micRefresh = "mic.refresh"
        case micReorder = "mic.reorder"
        case micForget = "mic.forget"
        case micTestStart = "mic.testStart"
        case micTestStop = "mic.testStop"
        case diagnosticsPasteTest = "diagnostics.pasteTest"
        case accountSignIn = "account.signIn"
        case accountSignOut = "account.signOut"
        case onboardingReopen = "onboarding.reopen"
        case voiceStatus = "voice.status"
        case voiceMergeSuggestions = "voice.mergeSuggestions"
        case voiceEnrollStart = "voice.enrollStart"
        case voiceEnrollSave = "voice.enrollSave"
        case voiceEnrollCancel = "voice.enrollCancel"
        case voiceDeleteProfile = "voice.deleteProfile"
        case voiceResetVoiceprints = "voice.resetVoiceprints"
        case smartLinksList = "smartLinks.list"
        case smartLinksAdd = "smartLinks.add"
        case smartLinksUpdate = "smartLinks.update"
        case smartLinksDelete = "smartLinks.delete"
        case personalizationStatus = "personalization.status"
        case personalizationSetCloudExamples = "personalization.setCloudExamples"
        case personalizationToggleEntity = "personalization.toggleEntity"
        case personalizationTogglePreference = "personalization.togglePreference"
        case personalizationReset = "personalization.reset"
        case insightsSnapshot = "insights.snapshot"
        case privacyExcludedApps = "privacy.excludedApps"
        case privacyAddExcludedApp = "privacy.addExcludedApp"
        case privacyRemoveExcludedApp = "privacy.removeExcludedApp"
        case workspaceClear = "workspace.clear"
        case memoryStatus = "memory.status"
        case memoryRebuild = "memory.rebuild"
        case memoryClearAndPause = "memory.clearAndPause"
        case memoryResume = "memory.resume"
        case onboardingState = "onboarding.state"
        case onboardingSetStep = "onboarding.setStep"
        case onboardingRequestPermission = "onboarding.requestPermission"
        case onboardingSelectTrigger = "onboarding.selectTrigger"
        case onboardingSelectMic = "onboarding.selectMic"
        case onboardingDownloadModel = "onboarding.downloadModel"
        case onboardingSkipPractice = "onboarding.skipPractice"
        case onboardingFinish = "onboarding.finish"

        /// Methods that start a sign-in attempt, or act on the window that sent
        /// them (close it, cancel its sign-in, change the companion's layout,
        /// zoom or drag it). They only run if the window is still showing the
        /// same visible generation it had when the request arrived (see
        /// `enqueueScriptRPC`), so a request from a closed window never
        /// affects a reopened one.
        var requiresCurrentVisibleGeneration: Bool {
            switch self {
            case .authOAuth, .authPassword, .authVerifyEmail, .authResendVerification, .authSendCode, .authVerifyCode,
                 .authClose, .authCancel, .companionMode, .windowZoom, .windowDrag, .appExportDiagnostics, .meetingsImportAudio, .backupExportLocal, .backupImportLocal, .commandsPickFolder:
                return true
            default:
                return false
            }
        }
    }

    static func featureUsageDescriptor(for rpc: RPCMethod) -> (feature: String, action: String)? {
        switch rpc {
        case .vaultReveal: ("vault", "reveal")
        case .vaultRevealArchive: ("vault", "reveal_archive")
        case .workspaceClear: ("vault", "clear_workspace")
        case .insightsSnapshot: ("insights", "view")
        case .itemCopy: ("feed", "copy_item")
        case .itemDelete: ("feed", "delete_item")
        case .memoRecord: ("memo", "record")
        case .memoStop: ("memo", "stop")
        case .meetingsDetail: ("meetings", "open_detail")
        case .meetingsToggleActionItem: ("meetings", "toggle_action_item")
        case .meetingsRegenerateNotes: ("meetings", "regenerate_notes")
        case .meetingsAsk: ("meetings", "ask")
        case .meetingsImportAudio: ("meetings", "import_audio")
        case .meetingsRevealFile: ("meetings", "reveal_file")
        case .meetingsBookmark: ("meetings", "bookmark")
        case .meetingsCaptureScreenNow: ("meetings", "capture_screen_now")
        case .meetingsSetScreenCapturePaused: ("meetings", "set_screen_capture_paused")
        case .meetingsStartRoom: ("meetings", "start_room")
        case .meetingsJoinAndRecord: ("meetings", "join_and_record")
        case .meetingsContinue: ("meetings", "continue")
        case .meetingsRecord: ("meetings", "record")
        case .meetingsSetEventHidden: ("meetings", "hide_calendar_event")
        case .orgCreateFolder: ("organization", "create_folder")
        case .orgAddToFolder: ("organization", "add_to_folder")
        case .orgSetTags: ("organization", "set_tags")
        case .orgAutoTag: ("organization", "auto_tag")
        case .orgAddRule: ("organization", "add_rule")
        case .orgMergeCompanies: ("organization", "merge_companies")
        case .orgMergePeople: ("organization", "merge_people")
        case .orgUndoMergePeople: ("organization", "undo_merge_people")
        case .orgUnmergePersonAlias: ("organization", "unmerge_person_alias")
        case .orgDismissPersonMerge: ("organization", "dismiss_person_merge")
        case .mcpSetEnabled: ("mcp", "toggle")
        case .mcpRegister: ("mcp", "register_client")
        case .mcpRemoteConfigure: ("mcp", "configure_remote")
        case .mcpRemoteRotateToken: ("mcp", "rotate_token")
        case .mcpRemoteRotatePairingCode: ("mcp", "rotate_pairing_code")
        case .mcpRemoteRevokeClient: ("mcp", "revoke_client")
        case .appleNotesConfigure: ("apple_notes", "configure")
        case .appleNotesSyncAll: ("apple_notes", "sync_all")
        case .localSyncSetEnabled: ("local_sync", "toggle")
        case .localSyncStartPairing: ("local_sync", "start_pairing")
        case .modelsSelectDictation: ("models", "select_dictation")
        case .modelsDownloadDictation: ("models", "download_dictation")
        case .modelsSelectMeeting: ("models", "select_meeting")
        case .modelsDownloadMeeting: ("models", "download_meeting")
        case .aiUpdate: ("ai_processing", "update_config")
        case .dictionaryAdd: ("vocabulary", "add_term")
        case .smartLinksAdd: ("smart_links", "add")
        case .settingsUpdate: ("settings", "update")
        case .backupExportLocal: ("backup", "export")
        case .backupImportLocal: ("backup", "import")
        case .importRun: ("import", "run")
        case .supportSubmit: ("support", "submit")
        default: nil
        }
    }

    private func recordFeatureUsageIfNeeded(for rpc: RPCMethod, now: Date = Date()) {
        guard let descriptor = Self.featureUsageDescriptor(for: rpc) else { return }
        if rpc == .insightsSnapshot {
            if let lastTracked = lastInsightsViewTrackedAt,
               now.timeIntervalSince(lastTracked) < Self.insightsViewDebounceSeconds {
                return
            }
            lastInsightsViewTrackedAt = now
        }
        appState?.analyticsManager.capture(
            "ui_feature_used",
            properties: [
                "feature": descriptor.feature,
                "action": descriptor.action,
                "surface": surface.analyticsLabel,
            ]
        )
    }
}

extension WebSurfaceLifecycleStateMachine.Surface {

    var analyticsLabel: String {
        switch self {
        case .main: "main"
        case .companion: "companion"
        case .auth: "auth"
        case .onboarding: "onboarding"
        }
    }

    /// Methods every surface answers: page start-up, window chrome and app icons.
    static let sharedMethods: Set<WebUIBridge.RPCMethod> = [.appReady, .windowDrag, .windowZoom, .iconsNative]

    func allows(_ rpc: WebUIBridge.RPCMethod) -> Bool {
        if Self.sharedMethods.contains(rpc) { return true }
        let method = rpc.rawValue
        switch self {
        case .main:
            return !method.hasPrefix("auth.")
                && rpc != .companionMode
                && (!method.hasPrefix("onboarding.") || rpc == .onboardingReopen)
        case .companion:
            return method.hasPrefix("meetings.") || rpc == .companionMode
        case .auth:
            return method.hasPrefix("auth.")
        case .onboarding:
            return (method.hasPrefix("onboarding.") && rpc != .onboardingReopen)
                || rpc == .modelsList
                || rpc == .modelsDownloadDictation
                || rpc == .micRefresh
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
