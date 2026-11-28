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

struct RecordingMicrophoneInfo: Equatable, Sendable {
    let name: String
    let reason: String?
    let isFallback: Bool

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

        return RecordingMicrophoneInfo(name: trimmedName, reason: reason, isFallback: usesFallback)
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

/// Central state for the notch overlay. NotchWindowManager and NotchContentView observe this.
/// No IPC — driven directly by AppState.
@MainActor
@Observable
final class NotchCoordinator {

    // MARK: - Primary state

    private(set) var state: NotchOverlayState = .idle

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
    var recordingHint: String?
    /// The microphone this recording captures from, read when it starts.
    var recordingMicInfo: RecordingMicrophoneInfo?
    var recordingMicName: String? { recordingMicInfo?.name }
    var micInfoProvider: (() -> RecordingMicrophoneInfo?)?
    private(set) var isAudioInputSilent = false
    /// Dictation is drawn by the bottom-of-screen pill instead of the notch.
    var dictationAtBottom = false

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
    var recordingLiveText: String?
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
    private var autoDismissTask: Task<Void, Never>?
    private var deferredPresentationTask: Task<Void, Never>?
    private var expressionDismissTask: Task<Void, Never>?
    private var presentationStateMachine = NotchPresentationStateMachine()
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

    var isMeetingRecording = false
    var meetingElapsed: TimeInterval = 0
    var meetingDetectedApp: String?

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

