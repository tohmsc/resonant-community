import Foundation
import Observation

/// Coordinates queued and active interactive word-learning prompts across the
/// notch, bottom pill, and floating indicator popovers.
@MainActor
final class WordLearningPromptCoordinator {
    private let notchCoordinator: NotchCoordinator
    private let surfaceProvider: @MainActor () -> LearningPromptSurface
    let promptDuration: TimeInterval
    private let feedbackDuration: TimeInterval
    let now: () -> Date

    let onSuggestionPresented: (@MainActor (WordLearningPair, LearningPromptSurface) -> Void)?
    private let onConfirm: (@MainActor (WordLearningPair, LearningPromptSurface) -> Void)?
    private let onDeny: (@MainActor (WordLearningPair, LearningPromptSurface) -> Void)?
    let onUndo: (@MainActor ([WordLearningPair], LearningPromptSurface) -> Void)?
    private let onDismiss: (@MainActor (WordLearningPrompt, WordLearningPrompt.DismissReason, LearningPromptSurface) -> Void)?
    var whispers: MemoryWhisperHooks

    var queue = WordLearningPromptQueue()
    private(set) var activePrompt: WordLearningPrompt?
    private(set) var activeSurface: LearningPromptSurface?
    private var countdown: WordLearningCountdown?

    private var autoDismissTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var burstRetryTask: Task<Void, Never>?
    private var isStarted = false
    private var isObservingNotchState = false
    private var observationGeneration: UInt64 = 0

    init(
        notchCoordinator: NotchCoordinator,
        surfaceProvider: @escaping @MainActor () -> LearningPromptSurface,
        promptDuration: TimeInterval = WordLearningPrompt.defaultDuration,
        feedbackDuration: TimeInterval = WordLearningPrompt.feedbackDisplayDuration,
        now: @escaping () -> Date = Date.init,
        onSuggestionPresented: (@MainActor (WordLearningPair, LearningPromptSurface) -> Void)? = nil,
        onConfirm: (@MainActor (WordLearningPair, LearningPromptSurface) -> Void)? = nil,
        onDeny: (@MainActor (WordLearningPair, LearningPromptSurface) -> Void)? = nil,
        onUndo: (@MainActor ([WordLearningPair], LearningPromptSurface) -> Void)? = nil,
        onDismiss: (@MainActor (WordLearningPrompt, WordLearningPrompt.DismissReason, LearningPromptSurface) -> Void)? = nil,
        whispers: MemoryWhisperHooks = MemoryWhisperHooks()
    ) {
        self.notchCoordinator = notchCoordinator
        self.surfaceProvider = surfaceProvider
        self.promptDuration = max(0, promptDuration)
        self.feedbackDuration = max(0, feedbackDuration)
        self.now = now
        self.onSuggestionPresented = onSuggestionPresented
        self.onConfirm = onConfirm
        self.onDeny = onDeny
        self.onUndo = onUndo
        self.onDismiss = onDismiss
        self.whispers = whispers
    }

    var pendingCountForTesting: Int {
        queue.pending.count
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        notchCoordinator.onLearningPromptAction = { [weak self] promptID, action in
            self?.handleAction(action, promptID: promptID)
        }
        notchCoordinator.onLearningPromptHoverChange = { [weak self] hovered in
            self?.setHovered(hovered)
        }
        handleNotchStateChanged()
        ensureObservingNotchStateIfNeeded()
    }

    func teardown() {
        isStarted = false
        observationGeneration &+= 1
        isObservingNotchState = false
        cancelAllTasks()
        notchCoordinator.onLearningPromptAction = nil
        notchCoordinator.onLearningPromptHoverChange = nil
        clearActiveState()
    }

    func clear() {
        cancelAllTasks()
        queue.clear()
        clearActiveState()
    }

    @discardableResult
    func enqueueSuggestion(spoken: String, written: String) -> Bool {
        let queued = queue.enqueueSuggestion(
            spoken: spoken,
            written: written,
            activePrompt: activePrompt,
            duration: promptDuration,
            now: now()
        )
        if queued {
            flushIfPossible()
            ensureObservingNotchStateIfNeeded()
        }
        return queued
    }

