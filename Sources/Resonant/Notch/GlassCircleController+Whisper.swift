import Foundation

/// What the Glass Circle keeps about the memory whisper it is showing.
struct GlassCircleWhisperSync {
    /// The memory whisper that is out.
    var promptID: UUID?
    /// Whether its spoken form has resolved into the written one yet.
    var isMorphed = false
    var morphTask: Task<Void, Never>?
    var lastAbsorptionPromptID: UUID?
}

extension GlassCircleController {
    /// Mirrors the active learning prompt into the circle's own drop, and
    /// its absorb into the ink ring. The prompt reaches the circle only
    /// when the router sent it here (`LearningPromptSurface.glassCircle`);
    /// a caret-side whisper sends just its absorb.
    func syncMemoryWhisper(now: TimeInterval, reduceMotion: Bool) {
        if coordinator.showsLearningPromptInGlassCircle, let prompt = coordinator.activeLearningPrompt {
            let row = prompt.whisper
            if whisperSync.promptID != prompt.id {
                whisperSync.promptID = prompt.id
                cancelWhisperMorph()
                whisperSync.isMorphed = reduceMotion || !row.morphs
                if !whisperSync.isMorphed {
                    scheduleWhisperMorph(for: prompt.id)
                }
            }
            let next = GlassPillWhisper(
                row,
                isMorphed: whisperSync.isMorphed,
                isHovered: coordinator.isLearningPromptHovered
            )
            if presentation.whisper != next {
                presentation.whisper = next
            }
        } else {
            whisperSync.promptID = nil
            cancelWhisperMorph()
            if presentation.whisper != nil {
                presentation.whisper = nil
            }
        }

        if let absorption = coordinator.learningWhisperAbsorptionForGlassCircle {
            presentation.isWhisperSettling = true
            if whisperSync.lastAbsorptionPromptID != absorption.prompt.id {
                whisperSync.lastAbsorptionPromptID = absorption.prompt.id
                presentation.whisperAbsorbedAt = absorption.pulses ? now + absorption.pulseDelay : nil
            }
        } else {
            whisperSync.lastAbsorptionPromptID = nil
            if presentation.isWhisperSettling {
                presentation.isWhisperSettling = false
            }
            if presentation.whisperAbsorbedAt != nil {
                presentation.whisperAbsorbedAt = nil
            }
        }
    }

    /// The muted spoken form resolves into the written one a beat later.
    private func scheduleWhisperMorph(for promptID: UUID) {
        whisperSync.morphTask = Task { @MainActor [weak self] in
            guard await MemoryWhisperTimeline.waitForMorph() else { return }
            guard let self, self.whisperSync.promptID == promptID else { return }
            self.whisperSync.morphTask = nil
            self.whisperSync.isMorphed = true
            self.syncPresentation()
        }
    }

    func cancelWhisperMorph() {
        whisperSync.morphTask?.cancel()
        whisperSync.morphTask = nil
    }

    /// Resting on a whisper holds it, and brings out Undo.
    func syncWhisperHover(dropRect: CGRect?, pointer: CGPoint) {
        guard coordinator.showsLearningPromptInGlassCircle else { return }
        var onWhisper = false
        if presentation.whisper != nil, let dropRect {
            onWhisper = dropRect.contains(pointer)
        }
        coordinator.setLearningPromptHovered(onWhisper)
    }
}
