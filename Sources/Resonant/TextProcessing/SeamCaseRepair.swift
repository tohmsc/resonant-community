import Foundation

/// Repairs the marks a decode-window seam leaves in long dictations: the
/// recognizer starts every window with a capital, so a sentence cut mid-way
/// reads "from From two companies", "and also Also now run", "clients
/// Usually has", or "use inter font Remove the client covers". A common
/// English word capitalized right after an unpunctuated lowercase word is
/// the evidence; nothing else is touched.
///
/// - A repeated phrase ("how we How we") loses its capitalized copy.
/// - After a word that can't end a sentence ("and The flow", "you have So
///   much") the capital is dropped.
/// - Before a clear sentence opener ("software You can say", "font Remove
///   the") the missing period is added.
/// - Otherwise the capital is dropped.
///
/// Pause length can't decide between the last two: real dictations pause
/// 7 s mid-sentence and 2 s between sentences (see `PauseSegmenter`).
/// Names and title-case runs ("the Do More section", "Speed Invest") are
/// left alone because only a closed list of common words qualifies and a
/// capitalized follower vetoes the change.
enum SeamCaseRepair {

    static func repair(_ text: String, language: String? = nil) -> String {
        if let language, !language.lowercased().hasPrefix("en") {
            return text
        }
        var result = removingCapitalizedRepeats(in: text)
        result = repairingStrayCapitals(in: result)
        return result
    }

    // MARK: - Repeats

    /// "from From", "how we How we", "and also Also": a lowercase phrase of
    /// one to three words immediately repeated with a capital.
    private static func removingCapitalizedRepeats(in text: String) -> String {
        var result = text
        for match in repeatPattern.matches(
            in: result, range: NSRange(result.startIndex..., in: result)
        ).reversed() {
            guard let firstRange = Range(match.range(at: 1), in: result),
                  let repeatRange = Range(match.range(at: 2), in: result)
            else { continue }
            let first = result[firstRange]
            let repeated = result[repeatRange]
            guard first != repeated,
                  first.lowercased() == repeated.lowercased(),
                  first.first?.isLowercase == true,
                  repeated.first?.isUppercase == true,
                  let leadingWord = first.split(separator: " ").first,
                  commonWords.contains(leadingWord.lowercased())
            else { continue }
            result.removeSubrange(firstRange.upperBound..<repeatRange.upperBound)
        }
        return result
    }

    // MARK: - Stray capitals

    private static func repairingStrayCapitals(in text: String) -> String {
        var result = text
        for match in strayCapitalPattern.matches(
            in: result, range: NSRange(result.startIndex..., in: result)
        ).reversed() {
            guard let previousRange = Range(match.range(at: 1), in: result),
                  let capitalRange = Range(match.range(at: 2), in: result)
            else { continue }
            let previous = result[previousRange].lowercased()
            let capital = String(result[capitalRange])
            let lowered = capital.lowercased()
            // A lone "A" is as often a label ("from A to B") as a stray.
            guard commonWords.contains(lowered),
                  !alwaysCapitalized.contains(lowered),
                  lowered != "a",
                  !sentenceLooksGerman(around: capitalRange, in: result)
            else { continue }

            // A capitalized follower makes this a title or name ("the Do
            // More section").
            if let next = word(after: capitalRange.upperBound, in: result),
               next.first?.isUppercase == true {
                continue
            }

            if !unfinishedWords.contains(previous), sentenceOpeners.contains(lowered) {
                result.insert(".", at: previousRange.upperBound)
            } else {
                result.replaceSubrange(capitalRange, with: lowered)
            }
        }
        return result
    }

    /// Mixed-language dictations capitalize German nouns mid-sentence ("für
    /// die Update"); any German function word in the sentence opts it out.
    private static func sentenceLooksGerman(around range: Range<String.Index>, in text: String) -> Bool {
        let start = text[..<range.lowerBound].lastIndex { ".!?\n".contains($0) }
            .map { text.index(after: $0) } ?? text.startIndex
        let end = text[range.upperBound...].firstIndex { ".!?\n".contains($0) } ?? text.endIndex
        return text[start..<end]
            .split { !$0.isLetter }
            .contains { germanFunctionWords.contains($0.lowercased()) }
    }

