import Foundation

/// Owns the dictation post-processing sequence in one place:
///
///   cloud cleanup → deterministic preservation gate → email normalization
///   → local lint + local repairs → optional cloud quality repair
///   → deterministic preservation gate + post-repair lint verification
///
/// AppState supplies entitlements and side-effect hooks (notch progress,
/// latency marks, analytics); the pipeline owns ordering, gating, and
/// quality-trace bookkeeping.
@MainActor
struct DictationCleanupPipeline {
    struct Outcome {
        let text: String
        let cleanup: DictationQualityTrace.Cleanup
    }

    let convexClient: ConvexClient
    let cloudProcessingEnabled: Bool
    let lowLatencyMode: Bool
    let isLoggedIn: Bool
    let hasUnlimitedAccess: Bool
    let isProEntitlement: Bool
    let fallbackSenderName: String?
    let recentTexts: [String]
    /// Injectable result seams keep the orchestration testable without making
    /// network calls. Production leaves both nil and uses ConvexClient.
    var cleanupResultProvider: (() async -> ConvexClient.DictationCleanupResult)?
    var qualityRepairResultProvider: (() async -> ConvexClient.DictationQualityRepairResult)?
    /// Direct on-device / Local AI / BYOK cleanup provider used when no hosted
    /// cloud cleanup runs. Nil by default so unit tests stay deterministic.
    var directAICleanupProvider: (@MainActor (_ transcript: String, _ contextHint: String?, _ dictionaryTerms: [String]) async -> (text: String, engineLabel: String)?)? = nil
    var directAICleanupWithStyleProvider: (@MainActor (_ transcript: String, _ contextHint: String?, _ dictionaryTerms: [String], _ styleInstruction: String?, _ polishLevel: DictationPolishLevel) async -> (text: String, engineLabel: String)?)? = nil
    var livePostAIFormattingProvider: (@MainActor (_ transcript: String) -> DirectCleanupPostAIFormattingSnapshot?)? = nil
    var liveHostedEditExemplarsProvider: (@MainActor (_ captured: [DictationEditExemplar], _ surface: SurfaceDescriptor) -> [DictationEditExemplar])? = nil
    /// Explicit per-surface and per-app style overrides configured in Settings.
    var writingStyleRules: [WritingStyleRule] = []
    /// Learned per-surface token casings re-applied after AI cleanup so
    /// brand casing and acronyms survive model rewrites.
    var learnedWordCasings: [String: String] = [:]
    var autoPunctuationEnabled: Bool = true
    /// Per-surface cleanup latitude; `.standard` keeps today's behavior.
    var polishSettings: DictationPolishSettings = .standard
    /// The dictation language setting and the user's dictionary terms, for
    /// the local repairs' word decisions. Names on screen are added from
    /// each result's context packet.
    var language: String?
    var dictionaryTerms: [String] = []
    /// Threshold-eligible dictionary written forms safe for post-AI casing
    /// restoration. When nil, falls back to `dictionaryTerms` for test callers.
    var eligibleDictionaryWrittenForms: [String]? = nil
    /// Confirmed dictionary written forms safe for AI spelling reference. When
    /// nil, falls back to `dictionaryTerms` for test callers.
    var aiDictionaryTerms: [String]? = nil
    var finishingBudget: Duration = DictationFinishingMode.balanced.budget
    /// The signed-in session the dictation belongs to. Cleanup and quality
    /// repair run only while it is current; `nil` means the one signed in
    /// when `resolve` starts.
    var expectedSessionID: UUID?

    /// Notch progress callback; nil when the workflow UI is not visible.
    var onStage: ((_ progress: Double, _ stage: String) -> Void)?
    var markLatency: ((_ label: StaticString) -> Void)?
    var captureAnalytics: ((_ event: String, _ properties: [String: Any]) -> Void)?

