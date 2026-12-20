import CoreML
import Foundation
import XCTest
@testable import Resonant

final class LocalDisfluencyClassifierTests: XCTestCase {

    // MARK: - Helpers

    private func makeConfig(keepBias: Double = 0.0) -> CleanupV3Config {
        var crf = CleanupV3CRF.zeros(size: 15)
        for i in 0..<15 {
            for j in 0..<15 where !CleanupV3CRF.actionAllowed(i, j) {
                crf.trans[i][j] = -100
            }
        }
        var punctWeight = [[Float]](repeating: [Float](repeating: 0, count: 131), count: 9)
        punctWeight[1][128] = 6.0 // seam
        punctWeight[1][129] = 6.0 // hasCommaOrDash
        return CleanupV3Config(
            schemaVersion: 3,
            maxSeqLen: 512,
            expectedFoldedMatmuls: 0,
            actionCRF: crf,
            punctPair: CleanupV3PairReadout(
                weight: punctWeight,
                bias: [0, -2, -10, -10, -10, -10, -10, -10, -10]
            ),
            prefixTokens: false,
            decode: CleanupV3Decode(
                keepBias: keepBias,
                minSpanProb: 0.5,
                minPunctEditProb: 0.6,
                minNonseamPunctEditProb: 0.6,
                minCaseEditProb: 0.6,
                deleteOpeners: true,
                useItn: false
            ),
            decodeByAsr: [:]
        )
    }

    private static func actionLogits(state: Int, score: Float = 8.0) -> [Float] {
        var logits = [Float](repeating: -8.0, count: 15)
        logits[state] = score
        return logits
    }

