import Foundation

/// Facade integrating the on-device CleanupTagger v3.1 token-classifier engine into Resonant's
/// post-processing pipeline with strict English-only language gating and fail-open behavior.
final class LocalDisfluencyClassifier: Sendable {
    static let shared = LocalDisfluencyClassifier(engine: .shared)

    private let engine: CleanupV3Engine

    init(engine: CleanupV3Engine) {
        self.engine = engine
    }

    static func isEnglishLanguageCode(_ code: String) -> Bool {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "en"
            || normalized.hasPrefix("en-")
            || normalized.hasPrefix("en_")
    }

    /// Determines whether the transcript is eligible for English-only disfluency classification.
    static func isEnglishEligible(
        text: String,
        language: String?,
        primedLanguages: [String],
        languageDetector: VocabularyBoostLanguageDetector = .localNaturalLanguage
    ) -> Bool {
        let normalizedLanguage = language?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let normalizedLanguage, !normalizedLanguage.isEmpty, normalizedLanguage != "auto" {
            return isEnglishLanguageCode(normalizedLanguage)
        }

        if !primedLanguages.isEmpty && !primedLanguages.contains(where: isEnglishLanguageCode) {
            return false
        }

        switch languageDetector.detect(text).classification {
        case .confidentlyNonEnglish:
            return false
        case .confidentlyEnglish:
            return true
        case .uncertain:
            let nonWhitespaceCount = text.unicodeScalars.filter { !$0.properties.isWhitespace }.count
            guard nonWhitespaceCount > 0,
                  nonWhitespaceCount < VocabularyBoostLanguageDetector.minimumSignalCharacterCount else {
                return false
            }
            guard !primedLanguages.isEmpty,
                  primedLanguages.allSatisfy(isEnglishLanguageCode),
                  !containsNonLatinScript(text) else {
                return false
            }
            return true
        }
    }

    /// Triggers background download/warm-up only when configured languages can actually use English cleanup.
    func prepareIfEligible(language: String?, primedLanguages: [String]) {
        guard !AppTerminationGate.isTerminating else { return }
        let normalizedLanguage = language?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let normalizedLanguage, !normalizedLanguage.isEmpty, normalizedLanguage != "auto" {
            guard Self.isEnglishLanguageCode(normalizedLanguage) else { return }
        } else if !primedLanguages.isEmpty && !primedLanguages.contains(where: Self.isEnglishLanguageCode) {
            return
        }

        engine.prepare()
    }

    func clean(
        _ text: String,
        modelID: String?,
        language: String?,
        primedLanguages: [String],
        removeFillers: Bool,
        removeFalseStarts: Bool,
        protectedTerms: [String],
        formatting: CleanupV3FormattingPermissions = CleanupV3FormattingPermissions()
    ) -> String? {
        guard !AppTerminationGate.isTerminating else { return nil }
        guard removeFillers || removeFalseStarts else { return nil }
        guard Self.isEnglishEligible(
            text: text,
            language: language,
            primedLanguages: primedLanguages
        ) else {
            return nil
        }

        let asr = CleanupV3Asr.fromResonantModelID(modelID)
        return engine.cleanSync(
            text,
            asr: asr,
            removeFillers: removeFillers,
            removeFalseStarts: removeFalseStarts,
            protectedTerms: protectedTerms,
            formatting: formatting
        )
    }

    private static func containsNonLatinScript(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if CleanupV3Atoms.cjk(scalar) {
                return true
            }
            let u = scalar.value
            if (0x0370...0x03FF).contains(u)       // Greek
                || (0x0400...0x052F).contains(u)   // Cyrillic
                || (0x0590...0x05FF).contains(u)   // Hebrew
                || (0x0600...0x06FF).contains(u)   // Arabic
                || (0x0900...0x097F).contains(u)   // Devanagari
                || (0x0E00...0x0E7F).contains(u)   // Thai
                || (0x1100...0x11FF).contains(u)   // Hangul Jamo
                || (0x3040...0x30FF).contains(u)   // Hiragana / Katakana
                || (0xAC00...0xD7AF).contains(u)   // Hangul Syllables
            {
                return true
            }
        }
        return false
    }
}