    @discardableResult
    func enqueueAutoLearned(spoken: String?, written: String) -> Bool {
        let queued = queue.enqueueAutoLearned(
            spoken: spoken,
            written: written,
            activePrompt: activePrompt,
            duration: promptDuration,
            now: now()
        )
        if queued {
            flushIfPossible()
            ensureObservingNotchStateIfNeeded()
        }
        return queued
    }

    func canPromptSuggestion(spoken: String) -> Bool {
        queue.canPromptSuggestion(spoken: spoken, now: now())
    }

    func handleAction(_ action: WordLearningPrompt.Action, promptID: UUID) {
        guard let currentPrompt = activePrompt,
              currentPrompt.id == promptID,
              let currentSurface = activeSurface else {
            return
        }

        switch action {
        case .dismiss(let reason):
            guard reason == .preempted || currentPrompt.feedback.isActive else { return }
            autoDismissTask?.cancel()
            autoDismissTask = nil
            feedbackTask?.cancel()
            feedbackTask = nil
            let shouldNotifyDismiss = currentPrompt.feedback.isActive
            clearActiveState(exit: currentPrompt.exitWhenDismissed(for: reason))
            if shouldNotifyDismiss {
                onDismiss?(currentPrompt, reason, currentSurface)
            }
            if reason != .preempted {
                flushIfPossible()
            }

        case .confirm:
            guard currentPrompt.feedback.isActive,
                  case .confirmSuggestion(let pair) = currentPrompt.kind else {
                return
            }
            autoDismissTask?.cancel()
            autoDismissTask = nil
            countdown = nil
            var updated = currentPrompt
            updated.feedback = .confirmed(label: "Saved")
            activePrompt = updated
            notchCoordinator.updateLearningPrompt(updated, countdown: nil)
            onConfirm?(pair, currentSurface)
            scheduleFeedbackDismiss(for: currentPrompt.id)

        case .deny:
            guard currentPrompt.feedback.isActive,
                  case .confirmSuggestion(let pair) = currentPrompt.kind else {
                return
            }
            autoDismissTask?.cancel()
            autoDismissTask = nil
            feedbackTask?.cancel()
            feedbackTask = nil
            clearActiveState(exit: .recede)
            onDeny?(pair, currentSurface)
            flushIfPossible()

        case .undo:
            guard currentPrompt.feedback.isActive, currentPrompt.isUndoable else {
                return
            }
            autoDismissTask?.cancel()
            autoDismissTask = nil
            countdown = nil
            var updated = currentPrompt
            updated.feedback = .undone(label: "Undone")
            activePrompt = updated
            notchCoordinator.updateLearningPrompt(updated, countdown: nil)
            notifyUndone(currentPrompt, on: currentSurface)
            scheduleFeedbackDismiss(for: currentPrompt.id)
        }
    }

    func setHovered(_ hovered: Bool) {
        guard let currentPrompt = activePrompt,
              currentPrompt.feedback.isActive,
              var currentCountdown = countdown else {
            return
        }
        let currentNow = now()
        if hovered {
            guard !currentCountdown.isPaused else { return }
            autoDismissTask?.cancel()
            autoDismissTask = nil
            currentCountdown.pause(at: currentNow)
            countdown = currentCountdown
            notchCoordinator.updateLearningPrompt(currentPrompt, countdown: currentCountdown)
        } else {
            guard currentCountdown.isPaused else { return }
            currentCountdown.resume(at: currentNow)
            countdown = currentCountdown
            notchCoordinator.updateLearningPrompt(currentPrompt, countdown: currentCountdown)
            scheduleAutoDismiss(for: currentPrompt.id, after: currentCountdown.remaining(at: currentNow))
        }
    }

    // MARK: - Lifecycle & scheduling

    private var isNotchReadyForPrompt: Bool {
        notchCoordinator.state == .idle
            && !notchCoordinator.expressionVisible
            && !notchCoordinator.showsHome
    }

