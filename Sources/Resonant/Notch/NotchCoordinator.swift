import CoreGraphics
import Foundation
import Observation

enum NotchPresentationStyle: Equatable {
    case compact
    case minimal
    case panel
}

enum NotchTab: Equatable {
    case home
    case screens
}

@MainActor
@Observable
final class NotchLiveMeterModel {
    var audioLevel: Float = 0
    var recordingElapsed: TimeInterval = 0 {
        didSet {
            let whole = Int(recordingElapsed)
            if whole != recordingElapsedSeconds {
                recordingElapsedSeconds = whole
            }
        }
    }
    var recordingElapsedSeconds: Int = 0
}

struct RecordingMicrophoneInfo: Equatable, Sendable {
    let name: String
    let reason: String?
    let isFallback: Bool
    /// The chosen mic a fallback is standing in for, when known.
    var unavailableName: String? = nil

    var tooltip: String {
        if let reason, !reason.isEmpty {
            return "\(name) — \(reason)"
        }
        return name
    }

    static func make(
        name: String?,
        selection: MicrophoneSelection,
        usesFallback: Bool,
        unavailableDeviceName: String?,
        isSystemDefault: Bool
    ) -> RecordingMicrophoneInfo? {
        guard let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedName.isEmpty else {
            return nil
        }

        let reason: String
        if usesFallback {
            if let unavailable = unavailableDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !unavailable.isEmpty {
                reason = "Fallback (\(unavailable) unavailable)"
            } else {
                reason = "Fallback microphone"
            }
        } else {
            switch selection {
            case .device:
                reason = "Selected in Settings"
            case .systemDefault:
                reason = "System default"
            case .automatic:
                reason = isSystemDefault ? "Automatic (system default)" : "Automatic priority"
            }
        }

        let unavailableName = usesFallback
            ? unavailableDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        return RecordingMicrophoneInfo(
            name: trimmedName,
            reason: reason,
            isFallback: usesFallback,
            unavailableName: (unavailableName?.isEmpty == false) ? unavailableName : nil
        )
    }
}

struct RecordingSilenceTracker: Equatable, Sendable {
    static let silenceThreshold: Float = 0.025
    static let wakeThreshold: Float = 0.04
    static let dimDelay: TimeInterval = 2.0
    static let wakeDuration: TimeInterval = 0.15

    private(set) var sessionStartedAt: TimeInterval?
    private(set) var lastAudibleAt: TimeInterval?
    private(set) var wakeStartedAt: TimeInterval?
    private(set) var isDimmed = false

    mutating func beginSession(at now: TimeInterval) {
        sessionStartedAt = now
        lastAudibleAt = nil
        wakeStartedAt = nil
        isDimmed = false
    }

    mutating func reset() {
        sessionStartedAt = nil
        lastAudibleAt = nil
        wakeStartedAt = nil
        isDimmed = false
    }

    @discardableResult
    mutating func record(level: Float, at now: TimeInterval) -> Bool {
        if sessionStartedAt == nil {
            sessionStartedAt = now
        }
        if isDimmed {
            if level >= Self.wakeThreshold {
                if let started = wakeStartedAt {
                    if (now - started) >= Self.wakeDuration {
                        isDimmed = false
                        lastAudibleAt = now
                        wakeStartedAt = nil
                        return false
                    }
                    return true
                } else {
                    wakeStartedAt = now
                    return true
                }
            } else {
                wakeStartedAt = nil
                return true
            }
        } else {
            if level >= Self.silenceThreshold {
                lastAudibleAt = now
                wakeStartedAt = nil
                isDimmed = false
                return false
            }
            return evaluate(at: now)
        }
    }

    @discardableResult
    mutating func evaluate(at now: TimeInterval) -> Bool {
        if isDimmed {
            return true
        }
        guard let reference = lastAudibleAt ?? sessionStartedAt else {
            isDimmed = false
            return false
        }
        isDimmed = (now - reference) >= Self.dimDelay
        if isDimmed {
            wakeStartedAt = nil
        }
        return isDimmed
    }
}

enum CommandAgentActivity: Equatable, Sendable {
    case thinking(
        agentName: String,
        preset: String?,
        note: String,
        stepCount: Int,
        runId: String
    )
    case reply(
        agentName: String,
        preset: String?,
        replyText: String,
        itemId: String,
        success: Bool,
        isLong: Bool
    )
}

/// Central state for the notch overlay. NotchWindowManager and NotchContentView observe this.
/// No IPC — driven directly by AppState.
@MainActor
@Observable
final class NotchCoordinator {

    // MARK: - Primary state

    /// Structural presentation state observed for notch sizing, labels, and layout.
    /// High-frequency `level` and `elapsed` fields are normalized to `0` so 20 Hz
    /// audio updates never trigger structural invalidations.
    private var structuralState: NotchOverlayState = .idle
    @ObservationIgnored private var latestState: NotchOverlayState = .idle

    var state: NotchOverlayState {
        _ = structuralState
        return latestState
    }

    let liveMeter = NotchLiveMeterModel()

    // MARK: - Expression overlay (level up, streak, achievement)

