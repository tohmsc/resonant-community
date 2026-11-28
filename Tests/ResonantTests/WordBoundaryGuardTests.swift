import AppKit
import XCTest
@testable import Resonant

/// Regression and invariant tests for fused words: fluent speech containing
/// one out-of-dictionary name was merged into a single 86-letter token because
/// the spell checker accepts any string of 73+ letters.
final class WordBoundaryGuardTests: XCTestCase {

    // MARK: - Incident fixtures

    private static let incidentRaw = "Autonomy. It may open PRs. Those are good first targets. Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that.. I can get you sentry and resonant."
    /// What was delivered and stored, byte for byte.
    private static let incidentDelivered = "Autonomy. It may open PRs. Those are good first targets. Lookatposthoganderrorsandeverythingtoseewherewecanmakeefficienciesandcleanupandallthat.. I can get you sentry and resonant."
    private static let incidentFusedRun = "Lookatposthoganderrorsandeverythingtoseewherewecanmakeefficienciesandcleanupandallthat"

    private static let configuration = PostProcessingConfiguration(
        removeFillersEnabled: true,
        removeFalseStartsEnabled: true,
        itnEnabled: true,
        autoPunctuationEnabled: true,
        bulletPointsEnabled: true
    )

    /// One token per word: `intra` seconds between words of a sentence,
    /// `inter` after a word ending in a period. Fluent speech has no pause
    /// inside a sentence, so the whole sentence is one sub-0.3s run.
    private func timings(
        _ text: String,
        intra: Double,
        inter: Double,
        marker: String = "\u{2581}"
    ) -> [TranscriptTokenTiming] {
        var result: [TranscriptTokenTiming] = []
        var clock = 0.0
        for word in text.split(separator: " ").map(String.init) {
            result.append(TranscriptTokenTiming(token: marker + word, startTime: clock, endTime: clock + 0.25))
            clock += 0.25 + (word.hasSuffix(".") ? inter : intra)
        }
        return result
    }

    private func runPipeline(_ raw: String, language: String) -> PostProcessingResult {
        PostProcessingPipeline.run(
            raw,
            configuration: Self.configuration,
            corrections: [],
            contextPacket: nil,
            tokenTimings: timings(raw, intra: 0.1, inter: 0.7),
            language: language
        )
    }

    private func dictionaryAvailable(_ prefix: String) -> Bool {
        NSSpellChecker.shared.availableLanguages.contains { $0.hasPrefix(prefix) }
    }

