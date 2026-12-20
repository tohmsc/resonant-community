import AppKit
import Foundation

/// How a learning prompt leaves its surface.
enum LearningPromptExit: Equatable, Sendable {
    /// Cut short by something more urgent (a dictation starting): gone at once.
    case cut
    /// Taken back or left unanswered: its drop flows back in, nothing more.
    case recede
    /// Kept: its drop flows back in and the indicator answers with a pulse.
    case absorb
}

/// When each beat of a liquid whisper happens, in seconds from the moment it
/// comes out of the indicator.
enum MemoryWhisperTimeline {
    /// The muted spoken form resolves into the written one.
    static let morphAt: TimeInterval = 0.4
    /// A passive whisper flows back into the indicator.
    static let absorbAt: TimeInterval = WordLearningPrompt.passiveWhisperDuration
    /// From the start of the absorb to the indicator's pulse.
    static let pulseDelay: TimeInterval = 0.12
    /// The pulse a caret-side whisper sets off waits for its drift.
    static let caretPulseDelay: TimeInterval = 0.2
    static let pulseDuration: TimeInterval = 0.25
    /// How long the indicator stays for the absorb and its pulse once the
    /// whisper itself is gone.
    static let absorbTail: TimeInterval = 0.66

    /// Waits for the morph beat. False when the wait was cancelled first.
    static func waitForMorph() async -> Bool {
        do {
            try await Task.sleep(for: .seconds(morphAt))
        } catch {
            return false
        }
        return !Task.isCancelled
    }
}

/// What `AppState` keeps for memory whispers.
@MainActor
final class MemoryWhisperWiring {
    /// The caret that was just edited, read when a post-paste learning
    /// fired: where a memory whisper comes out on the liquid-glass indicators.
    var caret: (rect: CGRect, capturedAt: Date)?
    /// The capsule that comes out beside that caret.
    let caretPresenter = CursorMemoryWhisperPresenter()
    var resetGeneration: UInt64 = 0
    var caretReader: (@MainActor (CGFloat) async -> CGRect?)?
}

extension WordLearningPrompt {
    /// How long a passive whisper stays out on the Glass Circle and caret
    /// surfaces before it is absorbed (`MemoryWhisperTimeline.absorbAt`).
    static let passiveWhisperDuration: TimeInterval = 2.8
    /// Longer passive hold on the Glass Pill so learned words and multi-word
    /// edits are comfortable to read and undo (matches Windows 4.2 s).
    static let glassPillPassiveDuration: TimeInterval = 4.2

    /// Nothing is asked of you: it shows, and goes by itself.
    var isPassive: Bool { !isSuggestion }

    /// The memory this prompt carries when it is not a dictionary word.
    var memoryNote: MemoryNote? {
        if case .memory(let note) = kind { return note }
        return nil
    }

    /// True when Undo takes this prompt's learning back.
    var isUndoable: Bool {
        switch kind {
        case .confirmSuggestion: return false
        case .autoLearned: return true
        case .memory(let note): return note.isReversible
        }
    }

    /// The `kind` property of `dictionary_learn_prompt_dismissed`.
    var analyticsKind: String {
        if isSuggestion { return "suggestion" }
        if let memoryNote { return "memory_\(memoryNote.signal.rawValue)" }
        return "auto_learned"
    }

    /// The same prompt with another time on screen (the liquid-glass
    /// surfaces hold a passive whisper for less than a card).
    func withDuration(_ duration: TimeInterval) -> WordLearningPrompt {
        WordLearningPrompt(id: id, kind: kind, duration: duration, createdAt: createdAt, feedback: feedback)
    }
}

extension MemoryWhisperNoveltyLedger {
    /// Removes a single note from the ledger (for example after Undo succeeds)
    /// while leaving the voiceprint entry untouched.
    func remove(_ note: MemoryNote) {
        var entries = shownAt
        guard entries.removeValue(forKey: note.noveltyKey) != nil else { return }
        defaults.set(entries, forKey: storageKey)
    }

    /// Removes persisted entries for a specific signal (never removing `.voiceprint`).
    func removeAll(signal: MemoryNote.Signal) {
        guard signal != .voiceprint else { return }
        let prefix = "\(signal.rawValue):"
        var entries = shownAt
        let beforeCount = entries.count
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        guard entries.count != beforeCount else { return }
        defaults.set(entries, forKey: storageKey)
    }
}