    var activeExpression: ExpressionType?
    var expressionVisible = false
    var homeVisible = false
    var homeHovered = false
    var currentTab: NotchTab = .home
    var recordingLocked = false {
        didSet {
            if recordingLocked && !oldValue {
                voiceOverAnnouncer.announce("Hands-free")
            }
        }
    }
    /// Warnings in the text slot. A loud room is not one (`noiseWarning`),
    /// and its notice makes way for any that is.
    var recordingHint: String? { didSet { if recordingHint != nil { noiseWarning.settle() } } }
    var runawayWarningHint: String? { didSet { if runawayWarningHint != nil { noiseWarning.settle() } } }
    let noiseWarning = RecordingNoiseWarning()
    var hasRecognizedRecordingSpeech = false
    /// Word count of the text highlighted when dictation started, when selection
    /// transform is active. Cleared when recording ends.
    var recordingSelectionWordCount: Int?
    var recordingSelectionLabel: String? {
        guard let count = recordingSelectionWordCount, count > 0 else { return nil }
        return count == 1 ? "Editing selection · 1 word" : "Editing selection · \(count) words"
    }
    /// The microphone this recording captures from, read when it starts.
    var recordingMicInfo: RecordingMicrophoneInfo?
    var recordingMicName: String? { recordingMicInfo?.name }
    var micInfoProvider: (() -> RecordingMicrophoneInfo?)?
    private(set) var isAudioInputSilent = false
    /// Dictation is drawn by an external surface (bottom pill or micro indicator)
    /// instead of the notch.
    var dictationAtBottom = false
    /// True for the micro indicator styles (which render no text/action UI of
    /// their own); command results and model-ready banners still expand at
    /// the notch.
    var dictationUsesMicroIndicator = false
    /// The floating micro styles (Glass Orb and friends) bring errors out of
    /// the indicator in their own callout, so the notch stays out of it.
    var dictationMicroIndicatorShowsIssues = false
    /// Active local model download or loading state surfaced at the notch when
    /// no external visualization owns dictation.
    var activeModelTransfer: IndicatorModelTransferState? = nil
    /// Persistent unconfirmed or failed paste recovery state for inline Copy + Dismiss UI.
    var activePasteRecovery: PasteRecoveryContext? = nil
    /// Live model-switch warm-up, buffering, or download prompt inside the pill.
    var activeModelStatus: PillModelStatus? = nil

    func applyVisualizationCapabilities(
        style: DictationIndicatorStyle,
        capabilities: IndicatorVisualizationCapabilities,
        modelTransfer: IndicatorModelTransferState?
    ) {
        let nextDictationAtBottom = capabilities.hidesTopNotchDictation
        let nextMicroIndicator = capabilities.hidesTopNotchDictation && !capabilities.ownsModelReadyBanner
        let nextMicroIssues = capabilities.hidesTopNotchIssues
        let nextTransfer = capabilities.hidesTopNotchDictation ? nil : modelTransfer

        if dictationAtBottom != nextDictationAtBottom {
            dictationAtBottom = nextDictationAtBottom
        }
        if dictationUsesMicroIndicator != nextMicroIndicator {
            dictationUsesMicroIndicator = nextMicroIndicator
        }
        if dictationMicroIndicatorShowsIssues != nextMicroIssues {
            dictationMicroIndicatorShowsIssues = nextMicroIssues
        }
        if activeModelTransfer != nextTransfer {
            activeModelTransfer = nextTransfer
        }
    }