    /// Lowercased letters and digits of each whitespace token, for comparing
    /// word sequences without caring about punctuation or casing.
    private func wordKeys(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace)
            .map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
            .filter { !$0.isEmpty }
    }

    // MARK: - Pipeline regression

    func testIncidentKeepsEverySpaceThroughPipeline() {
        let result = runPipeline(Self.incidentRaw, language: "en")
        XCTAssertFalse(result.text.contains(Self.incidentFusedRun), result.text)
        XCTAssertTrue(
            result.text.contains("Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that"),
            result.text
        )
        XCTAssertEqual(wordKeys(result.text), wordKeys(Self.incidentRaw), result.text)
        XCTAssertLessThan(WordBoundaryGuard.longestSpacedScriptLetterToken(in: result.text), 20)
        // The stage fix means the guard had nothing to restore.
        XCTAssertEqual(result.trace.wordBoundaryRestoredSpanCount, 0)
        XCTAssertFalse(result.trace.changedStageNames.contains("fragmented_word_repair"))
    }

    func testGermanSentenceWithProductNameKeepsSpaces() throws {
        try XCTSkipUnless(dictionaryAvailable("de"), "de dictionary absent")
        let raw = "Gut. Schau dir posthog und die Fehler und alles andere genau an damit wir sehen wo wir effizienter werden und aufräumen können. Danke."
        assertSentenceSurvives(raw, language: "de")
    }

    func testFrenchSentenceWithProductNameKeepsSpaces() throws {
        try XCTSkipUnless(dictionaryAvailable("fr"), "fr dictionary absent")
        let raw = "Bien. Regarde posthog et les erreurs et tout le reste pour voir où nous pouvons gagner en efficacité et faire le ménage. Merci."
        assertSentenceSurvives(raw, language: "fr")
    }

    func testSpanishSentenceWithProductNameKeepsSpaces() throws {
        try XCTSkipUnless(dictionaryAvailable("es"), "es dictionary absent")
        let raw = "Bien. Mira posthog y los errores y todo lo demás para ver dónde podemos ser más eficientes y limpiar todo eso. Gracias."
        assertSentenceSurvives(raw, language: "es")
    }

    private func assertSentenceSurvives(
        _ raw: String,
        language: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        // The middle sentence must be long enough to reach the spell
        // checker's fail-open length, or the test proves nothing.
        let middle = raw.components(separatedBy: ". ")[1]
        let joinedLetters = middle.filter(\.isLetter).count
        XCTAssertGreaterThanOrEqual(joinedLetters, 73, "fixture too short", file: file, line: line)

        let result = runPipeline(raw, language: language)
        XCTAssertEqual(wordKeys(result.text), wordKeys(raw), result.text, file: file, line: line)
        XCTAssertLessThan(
            WordBoundaryGuard.longestSpacedScriptLetterToken(in: result.text), 20,
            result.text, file: file, line: line
        )
    }

    // MARK: - Spell-check bound

    func testSpellCheckFailsClosedPastBound() {
        SpellCheckSerialization.resetRememberedAnswers()
        let hundred = String(repeating: "qwrtzpsdfg", count: 10)
        XCTAssertFalse(SpellCheckSerialization.isSpelledCorrectly(hundred, language: "en"))
        XCTAssertFalse(SpellCheckSerialization.isSpelledCorrectly(hundred))
        let joined = Self.incidentFusedRun.lowercased()
        XCTAssertFalse(SpellCheckSerialization.isSpelledCorrectly(joined, language: "en"))
        XCTAssertFalse(SpellCheckSerialization.isSpelledCorrectly(Self.incidentFusedRun, language: "en"))
        // Ordinary long words are still checked.
        XCTAssertTrue(SpellCheckSerialization.isSpelledCorrectly("internationalization", language: "en"))
        XCTAssertFalse(CorrectionDiffEngine.isKnownWord(joined))
    }

    // MARK: - Over-segmentation merge bounds

    func testPhraseGuardRefusesSentenceAroundUnknownName() {
        // "exa" is itself an English dictionary word, so "use exa and do it"
        // is already blocked by the non-word guard; an unknown name is the
        // case the phrase guard exists for.
        XCTAssertTrue(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["use", "posthog", "and", "do", "it"], language: "en"
        ))
        XCTAssertTrue(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["look", "at", "posthog", "and", "errors"], language: "en"
        ))
    }

    func testPhraseGuardAllowsSliversOfOneWord() throws {
        XCTAssertFalse(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["trans", "form", "ation"], language: "en"
        ))
        XCTAssertFalse(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["in", "for", "ma", "tion"], language: "en"
        ))
        XCTAssertFalse(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["t", "rans", "format", "i", "on"], language: "en"
        ))
        try XCTSkipUnless(dictionaryAvailable("de"), "de dictionary absent")
        XCTAssertFalse(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["Mög", "lich", "kei", "ten"], language: "de"
        ))
        // Interior pieces arrive lowercased, as the merge tests them.
        XCTAssertFalse(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["Haupt", "bahn", "hof"], language: "de"
        ))
        XCTAssertFalse(FragmentedWordRepair.looksLikeSpacedPhrase(
            ["Ar", "beit"], language: "de"
        ))
    }

    func testShortFluentPhraseWithUnknownNameIsNotMerged() {
        let text = "use posthog and do it"
        let words = text.split(separator: " ").map(String.init)
        var t: [TranscriptTokenTiming] = []
        for (index, word) in words.enumerated() {
            let start = Double(index) * 0.3
            t.append(TranscriptTokenTiming(token: " " + word, startTime: start, endTime: start + 0.25))
        }
        XCTAssertEqual(
            FragmentedWordRepair.repairOverSegmentation(text, timings: t, language: "en"),
            text
        )
    }

    // MARK: - Guard: restores fused runs

    func testGuardRestoresIncidentFromStoredOutput() {
        // The stage fix bypassed: hand the guard the stored, fused output
        // directly. It alone would have delivered the raw words.
        let outcome = WordBoundaryGuard.restore(before: Self.incidentRaw, after: Self.incidentDelivered)
        XCTAssertEqual(outcome.restoredSpanCount, 1)
        XCTAssertEqual(outcome.text, Self.incidentRaw)
    }

    func testGuardRestoresFusedRunInsideAStage() {
        // A stage whose output is the fused sentence (what
        // fragmented_word_repair produced) is corrected against its input.
        let stageInput = "Look at posthog and errors and everything to see where we can make efficiencies."
        let stageOutput = "Lookatposthoganderrorsandeverythingtoseewherewecanmakeefficiencies."
        let outcome = WordBoundaryGuard.restore(before: stageInput, after: stageOutput)
        XCTAssertEqual(outcome.text, stageInput)
        XCTAssertEqual(outcome.restoredSpanCount, 1)
    }

    func testGuardKeepsAfterPunctuationAroundFusedRun() {
        let before = "look at posthog and errors and everything to see where we can"
        let after = "“Lookatposthoganderrorsandeverythingtoseewherewecan,” she said."
        let outcome = WordBoundaryGuard.restore(before: before, after: after)
        XCTAssertEqual(outcome.text, "“Look at posthog and errors and everything to see where we can,” she said.")
    }

    func testGuardKeepsBeforeInnerPunctuationAndCasing() {
        let before = "Okay, Look at PostHog, and errors, and everything — to see where we can."
        let after = "Okay,LookatPostHog,anderrors,andeverything—toseewherewecan."
        let outcome = WordBoundaryGuard.restore(before: before, after: after)
        XCTAssertEqual(outcome.text, before)
    }

    func testGuardRestoresTwoFusedSpans() {
        let before = "first we look at posthog and errors and everything there. then we see where we can make efficiencies and clean up."
        let after = "first welookatposthoganderrorsandeverythingthere. thenweseewherewecanmakeefficienciesandcleanup."
        let outcome = WordBoundaryGuard.restore(before: before, after: after)
        XCTAssertEqual(outcome.restoredSpanCount, 2)
        XCTAssertEqual(outcome.text, "first we look at posthog and errors and everything there. then we see where we can make efficiencies and clean up.")
    }

    func testGuardRestoresNineShortWords() {
        // More than eight words is never one split word, however short.
        let outcome = WordBoundaryGuard.restore(before: "so we do it as we go on up", after: "sowedoitaswegoonup")
        XCTAssertEqual(outcome.text, "so we do it as we go on up")
    }

    func testGuardRestoresForeignAndAccentedRuns() {
        let before = "Regarde posthog et les erreurs et tout le reste pour voir où nous pouvons gagner en efficacité"
        // Decomposed accents in the fused output still match.
        let after = "Regardeposthogetleserreursettoutlerestepourvoiro\u{0075}\u{0300}nouspouvonsgagnerenefficacite\u{0301}"
        let outcome = WordBoundaryGuard.restore(before: before, after: after)
        XCTAssertEqual(outcome.restoredSpanCount, 1)
        XCTAssertEqual(outcome.text, before)
    }

    // MARK: - Guard: leaves legitimate changes alone

    func testGuardLeavesUnchangedTextAlone() {
        let outcome = WordBoundaryGuard.restore(before: Self.incidentRaw, after: Self.incidentRaw)
        XCTAssertEqual(outcome, WordBoundaryGuard.Outcome(text: Self.incidentRaw, restoredSpanCount: 0))
    }

    func testGuardLeavesLegitimateMergesAlone() {
        let cases: [(String, String)] = [
            ("Wir brauchen mehr Mög lich kei ten.", "Wir brauchen mehr Möglichkeiten."),
            ("Ich fahre zum Haupt Bahn hof.", "Ich fahre zum Hauptbahnhof."),
            ("the t rans format i on worked", "the transformation worked"),
            ("Donau dampf schiff fahrts gesellschaft", "Donaudampfschifffahrtsgesellschaft"),
            ("a b c d e f g h", "abcdefgh"),
            ("every thing is fine", "everything is fine"),
        ]
        for (before, after) in cases {
            let outcome = WordBoundaryGuard.restore(before: before, after: after)
            XCTAssertEqual(outcome.restoredSpanCount, 0, after)
            XCTAssertEqual(outcome.text, after)
        }
    }

    func testGuardLeavesEmailsURLsAndNumbersAlone() {
        let cases: [(String, String)] = [
            ("email john smith at gmail dot com please", "email johnsmith@gmail.com please"),
            ("my address is jonathan alexander smithson at example dot co dot uk", "my address is jonathanalexandersmithson@example.co.uk"),
            ("go to resonant dot com slash pricing slash enterprise plans", "go to resonant.com/pricing/enterprise-plans"),
            ("one hundred twenty three thousand four hundred fifty six", "123,456"),
            ("call me at five five five one two three four five six seven", "call me at 555-123-4567"),
        ]
        for (before, after) in cases {
            let outcome = WordBoundaryGuard.restore(before: before, after: after)
            XCTAssertEqual(outcome.restoredSpanCount, 0, after)
            XCTAssertEqual(outcome.text, after)
        }
    }

    func testGuardLeavesScriptsWithoutSpacesAlone() {
        let japanese = "今日はとても良い天気なので公園に散歩に行きましょう"
        let japaneseEdited = "今日はとても良い天気なので、公園に散歩に行きましょう。"
        XCTAssertEqual(
            WordBoundaryGuard.restore(before: japanese, after: japaneseEdited).text,
            japaneseEdited
        )
        let thai = "วันนี้อากาศดีมากเราไปเดินเล่นที่สวนสาธารณะกันเถอะ"
        XCTAssertEqual(WordBoundaryGuard.restore(before: thai, after: thai + ".").text, thai + ".")
        // Neither counts toward the longest-token telemetry or lint.
        XCTAssertEqual(WordBoundaryGuard.longestSpacedScriptLetterToken(in: japanese), 0)
        XCTAssertEqual(WordBoundaryGuard.longestSpacedScriptLetterToken(in: thai), 0)
    }

    func testGuardIgnoresTokenAlreadyPresentInBefore() {
        // The model emitted the run fused; nothing downstream lost a boundary.
        let fused = "see \(Self.incidentFusedRun) now"
        XCTAssertEqual(WordBoundaryGuard.restore(before: fused, after: fused + ".").restoredSpanCount, 0)
    }

    func testGuardScalesToLongDictations() {
        // Thousands of words: the guard must stay cheap.
        let sentence = "we should look at the dashboards and the errors and everything else together tomorrow morning. "
        let before = String(repeating: sentence, count: 300)
        let after = before.replacingOccurrences(of: "the errors", with: "the mistakes")
        let start = Date()
        let outcome = WordBoundaryGuard.restore(before: before, after: after)
        XCTAssertEqual(outcome.restoredSpanCount, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)
    }

    // MARK: - Cloud gates

    func testCloudCandidateGateRejectsFusedCandidate() {
        let decision = DictationCleanupCandidateGate.resolve(
            original: Self.incidentRaw,
            candidate: Self.incidentDelivered
        )
        XCTAssertEqual(decision.issue, .wordBoundaryFused)
        XCTAssertEqual(decision.text, Self.incidentRaw)
        XCTAssertEqual(decision.wordBoundaryFusedSpanCount, 1)

        let cleanup = decision.applying(to: .notApplicable)
        XCTAssertEqual(cleanup.fallbackReason, "word_boundary_fused")
        XCTAssertEqual(cleanup.wordBoundaryFusedSpanCount, 1)
        XCTAssertTrue(cleanup.wordBoundaryCandidateRejected)
    }

    func testCloudCandidateGateAcceptsOrdinaryCleanup() {
        let decision = DictationCleanupCandidateGate.resolve(
            original: "um look at posthog and the errors and everything",
            candidate: "Look at PostHog and the errors and everything."
        )
        XCTAssertTrue(decision.accepted)
    }

    func testCloudSanitizerRejectsFusedCleanup() {
        let sanitized = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: Self.incidentRaw,
            result: Self.incidentDelivered
        )
        XCTAssertFalse(sanitized.accepted)
        XCTAssertEqual(sanitized.reason, CloudProcessingSupport.wordBoundaryFusedRejectReason)
        XCTAssertEqual(sanitized.text, Self.incidentRaw)
    }

    // MARK: - Lint

    func testLintFlagsOverlongTokenEvenWhenSegmentationCannotFixIt() {
        // German: the English segmentation word list cannot split this.
        let candidate = "Gut. Schaudirposthogunddiefehlerundallesanderegenauandamitwirsehenwowireffizienterwerden. Danke."
        let lint = DictationQualityLint.evaluate(
            originalTranscript: candidate,
            candidateText: candidate,
            profile: .default,
            appKey: nil,
            surfaceKind: nil
        )
        XCTAssertTrue(lint.issues.contains(.collapsedWordRun))
    }

    func testLintFlagsIncident() {
        // The 86-letter run is past the spell checker's bound, so the length
        // rule flags it whether or not segmentation can split it.
        let lint = DictationQualityLint.evaluate(
            originalTranscript: Self.incidentDelivered,
            candidateText: Self.incidentDelivered,
            profile: .default,
            appKey: nil,
            surfaceKind: nil
        )
        XCTAssertTrue(lint.issues.contains(.collapsedWordRun))
    }

    // MARK: - Telemetry

    func testTokenLettersBucket() {
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(0), "<20")
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(19), "<20")
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(25), "20-29")
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(39), "30-39")
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(48), "40-59")
        XCTAssertEqual(DictationQualityTrace.tokenLettersBucket(86), "60+")
        XCTAssertEqual(WordBoundaryGuard.longestSpacedScriptLetterToken(in: Self.incidentDelivered), 86)
    }

    // MARK: - Short fusions (stage policy)

    private static let stagePolicy = WordBoundaryGuard.Policy.stage(language: "en", knownTerms: [])

    func testShortFusionsFromHistoryStayApartThroughPipeline() {
        // "I then go" reached a user as "ithengo" (NeMo, through ITN), and
        // "So make original V" as "SomakeoriginalV". Neither may come back,
        // with or without token timings.
        let raws = [
            "The environment that I then go to to manage my work trees is the conductor dot build environment.",
            "use posthog and do it",
            "And also put it in the library panel. So make original V OG. If it is the first version.",
            "Rainia is great",
        ]
        for raw in raws {
            for timings in [[], timings(raw, intra: 0.08, inter: 0.7)] {
                let result = PostProcessingPipeline.run(
                    raw,
                    configuration: Self.configuration,
                    corrections: [],
                    tokenTimings: timings,
                    language: "en"
                )
                for fused in ["ithengo", "useposthog", "posthoganddoit", "somakeoriginalv", "rainiais"] {
                    XCTAssertFalse(result.text.lowercased().contains(fused), result.text)
                }
            }
        }
    }

    func testStageGuardRestoresShortJoinsOfRealWords() {
        let cases: [(String, String, String)] = [
            ("the environment that I then go to", "the environment that ithengo to", "the environment that I then go to"),
            ("So make original V OG.", "SomakeoriginalV OG.", "So make original V OG."),
            ("Rainia is great", "Rainiais great", "Rainia is great"),
        ]
        for (before, after, expected) in cases {
            let outcome = WordBoundaryGuard.restore(before: before, after: after, policy: Self.stagePolicy)
            XCTAssertEqual(outcome.text, expected)
            XCTAssertEqual(outcome.restoredSpanCount, 1)
        }
    }

    func testStageGuardAllowsJoinsThatMakeWordsAcronymsOrIdentifiers() throws {
        let cases: [(String, String)] = [
            ("every thing is fine", "everything is fine"),
            ("the t rans format i on worked", "the transformation worked"),
            ("meeting detect i on works", "meeting detection works"),
            ("call the A P I now", "call the API now"),
            ("open word boundary guard please", "open WordBoundaryGuard please"),
        ]
        for (before, after) in cases {
            let outcome = WordBoundaryGuard.restore(before: before, after: after, policy: Self.stagePolicy)
            XCTAssertEqual(outcome.text, after)
        }
        try XCTSkipUnless(dictionaryAvailable("de"), "de dictionary absent")
        let german = WordBoundaryGuard.Policy.stage(language: "de", knownTerms: [])
        XCTAssertEqual(
            WordBoundaryGuard.restore(
                before: "Wir brauchen mehr Mög lich kei ten.",
                after: "Wir brauchen mehr Möglichkeiten.",
                policy: german
            ).text,
            "Wir brauchen mehr Möglichkeiten."
        )
    }

    func testUserTermsMayJoinRealWords() {
        // A dictionary entry "Super Center" -> "Supercenter" is the user's own.
        let before = "we sell Super Center seats"
        let after = "we sell Supercenter seats"
        XCTAssertEqual(
            WordBoundaryGuard.restore(before: before, after: after, policy: Self.stagePolicy.allowingWordJoins()).text,
            after
        )
        // A local stage that is not the user's mapping may not make the join
        // unless the term vouches for it.
        XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after, policy: Self.stagePolicy).text, before)
        XCTAssertEqual(
            WordBoundaryGuard.restore(
                before: before,
                after: after,
                policy: .stage(language: "en", knownTerms: ["Supercenter"])
            ).text,
            after
        )
        // Delivery holds joins to the hard bounds only: the stage or cloud
        // gate that made the join already judged it.
        for terms in [["Supercenter"], []] {
            XCTAssertEqual(
                WordBoundaryGuard.checkedForDelivery(after, source: before, language: "en", knownTerms: terms).text,
                after
            )
        }
    }

    func testEveryWordOfAMultiWordTermIsAKnownTerm() {
        XCTAssertEqual(WordBoundaryGuard.termKeys(["Mailchimp Pro", "Claude-Code", "x"]), ["mailchimp", "pro", "claudecode"])
        XCTAssertEqual(
            WordBoundaryGuard.restore(
                before: "use mail chimp pro today",
                after: "use Mailchimp Pro today",
                policy: .stage(language: "en", knownTerms: ["Mailchimp Pro"])
            ).text,
            "use Mailchimp Pro today"
        )
    }

    func testStageJoinStandsWhenNoDictionaryCanJudgeIt() {
        // Croatian and Estonian have no macOS spell dictionary; English must
        // not judge their words. Nor can a language nobody chose be judged
        // from two words.
        let cases: [(String?, String, String)] = [
            ("hr", "ovo je naj bolje rješenje", "ovo je najbolje rješenje"),
            ("et", "see on väga hea lahen dus", "see on väga hea lahendus"),
            (nil, "naj bolje", "najbolje"),
        ]
        for (language, before, after) in cases {
            XCTAssertEqual(
                WordBoundaryGuard.restore(before: before, after: after, policy: .stage(language: language, knownTerms: [])).text,
                after,
                language ?? "auto"
            )
        }
        // The hard bounds still hold there.
        XCTAssertEqual(
            WordBoundaryGuard.restore(
                before: "ovo je naj bolje rješenje za sve nas ovdje danas i sutra",
                after: "ovo je najboljerješenjezasvenasovdjedanasisutra",
                policy: .stage(language: "hr", knownTerms: [])
            ).text,
            "ovo je naj bolje rješenje za sve nas ovdje danas i sutra"
        )
    }

    // MARK: - NeMo and absorbed spoken addresses

    func testNemoGuardPutsBackWordsItFolded() {
        // What NeMo returned for these inputs before ITN shielded "dot".
        let cases: [(String, String, String)] = [
            (
                "The environment that I then go to to manage my work trees is the conductor dot build environment.",
                "The environment that ithengo to to manage my work trees is the conductor dot build environment.",
                "The environment that I then go to to manage my work trees is the conductor dot build environment."
            ),
            ("check sentry dot io for errors", "checksentry.io for errors", "check sentry dot io for errors"),
            ("the A B C dot build thing", "the ABC.buildthing", "the A B C dot build thing"),
        ]
        for (before, after, expected) in cases {
            XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after, policy: .nemo).text, expected)
        }
        // NeMo's legitimate output is untouched.
        let legitimate: [(String, String)] = [
            ("it costs twenty five dollars", "it costs $25"),
            ("on the twenty first of march", "on the 21st of march"),
            ("the U S A team", "the USA team"),
            ("two point five percent", "2.5%"),
        ]
        for (before, after) in legitimate {
            XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after, policy: .nemo).text, after)
        }
    }

    func testPre103AddressFusionIsReverted() {
        // NeMo folded the words in front of a spoken "dot dev" into the
        // address. The letters changed, so the stretch goes back to the
        // stage's input.
        let before = "use this T three plus boat dot dev setup"
        let after = "use this tthreeplusboat.dev setup"
        for policy in [WordBoundaryGuard.Policy.bounded, Self.stagePolicy] {
            let outcome = WordBoundaryGuard.restore(before: before, after: after, policy: policy)
            XCTAssertEqual(outcome.text, before)
            XCTAssertEqual(outcome.restoredSpanCount, 1)
            XCTAssertEqual(outcome.revertedSpanCount, 1)
        }
    }

    func testAbsorptionBoundAllowsLegitimateSpokenTokens() {
        let cases: [(String, String)] = [
            ("mail john seven seven at gmail dot com", "mail john77@gmail.com"),
            ("open dictation pipeline dot md", "open dictation-pipeline.md"),
            ("open word boundary guard tests dot swift", "open WordBoundaryGuardTests.swift"),
            ("go to resonant dot com slash pricing slash enterprise plans", "go to resonant.com/pricing/enterprise-plans"),
            ("one two three four five six seven eight nine ten eleven twelve thirteen", "12345678910111213"),
            ("it costs five thousand dollars", "it costs $5,000"),
            ("call plus one five five five one two three four five six seven", "call +1-555-123-4567"),
            ("version G P T five point five", "version GPT-5.5"),
        ]
        for (before, after) in cases {
            for policy in [WordBoundaryGuard.Policy.bounded, Self.stagePolicy] {
                XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after, policy: policy).text, after, after)
            }
        }
    }

    func testAbsorptionBoundRevertsOverlongLabelsAndTokens() {
        // Four lowercase words in one label.
        XCTAssertEqual(
            WordBoundaryGuard.restore(
                before: "open word boundary guard tests dot swift",
                after: "open wordboundaryguardtests.swift"
            ).text,
            "open word boundary guard tests dot swift"
        )
        // Thirteen words in one address, each label short.
        let before = "see a b c dot one two dot three four dot five six dot seven eight dot nine ten dot eleven twelve dot thirteen fourteen dot com"
        let after = "see abc.onetwo.threefour.fivesix.seveneight.nineten.eleventwelve.thirteenfourteen.com"
        XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after).text, before)
    }

    func testITNNeverFoldsProseIntoAnAddress() {
        let itn = ITNProcessor()
        let output = itn.process("The environment that I then go to to manage my work trees is the conductor dot build environment.")
        XCTAssertFalse(output.lowercased().contains("ithengo"), output)
        XCTAssertTrue(output.contains("I then go"), output)
    }

    // MARK: - Split words

    func testGuardPutsBackWordsSplitIntoPieces() {
        let cases: [(String, String, String)] = [
            ("on the Wednesday, maybe", "on the Wed nes day, maybe", "on the Wednesday, maybe"),
            ("why so inaccurate?", "why so in a ccu rate?", "why so inaccurate?"),
            ("the program for Oldendorf, then", "the program for Old end orf, then", "the program for Oldendorf, then"),
            ("live heartbeating.", "live he art be ating.", "live heartbeating."),
            ("es war Strafverfahren?", "es war Straf verf a hren?", "es war Strafverfahren?"),
        ]
        for (before, after, expected) in cases {
            for policy in [WordBoundaryGuard.Policy.bounded, Self.stagePolicy] {
                let outcome = WordBoundaryGuard.restore(before: before, after: after, policy: policy)
                XCTAssertEqual(outcome.text, expected)
                XCTAssertEqual(outcome.shreddedSpanCount, 1)
            }
        }
    }

    func testGuardKeepsValidatedSplitsOfCollapsedRuns() {
        let kept: [(String, String)] = [
            ("Iproposeditto", "I proposed it to"),
            ("It needsatitlecalleddistribute. software.", "It needs a title called distribute. software."),
            ("Pleasefixtheseissuesnow", "Please fix these issues now"),
        ]
        for (before, after) in kept {
            for policy in [Self.stagePolicy, WordBoundaryGuard.Policy.stage(language: nil, knownTerms: [])] {
                XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after, policy: policy).text, after)
            }
        }
        // Splits the repair would not make are put back: "design er" takes
        // the German "er" into an English split, and "hog" is a three-letter
        // piece only the spell checker vouches for.
        let refused: [(String, String)] = [
            ("asaprodesigner", "as a pro design er"),
            (Self.incidentDelivered, Self.incidentDelivered.replacingOccurrences(
                of: Self.incidentFusedRun,
                with: "Look at post hog and errors and everything to see where we can make efficiencies and cleanup and all that"
            )),
        ]
        for (before, after) in refused {
            XCTAssertEqual(WordBoundaryGuard.restore(before: before, after: after, policy: Self.stagePolicy).text, before)
        }
        // With "posthog" a known term, its split keeps it whole.
        let withTerm = Self.incidentDelivered.replacingOccurrences(of: Self.incidentFusedRun, with: "Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that")
        XCTAssertEqual(
            WordBoundaryGuard.restore(
                before: Self.incidentDelivered,
                after: withTerm,
                policy: .stage(language: "en", knownTerms: ["posthog"])
            ).text,
            withTerm
        )
    }

    func testGuardPutsBackCompoundsSplitIntoContentWords() throws {
        // Every piece is a word, but none is a function word: a compound, not
        // a sentence. The guard judges this itself, whoever split it.
        let cases: [(String?, String, String)] = [
            ("de", "Das ist die Arbeitsunfähigkeitsbescheinigung heute", "Das ist die Arbeit sun fähigkeitsbescheinigung heute"),
            (nil, "Das ist die Arbeitsunfähigkeitsbescheinigung heute", "Das ist die Arbeit sun fähigkeitsbescheinigung heute"),
            ("nl", "het vergaderingsverslag van vandaag", "het verga de rings verslag van vandaag"),
            ("en", "I work at Greenvalleyfarms now", "I work at Green valley farms now"),
            ("de", "die Rechtsschutzversicherung zahlt", "die Rechts schutz versicherung zahlt"),
        ]
        for (language, before, after) in cases {
            for policy in [WordBoundaryGuard.Policy.stage(language: language, knownTerms: []), .delivery(language: language, knownTerms: [])] {
                let outcome = WordBoundaryGuard.restore(before: before, after: after, policy: policy)
                XCTAssertEqual(outcome.text, before, after)
                XCTAssertEqual(outcome.shreddedSpanCount, 1)
            }
        }
    }

    func testGuardPutsBackShreddedAddresses() {
        let cases: [(String, String)] = [
            ("mail johnsmithdesign@gmail.com now", "mail john smith design@gmail.com now"),
            ("visit greenvalleyfarms.com today", "visit green valley farms.com today"),
            ("write to jonathanalexandersmithson@example.co.uk", "write to jonathan alexander smith son@example.co.uk"),
            ("the #throwbackthursday post", "the #throw back thursday post"),
            ("ping @johnsmithdesign there", "ping @john smith design there"),
            ("open ~/Documents/quarterlyreportfinal.pdf", "open ~/Documents/quarterly report final.pdf"),
            ("set is_user_loggedin first", "set is_user logged in first"),
            ("a state-of-the-art tool", "a state of the art tool"),
        ]
        for (before, after) in cases {
            for policy in [WordBoundaryGuard.Policy.bounded, Self.stagePolicy, .delivery(language: nil, knownTerms: [])] {
                let outcome = WordBoundaryGuard.restore(before: before, after: after, policy: policy)
                XCTAssertEqual(outcome.text, before, after)
            }
        }
        // Prose fused in front of an address may come off it.
        let prose = "I want to use my email@example.com"
        XCTAssertEqual(
            WordBoundaryGuard.restore(before: "Iwanttousemyemail@example.com", after: prose, policy: Self.stagePolicy).text,
            prose
        )
    }

    func testLongRunsOfSpokenNumbersStayCheap() {
        // Every digit token once tried every number word of the stretch as
        // its start: 3,000 pairs took seconds, at delivery on the main actor.
        let numbers = (0..<3_000).map { _ in "twenty five" }.joined(separator: " ")
        let digits = (0..<3_000).map { _ in "25" }.joined(separator: " ")
        let start = Date()
        let outcome = WordBoundaryGuard.restore(before: numbers, after: digits, policy: Self.stagePolicy)
        XCTAssertFalse(outcome.changedText)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        // A long rewrite treated as one changed stretch stays cheap too.
        let sentence = "we should look at the dashboards and the errors and everything else together. "
        let before = String(repeating: sentence, count: 600)
        let after = String(repeating: "the team said they would check the theory again tomorrow. ", count: 600)
        let rewriteStart = Date()
        _ = WordBoundaryGuard.checkedForDelivery(after, source: before, language: "en", knownTerms: [])
        XCTAssertLessThan(Date().timeIntervalSince(rewriteStart), 1.0)
    }

    func testSplitCheckLeavesScriptsWithoutSpacesAlone() {
        let japanese = "今日はとても良い天気なので"
        let spaced = "今日は とても 良い 天気なので"
        XCTAssertEqual(WordBoundaryGuard.restore(before: japanese, after: spaced).text, spaced)
    }

    func testPipelineRecordsGuardCountsInTrace() {
        // A stage cannot be made to misbehave from outside, so the trace's
        // counts are checked on a clean run: nothing restored, nothing split.
        let result = runPipeline(Self.incidentRaw, language: "en")
        XCTAssertEqual(result.trace.wordBoundaryRevertedSpanCount, 0)
        XCTAssertEqual(result.trace.wordBoundaryShreddedSpanCount, 0)
    }

    // MARK: - Delivery

    func testDeliveryCheckRestoresAgainstRawTranscript() {
        let outcome = WordBoundaryGuard.checkedForDelivery(
            Self.incidentDelivered,
            source: Self.incidentRaw,
            language: "en",
            knownTerms: []
        )
        XCTAssertEqual(outcome.text, Self.incidentRaw)
        // No source, nothing to compare.
        XCTAssertEqual(
            WordBoundaryGuard.checkedForDelivery(Self.incidentDelivered, source: nil, language: "en", knownTerms: []).text,
            Self.incidentDelivered
        )
    }

    func testRecognizerTextIsResplitForPathsWithoutPostProcessing() {
        let raw = "\(Self.incidentFusedRun) now"
        let repaired = WordBoundaryGuard.repairedRecognizerText(raw, language: "en", knownTerms: ["posthog"])
        XCTAssertEqual(repaired, "Look at posthog and errors and everything to see where we can make efficiencies and cleanup and all that now")
        XCTAssertEqual(
            WordBoundaryGuard.repairedRecognizerText("see you on Wednesday", language: "en", knownTerms: []),
            "see you on Wednesday"
        )
    }

    func testMeetingSegmentsKeepWordsWhole() {
        XCTAssertEqual(
            MeetingStreamingTranscriber.normalizeTranscribedText("we meet on Wednesday, so inaccurate? Oldendorf."),
            "we meet on Wednesday, so inaccurate? Oldendorf."
        )
    }

    // MARK: - Qwen3 byte-level decode

    func testQwen3DecodeKeepsSpacesAndTextWhenUTF8IsTruncated() {
        // Byte-level BPE: "Ġ" (U+0120) is the space byte; "é" is the two
        // bytes C3 A9, written as "Ã" (U+00C3) and "©" (U+00A9).
        let valid = "HelloĠcafÃ©Ġworld"
        XCTAssertEqual(Qwen3ByteLevelDecoder.decode(valid), "Hello café world")
        // The decode stopped after the first byte of a two-byte character.
        let truncated = "HelloĠcafÃ©ĠworldĠÃ"
        XCTAssertEqual(Qwen3ByteLevelDecoder.decode(truncated), "Hello café world")
        // An invalid byte in the middle loses only itself.
        let broken = "seeĠwhereĠÃĠweĠcan"
        XCTAssertEqual(Qwen3ByteLevelDecoder.decode(broken), "see where  we can")
    }
}
