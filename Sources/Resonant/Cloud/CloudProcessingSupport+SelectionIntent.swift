import Foundation

// MARK: - Selection intent

/// Decides what the user meant when they spoke while text was selected.
///
/// Spoken edit instructions are open-ended ("I don't wanna say ten companies,
/// just say companies"), so a regex allowlist cannot cover them. The local
/// rules only flag likely instructions. The cloud model sees the selection and
/// makes the final call either way (`intentMode: "auto"`).
///
/// There is no local "replace" rule: word overlap cannot tell re-spoken text
/// from an instruction that names the selected words ("avoid mentioning John
/// and Tuesday"), and a wrong replace pastes the instruction over the text.
extension CloudProcessingSupport {
    enum SelectionIntentDecision: Equatable {
        /// The speech is an instruction about the selection.
        case edit(reason: String)
        /// Nothing to send (empty speech): type as usual.
        case replace(reason: String)
        /// Not clear locally; ask the cloud model.
        case ask(reason: String)

        var analyticsValue: String {
            switch self {
            case .edit: "edit"
            case .replace: "replace"
            case .ask: "ask"
            }
        }

        var reason: String {
            switch self {
            case .edit(let reason), .replace(let reason), .ask(let reason): reason
            }
        }
    }

    static func selectionIntent(transcript: String, selectedText: String) -> SelectionIntentDecision {
        let normalized = transcript
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !normalized.isEmpty else { return .replace(reason: "empty") }
        guard SelectionTransformSupport.hasTransformableSelectedText(selectedText) else {
            return .replace(reason: "empty_selection")
        }

        let command = strippingSpokenCommandLeadIn(normalized)
        if let reason = spokenEditInstructionReason(command, selectedText: selectedText) {
            return .edit(reason: reason)
        }
        if looksLikeSelectionTransformCommand(command) {
            // A leading edit verb alone is not enough: "Fix the login bug
            // before Friday" is dictation. It counts when it points at the text
            // or is a short bare command ("Summarize.", "Translate to German.").
            if refersToSelectedTextEarly(command) || normalizeWordCount(command) <= 4 {
                return .edit(reason: "edit_verb")
            }
            return .ask(reason: "edit_verb_without_target")
        }
        if isSingleURLToken(selectedText) {
            return .replace(reason: "url_selection_open_phrasing")
        }
        return .ask(reason: "open_phrasing")
    }

    private static func isSingleURLToken(_ selectedText: String) -> Bool {
        let trimmed = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace) else {
            return false
        }
        if trimmed.range(
            of: #"^(?:https?://|www\.)\S+$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        return trimmed.contains("/") && CleanupFactGuard.containsURLOrDomain(trimmed)
    }

    /// Drops fillers and politeness that precede spoken commands:
    /// "Um, okay, so can you make this shorter?" → "make this shorter?".
    static func strippingSpokenCommandLeadIn(_ text: String) -> String {
        let leadIn = #"^(?:(?:um+|uh+|erm|hmm|okay|ok|so|alright|all right|right|hey|now|and|then|oh|well|yeah|please|just|actually|go ahead and|can you|could you|would you|will you|can we|could we|let's|i want you to|i'd like you to|i would like you to)\b[\s,.!?]*)+"#
        var working = text
        while let range = working.range(of: leadIn, options: [.regularExpression, .caseInsensitive]),
              range.lowerBound == working.startIndex,
              !range.isEmpty {
            let remainder = String(working[range.upperBound...])
            guard !remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { break }
            working = remainder
        }
        return working.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Words that point at the selected text or a part of it.
    private static let selectedTextReference = #"this|it|that|these|those|them|everything|all of it|selected text|the (?:text|selection|selected text|sentence|sentences|paragraph|paragraphs|line|lines|word|words|wording|phrase|bullet|bullets|bullet points|list|title|heading|headings|header|intro|introduction|opening|ending|conclusion|closing|greeting|sign[\s-]?off|subject(?: line)?|tone|grammar|spelling|typos?|punctuation|formatting|capitali[sz]ation|order|first|second|third|fourth|last|final|next|previous|other)|all (?:the |of the )?(?:em|en)?[\s-]?dash(?:es)?|(?:em|en)[\s-]?dash(?:es)?|line breaks?|emojis?|typos|grammar|spelling|punctuation|filler|jargon|exclamation(?: marks?| points?)?|hashtags?|(?:a |an )?(?:greeting|sign[\s-]?off|subject line|title|heading|intro|summary|tl;?dr|call to action|cta)"#

    private static func refersToSelectedTextEarly(_ command: String) -> Bool {
        command.matches(
            #"^\S+(?:\s+\S+){0,2}?\s+(?:all\s+)?(?:"# + selectedTextReference + #")\b"#,
            options: [.caseInsensitive]
        )
    }

    private static func normalizeWordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }

    /// Qualities of writing that "more …" / "less …" fragments can ask for.
    private static let writingQuality = #"formal|informal|casual|concise|direct|friendly|professional|polite|detailed|confident|assertive|personal|technical|playful|serious|positive|neutral|enthusiastic|salesy|robotic|stiff|wordy|aggressive|passive|clear|specific|human|natural|polished|warm|cold|emotional|persuasive|diplomatic|apologetic|urgent|punchy|readable|empathetic|upbeat|blunt|jargon|corporate|fluff|hedging|exclamation(?: marks?| points?)?|emojis?"#

    private static let spokenLanguageNames = #"english|german|deutsch|spanish|french|italian|portuguese|dutch|polish|swedish|danish|norwegian|finnish|czech|greek|turkish|russian|ukrainian|arabic|hebrew|hindi|japanese|chinese|mandarin|korean|englisch|spanisch|französisch|italienisch"#

    /// Instruction shapes the allowlist in `looksLikeSelectionTransformCommand`
    /// misses. Each needs either an explicit reference to the selected text or a
    /// shape that ordinary dictation does not take.
    private static func spokenEditInstructionReason(_ command: String, selectedText: String) -> String? {
        let options: NSRegularExpression.Options = [.caseInsensitive]
        let wholeFragment = #"[\s.!?]*$"#

        // Bare style fragments: "Shorter.", "More formal.", "A bit warmer please."
        // and verb-only "make ..." style commands ("make shorter", "make longer").
        if command.matches(
            #"^(?:(?:much|a bit|a little|slightly|even|way|bit)\s+)?(?:short(?:er)?|long(?:er)?|simpler|clearer|warmer|friendlier|punchier|tighter|crisper|snappier|softer|stronger|smoother|formal|informal|casual|professional|concise|polite|politer|(?:more|less)\s+(?:"# + writingQuality + #"))(?:,?\s+please)?"# + wholeFragment,
            options: options
        ) || command.matches(
            #"^make\s+(?:(?:this|it|that|them|these|the\s+(?:text|selection|message|email))\s+)?(?:(?:a\s+bit|a\s+little|much|slightly|even|way|bit)\s+)?(?:short(?:er)?|long(?:er)?|simpler|clearer|warmer|friendlier|punchier|tighter|crisper|snappier|softer|stronger|smoother|formal|informal|casual|professional|concise|polite|politer|better|readable|to\s+the\s+point|(?:more|less)\s+(?:"# + writingQuality + #"))(?:,?\s+please)?"# + wholeFragment,
            options: options
        ) {
            return "style_fragment"
        }

        // "In Spanish." / "To German please."
        if command.matches(#"^(?:in|into|to|auf)\s+(?:"# + spokenLanguageNames + #")(?:\s+please)?"# + wholeFragment, options: options) {
            return "language_fragment"
        }

        if command.matches(#"^(?:tl;?\s?dr|all caps|bullet points|bulleted list|numbered list|one line|one sentence|one paragraph|unbullet|remove line breaks?|remove bullet(?: points?|s)?|plain english)(?:\s+(?:this|it|please))?"# + wholeFragment, options: options)
            || command.matches(
                #"^(?:make|turn|convert|format|reformat|put|join|merge|combine)\s+(?:(?:this|it|that|them|these|the\s+(?:text|selection))\s+)?(?:(?:into|in|as|to)\s+)?(?:(?:a|an|one)\s+|a\s+single\s+)?(?:bullet(?:ed)?\s*(?:points?|list)|bullets?|numbered\s*list|one[\s-]?liner|single\s+(?:sentence|paragraph)|paragraph|table|haiku|tweet|checklist|summary|tl;?\s?dr)(?:,?\s+please)?[\s.!?]*$"#,
                options: options
            ) {
            return "format_fragment"
        }

        // An edit verb aimed straight at the text: "remove all em dashes",
        // "delete the second paragraph", "fix typos", "sort these".
        let editVerb = #"rewrite|reword|rephrase|edit|polish|proofread|fix|correct|improve|shorten|condense|summari[sz]e|expand|elaborate|simplify|clarify|translate|convert|clean|tighten|trim|cut|remove|delete|drop|add|insert|append|prepend|replace|swap|switch|change|rename|sort|alphabeti[sz]e|number|split|merge|combine|join|reorder|restructure|reorganize|bold|italici[sz]e|underline|soften|strengthen|spell[\s-]?check|capitali[sz]e|bullet(?:ize)?"#
        if command.matches(
            #"^(?:"# + editVerb + #")(?:\s+(?:up|out|down|on|off|in|over))?\s+(?:all\s+(?:the\s+)?|every\s+)?(?:"# + selectedTextReference + #")\b"#,
            options: options
        ) {
            return "edit_verb_target"
        }

        // Replies and derived pieces: "respond to this politely",
        // "answer this email and say yes", "write a subject line for this".
        if command.matches(#"^(?:respond|reply|answer)\s+(?:to\s+)?(?:this|it|that|them|the (?:email|message|question|comment|post))\b"#, options: options)
            || command.matches(#"^write\s+(?:it|this)\s+as\b"#, options: options)
            || command.matches(#"^(?:write|give me|draft|suggest)\s+(?:a|an|the)\s+[\p{L}\s-]{1,30}?\s*(?:for|to|of|from|version of)\s+(?:this|it|that)\b"#, options: options)
            || command.matches(#"^give me\s+(?:a|an)\s+(?:shorter|longer|one[\s-]line|simpler|cleaner|tighter|better|more \p{L}+|less \p{L}+)\s+version\b"#, options: options) {
            return "derived_text"
        }

        // Directions about wording: "instead of we, say I", "use partner
        // instead of client", "don't mention the price", "change it instead of high to dear".
        if command.matches(#"\binstead of\b.{1,60}\b(?:say|use|write|call|put|make\s+it)\b"#, options: options)
            || command.matches(#"^(?:change|replace|swap|switch)\s+(?:it|this|that)\s+instead\s+of\b"#, options: options)
            || command.matches(#"^(?:use|say|write|call it)\b.{1,60}\binstead of\b"#, options: options)
            || insteadOfToTargetIsSelected(command, selectedText: selectedText)
            || negatedWordingTargetIsSelected(command, selectedText: selectedText)
            || commaSeparatedInsteadTargetIsSelected(command, selectedText: selectedText)
            || command.matches(#"^(?:i don't|i do not|i didn't)\s+(?:want|wanna|like)\b.{0,80}\b(?:just|instead)\s+(?:say|use|write|call)\b"#, options: options)
            || command.matches(#"^say (?:it|this|that)\b"#, options: options)
            || command.matches(#"^use\s+(?:simpler|plainer|shorter|fewer|more|less|easier|bigger|smaller|active|passive)\b"#, options: options) {
            return "wording_direction"
        }

        // Structure and length directions: "lead with the results", "keep it
        // under 50 words", "make the first sentence a question".
        if command.matches(#"^(?:lead|open|end|close)\s+with\b"#, options: options)
            || command.matches(#"^keep\s+(?:it|this|them|each|the\s+\p{L}+)\s+(?:under|below|within|to|short|brief|simple|tight|concise|shorter|big|vague|general|professional|casual|formal|friendly)\b"#, options: options)
            || command.matches(#"^make\s+(?:it|this|them|these)\s+sound\b"#, options: options)
            || command.matches(#"^make\s+the\s+(?:tone|wording|language|first|second|third|last|opening|ending|intro|title|heading|subject|greeting|sign[\s-]?off|bullets?|list|sentences?|paragraphs?)\b"#, options: options)
            || command.matches(#"^make\s+(?:it|this|them|these)\s+(?:a|an)\s+(?:bullet(?:ed)?|numbered|one[\s-]liner|single|tweet|table|list|paragraph|haiku|question)\b"#, options: options)
            || command.matches(#"^put\s+(?:these|them|this|it)\s+(?:in|into)\b"#, options: options)
            || command.matches(#"^(?:this|it)\s+(?:is|sounds|reads|feels)\s+(?:too|a bit|kind of|way)\s+[\p{L}-]+[,.;]?\s+(?:make|cut|shorten|fix|change|rewrite|tone)\b"#, options: options) {
            return "structure_direction"
        }

        // German: "mach das kürzer", "übersetze das ins Englische".
        let germanComparative = #"kürzer|länger|formeller|lockerer|freundlicher|einfacher|klarer|höflicher|besser|professioneller|knapper|präziser|verständlicher|direkter|persönlicher|netter"#
        if command.matches(#"^(?:bitte\s+)?(?:übersetz|kürz|korrigier|umformulier|formulier|verbesser)\p{L}*\s+(?:das|es|den text|diesen text|dies)\b"#, options: options)
            || command.matches(#"^(?:bitte\s+)?(?:mach|schreib)\p{L}*\s+(?:das|es|den text)\s+(?:(?:etwas|bitte|noch|viel)\s+)?(?:"# + germanComparative + #"|um|neu)\b"#, options: options)
            || command.matches(#"^(?:bitte\s+)?fass\s+(?:das|es|den text)\s+zusammen\b"#, options: options)
            || command.matches(#"^(?:"# + germanComparative + #")(?:,?\s+bitte)?"# + wholeFragment, options: options) {
            return "german_instruction"
        }

        // Substitutions that name text from the selection (including ASR
        // homophones like "high" for "Hi"): "change Tuesday to Wednesday" only
        // counts when "Tuesday" (or its homophone) is actually selected.
        if let target = substitutionTarget(command),
           SelectionTransformSupport.findPhoneticTargetRange(for: target, in: selectedText) != nil {
            return "substitution"
        }

        // Catch remaining deterministic mechanical commands (e.g. "sort alphabetically",
        // "title case") so they classify as .edit before falling back to .ask/.replace.
        if SelectionTransformSupport.matchesMechanicalFastPathCommand(command, selectedText: selectedText) {
            return "mechanical_fast_path"
        }

        return nil
    }

    /// "Instead of high, dear" counts as an edit only when the target is in `selectedText`.
    private static func commaSeparatedInsteadTargetIsSelected(_ command: String, selectedText: String) -> Bool {
        let pattern = #"^instead\s+of\s+["“']?(.{1,30}?)["”']?\s*,\s*["“']?\S+(?:\s+\S+){0,2}["”']?[\s.!?]*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range(at: 1), in: command) else {
            return false
        }
        let target = command[range].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard target.count >= 2 else { return false }
        return SelectionTransformSupport.findPhoneticTargetRange(for: target, in: selectedText) != nil
    }

    /// "Instead of high to dear" counts as an edit only when the target is in `selectedText`.
    private static func insteadOfToTargetIsSelected(_ command: String, selectedText: String) -> Bool {
        let pattern = #"^instead\s+of\s+["“']?(.{1,30}?)["”']?\s+to\s+["“']?\S+(?:\s+\S+){0,2}["”']?[\s.!?]*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range(at: 1), in: command) else {
            return false
        }
        let target = command[range].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard target.count >= 2 else { return false }
        return SelectionTransformSupport.findPhoneticTargetRange(for: target, in: selectedText) != nil
    }

    /// "Don't mention the price" is an edit only when the price is in the
    /// selection; "Don't use the staging server" is ordinary dictation.
    private static func negatedWordingTargetIsSelected(_ command: String, selectedText: String) -> Bool {
        let pattern = #"^(?:don't|do not|dont|never)\s+(?:say|mention|use|call|write|include|repeat)\s+(?:the\s+|a\s+|an\s+|that\s+|any\s+)?["“']?([\p{L}\p{N}][\p{L}\p{N}'-]{2,})"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range(at: 1), in: command) else {
            return false
        }
        return SelectionTransformSupport.findPhoneticTargetRange(for: String(command[range]), in: selectedText) != nil
    }

    private static func substitutionTarget(_ command: String) -> String? {
        let pattern = #"^(?:change|replace|swap|switch|rename|turn)\s+(?:the word\s+|the name\s+)?["“']?(.{1,40}?)["”']?\s+(?:to|with|for|into|by)\s+\S"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range(at: 1), in: command) else {
            return nil
        }
        let target = command[range].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // "change of plans" and "replace it with" are not substitutions of selected text.
        guard target.count >= 2,
              !target.matches(#"^(?:of|it|this|that|them|these|me|us)$"#, options: [.caseInsensitive]) else {
            return nil
        }
        return target
    }
}

private extension String {
    func matches(_ pattern: String, options: NSRegularExpression.Options = []) -> Bool {
        (try? NSRegularExpression(pattern: pattern, options: options))?
            .firstMatch(in: self, range: NSRange(startIndex..., in: self)) != nil
    }
}