    /// The states the bottom pill takes over from the notch: dictation, memos,
    /// and commands follow the bottom pill setting, while Hot Mic, meetings,
    /// and notices stay at the notch.
    static func isDictationFlowState(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .recording, .command, .processing, .done, .error:
            return true
        case .idle, .notice, .hotMic:
            return false
        }
    }
    /// Best-effort streaming transcript shown while recording (see
    /// DictationLivePreviewController). Cleared whenever recording ends.
    var recordingLiveText: String? {
        didSet { if hasRecordingWords { noiseWarning.clear() } } // words: you were heard
    }
    var targetBundleId: String?
    var targetWindowTitle: String?
    var targetBrowserURL: String?
    /// Bumped each time a session-driven open notch collapses back into the
    /// closed notch. NotchWindowManager plays the dismiss poof off it. Hover
    /// home never touches `state`, so it can't trigger this.
    private(set) var dismissPoofCount = 0
    /// When the last poof fired, so NotchContentView can tell a poof collapse
    /// (snap shut under the dissolving ghost) from an ordinary close.
    @ObservationIgnored private(set) var lastDismissPoofAt: ContinuousClock.Instant?
    @ObservationIgnored private var autoDismissTask: Task<Void, Never>?
    @ObservationIgnored private var deferredPresentationTask: Task<Void, Never>?
    @ObservationIgnored private var expressionDismissTask: Task<Void, Never>?
    @ObservationIgnored private var pasteClipboardExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var modelStatusAutoDismissTask: Task<Void, Never>?
    @ObservationIgnored private var presentationStateMachine = NotchPresentationStateMachine()
    /// Speaks state transitions to VoiceOver users. Injectable for tests.
    @ObservationIgnored var voiceOverAnnouncer: VoiceOverAnnouncer = .shared
    @ObservationIgnored var uptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored private var silenceTracker = RecordingSilenceTracker()
    @ObservationIgnored private var silenceCheckTask: Task<Void, Never>?
    @ObservationIgnored private var silenceCheckGeneration: UInt64 = 0
    @ObservationIgnored var silenceCheckSleep: (@Sendable (TimeInterval) async throws -> Void)? = { seconds in
        try await Task.sleep(for: .seconds(seconds))
    }

    // MARK: - Meeting recording (background indicator, independent of primary state)

    /// True while a meeting records and the notch carries its indicator
    /// (`MeetingIndicatorStyle.notch`). With the screen-edge style the
    /// companion's edge tab shows the meeting and this stays false.
    var isMeetingRecording = false
    var meetingElapsed: TimeInterval = 0
    var meetingDetectedApp: String?

    // MARK: - Word-learning prompt (interactive confirm / undo)

    private(set) var activeLearningPrompt: WordLearningPrompt?
    private(set) var learningPromptSurface: LearningPromptSurface?
    private(set) var learningPromptCountdown: WordLearningCountdown?
    private(set) var isLearningPromptHovered = false
    @ObservationIgnored var onLearningPromptAction: ((UUID, WordLearningPrompt.Action) -> Void)?
    @ObservationIgnored var onLearningPromptHoverChange: ((Bool) -> Void)?
    var learningWhisperAbsorption: LearningWhisperAbsorption?
    @ObservationIgnored var learningWhisperAbsorptionTask: Task<Void, Never>?
    @ObservationIgnored var learningWhisperAbsorbTail: TimeInterval = MemoryWhisperTimeline.absorbTail

    // MARK: - Command Agent Streaming / Reply sidecar state

    var commandAgentActivity: CommandAgentActivity?
    private(set) var isCommandReplyHovered = false
    @ObservationIgnored private var commandReplyTimeout: Duration = .seconds(8)
    @ObservationIgnored var onCancelCommandRun: (() -> Void)?
    @ObservationIgnored var onDismissCommandReply: (() -> Void)?
    @ObservationIgnored var onCopyCommandReply: (() -> Void)?
    @ObservationIgnored var onPasteCommandReply: (() -> Void)?
    @ObservationIgnored var onOpenCommandReply: ((String?) -> Void)?
    @ObservationIgnored var canPresentHotMicState: (() -> Bool)?

    func presentLearningPrompt(
        _ prompt: WordLearningPrompt,
        on surface: LearningPromptSurface,
        countdown: WordLearningCountdown?
    ) {
        endLearningWhisperAbsorption()
        activeLearningPrompt = prompt
        learningPromptSurface = surface
        learningPromptCountdown = countdown
        isLearningPromptHovered = false
        voiceOverAnnouncer.announce(prompt.accessibilityAnnouncement)
    }

    func updateLearningPrompt(
        _ prompt: WordLearningPrompt,
        countdown: WordLearningCountdown?
    ) {
        guard activeLearningPrompt?.id == prompt.id else { return }
        activeLearningPrompt = prompt
        learningPromptCountdown = countdown
    }

    /// `exit` says how the prompt leaves a liquid-glass surface (see
    /// `settleLearningWhisper`). The other surfaces just drop it.
    func clearLearningPrompt(exit: LearningPromptExit = .cut) {
        settleLearningWhisper(exit: exit)
        activeLearningPrompt = nil
        learningPromptSurface = nil
        learningPromptCountdown = nil
        isLearningPromptHovered = false
    }

    func triggerLearningPromptAction(_ action: WordLearningPrompt.Action, for promptID: UUID) {
        onLearningPromptAction?(promptID, action)
    }

    func setLearningPromptHovered(_ hovered: Bool) {
        guard isLearningPromptHovered != hovered else { return }
        isLearningPromptHovered = hovered
        onLearningPromptHoverChange?(hovered)
    }

    func setCommandThinking(
        agentName: String,
        preset: String?,
        note: String,
        stepCount: Int,
        runId: String
    ) {
        commandAgentActivity = .thinking(
            agentName: agentName,
            preset: preset,
            note: note,
            stepCount: stepCount,
            runId: runId
        )
        setState(.command(stage: .thinking(status: note)))
    }

    func setCommandReply(
        agentName: String,
        preset: String?,
        replyText: String,
        itemId: String,
        success: Bool,
        isLong: Bool
    ) {
        let timeout: Duration = .seconds(isLong ? 12 : 8)
        commandReplyTimeout = timeout
        isCommandReplyHovered = false
        commandAgentActivity = .reply(
            agentName: agentName,
            preset: preset,
            replyText: replyText,
            itemId: itemId,
            success: success,
            isLong: isLong
        )
        applyPresentationRequest(NotchPresentationRequest(
            state: .command(stage: .result(text: replyText, success: success)),
            autoDismiss: NotchAutoDismiss(timeout: timeout, fallback: .idle)
        ))
    }

    func setCommandReplyHovered(_ hovered: Bool) {
        guard isCommandReplyHovered != hovered else { return }
        isCommandReplyHovered = hovered
        guard case .command(.result) = latestState else { return }
        if hovered {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        } else {
            scheduleAutoDismiss(
                NotchAutoDismiss(timeout: commandReplyTimeout, fallback: .idle),
                expectedState: latestState
            )
        }
    }

    func clearCommandActivity() {
        commandAgentActivity = nil
        isCommandReplyHovered = false
    }

    // MARK: - Convenience helpers

    func setState(_ state: NotchOverlayState) {
        applyPresentationRequest(NotchPresentationRequest(state: state))
    }

    func showDone(_ text: String, timeout: Duration = .seconds(4), fallback: NotchOverlayState = .idle) {
        applyPresentationRequest(NotchPresentationRequest(
            state: .done(text: text),
            autoDismiss: NotchAutoDismiss(timeout: timeout, fallback: fallback)
        ))
    }

    func showNotice(_ notice: NotchOverlayState.Notice, timeout: Duration = .seconds(4)) {
        applyPresentationRequest(NotchPresentationRequest(
            state: .notice(notice),
            autoDismiss: NotchAutoDismiss(timeout: timeout, fallback: .idle)
        ))
    }

    /// The last dictation problem, kept after the notch card auto-dismisses so
    /// the menu bar can offer its fix. Cleared when the next recording starts.
    struct LastIssue: Equatable {
        let message: String
        let subtype: NotchOverlayState.ErrorSubtype
        let at: Date
    }
    private(set) var lastIssue: LastIssue?

    /// The last issue while it's still relevant (15 minutes).
    func recentIssue(now: Date = Date()) -> LastIssue? {
        guard let lastIssue, now.timeIntervalSince(lastIssue.at) < 15 * 60 else { return nil }
        return lastIssue
    }

    func clearLastIssue() { lastIssue = nil }

    func setPasteRecovery(_ context: PasteRecoveryContext?) {
        pasteClipboardExpiryTask?.cancel()
        pasteClipboardExpiryTask = nil
        activePasteRecovery = context
        guard let context, let deadline = context.clipboardHoldDeadline else { return }
        let recoveryID = context.id
        let delay = max(0.05, deadline.timeIntervalSinceNow)
        pasteClipboardExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self,
                  !Task.isCancelled,
                  var current = self.activePasteRecovery,
                  current.id == recoveryID,
                  !current.didUserExplicitlyCopy else {
                return
            }
            current.isCopiedToClipboard = false
            current.clipboardHoldDeadline = nil
            self.activePasteRecovery = current
        }
    }

    func markPasteRecoveryCopied() {
        pasteClipboardExpiryTask?.cancel()
        pasteClipboardExpiryTask = nil
        guard var current = activePasteRecovery else { return }
        current.didUserExplicitlyCopy = true
        current.isCopiedToClipboard = true
        current.clipboardHoldDeadline = nil
        activePasteRecovery = current
    }

    func setModelStatus(_ status: PillModelStatus?, autoDismissAfter timeout: Duration? = nil) {
        modelStatusAutoDismissTask?.cancel()
        modelStatusAutoDismissTask = nil
        activeModelStatus = status
        if status != nil { noiseWarning.settle() }
        guard let status, let timeout else { return }
        let statusID = status.id
        modelStatusAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !Task.isCancelled, self.activeModelStatus?.id == statusID else { return }
            self.activeModelStatus = nil
        }
    }

    func clearModelStatus() {
        modelStatusAutoDismissTask?.cancel()
        modelStatusAutoDismissTask = nil
        activeModelStatus = nil
    }

    /// Immediately clears a visible error banner without waiting for the
    /// error-hold minimum duration (used when the user presses the trigger key
    /// again and nothing is blocking a fresh capture).
    func dismissErrorImmediately() {
        clearLastIssue()
        setPasteRecovery(nil)
        guard case .error = state else { return }
        applyPresentationRequest(
            NotchPresentationRequest(state: .idle, bypassesErrorHold: true)
        )
    }

    func showError(_ message: String, subtype: NotchOverlayState.ErrorSubtype = .generic) {
        lastIssue = LastIssue(message: message, subtype: subtype, at: Date())
        let autoDismiss = NotchErrorPresentationPolicy.autoDismiss(for: subtype).map {
            NotchAutoDismiss(timeout: $0, fallback: .idle)
        }
        applyPresentationRequest(NotchPresentationRequest(
            state: .error(message: message, subtype: subtype),
            autoDismiss: autoDismiss
        ))
    }

    func triggerExpression(_ expression: ExpressionType) {
        activeExpression = expression
        expressionVisible = true
        expressionDismissTask?.cancel()
        expressionDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.expressionVisible = false
        }
    }

    func setTargetContext(bundleId: String?, windowTitle: String?, browserURL: String? = nil) {
        targetBundleId = bundleId?.trimmedNilIfEmpty
        targetWindowTitle = windowTitle?.trimmedNilIfEmpty
        targetBrowserURL = browserURL?.trimmedNilIfEmpty
    }

    func clearTargetContext() {
        targetBundleId = nil
        targetWindowTitle = nil
        targetBrowserURL = nil
    }

    func updateRecordingMicrophone(_ info: RecordingMicrophoneInfo?) {
        guard Self.isAudioSessionState(state) else { return }
        recordingMicInfo = info
    }

    // MARK: - Derived properties (used by views)

    var showsHome: Bool {
        homeVisible && isCompactState && !expressionVisible
    }

    var isCompactState: Bool {
        switch structuralState {
        case .idle, .done:
            return true
        default:
            return false
        }
    }

    var isHotMicActive: Bool {
        if case .hotMic = structuralState { return true }
        return false
    }

    var hotMicLiveText: String? {
        if case .hotMic(_, let text) = structuralState { return text }
        return nil
    }

    var voiceMode: String {
        switch structuralState {
        case .idle:
            return "idle"
        case .recording(let mode, _, _):
            switch mode {
            case .dictation: return "listening"
            case .memo:      return "memo"
            case .command:   return "command"
            }
        case .processing:
            return "processing"
        case .done:
            return "success"
        case .notice:
            return "notice"
        case .error:
            return "error"
        case .hotMic:
            return "hotMic"
        case .command:
            return "command"
        }
    }

    var modeLabel: String {
        switch structuralState {
        case .idle:                          return ""
        case .recording(let mode, _, _):
            if let recordingHint = effectiveRecordingHint {
                return recordingHint
            }
            if mode == .dictation, let recordingSelectionLabel {
                return recordingSelectionLabel
            }
            if isRecordingLocked {
                return mode == .memo ? "Memo locked…" : "Locked. Keep talking…"
            }
            switch mode {
            case .dictation: return "Listening…"
            case .memo:      return "Recording memo…"
            case .command:   return "Listening for command…"
            }
        case .processing(_, let stage):     return stage
        case .done:                         return "Done"
        case .notice(let notice):           return notice.title
        case .error(let msg, _):            return msg
        case .hotMic:                       return "Hot mic"
        case .command(let stage):
            switch stage {
            case .listening:          return effectiveRecordingHint ?? "Listening for command…"
            case .thinking(let status): return status
            case .result(let text, _): return text
            }
        }
    }

    var audioLevel: Float {
        liveMeter.audioLevel
    }

    var isCommandThinking: Bool {
        if case .command(.thinking(_)) = structuralState { return true }
        return false
    }

    var processingProgress: Double {
        if case .processing(let p, _) = structuralState { return p }
        return 0
    }

    var doneText: String? {
        if case .done(let text) = structuralState { return text }
        return nil
    }

    var errorSubtype: NotchOverlayState.ErrorSubtype? {
        if case .error(_, let sub) = structuralState { return sub }
        return nil
    }

    var recordingElapsed: TimeInterval {
        liveMeter.recordingElapsed
    }

    var recordingMode: DictationMode? {
        if case .recording(let m, _, _) = structuralState { return m }
        return nil
    }

    var isRecordingLocked: Bool {
        recordingLocked && recordingMode != nil
    }

    /// How this recording is held, in words: press-and-hold (`Holding fn`),
    /// tap-to-toggle (`Tap fn to stop`), Fn+Space or double-tap lock (`Hands-free · fn to stop`),
    /// Fn+Ctrl memo (`Memo · holding fn ⌃`), and Fn+Shift command
    /// (`Command · holding fn ⇧`). The notch and bottom pill draw the key name as a keycap.
    static func recordingHoldLabel(mode: DictationMode, locked: Bool, hotkey: String, hotkeyMode: HotkeyMode) -> String? {
        switch mode {
        case .dictation:
            if locked {
                return "Hands-free · \(hotkey) to stop"
            }
            return hotkeyMode.normalized == .toggle
                ? "Tap \(hotkey) to stop"
                : "Holding \(hotkey)"
        case .memo:
            return locked
                ? "Memo · hands-free · \(hotkey) to stop"
                : "Memo · holding \(hotkey) ⌃"
        case .command:
            return locked
                ? "Command · hands-free · fn to stop"
                : "Command · holding fn ⇧"
        }
    }

    /// When dictation uses an external indicator the notch stays out of the
    /// dictation flow. Errors come out of the chosen indicator (the pill's
    /// error row, the floating micro styles' callout); only the menu bar glyph,
    /// which has no room for one, still sends them to the notch. Command
    /// results and model-ready confirmations still expand at the notch.
    private var isDictationDrawnElsewhere: Bool {
        guard dictationAtBottom, Self.isDictationFlowState(state) else { return false }
        guard dictationUsesMicroIndicator else { return true }
        switch state {
        case .error:
            return dictationMicroIndicatorShowsIssues
        case .command(.result):
            return false
        case .done:
            return !isLocalModelReadyDone
        case .idle, .recording, .processing, .notice, .hotMic,
             .command(.listening), .command(.thinking):
            return true
        }
    }

    /// The meeting ears are on screen: a meeting records with the notch
    /// indicator and nothing else needs the notch right now. Dictation drawn
    /// at the bottom or by a micro indicator leaves the ears in place.
    var showsMeetingStrip: Bool {
        guard isMeetingRecording,
              !expressionVisible,
              !showsHome,
              !isLocalModelReadyDone,
              !showsLearningPromptInNotch else {
            return false
        }
        return isCompactState || isDictationDrawnElsewhere
    }

    func presentationStyle(for overlayMode: OverlayMode) -> NotchPresentationStyle {
        if expressionVisible || showsHome {
            return .panel
        }

        if showsLearningPromptInNotch {
            return overlayMode == .panel ? .panel : .minimal
        }

        if isDictationDrawnElsewhere {
            return isMeetingRecording ? .minimal : .compact
        }

        switch structuralState {
        case .idle:
            // The meeting ears stay beside the notch while a meeting records
            // and the primary dictation state is idle.
            if isMeetingRecording {
                return .minimal
            }
            if activeModelTransfer != nil {
                return overlayMode == .panel ? .panel : .minimal
            }
            return .compact
        case .done:
            return isLocalModelReadyDone || isMeetingRecording ? .minimal : .compact
        case .notice, .error, .recording, .processing, .hotMic, .command:
            return overlayMode == .panel ? .panel : .minimal
        }
    }

    func isOpen(for overlayMode: OverlayMode) -> Bool {
        presentationStyle(for: overlayMode) != .compact
    }

    func preferredSize(for overlayMode: OverlayMode) -> CGSize {
        CGSize(
            width: preferredWidth(for: overlayMode),
            height: preferredHeight(for: overlayMode)
        )
    }

    // MARK: - Private

    static func normalizedStructuralState(_ state: NotchOverlayState) -> NotchOverlayState {
        switch state {
        case .recording(let mode, _, _):
            return .recording(mode: mode, level: 0, elapsed: 0)
        case .hotMic(_, let liveText):
            return .hotMic(level: 0, liveText: liveText)
        case .command(let stage):
            switch stage {
            case .listening:
                return .command(stage: .listening(level: 0, elapsed: 0))
            case .thinking, .result:
                return state
            }
        case .idle, .processing, .done, .notice, .error:
            return state
        }
    }

    private static func extractLiveMeter(from state: NotchOverlayState) -> (level: Float, elapsed: TimeInterval) {
        switch state {
        case .recording(_, let level, let elapsed):
            return (level, elapsed)
        case .hotMic(let level, _):
            return (level, 0)
        case .command(.listening(let level, let elapsed)):
            return (level, elapsed)
        case .idle, .processing, .done, .notice, .error, .command(.thinking), .command(.result):
            return (0, 0)
        }
    }

    private static func isLiveMeterState(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .recording, .hotMic, .command(.listening):
            return true
        case .idle, .processing, .done, .notice, .error, .command(.thinking), .command(.result):
            return false
        }
    }

    private func applyPresentationRequest(_ request: NotchPresentationRequest) {
        switch presentationStateMachine.apply(request, current: structuralState) {
        case .display(let request):
            deferredPresentationTask?.cancel()
            deferredPresentationTask = nil
            display(request)
        case .deferUntil(let date):
            scheduleDeferredPresentation(until: date)
        }
    }

    private func display(_ request: NotchPresentationRequest) {
        let effectiveState = (request.state.isHotMic && canPresentHotMicState?() == false) ? .idle : request.state
        // Keep any existing auto-dismiss countdown intact only for high-frequency
        // meter updates in the same structural state; explicit re-presentations
        // always cancel prior timers so `setState(.notice(n))` clears `showNotice`.
        let preservesTimerForLiveMeterUpdate = request.autoDismiss == nil
            && Self.isLiveMeterState(effectiveState)
            && Self.normalizedStructuralState(effectiveState) == structuralState
        if !preservesTimerForLiveMeterUpdate {
            autoDismissTask?.cancel()
            autoDismissTask = nil
        }
        commitState(effectiveState)

        if let autoDismiss = request.autoDismiss {
            scheduleAutoDismiss(autoDismiss, expectedState: effectiveState)
        }
    }

    private func commitState(_ newState: NotchOverlayState) {
        let oldState = latestState
        latestState = newState
        if case .command = newState {
            // Keep command sidecar state across listening / thinking / result transitions
        } else {
            if commandAgentActivity != nil {
                commandAgentActivity = nil
            }
            if isCommandReplyHovered {
                isCommandReplyHovered = false
            }
        }
        let (level, elapsed) = Self.extractLiveMeter(from: newState)
        if liveMeter.audioLevel != level {
            liveMeter.audioLevel = level
        }
        if liveMeter.recordingElapsed != elapsed {
            liveMeter.recordingElapsed = elapsed
        }

        let newStructural = Self.normalizedStructuralState(newState)
        guard newStructural != structuralState else {
            if Self.listeningAudioLevel(for: newState) != nil {
                updateSilenceTracking(old: oldState, new: newState)
            }
            return
        }
        structuralState = newStructural
        onStateChanged(old: oldState, new: newState)
    }

    private func scheduleAutoDismiss(_ autoDismiss: NotchAutoDismiss, expectedState: NotchOverlayState) {
        let expectedStructural = Self.normalizedStructuralState(expectedState)
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: autoDismiss.timeout)
            guard let self, !Task.isCancelled, self.structuralState == expectedStructural else { return }
            self.setState(autoDismiss.fallback)
        }
    }

    private func scheduleDeferredPresentation(until date: Date) {
        deferredPresentationTask?.cancel()
        deferredPresentationTask = Task { @MainActor [weak self] in
            let delay = max(0, date.timeIntervalSinceNow)
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self,
                  !Task.isCancelled,
                  let request = self.presentationStateMachine.releaseDeferredRequestIfReady(current: self.structuralState)
            else { return }
            self.display(request)
        }
    }

    private func preferredWidth(for overlayMode: OverlayMode) -> CGFloat {
        let closedSize = currentClosedNotchSize()

        if showsHome {
            return NotchSizes.idleOpenWidth
        }

        if expressionVisible && structuralState == .idle {
            return NotchSizes.idleOpenWidth
        }

        switch presentationStyle(for: overlayMode) {
        case .compact:
            return closedSize.width
        case .minimal:
            if showsMeetingStrip {
                return NotchSizes.meetingStripSize(for: closedSize).width
            }
            if showsLearningPromptInNotch {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 460)
            }
            if structuralState == .idle && activeModelTransfer != nil {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 420)
            }
            if isLocalModelReadyDone {
                return NotchSizes.minimalStripWidth(for: closedSize)
            }
            if hasBelowNotchTextRow {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 460)
            }
            if case .error = structuralState {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 460)
            }
            if case .notice = structuralState {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 460)
            }
            return NotchSizes.minimalStripWidth(for: closedSize)
        case .panel:
            return NotchSizes.openWidth
        }
    }

    private func preferredHeight(for overlayMode: OverlayMode) -> CGFloat {
        let closedSize = currentClosedNotchSize()

        if showsHome {
            return NotchSizes.idleOpenHeight
        }

        if expressionVisible && structuralState == .idle {
            return NotchSizes.idleOpenHeight
        }

        switch presentationStyle(for: overlayMode) {
        case .compact:
            // Shave a few points so the overlay tucks fully behind the
            // hardware notch and doesn't peek below it.
            return closedSize.height - 4
        case .minimal:
            if showsMeetingStrip {
                return NotchSizes.meetingStripSize(for: closedSize).height
            }
            if showsLearningPromptInNotch {
                return closedSize.height + 76
            }
            if structuralState == .idle && activeModelTransfer != nil {
                return closedSize.height + 64
            }
            if hasBelowNotchTextRow {
                // Words or a warning above the mode line need a little more room.
                return closedSize.height + NotchSizes.minimalTextRowHeight
                    + (hasRecordingTextAboveMeta ? NotchSizes.recordingMetaLineHeight : 0)
            }
            if case .error = structuralState {
                return closedSize.height + 70
            }
            if case .notice = structuralState {
                return closedSize.height + 70
            }
            return closedSize.height + 1
        case .panel:
            return NotchSizes.openHeight
        }
    }

    private var hasRecordingTextAboveMeta: Bool {
        guard case .recording = state else { return false }
        return recordingLiveText?.trimmedNilIfEmpty != nil
            || effectiveRecordingHint?.trimmedNilIfEmpty != nil
            || recordingSelectionLabel != nil
    }

    private var hasBelowNotchTextRow: Bool {
        if isLocalModelReadyDone {
            return true
        }
        switch structuralState {
        case .command:
            return true
        case .hotMic(_, let liveText):
            return liveText.trimmedNilIfEmpty != nil
        case .recording:
            // Dictation, memos, and commands always show how they're held and which mic.
            return true
        default:
            return false
        }
    }

    var isLocalModelReadyDone: Bool {
        guard case .done(let text) = structuralState else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("Local model ready") == .orderedSame
    }

    private static func isAudioSessionState(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .recording:
            return true
        case .command(let stage):
            switch stage {
            case .listening, .thinking:
                return true
            case .result:
                return false
            }
        case .idle, .processing, .done, .notice, .error, .hotMic:
            return false
        }
    }

    private static func listeningAudioLevel(for state: NotchOverlayState) -> Float? {
        switch state {
        case .recording(_, let level, _):
            return level
        case .command(.listening(let level, _)):
            return level
        default:
            return nil
        }
    }

    private func onStateChanged(old: NotchOverlayState, new: NotchOverlayState) {
        let oldMicName = recordingMicInfo?.name
        switch new {
        case .recording, .command(.listening): break
        default:
            noiseWarning.clear()
            hasRecognizedRecordingSpeech = false
        }

        if Self.isAudioSessionState(new) {
            if !Self.isAudioSessionState(old) {
                recordingMicInfo = micInfoProvider?()
                lastIssue = nil // a new recording supersedes the last problem
            }

            updateRecordingTransientState(for: new)
        } else {
            recordingLocked = false
            recordingHint = nil
            runawayWarningHint = nil
            recordingSelectionWordCount = nil
            recordingLiveText = nil
            recordingMicInfo = nil
            MicSwitcherPopoverController.shared.dismiss()
        }

        updateSilenceTracking(old: old, new: new)

        if case .error(_, subtype: .paste) = new {
            // Keep active paste recovery alive while the persistent paste error is visible.
        } else if activePasteRecovery != nil {
            setPasteRecovery(nil)
        }

        switch new {
        case .error:
            clearModelStatus()
        case .idle, .done:
            if let status = activeModelStatus {
                switch status.kind {
                case .warmingWhileListening, .bufferingAtStop, .downloadingForNext:
                    clearModelStatus()
                case .needsDownload, .unavailable:
                    break
                }
            }
        default:
            if Self.isAudioSessionState(new), !Self.isAudioSessionState(old), activeModelStatus != nil {
                clearModelStatus()
            }
        }

        if case .idle = new {
            clearTargetContext()
        }

        if collapsesWithPoof(old: old, new: new) {
            dismissPoofCount += 1
            lastDismissPoofAt = .now
        }

        announceIfNeeded(old: old, new: new, oldMicName: oldMicName)
    }

    private func updateSilenceTracking(old: NotchOverlayState, new: NotchOverlayState) {
        if let level = Self.listeningAudioLevel(for: new) {
            let now = uptimeProvider()
            if Self.listeningAudioLevel(for: old) == nil {
                silenceTracker.beginSession(at: now)
            }
            let dimmed = silenceTracker.record(level: level, at: now)
            if isAudioInputSilent != dimmed {
                isAudioInputSilent = dimmed
            }
            if dimmed {
                cancelSilenceCheckTask()
            } else if silenceCheckTask == nil, let sleep = silenceCheckSleep {
                silenceCheckGeneration &+= 1
                let generation = silenceCheckGeneration
                silenceCheckTask = Task { @MainActor [weak self] in
                    defer {
                        if let self, self.silenceCheckGeneration == generation {
                            self.silenceCheckTask = nil
                        }
                    }
                    while !Task.isCancelled {
                        let wait: TimeInterval? = {
                            guard let self,
                                  self.silenceCheckGeneration == generation,
                                  Self.listeningAudioLevel(for: self.state) != nil else {
                                return nil
                            }
                            let now = self.uptimeProvider()
                            let reference = self.silenceTracker.lastAudibleAt
                                ?? self.silenceTracker.sessionStartedAt
                                ?? now
                            return max(0.05, RecordingSilenceTracker.dimDelay - max(0, now - reference))
                        }()
                        guard let wait else { break }
                        do {
                            try await sleep(wait)
                        } catch {
                            break
                        }
                        guard !Task.isCancelled,
                              let self,
                              self.silenceCheckGeneration == generation,
                              Self.listeningAudioLevel(for: self.state) != nil else {
                            break
                        }
                        if self.silenceTracker.evaluate(at: self.uptimeProvider()) {
                            if !self.isAudioInputSilent {
                                self.isAudioInputSilent = true
                            }
                            self.silenceCheckTask = nil
                            break
                        }
                    }
                }
            }
        } else {
            cancelSilenceCheckTask()
            silenceTracker.reset()
            if isAudioInputSilent {
                isAudioInputSilent = false
            }
        }
    }

    private func cancelSilenceCheckTask() {
        silenceCheckGeneration &+= 1
        silenceCheckTask?.cancel()
        silenceCheckTask = nil
    }

    /// True when an open session notch (recording, processing, …) shrinks back
    /// to the closed notch. Errors dismiss without the flourish, and `.done` →
    /// `.idle` is already closed, so "Pasted!" poofs once, not twice.
    private func collapsesWithPoof(old: NotchOverlayState, new: NotchOverlayState) -> Bool {
        if dictationAtBottom && Self.isDictationFlowState(old) {
            return false
        }

        switch old {
        case .recording, .processing, .notice, .hotMic, .command:
            break
        case .idle, .done, .error:
            return false
        }

        switch new {
        case .idle:
            return !isMeetingRecording
        case .done:
            return !isLocalModelReadyDone
        case .recording, .processing, .notice, .error, .hotMic, .command:
            return false
        }
    }

    /// VoiceOver has no other signal for these transitions — the notch is purely
    /// visual and the audio cues are undifferentiated tones. Only announce when the
    /// spoken text actually changes, so the ~20 Hz `.recording` level updates and
    /// processing progress ticks stay silent.
    private func announceIfNeeded(old: NotchOverlayState, new: NotchOverlayState, oldMicName: String?) {
        guard let message = Self.announcement(for: new, micName: recordingMicInfo?.name),
              message != Self.announcement(for: old, micName: oldMicName) else { return }

        if case .error = new {
            voiceOverAnnouncer.announce(message, priority: .high)
        } else {
            voiceOverAnnouncer.announce(message)
        }
    }

    /// Short spoken form of a state, or nil when there is nothing worth saying.
    static func announcement(for state: NotchOverlayState, micName: String? = nil) -> String? {
        let trimmedMic = micName?.trimmedNilIfEmpty
        switch state {
        case .recording(let mode, _, _):
            switch mode {
            case .dictation:
                if let trimmedMic {
                    return "Listening on \(trimmedMic)"
                }
                return "Recording"
            case .memo:
                if let trimmedMic {
                    return "Recording memo on \(trimmedMic)"
                }
                return "Recording memo"
            case .command:
                if let trimmedMic {
                    return "Listening for command on \(trimmedMic)"
                }
                return "Listening for command"
            }
        case .processing(_, let stage):
            if stage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("opening microphone") {
                return nil
            }
            return "Transcribing"
        case .done(let text):
            return text.trimmedNilIfEmpty
        case .error(let message, _):
            return message.trimmedNilIfEmpty
        case .command(let stage):
            switch stage {
            case .listening:
                if let trimmedMic {
                    return "Listening for command on \(trimmedMic)"
                }
                return "Listening for command"
            case .thinking, .result:
                return nil
            }
        case .idle, .notice, .hotMic:
            return nil
        }
    }

    func showHotMicDone(_ text: String) {
        showDone(text, timeout: .seconds(1.5), fallback: .hotMic(level: 0, liveText: ""))
    }
}

extension NotchOverlayState.CommandStage {
    var isListening: Bool {
        if case .listening = self { return true }
        return false
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
