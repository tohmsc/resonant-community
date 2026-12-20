import AppKit
import Foundation

// MARK: - Memory whisper dispatch & undo helpers

extension AppState {
    func shouldOfferLearnedWordSuggestion() -> Bool {
        settingsManager.autoLearnVocabularyEnabled
            && !settingsManager.hipaaMode
            && !dictionaryStore.isAutoLearningBlocked
    }

    @discardableResult
    func acceptLearnedWordSuggestionConfirmingPersistence(_ pair: WordLearningPair) async -> Bool {
        guard shouldOfferLearnedWordSuggestion() else { return false }
        return await dictionaryStore.acceptSuggestionConfirmingPersistence(
            spoken: pair.spoken,
            written: pair.written,
            shouldContinue: { [weak self] in
                self?.shouldOfferLearnedWordSuggestion() ?? false
            }
        )
    }

    func canShowMemoryWhispersNow() -> Bool {
        !settingsManager.hipaaMode
            && meetingRecorderManager?.isRecording != true
            && meetingRecorderManager?.isStartingSession != true
    }

    func bindMemoryWhisperHandlers(on prompts: WordLearningPromptCoordinator) {
        prompts.whispers.onUndoMemoryAsync = { [weak self] note, surface in
            guard let self else { return false }
            return await self.undoMemoryWhisper(note, surface: surface)
        }
        prompts.whispers.onUndoAutoLearnedAsync = { [weak self] pairs, surface in
            guard let self else { return false }
            return await self.undoAutoLearnedWords(pairs, surface: surface)
        }
        prompts.whispers.canPresent = { [weak self] in
            self?.canShowMemoryWhispersNow() ?? false
        }
    }

    /// A word was just auto-learned from a post-paste edit. On Glass Circle it
    /// reads caret coordinates; on Glass Pill it surfaces directly on the pill.
    func whisperAutoLearned(spoken: String?, written: String?) {
        guard let written, canShowMemoryWhispersNow() else { return }
        enqueueMemoryWhisperAfterCaretRead { coordinator in
            coordinator.enqueueAutoLearned(spoken: spoken, written: written)
        }
    }

    func canConsumeLearnedEditExemplarsNow(
        for surface: SurfaceDescriptor? = nil,
        appleAvailable: Bool = AppleFoundationModelProvider.isAvailable
    ) -> Bool {
        guard canShowMemoryWhispersNow(), !dictionaryStore.isSuppressionStateUnverified else {
            return false
        }
        return AIEngineService.canConsumeDirectCleanupEditExemplars(
            settings: settingsManager,
            surface: surface,
            appleAvailable: appleAvailable
        )
    }

    private func liveResolvedStyleRule(
        result: TranscriptionResult,
        resolvedSurface: SurfaceDescriptor
    ) -> (rule: WritingStyleRule?, scope: WritingStyleScope) {
        let hasTargetContext = WritingStyleRuleEngine.hasValidTargetContext(for: result.contextPacket?.surface)
            || WritingStyleRuleEngine.hasNonEmptyMetadata([
                result.targetApp,
                result.targetBundleId,
                result.windowTitle,
                result.browserURL,
            ])
        let effectiveSurfaceScope = WritingStyleRuleEngine.effectiveSurfaceScope(for: resolvedSurface)
        let liveRules = settingsManager.writingStyleRules
        let liveRule = hasTargetContext && !liveRules.isEmpty
            ? WritingStyleRuleEngine.resolve(
                rules: liveRules,
                surface: resolvedSurface,
                surfaceScopeOverride: effectiveSurfaceScope
            )
            : nil
        return (liveRule, effectiveSurfaceScope)
    }

