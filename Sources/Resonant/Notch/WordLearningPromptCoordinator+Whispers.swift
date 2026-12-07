import Foundation

/// What the app wires into `WordLearningPromptCoordinator` for the quieter
/// memories. Settable after init: the app sets these once its indicators
/// exist.
struct MemoryWhisperHooks {
    var onMemoryPresented: (@MainActor (MemoryNote, LearningPromptSurface) -> Void)?
    var onUndoMemory: (@MainActor (MemoryNote, LearningPromptSurface) -> Void)?
    /// Caps how often the quieter memories may show. Nil: no caps.
    var noveltyLedger: MemoryWhisperNoveltyLedger?
    /// How long a passive whisper holds on a surface, when that differs
    /// from the coordinator's prompt duration (the liquid-glass surfaces
    /// are briefer).
    var passiveDurationProvider: (@MainActor (LearningPromptSurface) -> TimeInterval?)?
    /// Lets a prompt leave the indicator's own surface for a better one
    /// (the caret that was just edited).
    var surfaceOverride: (@MainActor (WordLearningPrompt, LearningPromptSurface) -> LearningPromptSurface)?

    /// Where `prompt` is shown, given the indicator's own surface, and for
    /// how long: a passive whisper takes the surface's shorter hold.
    @MainActor
    func place(_ prompt: inout WordLearningPrompt, on base: LearningPromptSurface) -> LearningPromptSurface {
        var surface = base
        if let surfaceOverride {
            surface = surfaceOverride(prompt, base)
        }
        if prompt.isPassive, let hold = passiveDurationProvider?(surface) {
            prompt = prompt.withDuration(hold)
        }
        return surface
    }
}

extension WordLearningPrompt {
    /// How this prompt leaves when it is dismissed. What was learned stays
    /// learned when a passive whisper runs out or is closed: it goes back
    /// into the indicator. A question left unanswered, or anything cut
    /// short, just goes.
    func exitWhenDismissed(for reason: DismissReason) -> LearningPromptExit {
        if reason == .preempted {
            return .cut
        }
        return isPassive && feedback.isActive ? .absorb : .recede
    }

    /// How this prompt leaves once its answer has been shown: "Saved" goes
    /// into the indicator; "Undone" was taken back.
    var exitAfterFeedback: LearningPromptExit {
        if case .confirmed = feedback { return .absorb }
        return .recede
    }
}

extension WordLearningPromptCoordinator {
    /// Queues a memory beyond single words (a formatting habit, a matched
    /// recipient, the voiceprint). Returns false when it has been whispered
    /// before or its kind is being kept rare.
    @discardableResult
    func enqueueMemory(_ note: MemoryNote) -> Bool {
        let currentNow = now()
        if let ledger = whispers.noveltyLedger, !ledger.canShow(note, now: currentNow) {
            return false
        }
        let queued = queue.enqueueMemory(
            note,
            activePrompt: activePrompt,
            duration: promptDuration,
            now: currentNow
        )
        if queued {
            flushIfPossible()
            ensureObservingNotchStateIfNeeded()
        }
        return queued
    }

    /// Tells whoever is listening that `prompt` just went on screen.
    func notePresented(_ prompt: WordLearningPrompt, on surface: LearningPromptSurface, at date: Date) {
        switch prompt.kind {
        case .confirmSuggestion(let pair):
            onSuggestionPresented?(pair, surface)
        case .memory(let note):
            // Novelty is spent when the whisper is seen, not when queued.
            whispers.noveltyLedger?.markShown(note, now: date)
            whispers.onMemoryPresented?(note, surface)
        case .autoLearned:
            break
        }
    }

    /// Hands an Undo to whoever can take the learning back.
    func notifyUndone(_ prompt: WordLearningPrompt, on surface: LearningPromptSurface) {
        switch prompt.kind {
        case .autoLearned(let pairs):
            onUndo?(pairs, surface)
        case .memory(let note):
            whispers.onUndoMemory?(note, surface)
        case .confirmSuggestion:
            break
        }
    }
}
