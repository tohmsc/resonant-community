import XCTest
@testable import Resonant

final class Qwen3AsrPromptBuilderTests: XCTestCase {

    /// Exact BPE pieces from the SHA-256-pinned `f32/vocab.json` in `Qwen3AsrManifest.swift`.
    private static let pinnedVocabPieces: [Int: String] = [
        11_528: "language",
        8_453: "\u{0120}Chinese",
        6_364: "\u{0120}English",
        72_366: "\u{0120}Canton",
        2_367: "ese",
        34_117: "\u{0120}Arabic",
        5_938: "\u{0120}German",
        8_585: "\u{0120}French",
        15_154: "\u{0120}Spanish",
        42_188: "\u{0120}Portuguese",
        58_829: "\u{0120}Indonesian",
        14_811: "\u{0120}Italian",
        16_134: "\u{0120}Korean",
        8_522: "\u{0120}Russian",
        26_392: "\u{0120}Thai",
        48_477: "\u{0120}Vietnamese",
        10_769: "\u{0120}Japanese",
        23_734: "\u{0120}Turkish",
        43_980: "\u{0120}Hindi",
        79_140: "\u{0120}Malay",
        23_234: "\u{0120}Dutch",
        30_109: "\u{0120}Swedish",
        43_680: "\u{0120}Danish",
        57_853: "\u{0120}Finnish",
        31_984: "\u{0120}Polish",
        33_150: "\u{0120}Czech",
        62_417: "\u{0120}Filipino",
        49_861: "\u{0120}Persian",
        17_860: "\u{0120}Greek",
        56_769: "\u{0120}Hungarian",
        56_452: "\u{0120}Maced",
        75_491: "onian",
        73_597: "\u{0120}Romanian",
    ]

    func testEverySupportedLanguageDecodesToExpectedLanguagePrefixAgainstPinnedVocab() {
        for language in Qwen3AsrConfig.Language.allCases {
            guard let tokens = Qwen3AsrPromptBuilder.languageNameTokens[language] else {
                XCTFail("Missing prompt tokens for \(language)")
                continue
            }
            XCTAssertFalse(tokens.isEmpty, "Empty prompt tokens for \(language)")
            let pieces = tokens.compactMap { Self.pinnedVocabPieces[Int($0)] }
            XCTAssertEqual(pieces.count, tokens.count, "Unmapped token in pinned vocab for \(language)")
            XCTAssertEqual(pieces.joined(), "\u{0120}\(language.englishName)", "BPE mismatch for \(language)")

            let prefixTokenIds = [Int(Qwen3AsrConfig.languagePrefixTokenId)] + tokens.map(Int.init)
            let decodedPrefix = Qwen3ByteLevelDecoder.decodeTokens(prefixTokenIds, vocabulary: Self.pinnedVocabPieces)
            XCTAssertEqual(decodedPrefix, "language \(language.englishName)", "Decoded prefix mismatch for \(language)")
        }
    }

