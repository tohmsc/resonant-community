import AppKit
import XCTest
@testable import Resonant

/// The word-boundary checks through the production wiring: the
/// post-processing pipeline, the cloud cleanup pipeline (candidate gate and
/// local repairs) and the delivery decision `AppState.handleResult` makes.
/// A join an earlier layer accepted must reach the user as accepted, and a
/// fused sentence must not.
@MainActor
final class WordBoundaryRoundTripTests: XCTestCase {

    private static let configuration = PostProcessingConfiguration(
        removeFillersEnabled: true,
        removeFalseStartsEnabled: true,
        itnEnabled: true,
        autoPunctuationEnabled: true,
        bulletPointsEnabled: true
    )

    private static let acceptedCleanupTrace = DictationQualityTrace.Cleanup(
        status: .accepted,
        profile: "default",
        listIntent: "none",
        attempted: true,
        accepted: true,
        path: "test",
        fallbackReason: nil,
        sanitizerRejectReason: nil,
        clientDurationMs: 1,
        serverDurationMs: 1
    )

    private func correction(_ spoken: String, _ written: String) throws -> DictionaryCorrectionSnapshot {
        DictionaryCorrectionSnapshot(
            spoken: spoken,
            written: written,
            regex: try NSRegularExpression(
                pattern: #"\b"# + NSRegularExpression.escapedPattern(for: spoken) + #"\b"#,
                options: [.caseInsensitive]
            )
        )
    }

    private func result(text: String, raw: String) -> TranscriptionResult {
        TranscriptionResult(
            text: text,
            rawTranscript: raw,
            duration: 1,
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
            visibleTextSnippets: nil
        )
    }

    /// Raw transcript through the pipeline, the cloud cleanup's local path
    /// (`DictationCleanupPipeline.resolve` with `cloudCandidate` as the
    /// model's answer: the candidate gate, then the lint's local repairs)
    /// and the delivery decision, as one dictation takes them. The pipeline
    /// type itself needs a `ConvexClient`, whose `AuthManager` reads the
    /// keychain; `testCleanupPipelineOrchestration` covers it where that is
    /// allowed.
    private func deliver(
        raw: String,
        language: String?,
        corrections: [DictionaryCorrectionSnapshot] = [],
        cloudCandidate: String? = nil
    ) -> (postProcessed: String, resolved: String, delivered: String) {
        let processed = PostProcessingPipeline.run(
            raw,
            configuration: Self.configuration,
            corrections: corrections,
            language: language
        ).text
        let dictationResult = result(text: processed, raw: raw)
        let terms = corrections.map(\.written)
        var cleaned = processed
        if let cloudCandidate {
            let decision = DictationCleanupCandidateGate.resolve(original: processed, candidate: cloudCandidate)
            cleaned = decision.accepted ? cloudCandidate : processed
        }
        let lint = DictationQualityLint.evaluate(
            originalTranscript: processed,
            candidateText: cleaned,
            profile: .default,
            appKey: nil,
            surfaceKind: nil,
            language: language,
            knownTerms: terms
        )
        let resolved = DictationQualityLint.applyLocalRepairs(
            to: cleaned,
            policy: lint.policy,
            language: language,
            knownTerms: terms
        )
        let delivered = AppState.deliveryWordBoundary(
            resolvedText: resolved,
            selectionTransformUsed: false,
            result: dictationResult,
            language: language,
            dictionaryTerms: terms
        ).text
        return (processed, resolved, delivered)
    }