    private static func word(after index: String.Index, in text: String) -> Substring? {
        text[index...]
            .drop { $0 == " " }
            .prefix { $0.isLetter || $0 == "'" || $0 == "’" }
            .nilIfEmpty
    }

    // MARK: - Word sets

    /// Words that never start a proper noun on their own in dictation.
    private static let commonWords: Set<String> = sentenceOpeners.union([
        "a", "an", "the", "and", "or", "but", "so", "also", "like", "from",
        "can", "could", "would", "should", "do",
        "on", "in", "at", "to", "of", "for", "with", "about", "into", "by",
        "as", "if", "then", "than", "that", "which", "who", "whom", "whose",
        "is", "was", "are", "were", "be", "been", "being", "am", "has", "have",
        "had", "does", "did", "very", "really", "just", "usually", "actually",
        "maybe", "probably", "always", "never", "still", "already", "even",
        "only", "too", "yeah", "yes", "okay", "oh", "not", "all", "some",
        "any", "more", "most", "much", "many", "our", "your", "their", "my",
        "his", "her", "its", "now", "here", "there", "where", "when", "why",
        "how", "what", "because", "since", "while", "though", "although",
        "know", "think", "mean", "need", "want", "number",
    ])

    /// Words that read as the start of a new sentence when the recognizer
    /// capitalized them without a period: subjects and imperatives. Words
    /// that double as names or products ("Will", "Go", "Make") are left out,
    /// as are modals, which mostly continue the clause ("it Can be fully").
    private static let sentenceOpeners: Set<String> = [
        "i", "i'm", "i've", "i'll", "i'd", "you", "we", "they", "he", "she",
        "it", "it's", "this", "these", "those", "there's", "let's", "please",
        "add", "remove", "use", "change", "put", "move", "delete", "send",
        "create", "update", "include", "keep", "try", "check", "take", "give",
        "show", "write", "tell", "ask", "look", "find", "fix", "yeah", "yes",
        "okay",
    ]

    /// "I" and its contractions keep their capital wherever they land.
    private static let alwaysCapitalized: Set<String> = [
        "i", "i'm", "i've", "i'll", "i'd",
    ]

    /// Words a sentence can't end on, so the capital after them is a stray.
    private static let unfinishedWords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "my", "your",
        "his", "her", "its", "our", "their", "some", "any", "no", "every",
        "is", "are", "was", "were", "be", "been", "being", "am",
        "have", "has", "had", "do", "does", "did", "will", "would", "shall",
        "should", "can", "could", "may", "might", "must", "and", "but", "or",
        "nor", "so", "yet", "because", "since", "while", "to", "for", "in",
        "on", "at", "by", "with", "from", "of", "about", "into", "over",
        "under", "between", "through", "during", "before", "after",
        "without", "within", "very", "really", "quite", "not", "how", "what",
        "where", "when", "why", "which", "who", "if", "than", "as", "like",
        "then", "normally", "gonna", "get", "realized", "looks",
        // A filler is deleted later; a period after it would be stranded.
        "um", "uh", "er", "ah", "hmm",
        "prove", "know", "think", "say", "said", "mean", "want", "need",
    ]

    /// German words that never appear in English dictation.
    private static let germanFunctionWords: Set<String> = [
        "der", "das", "und", "ist", "nicht", "ich", "wir", "für", "mit",
        "ein", "eine", "einen", "dass", "auch", "sind", "haben", "wie", "dem",
        "den", "sehr", "aber", "oder", "bitte", "danke", "vielen", "habe",
    ]

    // MARK: - Patterns

    /// A lowercase phrase of one to three words, then the same phrase again.
    private static let repeatPattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}'’])(\p{Ll}[\p{L}'’]*(?: [\p{L}'’]+){0,2}) ((?i:\1))(?![\p{L}'’])"#,
        options: []
    )

    /// A lowercase word with no trailing punctuation, then a capitalized word.
    private static let strayCapitalPattern = try! NSRegularExpression(
        pattern: #"(?<![\p{L}'’.-])(\p{Ll}[\p{L}'’]*) (\p{Lu}\p{Ll}*(?:['’]\p{Ll}+)?)(?![\p{L}'’])"#,
        options: []
    )
}

private extension Substring {
    var nilIfEmpty: Substring? { isEmpty ? nil : self }
}