extension WordLearningPromptCoordinator {
    func canPresentPendingPrompt() -> Bool {
        whispers.canPresent?() ?? true
    }

    func observePresentationDependencies() {
        _ = notchCoordinator.state
        _ = notchCoordinator.expressionVisible
        _ = notchCoordinator.showsHome
        _ = canPresentPendingPrompt()
    }

    func handlePresentationStateChanged() {
        guard canPresentPendingPrompt() else {
            clear()
            return
        }
        if isNotchReadyForPrompt {
            flushIfPossible()
        } else {
            preemptActivePromptIfNeeded()
        }
    }

    func prepareForFlush() -> Bool {
        guard canPresentPendingPrompt() else {
            clear()
            return false
        }
        guard isStarted, activePrompt == nil else { return false }
        guard isNotchReadyForPrompt else {
            preemptActivePromptIfNeeded()
            return false
        }
        return true
    }

    func ensureActionAllowed(_ action: WordLearningPrompt.Action) -> Bool {
        if case .dismiss(let reason) = action, reason == .preempted { return true }
        guard canPresentPendingPrompt() else {
            clear()
            return false
        }
        return true
    }

    func handleUndoAction(currentPrompt: WordLearningPrompt, currentSurface: LearningPromptSurface) {
        guard currentPrompt.feedback.isActive,
              currentPrompt.isUndoable,
              pendingUndoPromptID != currentPrompt.id else {
            return
        }
        autoDismissTask?.cancel()
        autoDismissTask = nil
        countdown = nil

        if runAsyncUndoIfConfigured(for: currentPrompt, surface: currentSurface) {
            return
        }

        var updated = currentPrompt
        updated.feedback = .undone(label: "Undone")
        activePrompt = updated
        notchCoordinator.updateLearningPrompt(updated, countdown: nil)
        notifyUndone(currentPrompt, on: currentSurface)
        scheduleFeedbackDismiss(for: currentPrompt.id)
    }

    private func runAsyncUndoIfConfigured(
        for prompt: WordLearningPrompt,
        surface: LearningPromptSurface
    ) -> Bool {
        switch prompt.kind {
        case .memory(let note):
            guard let handler = whispers.onUndoMemoryAsync else { return false }
            startAsyncUndo(for: prompt) { await handler(note, surface) }
            return true
        case .autoLearned(let pairs):
            guard let handler = whispers.onUndoAutoLearnedAsync else { return false }
            startAsyncUndo(for: prompt) { await handler(pairs, surface) }
            return true
        case .confirmSuggestion:
            return false
        }
    }

    private func startAsyncUndo(
        for prompt: WordLearningPrompt,
        operation: @escaping @MainActor () async -> Bool
    ) {
        pendingUndoPromptID = prompt.id
        Task { @MainActor [weak self] in
            let succeeded = await operation()
            guard let self,
                  self.activePrompt?.id == prompt.id,
                  self.pendingUndoPromptID == prompt.id else {
                return
            }
            self.pendingUndoPromptID = nil
            guard self.canPresentPendingPrompt() else {
                self.clear()
                return
            }
            if succeeded {
                var updated = prompt
                updated.feedback = .undone(label: "Undone")
                self.activePrompt = updated
                self.notchCoordinator.updateLearningPrompt(updated, countdown: nil)
                self.scheduleFeedbackDismiss(for: prompt.id)
            } else {
                self.clearActiveState(exit: .recede)
                self.flushIfPossible()
            }
        }
    }

    func startAsyncConfirm(
        for prompt: WordLearningPrompt,
        operation: @escaping @MainActor () async -> Bool
    ) {
        pendingConfirmPromptID = prompt.id
        pendingConfirmTask?.cancel()
        pendingConfirmTask = Task { @MainActor [weak self] in
            let succeeded = await operation()
            guard !Task.isCancelled,
                  let self,
                  self.activePrompt?.id == prompt.id,
                  self.pendingConfirmPromptID == prompt.id else {
                return
            }
            self.pendingConfirmPromptID = nil
            self.pendingConfirmTask = nil
            guard self.canPresentPendingPrompt() else {
                self.clear()
                return
            }
            if succeeded {
                var updated = prompt
                updated.feedback = .confirmed(label: "Saved")
                self.activePrompt = updated
                self.notchCoordinator.updateLearningPrompt(updated, countdown: nil)
                self.scheduleFeedbackDismiss(for: prompt.id)
            } else {
                self.clearActiveState(exit: .recede)
                self.flushIfPossible()
            }
        }
    }
}