    func testLanguageInitializerNormalizesCodesRegionsWhitespaceAndRejectsMalformedInput() {
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "nl"), .dutch)
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "NL"), .dutch)
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "nl-NL"), .dutch)
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "nl_BE"), .dutch)
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "  Dutch  "), .dutch)
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "en-US"), .english)
        XCTAssertEqual(Qwen3AsrConfig.Language(from: "zh-Hans"), .chinese)

        XCTAssertNil(Qwen3AsrConfig.Language(from: "-nl"))
        XCTAssertNil(Qwen3AsrConfig.Language(from: "auto"))
        XCTAssertNil(Qwen3AsrConfig.Language(from: ""))
        XCTAssertNil(Qwen3AsrConfig.Language(from: "xx"))
    }

    func testAutoDetectPromptHasEmptySystemTurnAndOpenAssistantTurn() {
        let tokens = Qwen3AsrPromptBuilder.buildPromptTokens(numAudioFrames: 4, language: nil)
        let expected: [Int32] = [
            Int32(Qwen3AsrConfig.imStartTokenId),
            Int32(Qwen3AsrConfig.systemTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId),
            Int32(Qwen3AsrConfig.imEndTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId),
            Int32(Qwen3AsrConfig.imStartTokenId),
            Int32(Qwen3AsrConfig.userTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId),
            Int32(Qwen3AsrConfig.audioStartTokenId),
            Int32(Qwen3AsrConfig.audioTokenId),
            Int32(Qwen3AsrConfig.audioTokenId),
            Int32(Qwen3AsrConfig.audioTokenId),
            Int32(Qwen3AsrConfig.audioTokenId),
            Int32(Qwen3AsrConfig.audioEndTokenId),
            Int32(Qwen3AsrConfig.imEndTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId),
            Int32(Qwen3AsrConfig.imStartTokenId),
            Int32(Qwen3AsrConfig.assistantTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId),
        ]
        XCTAssertEqual(tokens, expected)
        XCTAssertFalse(tokens.contains(Int32(Qwen3AsrConfig.languagePrefixTokenId)))
        XCTAssertFalse(tokens.contains(Int32(Qwen3AsrConfig.asrTextTokenId)))
    }

    func testDutchForcedLanguagePromptUsesAssistantPrefixInsteadOfSystemPrompt() {
        let tokens = Qwen3AsrPromptBuilder.buildPromptTokens(
            numAudioFrames: 4,
            language: .dutch,
            vocabulary: Self.pinnedVocabPieces
        )
        // System turn stays empty (<|im_start|>system\n<|im_end|>\n) so English task text never biases decode.
        XCTAssertEqual(
            Array(tokens.prefix(5)),
            [
                Int32(Qwen3AsrConfig.imStartTokenId),
                Int32(Qwen3AsrConfig.systemTokenId),
                Int32(Qwen3AsrConfig.newlineTokenId),
                Int32(Qwen3AsrConfig.imEndTokenId),
                Int32(Qwen3AsrConfig.newlineTokenId),
            ]
        )
        XCTAssertEqual(
            Array(tokens.suffix(6)),
            [
                Int32(Qwen3AsrConfig.imStartTokenId),
                Int32(Qwen3AsrConfig.assistantTokenId),
                Int32(Qwen3AsrConfig.newlineTokenId),
                Int32(Qwen3AsrConfig.languagePrefixTokenId),
                23_234,
                Int32(Qwen3AsrConfig.asrTextTokenId),
            ]
        )
    }

    func testMultiTokenLanguagePromptAppendsAllLanguageNameTokensBeforeAsrText() {
        let cantonese = Qwen3AsrPromptBuilder.buildPromptTokens(numAudioFrames: 1, language: .cantonese)
        XCTAssertEqual(
            Array(cantonese.suffix(7)),
            [
                Int32(Qwen3AsrConfig.imStartTokenId),
                Int32(Qwen3AsrConfig.assistantTokenId),
                Int32(Qwen3AsrConfig.newlineTokenId),
                Int32(Qwen3AsrConfig.languagePrefixTokenId),
                72_366,
                2_367,
                Int32(Qwen3AsrConfig.asrTextTokenId),
            ]
        )

        let macedonian = Qwen3AsrPromptBuilder.buildPromptTokens(numAudioFrames: 1, language: .macedonian)
        XCTAssertEqual(
            Array(macedonian.suffix(7)),
            [
                Int32(Qwen3AsrConfig.imStartTokenId),
                Int32(Qwen3AsrConfig.assistantTokenId),
                Int32(Qwen3AsrConfig.newlineTokenId),
                Int32(Qwen3AsrConfig.languagePrefixTokenId),
                56_452,
                75_491,
                Int32(Qwen3AsrConfig.asrTextTokenId),
            ]
        )
    }

    func testResolveLanguagePrefixTokenIdValidatesBoundsAndFallsBackSafely() {
        XCTAssertEqual(Qwen3AsrPromptBuilder.resolveLanguagePrefixTokenId(in: [:]), 11_528)
        XCTAssertEqual(
            Qwen3AsrPromptBuilder.resolveLanguagePrefixTokenId(in: [42: "language"]),
            42
        )
        XCTAssertEqual(
            Qwen3AsrPromptBuilder.resolveLanguagePrefixTokenId(in: [11_528: "language", 42: "other"]),
            11_528
        )
        XCTAssertEqual(
            Qwen3AsrPromptBuilder.resolveLanguagePrefixTokenId(in: [Int(Int32.max) + 1: "language"]),
            11_528
        )
        XCTAssertEqual(
            Qwen3AsrPromptBuilder.resolveLanguagePrefixTokenId(in: [-1: "language", Qwen3AsrConfig.vocabSize: "language"]),
            11_528
        )
    }

    func testParseVocabularyRejectsMalformedOrOutOfRangeTokenIDs() throws {
        let validData = Data("{\"a\":0,\"language\":11528,\"ĠDutch\":23234,\"end\":151935}".utf8)
        let parsed = try Qwen3AsrPromptBuilder.parseVocabulary(from: validData)
        XCTAssertEqual(parsed[11_528], "language")
        XCTAssertEqual(parsed[23_234], "\u{0120}Dutch")

        let oversizedID = Int(Int32.max) + 1
        for invalidJSON in [
            "[]",
            "{\"neg\":-1}",
            "{\"atBound\":\(Qwen3AsrConfig.vocabSize)}",
            "{\"overflow\":\(oversizedID)}",
        ] {
            XCTAssertThrowsError(try Qwen3AsrPromptBuilder.parseVocabulary(from: Data(invalidJSON.utf8)), invalidJSON) { error in
                guard case Qwen3AsrError.invalidVocabulary = error else {
                    XCTFail("Expected invalidVocabulary for \(invalidJSON), got \(error)")
                    return
                }
            }
        }
    }

    func testDecodeTokensHandlesAutoDetectAndForcedLanguageOutputs() {
        let vocab: [Int: String] = [
            11_528: "language",
            23_234: "\u{0120}Dutch",
            100: "Hallo",
            101: "\u{0120}wereld",
            102: "!",
        ]
        let autoDetectTokens = [11_528, 23_234, Qwen3AsrConfig.asrTextTokenId, 100, 101, 102]
        XCTAssertEqual(Qwen3ByteLevelDecoder.decodeTokens(autoDetectTokens, vocabulary: vocab), "Hallo wereld!")

        let forcedLanguageTokens = [100, 101, 102]
        XCTAssertEqual(Qwen3ByteLevelDecoder.decodeTokens(forcedLanguageTokens, vocabulary: vocab), "Hallo wereld!")

        let emptyAfterAsrText = [11_528, 23_234, Qwen3AsrConfig.asrTextTokenId]
        XCTAssertEqual(Qwen3ByteLevelDecoder.decodeTokens(emptyAfterAsrText, vocabulary: vocab), "")
    }
}
