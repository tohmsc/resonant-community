import Foundation

/// Pure text adjustment policy for consecutive dictation insertions.
///
/// The policy intentionally only trusts surrounding cursor text for spacing and
/// lowercasing when it can be tied to the previous delivery target. This keeps
/// AX readback quirks in rich text editors from changing unrelated text.
struct SmartInsertionSpacing {
    struct Target: Equatable, Hashable {
        private let bundleID: String
        private let windowTitle: String
        private let browserURL: String

        init(bundleID: String?, windowTitle: String?, browserURL: String?) {
            self.bundleID = bundleID ?? ""
            self.windowTitle = windowTitle ?? ""
            self.browserURL = browserURL ?? ""
        }
    }

    struct LastDelivery: Equatable {
        let deliveredText: String
        let target: Target
    }

    struct CursorContext: Equatable {
        let textBeforeCursor: String?
        let continuesFromLastDelivery: Bool
        /// The previous delivery reads as a finished sentence that was left
        /// without its period (chat brevity or a learned omission), so a
        /// follow-up that isn't a clear continuation starts a new sentence.
        let lastDeliveryEndedSentenceWithoutPeriod: Bool

        init(
            textBeforeCursor: String?,
            continuesFromLastDelivery: Bool,
            lastDeliveryEndedSentenceWithoutPeriod: Bool = false
        ) {
            self.textBeforeCursor = textBeforeCursor
            self.continuesFromLastDelivery = continuesFromLastDelivery
            self.lastDeliveryEndedSentenceWithoutPeriod = continuesFromLastDelivery
                && lastDeliveryEndedSentenceWithoutPeriod
        }
    }

    static func cursorContext(
        textBeforeCursor: String?,
        lastDelivery: LastDelivery?,
        target: Target,
        autoPunctuationEnabled: Bool
    ) -> CursorContext {
        CursorContext(
            textBeforeCursor: textBeforeCursor,
            continuesFromLastDelivery: continuesFromLastDelivery(
                textBeforeCursor: textBeforeCursor,
                lastDelivery: lastDelivery,
                target: target
            ),
            lastDeliveryEndedSentenceWithoutPeriod: autoPunctuationEnabled
                && lastDelivery.map { endsSentenceWithoutPeriod($0.deliveredText) } == true
        )
    }

    /// Short fragments ("Hi Sarah") are too often greetings or lead-ins to
    /// treat a missing period as a sentence end.
    private static let minimumWordsForImpliedSentenceEnd = 3

    static func endsSentenceWithoutPeriod(_ deliveredText: String) -> Bool {
        let wordCount = deliveredText.split(whereSeparator: \.isWhitespace).count
        guard wordCount >= minimumWordsForImpliedSentenceEnd else { return false }
        return TextFormatter.ordinaryTrailingPeriodState(in: deliveredText) == .absent
    }

    static func continuesFromLastDelivery(
        textBeforeCursor: String?,
        lastDelivery: LastDelivery?,
        target: Target
    ) -> Bool {
        guard let textBeforeCursor,
              let lastDelivery,
              lastDelivery.target == target,
              !lastDelivery.deliveredText.isEmpty else {
            return false
        }

        return textBeforeCursor.hasSuffix(lastDelivery.deliveredText)
    }

    static func adjustedText(
        _ text: String,
        context: CursorContext
    ) -> String {
        guard !text.isEmpty else { return text }

        let immediatePrecedingChar = immediateInsertionContextCharacter(in: context.textBeforeCursor)
        let sentenceContextChar = sentenceContextCharacter(in: context.textBeforeCursor)
        let hasAnyContext = immediatePrecedingChar != nil || sentenceContextChar != nil

        var result = text
        // Capitalize-at-field-start is safe even without continuation signal.
        if !hasAnyContext {
            result = adjustingFirstLetter(in: result, transform: { String($0).uppercased() })
            return result
        }

        guard context.continuesFromLastDelivery else {
            return result
        }

        let cursorFollowsText = immediatePrecedingChar.map { !$0.isWhitespace && !$0.isNewline } ?? false
        var separator = cursorFollowsText ? " " : ""

        if shouldCapitalizeLeadingLetter(after: sentenceContextChar) {
            result = adjustingFirstLetter(in: result, transform: { String($0).uppercased() })
        } else if shouldLowercaseLeadingLetter(after: sentenceContextChar) {
            if canLowercaseLeadingWord(of: result) {
                result = adjustingFirstLetter(in: result, transform: { String($0).lowercased() })
            }
        } else if let previousWord = trailingWord(in: context.textBeforeCursor) {
            switch wordBoundaryJoin(
                previousWord: previousWord,
                nextText: result,
                lastDeliveryEndedSentenceWithoutPeriod: context.lastDeliveryEndedSentenceWithoutPeriod,
                cursorFollowsText: cursorFollowsText
            ) {
            case .continueSentence:
                if let nextWord = leadingWord(in: result),
                   safelyLowercasedSentenceWords.contains(nextWord.lowercased()),
                   canLowercaseLeadingWord(of: result) {
                    result = adjustingFirstLetter(in: result, transform: { String($0).lowercased() })
                }
            case .startSentence:
                separator = ". "
                result = adjustingFirstLetter(in: result, transform: { String($0).uppercased() })
            case .unchanged:
                break
            }
        }

        return separator + result
    }

