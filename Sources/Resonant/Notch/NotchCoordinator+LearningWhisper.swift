import Foundation

// The learning prompt's surfaces, and the whisper's way back into the
// indicator once a prompt leaves a liquid-glass one.
extension NotchCoordinator {
    /// A whisper on its way back into the indicator: set for
    /// `MemoryWhisperTimeline.absorbTail` after a learning prompt leaves a
    /// liquid-glass surface, so the indicator can stay for the drop's return
    /// and, when what it said was kept, pulse once it lands.
    struct LearningWhisperAbsorption: Equatable, Sendable {
        let prompt: WordLearningPrompt
        let surface: LearningPromptSurface
        let startedAt: Date
        /// False when the learning was taken back: the drop only recedes.
        let pulses: Bool

        /// Seconds from `startedAt` to the indicator's pulse.
        var pulseDelay: TimeInterval {
            surface == .caret ? MemoryWhisperTimeline.caretPulseDelay : MemoryWhisperTimeline.pulseDelay
        }

        /// When the indicator's pulse starts. Nil: no pulse.
        var pulseStartsAt: Date? {
            pulses ? startedAt.addingTimeInterval(pulseDelay) : nil
        }
    }

    var showsLearningPromptInNotch: Bool {
        activeLearningPrompt != nil
            && learningPromptSurface == .notch
            && state == .idle
            && !expressionVisible
            && !showsHome
    }

    var showsLearningPromptInBottomPill: Bool {
        activeLearningPrompt != nil
            && learningPromptSurface == .bottomPill
            && state == .idle
    }

    var showsLearningPromptInGlassCircle: Bool {
        activeLearningPrompt != nil
            && learningPromptSurface == .glassCircle
            && state == .idle
    }

    var showsLearningPromptAtCaret: Bool {
        activeLearningPrompt != nil
            && learningPromptSurface == .caret
            && state == .idle
    }

    /// The whisper the liquid-glass pill is still taking back in, if any.
    var learningWhisperAbsorptionForBottomPill: LearningWhisperAbsorption? {
        guard state == .idle, let absorption = learningWhisperAbsorption,
              absorption.surface == .bottomPill || absorption.surface == .caret else { return nil }
        return absorption
    }

    /// The whisper the Glass Circle is still taking back in, if any.
    var learningWhisperAbsorptionForGlassCircle: LearningWhisperAbsorption? {
        guard state == .idle, let absorption = learningWhisperAbsorption,
              absorption.surface == .glassCircle || absorption.surface == .caret else { return nil }
        return absorption
    }

    var showsLearningPromptInFloatingPopover: Bool {
        guard activeLearningPrompt != nil,
              state == .idle,
              case .floating = learningPromptSurface else {
            return false
        }
        return true
    }

    /// Reads everything an indicator mirrors about the learning prompt and
    /// its absorb, so a `withObservationTracking` block that calls this is
    /// told when any of it changes.
    func trackLearningWhisperState() {
        _ = activeLearningPrompt
        _ = learningPromptSurface
        _ = isLearningPromptHovered
        _ = learningWhisperAbsorption
    }

    /// Called as a learning prompt is cleared, while it is still the active
    /// one. `exit` says how it leaves a liquid-glass surface: cut off,
    /// flowing back in, or flowing back in to a pulse (see
    /// `LearningPromptExit`).
    func settleLearningWhisper(exit: LearningPromptExit) {
        guard let finished = activeLearningPrompt else { return }
        guard exit != .cut, state == .idle, let surface = learningPromptSurface,
              surface == .bottomPill || surface == .glassCircle || surface == .caret else {
            endLearningWhisperAbsorption()
            return
        }
        beginLearningWhisperAbsorption(of: finished, on: surface, pulses: exit == .absorb)
    }

    private func beginLearningWhisperAbsorption(
        of prompt: WordLearningPrompt,
        on surface: LearningPromptSurface,
        pulses: Bool
    ) {
        learningWhisperAbsorptionTask?.cancel()
        let absorption = LearningWhisperAbsorption(
            prompt: prompt,
            surface: surface,
            startedAt: Date(),
            pulses: pulses
        )
        learningWhisperAbsorption = absorption
        let tail = max(0, learningWhisperAbsorbTail)
        learningWhisperAbsorptionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(tail))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.learningWhisperAbsorptionTask = nil
            if self.learningWhisperAbsorption == absorption {
                self.learningWhisperAbsorption = nil
            }
        }
    }

    func endLearningWhisperAbsorption() {
        learningWhisperAbsorptionTask?.cancel()
        learningWhisperAbsorptionTask = nil
        if learningWhisperAbsorption != nil {
            learningWhisperAbsorption = nil
        }
    }
}