    private func liveFilteredContextPacket(
        result: TranscriptionResult,
        resolvedSurface: SurfaceDescriptor,
        liveConfirmedTerms: [String]
    ) -> ContextPacket? {
        guard var packet = result.contextPacket else { return nil }
        let liveConfirmedKeys = Set(
            liveConfirmedTerms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        let liveMemoryEntityKeys: Set<String>
        if settingsManager.hipaaMode
            || !settingsManager.autoLearnVocabularyEnabled
            || dictionaryStore.isSuppressionStateUnverified {
            liveMemoryEntityKeys = []
        } else {
            liveMemoryEntityKeys = Set(
                personalizationMemoryStore.snapshot(for: resolvedSurface).entities
                    .map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            )
        }
        packet.entities.removeAll { entity in
            let normalized = entity.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if entity.source == .correctionMemory || entity.personalizationOrigin == .learned {
                return !liveMemoryEntityKeys.contains(normalized)
            }
            if entity.source == .dictionary {
                return !liveConfirmedKeys.contains(normalized)
            }
            return false
        }
        return packet
    }

    func liveDirectAICleanupDispatchInputs(
        transcript: String,
        result: TranscriptionResult,
        resolvedSurface: SurfaceDescriptor,
        expectedPolishLevel: DictationPolishLevel,
        capturedExemplars: [DictationEditExemplar]
    ) -> DirectCleanupDispatchInputs? {
        guard settingsManager.aiDictationCleanupEnabled,
              settingsManager.aiProcessingModeEnum != .offline else {
            return nil
        }
        let (liveRule, effectiveSurfaceScope) = liveResolvedStyleRule(
            result: result,
            resolvedSurface: resolvedSurface
        )
        let livePolishLevel = liveRule?.resolvedPolishLevel
            ?? settingsManager.dictationPolishSettings.level(for: effectiveSurfaceScope)
        guard livePolishLevel != .verbatim, livePolishLevel == expectedPolishLevel else {
            return nil
        }
        let liveStyleInstruction = liveRule?.aiStyleInstruction(
            autoPunctuationEnabled: settingsManager.autoPunctuationEnabled
        )
        let liveConfirmedTerms = dictionaryStore.isSuppressionStateUnverified
            ? []
            : dictionaryStore.cloudDictionaryTerms(limit: 50)
        let livePacket = liveFilteredContextPacket(
            result: result,
            resolvedSurface: resolvedSurface,
            liveConfirmedTerms: liveConfirmedTerms
        )
        let liveResult = livePacket.map { result.withContextPacket($0) } ?? result
        let liveInputs = DictationCleanupPipeline.directAICleanupInputs(
            transcript: transcript,
            result: liveResult,
            confirmedDictionaryTerms: liveConfirmedTerms
        )
        let liveExemplars = liveActiveEditExemplars(
            from: capturedExemplars,
            for: resolvedSurface
        )
        return DirectCleanupDispatchInputs(
            dictionaryTerms: liveInputs.preferredTerms,
            styleInstruction: liveStyleInstruction,
            editExemplars: liveExemplars
        )
    }

    func liveActiveEditExemplars(
        from capturedExemplars: [DictationEditExemplar],
        for surface: SurfaceDescriptor
    ) -> [DictationEditExemplar] {
        guard !capturedExemplars.isEmpty,
              !settingsManager.hipaaMode,
              settingsManager.autoLearnVocabularyEnabled,
              !dictionaryStore.isSuppressionStateUnverified else {
            return []
        }
        return personalizationMemoryStore.filterActiveEditExemplars(
            capturedExemplars,
            for: surface
        )
    }

    func liveDirectAICleanupPostAIFormatting(
        transcript: String,
        result: TranscriptionResult,
        resolvedSurface: SurfaceDescriptor
    ) -> DirectCleanupPostAIFormattingSnapshot {
        let (liveRule, effectiveSurfaceScope) = liveResolvedStyleRule(
            result: result,
            resolvedSurface: resolvedSurface
        )
        let livePolishLevel = liveRule?.resolvedPolishLevel
            ?? settingsManager.dictationPolishSettings.level(for: effectiveSurfaceScope)
        let directAICleanupAllowed = settingsManager.aiDictationCleanupEnabled
            && settingsManager.aiProcessingModeEnum != .offline
        let unverified = dictionaryStore.isSuppressionStateUnverified
        let liveConfirmedTerms = unverified ? [] : dictionaryStore.cloudDictionaryTerms(limit: 50)
        let liveDictionaryTerms = unverified ? [] : dictionaryStore.knownWrittenForms()
        let liveEligibleWrittenForms = unverified ? [] : dictionaryStore.correctionSnapshot().map(\.written)
        let liveLearnedWordCasings: [String: String] =
            (settingsManager.hipaaMode || !settingsManager.autoLearnVocabularyEnabled || unverified)
            ? [:]
            : personalizationMemoryStore.formattingPreferences(for: resolvedSurface).learnedWordCasings
        let livePacket = liveFilteredContextPacket(
            result: result,
            resolvedSurface: resolvedSurface,
            liveConfirmedTerms: liveConfirmedTerms
        )
        let liveResult = livePacket.map { result.withContextPacket($0) } ?? result
        let liveInputs = DictationCleanupPipeline.directAICleanupInputs(
            transcript: transcript,
            result: liveResult,
            confirmedDictionaryTerms: liveConfirmedTerms
        )
        return DirectCleanupPostAIFormattingSnapshot(
            styleRule: liveRule,
            polishLevel: livePolishLevel,
            directAICleanupAllowed: directAICleanupAllowed,
            autoPunctuationEnabled: settingsManager.autoPunctuationEnabled,
            dictionaryTerms: liveDictionaryTerms,
            confirmedDictionaryTerms: liveConfirmedTerms,
            eligibleDictionaryWrittenForms: liveEligibleWrittenForms,
            learnedWordCasings: liveLearnedWordCasings,
            forbiddenContextTerms: liveInputs.forbiddenContextTerms,
            contextPacket: livePacket
        )
    }

    func configureDirectAICleanup(
        on pipeline: inout DictationCleanupPipeline,
        result: TranscriptionResult,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        aiMode: AIProcessingMode,
        session: URLSession? = nil
    ) {
        let resolvedSurface = result.contextPacket?.surface ?? SurfaceClassifier.classify(
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            focusedFieldContent: result.focusedFieldContent
        )
        pipeline.livePostAIFormattingProvider = { [weak self] transcript in
            guard let self else { return nil }
            return self.liveDirectAICleanupPostAIFormatting(
                transcript: transcript,
                result: result,
                resolvedSurface: resolvedSurface
            )
        }
        guard settingsManager.aiDictationCleanupEnabled && aiMode != .offline else { return }
        let aiSettings = settingsManager
        let cleanupProfile = CloudProcessingSupport.cleanupPromptProfile(
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            emailMode: emailMode,
            surface: resolvedSurface
        )
        let capturedExemplars = result.contextPacket?.editExemplars ?? []
        pipeline.directAICleanupWithStyleProvider = { [weak self] transcript, contextHint, terms, styleInstruction, polishLevel in
            await AIEngineService.cleanupDictation(
                transcript: transcript,
                contextHint: contextHint,
                dictionaryTerms: terms,
                styleInstruction: styleInstruction,
                polishLevel: polishLevel,
                editExemplars: capturedExemplars,
                cleanupProfile: cleanupProfile,
                settings: aiSettings,
                session: session,
                dispatchAuthorizer: { _, _ in
                    guard let self else { return nil }
                    return self.liveDirectAICleanupDispatchInputs(
                        transcript: transcript,
                        result: result,
                        resolvedSurface: resolvedSurface,
                        expectedPolishLevel: polishLevel,
                        capturedExemplars: capturedExemplars
                    )
                }
            )
        }
    }

    /// A post-paste edit became a learned style exemplar.
    func whisperEditExemplarLearned(_ activation: EditExemplarActivation) {
        let surface = personalizationMemoryStore.surfaceForEditExemplar(eventID: activation.eventID)
        guard canConsumeLearnedEditExemplarsNow(for: surface) else { return }
        enqueueMemoryWhisperAfterCaretRead { coordinator in
            coordinator.enqueueMemory(.editLearned(activation))
        }
    }

    /// "Matched <Name>": the delivered text carries the open conversation's
    /// recipient where what was heard did not.
    func whisperRecipientMatchIfRepaired(rawTranscript: String, finalText: String, context: ContextPacket?) {
        guard canShowMemoryWhispersNow() else { return }
        guard let name = RecipientMatchDetector.repairedName(
            rawTranscript: rawTranscript,
            finalText: finalText,
            recipient: context?.activeRecipient
        ) else { return }
        wordLearningPromptCoordinator.enqueueMemory(.recipientMatch(name: name))
    }

    /// Takes back what a memory whisper said, where that is possible.
    /// Returns `true` only once persistence succeeds.
    func undoMemoryWhisper(_ note: MemoryNote, surface: LearningPromptSurface) async -> Bool {
        guard let token = note.undoToken, let id = UUID(uuidString: token) else { return false }
        let succeeded: Bool
        switch note.signal {
        case .formatHabit:
            succeeded = await personalizationMemoryStore.suppressFormatPreferenceConfirmingPersistence(id: id)
        case .editLearned:
            succeeded = await personalizationMemoryStore.undoLearnedEditExemplar(eventID: id)
        case .recipientMatch, .voiceprint:
            return false
        }
        guard succeeded else { return false }
        wordLearningPromptCoordinator.whispers.noveltyLedger?.remove(note)
        analyticsManager.capture("memory_whisper_undone", properties: [
            "signal": note.signal.rawValue,
            "surface": surface.analyticsName,
        ])
        return true
    }

    /// Suppresses auto-learned words when Undo is pressed on a Glass Pill
    /// notice, returning `true` only once SwiftData persistence succeeds.
    func undoAutoLearnedWords(_ pairs: [WordLearningPair], surface: LearningPromptSurface) async -> Bool {
        guard await dictionaryStore.suppressAutoLearnedConfirmingPersistence(pairs: pairs) else {
            return false
        }
        analyticsManager.capture("dictionary_word_auto_learned_undone", properties: [
            "word_count": pairs.count,
            "surface": surface.analyticsName,
        ])
        return true
    }

    func handlePersonalizationMemoryCleared() {
        memoryWhispers.resetGeneration &+= 1
        memoryWhispers.caret = nil
        wordLearningPromptCoordinator.whispers.noveltyLedger?.removeAll(signal: .editLearned)
        wordLearningPromptCoordinator.whispers.noveltyLedger?.removeAll(signal: .formatHabit)
        wordLearningPromptCoordinator.clear()
    }

    func configureDictionarySuppressionProviders() {
        personalizationMemoryStore.dictionaryCasingSuppressionProvider = { [weak dictionaryStore] preferredValue in
            guard let dictionaryStore else { return false }
            return dictionaryStore.isSuppressionStateUnverified
                || dictionaryStore.hasSuppressedCasingMapping(preferredValue: preferredValue)
        }
        personalizationMemoryStore.dictionaryPairSuppressionProvider = { [weak dictionaryStore] spoken, written in
            dictionaryStore?.hasSuppressedMapping(spoken: spoken, written: written) ?? false
        }
        personalizationMemoryStore.dictionarySuppressionUnverifiedProvider = { [weak dictionaryStore] in
            dictionaryStore?.isSuppressionStateUnverified ?? false
        }
        dictionaryStore.onWordSuppressed = { [weak self] spoken, written in
            self?.personalizationMemoryStore.suppressMatchingWordCasingPreference(
                spoken: spoken,
                written: written
            )
        }
    }

    func resetPersonalizationMemory() async throws {
        correctionFlushTask?.cancel()
        await correctionFlushTask?.value
        correctionFlushTask = nil
        await correctionObserver.cancelAndWait()
        guard await personalizationMemoryStore.clearPersonalizationMemoryConfirmingPersistence() else {
            throw WebUIBridge.BridgeError(
                errorDescription: "Could not reset learned personalization data."
            )
        }
    }

    /// Reads where the caret is before queueing a whisper that came from an
    /// edit there. Only the floating Glass Circle uses the caret capsule, so
    /// the Glass Pill and all other indicators queue immediately.
    func enqueueMemoryWhisperAfterCaretRead(
        _ enqueue: @escaping @MainActor (WordLearningPromptCoordinator) -> Void
    ) {
        let coordinator = wordLearningPromptCoordinator
        guard settingsManager.dictationIndicatorStyle == .bottomPill,
              settingsManager.bottomPillLayout == .glass,
              settingsManager.glassCircleEnabled else {
            enqueue(coordinator)
            return
        }
        let generation = memoryWhispers.resetGeneration
        let customReader = memoryWhispers.caretReader
        let screens = MicroIndicatorAnchorResolver.captureScreenSnapshots()
        let primaryMaxY = MicroIndicatorAnchorResolver.primaryScreenMaxY(from: screens)
        Task { @MainActor [weak self] in
            let caretRect: CGRect?
            if let customReader {
                caretRect = await customReader(primaryMaxY)
            } else {
                caretRect = await Task.detached(priority: .userInitiated) { () -> CGRect? in
                    MicroIndicatorAnchorResolver.readTrackedCaret(
                        cachedElement: nil,
                        primaryMaxY: primaryMaxY
                    ).caretRect
                }.value
            }
            guard let self,
                  self.memoryWhispers.resetGeneration == generation,
                  self.canShowMemoryWhispersNow() else {
                return
            }
            self.memoryWhispers.caret = caretRect.map { (rect: $0, capturedAt: Date()) }
            enqueue(coordinator)
        }
    }
}
