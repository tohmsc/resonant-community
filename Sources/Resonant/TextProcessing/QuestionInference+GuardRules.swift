import Foundation

extension QuestionInference {
    static let bareDoSubjectPronouns: Set<String> = ["i", "you", "we", "they"]
    private static let bareDoNonSubjectFollowers: Set<String> = [
        "not", "it", "me", "us", "him", "her", "them",
        "myself", "yourself", "yourselves", "ourselves", "themselves", "himself", "herself", "so",
    ]
    private static let didEllipticalNarrativeObjects: Set<String> = ["it", "this", "that"]
    /// Continuations after "Did it/that/this" or "Which does/did it" that indicate a
    /// completed action or relative clause regardless of sentence length.
    private static let didItAlwaysNarrativeContinuations: Set<String> = [
        "yesterday", "today", "tonight", "tomorrow", "earlier", "before", "after",
        "last", "this", "that", "next",
        "myself", "yourself", "ourselves", "themselves", "himself", "herself",
        "on", "in", "at", "by", "for", "with", "from", "to", "about", "around", "through",
        "over", "under", "into", "offline", "manually", "automatically",
    ]
    /// Adverbs that indicate a completed action when terminal ("Did it already."),
    /// while still allowing a following verb ("Did it already finish?", "Did it just crash?").
    private static let didItTerminalNarrativeContinuations: Set<String> = [
        "already", "again", "now", "then", "once", "twice",
        "well", "fast", "fine", "right", "just", "too",
        "here", "there", "all", "both", "solo", "alone",
    ]
    private static let choiceClauseNonOptionOpeners: Set<String> = [
        "or", "especially", "particularly", "mostly", "mainly", "usually", "typically", "often",
        "for", "with", "in", "on", "to", "at", "from", "by", "as", "like", "because", "since",
        "although", "though", "while", "when", "where", "if", "unless", "even", "whether",
        "such", "including", "not", "without",
    ]
    private static let invertedWhichShortCopulas: Set<String> = [
        "is", "are", "was", "were", "am", "isn't", "aren't", "wasn't", "weren't",
    ]
    /// Disallowed auxiliaries per personal-pronoun subject in bare `which + aux + subject`
    /// questions. Unlisted tokens (adjectives, verbs, determiners, nouns) fail closed so
    /// paused sentential relative clauses ("Which is proprietary to them.") stay statements.
    private static let invertedWhichDisallowedAuxiliaries: [String: Set<String>] = [
        "i": ["is", "isn't", "are", "aren't", "were", "weren't", "has", "hasn't", "does", "doesn't"],
        "you": ["am", "is", "was", "isn't", "wasn't", "has", "hasn't", "does", "doesn't"],
        "we": ["am", "is", "was", "isn't", "wasn't", "has", "hasn't", "does", "doesn't"],
        "they": ["am", "is", "was", "isn't", "wasn't", "has", "hasn't", "does", "doesn't"],
        "he": ["am", "are", "aren't", "were", "weren't", "do", "don't", "have", "haven't"],
        "she": ["am", "are", "aren't", "were", "weren't", "do", "don't", "have", "haven't"],
        "it": ["am", "are", "aren't", "were", "weren't", "do", "have", "has", "had"],
    ]

    /// True when a sentence opens with bare `do` plus a noun-phrase or plural-noun subject
    /// ("Do the tests still pass...", "Do customers need approval"). Punctuation inference
    /// fails closed because imperatives share the shape, while cleanup guards use this to
    /// block silently dropping the leading `Do` into an assertion.
    static func isAmbiguousBareDoQuestionCandidate(_ sentence: String) -> Bool {
        let tokens = questionTokens(in: sentenceBody(sentence))
        guard tokens.count >= 3, tokens[0].value == "do" else { return false }
        let second = tokens[1].value
        return !bareDoSubjectPronouns.contains(second)
            && !bareDoNonSubjectFollowers.contains(second)
    }

    static func isNarrativeDidStatement(_ sentence: String) -> Bool {
        let tokens = questionTokens(in: sentenceBody(sentence))
        guard tokens.count >= 2, tokens[0].value == "did" else { return false }
        return isNarrativeDidTokens(tokens)
    }

    private static func isNarrativeDidTokens(_ tokens: [Token]) -> Bool {
        guard tokens[0].value == "did",
              didEllipticalNarrativeObjects.contains(tokens[1].value)
        else { return false }
        if tokens.count < 3 { return true }
        let third = tokens[2].value
        if didItAlwaysNarrativeContinuations.contains(third) { return true }
        return tokens.count == 3
            && (didItTerminalNarrativeContinuations.contains(third) || third.hasSuffix("ly"))
    }

    static func isNonBareDoQuestion(_ tokens: [Token]) -> Bool {
        let first = tokens[0].value
        let second = tokens[1]
        if second.value == "it", tokens.count < 3 { return false }
        return !isNarrativeDidTokens(tokens)
            && hasSubjectEvidence(second, tokenCount: tokens.count, auxiliary: first)
    }

    private static func hasExplicitChoiceTail(in body: String) -> Bool {
        guard let commaIndex = body.lastIndex(of: ",") else { return false }
        let tail = body[body.index(after: commaIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tailTokens = questionTokens(in: tail).map(\.value)
        guard tailTokens.count >= 3,
              tailTokens.count <= 9,
              let first = tailTokens.first,
              !choiceClauseNonOptionOpeners.contains(first),
              let orIndex = tailTokens.firstIndex(of: "or")
        else { return false }
        let leftCount = orIndex
        let rightCount = tailTokens.count - orIndex - 1
        return leftCount >= 1 && leftCount <= 4 && rightCount >= 1 && rightCount <= 4
    }

    static func isInvertedWhichQuestion(
        body: String,
        tokens: [Token],
        auxiliary: String
    ) -> Bool {
        if hasExplicitChoiceTail(in: body) {
            return true
        }
        let subject = tokens[2].value
        guard let disallowed = invertedWhichDisallowedAuxiliaries[subject],
              !disallowed.contains(auxiliary)
        else { return false }
        let isLongEnough = tokens.count >= 4 || invertedWhichShortCopulas.contains(auxiliary)
        let isNarrativeWhichIt = subject == "it"
            && (auxiliary == "does" || auxiliary == "did")
            && tokens.count >= 4
            && (didItAlwaysNarrativeContinuations.contains(tokens[3].value)
                || (tokens.count == 4
                    && (didItTerminalNarrativeContinuations.contains(tokens[3].value)
                        || tokens[3].value.hasSuffix("ly"))))
        return isLongEnough && !isNarrativeWhichIt
    }
}
