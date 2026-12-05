import Foundation
import NaturalLanguage

/// Removes filler words and false starts from ASR output.
struct FillerRemover {

    // Words to strip (case-insensitive, whole-word match)
    private static let fillers: Set<String> = [
        "um", "uh", "er", "ah", "hmm", "hm", "mhm",
    ]
    private static let fillerRunRegex: NSRegularExpression = {
        let alternation = fillers
            .sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "|")
        // Hyphen guards: `\b` treats "-" as a boundary, so bare `\bhmm\b`
        // matches inside "Mm-hmm" and mangles it to "Mm-". Match one or more
        // consecutive fillers on the same line so multi-filler bursts
        // ("Uh um", "Um, uh") are cleaned atomically without order dependence.
        let token = #"(?:"# + alternation + #")(?![\w-])"#
        let pattern = #"(?<![\w-])"# + token + #"(?:[,\t ]+"# + token + #")*"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()
    // Function words that genuinely cannot end a clause before a comma.
    // Words that can serve as clause-ending pronouns, verb particles, or
    // VP-elliptical modals ("that", "this", "in", "on", "would", "can") are
    // excluded so commas like "If you are looking for that, um, check…" and
    // "He said he would, um, which surprised me." stay intact.
    private static let commaUnsafePrecedingWords: Set<String> = [
        "a", "an", "the", "of", "into", "onto", "every",
        "my", "your", "our", "their", "its",
        "and", "or", "but", "if", "whether", "because", "although", "while",
        "unless", "until",
    ]
    private static let scopingModifierPrepositions: Set<String> = [
        "in", "on", "at", "for", "of", "to", "with", "from", "by", "about",
        "under", "within", "across", "during", "regarding", "concerning",
    ]
    private static let repeatedRestartSubjectPronounStarts: Set<String> = [
        "i", "we", "you", "he", "she", "they",
        "i'm", "we're", "you're", "they're", "he's", "she's",
    ]
    private static let repeatedRestartDanglingPrepositions: Set<String> = [
        "in", "at", "on", "to", "for", "with", "of", "from", "into", "onto", "by", "about",
    ]
    private static let lowercaseContinuingAbbreviations: Set<String> = [
        "e.g", "i.e", "etc", "vs", "dr", "mr", "mrs", "ms", "st", "prof", "sr", "jr",
    ]
    private static let trailingPunctuationCharacters: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "…", ")", "]", "}", "\"", "”", "’",
    ]

    // False start patterns: "call at noon scratch that call at one" → "call at one"
    // Phrase-level corrections strip the abandoned wording before the signal only
    // when a substantive replacement follows the signal, and only within the
    // signal's own sentence so earlier completed sentences survive.
    // "I mean" is handled by applyInlineRepairs (precise 1-word swap) instead
    // of this aggressive prefix-strip to avoid eating valid uses like
    // "yeah I mean yes".
    //
    // Strong retraction cues explicitly cancel prior wording, so they may also
    // reach back across one same-line sentence boundary — pauses before a
    // correction routinely become periods ("Call Priya at noon. Scratch that
    // call her at one"). Weak connective cues are too ambiguous for that:
    // sentence-initial "Actually no, …" is usually a deliberate reply, not a
    // retraction, so they only repair within their own sentence.
    private static let strongCorrectionSignals = [
        "scratch that", "scratch this", "strike that", "scrap that",
        "never mind", "cancel that", "forget that",
    ]
    private static let weakCorrectionSignals = [
        "no actually", "no wait", "wait no", "sorry no",
        "actually no", "wait actually", "wait but actually", "but actually",
    ]
    private static let correctionSignals = strongCorrectionSignals + weakCorrectionSignals
    private static let correctionSignalRegex: NSRegularExpression = {
        let alternation = correctionSignals
            .sorted { $0.count > $1.count }
            .map { signal in
                signal.split(separator: " ")
                    .map { NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined(separator: #"\s+"#)
            }
            .joined(separator: "|")
        return try! NSRegularExpression(
            pattern: #"\b(?:"# + alternation + #")\b"#,
            options: [.caseInsensitive]
        )
    }()
    private static let sentenceBoundaryCharacters: Set<Character> = [".", "!", "?", "…", "\n"]
    private static let leadingTailJunk = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".,;:!?-–—"))
    private static let unsafeReplacementLeadingWords: Set<String> = [
        "actually", "although", "and", "because", "but", "however",
        "never", "no", "or", "so", "sorry", "then", "though", "wait",
    ]
    private static let repeatedRestartWeakWords: Set<String> = [
        "a", "an", "and", "are", "be", "been", "being", "but", "did",
        "do", "does", "for", "get", "got", "had", "has", "have", "i",
        "in", "is", "it", "new", "of", "on", "or", "so", "that", "the",
        "this", "to", "was", "we", "were", "with", "you",
    ]
    private static let repeatedRestartCoordinatorWords: Set<String> = [
        "and", "or", "but", "nor", "yet", "versus", "vs",
    ]
    private static let repeatedRestartUnsafePhraseStartWords: Set<String> = [
        "a", "an", "the",
        "and", "or", "but", "nor", "yet", "if", "then", "also", "so",
        "while", "when", "where", "because", "although", "though",
        "unless", "until", "since", "that", "which", "who",
    ]
    private static let repeatedRestartAbandonedForbiddenWords: Set<String> = [
        "and", "or", "but", "nor", "yet", "plus", "versus", "vs",
        "than", "while", "whereas", "when", "where", "if", "because",
        "although", "though", "after", "before", "until", "unless",
        "since", "so", "then",
        "should", "must", "will", "would", "can", "could", "may", "might", "shall",
    ]
    private static let repeatedRestartAbandonedForbiddenFirstWords: Set<String> = [
        "is", "was", "are", "were",
    ]
    private static let repeatedRestartAbandonedForbiddenLastWords: Set<String> = [
        "of", "at", "to", "in", "on", "for", "from", "with", "by", "into",
        "onto", "about", "over", "under", "through", "between", "against",
        "as", "than", "that",
        "is", "was", "are", "were", "be", "been", "being",
        "become", "becomes", "became",
        "equal", "equals", "equaled",
        "match", "matches", "matched",
        "beat", "beats",
        "exceed", "exceeds", "exceeded",
        "replace", "replaces", "replaced",
        "follow", "follows", "followed",
        "precede", "precedes", "preceded",
        "mirror", "mirrors", "mirrored",
        "resemble", "resembles", "resembled",
        "override", "overrides", "overrode",
        "outweigh", "outweighs",
        "compare", "compares", "compared",
        "differ", "differs", "differed",
    ]
    private static let repeatedRestartTrailingArticles: Set<String> = [
        "a", "an", "the",
    ]
    private static let enumeratorNumberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight",
        "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen",
        "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
        "forty", "fifty", "first", "second", "third", "fourth", "fifth",
        "sixth", "seventh", "eighth", "ninth", "tenth",
    ]
    private static let contrastiveWordPairs: Set<String> = [
        "left|right", "right|left", "top|bottom", "bottom|top",
        "start|end", "end|start", "open|close", "close|open",
        "in|out", "out|in", "up|down", "down|up",
        "high|low", "low|high", "small|large", "large|small",
        "short|long", "long|short", "old|new", "new|old",
        "before|after", "after|before", "public|private", "private|public",
        "local|remote", "remote|local", "client|server", "server|client",
        "light|dark", "dark|light", "true|false", "false|true",
        "on|off", "off|on", "yes|no", "no|yes",
        "a|b", "b|c", "x|y", "y|z", "here|there", "there|here",
    ]
    // Unambiguous discourse fillers/interjections that are never content words
    // swapped in a 1-word "X, I mean Y" or "X, no, Y" repair.
    private static let inlineRepairAlwaysUnsafeSourceWords: Set<String> = [
        "yeah", "yep", "yup", "nah", "nope", "actually", "honestly", "basically",
        "anyway", "alright", "hmm", "uh", "um", "so", "well", "really",
        "totally", "definitely", "obviously", "clearly", "apparently", "maybe",
        "perhaps", "please", "thanks", "hello", "hi",
    ]
    // Words that act as discourse starters ONLY when opening a sentence or
    // clause ("No, I mean the SVS", "Okay, I mean Dad is", "Oh, I mean wow"),
    // while remaining valid content words mid-clause ("Turn right, I mean left",
    // "Click okay, I mean cancel").
    private static let inlineRepairBoundaryUnsafeSourceWords: Set<String> = [
        "no", "yes", "okay", "ok", "right", "sure", "great", "fine", "true",
        "good", "cool", "nice", "look", "listen", "hey", "wait", "sorry",
        "like", "just", "mean", "oh", "boy", "man", "wow", "dude", "bro",
        "gosh", "jeez",
    ]
    // Closed-class replacement families: when both source and target belong to
    // the same closed class (e.g. "him, I mean her", "there, I mean here",
    // "yes, I mean no"), the swap is a canonical correction even though the
    // target word can also open a clause in other contexts.
    private static let inlineRepairSameClassFamilies: [Set<String>] = [
        ["a", "an", "the"],
        ["yes", "no"],
        ["here", "there"],
        ["this", "that"],
        ["these", "those"],
        ["i", "you", "he", "she", "it", "we", "they"],
        ["me", "you", "him", "her", "it", "us", "them"],
        ["my", "your", "his", "her", "its", "our", "their"],
        ["mine", "yours", "his", "hers", "its", "ours", "theirs"],
    ]
    private static let definitionalContinuationRejectLeadingWords: Set<String> = [
        "not", "never", "rather", "instead", "meaning", "especially", "specifically",
        "unless", "as", "if", "when", "whenever", "while", "whereas", "although",
        "though", "because", "since", "until", "where", "whether",
        "excluding", "including", "except", "beyond",
    ]
    private static let inlineRepairTemporalWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december",
        "today", "tomorrow", "yesterday", "tonight", "noon", "midnight",
        "morning", "afternoon", "evening", "night",
    ]
    // Clause-opening function words, pronouns, articles, and auxiliaries that
    // follow "I mean" or ", no," when starting a new thought or definition
    // rather than substituting a single content word.
    private static let inlineRepairUnsafeTargetWords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those",
        "i", "you", "he", "she", "it", "we", "they",
        "me", "him", "her", "us", "them",
        "my", "your", "his", "its", "our", "their",
        "how", "what", "when", "where", "who", "whom", "whose", "why", "which",
        "if", "whether", "yes", "no", "yeah", "yep", "nah", "nope", "not",
        "never", "just", "like", "there", "here", "all", "some", "any",
        "every", "both", "each", "maybe", "perhaps", "actually", "basically",
        "really", "so", "and", "or", "but", "because", "although", "though",
        "then", "still", "also", "well", "okay", "ok", "sorry", "wait",
        "do", "does", "did", "can", "could", "will", "would", "should",
        "shall", "may", "might", "must", "is", "are", "was", "were",
        "be", "been", "being", "have", "has", "had", "let",
    ]
    // Definitional prefixes before ", I mean …":
    // - "when I/we/you say/use/write/mention <NP>, I mean …" (always definitional,
    //   even for temporal terms like "When I say Friday, I mean Saturday")
    private static let definitionalWhenSayPrefixPattern = try! NSRegularExpression(
        pattern: #"\bwhen\s+(?:i|we|you)\s+(?:say|said|use|used|write|wrote|mention|mentioned)\s+(?:[\w'-]+\s+){0,5}$"#,
        options: [.caseInsensitive]
    )
    // - sentence/clause-initial (or coordinator-joined) "By <NP>, I mean …"
    // - comma-introduced bare term ", by <term>, I mean …" (without a locative
    //   determiner like "the/a/my", so ", by the bank, I mean library" still swaps)
    private static let definitionalByPrefixPattern = try! NSRegularExpression(
        pattern: #"(?:(?:^|[.!?\n…;:]\s*)(?:(?:and|but|so|well|now|also|here)\s*,?\s*)?by\s+(?:[\w'-]+\s+){0,5}|\b(?:and|but|so|or)\s+by\s+(?:[\w'-]+\s+){0,5}|,\s*by\s+(?!(?:the|a|an|my|your|our|his|her|their|this|that)\b)(?:[\w'-]+\s+){0,4})$"#,
        options: [.caseInsensitive]
    )
    private static let multiwordDiscourseStarterPattern = try! NSRegularExpression(
        pattern: #"(?:^|[.!?\n…,;:]\s*)(?:as\s+(?:i|we|you)\s+(?:said|know|mentioned)|like\s+(?:i|we)\s+said|to\s+be\s+(?:honest|fair)|in\s+fact|of\s+course|for\s+(?:sure|real)|no\s+(?:kidding|way|doubt|worries|problem)|you\s+know|my\s+bad|fair\s+enough|all\s+good|sounds\s+good|makes?\s+sense|hold\s+on|hang\s+on|come\s+on|wait\s+a\s+(?:second|minute)|excuse\s+me|trust\s+me|believe\s+me)$"#,
        options: [.caseInsensitive]
    )
    // Words safe to de-duplicate when stuttered immediately ("the the" → "the",
    // "I I" → "I", "the The" → "the"). Deliberately restricted to articles,
    // subject/possessive pronouns, and subject+copula contractions — none of
    // which is ever validly doubled in English. Auxiliaries and the copula
    // ("had had", "is is"), prepositions/conjunctions that double grammatically
    // ("go to to what", "that that he mentioned"), object pronouns that can sit
    // before a clause subject ("told you you should"), and emphatic content
    // words ("very very", "no no") are all EXCLUDED, because collapsing them
    // would corrupt real speech.
    private static let stutterCollapsibleWords: Set<String> = [
        "a", "an", "the",
        "i", "we", "he", "she", "it", "they",
        "my", "your", "his", "its", "our", "their",
        "i'm", "we're", "you're", "they're", "it's", "he's", "she's",
        "that's", "there's",
    ]
    private static let minimumReplacementTailWordCount = 2
    private static let repeatedRestartMinPhraseWords = 3
    private static let repeatedRestartMaxPhraseWords = 7
    private static let repeatedRestartMaxAbandonedWords = 4
    // The separator groups tolerate sentence punctuation because the pause a
    // speaker takes before correcting themselves routinely becomes a period —
    // from the model itself or from pause segmentation — as in
    // "the deadline is Tuesday. Actually no Wednesday".
    private static let singleWordCorrectionPattern = try! NSRegularExpression(
        pattern: #"\b(\w+)(\s*[,.;:!?]\s+|\s*,?\s+)(no\s+actually|no\s+wait|wait\s+no|sorry\s+no|actually\s+no|wait\s+actually|wait\s+but\s+actually|but\s+actually)[\s,.]+(\w+)\b"#,
        options: [.caseInsensitive]
    )
    // Extra veto for swaps whose X–cue separator crossed a sentence boundary:
    // a sentence-initial "No wait Sarah should join too" is far more often an
    // afterthought clause than a one-word replacement, so the replacement must
    // not read as the start of a new clause or question.
    private static let boundaryCrossingUnsafeReplacements: Set<String> = [
        "am", "are", "can", "could", "did", "do", "does", "had", "has", "have",
        "how", "is", "just", "let", "may", "might", "must", "please", "shall",
        "should", "was", "were", "what", "when", "where", "which", "who",
        "why", "will", "would",
    ]
    private static let maximumBoundaryCrossingTrailingWords = 2

    private struct WordToken {
        let normalized: String
        let range: Range<String.Index>
    }

    func process(_ text: String, removeFillersEnabled: Bool, removeFalseStartsEnabled: Bool) -> String {
        var result = text

        if removeFillersEnabled {
            result = removeFillersFromText(result)
        }

        if removeFalseStartsEnabled {
            result = applyInlineRepairs(result)
            result = removeFalseStarts(result)
        }

        return result
    }

    // MARK: - Filler removal

    private func removeFillersFromText(_ text: String) -> String {
        let matches = Self.fillerRunRegex.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        guard !matches.isEmpty else {
            return Self.collapseHorizontalWhitespace(text).trimmingCharacters(in: .whitespaces)
        }

        var result = text
        for match in matches.reversed() {
            guard let matchRange = Range(match.range, in: result) else { continue }
            let runStartedUppercase = result[matchRange.lowerBound].isUppercase

            // Scan left across horizontal whitespace only (never cross newlines).
            var beforeWS = matchRange.lowerBound
            while beforeWS > result.startIndex {
                let prev = result.index(before: beforeWS)
                if Self.isHorizontalWhitespace(result[prev]) {
                    beforeWS = prev
                } else {
                    break
                }
            }

            let atLineStart = beforeWS == result.startIndex
                || result[result.index(before: beforeWS)] == "\n"
            let afterEllipsis: Bool = {
                guard beforeWS > result.startIndex else { return false }
                let prevIndex = result.index(before: beforeWS)
                let prevChar = result[prevIndex]
                if prevChar == "…" { return true }
                if prevChar == ".", prevIndex > result.startIndex,
                   result[result.index(before: prevIndex)] == "." {
                    return true
                }
                return false
            }()
            let afterHardSentenceEnd: Bool = {
                guard beforeWS > result.startIndex, !afterEllipsis else { return false }
                let prevIndex = result.index(before: beforeWS)
                let prevChar = result[prevIndex]
                guard prevChar == "." || prevChar == "!" || prevChar == "?" else {
                    return false
                }
                if prevChar == ".", Self.isLowercaseContinuingAbbreviationEnding(at: prevIndex, in: result) {
                    return false
                }
                return true
            }()
            let afterSentenceEnd = afterHardSentenceEnd || afterEllipsis
            let afterComma = beforeWS > result.startIndex
                && result[result.index(before: beforeWS)] == ","

            // Scan right across horizontal whitespace only.
            var afterWS = matchRange.upperBound
            while afterWS < result.endIndex, Self.isHorizontalWhitespace(result[afterWS]) {
                afterWS = result.index(after: afterWS)
            }

            var deleteStart: String.Index
            var deleteEnd: String.Index
            var replacement: String
            var shouldCapitalizeNext = false

            if atLineStart || afterSentenceEnd {
                // Standalone filler sentence (e.g. "on or off. Hmm. I'm not sure",
                // "Hmm. Let's go.", "Wait... um... okay."): consume its terminal
                // punctuation so we never leave "..", "... ...", or a stray leading ".".
                if afterWS < result.endIndex, let terminatorEnd = Self.sentenceTerminatorEnd(at: afterWS, in: result) {
                    deleteStart = beforeWS
                    deleteEnd = terminatorEnd
                    while deleteEnd < result.endIndex, Self.isHorizontalWhitespace(result[deleteEnd]) {
                        deleteEnd = result.index(after: deleteEnd)
                    }
                    let hasFollowingSameLineText = deleteEnd < result.endIndex && result[deleteEnd] != "\n"
                    replacement = (afterSentenceEnd && hasFollowingSameLineText) ? " " : ""
                    shouldCapitalizeNext = afterHardSentenceEnd || atLineStart || runStartedUppercase
                } else {
                    deleteStart = beforeWS
                    deleteEnd = matchRange.upperBound
                    var consumedComma = false
                    while deleteEnd < result.endIndex,
                          result[deleteEnd] == "," || Self.isHorizontalWhitespace(result[deleteEnd]) {
                        if result[deleteEnd] == "," { consumedComma = true }
                        deleteEnd = result.index(after: deleteEnd)
                    }
                    let needsSpace = afterSentenceEnd
                        && deleteEnd < result.endIndex
                        && result[deleteEnd] != "\n"
                        && !Self.trailingPunctuationCharacters.contains(result[deleteEnd])
                    replacement = needsSpace ? " " : ""
                    shouldCapitalizeNext = afterHardSentenceEnd
                        || runStartedUppercase
                        || (atLineStart && (consumedComma || Self.lineHasSentencePunctuation(from: deleteEnd, in: result)))
                }

                // Filler-only line or paragraph ("First line.\n\nUm\n\nsecond line.",
                // "Um\nnext sentence.", "Next sentence.\nUm"): collapse the
                // vacated line instead of stranding leading/trailing/stacked newlines.
                if atLineStart && (deleteEnd == result.endIndex || result[deleteEnd] == "\n") {
                    while deleteEnd < result.endIndex,
                          result[deleteEnd] == "\n" || Self.isHorizontalWhitespace(result[deleteEnd]) {
                        deleteEnd = result.index(after: deleteEnd)
                    }
                    if deleteEnd == result.endIndex {
                        while deleteStart > result.startIndex {
                            let prev = result.index(before: deleteStart)
                            if result[prev] == "\n" || Self.isHorizontalWhitespace(result[prev]) {
                                deleteStart = prev
                            } else {
                                break
                            }
                        }
                        replacement = ""
                        shouldCapitalizeNext = false
                    } else {
                        replacement = ""
                        shouldCapitalizeNext = true
                    }
                }
            } else if afterComma {
                let commaIndex = result.index(before: beforeWS)
                let precedingWordLower = Self.wordImmediatelyBefore(commaIndex, in: result)?.lowercased()
                let unsafeBeforeComma = precedingWordLower
                    .map { Self.commaUnsafePrecedingWords.contains($0) } ?? false

                if afterWS < result.endIndex, result[afterWS] == "," {
                    // Parenthetical ", um,": drop both commas only when the
                    // preceding word syntactically cannot end a clause before a
                    // comma ("all of the, um, PRs"); keep the preceding comma
                    // for modals (VP ellipsis, tag questions, comment clauses)
                    // and all content words so grammatical boundaries stay intact.
                    deleteEnd = result.index(after: afterWS)
                    while deleteEnd < result.endIndex, Self.isHorizontalWhitespace(result[deleteEnd]) {
                        deleteEnd = result.index(after: deleteEnd)
                    }
                    deleteStart = unsafeBeforeComma ? commaIndex : beforeWS
                    let needsSpace = deleteEnd < result.endIndex
                        && result[deleteEnd] != "\n"
                        && !Self.trailingPunctuationCharacters.contains(result[deleteEnd])
                    replacement = needsSpace ? " " : ""
                } else if afterWS < result.endIndex,
                          Self.trailingPunctuationCharacters.contains(result[afterWS]) {
                    // Comma + filler right before terminal punctuation ("go, um."):
                    // drop the comma along with the filler so we never leave "go,.".
                    deleteStart = commaIndex
                    deleteEnd = afterWS
                    replacement = ""
                } else {
                    deleteStart = unsafeBeforeComma ? commaIndex : beforeWS
                    deleteEnd = afterWS
                    let needsSpace = deleteEnd < result.endIndex
                        && result[deleteEnd] != "\n"
                        && !Self.trailingPunctuationCharacters.contains(result[deleteEnd])
                    replacement = needsSpace ? " " : ""
                }
            } else {
                // Mid-sentence filler without a preceding comma ("the uh button",
                // "I'm not sure um.", "hello um, world").
                deleteStart = beforeWS
                deleteEnd = matchRange.upperBound
                while deleteEnd < result.endIndex,
                      result[deleteEnd] == "," || Self.isHorizontalWhitespace(result[deleteEnd]) {
                    deleteEnd = result.index(after: deleteEnd)
                }
                let needsSpace = deleteEnd < result.endIndex
                    && result[deleteEnd] != "\n"
                    && !Self.trailingPunctuationCharacters.contains(result[deleteEnd])
                replacement = needsSpace ? " " : ""
            }

            let offsetAfterReplacement = result.distance(from: result.startIndex, to: deleteStart) + replacement.count
            result.replaceSubrange(deleteStart..<deleteEnd, with: replacement)

            if shouldCapitalizeNext {
                Self.capitalizeWordStartIfAppropriate(atOffset: offsetAfterReplacement, in: &result)
            }
        }

        // Collapse multiple spaces without flattening the paragraph breaks the
        // pause segmenter inserts upstream.
        result = Self.collapseHorizontalWhitespace(result)
        return result.trimmingCharacters(in: .whitespaces)
    }

    private static func sentenceTerminatorEnd(at index: String.Index, in text: String) -> String.Index? {
        let ch = text[index]
        guard ch == "." || ch == "!" || ch == "?" || ch == "…" else { return nil }
        if ch == "." {
            var end = text.index(after: index)
            while end < text.endIndex, text[end] == "." {
                end = text.index(after: end)
            }
            return end
        }
        return text.index(after: index)
    }

    private static func wordImmediatelyBefore(_ index: String.Index, in text: String) -> String? {
        var end = index
        while end > text.startIndex {
            let prev = text.index(before: end)
            if isHorizontalWhitespace(text[prev]) {
                end = prev
            } else {
                break
            }
        }
        var start = end
        while start > text.startIndex {
            let prev = text.index(before: start)
            if isWordCharacter(text[prev]) {
                start = prev
            } else {
                break
            }
        }
        guard start < end else { return nil }
        return String(text[start..<end])
    }

    private static func isLowercaseContinuingAbbreviationEnding(at dotIndex: String.Index, in text: String) -> Bool {
        var cursor = dotIndex
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            let ch = text[prev]
            if ch.isLetter || ch == "." {
                cursor = prev
            } else {
                break
            }
        }
        let token = text[cursor..<dotIndex].lowercased()
        return lowercaseContinuingAbbreviations.contains(token)
    }

    private static func lineHasSentencePunctuation(from index: String.Index, in text: String) -> Bool {
        var cursor = index
        while cursor < text.endIndex {
            let ch = text[cursor]
            if ch == "\n" { return false }
            if ch == "." || ch == "!" || ch == "?" || ch == "…" { return true }
            cursor = text.index(after: cursor)
        }
        return false
    }

    private static func capitalizeWordStartIfAppropriate(atOffset offset: Int, in text: inout String) {
        guard offset < text.count else { return }
        let start = text.index(text.startIndex, offsetBy: offset)
        guard start < text.endIndex, text[start].isLowercase else { return }

        // Preserve camelCase brand/identifier spellings like "iPhone" or "macOS".
        var cursor = text.index(after: start)
        while cursor < text.endIndex, isWordCharacter(text[cursor]) {
            if text[cursor].isUppercase {
                return
            }
            cursor = text.index(after: cursor)
        }
        text.replaceSubrange(start...start, with: text[start].uppercased())
    }

    // MARK: - Inline repairs
    //
    // High-precision single-word substitutions triggered by explicit
    // correction markers. Runs before the blunt prefix-strip so targeted
    // repairs survive. Patterns only fire when the correction intent is
    // unambiguous (e.g. trailing "sorry" after a choice, or a comma before
    // "I mean"). Default alignment span is one word on each side — wider
    // repairs require semantic alignment and are left to a later stage.

    private static let inlineRepairPatterns: [(NSRegularExpression, String)] = {
        let sources: [(String, String)] = [
            // "X or Y, sorry" → "Y"   (choice + trailing correction marker)
            (#"\b(\w+)\s+or\s+(\w+)\s*,?\s*sorry\b"#, "$2"),
            // "X, or rather Y" → "Y" (comma optional; marker is unambiguous)
            (#"\b(\w+)\s*,?\s+or\s+rather\s+(\w+)\b"#, "$2"),
        ]
        return sources.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: [.caseInsensitive]
            ) else { return nil }
            return (regex, template)
        }
    }()
    private static let guardedIMeanPattern = try! NSRegularExpression(
        pattern: #"(?<![\w'-])([\w'-]+)\s*,\s*I\s+mean\s+([\w'-]+)(?![\w'-])"#,
        options: [.caseInsensitive]
    )
    private static let guardedCommaNoPattern = try! NSRegularExpression(
        pattern: #"(?<![\w'-])([\w'-]+)\s*,\s*no\s*,\s*([\w'-]+)(?![\w'-])"#,
        options: [.caseInsensitive]
    )

    private func applyInlineRepairs(_ text: String) -> String {
        var result = text
        for (regex, template) in Self.inlineRepairPatterns {
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: template
            )
        }
        result = applyGuardedWordSwap(result, regex: Self.guardedIMeanPattern, kind: .iMean)
        result = applyGuardedWordSwap(result, regex: Self.guardedCommaNoPattern, kind: .commaNo)
        result = applySingleWordCorrectionRepairs(result)
        result = collapseAdjacentStutters(result)
        result = removeRepeatedRestartFalseStarts(result)
        // Collapse any double spaces introduced by the rewrites, preserving
        // upstream paragraph breaks.
        result = Self.collapseHorizontalWhitespace(result)
        return result
    }

    private enum GuardedSwapKind {
        case iMean
        case commaNo
    }

    private func applyGuardedWordSwap(
        _ text: String,
        regex: NSRegularExpression,
        kind: GuardedSwapKind
    ) -> String {
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for match in matches.reversed() where match.numberOfRanges >= 3 {
            let sourceRange = match.range(at: 1)
            let targetRange = match.range(at: 2)
            let source = nsText.substring(with: sourceRange)
            let target = nsText.substring(with: targetRange)
            let sourceLower = source.lowercased()
            let targetLower = target.lowercased()

            guard sourceLower != targetLower else { continue }
            guard !Self.inlineRepairAlwaysUnsafeSourceWords.contains(sourceLower) else { continue }
            // "yes, no, <third item>" ("yes, no, sometimes", "yes, no, maybe")
            // is a three-item list, never a ", no," correction of "yes".
            if kind == .commaNo && sourceLower == "yes" { continue }

            // Avoid producing blended phrases when the head noun repeats after
            // the target ("Use the red folder, I mean blue folder" would turn
            // into "Use the red blue folder" if only "folder" were swapped).
            let remainderAfterTarget = nsText.substring(from: targetRange.location + targetRange.length)
            if let nextWord = Self.firstWord(in: remainderAfterTarget)?.lowercased(),
               nextWord == sourceLower {
                continue
            }

            let sameClosedClass = Self.inlineRepairSameClassFamilies.contains {
                $0.contains(sourceLower) && $0.contains(targetLower)
            }
            if !sameClosedClass {
                guard !Self.inlineRepairUnsafeTargetWords.contains(targetLower) else { continue }
            }

            let prefixBeforeSource = nsText.substring(to: sourceRange.location)
            if Self.inlineRepairBoundaryUnsafeSourceWords.contains(sourceLower),
               Self.isAtSentenceOrClauseStart(prefixBeforeSource) {
                continue
            }

            let prefixThroughSource = nsText.substring(to: sourceRange.location + sourceRange.length)
            if Self.multiwordDiscourseStarterPattern.firstMatch(
                in: prefixThroughSource,
                range: NSRange(location: 0, length: (prefixThroughSource as NSString).length)
            ) != nil {
                continue
            }

            if kind == .iMean, sourceRange.location > 0 {
                let prefixNSLength = (prefixBeforeSource as NSString).length
                let prefixRange = NSRange(location: 0, length: prefixNSLength)
                // "When I say X, I mean Y" is always metalinguistic/definitional,
                // even when X and Y are temporal words ("When I say Friday, I mean Saturday").
                if Self.definitionalWhenSayPrefixPattern.firstMatch(in: prefixBeforeSource, range: prefixRange) != nil {
                    continue
                }
                if Self.definitionalByPrefixPattern.firstMatch(in: prefixBeforeSource, range: prefixRange) != nil {
                    // Fronted temporal deadline correction followed by a comma +
                    // main clause ("By Friday, I mean Saturday, we need to ship."
                    // or with a parenthetical contrast "By Friday, I mean Saturday,
                    // not Sunday, we need to ship.") still repairs, while
                    // standalone or trailing-contrast definitions ("By evening,
                    // I mean night.", "By evening, I mean night, not afternoon.")
                    // stay intact.
                    let trimmedRemainder = remainderAfterTarget.trimmingCharacters(in: .whitespaces)
                    let isFrontedTemporalDeadline: Bool = {
                        guard Self.inlineRepairTemporalWords.contains(sourceLower),
                              Self.inlineRepairTemporalWords.contains(targetLower),
                              trimmedRemainder.hasPrefix(",")
                        else { return false }
                        let sentenceTail = String(trimmedRemainder.dropFirst())
                            .prefix(while: { !Self.sentenceBoundaryCharacters.contains($0) })
                        // Require at least one post-comma segment that looks
                        // like a main clause (>=2 words and not opened by a
                        // contrastive word like "not" or a scoping preposition
                        // like "in"/"at"). Parentheticals ("at the latest",
                        // "not Sunday") are skipped cleanly while trailing
                        // definitions ("By evening, I mean night, not afternoon,
                        // in this document.") stay intact.
                        return sentenceTail.split(separator: ",").contains { segment in
                            let segmentText = String(segment)
                            guard Self.wordCountBeforeSentenceEnd(in: segmentText) >= 2,
                                  let first = Self.firstWord(in: segmentText)?.lowercased()
                            else { return false }
                            return !Self.definitionalContinuationRejectLeadingWords.contains(first)
                                && !Self.scopingModifierPrepositions.contains(first)
                        }
                    }()
                    if !isFrontedTemporalDeadline {
                        continue
                    }
                }
            }

            var replacement = target
            if source.first?.isUppercase == true,
               Self.isAtSentenceStart(prefixBeforeSource) {
                Self.capitalizeWordStartIfAppropriate(atOffset: 0, in: &replacement)
            }
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }

    private static func isAtSentenceStart(_ prefix: String) -> Bool {
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return true }
        return sentenceBoundaryCharacters.contains(last)
    }

    private static func isAtSentenceOrClauseStart(_ prefix: String) -> Bool {
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return true }
        return sentenceBoundaryCharacters.contains(last)
            || last == "," || last == ";" || last == ":"
            || last == "—" || last == "–"
            || last == "\"" || last == "“" || last == "("
    }

    private func applySingleWordCorrectionRepairs(_ text: String) -> String {
        let nsText = text as NSString
        let matches = Self.singleWordCorrectionPattern.matches(
            in: text,
            range: NSRange(location: 0, length: nsText.length)
        )
        guard !matches.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for match in matches.reversed() where match.numberOfRanges >= 5 {
            let replacement = nsText.substring(with: match.range(at: 4))
            let lowered = replacement.lowercased()
            guard !Self.unsafeReplacementLeadingWords.contains(lowered) else { continue }

            let separator = nsText.substring(with: match.range(at: 2))
            if separator.rangeOfCharacter(from: CharacterSet(charactersIn: ".!?…")) != nil {
                guard !Self.boundaryCrossingUnsafeReplacements.contains(lowered) else { continue }
                // A true one-word replacement ends its clause almost
                // immediately ("…Tuesday. Actually no Wednesday."); a longer
                // continuation means the cue opened a new clause instead.
                let tailRange = match.range(at: 4)
                let remainder = nsText.substring(from: tailRange.location + tailRange.length)
                guard Self.wordCountBeforeSentenceEnd(in: remainder)
                    <= Self.maximumBoundaryCrossingTrailingWords else { continue }
            }

            result.replaceCharacters(in: match.range, with: replacement)
        }

        return result as String
    }

    private static func wordCountBeforeSentenceEnd(in text: String) -> Int {
        var count = 0
        var inWord = false
        for character in text {
            if sentenceBoundaryCharacters.contains(character) { break }
            if isWordCharacter(character) {
                if !inWord {
                    count += 1
                    inWord = true
                }
            } else {
                inWord = false
            }
        }
        return count
    }

    /// Collapses an immediate weak-word stutter the speaker (or the model,
    /// re-capitalizing after a pause) repeats verbatim: "the the button" →
    /// "the button", "I I I think" → "I think", "the The where" → "the where".
    /// Only words in `stutterCollapsibleWords` collapse, and only when the copies
    /// are separated by horizontal whitespace on the same line — a comma, period,
    /// or a paragraph break between them ("the, the second one") signals
    /// deliberate phrasing and is left intact. An article in front of a
    /// "The"-titled proper noun ("the The Office", "the The Who", the band
    /// "The The") is preserved, not flattened. The first occurrence and its
    /// casing are kept.
    private func collapseAdjacentStutters(_ text: String) -> String {
        let tokens = Self.wordTokens(in: text)
        guard tokens.count >= 2 else { return text }

        var deletions: [Range<String.Index>] = []
        var index = 0
        while index < tokens.count {
            let normalized = tokens[index].normalized
            var runEnd = index
            while runEnd + 1 < tokens.count,
                  tokens[runEnd + 1].normalized == normalized,
                  text[tokens[runEnd].range.upperBound..<tokens[runEnd + 1].range.lowerBound]
                    .allSatisfy(Self.isHorizontalWhitespace) {
                runEnd += 1
            }
            if runEnd > index,
               Self.stutterCollapsibleWords.contains(normalized),
               !looksLikeTitledProperNoun(tokens: tokens, runStart: index, runEnd: runEnd, in: text) {
                // Drop every copy after the first, including the whitespace that
                // precedes each duplicate.
                deletions.append(tokens[index].range.upperBound..<tokens[runEnd].range.upperBound)
            }
            index = runEnd + 1
        }

        guard !deletions.isEmpty else { return text }

        var result = text
        for range in deletions.reversed() {
            result.removeSubrange(range)
        }
        return Self.normalizeSpacingAfterRemoval(result)
    }

    /// Distinguishes an article + "The"-titled proper noun ("the The Office",
    /// "the The Who", or the band "The The") from a re-capitalized stutter
    /// ("the The where"). A title is the case where a dropped copy is capitalized
    /// AND the word continuing past the run is also capitalized (or the run ends
    /// the text); a genuine restart continues in lowercase.
    private func looksLikeTitledProperNoun(
        tokens: [WordToken],
        runStart: Int,
        runEnd: Int,
        in text: String
    ) -> Bool {
        let droppedCopyCapitalized = (runStart + 1...runEnd).contains {
            text[tokens[$0].range.lowerBound].isUppercase
        }
        guard droppedCopyCapitalized else { return false }
        guard runEnd + 1 < tokens.count else { return true }
        return text[tokens[runEnd + 1].range.lowerBound].isUppercase
    }

    private func removeRepeatedRestartFalseStarts(_ text: String) -> String {
        var result = text
        var strippedAtStart = false

        for _ in 0..<3 {
            guard let range = Self.repeatedRestartRemovalRange(in: result) else { break }
            let removedStartedUppercase = result[range.lowerBound].isUppercase
            let removedAtStart = range.lowerBound == result.startIndex
            let offset = result.distance(from: result.startIndex, to: range.lowerBound)
            result.removeSubrange(range)
            if removedAtStart {
                strippedAtStart = true
            } else if removedStartedUppercase {
                Self.capitalizeWordStartIfAppropriate(atOffset: offset, in: &result)
            }
            result = Self.normalizeSpacingAfterRemoval(result)
        }

        if strippedAtStart {
            Self.capitalizeWordStartIfAppropriate(atOffset: 0, in: &result)
        }

        return result
    }

    // MARK: - False start removal

    private func removeFalseStarts(_ text: String) -> String {
        var result = text

        for _ in 0..<3 {
            guard let removal = Self.falseStartRemovalRange(in: result) else { break }
            let offset = result.distance(from: result.startIndex, to: removal.lowerBound)
            result.removeSubrange(removal)
            // The kept replacement now opens its sentence — capitalize it.
            let tailStart = result.index(result.startIndex, offsetBy: offset)
            if tailStart < result.endIndex, result[tailStart].isLowercase {
                result.replaceSubrange(
                    tailStart...tailStart,
                    with: result[tailStart].uppercased()
                )
            }
            result = Self.normalizeSpacingAfterRemoval(result)
        }

        return result
    }

    /// Finds the abandoned wording + correction cue to delete. The deletion
    /// always starts at a sentence boundary: normally the start of the cue's
    /// own sentence, or — for strong retraction cues that open their sentence —
    /// the start of the previous same-line sentence, because the pause before
    /// a correction routinely becomes a period upstream.
    private static func falseStartRemovalRange(in text: String) -> Range<String.Index>? {
        let matches = correctionSignalRegex.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        for match in matches {
            guard let cueRange = Range(match.range, in: text) else { continue }
            guard let tailStart = safeReplacementTailStart(after: cueRange.upperBound, in: text) else {
                continue
            }

            let sentenceStart = startOfSentence(endingBefore: cueRange.lowerBound, in: text)
            if containsWordCharacter(text[sentenceStart..<cueRange.lowerBound]) {
                return sentenceStart..<tailStart
            }

            // The cue opens its sentence. A bare cue with nothing to retract
            // is content ("Actually no, I disagree"), so weak cues stop here;
            // strong cues retract the previous same-line sentence.
            guard isStrongCorrectionSignal(String(text[cueRange])),
                  let previousStart = startOfPreviousSentence(before: sentenceStart, in: text)
            else { continue }
            return previousStart..<tailStart
        }
        return nil
    }

    private static func safeReplacementTailStart(
        after cueEnd: String.Index,
        in text: String
    ) -> String.Index? {
        var start = cueEnd
        while start < text.endIndex, isTailJunk(text[start]) {
            start = text.index(after: start)
        }
        guard start < text.endIndex else { return nil }
        let tail = String(text[start...])
        guard replacementTailWordCount(tail) >= minimumReplacementTailWordCount else { return nil }
        guard let firstWord = firstWord(in: tail)?.lowercased(),
              !unsafeReplacementLeadingWords.contains(firstWord)
        else { return nil }
        guard !startsWithCorrectionSignal(tail) else { return nil }
        return start
    }

    /// Start of the sentence containing `index`: the first word character
    /// after the nearest preceding sentence terminator (or the text start).
    private static func startOfSentence(
        endingBefore index: String.Index,
        in text: String
    ) -> String.Index {
        var boundary: String.Index?
        var cursor = index
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            if sentenceBoundaryCharacters.contains(text[cursor]) {
                boundary = cursor
                break
            }
        }
        var start = boundary.map { text.index(after: $0) } ?? text.startIndex
        while start < index, !isWordCharacter(text[start]) {
            start = text.index(after: start)
        }
        return start
    }

    /// Start of the sentence that ends just before `sentenceStart`, but only
    /// when the two are separated by sentence punctuation on the same line —
    /// a paragraph break is a topic change, not a retractable clause.
    private static func startOfPreviousSentence(
        before sentenceStart: String.Index,
        in text: String
    ) -> String.Index? {
        var cursor = sentenceStart
        var sawSentencePunctuation = false
        while cursor > text.startIndex {
            let previous = text.index(before: cursor)
            let character = text[previous]
            if isWordCharacter(character) { break }
            if character == "\n" { return nil }
            if character == "." || character == "!" || character == "?" || character == "…" {
                sawSentencePunctuation = true
            }
            cursor = previous
        }
        guard sawSentencePunctuation, cursor > text.startIndex else { return nil }

        let previousStart = startOfSentence(endingBefore: cursor, in: text)
        guard previousStart < cursor,
              containsWordCharacter(text[previousStart..<cursor])
        else { return nil }
        return previousStart
    }

    private static func isStrongCorrectionSignal(_ cue: String) -> Bool {
        let normalized = cue
            .lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return strongCorrectionSignals.contains(normalized)
    }

    private static func containsWordCharacter(_ text: Substring) -> Bool {
        text.contains(where: isWordCharacter)
    }

    private static func isTailJunk(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy(leadingTailJunk.contains)
    }

    private static func startsWithCorrectionSignal(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return correctionSignals.contains { signal in
            lowered == signal
                || lowered.hasPrefix(signal + " ")
                || lowered.hasPrefix(signal + ",")
                || lowered.hasPrefix(signal + ".")
        }
    }

    private static func replacementTailWordCount(_ text: String) -> Int {
        text.split(whereSeparator: { !isWordCharacter($0) }).count
    }

    private static func firstWord(in text: String) -> String? {
        text.split(whereSeparator: { !isWordCharacter($0) }).first.map(String.init)
    }

    private static func repeatedRestartRemovalRange(in text: String) -> Range<String.Index>? {
        let tokens = wordTokens(in: text)
        guard tokens.count >= repeatedRestartMinPhraseWords * 2 + 2 else { return nil }

        // First check exact adjacent phrase repeats of 4+ words ("I want to eat
        // I want to eat dinner", "We need to build we need to build it differently")
        // with no punctuation between them and at least one continuation word.
        if let exactRange = exactAdjacentPhraseRepeatRange(tokens: tokens, in: text) {
            return exactRange
        }

        for phraseLength in stride(
            from: min(repeatedRestartMaxPhraseWords, (tokens.count - 2) / 2),
            through: repeatedRestartMinPhraseWords,
            by: -1
        ) {
            for firstStart in tokens.indices {
                let firstEnd = firstStart + phraseLength
                guard firstEnd < tokens.count else { continue }

                let minimumSecondStart = firstEnd + 1
                let maximumSecondStart = min(
                    firstEnd + repeatedRestartMaxAbandonedWords,
                    tokens.count - phraseLength - 1
                )
                guard minimumSecondStart <= maximumSecondStart else { continue }

                for secondStart in minimumSecondStart...maximumSecondStart {
                    guard phraseMatches(tokens, firstStart: firstStart, secondStart: secondStart, length: phraseLength) else {
                        continue
                    }
                    // Never cross sentence punctuation, newlines, or clause
                    // delimiters (commas, semicolons, dashes, quotes) anywhere
                    // inside the first phrase, abandoned words, or second phrase.
                    guard hasOnlyHorizontalWhitespaceBetweenTokens(
                        tokens,
                        from: firstStart,
                        through: secondStart + phraseLength - 1,
                        in: text
                    ) else {
                        continue
                    }
                    // Do not let shrinking `phraseLength` bypass guards on a
                    // longer left- or right-extendable match:
                    // - left-extendable ("the color of the X matches the color of the Y")
                    // - right-extendable ("move it to the left move it to the right",
                    //   "you can click number one you can click number two")
                    if firstStart > 0,
                       secondStart - firstEnd >= 2,
                       tokens[firstStart - 1].normalized == tokens[secondStart - 1].normalized,
                       text[tokens[firstStart - 1].range.upperBound..<tokens[firstStart].range.lowerBound]
                        .allSatisfy(isHorizontalWhitespace) {
                        continue
                    }
                    let secondEnd = secondStart + phraseLength
                    if secondEnd < tokens.count,
                       tokens[firstEnd].normalized == tokens[secondEnd].normalized,
                       text[tokens[secondEnd - 1].range.upperBound..<tokens[secondEnd].range.lowerBound]
                        .allSatisfy(isHorizontalWhitespace) {
                        continue
                    }

                    let phrase = Array(tokens[firstStart..<firstEnd])
                    guard phraseLooksLikeRestartPrefix(phrase) else { continue }

                    let abandoned = Array(tokens[firstEnd..<secondStart])
                    let isDanglingFragmentBeforeSubjectRestart = isDanglingArticleFragment(abandoned)
                        && phrase.first.map { repeatedRestartSubjectPronounStarts.contains($0.normalized) } == true
                    if !isDanglingFragmentBeforeSubjectRestart {
                        guard abandonedWordsLookLikeRestart(abandoned) else { continue }
                    }

                    // Parallel unpunctuated enumerations or paired contrasts
                    // ("You can do number two you can do number three",
                    // "Move it to the left side move it to the right side",
                    // "You can do number two iterations you can do number three iterations")
                    // differ in a sequential number or paired contrast token
                    // right after the repeated prefix.
                    if secondEnd < tokens.count,
                       looksLikeEnumerativeOrContrastivePair(
                           abandoned: abandoned,
                           followingSecond: tokens[secondEnd].normalized
                       ) {
                        continue
                    }

                    // Structural guard via lexical tagging: if the abandoned
                    // span ends with a verb or preposition in context
                    // ("The color of A is below the color of B",
                    // "I know you know I know you care"), the second copy is
                    // the verb/preposition's object or embedded clause, not a restart.
                    if !isDanglingFragmentBeforeSubjectRestart,
                       abandonedEndsWithRelationalVerbOrPreposition(
                           abandoned: abandoned,
                           in: text
                       ) {
                        continue
                    }

                    return tokens[firstStart].range.lowerBound..<tokens[secondStart].range.lowerBound
                }
            }
        }

        return nil
    }

    private static func exactAdjacentPhraseRepeatRange(
        tokens: [WordToken],
        in text: String
    ) -> Range<String.Index>? {
        let minExactLength = repeatedRestartMinPhraseWords + 1 // 4+ words
        guard tokens.count >= minExactLength * 2 + 1 else { return nil }
        for phraseLength in stride(
            from: min(repeatedRestartMaxPhraseWords, (tokens.count - 1) / 2),
            through: minExactLength,
            by: -1
        ) {
            for firstStart in tokens.indices {
                let secondStart = firstStart + phraseLength
                let secondEnd = secondStart + phraseLength
                guard secondEnd < tokens.count else { continue }
                guard phraseMatches(tokens, firstStart: firstStart, secondStart: secondStart, length: phraseLength) else {
                    continue
                }
                guard hasOnlyHorizontalWhitespaceBetweenTokens(
                    tokens,
                    from: firstStart,
                    through: secondEnd - 1,
                    in: text
                ) else {
                    continue
                }
                let phrase = Array(tokens[firstStart..<secondStart])
                guard phraseLooksLikeRestartPrefix(phrase) else { continue }
                // Require at least two distinct words so pathological single-word
                // repetitions don't get treated as clause restarts.
                guard Set(phrase.map(\.normalized)).count >= 2 else { continue }
                return tokens[firstStart].range.lowerBound..<tokens[secondStart].range.lowerBound
            }
        }
        return nil
    }

    private static func hasOnlyHorizontalWhitespaceBetweenTokens(
        _ tokens: [WordToken],
        from start: Int,
        through end: Int,
        in text: String
    ) -> Bool {
        guard start < end else { return true }
        for index in start..<end {
            let gap = text[tokens[index].range.upperBound..<tokens[index + 1].range.lowerBound]
            guard !gap.isEmpty, gap.allSatisfy(isHorizontalWhitespace) else {
                return false
            }
        }
        return true
    }

    private static func wordTokens(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var start: String.Index?
        var index = text.startIndex

        while index < text.endIndex {
            if isWordCharacter(text[index]) {
                if start == nil {
                    start = index
                }
            } else if let tokenStart = start {
                appendWordToken(text[tokenStart..<index], range: tokenStart..<index, to: &tokens)
                start = nil
            }
            index = text.index(after: index)
        }

        if let tokenStart = start {
            appendWordToken(text[tokenStart..<text.endIndex], range: tokenStart..<text.endIndex, to: &tokens)
        }

        return tokens
    }

    private static func appendWordToken(
        _ substring: Substring,
        range: Range<String.Index>,
        to tokens: inout [WordToken]
    ) {
        let text = String(substring)
        tokens.append(WordToken(
            normalized: text.lowercased(),
            range: range
        ))
    }

    private static func phraseMatches(
        _ tokens: [WordToken],
        firstStart: Int,
        secondStart: Int,
        length: Int
    ) -> Bool {
        for offset in 0..<length {
            guard tokens[firstStart + offset].normalized == tokens[secondStart + offset].normalized else {
                return false
            }
        }
        return true
    }

    private static func phraseLooksLikeRestartPrefix(_ tokens: [WordToken]) -> Bool {
        guard let first = tokens.first?.normalized,
              !repeatedRestartUnsafePhraseStartWords.contains(first),
              !tokens.contains(where: { repeatedRestartCoordinatorWords.contains($0.normalized) })
        else {
            return false
        }
        return phraseHasDistinctiveToken(tokens)
    }

    private static func phraseHasDistinctiveToken(_ tokens: [WordToken]) -> Bool {
        tokens.contains {
            $0.normalized.count > 3 && !repeatedRestartWeakWords.contains($0.normalized)
        }
    }

    /// Recognizes a dangling trailing article ("the", "a", "an") or
    /// preposition + article ("in the", "at the", "on the") immediately before
    /// a subject-pronoun restart ("I need to put it in the I need to put it away",
    /// "I want to look at the I want to look at it differently"). An article
    /// cannot grammatically precede a subject pronoun like "I"/"we", so it is
    /// unambiguously an abandoned fragment.
    private static func isDanglingArticleFragment(_ tokens: [WordToken]) -> Bool {
        if tokens.count == 1 {
            return repeatedRestartTrailingArticles.contains(tokens[0].normalized)
        }
        if tokens.count == 2 {
            return repeatedRestartDanglingPrepositions.contains(tokens[0].normalized)
                && repeatedRestartTrailingArticles.contains(tokens[1].normalized)
        }
        return false
    }

    private static func abandonedWordsLookLikeRestart(_ tokens: [WordToken]) -> Bool {
        guard !tokens.isEmpty,
              tokens.count <= repeatedRestartMaxAbandonedWords,
              let first = tokens.first?.normalized,
              !unsafeReplacementLeadingWords.contains(first),
              !repeatedRestartAbandonedForbiddenFirstWords.contains(first),
              !tokens.contains(where: { repeatedRestartAbandonedForbiddenWords.contains($0.normalized) })
        else {
            return false
        }

        if let last = tokens.last?.normalized {
            if repeatedRestartAbandonedForbiddenLastWords.contains(last) {
                return false
            }
            if repeatedRestartTrailingArticles.contains(last),
               tokens.count >= 2,
               repeatedRestartAbandonedForbiddenLastWords.contains(tokens[tokens.count - 2].normalized) {
                return false
            }
        }

        return tokens.contains {
            $0.normalized.count > 2 && !repeatedRestartWeakWords.contains($0.normalized)
        }
    }

    private static func looksLikeEnumerativeOrContrastivePair(
        abandoned: [WordToken],
        followingSecond: String
    ) -> Bool {
        let candidates = [abandoned.first?.normalized, abandoned.last?.normalized].compactMap { $0 }
        for first in candidates where first != followingSecond {
            if isNumericEnumerator(first) && isNumericEnumerator(followingSecond) {
                return true
            }
            if contrastiveWordPairs.contains("\(first)|\(followingSecond)") {
                return true
            }
        }
        return false
    }

    private static func isNumericEnumerator(_ token: String) -> Bool {
        if enumeratorNumberWords.contains(token) { return true }
        return !token.isEmpty && token.allSatisfy(\.isNumber)
    }

    private static func abandonedEndsWithRelationalVerbOrPreposition(
        abandoned: [WordToken],
        in text: String
    ) -> Bool {
        guard let last = abandoned.last else { return false }
        let target: WordToken
        if repeatedRestartTrailingArticles.contains(last.normalized), abandoned.count >= 2 {
            target = abandoned[abandoned.count - 2]
        } else {
            target = last
        }

        let sentenceStart = startOfSentence(endingBefore: target.range.lowerBound, in: text)
        var sentenceEnd = target.range.upperBound
        while sentenceEnd < text.endIndex, !sentenceBoundaryCharacters.contains(text[sentenceEnd]) {
            sentenceEnd = text.index(after: sentenceEnd)
        }
        let sentence = String(text[sentenceStart..<sentenceEnd])
        let localStartOffset = text.distance(from: sentenceStart, to: target.range.lowerBound)
        guard localStartOffset >= 0, localStartOffset < sentence.count else { return false }
        let localStart = sentence.index(sentence.startIndex, offsetBy: localStartOffset)

        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = sentence
        let (tag, _) = tagger.tag(at: localStart, unit: .word, scheme: .lexicalClass)
        return tag == .verb || tag == .preposition
    }

    private static func normalizeSpacingAfterRemoval(_ text: String) -> String {
        collapseHorizontalWhitespace(text)
            .replacingOccurrences(of: "[^\\S\\n]+([.,;:!?])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Collapses runs of horizontal whitespace to a single space while keeping
    /// newlines intact, so the pause segmenter's paragraph breaks survive
    /// filler/false-start cleanup. Spaces hugging a newline are trimmed; the
    /// newline (single or blank-line) itself is preserved.
    private static func collapseHorizontalWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: "[^\\S\\n]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " *\\n *", with: "\n", options: .regularExpression)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "'" || character == "-"
    }

    private static func isHorizontalWhitespace(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }
}
