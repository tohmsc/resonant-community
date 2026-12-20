import XCTest
@testable import Resonant

@MainActor
final class DictationCleanupRequestBoundaryTests: XCTestCase {
    private let transcript = "Please send the report tomorrow morning."
    private let rawExample = DictationEditExemplar(
        original: "Please email alice@example.com and send report ABCD123456789 tomorrow morning.",
        edited: "please email updated@example.org and send report ZXCV123456789 tomorrow morning"
    )

    func testRawExamplesAreAbsentByDefaultWhileStructuredStyleHintRemains() async {
        let settings = SettingsManager.shared
        let saved = savePrivacySettings(settings)
        defer { restorePrivacySettings(saved, to: settings) }
        settings.cloudProcessingEnabled = true
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = false

        let client = makeClient()
        var capturedRequest: ConvexClient.DictationCleanupRequest?
        var capturedAttempt: CloudTextAttempt?

        _ = await client.processDictationCleanupDetailed(
            transcript: transcript,
            windowTitle: "General",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            styleHint: "Prefer concise lowercase messages.",
            cleanupProfileOverride: .message,
            editExemplars: [rawExample],
            attemptRunner: { request, attempt in
                capturedRequest = request
                capturedAttempt = attempt
                return ConvexClient.CloudTextResponse(text: self.transcript, durationMs: 1)
            }
        )

        XCTAssertEqual(capturedRequest?.editExemplars, [rawExample])
        XCTAssertEqual(capturedAttempt?.args["styleHint"] as? String, "Prefer concise lowercase messages.")
        XCTAssertFalse(instruction(in: capturedAttempt).contains("Personal style examples"))
        XCTAssertFalse(instruction(in: capturedAttempt).contains("alice@example.com"))
    }

    func testOptInSendsOnlySanitizedExamples() async {
        let settings = SettingsManager.shared
        let saved = savePrivacySettings(settings)
        defer { restorePrivacySettings(saved, to: settings) }
        settings.cloudProcessingEnabled = true
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = true

        let client = makeClient()
        var capturedAttempt: CloudTextAttempt?

        _ = await client.processDictationCleanupDetailed(
            transcript: transcript,
            windowTitle: "General",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            cleanupProfileOverride: .message,
            editExemplars: [rawExample],
            attemptRunner: { _, attempt in
                capturedAttempt = attempt
                return ConvexClient.CloudTextResponse(text: self.transcript, durationMs: 1)
            }
        )

        let finalInstruction = instruction(in: capturedAttempt)
        XCTAssertTrue(finalInstruction.contains("Personal style examples"))
        XCTAssertTrue(finalInstruction.contains("[redacted-email]"))
        XCTAssertTrue(finalInstruction.contains("[redacted-identifier]"))
        XCTAssertFalse(finalInstruction.contains("alice@example.com"))
        XCTAssertFalse(finalInstruction.contains("ABCD123456789"))
    }

    func testHIPAAModeAlwaysRemovesExamplesDespiteEarlierOptIn() async {
        let settings = SettingsManager.shared
        let saved = savePrivacySettings(settings)
        defer { restorePrivacySettings(saved, to: settings) }
        settings.cloudProcessingEnabled = true
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = true
        settings.hipaaMode = true

        let client = makeClient()
        var capturedAttempt: CloudTextAttempt?

        _ = await client.processDictationCleanupDetailed(
            transcript: transcript,
            windowTitle: "General",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            cleanupProfileOverride: .message,
            editExemplars: [rawExample],
            attemptRunner: { _, attempt in
                capturedAttempt = attempt
                return ConvexClient.CloudTextResponse(text: self.transcript, durationMs: 1)
            }
        )

        XCTAssertFalse(settings.cloudPersonalizationExamplesEnabled)
        XCTAssertFalse(instruction(in: capturedAttempt).contains("Personal style examples"))
    }

    func testFallbackRebuildsArgumentsAfterConsentIsRevokedDuringPrimaryFailure() async {
        let settings = SettingsManager.shared
        let saved = savePrivacySettings(settings)
        defer { restorePrivacySettings(saved, to: settings) }
        settings.cloudProcessingEnabled = true
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = true

        let client = makeClient()
        var attempts: [CloudTextAttempt] = []

        _ = await client.processDictationCleanupDetailed(
            transcript: transcript,
            windowTitle: "General",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            cleanupProfileOverride: .message,
            editExemplars: [rawExample],
            attemptRunner: { _, attempt in
                attempts.append(attempt)
                if attempts.count == 1 {
                    settings.cloudPersonalizationExamplesEnabled = false
                    throw self.missingPrimaryEndpointError()
                }
                return ConvexClient.CloudTextResponse(text: self.transcript, durationMs: 1)
            }
        )

        XCTAssertEqual(attempts.map(\.path), [
            "cloudProcessing:processDictationCleanup",
            "cloudProcessing:processTranscript",
        ])
        XCTAssertTrue(instruction(in: attempts.first).contains("Personal style examples"))
        XCTAssertFalse(instruction(in: attempts.last).contains("Personal style examples"))
        XCTAssertFalse(instruction(in: attempts.last).contains("alice@example.com"))
    }

