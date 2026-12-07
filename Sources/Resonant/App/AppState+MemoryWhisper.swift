import AppKit
import Foundation

/// What `AppState` keeps for memory whispers.
@MainActor
final class MemoryWhisperWiring {
    /// The caret that was just edited, read when a post-paste learning
    /// fired: where a memory whisper comes out on the liquid-glass indicators.
    var caret: (rect: CGRect, capturedAt: Date)?
    /// The capsule that comes out beside that caret.
    let caretPresenter = CursorMemoryWhisperPresenter()
}

extension WordLearningPrompt {
    /// The `kind` property of `dictionary_learn_prompt_dismissed`.
    var analyticsKind: String {
        if isSuggestion { return "suggestion" }
        if let memoryNote { return "memory_\(memoryNote.signal.rawValue)" }
        return "auto_learned"
    }
}

// MARK: - Memory whispers

extension AppState {
    /// Wires the quieter learning signals (formatting habits, a matched
    /// recipient, the voiceprint) into the prompt coordinator, and lets
    /// passive whispers on the liquid-glass indicators come out beside the
    /// caret that was just edited.
    func configureMemoryWhispers() {
        let prompts = wordLearningPromptCoordinator
        prompts.whispers.noveltyLedger = MemoryWhisperNoveltyLedger()
        prompts.whispers.passiveDurationProvider = { [weak self] surface in
            guard let self else { return nil }
            switch surface {
            case .glassCircle, .caret:
                return WordLearningPrompt.passiveWhisperDuration
            case .bottomPill:
                return self.settingsManager.bottomPillLayout == .glass
                    ? WordLearningPrompt.passiveWhisperDuration
                    : nil
            case .notch, .floating:
                return nil
            }
        }
        prompts.whispers.surfaceOverride = { [weak self] prompt, base in
            guard let self else { return base }
            let caret = self.memoryWhispers.caret
            let surface = MemoryWhisperCaretRouting.resolve(
                prompt: prompt,
                base: base,
                isGlassLayout: self.settingsManager.bottomPillLayout == .glass,
                caretRect: caret?.rect,
                caretAge: caret.map { Date().timeIntervalSince($0.capturedAt) },
                screenFrames: NSScreen.screens.map(\.frame)
            )
            if surface == .caret {
                self.memoryWhispers.caretPresenter.caretRect = caret?.rect
            }
            return surface
        }
        prompts.whispers.onMemoryPresented = { [analyticsManager] note, surface in
            analyticsManager.capture("memory_whisper_shown", properties: [
                "signal": note.signal.rawValue,
                "surface": surface.analyticsName,
            ])
        }
        prompts.whispers.onUndoMemory = { [weak self] note, surface in
            self?.undoMemoryWhisper(note, surface: surface)
        }

        personalizationMemoryStore.onFormatHabitActivated = { [weak self] activation in
            self?.enqueueMemoryWhisperAfterCaretRead { coordinator in
                coordinator.enqueueMemory(.formatHabit(activation))
            }
        }

        let caretPresenter = memoryWhispers.caretPresenter
        caretPresenter.indicatorAnchorProvider = { [weak self] in
            self?.dictationIndicatorAnchor()
        }
        caretPresenter.surfaceStyleProvider = { [weak self] in
            guard let self else { return .dark }
            return GlassPillFeatureFlag.surfaceStyle(settings: self.settingsManager)
        }
        caretPresenter.bind(to: notchCoordinator)
    }

    /// "Learned your voice": the first passive voice enrollment on this
    /// device.
    func observeFirstVoiceprint() {
        observeDefault(PassiveVoiceEnrollment.didEnrollNotification) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.wordLearningPromptCoordinator.enqueueMemory(.voiceprint)
            }
        }
    }

    /// A word was just auto-learned from a post-paste edit. The edit was at
    /// the caret: note where, so the whisper can come out beside it.
    func whisperAutoLearned(spoken: String?, written: String?) {
        guard let written else { return }
        enqueueMemoryWhisperAfterCaretRead { coordinator in
            coordinator.enqueueAutoLearned(spoken: spoken, written: written)
        }
    }

    /// "Matched <Name>": the delivered text carries the open conversation's
    /// recipient where what was heard did not.
    func whisperRecipientMatchIfRepaired(rawTranscript: String, finalText: String, context: ContextPacket?) {
        guard let name = RecipientMatchDetector.repairedName(
            rawTranscript: rawTranscript,
            finalText: finalText,
            recipient: context?.activeRecipient
        ) else { return }
        wordLearningPromptCoordinator.enqueueMemory(.recipientMatch(name: name))
    }

    /// Takes back what a memory whisper said, where that is possible.
    private func undoMemoryWhisper(_ note: MemoryNote, surface: LearningPromptSurface) {
        guard let token = note.undoToken, let id = UUID(uuidString: token) else { return }
        switch note.signal {
        case .formatHabit:
            Task { @MainActor [weak self] in
                await self?.personalizationMemoryStore.setFormatPreferenceSuppressed(id: id, isSuppressed: true)
            }
        case .recipientMatch, .voiceprint:
            return
        }
        analyticsManager.capture("memory_whisper_undone", properties: [
            "signal": note.signal.rawValue,
            "surface": surface.analyticsName,
        ])
    }

    /// Reads where the caret is before queueing a whisper that came from an
    /// edit there. Only the liquid-glass indicators show a whisper beside
    /// the caret, so every other indicator queues at once.
    private func enqueueMemoryWhisperAfterCaretRead(
        _ enqueue: @escaping @MainActor (WordLearningPromptCoordinator) -> Void
    ) {
        let coordinator = wordLearningPromptCoordinator
        guard settingsManager.dictationIndicatorStyle == .bottomPill,
              settingsManager.bottomPillLayout == .glass else {
            enqueue(coordinator)
            return
        }
        let screens = MicroIndicatorAnchorResolver.captureScreenSnapshots()
        let primaryMaxY = MicroIndicatorAnchorResolver.primaryScreenMaxY(from: screens)
        Task { @MainActor [weak self] in
            let caretRect = await Task.detached(priority: .userInitiated) { () -> CGRect? in
                MicroIndicatorAnchorResolver.readTrackedCaret(
                    cachedElement: nil,
                    primaryMaxY: primaryMaxY
                ).caretRect
            }.value
            guard let self else { return }
            self.memoryWhispers.caret = caretRect.map { (rect: $0, capturedAt: Date()) }
            enqueue(coordinator)
        }
    }
}
