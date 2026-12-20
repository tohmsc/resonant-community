import AppKit
import Foundation
import NaturalLanguage

/// Serializes access to `NSSpellChecker.shared` for the text-repair passes and
/// remembers its answers.
///
/// Each `checkSpelling` call is a round trip to the system spell server, and
/// the repair passes ask about the same everyday words on every dictation —
/// on a replay of real transcripts those round trips were about 80% of local
/// post-processing time. A word's answer only changes when the user edits
/// their system dictionary or spelling languages, so answers are kept for a
/// short while and then asked again.
enum SpellCheckSerialization {
    static let lock = NSLock()

    private struct Key: Hashable {
        let word: String
        /// nil is the unscoped check, where macOS identifies the language.
        let language: String?
    }

    /// How long an answer is trusted before the spell server is asked again.
    static let answerLifetime: TimeInterval = 600
    static let maximumAnswerCount = 20_000

    /// The longest string the spell server is asked about. macOS reports any
    /// string of 73 or more letters as correctly spelled (verified for en, de,
    /// fr and es), so a whole sentence with its spaces lost "spell-checks" and
    /// the repair passes fused fluent speech into one token. The longest real
    /// compounds people dictate, German ones included, stay under 45 letters,
    /// so anything longer is answered "not a word" without asking.
    static let maximumCheckableWordLength = 48

    /// Whether `word` is too long for the spell server's answer to mean
    /// anything. For callers that talk to `NSSpellChecker` directly.
    static func exceedsCheckableLength(_ word: String) -> Bool {
        word.count > maximumCheckableWordLength
    }

    // Guarded by `lock`.
    nonisolated(unsafe) private static var answers: [Key: Bool] = [:]
    nonisolated(unsafe) private static var answersStartedAt = ProcessInfo.processInfo.systemUptime
    nonisolated(unsafe) private static var languageRecognizer: NLLanguageRecognizer?
    nonisolated(unsafe) private static var hasScheduledPrewarm = false

    /// Warms `NSSpellChecker.shared` off the dictation path so first-dictation spell checks skip ~200 ms XPC startup.
    static func prewarm() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !hasScheduledPrewarm else { return false }
            hasScheduledPrewarm = true
            return true
        }
        guard shouldStart else { return }
        Task.detached(priority: .utility) { _ = isSpelledCorrectly("hello", language: "en") }
    }

    /// Whether `word` is spelled correctly in `language`, or in whichever
    /// language macOS identifies when `language` is nil. The same two
    /// `checkSpelling` calls the repair passes made directly before.
    static func isSpelledCorrectly(_ word: String, language: String? = nil) -> Bool {
        // Fail closed past the bound: the spell server fails open there.
        guard !exceedsCheckableLength(word) else { return false }
        return lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if now - answersStartedAt > answerLifetime || answers.count >= maximumAnswerCount {
                answers.removeAll(keepingCapacity: true)
                answersStartedAt = now
            }
            let key = Key(word: word, language: language)
            if let answer = answers[key] { return answer }

            let misspelled: NSRange
            if let language {
                misspelled = NSSpellChecker.shared.checkSpelling(
                    of: word, startingAt: 0, language: language, wrap: false,
                    inSpellDocumentWithTag: 0, wordCount: nil
                )
            } else {
                misspelled = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0)
            }
            let answer = misspelled.location == NSNotFound
            answers[key] = answer
            return answer
        }
    }

    /// The dominant language of `text` and its confidence. One recognizer is
    /// reused: creating one loads its model, which cost more than the
    /// recognition itself.
    static func dominantLanguage(of text: String) -> (language: NLLanguage, confidence: Double)? {
        lock.withLock {
            let recognizer: NLLanguageRecognizer
            if let existing = languageRecognizer {
                recognizer = existing
                recognizer.reset()
            } else {
                recognizer = NLLanguageRecognizer()
                languageRecognizer = recognizer
            }
            recognizer.processString(text)
            guard let language = recognizer.dominantLanguage else { return nil }
            return (language, recognizer.languageHypotheses(withMaximum: 1)[language] ?? 0)
        }
    }

    /// Forgets every remembered answer. For tests.
    static func resetRememberedAnswers() {
        lock.withLock {
            answers.removeAll()
            answersStartedAt = ProcessInfo.processInfo.systemUptime
        }
    }
}