    private func makeStoredZip(entries: [(name: String, content: Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        func appendU16(_ data: inout Data, _ value: UInt16) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }
        func appendU32(_ data: inout Data, _ value: UInt32) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 24) & 0xFF))
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let isDir = entry.name.hasSuffix("/")
            let crc = isDir ? 0 : CleanupV3Archive.computeCRC32(entry.content)
            let size = UInt32(entry.content.count)
            let localOffset = UInt32(archive.count)

            appendU32(&archive, CleanupV3Archive.localHeader)
            appendU16(&archive, 20)
            appendU16(&archive, 0)
            appendU16(&archive, CleanupV3Archive.stored)
            appendU16(&archive, 0)
            appendU16(&archive, 0)
            appendU32(&archive, crc)
            appendU32(&archive, size)
            appendU32(&archive, size)
            appendU16(&archive, UInt16(nameData.count))
            appendU16(&archive, 0)
            archive.append(nameData)
            archive.append(entry.content)

            appendU32(&centralDirectory, CleanupV3Archive.centralHeader)
            appendU16(&centralDirectory, CleanupV3Archive.unixCreator << 8 | 20)
            appendU16(&centralDirectory, 20)
            appendU16(&centralDirectory, 0)
            appendU16(&centralDirectory, CleanupV3Archive.stored)
            appendU16(&centralDirectory, 0)
            appendU16(&centralDirectory, 0)
            appendU32(&centralDirectory, crc)
            appendU32(&centralDirectory, size)
            appendU32(&centralDirectory, size)
            appendU16(&centralDirectory, UInt16(nameData.count))
            appendU16(&centralDirectory, 0)
            appendU16(&centralDirectory, 0)
            appendU16(&centralDirectory, 0)
            appendU16(&centralDirectory, 0)
            let extAttr = (isDir ? CleanupV3Archive.directoryMode : CleanupV3Archive.regularFileMode) << 16
            appendU32(&centralDirectory, extAttr)
            appendU32(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        archive.append(centralDirectory)

        appendU32(&archive, CleanupV3Archive.endOfCentral)
        appendU16(&archive, 0)
        appendU16(&archive, 0)
        appendU16(&archive, UInt16(entries.count))
        appendU16(&archive, UInt16(entries.count))
        appendU32(&archive, UInt32(centralDirectory.count))
        appendU32(&archive, cdOffset)
        appendU16(&archive, 0)

        return archive
    }

    private func makeSyntheticTokenizerJSON() throws -> String {
        var vocab: [String: UInt32] = [
            "[CLS]": 0,
            "[SEP]": 1,
            "<asr:qwen3>": 2,
            "<asr:parakeet>": 3,
            "<asr:apple>": 4,
            "<style:prose>": 5,
            "<style:casual>": 6,
        ]
        var nextID: UInt32 = 10
        for byte in 0..<256 {
            let token = String(BpeTokenizer.byteChars[byte])
            if vocab[token] == nil {
                vocab[token] = nextID
                nextID += 1
            }
        }
        vocab["um"] = nextID
        nextID += 1

        let added = [
            "{\"id\":0,\"content\":\"[CLS]\"}",
            "{\"id\":1,\"content\":\"[SEP]\"}",
            "{\"id\":2,\"content\":\"<asr:qwen3>\"}",
            "{\"id\":3,\"content\":\"<asr:parakeet>\"}",
            "{\"id\":4,\"content\":\"<asr:apple>\"}",
            "{\"id\":5,\"content\":\"<style:prose>\"}",
            "{\"id\":6,\"content\":\"<style:casual>\"}",
        ].joined(separator: ",")
        let vocabData = try JSONEncoder().encode(vocab)
        let vocabString = String(decoding: vocabData, as: UTF8.self)
        return """
        {
          "added_tokens": [\(added)],
          "normalizer": {"type": "NFC"},
          "pre_tokenizer": {"type": "ByteLevel", "add_prefix_space": false, "use_regex": true},
          "model": {
            "type": "BPE",
            "vocab": \(vocabString),
            "merges": ["u m"]
          }
        }
        """
    }

    // MARK: - Archive Tests

    func testArchiveUnpacksValidRootAndRejectsTraversalAndOutsideRoot() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CleanupArchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let validZip = tempDir.appendingPathComponent("valid.zip")
        try makeStoredZip(entries: [
            ("cleanup-v3/", Data()),
            ("cleanup-v3/runtime.json", Data("{}".utf8)),
        ]).write(to: validZip)

        let dest = tempDir.appendingPathComponent("out", isDirectory: true)
        try CleanupV3Archive.unpack(
            archive: validZip,
            destination: dest,
            root: "cleanup-v3",
            limits: CleanupV3ModelStore.archiveLimits
        )
        let unpacked = try Data(contentsOf: dest.appendingPathComponent("cleanup-v3/runtime.json"))
        XCTAssertEqual(String(data: unpacked, encoding: .utf8), "{}")

        let traversalZip = tempDir.appendingPathComponent("traversal.zip")
        try makeStoredZip(entries: [
            ("cleanup-v3/../escape.txt", Data("bad".utf8)),
        ]).write(to: traversalZip)
        XCTAssertThrowsError(
            try CleanupV3Archive.unpack(
                archive: traversalZip,
                destination: tempDir.appendingPathComponent("bad1", isDirectory: true),
                root: "cleanup-v3",
                limits: CleanupV3ModelStore.archiveLimits
            )
        )

        let outsideZip = tempDir.appendingPathComponent("outside.zip")
        try makeStoredZip(entries: [
            ("other-dir/file.txt", Data("bad".utf8)),
        ]).write(to: outsideZip)
        XCTAssertThrowsError(
            try CleanupV3Archive.unpack(
                archive: outsideZip,
                destination: tempDir.appendingPathComponent("bad2", isDirectory: true),
                root: "cleanup-v3",
                limits: CleanupV3ModelStore.archiveLimits
            )
        )
    }

    // MARK: - Atoms & BPE Tokenizer Tests

    func testAtomsPreserveOpaqueURLsEmailsFlagsAndDashes() {
        let text = "  Check—um https://example.com/v1 user@acme.dev --dry-run 世."
        let atoms = CleanupV3Atoms(text)
        XCTAssertEqual(atoms.leading, "  ")
        XCTAssertEqual(atoms.items.map(\.core), [
            "Check", "um", "https://example.com/v1", "user@acme.dev", "--dry-run", "世", "."
        ])
        XCTAssertEqual(atoms.items[0].trailingSep, "—")
    }

    func testBpeTokenizerWindowsAndCentralMarginStitching() throws {
        let tokenizer = try BpeTokenizer.fromJSON(try makeSyntheticTokenizerJSON())
        let config = makeConfig()
        let prefix = [try tokenizer.prefixID("<asr:qwen3>"), try tokenizer.prefixID("<style:prose>")]

        let words = ["um", "one", "two", "three", "four", "five", "six"]
        // Small window size forces overlap windows where interior words get larger margin.
        let windows = tokenizer.overlapping(words: words, maxTokens: 14, prefix: prefix, overlap: 2)
        XCTAssertGreaterThan(windows.count, 1)

        var seenWindows = 0
        let stitched = try CleanupV3Engine.scoreWords(
            words,
            tokenizer: tokenizer,
            config: config,
            asr: .qwen3,
            casual: false
        ) { inputIDs in
            seenWindows += 1
            return [
                [Float](repeating: Float(seenWindows), count: inputIDs.count * 15),
                [Float](repeating: 0, count: inputIDs.count * 64),
                [Float](repeating: 0, count: inputIDs.count * 64),
                [Float](repeating: 0, count: inputIDs.count * 4),
                [Float](repeating: 0, count: inputIDs.count * 11),
            ]
        }
        XCTAssertEqual(stitched.count, words.count)
    }

    // MARK: - Decoder, Seam Formatting & Feature Gating Tests

    func testDecoderSeamFormattingCleansCommaAndCapitalizesFollowingDeletedOpener() throws {
        let config = makeConfig()

        // "I think, um, we should" -> "I think we should"
        let midText = "I think, um, we should"
        let midAtoms = CleanupV3Atoms(midText)
        let midLogits = [
            CleanupV3Logits(action: Self.actionLogits(state: 0)), // I
            CleanupV3Logits(action: Self.actionLogits(state: 0)), // think,
            CleanupV3Logits(action: Self.actionLogits(state: 3)), // um, (S_FILLER)
            CleanupV3Logits(action: Self.actionLogits(state: 0)), // we
            CleanupV3Logits(action: Self.actionLogits(state: 0)), // should
        ]
        let midResult = try CleanupV3Decoder.decode(
            atoms: midAtoms,
            logits: midLogits,
            config: config,
            asr: .qwen3,
            protectedTerms: CleanupV3ProtectedTerms()
        )
        XCTAssertEqual(midResult.rendered, "I think we should")

        // "Um, let's go." -> "Let's go."
        let openText = "Um, let's go."
        let openAtoms = CleanupV3Atoms(openText)
        let openLogits = [
            CleanupV3Logits(action: Self.actionLogits(state: 3)), // Um, (S_FILLER)
            CleanupV3Logits(action: Self.actionLogits(state: 0), casing: [0, 9, 0, 0]), // CAP_FIRST on "let's"
            CleanupV3Logits(action: Self.actionLogits(state: 0)), // go.
        ]
        let openResult = try CleanupV3Decoder.decode(
            atoms: openAtoms,
            logits: openLogits,
            config: config,
            asr: .qwen3,
            protectedTerms: CleanupV3ProtectedTerms()
        )
        XCTAssertEqual(openResult.rendered, "Let's go.")
    }

    func testDecoderSeamOnlyFormattingLeavesUntouchedTextIdenticalDespiteNonSeamEditVotes() throws {
        let config = makeConfig()
        let text = "We, should ship today"
        let atoms = CleanupV3Atoms(text)
        let logits = (0..<atoms.items.count).map { _ in
            var row = CleanupV3Logits(action: Self.actionLogits(state: 0), casing: [0, 9, 0, 0])
            row.left[0] = 5
            return row
        }
        let decoded = try CleanupV3Decoder.decode(
            atoms: atoms,
            logits: logits,
            config: config,
            asr: .qwen3,
            protectedTerms: CleanupV3ProtectedTerms(),
            seamOnlyFormatting: true
        )
        XCTAssertEqual(decoded.rendered, text)
    }

    func testDecoderIndependentFillerAndFalseStartToggles() throws {
        let config = makeConfig()
        let text = "Um, meet Monday, no, wait Tuesday"
        let atoms = CleanupV3Atoms(text)
        let logits = [
            CleanupV3Logits(action: Self.actionLogits(state: 3)),  // Um,
            CleanupV3Logits(action: Self.actionLogits(state: 0)),  // meet
            CleanupV3Logits(action: Self.actionLogits(state: 11)), // Monday,
            CleanupV3Logits(action: Self.actionLogits(state: 13)), // no,
            CleanupV3Logits(action: Self.actionLogits(state: 14)), // wait
            CleanupV3Logits(action: Self.actionLogits(state: 0)),  // Tuesday
        ]

        let fillersOnly = try CleanupV3Decoder.decode(
            atoms: atoms,
            logits: logits,
            config: config,
            asr: .qwen3,
            protectedTerms: CleanupV3ProtectedTerms(),
            removeFillers: true,
            removeFalseStarts: false
        )
        XCTAssertEqual(fillersOnly.rendered, "meet Monday, no, wait Tuesday")

        let falseStartsOnly = try CleanupV3Decoder.decode(
            atoms: atoms,
            logits: logits,
            config: config,
            asr: .qwen3,
            protectedTerms: CleanupV3ProtectedTerms(),
            removeFillers: false,
            removeFalseStarts: true
        )
        XCTAssertEqual(falseStartsOnly.rendered, "Um, meet Tuesday")
    }

    // MARK: - Permanent Safety Vetoes

    func testSafetyPermanentVetoes() {
        let emptyTerms = CleanupV3ProtectedTerms()

        // 1. Negation is protected from single deletion
        var negActions: [CleanupV3Action] = [.keep, .deleteFiller, .keep]
        let negRestored = CleanupV3Safety.enforce(
            words: ["do", "not", "ship"],
            actions: &negActions,
            paired: [false, false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(negRestored, 1)
        XCTAssertEqual(negActions, [.keep, .keep, .keep])

        // 2. Quotative "like" is vetoed
        var quotActions: [CleanupV3Action] = [.keep, .keep, .deleteFiller, .keep]
        _ = CleanupV3Safety.enforce(
            words: ["She", "was", "like", "wait"],
            actions: &quotActions,
            paired: [false, false, false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(quotActions[2], .keep)

        // 3. Grammatical verb "like" is vetoed
        var verbActions: [CleanupV3Action] = [.keep, .keep, .deleteFiller, .keep, .keep]
        _ = CleanupV3Safety.enforce(
            words: ["I", "do", "like", "the", "plan"],
            actions: &verbActions,
            paired: [false, false, false, false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(verbActions[2], .keep)

        // 4. Subordinate "I mean" is restored without blocking nearby filler deletion
        var subActions: [CleanupV3Action] = [.deleteFiller, .keep, .deleteFiller, .deleteFiller, .keep]
        _ = CleanupV3Safety.enforce(
            words: ["Um", "what", "I", "mean", "is"],
            actions: &subActions,
            paired: [false, false, false, false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(subActions, [.deleteFiller, .keep, .keep, .keep, .keep])

        // 5. Idiomatic "la la" is vetoed
        var lalaActions: [CleanupV3Action] = [.deleteFiller, .deleteFiller]
        _ = CleanupV3Safety.enforce(
            words: ["la", "la"],
            actions: &lalaActions,
            paired: [false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(lalaActions, [.keep, .keep])

        // 6. Clause-boundary repeat ("Drop it, it works.") is vetoed
        var cbActions: [CleanupV3Action] = [.keep, .deleteRestart, .keep, .keep]
        _ = CleanupV3Safety.enforce(
            words: ["Drop", "it,", "it", "works."],
            actions: &cbActions,
            paired: [false, false, false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(cbActions[1], .keep)

        // 7. Clause-final "actually" is vetoed
        var cfActions: [CleanupV3Action] = [.keep, .deleteCorrection, .deleteCorrection]
        _ = CleanupV3Safety.enforce(
            words: ["looks", "good", "actually."],
            actions: &cfActions,
            paired: [false, true, true],
            terms: emptyTerms
        )
        XCTAssertEqual(cfActions, [.keep, .keep, .keep])

        // 8. Code identifier and protected custom dictionary terms are vetoed
        let customTerms = CleanupV3ProtectedTerms(["KubeFlow"])
        var codeActions: [CleanupV3Action] = [.keep, .deleteFiller, .deleteFiller, .deleteFiller, .keep]
        _ = CleanupV3Safety.enforce(
            words: ["Use", "KubeFlow", "snake_case", "--flag", "today"],
            actions: &codeActions,
            paired: [false, false, false, false, false],
            terms: customTerms
        )
        XCTAssertEqual(codeActions, [.keep, .keep, .keep, .keep, .keep])

        // 9. Mid-sentence terminal-crossing veto restores up to terminal word
        var termActions: [CleanupV3Action] = [.keep, .deleteRestart, .keep]
        _ = CleanupV3Safety.enforce(
            words: ["ship", "today.", "later"],
            actions: &termActions,
            paired: [false, false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(termActions, [.keep, .keep, .keep])

        // 10. All-delete recovery restores all words
        var allActions: [CleanupV3Action] = [.deleteFiller, .deleteFiller]
        _ = CleanupV3Safety.enforce(
            words: ["um", "uh"],
            actions: &allActions,
            paired: [false, false],
            terms: emptyTerms
        )
        XCTAssertEqual(allActions, [.keep, .keep])
    }

    // MARK: - Engine Behavior & Budget Fail-Open

    func testEngineUninstalledFailsOpenWithoutBlockingAndPreservesMultiline() async {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MissingCleanupModel-\(UUID().uuidString)", isDirectory: true)
        let uninstalledEngine = CleanupV3Engine(
            directory: missingDir,
            modelsDirectory: missingDir,
            usesDefaultDirectory: false,
            mayDownload: { false }
        )
        XCTAssertFalse(uninstalledEngine.isInstalled)
        XCTAssertNil(uninstalledEngine.cleanSync("Um hello world"))
        let asyncRes = await uninstalledEngine.clean("Um hello world")
        XCTAssertNil(asyncRes)

        let config = makeConfig()
        let multilineEngine = CleanupV3Engine(
            scorer: { words, _, _ in
                let logits = words.map { word in
                    let isUm = CleanupV3Safety.normalizeToken(word) == "um"
                    return CleanupV3Logits(action: Self.actionLogits(state: isUm ? 3 : 0))
                }
                return (logits, config)
            },
            budget: 1.0
        )

        let multiline = "First, um, line\n\nSecond, um, paragraph."
        XCTAssertEqual(
            multilineEngine.cleanSync(multiline),
            "First line\n\nSecond paragraph."
        )

        let slowEngine = CleanupV3Engine(
            scorer: { words, _, _ in
                Thread.sleep(forTimeInterval: 0.25)
                return (words.map { _ in CleanupV3Logits(action: Self.actionLogits(state: 0)) }, config)
            },
            budget: 0.02
        )
        XCTAssertNil(slowEngine.cleanSync("Slow model check"))
        let timedOut = await slowEngine.clean("Slow model check")
        XCTAssertNil(timedOut)
    }

    func testEngineFormattingPermissionsMaskDisabledEditsWhileKeepingSeamPunctStrip() throws {
        let config = makeConfig()

        // Seam period + newline/bullet logits under .parakeet are suppressed when disabled,
        // while dangling comma stripping (edit = 1) still cleans the deletion seam.
        let text = "Okay, um, ship it"
        let atoms = CleanupV3Atoms(text)

        var commaOrPeriodRow = CleanupV3Logits(action: Self.actionLogits(state: 0))
        commaOrPeriodRow.left[0] = 3.0 // paired with weight[1] gives strong edit=1 score only via seam/comma

        var forcePeriodConfig = config
        var periodWeights = [[Float]](repeating: [Float](repeating: 0, count: 131), count: 9)
        periodWeights[3][128] = 10.0 // PERIOD
        forcePeriodConfig.punctPair = CleanupV3PairReadout(
            weight: periodWeights,
            bias: [0, -10, -10, 0, -10, -10, -10, -10, -10]
        )

        let parakeetLogits = [
            CleanupV3Logits(action: Self.actionLogits(state: 0)),
            CleanupV3Logits(action: Self.actionLogits(state: 3)),
            CleanupV3Logits(action: Self.actionLogits(state: 0)),
            CleanupV3Logits(action: Self.actionLogits(state: 0)),
        ]
        let noPunctResult = try CleanupV3Decoder.decode(
            atoms: atoms,
            logits: parakeetLogits,
            config: forcePeriodConfig,
            asr: .parakeet,
            protectedTerms: CleanupV3ProtectedTerms(),
            formatting: CleanupV3FormattingPermissions(
                allowPunctuationInsertion: false,
                allowLineBreaks: false,
                allowBullets: false
            )
        )
        XCTAssertEqual(noPunctResult.rendered, "Okay, ship it")

        // Force bullet (edit = 8) under .parakeet: blocked when allowBullets == false.
        var bulletConfig = config
        var bulletWeights = [[Float]](repeating: [Float](repeating: 0, count: 131), count: 9)
        bulletWeights[8][128] = 10.0
        bulletConfig.punctPair = CleanupV3PairReadout(
            weight: bulletWeights,
            bias: [0, -10, -10, -10, -10, -10, -10, -10, 0]
        )
        let noBulletsResult = try CleanupV3Decoder.decode(
            atoms: atoms,
            logits: parakeetLogits,
            config: bulletConfig,
            asr: .parakeet,
            protectedTerms: CleanupV3ProtectedTerms(),
            formatting: CleanupV3FormattingPermissions(
                allowPunctuationInsertion: true,
                allowLineBreaks: true,
                allowBullets: false
            )
        )
        XCTAssertFalse(noBulletsResult.rendered.contains("\n- "))

        // Strip comma (edit = 1) still succeeds when allowPunctuationInsertion == false.
        let stripOnlyResult = try CleanupV3Decoder.decode(
            atoms: atoms,
            logits: parakeetLogits,
            config: config,
            asr: .qwen3,
            protectedTerms: CleanupV3ProtectedTerms(),
            formatting: CleanupV3FormattingPermissions(
                allowPunctuationInsertion: false,
                allowLineBreaks: false,
                allowBullets: false
            )
        )
        XCTAssertEqual(stripOnlyResult.rendered, "Okay ship it")
    }

    func testEngineTerminationDrainAndCancelledAsyncReturnNilPromptly() async {
        var scorerCalls = 0
        let scorerLock = NSLock()
        let terminatingEngine = CleanupV3Engine(
            scorer: { words, _, _ in
                scorerLock.withLock { scorerCalls += 1 }
                return (words.map { _ in CleanupV3Logits(action: Self.actionLogits(state: 0)) }, self.makeConfig())
            },
            budget: 1.0
        )

        XCTAssertTrue(terminatingEngine.drainAndUnloadForTermination(timeout: .seconds(1)))
        XCTAssertNil(terminatingEngine.cleanSync("Um hello world"))
        let asyncAfterDrain = await terminatingEngine.clean("Um hello world")
        XCTAssertNil(asyncAfterDrain)
        XCTAssertEqual(scorerLock.withLock { scorerCalls }, 0)

        // Pre-cancelled / immediately-cancelled async clean must return nil without hanging.
        let blockedEngine = CleanupV3Engine(
            scorer: { words, _, _ in
                Thread.sleep(forTimeInterval: 0.15)
                return (words.map { _ in CleanupV3Logits(action: Self.actionLogits(state: 0)) }, self.makeConfig())
            },
            budget: 2.0
        )
        for _ in 0..<5 {
            let task = Task {
                await blockedEngine.clean("Um hello world", within: 2.0)
            }
            task.cancel()
            let cancelledValue = await task.value
            XCTAssertNil(cancelledValue)
        }
    }

    // MARK: - Language Gating & Pipeline Wiring

    func testEnglishLanguageEligibilityGating() {
        XCTAssertTrue(LocalDisfluencyClassifier.isEnglishEligible(text: "um okay", language: "en", primedLanguages: []))
        XCTAssertTrue(LocalDisfluencyClassifier.isEnglishEligible(text: "um okay", language: "en-US", primedLanguages: []))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(text: "ähm hallo", language: "de", primedLanguages: ["en"]))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(text: "euh bonjour", language: "fr", primedLanguages: []))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(text: "um okay", language: "auto", primedLanguages: ["de", "fr"]))
        XCTAssertTrue(LocalDisfluencyClassifier.isEnglishEligible(
            text: "This is a completely English sentence with plenty of context to detect.",
            language: "auto",
            primedLanguages: ["de", "en"]
        ))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(
            text: "Das ist ein komplett deutscher Satz mit vielen Wörtern für die Erkennung.",
            language: "auto",
            primedLanguages: ["de", "en"]
        ))
        // Auto with empty or mixed priming must reject short uncertain Latin inputs.
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(
            text: "oui merci beaucoup",
            language: "auto",
            primedLanguages: []
        ))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(
            text: "hola amigo mio",
            language: "auto",
            primedLanguages: ["en", "es"]
        ))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(
            text: "danke sehr gut",
            language: "auto",
            primedLanguages: ["de", "en"]
        ))
        XCTAssertTrue(LocalDisfluencyClassifier.isEnglishEligible(
            text: "um let's go",
            language: "auto",
            primedLanguages: ["en"]
        ))
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(
            text: "えっと こんにちは",
            language: "auto",
            primedLanguages: ["en"]
        ))
        // Long low-confidence uncertain Latin transcripts (>= 30 non-whitespace chars) must also skip.
        let alwaysUncertain = VocabularyBoostLanguageDetector { _ in
            VocabularyBoostLanguageDetection(classification: .uncertain, confidence: 0)
        }
        XCTAssertFalse(LocalDisfluencyClassifier.isEnglishEligible(
            text: "bonjour monsieur comment allez vous aujourd'hui",
            language: "auto",
            primedLanguages: ["en"],
            languageDetector: alwaysUncertain
        ))
    }

    func testPostProcessingPipelineWiringAndProtectedTerms() throws {
        let correction = DictionaryCorrectionSnapshot(
            spoken: "kubeflow",
            written: "KubeFlow",
            regex: try NSRegularExpression(pattern: #"\bkubeflow\b"#, options: [.caseInsensitive])
        )
        let surface = SurfaceClassifier.classify(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "general - Slack",
            browserURL: nil
        )
        let learnedEntity = ContextEntity(
            type: .personName,
            value: "Sarah Chen",
            normalizedValue: "sarah chen",
            spokenForms: ["sarah shin"],
            source: .correctionMemory,
            confidence: 0.84,
            recencyScore: 0.06,
            proximityScore: 0.62,
            trustTier: .biasTerm,
            isSensitive: false,
            evidence: "test memory",
            surfaceScope: surface.kind.rawValue,
            appScope: surface.bundleId,
            siteScope: surface.siteHost,
            projectScope: surface.projectLabel
        )
        let packet = ContextPacketBuilder.build(
            transcript: "Um, we should, like, ask Sarah Chen about KubeFlow tomorrow",
            hot: ContextExtractor.HotContext(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                windowTitle: "general - Slack",
                browserURL: "",
                selectedText: "",
                selectedRange: nil,
                focusedFieldContent: ""
            ),
            personalizationSnapshot: PersonalizationMemorySnapshot(
                entities: [learnedEntity],
                biasTerms: ["Sarah Chen"],
                styleHint: nil
            )
        )

        let capturedBox = CapturedTermsBox()
        let permissionsBox = CapturedPermissionsBox()
        let spyResult = PostProcessingPipeline.run(
            "Um, we should, like, ask Sarah Chen about KubeFlow tomorrow",
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true,
                localDisfluencyClassifierEnabled: true,
                itnEnabled: false,
                autoPunctuationEnabled: false,
                bulletPointsEnabled: false,
                flattenLineBreaks: true
            ),
            corrections: [correction],
            contextPacket: packet,
            language: "en",
            modelID: "parakeet-tdt-0.6b-v3",
            primedLanguages: ["en"],
            disfluencyClassifier: { input, modelID, _, _, _, _, protectedTerms, formatting in
                XCTAssertEqual(modelID, "parakeet-tdt-0.6b-v3")
                capturedBox.set(protectedTerms)
                permissionsBox.set(formatting)
                return input.replacingOccurrences(of: "Um, we should, like, ", with: "We should ")
            }
        )
        XCTAssertTrue(capturedBox.get().contains("KubeFlow"))
        XCTAssertTrue(capturedBox.get().contains("Sarah Chen"))
        XCTAssertEqual(
            permissionsBox.get(),
            CleanupV3FormattingPermissions(
                allowPunctuationInsertion: false,
                allowLineBreaks: false,
                allowBullets: false
            )
        )
        XCTAssertEqual(spyResult.text, "We should ask Sarah Chen about KubeFlow tomorrow")

        let stageNames = spyResult.trace.stageChanges.map(\.stage)
        let classifierIdx = stageNames.firstIndex(of: "disfluency_classifier")
        let fillerIdx = stageNames.firstIndex(of: "filler_removal")
        XCTAssertNotNil(classifierIdx)
        XCTAssertNotNil(fillerIdx)
        if let c = classifierIdx, let f = fillerIdx {
            XCTAssertLessThan(c, f)
        }

        // Disabled classifier skips hook and falls back to FillerRemover
        let disabledResult = PostProcessingPipeline.run(
            "Um, hello world",
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true,
                localDisfluencyClassifierEnabled: false,
                itnEnabled: false,
                autoPunctuationEnabled: false,
                bulletPointsEnabled: false
            ),
            corrections: [],
            language: "en",
            disfluencyClassifier: { _, _, _, _, _, _, _, _ in
                XCTFail("Classifier must not run when disabled")
                return "unexpected"
            }
        )
        XCTAssertEqual(disabledResult.text, "Hello world")

        // Fail-open nil falls back cleanly to FillerRemover
        let failOpenResult = PostProcessingPipeline.run(
            "Um, hello world",
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true,
                localDisfluencyClassifierEnabled: true,
                itnEnabled: false,
                autoPunctuationEnabled: false,
                bulletPointsEnabled: false
            ),
            corrections: [],
            language: "en",
            disfluencyClassifier: { _, _, _, _, _, _, _, _ in nil }
        )
        XCTAssertEqual(failOpenResult.text, "Hello world")
    }

    // MARK: - Opt-in Real CoreML Model Smoke Test

    func testRealCoreMLModelSmoke() async throws {
        let optIn = ProcessInfo.processInfo.environment["RESONANT_RUN_REAL_CLEANUP_TAGGER_TEST"] == "1"
        if !CleanupV3ModelStore.isInstalled() && !optIn {
            throw XCTSkip("CleanupTagger v3.1 model not installed locally; set RESONANT_RUN_REAL_CLEANUP_TAGGER_TEST=1 to download and smoke-test")
        }

        if optIn && !CleanupV3ModelStore.isInstalled() {
            let folder = try await CleanupV3ModelStore.installFolder { partial in
                try await CleanupV3ModelStore.fetchArchive(to: partial)
            }
            _ = try CleanupV3ModelStore.resolveCompiledModelURL(in: folder)
        }

        let engine = CleanupV3Engine(observeMemoryWarningsOrDefault: CleanupV3ModelStore.defaultDirectory)
        defer { engine.unload() }

        let fillerSample = "Um, I think, like, we should, uh, ship it on Friday."
        let start1 = ContinuousClock.now
        let cleanedFiller = await engine.clean(fillerSample, asr: .qwen3, within: 5.0)
        let elapsed1 = start1.duration(to: .now)

        let secondStart = ContinuousClock.now
        let cleanedGrammatical = await engine.clean(
            "I do like the architecture, and I don't want to cancel it.",
            asr: .qwen3,
            within: 2.0
        )
        let elapsed2 = secondStart.duration(to: .now)

        print("CleanupTaggerV3 real model cold/warm latency: \(elapsed1) / \(elapsed2)")
        print("Cleaned filler sample: \(cleanedFiller ?? "<nil>")")
        print("Cleaned grammatical sample: \(cleanedGrammatical ?? "<nil>")")

        let unwrappedFiller = try XCTUnwrap(cleanedFiller)
        XCTAssertFalse(unwrappedFiller.lowercased().contains("um"))
        XCTAssertFalse(unwrappedFiller.lowercased().contains("uh"))
        XCTAssertTrue(unwrappedFiller.lowercased().contains("ship it on friday"))

        let unwrappedGrammatical = try XCTUnwrap(cleanedGrammatical)
        XCTAssertTrue(unwrappedGrammatical.contains("like"))
        XCTAssertTrue(unwrappedGrammatical.contains("don't"))
    }
}

private extension CleanupV3Engine {
    convenience init(observeMemoryWarningsOrDefault directory: URL) {
        self.init(
            directory: directory,
            modelsDirectory: CleanupV3ModelStore.modelsDirectory,
            usesDefaultDirectory: CleanupV3ModelStore.usesDefaultDirectory,
            mayDownload: { false }
        )
    }
}

private final class CapturedTermsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var terms: [String] = []

    func set(_ value: [String]) {
        lock.withLock { terms = value }
    }

    func get() -> [String] {
        lock.withLock { terms }
    }
}

private final class CapturedPermissionsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CleanupV3FormattingPermissions?

    func set(_ permissions: CleanupV3FormattingPermissions) {
        lock.withLock { value = permissions }
    }

    func get() -> CleanupV3FormattingPermissions? {
        lock.withLock { value }
    }
}
