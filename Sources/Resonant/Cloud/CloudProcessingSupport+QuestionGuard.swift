import Foundation

extension CloudProcessingSupport {
    static func isQuestionLike(_ text: String) -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        if normalized.hasSuffix("?") || normalized.hasPrefix("¿") { return true }
        if normalized.range(of: #"[.!]$"#, options: .regularExpression) != nil { return false }
        // Match WH-words plus STT/contraction variants ("whats", "what's").
        // Apostrophe stripped via a non-raw pattern so `\u{2019}` resolves.
        let questionPattern = "^(?:whos|whats|whens|wheres|whys|hows|who|what|when|where|why|how)[\u{2019}'s]*\\b"
        if normalized.range(of: questionPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if normalized.range(
            of: #"^(?:can|could|should|would|will|is|are|am|was|were|have|has|had)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        if normalized.range(of: #"^do\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return QuestionInference.isQuestion(normalized)
        }
        if normalized.range(of: #"^does\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            let tokens = QuestionInference.questionTokens(in: normalized)
            return tokens.count >= 3 || (tokens.count == 2 && tokens[1].value != "it")
        }
        if normalized.range(of: #"^did\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return !QuestionInference.isNarrativeDidStatement(normalized)
                && QuestionInference.questionTokens(in: normalized).count >= 2
        }
        // Unambiguous non-English interrogative openers for unpunctuated ASR
        // (Spanish, French, German). Avoids bare conjunctions like German "wenn"
        // or unaccented Spanish "como"/"cuando"/"donde".
        return normalized.range(
            of: #"^(?:cuál(?:es)?|qué|quién(?:es)?|dónde|cuándo|cómo|por\s+qué|cuánt[oa]s?|cual(?:es)?\s+(?:es|son|fue|fueron|era|eran|ser[áa])|est-ce\s+qu[e']|pourquoi|combien|quel(?:le)?s?\s+(?:est|sont|était|étaient)|comment\s+(?:est|sont|faire|puis|peut|peux|avez|as)|warum|wieso|weshalb|woher|wohin|wie\s+(?:viel|viele|lange|spät|alt|weit|geht|kann|können|ist|sind)|was\s+(?:ist|sind|war|waren|kann|können|soll|sollen|hat|haben|wird|werden)|wer\s+(?:ist|sind|war|hat|kann)|wo\s+(?:ist|sind|war|kann)|wann\s+(?:ist|sind|war|kommt|findet|beginnt|startet)|können\s+sie|kannst\s+du|hast\s+du|haben\s+sie)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    static func containsAmbiguousBareDoQuestionCandidate(_ text: String) -> Bool {
        QuestionInference.semanticSentences(in: text).contains { sentence in
            let body = sentence.replacingOccurrences(
                of: leadingSpeakerFillerPattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            return QuestionInference.isAmbiguousBareDoQuestionCandidate(body)
        }
    }

    /// Protects ambiguous bare-`do` noun-subject openers ("Do the tests still pass...",
    /// "Do these changes require approval") from having their leading `Do` silently
    /// dropped into a declarative assertion during AI cleanup, while allowing cleanup
    /// that keeps the leading `Do` (imperatives like "Do the latest sync.") or turns
    /// the sentence into an explicit question.
    static func preservesAmbiguousBareDoCandidates(
        in originalSentences: [String],
        resultSentences: [String]
    ) -> Bool {
        let bareDoCandidates: [(tokenList: [String], content: Set<String>)] = originalSentences.compactMap { working in
            let body = working.replacingOccurrences(
                of: leadingSpeakerFillerPattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            guard !isQuestionLike(body),
                  !QuestionInference.isQuestion(body),
                  QuestionInference.isAmbiguousBareDoQuestionCandidate(body)
            else { return nil }
            let tokenList = normalizeTokens(body)
            return (tokenList, uniqueTokenSet(tokenList.filter(isContentToken)))
        }
        guard !bareDoCandidates.isEmpty else { return true }

        var mergedResTokens: Set<String> = []
        var mergedResContent: Set<String> = []
        for sentence in resultSentences {
            let body = sentence.replacingOccurrences(
                of: leadingSpeakerFillerPattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            let tokens = normalizeTokens(body)
            guard tokens.first == "do" || isQuestionLike(body) || QuestionInference.isQuestion(body) else {
                continue
            }
            mergedResTokens.formUnion(tokens)
            mergedResContent.formUnion(tokens.filter(isContentToken))
        }

        for candidate in bareDoCandidates {
            let source = candidate.content.isEmpty ? uniqueTokenSet(candidate.tokenList) : candidate.content
            let target = candidate.content.isEmpty ? mergedResTokens : mergedResContent
            let coverage = fuzzyTokenCoverage(
                source: source,
                target: target,
                targetAllTokens: mergedResTokens,
                sourceTokenList: candidate.tokenList
            )
            if coverage < 0.60 {
                return false
            }
        }
        return true
    }
}
