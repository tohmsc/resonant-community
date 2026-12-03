import Foundation

enum TransformFailure: Error, Equatable, Sendable {
    case featureDisabled
    case hipaaBlocked
    case aiEngineUnavailable
    case signInRequired
    /// The signed-in account changed (or signed out) during the transform;
    /// it stopped without a fallback or a report.
    case sessionSuperseded
    case subscriptionSyncFailed
    case emptyInput
    case serverError(String)
    case outputRejected(String)

    var userMessage: String {
        switch self {
        case .featureDisabled:
            "Selection transform is turned off in settings."
        case .hipaaBlocked:
            "HIPAA mode keeps processing on this Mac. Enable Apple Intelligence or a localhost Local AI server in Settings › AI & Processing."
        case .aiEngineUnavailable:
            "Configure Apple Intelligence, Local AI, or an API key in Settings › AI & Processing to rewrite highlighted text."
        case .signInRequired:
            "Sign in to transform selected text."
        case .sessionSuperseded:
            "Account changed during selection transform."
        case .subscriptionSyncFailed:
            "Could not verify your subscription. Check your connection and try again."
        case .emptyInput:
            "No text to transform. Select text and try again."
        case .serverError(let detail):
            "Transform failed: \(detail)"
        case .outputRejected(let reason):
            "Transform produced an unexpected result (\(reason)). Try rephrasing your instruction."
        }
    }
}

/// What the server decided for a selection transform.
enum SelectionTransformOutcome: Equatable, Sendable {
    /// Replacement text for the selection.
    case edited(String)
    /// Auto mode only: the speech is new wording to type over the selection.
    case replace
    /// Auto mode only: the model could not tell; leave the selection alone.
    case unclear
}

/// How sure the local check is that the speech is an instruction. Either way
/// the server model sees the selection and makes the final call.
enum SelectionTransformIntentMode: String, Sendable {
    /// Keyword match. Falls back to the legacy rewrite endpoints when the
    /// current endpoint is unavailable, as before.
    case likelyEdit = "likely_edit"
    /// No local signal. Only the endpoint that can decide is safe to call.
    case uncertain
}

// MARK: - Selection transform