    func resolve(
        transcript: String,
        result: TranscriptionResult,
        emailMode: CloudProcessingSupport.EmailDictationMode
    ) async -> Outcome {
        let budget = DictationFinishingBudget(duration: finishingBudget)
        let hasTargetContext = Self.hasTargetContext(for: result)
        let resolvedSurface = result.contextPacket?.surface ?? SurfaceClassifier.classify(
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            focusedFieldContent: result.focusedFieldContent
        )
        let effectiveSurfaceScope = WritingStyleRuleEngine.effectiveSurfaceScope(for: resolvedSurface)
        let explicitRule = hasTargetContext && !writingStyleRules.isEmpty
            ? WritingStyleRuleEngine.resolve(
                rules: writingStyleRules,
                surface: resolvedSurface,
                surfaceScopeOverride: effectiveSurfaceScope
            )
            : nil
        let cleanupProfile = CloudProcessingSupport.cleanupPromptProfile(
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL,
            emailMode: emailMode,
            surface: resolvedSurface
        )
        let listIntent = CloudProcessingSupport.listIntent(
            transcript: transcript,
            profile: cleanupProfile
        )
        let profileName = String(describing: cleanupProfile)
        let listIntentName = listIntent.rawValue
        let pipelineSessionID = expectedSessionID ?? convexClient.authManager.activeSessionID
        func sessionChanged() -> Bool {
            guard let pipelineSessionID else { return false }
            return convexClient.authManager.activeSessionID != pipelineSessionID
        }

        func localOutcome(
            reason: String,
            status: DictationQualityTrace.CleanupStatus = .skipped,
            attempted: Bool = false,
            accepted: Bool? = nil,
            path: String? = nil,
            sanitizerRejectReason: String? = nil,
            clientDurationMs: Int? = nil,
            serverDurationMs: Int? = nil,
            cloudSubmission: CloudContextPersonalizationSubmission = .none
        ) async -> Outcome {
            let liveFormatting = livePostAIFormattingProvider?(transcript)
            let activeStyleRule = liveFormatting != nil ? liveFormatting?.styleRule : explicitRule
            let activeResult = liveFormatting.map { result.withContextPacket($0.contextPacket) } ?? result
            let normalized = EmailSignatureSupport.normalizeDictatedEmailText(
                transcript,
                mode: emailMode,
                fallbackSenderName: fallbackSenderName,
                existingFieldContent: activeResult.focusedFieldContent
            )
            var cleanupTrace = DictationQualityTrace.Cleanup(
                status: status,
                profile: profileName,
                listIntent: listIntentName,
                attempted: attempted,
                accepted: accepted,
                path: path,
                fallbackReason: reason,
                sanitizerRejectReason: sanitizerRejectReason,
                clientDurationMs: clientDurationMs,
                serverDurationMs: serverDurationMs
            )
            cleanupTrace.recordCloudContextSubmission(cloudSubmission)
            let local = await localQualityOutcome(
                transcript: transcript,
                normalizedText: normalized,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                cleanupTrace: cleanupTrace,
                dictionaryTermsOverride: liveFormatting?.dictionaryTerms
            ).outcome
            return applyingExplicitLocalStyle(
                local,
                styleRule: activeStyleRule,
                emailMode: emailMode,
                liveFormatting: liveFormatting
            )
        }

        // The dictation's account already ended: nothing goes to the cloud.
        if let expectedSessionID, convexClient.authManager.activeSessionID != expectedSessionID {
            return await localOutcome(reason: "session_changed")
        }

        if emailMode == .signoffOnly {
            return await localOutcome(reason: "email_signoff_only")
        }

        let polishLevel = explicitRule?.resolvedPolishLevel ?? polishSettings.level(for: effectiveSurfaceScope)
        if polishLevel == .verbatim {
            return await localOutcome(reason: "polish_verbatim")
        }

        if CloudProcessingSupport.shouldBypassCloudCleanupForShortDictation(
            transcript: transcript,
            profile: cleanupProfile
        ) {
            return await localOutcome(reason: "short_dictation")
        }

        // Skip the network round-trip entirely when cloud cleanup can't run.
        guard cloudProcessingEnabled, isLoggedIn else {
            if let directOutcome = await attemptDirectAICleanup(
                transcript: transcript,
                result: result,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: explicitRule,
                polishLevel: polishLevel,
                budget: budget
            ) {
                return directOutcome
            }
            return await localOutcome(reason: cloudProcessingEnabled ? "signed_out" : "cloud_disabled")
        }

        // Cloud cleanup is Pro-only. Trust the current entitlement snapshot
        // here so free users stay on the no-network local path.
        guard hasUnlimitedAccess else {
            if let directOutcome = await attemptDirectAICleanup(
                transcript: transcript,
                result: result,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: explicitRule,
                polishLevel: polishLevel,
                budget: budget
            ) {
                return directOutcome
            }
            captureAnalytics?("cloud_processing_skipped", ["reason": "pro_required"])
            return await localOutcome(reason: "pro_required")
        }

        onStage?(0.5, "Cleaning up…")

        markLatency?("cloudCleanupStart")
        let cloudContextPayload = CloudContextSanitizer.cleanupPayload(
            from: result.contextPacket
        )
        let confirmedDict = aiDictionaryTerms ?? dictionaryTerms
        let matcher = TranscriptTokenMatcher(transcript: transcript)
        let filteredBiasTerms = Self.filterHostedBiasTerms(
            cloudContextPayload.biasTerms,
            confirmedDictionaryTerms: confirmedDict,
            matcher: matcher
        )
        let forbiddenTerms = Self.forbiddenContextTerms(
            result: result,
            confirmedDictionaryTerms: confirmedDict,
            matcher: matcher
        )
        let combinedStyleHint = Self.mergedStyleHint(
            explicitInstruction: explicitRule?.aiStyleInstruction(autoPunctuationEnabled: autoPunctuationEnabled),
            learnedHint: cloudContextPayload.styleHint
        )
        var cleanupStarted = false
        let forbidLists = explicitRule?.stylePolicy.listMarkers == .omit
        let cloudEditExemplars: [DictationEditExemplar] =
            PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(resolvedSurface)
            ? (result.contextPacket?.editExemplars ?? [])
            : []
        let hostedEditExemplarsProvider: (@MainActor () -> [DictationEditExemplar])? =
            liveHostedEditExemplarsProvider.map { provider in
                { @MainActor in
                    guard !cloudEditExemplars.isEmpty,
                          PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(resolvedSurface) else {
                        return []
                    }
                    return provider(cloudEditExemplars, resolvedSurface)
                }
            }
        let cleanupResult = await budget.value {
            if sessionChanged() {
                return ConvexClient.DictationCleanupResult(
                    text: nil,
                    trace: .skipped(reason: "session_changed", profile: profileName, listIntent: listIntentName)
                )
            }
            cleanupStarted = true
            if let cleanupResultProvider { return await cleanupResultProvider() }
            return await convexClient.processDictationCleanupDetailed(
                transcript: transcript,
                windowTitle: result.windowTitle,
                appName: result.targetApp,
                bundleId: result.targetBundleId,
                browserURL: result.browserURL,
                dictionaryTerms: filteredBiasTerms,
                recentTexts: recentTexts,
                styleHint: combinedStyleHint,
                cleanupProfileOverride: cleanupProfile,
                pauseAnnotatedTranscript: result.pauseAnnotatedTranscript,
                editExemplars: cloudEditExemplars,
                polishLevel: polishLevel,
                forbiddenContextTerms: forbiddenTerms,
                forbidLists: forbidLists,
                allowFreeUsage: false,
                expectedSessionID: pipelineSessionID,
                fallbackSenderName: fallbackSenderName,
                editExemplarsProvider: hostedEditExemplarsProvider
            )
        }
        guard let cleanupResult else {
            markLatency?("cloudCleanupEnd")
            return await localOutcome(
                reason: Task.isCancelled ? "cancelled" : "finishing_deadline",
                status: .fallbackLocal,
                attempted: cleanupStarted,
                cloudSubmission: cleanupStarted ? cloudContextPayload.personalizationSubmission : .none
            )
        }
        let cloudSubmission = cleanupResult.trace.attempted
            ? cloudContextPayload.personalizationSubmission
            : .none
        var cleanupTrace = cleanupResult.trace
        cleanupTrace.recordCloudContextSubmission(cloudSubmission)
        let cleanedCandidate = cleanupResult.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        markLatency?("cloudCleanupEnd")
        guard let cleaned = cleanedCandidate,
              !cleaned.isEmpty
        else {
            return await localOutcome(
                reason: cleanupResult.trace.sanitizerRejectReason
                    ?? cleanupResult.trace.fallbackReason
                    ?? "cloud_no_result",
                status: .fallbackLocal,
                attempted: cleanupResult.trace.attempted,
                accepted: cleanupResult.trace.accepted,
                path: cleanupResult.trace.path,
                sanitizerRejectReason: cleanupResult.trace.sanitizerRejectReason,
                clientDurationMs: cleanupResult.trace.clientDurationMs,
                serverDurationMs: cleanupResult.trace.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
        }

        // The cloud result has already consumed the single cleanup pass. A
        // deterministic content-preservation gate decides whether it is safe
        // to ship; rejection returns the local/raw path without asking another
        // model to vote on the rewrite. Offloaded so WordBoundaryGuard's
        // dictionary/spell-checker lookup never runs on `@MainActor`.
        let candidateDecision = await Task.detached(priority: .userInitiated) {
            DictationCleanupCandidateGate.resolve(
                original: transcript,
                candidate: cleaned
            )
        }.value
        if !candidateDecision.accepted {
            let reason = candidateDecision.issue?.rawValue
                ?? DictationQualityIssue.parallelClauseContentDeletion.rawValue
            let fallback = await localOutcome(
                reason: reason,
                status: .fallbackLocal,
                attempted: cleanupResult.trace.attempted,
                accepted: false,
                path: cleanupResult.trace.path,
                sanitizerRejectReason: cleanupResult.trace.sanitizerRejectReason,
                clientDurationMs: cleanupResult.trace.clientDurationMs,
                serverDurationMs: cleanupResult.trace.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
            return Outcome(
                text: fallback.text,
                cleanup: candidateDecision.applying(to: fallback.cleanup)
            )
        }
        // The account changed after cleanup: no quality repair under another
        // account, and the cleaned text is not used.
        if sessionChanged() {
            let fallback = await localOutcome(
                reason: "session_changed",
                status: .fallbackLocal,
                attempted: cleanupResult.trace.attempted,
                accepted: false,
                path: cleanupResult.trace.path,
                clientDurationMs: cleanupResult.trace.clientDurationMs,
                serverDurationMs: cleanupResult.trace.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
            var trace = fallback.cleanup
            trace.qualityRepairAttempted = false
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = "session_changed"
            return Outcome(text: fallback.text, cleanup: trace)
        }

        let liveFormatting = livePostAIFormattingProvider?(transcript)
        let activeResult = liveFormatting.map { result.withContextPacket($0.contextPacket) } ?? result
        let activeDictionaryTerms = liveFormatting?.dictionaryTerms ?? dictionaryTerms
        let activeStyleRule = liveFormatting != nil ? liveFormatting?.styleRule : explicitRule
        if let livePolishLevel = liveFormatting?.polishLevel,
           livePolishLevel == .verbatim || livePolishLevel != polishLevel {
            return await localOutcome(
                reason: livePolishLevel == .verbatim ? "polish_verbatim" : "polish_level_changed",
                status: .fallbackLocal,
                attempted: cleanupResult.trace.attempted,
                accepted: false,
                path: cleanupResult.trace.path,
                sanitizerRejectReason: nil,
                clientDurationMs: cleanupResult.trace.clientDurationMs,
                serverDurationMs: cleanupResult.trace.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
        }
        if activeStyleRule?.stylePolicy.listMarkers == .omit,
           WritingStyleRuleEngine.introducedBulletList(original: transcript, candidate: cleaned) {
            return await localOutcome(
                reason: "disallowed_bullet_list",
                status: .fallbackLocal,
                attempted: cleanupResult.trace.attempted,
                accepted: false,
                path: cleanupResult.trace.path,
                sanitizerRejectReason: "disallowed_bullet_list",
                clientDurationMs: cleanupResult.trace.clientDurationMs,
                serverDurationMs: cleanupResult.trace.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
        }
        let protectedCleaned = ContextualEntityRepair.repairScreenNamesOnly(
            cleaned,
            using: activeResult.contextPacket,
            dictionaryWrittenForms: activeDictionaryTerms,
            fallbackSenderName: fallbackSenderName
        )
        let normalized = EmailSignatureSupport.normalizeDictatedEmailText(
            protectedCleaned,
            mode: emailMode,
            fallbackSenderName: fallbackSenderName,
            existingFieldContent: activeResult.focusedFieldContent
        )
        let qualityOutcome = await qualityRepairIfNeeded(
            transcript: transcript,
            normalizedText: normalized,
            result: activeResult,
            cleanupProfile: cleanupProfile,
            listIntent: listIntent,
            emailMode: emailMode,
            styleRule: activeStyleRule,
            cleanupTrace: cleanupTrace,
            budget: budget,
            expectedSessionID: pipelineSessionID,
            dictionaryTermsOverride: liveFormatting?.dictionaryTerms,
            confirmedDictionaryTermsOverride: liveFormatting?.confirmedDictionaryTerms
        )
        let finalFormatting = livePostAIFormattingProvider?(transcript) ?? liveFormatting
        let finalStyleRule = finalFormatting != nil ? finalFormatting?.styleRule : activeStyleRule
        if let livePolishLevel = finalFormatting?.polishLevel,
           livePolishLevel == .verbatim || livePolishLevel != polishLevel {
            return await localOutcome(
                reason: livePolishLevel == .verbatim ? "polish_verbatim" : "polish_level_changed",
                status: .fallbackLocal,
                attempted: qualityOutcome.cleanup.attempted,
                accepted: false,
                path: qualityOutcome.cleanup.path,
                sanitizerRejectReason: nil,
                clientDurationMs: qualityOutcome.cleanup.clientDurationMs,
                serverDurationMs: qualityOutcome.cleanup.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
        }
        if finalStyleRule?.stylePolicy.listMarkers == .omit,
           WritingStyleRuleEngine.introducedBulletList(original: transcript, candidate: qualityOutcome.text) {
            return await localOutcome(
                reason: "disallowed_bullet_list",
                status: .fallbackLocal,
                attempted: qualityOutcome.cleanup.attempted,
                accepted: false,
                path: qualityOutcome.cleanup.path,
                sanitizerRejectReason: "disallowed_bullet_list",
                clientDurationMs: qualityOutcome.cleanup.clientDurationMs,
                serverDurationMs: qualityOutcome.cleanup.serverDurationMs,
                cloudSubmission: cloudSubmission
            )
        }
        return Outcome(
            text: applyingPostAIStyleAndCasing(
                qualityOutcome.text,
                styleRule: finalStyleRule,
                emailMode: emailMode,
                liveFormatting: finalFormatting
            ),
            cleanup: qualityOutcome.cleanup
        )
    }

    private func attemptDirectAICleanup(
        transcript: String,
        result: TranscriptionResult,
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile,
        listIntent: CloudProcessingSupport.ListIntent,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        styleRule: WritingStyleRule? = nil,
        polishLevel: DictationPolishLevel = .clean,
        budget: DictationFinishingBudget
    ) async -> Outcome? {
        guard directAICleanupWithStyleProvider != nil || directAICleanupProvider != nil else {
            return nil
        }
        onStage?(0.5, "Cleaning up…")
        let inputs = Self.directAICleanupInputs(
            transcript: transcript,
            result: result,
            confirmedDictionaryTerms: aiDictionaryTerms ?? dictionaryTerms
        )
        let styleInstruction = styleRule?.aiStyleInstruction(autoPunctuationEnabled: autoPunctuationEnabled)
        let aiResult = await budget.value { () -> (text: String, engineLabel: String)? in
            if let directAICleanupWithStyleProvider {
                return await directAICleanupWithStyleProvider(
                    transcript,
                    inputs.contextHint,
                    inputs.preferredTerms,
                    styleInstruction,
                    polishLevel
                )
            }
            if let directAICleanupProvider {
                return await directAICleanupProvider(
                    transcript,
                    inputs.contextHint,
                    inputs.preferredTerms
                )
            }
            return nil
        }
        guard case let .some(.some(resolved)) = aiResult else { return nil }
        let liveFormatting = livePostAIFormattingProvider?(transcript)
        let activeStyleRule = liveFormatting != nil ? liveFormatting?.styleRule : styleRule
        let activeResult = liveFormatting.map { result.withContextPacket($0.contextPacket) } ?? result
        let activeForbiddenTerms = liveFormatting?.forbiddenContextTerms ?? inputs.forbiddenContextTerms
        let activeDictionaryTerms = liveFormatting?.dictionaryTerms ?? dictionaryTerms
        let closedPath = Self.closedDirectAICleanupPath(for: resolved.engineLabel)
        if let disallowedReason = directAICleanupDisallowedReason(
            liveFormatting: liveFormatting,
            dispatchedPolishLevel: polishLevel
        ) {
            return await directAIFallbackOutcome(
                transcript: transcript,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: activeStyleRule,
                path: closedPath,
                fallbackReason: disallowedReason,
                sanitizerRejectReason: nil,
                liveFormatting: liveFormatting
            )
        }
        let rawCandidate = resolved.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawCandidate.isEmpty else {
            return await directAIFallbackOutcome(
                transcript: transcript,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: activeStyleRule,
                path: closedPath,
                fallbackReason: "empty-output",
                sanitizerRejectReason: "empty-output",
                liveFormatting: liveFormatting
            )
        }

        // Route direct AI output through the exact same sanitizer, fact guard,
        // language-change guard, and question/perspective checks as hosted cloud cleanup.
        // Only the style/polish-aware provider actually receives polished instructions;
        // legacy test hooks stay at `.clean`.
        let sanitizerPolishLevel: DictationPolishLevel = directAICleanupWithStyleProvider != nil ? polishLevel : .clean
        let senderName = fallbackSenderName
        let (sanitized, rejectedFusedCount) = await Task.detached(priority: .userInitiated) {
            let outcome = CloudProcessingSupport.sanitizePostProcessingOutput(
                original: transcript,
                result: rawCandidate,
                profile: cleanupProfile,
                polishLevel: sanitizerPolishLevel,
                forbiddenContextTerms: activeForbiddenTerms,
                fallbackSenderName: senderName
            )
            let fusedCount: Int
            if !outcome.accepted, outcome.reason == CloudProcessingSupport.wordBoundaryFusedRejectReason {
                fusedCount = WordBoundaryGuard.fusedSpanCount(before: transcript, after: rawCandidate)
            } else {
                fusedCount = 0
            }
            return (outcome, fusedCount)
        }.value
        guard sanitized.accepted else {
            let rejectReason = sanitized.reason ?? "sanitizer_rejected"
            if rejectReason == "negation-dropped" {
                let gateDecision = await Task.detached(priority: .userInitiated) {
                    DictationCleanupCandidateGate.resolve(
                        original: transcript,
                        candidate: rawCandidate
                    )
                }.value
                if !gateDecision.accepted && gateDecision.issue == .parallelClauseContentDeletion {
                    let fallback = await directAIFallbackOutcome(
                        transcript: transcript,
                        result: activeResult,
                        cleanupProfile: cleanupProfile,
                        listIntent: listIntent,
                        emailMode: emailMode,
                        styleRule: activeStyleRule,
                        path: closedPath,
                        fallbackReason: DictationQualityIssue.parallelClauseContentDeletion.rawValue,
                        sanitizerRejectReason: rejectReason,
                        liveFormatting: liveFormatting
                    )
                    return Outcome(
                        text: fallback.text,
                        cleanup: gateDecision.applying(to: fallback.cleanup)
                    )
                }
            }
            let fallback = await directAIFallbackOutcome(
                transcript: transcript,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: activeStyleRule,
                path: closedPath,
                fallbackReason: rejectReason,
                sanitizerRejectReason: rejectReason,
                liveFormatting: liveFormatting
            )
            if rejectReason == CloudProcessingSupport.wordBoundaryFusedRejectReason {
                var trace = fallback.cleanup
                trace.wordBoundaryFusedSpanCount += max(1, rejectedFusedCount)
                if !trace.qualityIssues.contains(DictationQualityIssue.wordBoundaryFused.rawValue) {
                    trace.qualityIssues.append(DictationQualityIssue.wordBoundaryFused.rawValue)
                }
                return Outcome(text: fallback.text, cleanup: trace)
            }
            return fallback
        }

        let sanitizedCandidate = sanitized.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedCandidate.isEmpty else {
            return await directAIFallbackOutcome(
                transcript: transcript,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: activeStyleRule,
                path: closedPath,
                fallbackReason: "empty-output",
                sanitizerRejectReason: "empty-output",
                liveFormatting: liveFormatting
            )
        }

        // Re-align screen names after LLM cleanup so a model can never revert
        // an aligned name (e.g. "Nik" -> "Nick") or lose freshly capitalized casing.
        let candidate = ContextualEntityRepair.repairScreenNamesOnly(
            sanitizedCandidate,
            using: activeResult.contextPacket,
            dictionaryWrittenForms: activeDictionaryTerms,
            fallbackSenderName: fallbackSenderName
        )

        let gateDecision = await Task.detached(priority: .userInitiated) {
            DictationCleanupCandidateGate.resolve(
                original: transcript,
                candidate: candidate
            )
        }.value
        guard gateDecision.accepted else {
            let reason = gateDecision.issue?.rawValue
                ?? DictationQualityIssue.parallelClauseContentDeletion.rawValue
            let fallback = await directAIFallbackOutcome(
                transcript: transcript,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: activeStyleRule,
                path: closedPath,
                fallbackReason: reason,
                sanitizerRejectReason: nil,
                liveFormatting: liveFormatting
            )
            return Outcome(
                text: fallback.text,
                cleanup: gateDecision.applying(to: fallback.cleanup)
            )
        }
        if activeStyleRule?.stylePolicy.listMarkers == .omit,
           WritingStyleRuleEngine.introducedBulletList(original: transcript, candidate: candidate) {
            return await directAIFallbackOutcome(
                transcript: transcript,
                result: activeResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: activeStyleRule,
                path: closedPath,
                fallbackReason: "disallowed_bullet_list",
                sanitizerRejectReason: "disallowed_bullet_list",
                liveFormatting: liveFormatting
            )
        }

        let normalized = EmailSignatureSupport.normalizeDictatedEmailText(
            candidate,
            mode: emailMode,
            fallbackSenderName: fallbackSenderName,
            existingFieldContent: activeResult.focusedFieldContent
        )
        let trace = DictationQualityTrace.Cleanup(
            status: .accepted,
            profile: String(describing: cleanupProfile),
            listIntent: listIntent.rawValue,
            attempted: true,
            accepted: true,
            path: closedPath,
            fallbackReason: nil,
            sanitizerRejectReason: nil,
            clientDurationMs: nil,
            serverDurationMs: nil
        )
        let repaired = await localQualityOutcome(
            transcript: transcript,
            normalizedText: normalized,
            result: activeResult,
            cleanupProfile: cleanupProfile,
            cleanupTrace: trace,
            dictionaryTermsOverride: liveFormatting?.dictionaryTerms
        ).outcome
        let finalFormatting = livePostAIFormattingProvider?(transcript) ?? liveFormatting
        let finalStyleRule = finalFormatting != nil ? finalFormatting?.styleRule : activeStyleRule
        let finalResult = finalFormatting.map { result.withContextPacket($0.contextPacket) } ?? activeResult
        if let disallowedReason = directAICleanupDisallowedReason(
            liveFormatting: finalFormatting,
            dispatchedPolishLevel: polishLevel
        ) {
            return await directAIFallbackOutcome(
                transcript: transcript,
                result: finalResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: finalStyleRule,
                path: closedPath,
                fallbackReason: disallowedReason,
                sanitizerRejectReason: nil,
                liveFormatting: finalFormatting
            )
        }
        if finalStyleRule?.stylePolicy.listMarkers == .omit,
           WritingStyleRuleEngine.introducedBulletList(original: transcript, candidate: repaired.text) {
            return await directAIFallbackOutcome(
                transcript: transcript,
                result: finalResult,
                cleanupProfile: cleanupProfile,
                listIntent: listIntent,
                emailMode: emailMode,
                styleRule: finalStyleRule,
                path: closedPath,
                fallbackReason: "disallowed_bullet_list",
                sanitizerRejectReason: "disallowed_bullet_list",
                liveFormatting: finalFormatting
            )
        }
        return Outcome(
            text: applyingPostAIStyleAndCasing(
                repaired.text,
                styleRule: finalStyleRule,
                emailMode: emailMode,
                liveFormatting: finalFormatting
            ),
            cleanup: repaired.cleanup
        )
    }

    private func directAICleanupDisallowedReason(
        liveFormatting: DirectCleanupPostAIFormattingSnapshot?,
        dispatchedPolishLevel: DictationPolishLevel
    ) -> String? {
        guard let liveFormatting else { return nil }
        if !liveFormatting.directAICleanupAllowed {
            return "ai_cleanup_disabled"
        }
        if liveFormatting.polishLevel == .verbatim {
            return "polish_verbatim"
        }
        if liveFormatting.polishLevel != dispatchedPolishLevel {
            return "polish_level_changed"
        }
        return nil
    }

    private func directAIFallbackOutcome(
        transcript: String,
        result: TranscriptionResult,
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile,
        listIntent: CloudProcessingSupport.ListIntent,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        styleRule: WritingStyleRule? = nil,
        path: String,
        fallbackReason: String,
        sanitizerRejectReason: String?,
        liveFormatting: DirectCleanupPostAIFormattingSnapshot? = nil
    ) async -> Outcome {
        let normalized = EmailSignatureSupport.normalizeDictatedEmailText(
            transcript,
            mode: emailMode,
            fallbackSenderName: fallbackSenderName,
            existingFieldContent: result.focusedFieldContent
        )
        let trace = DictationQualityTrace.Cleanup(
            status: .fallbackLocal,
            profile: String(describing: cleanupProfile),
            listIntent: listIntent.rawValue,
            attempted: true,
            accepted: false,
            path: path,
            fallbackReason: fallbackReason,
            sanitizerRejectReason: sanitizerRejectReason,
            clientDurationMs: nil,
            serverDurationMs: nil
        )
        let local = await localQualityOutcome(
            transcript: transcript,
            normalizedText: normalized,
            result: result,
            cleanupProfile: cleanupProfile,
            cleanupTrace: trace,
            dictionaryTermsOverride: liveFormatting?.dictionaryTerms
        ).outcome
        return applyingExplicitLocalStyle(
            local,
            styleRule: styleRule,
            emailMode: emailMode,
            liveFormatting: liveFormatting
        )
    }

    // MARK: - Quality repair

    private func qualityRepairIfNeeded(
        transcript: String,
        normalizedText: String,
        result: TranscriptionResult,
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile,
        listIntent: CloudProcessingSupport.ListIntent,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        styleRule: WritingStyleRule? = nil,
        cleanupTrace: DictationQualityTrace.Cleanup,
        budget: DictationFinishingBudget,
        expectedSessionID: UUID?,
        dictionaryTermsOverride: [String]? = nil,
        confirmedDictionaryTermsOverride: [String]? = nil
    ) async -> Outcome {
        let (localQuality, lint) = await localQualityOutcome(
            transcript: transcript,
            normalizedText: normalizedText,
            result: result,
            cleanupProfile: cleanupProfile,
            cleanupTrace: cleanupTrace,
            dictionaryTermsOverride: dictionaryTermsOverride
        )
        let candidateText = localQuality.text
        var trace = localQuality.cleanup

        let appKey = Self.appKey(for: result)
        let surfaceKind = Self.surfaceKind(for: result)

        trace.qualityPolicy = lint.policy.mode.rawValue
        trace.qualityIssuesAfterLocalRepair = lint.issueCodes
        guard lint.requiresRepair,
              shouldAttemptQualityRepair(
                  lint: lint,
                  cleanupProfile: cleanupProfile
              )
        else {
            return Outcome(text: candidateText, cleanup: trace)
        }

        guard isProEntitlement,
              cloudProcessingEnabled
        else {
            return Outcome(text: candidateText, cleanup: trace)
        }

        if let expectedSessionID, convexClient.authManager.activeSessionID != expectedSessionID {
            trace.qualityRepairAttempted = false
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = "session_changed"
            return Outcome(text: candidateText, cleanup: trace)
        }

        onStage?(0.68, "Polishing…")
        markLatency?("qualityRepairStart")
        let cloudContextPayload = CloudContextSanitizer.cleanupPayload(
            from: result.contextPacket
        )
        let confirmedDict: [String]
        if let confirmedDictionaryTermsOverride {
            confirmedDict = confirmedDictionaryTermsOverride
        } else {
            confirmedDict = aiDictionaryTerms ?? dictionaryTerms
        }
        let matcher = TranscriptTokenMatcher(transcript: transcript)
        let filteredBiasTerms = Self.filterHostedBiasTerms(
            cloudContextPayload.biasTerms,
            confirmedDictionaryTerms: confirmedDict,
            matcher: matcher
        )
        let forbiddenTerms = Self.forbiddenContextTerms(
            result: result,
            confirmedDictionaryTerms: confirmedDict,
            matcher: matcher
        )
        let repairStyleHint = Self.mergedStyleHint(
            explicitInstruction: styleRule?.aiStyleInstruction(autoPunctuationEnabled: autoPunctuationEnabled),
            learnedHint: cloudContextPayload.styleHint
        )
        var repairStarted = false
        let repairResult = await budget.value {
            if let expectedSessionID, convexClient.authManager.activeSessionID != expectedSessionID {
                return ConvexClient.DictationQualityRepairResult.notAttempted(reason: "session_changed")
            }
            repairStarted = true
            if let qualityRepairResultProvider { return await qualityRepairResultProvider() }
            return await convexClient.repairDictationQuality(
                originalTranscript: transcript,
                candidateText: candidateText,
                issues: lint.issueCodes,
                profile: cleanupProfile,
                listIntent: listIntent,
                windowTitle: result.windowTitle,
                appName: result.targetApp,
                bundleId: result.targetBundleId,
                browserURL: result.browserURL,
                dictionaryTerms: filteredBiasTerms,
                styleHint: repairStyleHint,
                forbiddenContextTerms: forbiddenTerms,
                forbidLists: styleRule?.stylePolicy.listMarkers == .omit,
                expectedSessionID: expectedSessionID,
                fallbackSenderName: fallbackSenderName
            )
        }
        markLatency?("qualityRepairEnd")

        guard let repairResult else {
            trace.qualityRepairAttempted = repairStarted
            if repairStarted { trace.recordCloudContextSubmission(cloudContextPayload.personalizationSubmission) }
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = Task.isCancelled ? "cancelled" : "finishing_deadline"
            return Outcome(text: candidateText, cleanup: trace)
        }
        trace.qualityRepairAttempted = repairResult.attempted
        trace.qualityRepairAccepted = repairResult.accepted
        trace.qualityRepairRejectReason = repairResult.rejectReason
        trace.qualityRepairClientDurationMs = repairResult.clientDurationMs
        trace.qualityRepairServerDurationMs = repairResult.serverDurationMs
        if repairResult.attempted {
            trace.recordCloudContextSubmission(
                cloudContextPayload.personalizationSubmission
            )
        }

        guard let repairedText = repairResult.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !repairedText.isEmpty
        else {
            return Outcome(text: candidateText, cleanup: trace)
        }

        let normalizedRepair = EmailSignatureSupport.normalizeDictatedEmailText(
            repairedText,
            mode: emailMode,
            fallbackSenderName: fallbackSenderName,
            existingFieldContent: result.focusedFieldContent
        )
        guard normalizedRepair != candidateText else {
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = "no_change"
            return Outcome(text: candidateText, cleanup: trace)
        }

        let repairedLanguage = language
        let repairedKnownTerms = knownTerms(
            for: result,
            dictionaryTermsOverride: dictionaryTermsOverride
        )
        let (postLint, repairDecision) = await Task.detached(priority: .userInitiated) {
            let postLint = DictationQualityLint.evaluate(
                originalTranscript: transcript,
                candidateText: normalizedRepair,
                profile: cleanupProfile,
                appKey: appKey,
                surfaceKind: surfaceKind,
                language: repairedLanguage,
                knownTerms: repairedKnownTerms
            )
            let repairDecision = DictationCleanupCandidateGate.resolve(
                original: transcript,
                candidate: normalizedRepair
            )
            return (postLint, repairDecision)
        }.value
        trace.qualityIssuesAfterRepair = postLint.issueCodes
        guard repairDecision.accepted else {
            trace.wordBoundaryFusedSpanCount += repairDecision.wordBoundaryFusedSpanCount
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = repairDecision.issue?.rawValue
                ?? DictationQualityIssue.parallelClauseContentDeletion.rawValue
            return Outcome(text: candidateText, cleanup: trace)
        }
        if Set(postLint.issueCodes).isSuperset(of: Set(lint.issueCodes)) {
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = "no_quality_improvement"
            return Outcome(text: candidateText, cleanup: trace)
        }
        let postRepairFormatting = livePostAIFormattingProvider?(transcript)
        let postRepairRule = postRepairFormatting != nil ? postRepairFormatting?.styleRule : styleRule
        if postRepairRule?.stylePolicy.listMarkers == .omit,
           (WritingStyleRuleEngine.introducedBulletList(original: candidateText, candidate: normalizedRepair)
               || WritingStyleRuleEngine.introducedBulletList(original: transcript, candidate: normalizedRepair)) {
            trace.qualityRepairAccepted = false
            trace.qualityRepairRejectReason = "disallowed_bullet_list"
            return Outcome(text: candidateText, cleanup: trace)
        }

        return Outcome(text: normalizedRepair, cleanup: trace)
    }

    private func applyingExplicitLocalStyle(
        _ outcome: Outcome,
        styleRule: WritingStyleRule?,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        liveFormatting: DirectCleanupPostAIFormattingSnapshot? = nil
    ) -> Outcome {
        guard emailMode != .signoffOnly, let styleRule else {
            return outcome
        }
        return Outcome(
            text: applyingPostAIStyleAndCasing(
                outcome.text,
                styleRule: styleRule,
                emailMode: emailMode,
                liveFormatting: liveFormatting
            ),
            cleanup: outcome.cleanup
        )
    }

    private func applyingPostAIStyleAndCasing(
        _ text: String,
        styleRule: WritingStyleRule?,
        emailMode: CloudProcessingSupport.EmailDictationMode,
        liveFormatting: DirectCleanupPostAIFormattingSnapshot? = nil
    ) -> String {
        var out = text
        if let styleRule {
            out = WritingStyleRuleEngine.applyDeterministicFormatting(
                out,
                policy: styleRule.stylePolicy,
                autoPunctuationEnabled: liveFormatting?.autoPunctuationEnabled ?? autoPunctuationEnabled,
                preserveEmailClosing: emailMode != .nonEmail,
                fallbackSenderName: fallbackSenderName
            )
        }
        let canonicalWrittenForms: [String]
        if let liveForms = liveFormatting?.eligibleDictionaryWrittenForms {
            canonicalWrittenForms = liveForms
        } else if let eligibleDictionaryWrittenForms {
            canonicalWrittenForms = eligibleDictionaryWrittenForms
        } else {
            canonicalWrittenForms = liveFormatting?.dictionaryTerms ?? dictionaryTerms
        }
        let activeLearnedCasings = liveFormatting?.learnedWordCasings ?? learnedWordCasings
        if !canonicalWrittenForms.isEmpty || !activeLearnedCasings.isEmpty {
            out = WritingStyleRuleEngine.restoreCanonicalCasings(
                out,
                writtenForms: canonicalWrittenForms,
                learnedCasings: activeLearnedCasings
            )
        }
        return out
    }

    private static func mergedStyleHint(
        explicitInstruction: String?,
        learnedHint: String?
    ) -> String? {
        let trimmedExplicit = explicitInstruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedLearned = learnedHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedExplicit.isEmpty && !trimmedLearned.isEmpty {
            return "\(trimmedExplicit)\n\(trimmedLearned)"
        }
        if !trimmedExplicit.isEmpty {
            return trimmedExplicit
        }
        if !trimmedLearned.isEmpty {
            return trimmedLearned
        }
        return nil
    }

    /// Runs lint + deterministic local repairs off `@MainActor` (spell-checker
    /// XPC can stall the main thread — APPLE-IOS-GD) and records both pre- and
    /// post-repair issue codes on the trace.
    private func localQualityOutcome(
        transcript: String,
        normalizedText: String,
        result: TranscriptionResult,
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile,
        cleanupTrace: DictationQualityTrace.Cleanup,
        dictionaryTermsOverride: [String]? = nil
    ) async -> (outcome: Outcome, postLocalLint: DictationQualityLintResult) {
        let appKey = Self.appKey(for: result)
        let surfaceKind = Self.surfaceKind(for: result)
        let activeLanguage = language
        let terms = knownTerms(for: result, dictionaryTermsOverride: dictionaryTermsOverride)
        let (locallyRepaired, lint, postLocalLint) = await Task.detached(priority: .userInitiated) {
            let initialLint = DictationQualityLint.evaluate(
                originalTranscript: transcript,
                candidateText: normalizedText,
                profile: cleanupProfile,
                appKey: appKey,
                surfaceKind: surfaceKind,
                language: activeLanguage,
                knownTerms: terms
            )
            let repaired = DictationQualityLint.applyLocalRepairs(
                to: normalizedText,
                original: transcript,
                policy: initialLint.policy,
                language: activeLanguage,
                knownTerms: terms
            )
            let finalLint = repaired == normalizedText
                ? initialLint
                : DictationQualityLint.evaluate(
                    originalTranscript: transcript,
                    candidateText: repaired,
                    profile: cleanupProfile,
                    appKey: appKey,
                    surfaceKind: surfaceKind,
                    language: activeLanguage,
                    knownTerms: terms
                )
            return (repaired, initialLint, finalLint)
        }.value

        var trace = cleanupTrace
        trace.qualityPolicy = lint.policy.mode.rawValue
        trace.qualityIssues = lint.issueCodes
        trace.qualityLocalRepairApplied = locallyRepaired != normalizedText
        trace.qualityIssuesAfterLocalRepair = postLocalLint.issueCodes
        return (Outcome(text: locallyRepaired, cleanup: trace), postLocalLint)
    }

    final class TranscriptTokenMatcher {
        private let exactTokens: Set<String>
        private let exactBigrams: Set<String>
        private let tokensByFirstAndLength: [String: [String]]
        private let tokensByLength: [Int: [String]]
        private let bigramsByLength: [Int: [String]]
        private let tokensBySoundKey: [String: [String]]
        private let bigramsBySoundKey: [String: [String]]
        private let tokensByExtendedKey: [String: [String]]
        private let bigramsByExtendedKey: [String: [String]]
        private var cache: [String: Bool] = [:]

        init(transcript: String) {
            let rawTokens: [String] = transcript
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
                .split { !($0.isLetter || $0.isNumber) }
                .map(String.init)
                .filter { $0.count >= 2 }
            let rawBigrams: [String] = rawTokens.count >= 2
                ? zip(rawTokens, rawTokens.dropFirst()).map { $0 + $1 }
                : []

            var seenTok = Set<String>()
            let uniqueTokens = rawTokens.filter { seenTok.insert($0).inserted }
            var seenBg = Set<String>()
            let uniqueBigrams = rawBigrams.filter { seenBg.insert($0).inserted }

            self.exactTokens = seenTok
            self.exactBigrams = seenBg

            var byFirstLen: [String: [String]] = [:]
            var byLen: [Int: [String]] = [:]
            var bySound: [String: [String]] = [:]
            var byExt: [String: [String]] = [:]
            for tok in uniqueTokens {
                byLen[tok.count, default: []].append(tok)
                if let first = tok.first {
                    byFirstLen["\(first):\(tok.count)", default: []].append(tok)
                }
                let letters = String(tok.filter(\.isLetter))
                if letters.count >= 2 {
                    bySound[ScreenNameSpellingRepair.soundKey(letters), default: []].append(tok)
                    if letters.count >= 4 {
                        let cls = ScreenNameSpellingRepair.initialSoundClass(letters)
                        let ext = ScreenNameSpellingRepair.extendedPhoneticKey(letters)
                        byExt["\(cls):\(ext)", default: []].append(tok)
                    }
                }
            }
            self.tokensByFirstAndLength = byFirstLen
            self.tokensByLength = byLen
            self.tokensBySoundKey = bySound
            self.tokensByExtendedKey = byExt

            var bgByLen: [Int: [String]] = [:]
            var bgBySound: [String: [String]] = [:]
            var bgByExt: [String: [String]] = [:]
            for bg in uniqueBigrams {
                bgByLen[bg.count, default: []].append(bg)
                let letters = String(bg.filter(\.isLetter))
                if letters.count >= 2 {
                    bgBySound[ScreenNameSpellingRepair.soundKey(letters), default: []].append(bg)
                    if letters.count >= 4 {
                        let cls = ScreenNameSpellingRepair.initialSoundClass(letters)
                        let ext = ScreenNameSpellingRepair.extendedPhoneticKey(letters)
                        bgByExt["\(cls):\(ext)", default: []].append(bg)
                    }
                }
            }
            self.bigramsByLength = bgByLen
            self.bigramsBySoundKey = bgBySound
            self.bigramsByExtendedKey = bgByExt
        }

        func matches(_ rawWord: String) -> Bool {
            let w = rawWord
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
                .filter { $0.isLetter || $0.isNumber }
            guard w.count >= 2 else { return false }
            if let cached = cache[w] { return cached }
            let matched = computeMatch(w)
            cache[w] = matched
            return matched
        }

        private func computeMatch(_ w: String) -> Bool {
            if exactTokens.contains(w) || exactBigrams.contains(w) { return true }

            let wLetters = String(w.filter(\.isLetter))
            if wLetters.count >= 2 {
                let sKey = ScreenNameSpellingRepair.soundKey(wLetters)
                if let bucket = tokensBySoundKey[sKey],
                   bucket.contains(where: { tok in
                       let tLetters = String(tok.filter(\.isLetter))
                       return tLetters.count >= 2
                           && CorrectionDiffEngine.levenshtein(tLetters, wLetters) <= 2
                   }) {
                    return true
                }
                if let bgBucket = bigramsBySoundKey[sKey],
                   bgBucket.contains(where: { bg in
                       let bLetters = String(bg.filter(\.isLetter))
                       return bLetters.count >= 2
                           && CorrectionDiffEngine.levenshtein(bLetters, wLetters) <= 2
                   }) {
                    return true
                }
                if wLetters.count >= 4 {
                    let eKey = "\(ScreenNameSpellingRepair.initialSoundClass(wLetters)):\(ScreenNameSpellingRepair.extendedPhoneticKey(wLetters))"
                    if let bucket = tokensByExtendedKey[eKey],
                       bucket.contains(where: { tok in
                           let tLetters = String(tok.filter(\.isLetter))
                           return tLetters.count >= 4 && ScreenNameSpellingRepair.phoneticallyMatches(tLetters, wLetters)
                       }) {
                        return true
                    }
                    if let bgBucket = bigramsByExtendedKey[eKey],
                       bgBucket.contains(where: { bg in
                           let bLetters = String(bg.filter(\.isLetter))
                           return bLetters.count >= 4 && ScreenNameSpellingRepair.phoneticallyMatches(bLetters, wLetters)
                       }) {
                        return true
                    }
                }
            }

            if w.count >= 3 {
                for len in max(3, w.count - 1)...(w.count + 1) {
                    if let bucket = tokensByLength[len],
                       bucket.contains(where: { CorrectionDiffEngine.levenshtein($0, w) <= 1 }) {
                        return true
                    }
                }
            }

            if w.count >= 5 {
                if let first = w.first {
                    for len in max(5, w.count - 2)...(w.count + 2) {
                        if let bucket = tokensByFirstAndLength["\(first):\(len)"],
                           bucket.contains(where: { CorrectionDiffEngine.levenshtein($0, w) <= 2 }) {
                            return true
                        }
                    }
                }
                for len in max(2, w.count - 1)...(w.count + 1) {
                    if let bucket = bigramsByLength[len],
                       bucket.contains(where: { CorrectionDiffEngine.levenshtein($0, w) <= 1 }) {
                        return true
                    }
                }
            }

            return false
        }
    }

    static func filterHostedBiasTerms(
        _ biasTerms: [String],
        confirmedDictionaryTerms: [String],
        matcher: TranscriptTokenMatcher
    ) -> [String] {
        let confirmedLower = Set(
            confirmedDictionaryTerms.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        )
        var seen = Set<String>()
        var filtered: [String] = []
        for term in biasTerms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            if confirmedLower.contains(key) {
                filtered.append(trimmed)
                continue
            }
            let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            if matcher.matches(trimmed) || parts.contains(where: { matcher.matches($0) }) {
                filtered.append(trimmed)
            }
        }
        return filtered
    }

    static func forbiddenContextTerms(
        result: TranscriptionResult,
        confirmedDictionaryTerms: [String],
        matcher: TranscriptTokenMatcher
    ) -> [String] {
        let confirmedDictLower = Set(
            confirmedDictionaryTerms.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
        )
        var seenForbidden = Set<String>()
        var forbidden: [String] = []

        func appendForbidden(_ term: String) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 3 else { return }
            let key = trimmed.lowercased()
            guard !confirmedDictLower.contains(key) else { return }
            guard seenForbidden.insert(key).inserted else { return }
            forbidden.append(trimmed)
        }

        if let packet = result.contextPacket {
            let rankedEntities = packet.entities.sorted { lhs, rhs in
                if lhs.rankingScore == rhs.rankingScore { return lhs.value < rhs.value }
                return lhs.rankingScore > rhs.rankingScore
            }
            let forbiddenEntityTypes: Set<ContextEntityType> = [
                .siteDomain, .url, .personName, .personHandle, .chatChannel,
                .filePath, .fileName, .emailAddress, .organization, .customTerm,
            ]
            for entity in rankedEntities where forbiddenEntityTypes.contains(entity.type) {
                guard entity.source != .dictionary && entity.source != .correctionMemory else {
                    continue
                }
                guard !confirmedDictLower.contains(entity.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                    continue
                }
                let parts = entity.value.split(whereSeparator: \.isWhitespace).map(String.init)
                let anyPartMatched = parts.contains { matcher.matches($0) }
                if !anyPartMatched && !matcher.matches(entity.value) {
                    appendForbidden(entity.value)
                    if entity.type == .personName, parts.count > 1 {
                        for part in parts where part.count >= 3 && !ContextEntityExtractor.isCommonDictionaryWord(part) {
                            appendForbidden(part)
                        }
                    }
                }
            }

            if let siteHost = packet.surface.siteHost, !matcher.matches(siteHost) {
                appendForbidden(siteHost)
            }
            if let siteName = packet.surface.siteName,
               siteName.count >= 3,
               !ContextEntityExtractor.isCommonDictionaryWord(siteName),
               !matcher.matches(siteName) {
                appendForbidden(siteName)
            }
        }

        if let browserURL = result.browserURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !browserURL.isEmpty {
            let normalized = browserURL
                .replacingOccurrences(of: #"^[a-zA-Z]+://"#, with: "", options: .regularExpression)
            if !normalized.isEmpty, !matcher.matches(normalized) {
                appendForbidden(normalized)
            }
        }

        return forbidden
    }

    /// Builds sanitized, transcript-relevant inputs for direct AI cleanup so
    /// unrelated URLs, file paths, handles, window titles, and screen names
    /// never poison the prompt or get inserted by small models.
    static func directAICleanupInputs(
        transcript: String,
        result: TranscriptionResult,
        confirmedDictionaryTerms: [String]
    ) -> (contextHint: String?, preferredTerms: [String], forbiddenContextTerms: [String]) {
        let surfaceKindLabel = result.contextPacket?.surface.kind
        let safeApp = result.targetApp?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let contextHint: String? = {
            if let safeApp,
               !safeApp.isEmpty,
               safeApp.count <= 60,
               !safeApp.contains("://"),
               !safeApp.contains("@"),
               !CleanupFactGuard.containsURLOrDomain(safeApp) {
                if let surfaceKindLabel,
                   surfaceKindLabel != .other,
                   surfaceKindLabel != .browser {
                    return "\(safeApp) (\(surfaceKindLabel.rawValue))"
                }
                return safeApp
            }
            if let surfaceKindLabel,
               surfaceKindLabel != .other,
               surfaceKindLabel != .browser {
                return surfaceKindLabel.rawValue
            }
            return nil
        }()

        let matcher = TranscriptTokenMatcher(transcript: transcript)

        var matchedScreenTerms: [String] = []
        var seenPreferred = Set<String>()
        var preferredTerms: [String] = []

        func appendPreferred(_ term: String) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, preferredTerms.count < 40 else { return }
            let key = trimmed.lowercased()
            guard seenPreferred.insert(key).inserted else { return }
            preferredTerms.append(trimmed)
        }

        if let packet = result.contextPacket {
            var candidateScreenValues: [(value: String, type: ContextEntityType)] = []
            if let recipient = packet.activeRecipient {
                candidateScreenValues.append((recipient.firstName, .personName))
                if recipient.fullName.caseInsensitiveCompare(recipient.firstName) != .orderedSame {
                    candidateScreenValues.append((recipient.fullName, .personName))
                }
            }
            let allowedScreenTypes: Set<ContextEntityType> = [.personName, .customTerm]
            let rankedEntities = packet.entities.sorted { lhs, rhs in
                if lhs.rankingScore == rhs.rankingScore { return lhs.value < rhs.value }
                return lhs.rankingScore > rhs.rankingScore
            }
            for entity in rankedEntities {
                guard !entity.isSensitive else { continue }
                guard entity.trustTier == .biasTerm || entity.trustTier == .grounding else { continue }
                if allowedScreenTypes.contains(entity.type) {
                    candidateScreenValues.append((entity.value, entity.type))
                }
            }

            for item in candidateScreenValues {
                let parts = item.value.split(whereSeparator: \.isWhitespace).map(String.init)
                let matchingParts = parts.filter { matcher.matches($0) }
                if matchingParts.count == parts.count, !parts.isEmpty {
                    matchedScreenTerms.append(item.value)
                } else if !matchingParts.isEmpty {
                    for part in matchingParts {
                        matchedScreenTerms.append(part)
                    }
                }
            }
        }

        let forbidden = forbiddenContextTerms(
            result: result,
            confirmedDictionaryTerms: confirmedDictionaryTerms,
            matcher: matcher
        )

        var matchedDictTerms: [String] = []
        var remainingDictTerms: [String] = []
        for term in confirmedDictionaryTerms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
            if matcher.matches(trimmed) || parts.contains(where: { matcher.matches($0) }) {
                matchedDictTerms.append(trimmed)
            } else {
                remainingDictTerms.append(trimmed)
            }
        }

        for term in matchedScreenTerms { appendPreferred(term) }
        for term in matchedDictTerms { appendPreferred(term) }
        for term in remainingDictTerms { appendPreferred(term) }

        return (contextHint, preferredTerms, forbidden)
    }

    /// Words the local repairs treat as words: the user's dictionary terms
    /// and the names on screen.
    private func knownTerms(
        for result: TranscriptionResult,
        dictionaryTermsOverride: [String]? = nil
    ) -> [String] {
        let activeDictionaryTerms = dictionaryTermsOverride ?? dictionaryTerms
        let screenEntityTerms = result.contextPacket?.entities.map(\.value) ?? []
        return activeDictionaryTerms + screenEntityTerms
    }

    private func shouldAttemptQualityRepair(
        lint: DictationQualityLintResult,
        cleanupProfile: CloudProcessingSupport.CleanupPromptProfile
    ) -> Bool {
        guard lint.policy.allowsCloudRepair else {
            return false
        }

        switch cleanupProfile {
        case .emailFull:
            return true
        case .default:
            return lint.issues.contains(.longUnstructuredText)
                || lint.issues.contains(.assistantArtifact)
        case .message, .emailFragment:
            return false
        }
    }

    private static func hasTargetContext(for result: TranscriptionResult) -> Bool {
        WritingStyleRuleEngine.hasValidTargetContext(for: result.contextPacket?.surface)
            || WritingStyleRuleEngine.hasNonEmptyMetadata([
                result.targetApp,
                result.targetBundleId,
                result.windowTitle,
                result.browserURL,
            ])
    }

    private static func appKey(for result: TranscriptionResult) -> String {
        CloudProcessingSupport.normalizeAppKey(
            appName: result.targetApp,
            bundleId: result.targetBundleId,
            windowTitle: result.windowTitle,
            browserURL: result.browserURL
        )
    }

    private static func surfaceKind(for result: TranscriptionResult) -> String {
        result.contextPacket?.surface.kind.rawValue
            ?? SurfaceClassifier.classify(
                appName: result.targetApp,
                bundleId: result.targetBundleId,
                windowTitle: result.windowTitle,
                browserURL: result.browserURL
            ).kind.rawValue
    }

    /// Maps free-form AI engine labels (which may include custom model IDs or hostnames)
    /// onto a closed, identifier-free token set before telemetry serialization.
    static func closedDirectAICleanupPath(for engineLabel: String) -> String {
        let trimmed = engineLabel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if trimmed.hasPrefix("apple intelligence") {
            return "direct_ai:apple_intelligence"
        }
        if trimmed.hasPrefix("ollama")
            || trimmed.hasPrefix("lm studio")
            || trimmed.hasPrefix("local ai")
        {
            return "direct_ai:local_ai"
        }
        if trimmed.hasSuffix("(subscription)")
            || trimmed.hasPrefix("claude code")
            || trimmed.hasPrefix("codex")
            || trimmed.hasPrefix("gemini cli")
        {
            return "direct_ai:subscription_cli"
        }
        if trimmed.hasPrefix("anthropic")
            || trimmed.hasPrefix("openai")
            || trimmed.hasPrefix("google gemini")
            || trimmed.hasPrefix("openrouter")
        {
            return "direct_ai:byok"
        }
        if trimmed.hasPrefix("custom (openai-compatible)") {
            return "direct_ai:custom"
        }
        return "direct_ai:other"
    }
}