    func testFallbackRebuildsArgumentsAfterHIPAAIsEnabledDuringPrimaryFailure() async {
        let settings = SettingsManager.shared
        let saved = savePrivacySettings(settings)
        defer { restorePrivacySettings(saved, to: settings) }
        settings.cloudProcessingEnabled = true
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = true

        let client = makeClient()
        var attempts: [CloudTextAttempt] = []

        _ = await client.processDictationCleanupDetailed(
            transcript: transcript,
            windowTitle: "General",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            cleanupProfileOverride: .message,
            editExemplars: [rawExample],
            attemptRunner: { _, attempt in
                attempts.append(attempt)
                if attempts.count == 1 {
                    settings.hipaaMode = true
                    throw self.missingPrimaryEndpointError()
                }
                return ConvexClient.CloudTextResponse(text: self.transcript, durationMs: 1)
            }
        )

        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(instruction(in: attempts.first).contains("Personal style examples"))
        XCTAssertFalse(instruction(in: attempts.last).contains("Personal style examples"))
        XCTAssertFalse(settings.cloudPersonalizationExamplesEnabled)
    }

    func testFallbackRevalidatesLiveEditExemplarsAgainstSuppressionBeforeDispatch() async throws {
        let settings = SettingsManager.shared
        let saved = savePrivacySettings(settings)
        defer { restorePrivacySettings(saved, to: settings) }
        settings.cloudProcessingEnabled = true
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = true

        let dictionaryStore = DictionaryStore()
        let memoryStore = PersonalizationMemoryStore()
        memoryStore.exemplarReviewMode = { .off }
        memoryStore.dictionarySuppressionUnverifiedProvider = { false }
        memoryStore.dictionaryPairSuppressionProvider = { spoken, written in
            dictionaryStore.hasSuppressedMapping(spoken: spoken, written: written)
        }

        let slackContext = CorrectionObservationContext(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "General",
            browserURL: nil,
            contextPacket: nil
        )
        let slackSurface = slackContext.surface
        let recordedOrNil = await memoryStore.recordCorrectionEventReturningExemplar(
            pastedText: "Hey team, we will google the details tomorrow.",
            editedText: "Hey team, we'll Google the details tomorrow.",
            rawTranscript: nil,
            corrections: [],
            context: slackContext,
            wasEdited: true,
            capabilities: .correctionDerivedMutations
        )
        let recorded = try XCTUnwrap(recordedOrNil)

        let client = makeClient()
        var attempts: [CloudTextAttempt] = []
        _ = await client.processDictationCleanupDetailed(
            transcript: transcript,
            windowTitle: "General",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            dictionaryTerms: [],
            recentTexts: [],
            cleanupProfileOverride: .message,
            editExemplars: [recorded.exemplar],
            editExemplarsProvider: {
                memoryStore.filterActiveEditExemplars([recorded.exemplar], for: slackSurface)
            },
            attemptRunner: { _, attempt in
                attempts.append(attempt)
                if attempts.count == 1 {
                    dictionaryStore.declineSuggestion(spoken: "google", written: "Google")
                    throw self.missingPrimaryEndpointError()
                }
                return ConvexClient.CloudTextResponse(text: self.transcript, durationMs: 1)
            }
        )

        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(instruction(in: attempts.first).contains("Personal style examples"))
        XCTAssertTrue(instruction(in: attempts.first).contains("Google the details"))
        XCTAssertFalse(instruction(in: attempts.last).contains("Personal style examples"))
        XCTAssertFalse(instruction(in: attempts.last).contains("Google the details"))
    }

    func testDisclosurePromisesOnlyLimitedRedactionAndLocalDefault() {
        let copy = [
            PersonalizationDisclosureCopy.localMemory,
            PersonalizationDisclosureCopy.cloudExamples,
            PersonalizationDisclosureCopy.deviceLocalConsent,
            PersonalizationDisclosureCopy.hipaaDisabled,
        ].joined(separator: " ")

        XCTAssertTrue(copy.contains("Corrections stay local by default"))
        XCTAssertTrue(copy.contains("up to three prior correction snippets"))
        XCTAssertTrue(copy.contains("limited automatic redaction"))
        XCTAssertTrue(copy.contains("only to this Mac"))
        XCTAssertFalse(copy.localizedCaseInsensitiveContains("anonymous"))
        XCTAssertFalse(copy.localizedCaseInsensitiveContains("private"))
    }

