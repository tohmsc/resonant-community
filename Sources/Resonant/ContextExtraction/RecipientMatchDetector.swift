import Foundation

/// Decides whether a delivered dictation carries the open conversation's
/// recipient where what was heard did not: the moment worth a
/// "Matched <Name>" whisper.
enum RecipientMatchDetector {
    /// Below this the pane's recipient is a guess, and a guess is not worth
    /// telling anyone about.
    static let minimumConfidence = 0.9
    static let minimumNameLength = 2

    /// The recipient's first name, when the final text has it as a whole
    /// word and the raw transcript did not. Nil otherwise.
    static func repairedName(
        rawTranscript: String,
        finalText: String,
        recipient: ActiveRecipientContext?
    ) -> String? {
        guard let recipient, recipient.confidence >= minimumConfidence else { return nil }
        let name = recipient.firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= minimumNameLength else { return nil }
        guard containsWord(name, in: finalText), !containsWord(name, in: rawTranscript) else {
            return nil
        }
        return name
    }

    /// Whole-word, case- and diacritic-insensitive: "Ana" is not in "banana".
    static func containsWord(_ word: String, in text: String) -> Bool {
        let needle = fold(word)
        guard !needle.isEmpty else { return false }
        return text
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .contains { fold($0) == needle }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