    func testCleanupPipelineOrchestration() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["RESONANT_TESTS_ALLOW_KEYCHAIN"] != nil
                || ProcessInfo.processInfo.environment["CI"] != nil,
            "AuthManager reads the keychain"
        )
        let raw = "we use mail chimp for the newsletter and the onboarding emails"
        let candidate = "We use Mailchimp for the newsletter and the onboarding emails."
        let processed = PostProcessingPipeline.run(raw, configuration: Self.configuration, corrections: [], language: "en").text
        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: true,
            lowLatencyMode: false,
            isLoggedIn: true,
            hasUnlimitedAccess: true,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.language = "en"
        pipeline.cleanupResultProvider = {
            ConvexClient.DictationCleanupResult(text: candidate, trace: Self.acceptedCleanupTrace)
        }
        let resolved = await pipeline.resolve(transcript: processed, result: result(text: processed, raw: raw), emailMode: .nonEmail).text
        XCTAssertEqual(resolved, candidate)
        XCTAssertEqual(
            AppState.deliveryWordBoundary(
                resolvedText: resolved,
                selectionTransformUsed: false,
                result: result(text: processed, raw: raw),
                language: "en",
                dictionaryTerms: []
            ).text,
            candidate
        )
    }

    // MARK: - Accepted joins survive

    func testMultiWordDictionaryEntrySurvivesDelivery() throws {
        let cases: [(String, String, String)] = [
            ("use mail chimp pro today", "mail chimp pro", "Mailchimp Pro"),
            ("ask data dog support about it", "data dog support", "Datadog support"),
            ("tell the super center team now", "super center team", "Supercenter team"),
        ]
        for (raw, spoken, written) in cases {
            let outcome = deliver(raw: raw, language: "en", corrections: [try correction(spoken, written)])
            XCTAssertTrue(outcome.postProcessed.contains(written), outcome.postProcessed)
            XCTAssertEqual(outcome.delivered, outcome.resolved, raw)
            XCTAssertTrue(outcome.delivered.contains(written), outcome.delivered)
        }
    }

    func testCloudJoinTheGateAcceptedSurvivesDelivery() {
        let raw = "we use mail chimp for the newsletter and the onboarding emails"
        let candidate = "We use Mailchimp for the newsletter and the onboarding emails."
        XCTAssertTrue(DictationCleanupCandidateGate.resolve(original: raw, candidate: candidate).accepted)
        for language in ["en", nil] as [String?] {
            let outcome = deliver(raw: raw, language: language, cloudCandidate: candidate)
            XCTAssertEqual(outcome.resolved, candidate)
            XCTAssertEqual(outcome.delivered, candidate)
        }
    }

    func testJoinInALanguageWithoutADictionarySurvivesDelivery() throws {
        // Croatian and Estonian have no macOS spell dictionary: nothing can
        // say "najbolje" is not a word, so the join stands.
        let cases: [(String, String, String)] = [
            ("hr", "ovo je naj bolje rješenje za nas", "Ovo je najbolje rješenje za nas."),
            ("et", "see on väga hea lahen dus meile", "See on väga hea lahendus meile."),
        ]
        for (language, raw, candidate) in cases {
            XCTAssertFalse(NSSpellChecker.shared.availableLanguages.contains { $0.hasPrefix(language) })
            let outcome = deliver(raw: raw, language: language, cloudCandidate: candidate)
            XCTAssertEqual(outcome.resolved, candidate, language)
            XCTAssertEqual(outcome.delivered, candidate, language)
            // A local stage's join is judged the same way.
            let before = raw
            let after = raw.replacingOccurrences(of: "naj bolje", with: "najbolje")
                .replacingOccurrences(of: "lahen dus", with: "lahendus")
            XCTAssertEqual(
                WordBoundaryGuard.restore(
                    before: before,
                    after: after,
                    policy: .stage(language: language, knownTerms: [])
                ).text,
                after
            )
        }
    }

    // MARK: - Fused sentences do not

    func testIncidentKeepsEverySpaceThroughTheWholeChain() {
        let raw = "Autonomy. It may open PRs. Those are good first targets. Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that.. I can get you sentry and resonant."
        let fused = "Autonomy. It may open PRs. Those are good first targets. Lookatposthoganderrorsandeverythingtoseewherewecanmakeefficienciesandcleanupandallthat.. I can get you sentry and resonant."
        for candidate in [nil, fused] as [String?] {
            for language in ["en", nil] as [String?] {
                let outcome = deliver(raw: raw, language: language, cloudCandidate: candidate)
                XCTAssertTrue(
                    outcome.delivered.contains("Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that"),
                    outcome.delivered
                )
                XCTAssertLessThan(WordBoundaryGuard.longestSpacedScriptLetterToken(in: outcome.delivered), 20)
            }
        }
        // Delivery alone restores the fused text against the transcript.
        let delivered = AppState.deliveryWordBoundary(
            resolvedText: fused,
            selectionTransformUsed: false,
            result: result(text: fused, raw: raw),
            language: "en",
            dictionaryTerms: []
        )
        XCTAssertEqual(delivered.text, raw)
        // A selection transform is the user's rewrite of other text.
        XCTAssertEqual(
            AppState.deliveryWordBoundary(
                resolvedText: fused,
                selectionTransformUsed: true,
                result: result(text: fused, raw: raw),
                language: "en",
                dictionaryTerms: []
            ).text,
            fused
        )
    }

    // MARK: - Addresses survive

    func testAddressesSurviveEveryLayerUnchanged() {
        let addresses = [
            "johnsmithdesign@gmail.com", "greenvalleyfarms.com", "jonathanalexandersmithson@example.co.uk",
            "#throwbackthursday", "@johnsmithdesign", "github.com/anthropics/claudecode",
            "~/Documents/quarterlyreportfinal.pdf",
        ]
        for address in addresses {
            let raw = "please send it to \(address) today"
            XCTAssertEqual(CollapsedRunRepair.repair(raw, language: "en"), raw, address)
            XCTAssertEqual(CollapsedRunRepair.repair(raw, language: nil), raw, address)
            XCTAssertEqual(
                DictationQualityLint.applyLocalRepairs(
                    to: raw,
                    policy: DictationQualityPolicy(mode: .clean),
                    language: "en"
                ),
                raw,
                address
            )
            let outcome = deliver(raw: raw, language: "en")
            XCTAssertTrue(outcome.postProcessed.contains(address), outcome.postProcessed)
            XCTAssertTrue(outcome.delivered.contains(address), outcome.delivered)
            XCTAssertEqual(outcome.delivered, outcome.resolved)
            // A stage or cleanup that shreds the address is undone.
            let shredded = raw.replacingOccurrences(
                of: address,
                with: CollapsedRunRepairTests.shred(address)
            )
            XCTAssertEqual(
                WordBoundaryGuard.checkedForDelivery(shredded, source: raw, language: "en", knownTerms: []).text,
                raw,
                address
            )
        }
    }

    func testLocalRepairsKeepTermsAndAreGuarded() {
        let text = "We work with Greenvalleyfarms on the launch."
        XCTAssertEqual(
            DictationQualityLint.applyLocalRepairs(
                to: text,
                policy: DictationQualityPolicy(mode: .clean),
                language: "en",
                knownTerms: ["Greenvalleyfarms"]
            ),
            text
        )
        // A fused run the repairs can split still splits.
        XCTAssertEqual(
            DictationQualityLint.applyLocalRepairs(
                to: "Iwanttogohomenowandsleep",
                policy: DictationQualityPolicy(mode: .clean),
                language: "en"
            ),
            "I want to go home now and sleep"
        )
    }
}