    func testDirectAICleanupPathUsesClosedTokensWithoutLeakingModelLabels() {
        let samples: [(label: String, expected: String)] = [
            ("Apple Intelligence (On-device)", "direct_ai:apple_intelligence"),
            ("Ollama · llama3.2:latest", "direct_ai:local_ai"),
            ("LM Studio · custom-gguf-path", "direct_ai:local_ai"),
            ("Claude Code (Subscription)", "direct_ai:subscription_cli"),
            ("Codex CLI (Subscription)", "direct_ai:subscription_cli"),
            ("Gemini CLI (Subscription)", "direct_ai:subscription_cli"),
            ("Anthropic · claude-sonnet-4-6", "direct_ai:byok"),
            ("OpenAI · ft:internal-org:model-42", "direct_ai:byok"),
            ("Google Gemini · gemini-2.5-flash", "direct_ai:byok"),
            ("OpenRouter · acme/private-model", "direct_ai:byok"),
            ("Custom (OpenAI-compatible) · https://corp.internal/v1", "direct_ai:custom"),
            ("Unknown Engine / secret-host", "direct_ai:other"),
        ]

        let allowedTokens: Set<String> = [
            "direct_ai:apple_intelligence",
            "direct_ai:local_ai",
            "direct_ai:subscription_cli",
            "direct_ai:byok",
            "direct_ai:custom",
            "direct_ai:other",
        ]

        for sample in samples {
            let mapped = DictationCleanupPipeline.closedDirectAICleanupPath(for: sample.label)
            XCTAssertEqual(mapped, sample.expected, "Unexpected mapping for \(sample.label)")
            XCTAssertTrue(allowedTokens.contains(mapped))
            XCTAssertFalse(mapped.contains("·"))
            XCTAssertFalse(mapped.contains("internal"))
            XCTAssertFalse(mapped.contains("secret"))
        }
    }

    func testDirectAICleanupPipelineEmitsClosedPathInTrace() async {
        let raw = "Um, let's check the quarterly budget numbers before Friday's meeting and send an update to Sarah."
        let cleaned = "Let's check the quarterly budget numbers before Friday's meeting and send an update to Sarah."
        var pipeline = DictationCleanupPipeline(
            convexClient: makeClient(),
            cloudProcessingEnabled: false,
            lowLatencyMode: false,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.directAICleanupProvider = { _, _, _ in
            (text: cleaned, engineLabel: "OpenAI · ft:secret-client-model")
        }

        let result = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 4.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: "Notes",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: nil
        )

        let outcome = await pipeline.resolve(
            transcript: raw,
            result: result,
            emailMode: .nonEmail
        )

        XCTAssertEqual(outcome.cleanup.status, .accepted)
        XCTAssertEqual(outcome.cleanup.path, "direct_ai:byok")
        XCTAssertFalse(outcome.cleanup.path?.contains("secret-client-model") ?? true)
    }

    private func makeClient() -> ConvexClient {
        let authManager = AuthManager()
        authManager.userId = "cloud-consent-test-user"
        authManager.cloudAuthToken = "header.payload.signature"
        let client = ConvexClient(authManager: authManager)
        client.hasCloudAccess = true
        return client
    }

    private func instruction(in attempt: CloudTextAttempt?) -> String {
        attempt?.args["instruction"] as? String ?? ""
    }

    private func missingPrimaryEndpointError() -> Error {
        ConvexError.serverError(
            "Could not find public function cloudProcessing:processDictationCleanup"
        )
    }

    private func savePrivacySettings(_ settings: SettingsManager) -> PrivacySettingsSnapshot {
        PrivacySettingsSnapshot(
            cloudProcessingEnabled: settings.cloudProcessingEnabled,
            hipaaMode: settings.hipaaMode,
            examplesEnabled: settings.cloudPersonalizationExamplesEnabled
        )
    }

    private func restorePrivacySettings(
        _ snapshot: PrivacySettingsSnapshot,
        to settings: SettingsManager
    ) {
        settings.cloudProcessingEnabled = snapshot.cloudProcessingEnabled
        settings.hipaaMode = false
        settings.cloudPersonalizationExamplesEnabled = snapshot.examplesEnabled
        settings.hipaaMode = snapshot.hipaaMode
    }

    private struct PrivacySettingsSnapshot {
        let cloudProcessingEnabled: Bool
        let hipaaMode: Bool
        let examplesEnabled: Bool
    }
}
