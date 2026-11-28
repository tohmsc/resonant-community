import AppKit
import XCTest
@testable import Resonant

/// APPLE-IOS-QP: proper-noun classification is a spell-server round trip, and
/// launch made one per learned word on the main thread.
@MainActor
final class DictionaryProperNounWarmUpTests: XCTestCase {

    /// A fake classifier that records which thread asked about which form.
    private final class ClassifierProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var mainThreadForms: [String] = []
        private var backgroundForms: [String] = []
        private let properNouns: Set<String>

        init(properNouns: Set<String>) {
            self.properNouns = properNouns
        }

        var classifier: DictionaryStore.ProperNounClassifier {
            { [self] written in
                lock.withLock {
                    if Thread.isMainThread {
                        mainThreadForms.append(written)
                    } else {
                        backgroundForms.append(written)
                    }
                }
                return properNouns.contains(written)
            }
        }

        var mainThreadCalls: [String] { lock.withLock { mainThreadForms } }
        var backgroundCalls: [String] { lock.withLock { backgroundForms } }
    }

    private func word(
        _ spoken: String,
        _ written: String,
        corrected: Int = 0,
        uncorrected: Int = 0,
        autoLearned: Bool = true,
        suppressed: Bool = false,
        spokenIsRealWord: Bool = false
    ) -> DictionaryStore.WorkspaceWord {
        DictionaryStore.WorkspaceWord(word: DictionaryWord(
            spoken: spoken,
            written: written,
            correctedCount: corrected,
            seenUncorrectedCount: uncorrected,
            isAutoLearned: autoLearned,
            isSuppressed: suppressed,
            spokenIsRealWord: spokenIsRealWord
        ))
    }

    /// Every evidence combination around the tier bars, for proper nouns and
    /// ordinary words, plus manual, suppressed, and case-only entries.
    private func evidenceGrid() -> (words: [DictionaryStore.WorkspaceWord], properNouns: Set<String>) {
        var words: [DictionaryStore.WorkspaceWord] = []
        var properNouns: Set<String> = []
        var index = 0
        for corrected in 0...6 {
            for uncorrected in 0...5 {
                for spokenIsRealWord in [false, true] {
                    for isProperNoun in [false, true] {
                        index += 1
                        let written = isProperNoun ? "Name\(index)" : "word\(index)x"
                        if isProperNoun { properNouns.insert(written) }
                        words.append(word(
                            "spoken\(index)",
                            written,
                            corrected: corrected,
                            uncorrected: uncorrected,
                            spokenIsRealWord: spokenIsRealWord
                        ))
                    }
                }
            }
        }
        words.append(word("manual", "Manual", autoLearned: false))
        words.append(word("manualhidden", "ManualHidden", autoLearned: false, suppressed: true))
        words.append(word("hidden", "Hidden", corrected: 6, suppressed: true))
        properNouns.formUnion(["Hidden", "ManualHidden", "Manual"])
        for corrected in 2...4 {
            words.append(word("Vibe\(corrected)", "vibe\(corrected)", corrected: corrected))
        }
        return (words, properNouns)
    }

    // MARK: - Reference: the rules before APPLE-IOS-QP, verbatim

    private func isCaseDowncase(_ entry: DictionaryStore.WorkspaceWord) -> Bool {
        entry.written == entry.written.lowercased()
            && entry.spoken.lowercased() == entry.written.lowercased()
            && entry.spoken != entry.written
    }

    private func meetsEvidence(_ entry: DictionaryStore.WorkspaceWord, threshold: Int, ratio: Double) -> Bool {
        guard entry.correctedCount >= threshold else { return false }
        let total = entry.correctedCount + entry.seenUncorrectedCount
        guard total > 0 else { return false }
        return Double(entry.correctedCount) / Double(total) >= ratio
    }

    private func referenceShouldApply(_ entry: DictionaryStore.WorkspaceWord, properNouns: Set<String>) -> Bool {
        if entry.isSuppressed { return false }
        if !entry.isAutoLearned { return true }
        if isCaseDowncase(entry) {
            return meetsEvidence(entry, threshold: DictionaryStore.caseDowncaseThreshold, ratio: DictionaryStore.minimumCorrectionRatio)
        }
        if properNouns.contains(entry.written) {
            return meetsEvidence(
                entry,
                threshold: entry.spokenIsRealWord
                    ? DictionaryStore.realWordProperNounThreshold
                    : DictionaryStore.tier0Threshold,
                ratio: entry.spokenIsRealWord
                    ? DictionaryStore.minimumCorrectionRatio
                    : DictionaryStore.fastPathMinimumCorrectionRatio
            )
        }
        return meetsEvidence(
            entry,
            threshold: entry.spokenIsRealWord ? DictionaryStore.tier2Threshold : DictionaryStore.tier1Threshold,
            ratio: DictionaryStore.minimumCorrectionRatio
        )
    }

    private func referenceShouldBoost(_ entry: DictionaryStore.WorkspaceWord, properNouns: Set<String>) -> Bool {
        guard referenceShouldApply(entry, properNouns: properNouns) else { return false }
        guard entry.isAutoLearned else { return true }
        guard !isCaseDowncase(entry) else { return false }
        return meetsEvidence(
            entry,
            threshold: entry.spokenIsRealWord ? DictionaryStore.tier2Threshold : DictionaryStore.tier1Threshold,
            ratio: DictionaryStore.minimumCorrectionRatio
        )
    }

    // MARK: - Tests

    func testEligibilityMatchesTheRulesItReplaces() async {
        let grid = evidenceGrid()
        let probe = ClassifierProbe(properNouns: grid.properNouns)
        let store = DictionaryStore(properNounClassifier: probe.classifier)
        store.mergeWorkspaceWords(grid.words)

        let expectedApplied = Set(grid.words
            .filter { referenceShouldApply($0, properNouns: grid.properNouns) }
            .map { $0.spoken.lowercased() })
        let expectedAppliedTerms = Set(grid.words
            .filter { referenceShouldApply($0, properNouns: grid.properNouns) }
            .map(\.written))
        let expectedBoosted = Set(grid.words
            .filter { referenceShouldBoost($0, properNouns: grid.properNouns) }
            .map(\.written))
        XCTAssertFalse(expectedBoosted.isEmpty)
        XCTAssertFalse(expectedApplied.isEmpty)

        // Cold cache, then warm cache: the answers must not depend on it.
        for _ in 0..<2 {
            XCTAssertEqual(Set(store.correctionSnapshot().map(\.spoken)), expectedApplied)
            XCTAssertEqual(Set(store.cloudDictionaryTerms(limit: 10_000)), expectedAppliedTerms)
            XCTAssertEqual(Set(store.vocabularyBoostTerms(limit: 10_000).map(\.text)), expectedBoosted)
            await store.waitForProperNounWarmUpForTesting()
        }
    }

    func testVocabularyBoostTermsNeverClassifyProperNouns() async {
        let grid = evidenceGrid()
        let probe = ClassifierProbe(properNouns: grid.properNouns)
        let store = DictionaryStore(properNounClassifier: probe.classifier)
        store.mergeWorkspaceWords(grid.words)

        // The warm-up has not run yet, so any classification here would be a
        // main-thread spell check.
        for _ in 0..<3 {
            _ = store.vocabularyBoostTerms()
        }
        XCTAssertEqual(probe.mainThreadCalls, [])
        await store.waitForProperNounWarmUpForTesting()
    }

    func testWarmUpClassifiesEachFormOnceOffTheMainThread() async {
        let grid = evidenceGrid()
        let probe = ClassifierProbe(properNouns: grid.properNouns)
        let store = DictionaryStore(properNounClassifier: probe.classifier)
        store.mergeWorkspaceWords(grid.words)
        await store.waitForProperNounWarmUpForTesting()

        let classifiable = grid.words
            .filter { $0.isAutoLearned && !$0.isSuppressed && !isCaseDowncase($0) }
            .map(\.written)
        XCTAssertEqual(probe.backgroundCalls.sorted(), classifiable.sorted())

        // Every later pass, including after invalidations, reads the cache.
        _ = store.correctionSnapshot()
        _ = store.cloudDictionaryTerms()
        store.add(spoken: "fresh", written: "Fresh")
        store.remove(spoken: "fresh")
        _ = store.applyCorrections(to: "spoken1 spoken2 spoken3")
        XCTAssertEqual(probe.mainThreadCalls, [])
        XCTAssertEqual(probe.backgroundCalls.count, classifiable.count)

        // A later merge classifies only the forms it introduces.
        store.mergeWorkspaceWords(grid.words + [word("late", "Latecomer", corrected: 1)])
        await store.waitForProperNounWarmUpForTesting()
        XCTAssertEqual(probe.backgroundCalls.count, classifiable.count + 1)
        XCTAssertEqual(probe.backgroundCalls.last, "Latecomer")
    }

    func testLaunchSetupClassifiesOffTheMainThread() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictionaryWarmUp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let dataStore = Resonant.DataStore(storeURLOverride: directoryURL.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let saved: Void? = await dataStore.performBackgroundWrite { context in
            context.insert(DictionaryWord(spoken: "grafanna", written: "Grafana", correctedCount: 1, isAutoLearned: true))
            context.insert(DictionaryWord(spoken: "libary", written: "library", correctedCount: 2, isAutoLearned: true))
            context.insert(DictionaryWord(spoken: "teece", written: "Thijs", correctedCount: 3, isAutoLearned: true))
        }
        XCTAssertNotNil(saved)

        let probe = ClassifierProbe(properNouns: ["Grafana", "Thijs"])
        let store = DictionaryStore(properNounClassifier: probe.classifier)
        // AppState re-resolves the boost vocabulary synchronously from setup.
        var boostedAtSetup: [String] = []
        store.onVocabularyTermsChanged = { [unowned store] in
            boostedAtSetup = store.vocabularyBoostTerms().map(\.text)
        }
        store.setup(store: dataStore)

        XCTAssertEqual(Set(boostedAtSetup), ["library", "Thijs"])
        XCTAssertEqual(probe.mainThreadCalls, [])
        await store.waitForProperNounWarmUpForTesting()
        XCTAssertEqual(Set(probe.backgroundCalls), ["Grafana", "library", "Thijs"])
        XCTAssertEqual(Set(store.correctionSnapshot().map(\.spoken)), ["grafanna", "libary", "teece"])
        XCTAssertEqual(probe.mainThreadCalls, [])
    }

    func testFastPathBarIsTheLaxest() {
        // `shouldBoostAtDecode` skips the proper-noun classification because
        // the standard bar implies the fast path's. That needs these orders.
        XCTAssertLessThanOrEqual(DictionaryStore.tier0Threshold, DictionaryStore.tier1Threshold)
        XCTAssertLessThanOrEqual(DictionaryStore.tier0Threshold, DictionaryStore.tier2Threshold)
        XCTAssertGreaterThan(DictionaryStore.realWordProperNounThreshold, DictionaryStore.tier0Threshold)
        XCTAssertLessThanOrEqual(DictionaryStore.realWordProperNounThreshold, DictionaryStore.tier2Threshold)
        XCTAssertLessThanOrEqual(DictionaryStore.fastPathMinimumCorrectionRatio, DictionaryStore.minimumCorrectionRatio)
    }

    // MARK: - Spell-check memo

    func testKnownWordMatchesTheSpellCheckerAndIsMemoized() async {
        // NFC and NFD spellings are equal as Swift strings but are separate
        // inputs to the spell server, so the memo keeps them apart.
        let words = ["there", "grafana", "Grafana", "caf\u{E9}", "cafe\u{301}", "zqxjvbwords"]
        for word in words {
            let direct = SpellCheckSerialization.lock.withLock {
                NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0).location == NSNotFound
            }
            XCTAssertEqual(CorrectionDiffEngine.isKnownWord(word), direct, word)
            XCTAssertTrue(CorrectionDiffEngine.isKnownWordMemoizedForTesting(word), word)
            XCTAssertEqual(CorrectionDiffEngine.isKnownWord(word), direct, word)
        }
        XCTAssertTrue(CorrectionDiffEngine.isKnownWord("there"))
        XCTAssertFalse(CorrectionDiffEngine.isKnownWord("zqxjvbwords"))

        // The same answers off the main thread, where the dictionary warms up.
        let offMain = await Task.detached {
            words.map { CorrectionDiffEngine.isKnownWord($0) }
        }.value
        XCTAssertEqual(offMain, words.map { CorrectionDiffEngine.isKnownWord($0) })
    }
}