    private enum WordBoundaryJoin {
        case continueSentence
        case startSentence
        case unchanged
    }

    /// Decides how dictation joins prior text that ends in a bare word.
    /// Clear continuations win; otherwise a period is restored only when the
    /// previous delivery was a finished sentence that lost its period and the
    /// caret sits directly after it, so no existing text needs rewriting.
    private static func wordBoundaryJoin(
        previousWord: String,
        nextText: String,
        lastDeliveryEndedSentenceWithoutPeriod: Bool,
        cursorFollowsText: Bool
    ) -> WordBoundaryJoin {
        guard let nextWord = leadingWord(in: nextText) else { return .unchanged }

        if continuationLeadWords.contains(nextWord.lowercased())
            || TextFormatter.isContinuationWord(previousWord) {
            return .continueSentence
        }
        if lastDeliveryEndedSentenceWithoutPeriod, cursorFollowsText {
            return .startSentence
        }
        return .unchanged
    }

    /// Words that, right after an unpunctuated word, almost always continue
    /// the sentence rather than open a new one.
    private static let continuationLeadWords: Set<String> = [
        "and", "but", "or", "nor", "because", "which", "whereas", "including",
    ]

    /// Function words whose leading capital comes only from ASR sentence
    /// casing. Anything else (names, months, product terms) keeps its case.
    private static let safelyLowercasedSentenceWords: Set<String> = continuationLeadWords.union([
        "a", "an", "the", "this", "that", "these", "those", "my", "your",
        "his", "her", "its", "our", "their", "some", "any", "every", "each", "all",
        "we", "you", "they", "he", "she", "it", "me", "us", "them", "him",
        "to", "for", "in", "on", "at", "by", "with", "from", "of", "about",
        "into", "over", "under", "between", "through", "during", "before",
        "after", "without", "within", "so", "yet", "since", "while", "although",
        "though", "if", "unless", "until", "whether", "who", "whom", "whose",
        "when", "where", "how", "then", "than", "there", "here", "also", "just",
        "not", "now",
    ])

    /// The word at the start of `text`, or nil when it opens with punctuation.
    private static func leadingWord(in text: String) -> String? {
        let trimmed = text.drop(while: \.isWhitespace)
        guard let first = trimmed.first, first.isLetter || first.isNumber else { return nil }
        let word = trimmed.prefix(while: { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" })
        return String(word)
    }

    private static func trailingWord(in textBeforeCursor: String?) -> String? {
        guard let textBeforeCursor else { return nil }
        let trimmed = textBeforeCursor.reversed().drop(while: {
            $0.isWhitespace || isInsertionContextIgnorable($0)
        })
        guard let last = trimmed.first, last.isLetter || last.isNumber else { return nil }
        let word = trimmed.prefix(while: { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" })
        return String(word.reversed())
    }

    /// Keeps "I", contractions of it, and acronyms ("CEO") intact.
    private static func canLowercaseLeadingWord(of text: String) -> Bool {
        guard let word = leadingWord(in: text) else { return true }
        if word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’") {
            return false
        }
        return word.filter(\.isUppercase).count <= 1
    }

    private static func immediateInsertionContextCharacter(in textBeforeCursor: String?) -> Character? {
        guard let textBeforeCursor else { return nil }

        for character in textBeforeCursor.reversed() {
            if isInsertionContextIgnorable(character) {
                continue
            }
            return character
        }

        return nil
    }

    private static func sentenceContextCharacter(in textBeforeCursor: String?) -> Character? {
        guard let textBeforeCursor else { return nil }

        for character in textBeforeCursor.reversed() {
            if isInsertionContextIgnorable(character) {
                continue
            }
            if character.isNewline {
                return nil
            }
            if character.isWhitespace {
                continue
            }
            if isTrailingSentenceCloser(character) {
                continue
            }
            return character
        }

        return nil
    }

    private static func isInsertionContextIgnorable(_ character: Character) -> Bool {
        !character.isWhitespace
            && !character.isNewline
            && !character.unicodeScalars.isEmpty
            && character.unicodeScalars.allSatisfy(isInsertionContextIgnorableScalar(_:))
    }

    private static func isInsertionContextIgnorableScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD,
             0x061C,
             0x180E,
             0x200B...0x200F,
             0x202A...0x202E,
             0x2060...0x2064,
             0x2066...0x206F,
             0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func shouldCapitalizeLeadingLetter(after sentenceContextChar: Character?) -> Bool {
        guard let sentenceContextChar else { return true }
        return isSentenceBoundary(sentenceContextChar)
    }

    private static func shouldLowercaseLeadingLetter(after sentenceContextChar: Character?) -> Bool {
        guard let sentenceContextChar else { return false }
        return ",;:".contains(sentenceContextChar)
    }

    private static func isSentenceBoundary(_ character: Character) -> Bool {
        ".!?…".contains(character)
    }

    private static func isTrailingSentenceCloser(_ character: Character) -> Bool {
        "\"'”’)]}".contains(character)
    }

    private static func adjustingFirstLetter(
        in text: String,
        transform: (Character) -> String
    ) -> String {
        guard let index = text.firstIndex(where: \.isLetter) else { return text }

        let letter = text[index]
        let replacement = transform(letter)
        guard replacement != String(letter) else { return text }

        var result = text
        result.replaceSubrange(index...index, with: replacement)
        return result
    }
}