    func ensureObservingNotchStateIfNeeded() {
        guard isStarted, !isObservingNotchState else { return }
        guard activePrompt != nil || !queue.pending.isEmpty else { return }
        isObservingNotchState = true
        let generation = observationGeneration
        withObservationTracking {
            _ = notchCoordinator.state
            _ = notchCoordinator.expressionVisible
            _ = notchCoordinator.showsHome
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observationGeneration == generation else { return }
                self.isObservingNotchState = false
                guard self.isStarted else { return }
                self.handleNotchStateChanged()
                self.ensureObservingNotchStateIfNeeded()
            }
        }
    }

    private func handleNotchStateChanged() {
        if isNotchReadyForPrompt {
            flushIfPossible()
        } else {
            preemptActivePromptIfNeeded()
        }
    }

    private func preemptActivePromptIfNeeded() {
        guard let activePrompt else { return }
        handleAction(.dismiss(reason: .preempted), promptID: activePrompt.id)
    }

    func flushIfPossible() {
        guard isStarted else { return }
        guard isNotchReadyForPrompt else {
            preemptActivePromptIfNeeded()
            return
        }
        guard activePrompt == nil else { return }

        let currentNow = now()
        guard var next = queue.dequeueNext(now: currentNow) else {
            scheduleBurstRetryIfNeeded(now: currentNow)
            return
        }

        burstRetryTask?.cancel()
        burstRetryTask = nil

        let surface = whispers.place(&next, on: surfaceProvider())
        let initialCountdown = WordLearningCountdown(duration: next.duration, now: currentNow)
        activePrompt = next
        activeSurface = surface
        countdown = initialCountdown

        if case .confirmSuggestion(let pair) = next.kind {
            queue.markSuggestionPresented(spoken: pair.spoken, now: currentNow)
        }
        notchCoordinator.presentLearningPrompt(next, on: surface, countdown: initialCountdown)
        notePresented(next, on: surface, at: currentNow)

        scheduleAutoDismiss(for: next.id, after: next.duration)
    }

    private func scheduleAutoDismiss(for promptID: UUID, after seconds: TimeInterval) {
        autoDismissTask?.cancel()
        let nanos = UInt64(max(0, seconds) * 1_000_000_000)
        autoDismissTask = Task { @MainActor [weak self] in
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard let self, !Task.isCancelled else { return }
            self.autoDismissTask = nil
            self.handleAction(.dismiss(reason: .timeout), promptID: promptID)
        }
    }

    private func scheduleFeedbackDismiss(for promptID: UUID) {
        feedbackTask?.cancel()
        let nanos = UInt64(feedbackDuration * 1_000_000_000)
        feedbackTask = Task { @MainActor [weak self] in
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard let self, !Task.isCancelled else { return }
            self.feedbackTask = nil
            self.finishFeedback(for: promptID)
        }
    }

    private func finishFeedback(for promptID: UUID) {
        guard let finished = activePrompt, finished.id == promptID else { return }
        clearActiveState(exit: finished.exitAfterFeedback)
        flushIfPossible()
    }

    private func scheduleBurstRetryIfNeeded(now currentNow: Date) {
        burstRetryTask?.cancel()
        burstRetryTask = nil
        guard let delay = queue.nextSuggestionRetryDelay(now: currentNow) else { return }
        let nanos = UInt64(max(0, delay) * 1_000_000_000)
        burstRetryTask = Task { @MainActor [weak self] in
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard let self, !Task.isCancelled else { return }
            self.burstRetryTask = nil
            self.flushIfPossible()
        }
    }

    private func cancelAllTasks() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        feedbackTask?.cancel()
        feedbackTask = nil
        burstRetryTask?.cancel()
        burstRetryTask = nil
    }

    private func clearActiveState(exit: LearningPromptExit = .cut) {
        activePrompt = nil
        activeSurface = nil
        countdown = nil
        notchCoordinator.clearLearningPrompt(exit: exit)
    }
}
