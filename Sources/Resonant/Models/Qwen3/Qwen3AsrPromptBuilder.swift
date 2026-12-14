// Derived from FluidAudio v0.14.8 (https://github.com/FluidInference/FluidAudio),
// Apache License 2.0. See Sources/Resonant/Models/Qwen3/README.md.

import Foundation

/// Builds Qwen3-ASR chat-template prompts per `QwenLM/Qwen3-ASR`.
///
/// The system turn is kept empty (biasing-only slot in Qwen3-ASR), and an
/// explicit language is forced by appending `language {EnglishName}<asr_text>`
/// after `<|im_start|>assistant\n`.
enum Qwen3AsrPromptBuilder {
    /// Leading-space (`Ġ`) English language name BPE token IDs for Qwen3-ASR.
    static let languageNameTokens: [Qwen3AsrConfig.Language: [Int32]] = [
        .english: [6364], .chinese: [8453], .cantonese: [72366, 2367], .japanese: [10769],
        .korean: [16134], .french: [8585], .german: [5938], .spanish: [15154],
        .portuguese: [42188], .italian: [14811], .russian: [8522], .arabic: [34117],
        .hindi: [43980], .thai: [26392], .vietnamese: [48477], .indonesian: [58829],
        .malay: [79140], .turkish: [23734], .dutch: [23234], .swedish: [30109],
        .danish: [43680], .finnish: [57853], .polish: [31984], .czech: [33150],
        .greek: [17860], .hungarian: [56769], .romanian: [73597], .persian: [49861],
        .filipino: [62417], .macedonian: [56452, 75491],
    ]

    /// Parses and bounds-checks `vocab.json` so malformed/out-of-range IDs fail at load time.
    static func parseVocabulary(from data: Data) throws -> [Int: String] {
        guard let stringToId = try JSONSerialization.jsonObject(with: data) as? [String: Int] else {
            throw Qwen3AsrError.invalidVocabulary
        }
        var idToString: [Int: String] = [:]
        idToString.reserveCapacity(stringToId.count)
        for (token, id) in stringToId {
            guard (0..<Qwen3AsrConfig.vocabSize).contains(id) else {
                throw Qwen3AsrError.invalidVocabulary
            }
            idToString[id] = token
        }
        return idToString
    }

    /// Resolves the `"language"` prefix token ID from the loaded vocabulary,
    /// falling back to `Qwen3AsrConfig.languagePrefixTokenId`.
    static func resolveLanguagePrefixTokenId(in vocabulary: [Int: String]) -> Int32 {
        if vocabulary[Qwen3AsrConfig.languagePrefixTokenId] == "language" {
            return Int32(Qwen3AsrConfig.languagePrefixTokenId)
        }
        if let entry = vocabulary.first(where: { $0.value == "language" && (0..<Qwen3AsrConfig.vocabSize).contains($0.key) }),
           let id = Int32(exactly: entry.key) {
            return id
        }
        return Int32(Qwen3AsrConfig.languagePrefixTokenId)
    }

    /// Builds chat-template prompt tokens with an optional forced-language assistant prefix.
    static func buildPromptTokens(
        numAudioFrames: Int,
        language: Qwen3AsrConfig.Language?,
        vocabulary: [Int: String] = [:]
    ) -> [Int32] {
        var tokens: [Int32] = [
            Int32(Qwen3AsrConfig.imStartTokenId), Int32(Qwen3AsrConfig.systemTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId), Int32(Qwen3AsrConfig.imEndTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId), Int32(Qwen3AsrConfig.imStartTokenId),
            Int32(Qwen3AsrConfig.userTokenId), Int32(Qwen3AsrConfig.newlineTokenId),
            Int32(Qwen3AsrConfig.audioStartTokenId),
        ]
        tokens.append(contentsOf: repeatElement(Int32(Qwen3AsrConfig.audioTokenId), count: max(0, numAudioFrames)))
        tokens.append(contentsOf: [
            Int32(Qwen3AsrConfig.audioEndTokenId), Int32(Qwen3AsrConfig.imEndTokenId),
            Int32(Qwen3AsrConfig.newlineTokenId), Int32(Qwen3AsrConfig.imStartTokenId),
            Int32(Qwen3AsrConfig.assistantTokenId), Int32(Qwen3AsrConfig.newlineTokenId),
        ])
        if let lang = language, let nameTokens = languageNameTokens[lang] {
            tokens.append(resolveLanguagePrefixTokenId(in: vocabulary))
            tokens.append(contentsOf: nameTokens)
            tokens.append(Int32(Qwen3AsrConfig.asrTextTokenId))
        }
        return tokens
    }
}