    func showError(_ message: String, subtype: NotchOverlayState.ErrorSubtype = .generic) {
        lastIssue = LastIssue(message: message, subtype: subtype, at: Date())
        applyPresentationRequest(NotchPresentationRequest(
            state: .error(message: message, subtype: subtype),
            autoDismiss: NotchAutoDismiss(
                timeout: NotchErrorPresentationPolicy.autoDismissDuration(for: subtype),
                fallback: .idle
            )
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
        switch state {
        case .idle, .done:
            return true
        default:
            return false
        }
    }

    var isHotMicActive: Bool {
        if case .hotMic = state { return true }
        return false
    }

    var hotMicLiveText: String? {
        if case .hotMic(_, let text) = state { return text }
        return nil
    }

    var voiceMode: String {
        switch state {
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
        switch state {
        case .idle:                          return ""
        case .recording(let mode, _, _):
            if let recordingHint {
                return recordingHint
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
            case .listening:          return "Listening for command…"
            case .awaitingFollowUp(_, _, let status): return status
            case .thinking(let status): return status
            case .result(let text, _): return text
            }
        }
    }

    var audioLevel: Float {
        if case .recording(_, let level, _) = state { return level }
        if case .hotMic(let level, _) = state { return level }
        if case .command(.listening(let level, _)) = state { return level }
        if case .command(.awaitingFollowUp(let level, _, _)) = state { return level }
        return 0
    }

    var isCommandThinking: Bool {
        if case .command(.thinking(_)) = state { return true }
        return false
    }

    var processingProgress: Double {
        if case .processing(let p, _) = state { return p }
        return 0
    }

    var doneText: String? {
        if case .done(let text) = state { return text }
        return nil
    }

    var errorSubtype: NotchOverlayState.ErrorSubtype? {
        if case .error(_, let sub) = state { return sub }
        return nil
    }

    var recordingElapsed: TimeInterval {
        if case .recording(_, _, let t) = state { return t }
        if case .command(.listening(_, let t)) = state { return t }
        if case .command(.awaitingFollowUp(_, let t, _)) = state { return t }
        return 0
    }

    var recordingMode: DictationMode? {
        if case .recording(let m, _, _) = state { return m }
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

    func presentationStyle(for overlayMode: OverlayMode) -> NotchPresentationStyle {
        if expressionVisible || showsHome {
            return .panel
        }

        // With the bottom pill on, dictation shows there and the notch stays closed.
        if dictationAtBottom, Self.isDictationFlowState(state) {
            return .compact
        }

        switch state {
        case .idle:
            // Show the meeting recording strip when a meeting is being recorded
            // but the primary dictation state is idle.
            if isMeetingRecording {
                return .minimal
            }
            return .compact
        case .done:
            return isLocalModelReadyDone ? .minimal : .compact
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

    private func applyPresentationRequest(_ request: NotchPresentationRequest) {
        switch presentationStateMachine.apply(request, current: state) {
        case .display(let request):
            deferredPresentationTask?.cancel()
            deferredPresentationTask = nil
            display(request)
        case .deferUntil(let date):
            scheduleDeferredPresentation(until: date)
        }
    }

    private func display(_ request: NotchPresentationRequest) {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        commitState(request.state)

        if let autoDismiss = request.autoDismiss {
            scheduleAutoDismiss(autoDismiss, expectedState: request.state)
        }
    }

    private func commitState(_ newState: NotchOverlayState) {
        let oldState = state
        state = newState
        onStateChanged(old: oldState, new: newState)
    }

    private func scheduleAutoDismiss(_ autoDismiss: NotchAutoDismiss, expectedState: NotchOverlayState) {
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: autoDismiss.timeout)
            guard let self, !Task.isCancelled, self.state == expectedState else { return }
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
                  let request = self.presentationStateMachine.releaseDeferredRequestIfReady(current: self.state)
            else { return }
            self.display(request)
        }
    }

    private func preferredWidth(for overlayMode: OverlayMode) -> CGFloat {
        let closedSize = currentClosedNotchSize()

        if showsHome {
            return NotchSizes.idleOpenWidth
        }

        if expressionVisible && state == .idle {
            return NotchSizes.idleOpenWidth
        }

        switch presentationStyle(for: overlayMode) {
        case .compact:
            return closedSize.width
        case .minimal:
            if isLocalModelReadyDone {
                return NotchSizes.minimalStripWidth(for: closedSize)
            }
            if hasBelowNotchTextRow {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 460)
            }
            if case .error = state {
                return max(NotchSizes.minimalStripWidth(for: closedSize), 460)
            }
            if case .notice = state {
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

        if expressionVisible && state == .idle {
            return NotchSizes.idleOpenHeight
        }

        switch presentationStyle(for: overlayMode) {
        case .compact:
            // Shave a few points so the overlay tucks fully behind the
            // hardware notch and doesn't peek below it.
            return closedSize.height - 4
        case .minimal:
            if hasBelowNotchTextRow {
                // Words or a warning above the mode line need a little more room.
                return closedSize.height + NotchSizes.minimalTextRowHeight
                    + (hasRecordingTextAboveMeta ? NotchSizes.recordingMetaLineHeight : 0)
            }
            if case .error = state {
                return closedSize.height + 70
            }
            if case .notice = state {
                return closedSize.height + 70
            }
            return closedSize.height + 1
        case .panel:
            return NotchSizes.openHeight
        }
    }

    private var hasRecordingTextAboveMeta: Bool {
        guard case .recording = state else { return false }
        return recordingLiveText?.trimmedNilIfEmpty != nil || recordingHint?.trimmedNilIfEmpty != nil
    }

    private var hasBelowNotchTextRow: Bool {
        if isMeetingRecording && isCompactState {
            return true
        }
        if isLocalModelReadyDone {
            return true
        }
        switch state {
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
        guard case .done(let text) = state else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("Local model ready") == .orderedSame
    }

    private static func isAudioSessionState(_ state: NotchOverlayState) -> Bool {
        switch state {
        case .recording:
            return true
        case .command(let stage):
            switch stage {
            case .listening, .awaitingFollowUp, .thinking:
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
        case .command(.awaitingFollowUp(let level, _, _)):
            return level
        default:
            return nil
        }
    }

    private func onStateChanged(old: NotchOverlayState, new: NotchOverlayState) {
        let oldMicName = recordingMicInfo?.name

        if Self.isAudioSessionState(new) {
            if !Self.isAudioSessionState(old) {
                recordingMicInfo = micInfoProvider?()
                lastIssue = nil // a new recording supersedes the last problem
            }

            if case .recording = new {
                // Preserve lock state, hint, and live text across recording updates.
            } else {
                recordingLocked = false
                recordingHint = nil
                recordingLiveText = nil
            }
        } else {
            recordingLocked = false
            recordingHint = nil
            recordingLiveText = nil
            recordingMicInfo = nil
        }

        updateSilenceTracking(old: old, new: new)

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
            case .thinking, .awaitingFollowUp, .result:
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
        if case .awaitingFollowUp = self { return true }
        return false
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
