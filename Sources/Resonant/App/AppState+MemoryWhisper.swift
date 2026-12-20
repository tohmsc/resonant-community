import AppKit
import Foundation

// MARK: - Memory whispers

extension AppState {
    /// Wires learning signals (formatting habits, learned edits, matched
    /// recipient, voiceprint) into the prompt coordinator. Glass Pill keeps its
    /// notifications directly on the pill; Glass Circle may use the caret pill.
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
                    ? WordLearningPrompt.glassPillPassiveDuration
                    : nil
            case .notch, .floating:
                return nil
            }
        }
        prompts.whispers.surfaceOverride = { [weak self] prompt, base in
            guard let self else { return base }
            if base == .bottomPill && self.settingsManager.bottomPillLayout == .glass {
                return .bottomPill
            }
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
        bindMemoryWhisperHandlers(on: prompts)

        personalizationMemoryStore.onFormatHabitActivated = { [weak self] activation in
            guard let self, self.canShowMemoryWhispersNow() else { return }
            self.enqueueMemoryWhisperAfterCaretRead { coordinator in
                coordinator.enqueueMemory(.formatHabit(activation))
            }
        }
        personalizationMemoryStore.onEditExemplarLearned = { [weak self] activation in
            self?.whisperEditExemplarLearned(activation)
        }
        personalizationMemoryStore.onPersonalizationMemoryCleared = { [weak self] in
            self?.handlePersonalizationMemoryCleared()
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
                guard let self, self.canShowMemoryWhispersNow() else { return }
                self.wordLearningPromptCoordinator.enqueueMemory(.voiceprint)
            }
        }
    }
}