extension ConvexClient {
    func transformSelection(
        command: String,
        selectedText: String,
        windowTitle: String?,
        appName: String?,
        bundleId: String?,
        browserURL: String?,
        dictionaryTerms: [String],
        recentTexts: [String],
        allowFreeUsage: Bool = false,
        routing: CloudProcessingSupport.SelectionTransformRouting? = nil,
        intentMode: SelectionTransformIntentMode = .likelyEdit,
        expectedSessionID: UUID? = nil
    ) async -> Result<SelectionTransformOutcome, TransformFailure> {
        guard settings.selectionTransformEnabled else {
            NSLog("[TransformDebug] ConvexClient.transformSelection aborted: feature disabled")
            return .failure(.featureDisabled)
        }

        guard !settings.hipaaMode else {
            NSLog("[TransformDebug] ConvexClient.transformSelection aborted: HIPAA mode active")
            return .failure(.hipaaBlocked)
        }

        guard let userID = resolvedUserID else {
            NSLog("[TransformDebug] ConvexClient.transformSelection aborted: no user id")
            return .failure(.signInRequired)
        }
        // Every refresh, status sync and endpoint attempt below belongs to
        // this session; if the account changes, stop.
        guard let sessionID = authManager.activeSessionID else {
            NSLog("[TransformDebug] ConvexClient.transformSelection aborted: no session")
            return .failure(.signInRequired)
        }
        // Asked for an account that is no longer signed in: send nothing.
        if let expectedSessionID, sessionID != expectedSessionID {
            return .failure(.sessionSuperseded)
        }

        let normalizedCommand = command.trimmedNilIfEmpty ?? ""
        let normalizedSelectedText = selectedText.trimmedNilIfEmpty ?? ""
        guard !normalizedCommand.isEmpty, !normalizedSelectedText.isEmpty else {
            NSLog(
                "[TransformDebug] ConvexClient.transformSelection aborted: empty input commandLen=%ld selectedLen=%ld",
                normalizedCommand.count,
                normalizedSelectedText.count
            )
            return .failure(.emptyInput)
        }

        // Self-heal: if token is missing, attempt a refresh before giving up
        if resolvedCloudBearerToken == nil {
            let outcome = await authManager.refreshSessionOutcome(forSessionID: sessionID)
            if outcome == .superseded || authManager.activeSessionID != sessionID {
                return .failure(.sessionSuperseded)
            }
            if outcome == .transientFailure {
                return .failure(.serverError(Self.transientRefreshErrorMessage))
            }
        }

        // Self-heal: if subscription status is stale, re-sync before giving up
        if !hasCloudAccess {
            await syncStatus()
            guard authManager.activeSessionID == sessionID else { return .failure(.sessionSuperseded) }
        }

        guard canPerformCloudRequest(allowFreeUsage: allowFreeUsage) else {
            NSLog(
                "[TransformDebug] ConvexClient.transformSelection blocked tokenPresent=%@ hasCloudAccess=%@ allowFreeUsage=%@",
                (resolvedCloudBearerToken != nil).description,
                hasCloudAccess.description,
                allowFreeUsage.description
            )
            if resolvedCloudBearerToken == nil {
                return .failure(.signInRequired)
            }
            if !hasCloudAccess, allowFreeUsage, isDailyFreeUsageExhausted {
                // canPerformCloudRequest short-circuited on the server-reported
                // daily limit — surface the quota message, not a sync failure.
                return .failure(.serverError("Daily free cloud processing limit reached."))
            }
            return .failure(.subscriptionSyncFailed)
        }

        let lengthPolicy = CloudProcessingSupport.selectionTransformLengthPolicy(
            command: normalizedCommand,
            selectedText: normalizedSelectedText,
            hasUnlimitedAccess: hasCloudAccess
        )
        let transformRouting = routing ?? CloudProcessingSupport.selectionTransformRouting(
            command: normalizedCommand,
            selectedText: normalizedSelectedText
        )
        let modelRoute: CloudTextModelRoute? = transformRouting.route == .advanced
            ? .selectionTransformAdvanced
            : nil
        let requestTimeoutMs = CloudTimeouts.selectionTransform(for: transformRouting.route)
        let normalizedWindowTitle = windowTitle?.trimmedNilIfEmpty ?? appName?.trimmedNilIfEmpty ?? ""
        let appKey = CloudProcessingSupport.normalizeAppKey(
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        // Don't send dictionary terms or recent texts for transforms — they're
        // for fixing STT errors in dictation cleanup, not for rewriting
        // already-written text. Including them causes the LLM to inject
        // the terms/content into its output.
        let baseArgs = cloudContextArgs(
            userID: userID,
            windowTitle: normalizedWindowTitle,
            dictionaryTerms: [],
            appKey: appKey,
            recentTexts: []
        )

        // Try primary endpoint, then two legacy fallbacks
        let endpoints: [CloudTextAttempt] = {
            var primary = baseArgs
            primary["command"] = normalizedCommand
            primary["selectedText"] = normalizedSelectedText
            primary["transformIntent"] = lengthPolicy.intent.rawValue
            primary["accessTier"] = lengthPolicy.accessTier.rawValue
            primary["maxOutputCharacters"] = lengthPolicy.maxOutputCharacters
            primary["maxOutputTokens"] = lengthPolicy.approximateMaxOutputTokens
            if let modelRoute {
                primary["modelRoute"] = modelRoute.rawValue
            }
            primary["intentMode"] = "auto"
            if intentMode == .likelyEdit {
                primary["intentHint"] = "edit"
            }

            var legacy = baseArgs
            legacy["transcript"] = normalizedSelectedText
            legacy["mode"] = "selection_transform"
            legacy["instruction"] = normalizedCommand

            let transcript = CloudProcessingSupport.buildSelectionTransformTranscript(
                command: normalizedCommand,
                selectedText: normalizedSelectedText
            )
            var cleanup = baseArgs
            cleanup["transcript"] = transcript

            let primaryAttempt = CloudTextAttempt(path: "cloudProcessing:transformSelection", args: primary, timeoutMs: requestTimeoutMs)
            // The legacy endpoints always rewrite. Uncertain speech may be plain
            // dictation, so only the endpoint that can decide is safe.
            guard intentMode == .likelyEdit else { return [primaryAttempt] }
            var attempts = [
                primaryAttempt,
                CloudTextAttempt(path: "cloudProcessing:processTranscript", args: legacy, timeoutMs: requestTimeoutMs),
            ]
            if !transcript.isEmpty {
                attempts.append(CloudTextAttempt(path: "cloudProcessing:processTranscript", args: cleanup, timeoutMs: requestTimeoutMs))
            }
            return attempts
        }()

        NSLog(
            "[TransformDebug] ConvexClient.transformSelection starting commandLen=%ld selectedLen=%ld appKey=%@ route=%@ reason=%@ endpoints=%ld",
            normalizedCommand.count,
            normalizedSelectedText.count,
            appKey,
            transformRouting.route.rawValue,
            transformRouting.reason,
            endpoints.count
        )

        let transformStartedAt = Date()

        @MainActor
        func sanitize(_ response: CloudTextResponse) -> (accepted: Bool, text: String, reason: String?) {
            CloudProcessingSupport.sanitizeSelectionTransformOutput(
                selectedText: normalizedSelectedText,
                result: response.text,
                command: normalizedCommand,
                lengthPolicy: lengthPolicy,
                structuredReply: response.intent != nil
            )
        }

        // Current servers say whether the model edited; older ones only edit.
        @MainActor
        func nonEditOutcome(_ response: CloudTextResponse) -> SelectionTransformOutcome? {
            switch response.intent {
            case "replace": .replace
            case "unclear": .unclear
            default: nil
            }
        }

        @MainActor
        func captureUsed(path: String, response: CloudTextResponse, fallbackReason: String?, includeModelRoute: Bool = true) {
            AnalyticsManager.shared.capture("cloud_processing_used", properties: cloudProcessingUsedProperties(
                path: path,
                appKey: appKey,
                clientDurationMs: Self.millisecondsSince(transformStartedAt),
                serverDurationMs: response.durationMs,
                fallbackReason: fallbackReason,
                selectionTransformRoute: transformRouting,
                modelRoute: includeModelRoute ? modelRoute : nil
            ))
        }

        @MainActor
        func captureRejected(path: String, reason: String, fallbackReason: String?, includeModelRoute: Bool = true) {
            AnalyticsManager.shared.capture("cloud_processing_failed", properties: cloudProcessingFailedProperties(
                path: path,
                appKey: appKey,
                clientDurationMs: Self.millisecondsSince(transformStartedAt),
                error: nil,
                fallbackReason: fallbackReason,
                sanitizerRejectReason: reason,
                selectionTransformRoute: transformRouting,
                modelRoute: includeModelRoute ? modelRoute : nil
            ))
        }

        var lastError: Error?
        var didRetrySanitizerFailure = false
        for (i, endpoint) in endpoints.enumerated() {
            let fallbackReason: String? = i == 0 ? nil : "primary_endpoint_failed"
            do {
                let response = try await runCloudTextAttempt(endpoint, expectedSessionID: sessionID)
                if response.truncated == true {
                    // The model chose to edit but ran out of room; a retry
                    // would hit the same limit.
                    NSLog("[TransformDebug] endpoint output truncated path=%@", endpoint.path)
                    captureRejected(path: endpoint.path, reason: "too-long", fallbackReason: fallbackReason)
                    return .failure(.outputRejected("too-long"))
                }
                if let outcome = nonEditOutcome(response) {
                    NSLog("[TransformDebug] endpoint decided not to edit path=%@ intent=%@", endpoint.path, response.intent ?? "nil")
                    captureUsed(path: endpoint.path, response: response, fallbackReason: fallbackReason)
                    return .success(outcome)
                }
                let sanitized = sanitize(response)
                if sanitized.accepted {
                    NSLog("[TransformDebug] endpoint success path=%@ responseLen=%ld", endpoint.path, sanitized.text.count)
                    captureUsed(path: endpoint.path, response: response, fallbackReason: fallbackReason)
                    return .success(.edited(sanitized.text))
                }

                let reason = sanitized.reason ?? "unknown"
                NSLog("[TransformDebug] endpoint rejected path=%@ reason=%@", endpoint.path, reason)
                if i == 0,
                   !didRetrySanitizerFailure,
                   Self.shouldRetrySelectionTransformSanitizerFailure(reason) {
                    didRetrySanitizerFailure = true
                    var retryArgs = endpoint.args
                    retryArgs["retryReason"] = reason
                    retryArgs["strictReplacementOnly"] = true
                    // The model already chose to edit; the retry only fixes the output.
                    retryArgs.removeValue(forKey: "intentMode")
                    retryArgs.removeValue(forKey: "intentHint")
                    retryArgs["command"] = Self.strictSelectionTransformRetryCommand(
                        command: normalizedCommand,
                        reason: reason,
                        maxOutputCharacters: lengthPolicy.maxOutputCharacters
                    )
                    do {
                        let retryResponse = try await runCloudTextAttempt(CloudTextAttempt(
                            path: endpoint.path,
                            args: retryArgs,
                            timeoutMs: requestTimeoutMs
                        ), expectedSessionID: sessionID)
                        let retrySanitized = sanitize(retryResponse)
                        if retrySanitized.accepted {
                            NSLog(
                                "[TransformDebug] endpoint retry success path=%@ responseLen=%ld reason=%@",
                                endpoint.path,
                                retrySanitized.text.count,
                                reason
                            )
                            captureUsed(path: endpoint.path, response: retryResponse, fallbackReason: "sanitizer_retry_\(reason)")
                            return .success(.edited(retrySanitized.text))
                        }
                        NSLog(
                            "[TransformDebug] endpoint retry rejected path=%@ originalReason=%@ retryReason=%@",
                            endpoint.path,
                            reason,
                            retrySanitized.reason ?? "unknown"
                        )
                    } catch is CancellationError {
                        // The account changed mid-transform.
                        return .failure(.sessionSuperseded)
                    } catch {
                        NSLog(
                            "[TransformDebug] endpoint retry failed path=%@ reason=%@ error=%@",
                            endpoint.path,
                            reason,
                            String(describing: error)
                        )
                    }
                }
                captureRejected(path: endpoint.path, reason: reason, fallbackReason: fallbackReason)
                return .failure(.outputRejected(reason))
            } catch is CancellationError {
                // The account changed mid-transform: no fallback, no report.
                return .failure(.sessionSuperseded)
            } catch {
                lastError = error
                let errorText = String(describing: error)
                NSLog("[TransformDebug] endpoint failed path=%@ error=%@", endpoint.path, errorText)
                if CloudErrorClassifier.isDailyLimit(errorText) {
                    break
                }
                if i == 0,
                   modelRoute != nil,
                   Self.shouldRetrySelectionTransformWithoutModelRoute(errorText: errorText) {
                    var retryArgs = endpoint.args
                    retryArgs.removeValue(forKey: "modelRoute")
                    NSLog("[TransformDebug] retrying transform without unsupported modelRoute path=%@", endpoint.path)
                    do {
                        let retryResponse = try await runCloudTextAttempt(CloudTextAttempt(
                            path: endpoint.path,
                            args: retryArgs,
                            timeoutMs: requestTimeoutMs
                        ), expectedSessionID: sessionID)
                        if let outcome = nonEditOutcome(retryResponse) {
                            captureUsed(
                                path: endpoint.path,
                                response: retryResponse,
                                fallbackReason: "model_route_unsupported",
                                includeModelRoute: false
                            )
                            return .success(outcome)
                        }
                        let retrySanitized = sanitize(retryResponse)
                        if retrySanitized.accepted {
                            captureUsed(
                                path: endpoint.path,
                                response: retryResponse,
                                fallbackReason: "model_route_unsupported",
                                includeModelRoute: false
                            )
                            return .success(.edited(retrySanitized.text))
                        }
                        let reason = retrySanitized.reason ?? "unknown"
                        captureRejected(
                            path: endpoint.path,
                            reason: reason,
                            fallbackReason: "model_route_unsupported",
                            includeModelRoute: false
                        )
                        return .failure(.outputRejected(reason))
                    } catch is CancellationError {
                        return .failure(.sessionSuperseded)
                    } catch {
                        lastError = error
                        NSLog(
                            "[TransformDebug] transform retry without modelRoute failed path=%@ error=%@",
                            endpoint.path,
                            String(describing: error)
                        )
                    }
                }
            }
        }

        // Never report or classify failures for an account that is gone.
        guard authManager.activeSessionID == sessionID else { return .failure(.sessionSuperseded) }
        if let lastError {
            NSLog("[TransformDebug] all endpoints failed finalError=%@", String(describing: lastError))
            let errorText = String(describing: lastError)
            AnalyticsManager.shared.capture("cloud_processing_failed", properties: cloudProcessingFailedProperties(
                path: "cloudProcessing:transformSelection",
                appKey: appKey,
                clientDurationMs: Self.millisecondsSince(transformStartedAt),
                error: lastError,
                fallbackReason: CloudErrorClassifier.isDailyLimit(errorText) ? "daily_limit_reached" : "all_endpoints_failed",
                selectionTransformRoute: transformRouting,
                modelRoute: modelRoute
            ))
            SentryManager.shared.cloudProcessingError(path: "cloudProcessing:transformSelection", error: lastError)
            if CloudErrorClassifier.isDailyLimit(errorText) {
                return .failure(.serverError("Daily free cloud processing limit reached."))
            }
            if case ConvexError.sessionExpired = lastError {
                return .failure(.signInRequired)
            }
        }
        return .failure(.serverError(lastError?.localizedDescription ?? "All endpoints failed"))
    }

    nonisolated static func shouldRetrySelectionTransformSanitizerFailure(_ reason: String) -> Bool {
        switch reason {
        case "too-long", "command-echo", "assistant-response", "transform-explanation", "empty-output":
            return true
        default:
            return false
        }
    }

    nonisolated static func selectionTransformTimeoutMs(
        for route: CloudProcessingSupport.SelectionTransformRouting.Route
    ) -> Int {
        CloudTimeouts.selectionTransform(for: route)
    }

    nonisolated static func shouldRetrySelectionTransformWithoutModelRoute(errorText: String) -> Bool {
        CloudErrorClassifier.hasExtraFieldValidationError(errorText, fields: ["modelRoute"])
    }

    nonisolated static func strictSelectionTransformRetryCommand(
        command: String,
        reason: String,
        maxOutputCharacters: Int
    ) -> String {
        """
        \(command)

        Retry because the previous response was rejected: \(reason).
        Return only the replacement text for the selected text.
        Do not repeat this instruction.
        Do not explain the rewrite.
        Do not include before/after labels.
        Keep the output under \(maxOutputCharacters) characters unless the selected text itself requires that much space.
        """
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
