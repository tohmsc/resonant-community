import Foundation
import os

struct EmailClosingMatch: Equatable {
    let phrase: String?
    let name: String?
    let matchRange: NSRange
}

enum EmailClosingGrammar {
    // "Grüße" as transcribed: umlaut or "ue"/"u", and "ß" or the Swiss "ss".
    static let grussPattern = #"gr(?:ü|ue|u)(?:ß|ss)"#

    /// Joins phrases into a regex alternation. Spaces become `\s+` so dictated
    /// whitespace is normalized; list longer phrases before their prefixes
    /// ("best regards" before "best") so the full phrase is captured.
    static func phraseAlternation(_ phrases: [String]) -> String {
        phrases
            .map { $0.replacingOccurrences(of: " ", with: #"\s+"#) }
            .joined(separator: "|")
    }

    // Productive English, German, French, and Spanish warm-wish closings.
    static let wishClosingPhrases = phraseAlternation([
        #"have a (?:great|good|nice|lovely|wonderful|amazing|fantastic|happy|safe|relaxing|peaceful|restful|productive|pleasant|awesome|smooth|terrific|joyful|festive) (?:rest of (?:your|the) (?:day|week|weekend|month|year|summer|trip|holidays?)|holiday(?:\s+season)?|holidays|weekend|day|evening|night|afternoon|morning|week|month|year|summer|winter|spring|fall|autumn|break|vacation|trip|flight|journey|time|one)"#,
        #"enjoy (?:your|the) (?:rest of (?:your|the) (?:day|week|weekend|year|holidays?)|holiday(?:\s+season)?|holidays|weekend|day|evening|week|break|vacation|trip|summer|time)"#,
        "happy holidays", "(?:a )?happy new year", "(?:a )?merry christmas", "(?:a )?happy thanksgiving", "(?:a )?happy easter",
        "season'?s greetings", "safe travels", "stay safe", "stay well", "keep well", "be well",
        "see you soon", "talk to you soon", "speak to you soon",
        #"(?:schöne|frohe|erholsame|besinnliche|entspannte) (?:feiertage|weihnachten|ostern|ferien|tage|woche|zeit)"#,
        #"(?:einen )?(?:schönen|tollen|angenehmen|entspannten) (?:tag|abend|nachmittag|morgen|start in die woche|urlaub|rutsch|feierabend|rest der woche)(?:\s+noch)?"#,
        #"einen guten (?:tag|abend|nachmittag|morgen|start in die woche|rutsch|feierabend|rest der woche)(?:\s+noch)?"#,
        #"guten rutsch"#,
        #"(?:ein )?(?:schönes|gutes|tolles|erholsames|entspanntes) (?:wochenende|neues jahr|fest)"#,
        "alles gute", "mach'?s gut", #"bleib(?:en sie)? gesund"#,
        #"bis (?:bald|dann|morgen|nächste woche|später)"#,
        "bonne journée", "bon week-?end", "bonnes fêtes",
    ])

    // Formal multi-word and single-word phrases, English, German, French, and Spanish.
    // "best" / "love" etc. are too ambiguous in body context (e.g. "I love Sarah.")
    // and live in `strictClosingPhrases`, which only matches when followed by a
    // comma or the sender's own name.
    static let formalLooseClosingPhrases = phraseAlternation([
        "with best regards", "with kind regards", "with warm regards",
        "warmest regards", "warm regards", "kindest regards", "best regards", "kind regards",
        "best wishes", "warm wishes", "kind wishes",
        "all the best", "all my best",
        "many thanks", "thanks again", "thanks so much", "thanks a lot", "thanks in advance",
        "thank you so much", "thank you in advance", "thank you",
        "yours truly", "yours sincerely", "sincerely yours",
        "take care", "talk soon", "speak soon", "appreciate it",
        "with love", "lots of love", "until next time", "until soon", "catch you later", "bye for now",
        "mit (?:freundlichen|besten|lieben|herzlichen) " + grussPattern + "en",
        "(?:liebe|beste|viele|herzliche|freundliche|schöne|sonnige) " + grussPattern + "e",
        "vielen dank", "besten dank", "herzlichen dank", "danke schön", "dankeschön", "danke sehr",
        "bien cordialement", "cordialement", "amicalement", "merci beaucoup",
        "un saludo", "saludos", "muchas gracias",
        "respectfully", "regards", "sincerely", "thanks", "cheers", "danke",
    ])

    static let looseClosingPhrases = formalLooseClosingPhrases + "|" + wishClosingPhrases

    // Formal multi-word closings safe to detect mid-paragraph. We deliberately
    // exclude phrases that overlap with body usage ("thank you", "take care",
    // "thanks again", "with love", "danke", etc.) — those are common openers or
    // sentence-internal expressions and would mis-fire when followed by a
    // capitalized first name.
    static let midTextLooseClosingPhrases = phraseAlternation([
        "with best regards", "with kind regards", "with warm regards",
        "warmest regards", "warm regards", "kindest regards", "best regards", "kind regards",
        "best wishes", "warm wishes", "all the best", "all my best", "yours truly", "yours sincerely",
        "mit (?:freundlichen|besten|lieben|herzlichen) " + grussPattern + "en",
        "(?:liebe|beste|viele|herzliche|freundliche|schöne|sonnige) " + grussPattern + "e",
        "bien cordialement", "cordialement",
    ])

    // Single-word or short phrases that overlap with body usage; inline they
    // need a comma or the sender's own name after them ("Best, Thomas" /
    // "Best Thomas" / "LG Thomas").
    static let strictClosingPhrases = phraseAlternation([
        "aloha", "love", "best", "yours", "warmly", "hugs", "ciao", "peace", "bye", "goodbye",
        "xoxo", "xo", "thx", "merci", "servus", "tschüss", "tschüs", "tschau",
        grussPattern + "e", grussPattern, "lg", "bg", "vg", "mfg",
    ])

    // Compound closings join a closing/wish phrase with another closing/wish
    // phrase (e.g. "Kind regards and have a great holiday season", "Liebe Grüße
    // und schöne Feiertage", "Saludos y muchas gracias"). Placed BEFORE single
    // phrases so they match atomically instead of splitting "Kind regards and"
    // into the body.
    static let formalCompoundClosingPhrases =
        "(?:" + formalLooseClosingPhrases + #")(?:,?\s+(?:and|und|et|y|&)\s+|,\s+)(?:"# + looseClosingPhrases + "|" + strictClosingPhrases + ")"

    static let wishLedCompoundClosingPhrases =
        "(?:" + wishClosingPhrases + #")(?:,?\s+(?:and|und|et|y|&)\s+|,\s+)(?:"# + looseClosingPhrases + "|" + strictClosingPhrases + ")"

    static let compoundClosingPhrases =
        formalCompoundClosingPhrases + "|" + wishLedCompoundClosingPhrases

    static let allClosingPhrases =
        compoundClosingPhrases + "|" + looseClosingPhrases + "|" + strictClosingPhrases

    static let malformedClosingPhrases =
        compoundClosingPhrases + "|" + formalLooseClosingPhrases + "|best|warmly"

    // 1-3 Title-case tokens (with optional interior lowercase nobiliary particles
    // and straight or typographic apostrophes). Avoids matching arbitrary 60-char
    // tails like "Thomas. P.S. Don't forget dinner." as a name.
    static let inlineClosingNamePattern =
        #"[\p{Lu}][\p{L}'’-]{1,30}(?:\s+(?:(?-i:von|van|de|der|den|da|di|du|del|la|le|zu)\s+)*[\p{Lu}][\p{L}'’-]{0,30}){0,2}"#

    static let senderNameParticles: Set<String> = [
        "von", "van", "de", "der", "den", "da", "di", "du", "del", "la", "le", "zu",
    ]

    private static let nonNameLeadingDeterminers: Set<String> = [
        "this", "next", "last", "every", "each", "the", "a", "an",
        "my", "our", "your", "his", "her", "their",
        "happy", "merry", "good", "great", "nice", "best", "kind",
    ]

    // The structured closing match is shared by extraction and removal so
    // punctuation such as "Thanks!\nThomas" cannot leave the original behind,
    // while avoiding permissive removal-only fallbacks that delete prose.
    private static func trailingClosingComponentsPattern(allowSingleNewline: Bool) -> String {
        let boundary = allowSingleNewline ? #"(?:\n|\A)"# : #"(?:\n\s*\n|\A)"#
        return #"(?is)"# + boundary + #"\s*((?:"# + allClosingPhrases + #"))[,.!]?(?:\s*\n\s*([^\n]{1,60}))?\s*$"#
    }

    static let closingOpenerWords: Set<String> = [
        "kind", "kindest", "best", "warm", "warmest", "yours", "sincerely",
        "regards", "respectfully", "cheers", "thanks", "wishing", "merry",
        "bye", "goodbye", "warmly", "hugs", "ciao", "aloha", "xoxo", "xo",
        "thx", "mit", "beste", "viele", "herzliche", "freundliche",
        "schöne", "schönen", "schönes", "sonnige", "tollen", "tolles",
        "angenehmen", "frohe", "frohes", "erholsame", "erholsames",
        "besinnliche", "entspannte", "entspannten", "entspanntes", "gutes",
        "grüße", "grüsse", "gruesse", "gruss", "gruß", "vielen", "besten",
        "herzlichen", "danke", "dankeschön", "alles", "mach's", "machs",
        "bleib", "bleiben", "bis", "servus", "tschüss", "tschüs", "tschau",
        "lg", "bg", "vg", "mfg", "bonne", "bon", "bonnes", "cordialement",
        "bien", "amicalement", "merci", "saludos", "muchas",
    ]

    static let closingOpenerBigrams: Set<String> = [
        "with best", "with kind", "with warm", "with love", "with gratitude",
        "with thanks", "many thanks", "thank you", "take care", "stay safe",
        "stay well", "safe travels", "see you", "talk soon", "speak soon",
        "until next", "until soon", "catch you", "lots of", "wish you",
        "enjoy your", "enjoy the", "be well", "keep well", "happy holidays",
        "happy new", "happy thanksgiving", "happy easter", "happy hanukkah",
        "happy chanukkah", "happy weekend", "happy friday", "happy spring",
        "happy summer", "happy autumn", "happy fall", "happy winter",
        "happy travels", "happy anniversary", "happy birthday",
        "season's greetings", "seasons greetings", "un saludo",
        "einen schönen", "einen guten", "einen tollen", "einen angenehmen",
        "einen entspannten", "ein schönes", "ein gutes", "ein tolles",
        "ein erholsames", "ein entspanntes",
    ]

    private static let haveAWishAdjectives: Set<String> = [
        "great", "good", "nice", "lovely", "wonderful", "amazing", "fantastic",
        "happy", "safe", "relaxing", "peaceful", "restful", "productive",
        "pleasant", "awesome", "smooth", "terrific", "joyful", "festive",
        "bright", "magical", "blessed", "splendid", "fabulous", "brilliant",
        "cozy", "cheerful", "memorable", "fun", "super", "merry", "prosperous",
    ]

    private static func matchesHaveAWishOpener(_ normalizedWords: [String]) -> Bool {
        normalizedWords.count >= 3
            && normalizedWords[0] == "have"
            && normalizedWords[1] == "a"
            && haveAWishAdjectives.contains(normalizedWords[2])
    }

    private static func matchesGuardedTrigramOpener(_ normalizedWords: [String]) -> Bool {
        guard normalizedWords.count >= 3 else { return false }
        if matchesHaveAWishOpener(normalizedWords) {
            return true
        }
        return (normalizedWords[0] == "talk" || normalizedWords[0] == "speak")
            && normalizedWords[1] == "to"
            && normalizedWords[2] == "you"
    }

    private static let strongCommaFreeClosingOpeners: Set<String> = [
        "kind", "kindest", "best", "warm", "warmest", "wishing", "wish",
        "enjoy", "regards", "sincerely", "yours", "respectfully",
        "mit", "beste", "viele", "herzliche", "freundliche",
        "schöne", "schönen", "schönes", "frohe", "erholsame", "besinnliche",
        "entspannte", "entspannten", "bonne", "bonnes", "bien", "cordialement",
        "saludos", "muchas",
    ]

    private static func containsGrussToken(_ word: String) -> Bool {
        word.contains("grüß")
            || word.contains("grüss")
            || word.contains("gruess")
            || word.contains("gruß")
            || word.contains("gruss")
    }

    private static let nonNameCalendarTokens: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "christmas", "easter", "thanksgiving", "hanukkah", "chanukah", "new", "year",
        "holiday", "holidays", "summer", "winter", "spring", "fall", "autumn",
        "weekend", "week", "today", "tomorrow", "yesterday", "morning", "evening",
        "afternoon", "night", "montag", "dienstag", "mittwoch", "donnerstag",
        "freitag", "samstag", "sonntag", "januar", "februar", "märz", "juni",
        "juli", "oktober", "dezember", "weihnachten", "ostern", "feiertage",
        "wochenende", "urlaub", "feierabend",
    ]

    static let disallowedClosingFinalWords: Set<String> = [
        "and", "or", "but", "with", "to", "for", "from", "of", "in", "on", "at",
        "by", "as", "is", "are", "was", "were", "be", "been", "that", "this",
        "the", "a", "an", "my", "our", "your", "his", "her", "their", "said",
        "spoke", "asked", "ask", "told", "tell", "called", "emailed", "sent",
        "met", "saw", "know", "think", "believe", "mean", "about", "because",
        "if", "when", "while", "until", "than", "then", "also", "und", "oder",
        "aber", "mit", "zu", "für", "von", "aus", "et", "ou", "pour", "avec",
    ]

    private static let germanClosingPattern =
        #"^(?:mit\s.+|liebe\s+\S*"#
        + grussPattern
        + #".*|(?:beste|viele|herzliche|freundliche|schöne[ns]?|gutes|tolle[ns]?|angenehmen|sonnige|frohe[ns]?|erholsame[ns]?|besinnliche|entspannte[ns]?)\s.+|"#
        + grussPattern
        + #"e?|guten\s+rutsch|vielen\s+dank|besten\s+dank|herzlichen\s+dank|danke(?:\s?schön|\s+sehr)?|bis\s.+|ein(?:en)?\s+(?:schön|gut|toll|angenehm|entspannt|erholsam).+|alles\s+gute|mach'?s\s+gut|bleib(?:en\s+sie)?\s+gesund|servus|tschüs+|tschau|lg|bg|vg|mfg)$"#

    private static let closingAbbreviations: [String: String] = [
        "lg": "LG", "bg": "BG", "vg": "VG", "mfg": "MfG", "xo": "XO", "xoxo": "XOXO",
    ]

    // German nouns keep their capital inside a phrase ("Liebe Grüße",
    // "Vielen Dank", "Guten Morgen", "Schöne Feiertage"); everything else is sentence case.
    private static let germanPhraseNounPattern =
        "^(?:" + grussPattern + "(?:e|en)?|dank|wochenende|feiertage|weihnachten|ostern|ferien|tage|woche|zeit|urlaub|rutsch|feierabend|rest|tag|abend|nachmittag|morgen|start|jahr|fest|gute|sie|damen|herren|gott)$"

    // Proper nouns that retain capitalization inside English phrases.
    private static let capitalizedProperNouns: Set<String> = [
        "i", "christmas", "easter", "thanksgiving", "hanukkah", "chanukah",
        "new", "monday", "tuesday", "wednesday", "thursday", "friday",
        "saturday", "sunday", "january", "february", "march", "april",
        "june", "july", "august", "september", "october", "november", "december",
    ]

    private static let compoundAndSeparatorRegex = compileRegex(
        #"(?i)\s+(?:and|und|et|y|&)\s+"#
    )

    private static let trailingPostscriptPattern =
        #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*p\.?\s*p?\.?\s*s\.?[\s.:,].*$"#

    static func extractTrailingClosingBlock(
        from text: String,
        allowSingleNewline: Bool = false,
        fallbackSenderName: String? = nil,
        allowStructuralWithoutKnownSender: Bool = true,
        allowCalendarTokenSender: Bool = false
    ) -> EmailClosingMatch? {
        let componentsPattern = trailingClosingComponentsPattern(allowSingleNewline: allowSingleNewline)
        if let match = firstMatch(of: componentsPattern, in: text) {
            let phrase = canonicalClosingPhrase(capture(in: text, from: match, at: 1))
            let rawName = capture(in: text, from: match, at: 2)
            let name: String?
            if let rawName {
                guard let sanitized = sanitizedSenderName(rawName),
                      isLikelySenderName(
                        sanitized,
                        fallbackSenderName: fallbackSenderName,
                        allowCalendarToken: allowCalendarTokenSender
                      ) else {
                    return nil
                }
                name = sanitized
            } else {
                name = nil
            }
            return EmailClosingMatch(phrase: phrase, name: name, matchRange: match.range)
        }
        return extractStructuralTrailingClosingBlock(
            from: text,
            allowSingleNewline: allowSingleNewline,
            fallbackSenderName: fallbackSenderName,
            allowWithoutKnownSender: allowStructuralWithoutKnownSender,
            allowCalendarTokenSender: allowCalendarTokenSender
        )
    }

    static func trailingClosingRange(
        in text: String,
        fallbackSenderName: String? = nil,
        allowStructuralWithoutKnownSender: Bool = true
    ) -> NSRange? {
        if let block = extractTrailingClosingBlock(
            from: text,
            fallbackSenderName: fallbackSenderName,
            allowStructuralWithoutKnownSender: allowStructuralWithoutKnownSender
        ) {
            return block.matchRange
        }
        guard let lastParagraphMatch = firstMatch(of: #"(?is)(?:\n\s*\n|\A)([^\n]+)\s*$"#, in: text),
              let lastParagraph = capture(in: text, from: lastParagraphMatch, at: 1),
              extractExplicitSignoff(from: lastParagraph, fallbackSenderName: fallbackSenderName) != nil else {
            return nil
        }
        return lastParagraphMatch.range
    }

    static func extractInlineClosing(
        from text: String,
        fallbackSenderName: String?,
        greetingRecipientName: String? = nil,
        allowCalendarTokenSender: Bool = false
    ) -> EmailClosingMatch? {
        if endsWithPostscript(text) {
            return nil
        }

        // Tier 1: Compound closings (matched atomically so "Kind regards and
        // have a great holiday season, Thomas." never splits on either half).
        let formalCompoundWithNamePattern =
            #"(?is)\b("# + formalCompoundClosingPhrases + #"),?\s+(?:to\s+)?("# + inlineClosingNamePattern + #")[.!?]?\s*$"#
        if let match = firstMatch(of: formalCompoundWithNamePattern, in: text),
           let closing = acceptedInlineMatch(
               from: match,
               in: text,
               phraseGroup: 1,
               nameGroup: 2,
               fallbackSenderName: fallbackSenderName,
               greetingRecipientName: greetingRecipientName,
               isFormalClosing: true,
               allowCalendarTokenSender: allowCalendarTokenSender
           ) {
            return closing
        }

        let wishLedCompoundWithNamePattern =
            #"(?is)(?:\A|(?<=[.!?,])|(?<=\n))\s*\b("# + wishLedCompoundClosingPhrases + #"),?\s+("# + inlineClosingNamePattern + #")[.!?]?\s*$"#
        if let match = firstMatch(of: wishLedCompoundWithNamePattern, in: text),
           let closing = acceptedInlineMatch(
               from: match,
               in: text,
               phraseGroup: 1,
               nameGroup: 2,
               fallbackSenderName: fallbackSenderName,
               greetingRecipientName: greetingRecipientName,
               isFormalClosing: false,
               allowCalendarTokenSender: allowCalendarTokenSender
           ) {
            return closing
        }

        let compoundBarePattern =
            #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*\b("# + compoundClosingPhrases + #")[,.!]?\s*$"#
        if let match = firstMatch(of: compoundBarePattern, in: text),
           let phrase = canonicalClosingPhrase(capture(in: text, from: match, at: 1)) {
            return EmailClosingMatch(phrase: phrase, name: nil, matchRange: match.range)
        }

        // Tier 2: Single formal/strict/wish closings. Compare against Tier 3
        // structural extraction and keep whichever starts earlier so a shorter
        // suffix can never chop off a longer creative closing.
        let formalSingleWithNamePattern =
            #"(?is)\b(?:("# + formalLooseClosingPhrases + #"),?|("# + strictClosingPhrases + #"),)\s+(?:to\s+)?("# + inlineClosingNamePattern + #")[.!?]?\s*$"#
        var singleCandidate: EmailClosingMatch?
        if let match = firstMatch(of: formalSingleWithNamePattern, in: text) {
            let phraseGroup = capture(in: text, from: match, at: 1) != nil ? 1 : 2
            if let closing = acceptedInlineMatch(
                from: match,
                in: text,
                phraseGroup: phraseGroup,
                nameGroup: 3,
                fallbackSenderName: fallbackSenderName,
                greetingRecipientName: greetingRecipientName,
                isFormalClosing: true,
                allowCalendarTokenSender: allowCalendarTokenSender
            ) {
                singleCandidate = closing
            } else {
                return nil
            }
        }

        let wishSingleWithNamePattern =
            #"(?is)(?:\A|(?<=[.!?,])|(?<=\n))\s*\b("# + wishClosingPhrases + #"),?\s+("# + inlineClosingNamePattern + #")[.!?]?\s*$"#
        if let match = firstMatch(of: wishSingleWithNamePattern, in: text),
           let closing = acceptedInlineMatch(
               from: match,
               in: text,
               phraseGroup: 1,
               nameGroup: 2,
               fallbackSenderName: fallbackSenderName,
               greetingRecipientName: greetingRecipientName,
               isFormalClosing: false,
               allowCalendarTokenSender: allowCalendarTokenSender
           ) {
            if let existing = singleCandidate {
                if closing.matchRange.location < existing.matchRange.location {
                    singleCandidate = closing
                }
            } else {
                singleCandidate = closing
            }
        }

        // Tier 3: Known-sender structural closing fallback (handles creative
        // closings like "Kind regards and wishing you a bright 2027, Thomas.").
        let structural = extractStructuralInlineClosingForKnownSender(
            from: text,
            fallbackSenderName: fallbackSenderName,
            greetingRecipientName: greetingRecipientName
        )
        if let singleCandidate, let structural {
            return structural.matchRange.location < singleCandidate.matchRange.location
                ? structural
                : singleCandidate
        }
        if let singleCandidate {
            return singleCandidate
        }
        if let structural {
            return structural
        }

        // "Best Thomas." / "LG Thomas": a short closing without its comma is
        // only trusted when it opens a sentence and names the sender.
        if let senderName = fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !senderName.isEmpty {
            let escapedSender = NSRegularExpression.escapedPattern(for: senderName)
            let strictWithSenderPattern =
                #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*\b("# + strictClosingPhrases + #")\s+("# + escapedSender + #")[.!?]?\s*$"#
            if let strictMatch = firstMatch(of: strictWithSenderPattern, in: text),
               let phrase = canonicalClosingPhrase(capture(in: text, from: strictMatch, at: 1)),
               isAcceptedInlineSenderName(
                   senderName,
                   fallbackSenderName: senderName,
                   greetingRecipientName: greetingRecipientName,
                   isFormalClosing: true,
                   isAtSentenceBoundary: true
               ) {
                return EmailClosingMatch(phrase: phrase, name: senderName, matchRange: strictMatch.range)
            }
        }

        // A bare closing ends the text. Without its comma (or for wish phrases)
        // it must open its own sentence so "I wanted to say thank you." and
        // "I hope you have a great day" stay body text.
        let phraseOnlyPattern =
            #"(?is)(?:\b(?:("# + formalLooseClosingPhrases + #"),?|("# + strictClosingPhrases + #"),)|(?:\A|(?<=[.!?])|(?<=\n))\s*\b("# + allClosingPhrases + #")[,.!]?)\s*$"#
        if let phraseMatch = firstMatch(of: phraseOnlyPattern, in: text) {
            let rawPhrase = capture(in: text, from: phraseMatch, at: 1)
                ?? capture(in: text, from: phraseMatch, at: 2)
                ?? capture(in: text, from: phraseMatch, at: 3)
            if let phrase = canonicalClosingPhrase(rawPhrase) {
                return EmailClosingMatch(phrase: phrase, name: nil, matchRange: phraseMatch.range)
            }
        }

        return nil
    }

    static func extractExplicitSignoff(
        from text: String,
        fallbackSenderName: String?
    ) -> EmailClosingMatch? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fullLength = (trimmed as NSString).length

        if let inline = extractInlineClosing(from: trimmed, fallbackSenderName: fallbackSenderName),
           inline.matchRange.location == 0,
           NSMaxRange(inline.matchRange) == fullLength {
            return inline
        }

        let pattern = #"(?is)^((?:"# + allClosingPhrases + #"))[,.!]?(?:\s+(?-i:("# + inlineClosingNamePattern + #"))[.!?]?)?$"#
        guard let match = firstMatch(of: pattern, in: trimmed),
              let phrase = canonicalClosingPhrase(capture(in: trimmed, from: match, at: 1)) else {
            return nil
        }

        let rawName = capture(in: trimmed, from: match, at: 2)
        let name: String?
        if let rawName {
            guard let sanitized = sanitizedSenderName(rawName),
                  isLikelySenderName(sanitized, fallbackSenderName: fallbackSenderName) else {
                return nil
            }
            name = normalizedSenderName(sanitized, fallbackSenderName: fallbackSenderName)
        } else {
            name = nil
        }
        return EmailClosingMatch(phrase: phrase, name: name, matchRange: match.range)
    }

    static func containsClosingCue(_ text: String, fallbackSenderName: String? = nil) -> Bool {
        if extractTrailingClosingBlock(
            from: text,
            allowSingleNewline: true,
            fallbackSenderName: fallbackSenderName
        ) != nil {
            return true
        }
        if extractInlineClosing(from: text, fallbackSenderName: fallbackSenderName) != nil {
            return true
        }
        if matchesStrictCommaFreeClosingCue(in: text, fallbackSenderName: fallbackSenderName) {
            return true
        }
        return matchesStructuralInlineClosingCue(in: text, fallbackSenderName: fallbackSenderName)
    }

    static func hasInlineUnformattedClosing(in text: String) -> Bool {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        let paragraphs = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let lastParagraph = paragraphs.last else { return false }

        // A clean trailing closing block with no preceding body prose in that
        // paragraph is already formatted.
        if let trailing = extractTrailingClosingBlock(from: lastParagraph),
           trailing.matchRange.location == 0 {
            return false
        }

        if let inline = extractInlineClosing(from: lastParagraph, fallbackSenderName: nil) {
            // Standalone bare closing line (e.g. "Best regards,") is only
            // unformatted when glued to prose or followed inline by a name.
            if inline.name != nil || inline.matchRange.location > 0 {
                return true
            }
        }

        return matchesStructuralInlineClosingCue(in: lastParagraph)
    }

    static func isGermanClosingPhrase(_ phrase: String) -> Bool {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.matchesEmailPattern(germanClosingPattern) {
            return true
        }
        if let regex = compoundAndSeparatorRegex {
            let parts = regex.splitParts(in: trimmed)
            if parts.count >= 2 {
                return parts.allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).matchesEmailPattern(germanClosingPattern) }
            }
        }
        return false
    }

    static func canonicalClosingPhrase(_ phrase: String?) -> String? {
        guard let phrase = phrase?.trimmingCharacters(in: .whitespacesAndNewlines),
              !phrase.isEmpty else {
            return nil
        }
        if let abbreviation = closingAbbreviations[phrase.lowercased()] {
            return abbreviation
        }
        return canonicalPhraseCasing(phrase)
    }

    private static let germanGreetingPattern =
        #"^(?:guten\s+(?:morgen|tag|abend|nachmittag)|hallo|moin|grüezi|servus|sehr\s+geehrte|liebe[rs]?\b|"#
        + grussPattern
        + #"\s+(?:gott|dich|euch))"#

    private static func isGermanPhraseForCasing(_ phrase: String) -> Bool {
        isGermanClosingPhrase(phrase) || phrase.matchesEmailPattern(germanGreetingPattern)
    }

    private static func shouldCapitalizeGermanNoun(
        _ lowered: String,
        at index: Int,
        in words: [String],
        isGermanPhrase: Bool
    ) -> Bool {
        guard isGermanPhrase, lowered.matchesEmailPattern(germanPhraseNounPattern) else {
            return false
        }
        if lowered == "morgen" {
            let prev = index > 0 ? normalizedWordToken(words[index - 1]) : nil
            return prev != "bis"
        }
        if lowered == "gute" {
            let prev = index > 0 ? normalizedWordToken(words[index - 1]) : nil
            return prev == "alles"
        }
        return true
    }

    private static let lowercaseClosingWords: Set<String> = [
        "a", "an", "and", "all", "again", "also", "am", "are", "as", "at", "be",
        "best", "bright", "bye", "care", "catch", "cheers", "ciao", "cozy", "day",
        "days", "enjoy", "evening", "fabulous", "fantastic", "festive", "for",
        "from", "fun", "good", "goodbye", "grateful", "gratitude", "great",
        "greetings", "happy", "have", "health", "hello", "holiday", "holidays",
        "hope", "hugs", "in", "joyful", "keep", "kind", "kindest", "later", "looking",
        "forward", "lots", "love", "lovely", "luck", "magical", "many", "memorable",
        "merry", "morning", "much", "my", "next", "nice", "of", "on", "our", "peace",
        "peaceful", "pleasant", "prosperous", "productive", "regards", "relaxing",
        "respectfully", "rest", "restful", "safe", "season", "season's", "seasons",
        "see", "sending", "sincerely", "smooth", "so", "soon", "speak", "splendid",
        "stay", "success", "super", "take", "talk", "terrific", "thank", "thanks",
        "the", "this", "till", "time", "to", "tomorrow", "travels", "trip", "truly",
        "until", "warm", "warmest", "warmly", "week", "weekend", "well", "wish",
        "wishes", "wishing", "with", "wonderful", "year", "years", "you", "your",
        "yours", "aus", "bald", "bei", "beste", "besten", "besinnliche", "bis",
        "bleib", "bleiben", "der", "dich", "die", "ein", "eine", "einen", "einem",
        "entspannte", "entspannten", "entspanntes", "erholsame", "erholsamen",
        "erholsames", "euch", "freundliche", "freundlichen", "frohe", "frohen",
        "frohes", "für", "gesund", "gruß", "gruss", "grüße", "grüsse", "gruesse",
        "gut", "gute", "guten", "gutes", "herzliche", "herzlichen", "im", "in",
        "liebe", "lieber", "mit", "morgen", "noch", "schöne", "schönen", "schönes",
        "sehr", "sie", "sonnige", "tolle", "tollen", "tolles", "und", "viele",
        "vielen", "von", "zu", "amicalement", "bien", "bon", "bonne", "bonnes",
        "cordialement", "de", "et", "merci", "pour", "gracias", "muchas", "saludo",
        "saludos", "un", "y",
    ]

    private static func shouldPreserveInputProperNoun(_ word: String) -> Bool {
        guard word.first?.isUppercase == true,
              word.dropFirst().contains(where: \.isLowercase) else {
            return false
        }
        return !lowercaseClosingWords.contains(normalizedWordToken(word))
    }

    /// Sentence-cases a dictated greeting or closing while keeping German noun
    /// capitalization, Swiss/German spelling ("Grüsse"/"Grüße"), abbreviations,
    /// and capitalized English proper nouns (holidays, weekdays, months, "I").
    static func canonicalPhraseCasing(_ phrase: String) -> String {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let isGermanPhrase = isGermanPhraseForCasing(trimmed)
        let rawWords = trimmed
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        var result: [String] = []
        result.reserveCapacity(rawWords.count)
        for (index, word) in rawWords.enumerated() {
            let lowered = word.lowercased()
            if let abbreviation = closingAbbreviations[lowered] {
                result.append(abbreviation)
                continue
            }
            if index > 0 && shouldPreserveInputProperNoun(word) {
                result.append(word)
                continue
            }
            let keepCapitalized = index == 0
                || shouldCapitalizeGermanNoun(lowered, at: index, in: rawWords, isGermanPhrase: isGermanPhrase)
                || shouldCapitalizeEnglishProperNoun(lowered, at: index, in: rawWords)
            guard keepCapitalized, let first = lowered.first else {
                result.append(lowered)
                continue
            }
            result.append(first.uppercased() + lowered.dropFirst())
        }
        return result.joined(separator: " ")
    }

    static func sanitizedSenderName(_ name: String?) -> String? {
        guard let normalized = name?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[.!?]+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !normalized.isEmpty else {
            return nil
        }
        return normalized
    }

    static func normalizedSenderName(_ name: String?, fallbackSenderName: String?) -> String? {
        if let name = sanitizedSenderName(name) {
            return name
        }
        return fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isLikelySenderName(
        _ name: String,
        fallbackSenderName: String?,
        allowCalendarToken: Bool = false
    ) -> Bool {
        if let fallback = fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallback.isEmpty,
           namesMatch(name, fallback) {
            return true
        }
        let tokens = name.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty, tokens.count <= 4 else { return false }
        var nonParticleTokens: [String] = []
        for (index, token) in tokens.enumerated() {
            if token.range(of: #"^(?-i:[\p{Lu}][\p{L}'’-]*)$"#, options: .regularExpression) != nil {
                nonParticleTokens.append(token)
            } else if index > 0
                && index + 1 < tokens.count
                && senderNameParticles.contains(token.lowercased()) {
                continue
            } else {
                return false
            }
        }
        guard (1...3).contains(nonParticleTokens.count) else { return false }
        if !allowCalendarToken,
           nonParticleTokens.allSatisfy({ nonNameCalendarTokens.contains(normalizedWordToken($0)) }) {
            return false
        }
        if tokens.count >= 2 && nonNameLeadingDeterminers.contains(normalizedWordToken(tokens[0])) {
            return false
        }
        return true
    }

    // MARK: - Structural helpers

    private static func acceptedInlineMatch(
        from match: NSTextCheckingResult,
        in text: String,
        phraseGroup: Int,
        nameGroup: Int,
        fallbackSenderName: String?,
        greetingRecipientName: String?,
        isFormalClosing: Bool,
        allowCalendarTokenSender: Bool = false
    ) -> EmailClosingMatch? {
        guard let phrase = canonicalClosingPhrase(capture(in: text, from: match, at: phraseGroup)),
              let candidateName = sanitizedSenderName(capture(in: text, from: match, at: nameGroup)) else {
            return nil
        }
        let atBoundary = isAtSentenceBoundary(at: match.range.location, in: text)
        let phraseRange = match.range(at: phraseGroup)
        let nameRange = match.range(at: nameGroup)
        let hasCommaBeforeName: Bool
        if phraseRange.location != NSNotFound,
           nameRange.location != NSNotFound,
           nameRange.location >= NSMaxRange(phraseRange) {
            let separator = (text as NSString).substring(
                with: NSRange(location: NSMaxRange(phraseRange), length: nameRange.location - NSMaxRange(phraseRange))
            )
            hasCommaBeforeName = separator.contains(",")
        } else {
            hasCommaBeforeName = false
        }
        guard isAcceptedInlineSenderName(
            candidateName,
            fallbackSenderName: fallbackSenderName,
            greetingRecipientName: greetingRecipientName,
            isFormalClosing: isFormalClosing,
            isAtSentenceBoundary: atBoundary,
            allowCalendarToken: allowCalendarTokenSender && (isFormalClosing || hasCommaBeforeName)
        ) else {
            return nil
        }
        return EmailClosingMatch(
            phrase: phrase,
            name: normalizedSenderName(candidateName, fallbackSenderName: fallbackSenderName),
            matchRange: match.range
        )
    }

    private static func isAcceptedInlineSenderName(
        _ candidateName: String,
        fallbackSenderName: String?,
        greetingRecipientName: String?,
        isFormalClosing: Bool,
        isAtSentenceBoundary: Bool,
        allowCalendarToken: Bool = false
    ) -> Bool {
        guard isLikelySenderName(
            candidateName,
            fallbackSenderName: fallbackSenderName,
            allowCalendarToken: allowCalendarToken
        ) else {
            return false
        }
        if let recipient = greetingRecipientName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recipient.isEmpty,
           namesMatch(candidateName, recipient) {
            guard let fallback = fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !fallback.isEmpty,
                  namesMatch(candidateName, fallback),
                  isFormalClosing,
                  isAtSentenceBoundary else {
                return false
            }
        }
        return true
    }

    private static func isAtSentenceBoundary(at location: Int, in text: String) -> Bool {
        let prefix = (text as NSString).substring(to: location)
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return true }
        return last == "." || last == "!" || last == "?"
    }

    private static func endsWithPostscript(_ text: String) -> Bool {
        firstMatch(of: trailingPostscriptPattern, in: text) != nil
    }

    static func strictCommaFreeClosingName(
        in text: String,
        fallbackSenderName: String? = nil,
        allowCalendarTokenSender: Bool = false
    ) -> String? {
        guard !endsWithPostscript(text) else { return nil }
        let pattern =
            #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*\b(?:"# + strictClosingPhrases + #")\s+(?-i:("# + inlineClosingNamePattern + #"))[.!?]?\s*$"#
        guard let match = firstMatch(of: pattern, in: text),
              let rawName = capture(in: text, from: match, at: 1),
              let name = sanitizedSenderName(rawName),
              isLikelySenderName(
                name,
                fallbackSenderName: fallbackSenderName,
                allowCalendarToken: allowCalendarTokenSender
              ) else {
            return nil
        }
        return name
    }

    static func matchesStrictCommaFreeClosingCue(
        in text: String,
        fallbackSenderName: String? = nil,
        allowCalendarTokenSender: Bool = false
    ) -> Bool {
        strictCommaFreeClosingName(
            in: text,
            fallbackSenderName: fallbackSenderName,
            allowCalendarTokenSender: allowCalendarTokenSender
        ) != nil
    }

    private static func extractStructuralTrailingClosingBlock(
        from text: String,
        allowSingleNewline: Bool = false,
        fallbackSenderName: String? = nil,
        allowWithoutKnownSender: Bool = true,
        allowCalendarTokenSender: Bool = false
    ) -> EmailClosingMatch? {
        let boundary = allowSingleNewline ? #"(?:\n|\A)"# : #"(?:\n\s*\n|\A)"#
        let pattern = #"(?is)"# + boundary + #"\s*([^\n]{2,80})\n[ \t]*([^\n]{1,60})\s*$"#
        guard let match = firstMatch(of: pattern, in: text),
              let rawLine1 = capture(in: text, from: match, at: 1),
              let rawLine2 = capture(in: text, from: match, at: 2)
        else {
            return nil
        }

        let line1 = rawLine1.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidatePhrase = validatedStructuralClosingLine(line1, requireTerminalDelimiter: true) else {
            return nil
        }
        guard let name = sanitizedSenderName(rawLine2),
              isLikelySenderName(
                name,
                fallbackSenderName: fallbackSenderName,
                allowCalendarToken: allowCalendarTokenSender
              )
        else {
            return nil
        }
        if !allowWithoutKnownSender {
            guard let fallback = fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !fallback.isEmpty,
                  namesMatch(name, fallback) else {
                return nil
            }
        }
        return EmailClosingMatch(phrase: canonicalClosingPhrase(candidatePhrase), name: name, matchRange: match.range)
    }

    private static func extractStructuralInlineClosingForKnownSender(
        from text: String,
        fallbackSenderName: String?,
        greetingRecipientName: String?
    ) -> EmailClosingMatch? {
        guard let senderName = fallbackSenderName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !senderName.isEmpty else {
            return nil
        }
        if let recipient = greetingRecipientName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !recipient.isEmpty,
           namesMatch(senderName, recipient) {
            return nil
        }

        let escapedSender = NSRegularExpression.escapedPattern(for: senderName)
        let pattern = #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*([^\n.?!;:]{2,76}),\s+("# + escapedSender + #")[.!?]?\s*$"#
        guard let match = firstMatch(of: pattern, in: text),
              let rawPhrase = capture(in: text, from: match, at: 1),
              let validatedPhrase = validatedStructuralClosingPhrase(rawPhrase, maxWords: 10)
        else {
            return nil
        }

        return EmailClosingMatch(
            phrase: canonicalClosingPhrase(validatedPhrase),
            name: senderName,
            matchRange: match.range
        )
    }

    static func structuralInlineClosingCue(
        in text: String,
        fallbackSenderName: String? = nil,
        allowCalendarTokenSender: Bool = false
    ) -> (range: NSRange, name: String)? {
        guard !endsWithPostscript(text) else { return nil }
        let commaPattern =
            #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*([^\n.?!;:]{2,76}),\s+(?-i:("# + inlineClosingNamePattern + #"))[.!?]?\s*$"#
        if let match = firstMatch(of: commaPattern, in: text),
           let rawPhrase = capture(in: text, from: match, at: 1),
           let rawName = capture(in: text, from: match, at: 2),
           let name = sanitizedSenderName(rawName),
           isLikelySenderName(
            name,
            fallbackSenderName: fallbackSenderName,
            allowCalendarToken: allowCalendarTokenSender
           ),
           validatedStructuralClosingPhrase(rawPhrase, maxWords: 10) != nil {
            return (match.range, name)
        }

        let commaFreePattern =
            #"(?is)(?:\A|(?<=[.!?])|(?<=\n))\s*([^\n.?!;:,]{2,76})\s+(?-i:("# + inlineClosingNamePattern + #"))[.!?]?\s*$"#
        guard let match = firstMatch(of: commaFreePattern, in: text),
              let rawPhrase = capture(in: text, from: match, at: 1),
              let rawName = capture(in: text, from: match, at: 2),
              let name = sanitizedSenderName(rawName),
              isLikelySenderName(name, fallbackSenderName: fallbackSenderName),
              let validated = validatedStructuralClosingPhrase(rawPhrase, maxWords: 10) else {
            return nil
        }

        let phraseWords = validated.split(whereSeparator: \.isWhitespace).map { normalizedWordToken(String($0)) }
        guard let first = phraseWords.first else { return nil }
        let matchesCue = strongCommaFreeClosingOpeners.contains(first)
            || matchesHaveAWishOpener(phraseWords)
        return matchesCue ? (match.range, name) : nil
    }

    static func structuralInlineClosingCueRange(
        in text: String,
        fallbackSenderName: String? = nil,
        allowCalendarTokenSender: Bool = false
    ) -> NSRange? {
        structuralInlineClosingCue(
            in: text,
            fallbackSenderName: fallbackSenderName,
            allowCalendarTokenSender: allowCalendarTokenSender
        )?.range
    }

    private static func matchesStructuralInlineClosingCue(
        in text: String,
        fallbackSenderName: String? = nil
    ) -> Bool {
        structuralInlineClosingCueRange(in: text, fallbackSenderName: fallbackSenderName) != nil
    }

    private static func validatedStructuralClosingLine(
        _ line: String,
        requireTerminalDelimiter: Bool
    ) -> String? {
        guard line.count <= 80 else { return nil }
        guard !EmailSignatureSupport.isStandaloneGreeting(line) else { return nil }
        for prefix in ["- ", "* ", "• "] where line.hasPrefix(prefix) {
            return nil
        }
        if line.rangeOfCharacter(from: CharacterSet(charactersIn: ".?;:")) != nil {
            return nil
        }

        let hasTerminalDelimiter = line.hasSuffix(",") || line.hasSuffix("!")
        let stripped = line
            .replacingOccurrences(of: #"[,!]+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }

        if requireTerminalDelimiter && !hasTerminalDelimiter && !isGermanClosingPhrase(stripped) {
            return nil
        }
        return validatedStructuralClosingPhrase(stripped, maxWords: 12)
    }

    private static func validatedStructuralClosingPhrase(
        _ rawPhrase: String,
        maxWords: Int
    ) -> String? {
        let trimmed = rawPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return nil }
        guard !EmailSignatureSupport.isStandaloneGreeting(trimmed),
              !EmailSignatureSupport.isStandaloneGreeting(trimmed + ",") else {
            return nil
        }
        if trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: ".?;:")) != nil {
            return nil
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= maxWords else { return nil }
        let normalizedWords = words.map(normalizedWordToken)
        guard let first = normalizedWords.first,
              let last = normalizedWords.last
        else {
            return nil
        }
        let hasClosingOpener: Bool
        if closingOpenerWords.contains(first)
            || (first == "liebe" && normalizedWords.dropFirst().contains(where: containsGrussToken)) {
            hasClosingOpener = true
        } else if normalizedWords.count >= 2 {
            let bigram = first + " " + normalizedWords[1]
            hasClosingOpener = closingOpenerBigrams.contains(bigram)
                || matchesGuardedTrigramOpener(normalizedWords)
        } else {
            hasClosingOpener = false
        }
        guard hasClosingOpener,
              !disallowedClosingFinalWords.contains(last)
        else {
            return nil
        }
        return trimmed
    }

    private static func shouldCapitalizeEnglishProperNoun(
        _ lowered: String,
        at index: Int,
        in words: [String]
    ) -> Bool {
        if lowered == "year" || lowered == "year's" || lowered == "years" {
            guard index > 0 else { return false }
            let prev = words[index - 1].lowercased().trimmingCharacters(in: .punctuationCharacters)
            return prev == "new"
        }
        guard capitalizedProperNouns.contains(lowered) else { return false }
        if lowered == "new" {
            guard index + 1 < words.count else { return false }
            let next = words[index + 1].lowercased().trimmingCharacters(in: .punctuationCharacters)
            return next == "year" || next == "year's" || next == "years"
        }
        return true
    }

    private static func normalizedWordToken(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.punctuationCharacters)
            .lowercased()
    }

    private static func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    private struct RegexCacheKey: Hashable {
        let pattern: String
        let optionsRawValue: UInt
    }

    private static let regexCache = OSAllocatedUnfairLock<[RegexCacheKey: NSRegularExpression]>(initialState: [:])

    private static func compileRegex(
        _ pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression? {
        let key = RegexCacheKey(pattern: pattern, optionsRawValue: options.rawValue)
        if let cached = regexCache.withLock({ $0[key] }) {
            return cached
        }
        do {
            let compiled = try NSRegularExpression(pattern: pattern, options: options)
            regexCache.withLock {
                if $0.count >= 128 { $0.removeAll(keepingCapacity: true) }
                $0[key] = compiled
            }
            return compiled
        } catch {
            return nil
        }
    }

    static func firstCapture(
        of pattern: String,
        group: Int,
        in text: String
    ) -> String? {
        guard let match = firstMatch(of: pattern, in: text) else { return nil }
        return capture(in: text, from: match, at: group)
    }

    fileprivate static func firstMatch(
        of pattern: String,
        in text: String
    ) -> NSTextCheckingResult? {
        guard let regex = compileRegex(pattern, options: [.caseInsensitive]) else {
            return nil
        }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    private static func capture(
        in text: String,
        from match: NSTextCheckingResult,
        at index: Int
    ) -> String? {
        guard match.numberOfRanges > index else { return nil }
        let range = match.range(at: index)
        guard range.location != NSNotFound else { return nil }
        return (text as NSString).substring(with: range)
    }
}

private extension String {
    func matchesEmailPattern(_ pattern: String) -> Bool {
        EmailClosingGrammar.firstMatch(of: pattern, in: self) != nil
    }
}

private extension NSRegularExpression {
    func splitParts(in text: String) -> [String] {
        let nsText = text as NSString
        let matches = matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return [text] }
        var parts: [String] = []
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                parts.append(nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            cursor = NSMaxRange(match.range)
        }
        if cursor < nsText.length {
            parts.append(nsText.substring(from: cursor))
        }
        return parts
    }
}
