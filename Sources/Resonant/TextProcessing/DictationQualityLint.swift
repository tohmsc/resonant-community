import Foundation

enum DictationQualityIssue: String, CaseIterable, Sendable, Equatable {
    case collapsedWordRun = "collapsed_word_run"
    case malformedEmailClosing = "malformed_email_closing"
    case numericIdiom = "numeric_idiom"
    case unformattedEmailEnvelope = "unformatted_email_envelope"
    case longUnstructuredText = "long_unstructured_text"
    case assistantArtifact = "assistant_artifact"
    case parallelClauseContentDeletion = "parallel_clause_content_deletion"
    /// The candidate fused a run of the original's words into one token.
    case wordBoundaryFused = "word_boundary_fused"
}

/// Conservative acceptance gate for cloud cleanup. Repeated clause frames
/// often describe parallel facts ("I don't see X, I don't see Y"); deleting
/// either distinctive slot is data loss, not cleanup. The detector exempts
/// dash-marked interruptions/restarts. A candidate that fuses a run of the
/// original's words into one token is rejected too: no cleanup removes the
/// spaces from a sentence.
enum DictationCleanupCandidateGate {
    struct Decision: Sendable, Equatable {
        let text: String
        let issue: DictationQualityIssue?
        /// Fused spans `WordBoundaryGuard` found in the candidate. Text-free.
        var wordBoundaryFusedSpanCount: Int = 0

        var accepted: Bool { issue == nil }

        func applying(to cleanup: DictationQualityTrace.Cleanup) -> DictationQualityTrace.Cleanup {
            guard let issue else { return cleanup }
            var cleanup = cleanup
            cleanup.status = .fallbackLocal
            cleanup.accepted = false
            cleanup.fallbackReason = issue.rawValue
            cleanup.wordBoundaryFusedSpanCount += wordBoundaryFusedSpanCount
            if !cleanup.qualityIssues.contains(issue.rawValue) {
                cleanup.qualityIssues.append(issue.rawValue)
            }
            return cleanup
        }
    }

    private struct Clause {
        let text: String
        let separatorAfter: String
    }

    private static let clauseSeparator = try! NSRegularExpression(
        pattern: #"(?:[,;.!?…\n]+|[—–]|--+)"#
    )
    private static let discourseOpeners: Set<String> = [
        "so", "and", "but", "also", "then", "plus", "well",
    ]
    private static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "i", "we", "you", "he", "she",
        "it", "they", "me", "my", "our", "your", "his", "her", "their", "is", "am",
        "are", "was", "were", "be", "been", "being", "to", "of", "for", "in", "on",
        "at", "by", "with", "from", "as", "that", "this", "these", "those", "do",
        "does", "did", "don", "t", "not", "have", "has", "had", "will", "would",
        "can", "could", "should", "may", "might", "must",
    ]

    static func resolve(original: String, candidate: String) -> Decision {
        let fusedSpanCount = WordBoundaryGuard.fusedSpanCount(before: original, after: candidate)
        if fusedSpanCount > 0 {
            return Decision(
                text: original,
                issue: .wordBoundaryFused,
                wordBoundaryFusedSpanCount: fusedSpanCount
            )
        }
        guard deletesDistinctiveParallelClauseContent(
            original: original,
            candidate: candidate
        ) else {
            return Decision(text: candidate, issue: nil)
        }
        return Decision(text: original, issue: .parallelClauseContentDeletion)
    }

    private static func deletesDistinctiveParallelClauseContent(
        original: String,
        candidate: String
    ) -> Bool {
        let clauses = splitClauses(original)
        guard clauses.count >= 2 else { return false }
        let candidateTokens = Set(contentTokens(candidate))

        for index in 0..<(clauses.count - 1) {
            let first = clauses[index]
            let second = clauses[index + 1]
            guard !isInterruptionSeparator(first.separatorAfter) else { continue }

            let firstTokens = frameTokens(first.text)
            let secondTokens = frameTokens(second.text)

            let prefixCount = commonPrefixCount(firstTokens, secondTokens)
            // Subject+verb frames ("we need X, we need Y") are already a
            // strong parallel-clause signal. One shared token is too broad,
            // but requiring three leaves this common enumeration shape open.
            guard prefixCount >= 2 else { continue }

            let firstSlot = Set(contentTokens(Array(firstTokens.dropFirst(prefixCount))))
            let secondSlot = Set(contentTokens(Array(secondTokens.dropFirst(prefixCount))))
            let firstDistinctive = firstSlot.subtracting(secondSlot)
            let secondDistinctive = secondSlot.subtracting(firstSlot)
            guard !firstDistinctive.isEmpty, !secondDistinctive.isEmpty else { continue }

            let firstDropped = firstDistinctive.isDisjoint(with: candidateTokens)
            let secondDropped = secondDistinctive.isDisjoint(with: candidateTokens)
            if firstDropped || secondDropped {
                return true
            }
        }
        return false
    }

    private static func splitClauses(_ text: String) -> [Clause] {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = clauseSeparator.matches(in: text, range: fullRange)
        var clauses: [Clause] = []
        var start = text.startIndex

        for match in matches {
            guard let separatorRange = Range(match.range, in: text) else { continue }
            let clauseText = String(text[start..<separatorRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clauseText.isEmpty {
                clauses.append(Clause(
                    text: clauseText,
                    separatorAfter: String(text[separatorRange])
                ))
            }
            start = separatorRange.upperBound
        }

        let tail = String(text[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            clauses.append(Clause(text: tail, separatorAfter: ""))
        }
        return clauses
    }

    private static func frameTokens(_ text: String) -> [String] {
        var tokens = tokens(text)
        while let first = tokens.first, discourseOpeners.contains(first) {
            tokens.removeFirst()
        }
        return tokens
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func contentTokens(_ text: String) -> [String] {
        contentTokens(tokens(text))
    }

    private static func contentTokens(_ tokens: [String]) -> [String] {
        tokens.filter { !stopwords.contains($0) }
    }

    private static func commonPrefixCount(_ lhs: [String], _ rhs: [String]) -> Int {
        var count = 0
        while count < lhs.count, count < rhs.count, lhs[count] == rhs[count] {
            count += 1
        }
        return count
    }

    private static func isInterruptionSeparator(_ separator: String) -> Bool {
        separator.contains("—") || separator.contains("–") || separator.contains("--")
    }
}

enum DictationQualityMode: String, Sendable, Equatable {
    case verbatim
    case clean
    case polished
    case structured
}

struct DictationQualityPolicy: Sendable, Equatable {
    let mode: DictationQualityMode

    var allowsLocalRepairs: Bool {
        mode != .verbatim
    }

    var allowsCloudRepair: Bool {
        switch mode {
        case .polished, .structured:
            return true
        case .verbatim, .clean:
            return false
        }
    }
}

struct DictationQualityLintResult: Sendable, Equatable {
    let issues: [DictationQualityIssue]
    let policy: DictationQualityPolicy

    var issueCodes: [String] {
        issues.map(\.rawValue)
    }

    var requiresRepair: Bool {
        !issues.isEmpty
    }
}

enum DictationQualityLint {
    private static var emailClosingPhrases: String {
        EmailClosingGrammar.malformedClosingPhrases
    }

    /// - Parameters:
    ///   - language: The dictation language setting, for the collapsed-run
    ///     check's word decisions.
    ///   - knownTerms: The user's dictionary terms and names on screen.
    static func evaluate(
        originalTranscript: String,
        candidateText: String,
        profile: CloudProcessingSupport.CleanupPromptProfile,
        appKey: String?,
        surfaceKind: String?,
        language: String? = nil,
        knownTerms: [String] = []
    ) -> DictationQualityLintResult {
        let original = originalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = candidateText.trimmingCharacters(in: .whitespacesAndNewlines)
        let policy = qualityPolicy(
            text: candidate,
            profile: profile,
            appKey: appKey,
            surfaceKind: surfaceKind
        )
        guard !candidate.isEmpty else {
            return DictationQualityLintResult(issues: [], policy: policy)
        }

        var issues: [DictationQualityIssue] = []

        if policy.allowsLocalRepairs,
           containsCollapsedWordRun(candidate, language: language, knownTerms: knownTerms) {
            issues.append(.collapsedWordRun)
        }
        if containsAssistantArtifact(candidate, original: original) {
            issues.append(.assistantArtifact)
        }
        if containsNumericIdiom(candidate) {
            issues.append(.numericIdiom)
        }
        if let issue = DictationCleanupCandidateGate.resolve(
            original: original,
            candidate: candidate
        ).issue {
            issues.append(issue)
        }
        if profile == .emailFull || appKey == "email" || surfaceKind == "email" {
            if containsMalformedEmailClosing(candidate) {
                issues.append(.malformedEmailClosing)
            } else if containsUnformattedEmailEnvelope(candidate) {
                issues.append(.unformattedEmailEnvelope)
            }
        }
        if policy.mode == .structured,
           shouldStructureLongText(candidate, profile: profile, appKey: appKey, surfaceKind: surfaceKind) {
            issues.append(.longUnstructuredText)
        }

        var unique: [DictationQualityIssue] = []
        for issue in issues where !unique.contains(issue) {
            unique.append(issue)
        }
        return DictationQualityLintResult(issues: unique, policy: policy)
    }

    /// A run segmentation can split, or a letters-only token too long to be
    /// one word. The second catches fused runs segmentation cannot fix (an
    /// unknown name inside, or a language its English word list misses);
    /// the bound is the one past which the spell checker is not asked.
    private static func containsCollapsedWordRun(_ text: String, language: String?, knownTerms: [String]) -> Bool {
        WordBoundaryGuard.longestSpacedScriptLetterToken(in: text)
            > SpellCheckSerialization.maximumCheckableWordLength
            || CollapsedRunRepair.repair(text, language: language, knownTerms: knownTerms) != text
    }

    /// Deterministic repairs of a cleanup candidate. They run after the
    /// post-processing pipeline and its per-stage guard, on text a cloud
    /// model may have written, so they get the same language and terms as
    /// the pipeline's repairs and the same word-boundary check as a stage.
    static func applyLocalRepairs(
        to text: String,
        original: String? = nil,
        policy: DictationQualityPolicy,
        language: String? = nil,
        knownTerms: [String] = []
    ) -> String {
        guard policy.allowsLocalRepairs else { return text }

        var repaired = text
        repaired = CollapsedRunRepair.repair(repaired, language: language, knownTerms: knownTerms)
        repaired = FragmentedWordRepair.repair(repaired, language: language)
        repaired = repairNumericIdioms(repaired)
        repaired = stripAssistantArtifactLabels(repaired, original: original)
        return WordBoundaryGuard.restore(
            before: text,
            after: repaired,
            policy: .stage(language: language, knownTerms: knownTerms)
        ).text
    }

    private static func qualityPolicy(
        text: String,
        profile: CloudProcessingSupport.CleanupPromptProfile,
        appKey: String?,
        surfaceKind: String?
    ) -> DictationQualityPolicy {
        let kind = surfaceKind ?? appKey
        if isVerbatimContext(appKey: appKey, surfaceKind: kind) {
            return DictationQualityPolicy(mode: .verbatim)
        }
        if profile == .message || appKey == "chat" || kind == "chat" || kind == "social" {
            return DictationQualityPolicy(mode: .clean)
        }
        if profile == .emailFull || appKey == "email" || kind == "email" {
            return DictationQualityPolicy(mode: .polished)
        }
        if shouldStructureLongText(text, profile: profile, appKey: appKey, surfaceKind: kind) {
            return DictationQualityPolicy(mode: .structured)
        }
        if kind == "docs" || kind == "task" || kind == "form" || kind == "browser" {
            return DictationQualityPolicy(mode: .polished)
        }
        return DictationQualityPolicy(mode: .clean)
    }

    private static func isVerbatimContext(appKey: String?, surfaceKind: String?) -> Bool {
        let verbatimKinds: Set<String> = ["code", "terminal", "search"]
        if let appKey, verbatimKinds.contains(appKey) {
            return true
        }
        if let surfaceKind, verbatimKinds.contains(surfaceKind) {
            return true
        }
        return false
    }

    private static func repairNumericIdioms(_ text: String) -> String {
        var repaired = text
        let replacements: [(String, String)] = [
            (#"\b1\s+last\s+time\b"#, "one last time"),
            (#"\b1\s+more\s+time\b"#, "one more time"),
            (#"\b1\s+more\s+thing\b"#, "one more thing"),
            (#"\b1\s+final\s+(thing|question|point|note|ask|thought|idea|favor|detail|pass|look|review)\b"#, "one final $1"),
            (#"\b1\s+quick\s+(thing|question|point|note|ask|thought|idea|favor|detail|pass|look|review)\b"#, "one quick $1"),
            (#"\b1\s+small\s+(thing|question|point|note|ask|thought|idea|favor|detail|pass|look|review)\b"#, "one small $1"),
            (#"\b1\s+other\s+(thing|question|point|note|ask|thought|idea|favor|detail|pass|look|review)\b"#, "one other $1"),
            (#"\b1\s+last\s+(thing|question|point|note|ask|thought|idea|favor|detail|pass|look|review)\b"#, "one last $1")
        ]

        for (pattern, replacement) in replacements {
            repaired = repaired.replacingOccurrences(
                of: pattern,
                with: replacement,
                options: [.regularExpression, .caseInsensitive]
            )
        }
        return repaired
    }

    private static let assistantArtifactLabelPattern =
        #"(?is)^\s*(?:here(?:['’]s| is)\s+(?:the|a|your)\s+(?:cleaned|corrected|edited|revised|final)\s+(?:message|text|email|version)|cleaned text|cleaned message|final version)\s*[:\n]\s*"#
    private static let assistantArtifactLabelRegex = try? NSRegularExpression(pattern: assistantArtifactLabelPattern)
    private static let assistantArtifactPattern =
        #"(?is)^\s*(?:here(?:['’]s| is)\s+(?:the|a|your)\s+(?:cleaned|corrected|edited|revised|final)\s+(?:message|text|email|version)|cleaned text:|cleaned message:|final version:)"#
    private static let assistantArtifactRegex = try? NSRegularExpression(pattern: assistantArtifactPattern)

    private static func stripAssistantArtifactLabels(_ text: String, original: String? = nil) -> String {
        guard let regex = assistantArtifactLabelRegex else {
            return text
        }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) else {
            return text
        }
        let matchedPrefix = nsText.substring(with: match.range)
        let stripped = nsText.substring(from: NSMaxRange(match.range))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return text }
        if let original,
           CloudProcessingSupport.speakerOwnsLeadingEditorialPrefix(matchedPrefix, original: original),
           !CloudProcessingSupport.isDuplicatedEditorialPrefix(matchedPrefix, tail: stripped, original: original) {
            return text
        }
        return stripped
    }

    private static func containsMalformedEmailClosing(_ text: String) -> Bool {
        text.matches(
            #"(?is)\b(?:"# + emailClosingPhrases + #")\s+to\s+(?-i:[\p{Lu}][\p{L}'-]{1,30}(?:\s+[\p{Lu}][\p{L}'-]{1,30}){0,2})[.!?]?\s*$"#
        )
    }

    private static func containsUnformattedEmailEnvelope(_ text: String) -> Bool {
        if EmailSignatureSupport.hasInlineUnformattedClosing(in: text) {
            return true
        }
        let hasInlineUnseparatedGreeting = text.matches(
            #"(?is)^\s*(?:"# + EmailSignatureSupport.primaryGreetingWords + #")\b[^\n]{0,100}[,.][ \t]+\S"#
        )
        let hasClosing = EmailSignatureSupport.containsClosingCue(text)
        return hasInlineUnseparatedGreeting && hasClosing
    }

    private static func containsNumericIdiom(_ text: String) -> Bool {
        text.matches(
            #"(?is)\b1\s+(?:(?:last|more)\s+time|(?:more|final|quick|small|other|last)\s+(?:thing|question|point|note|ask|thought|idea|favor|detail|pass|look|review))\b"#
        )
    }

    private static func containsAssistantArtifact(_ text: String, original: String) -> Bool {
        guard let regex = assistantArtifactRegex else {
            return false
        }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)) else {
            return false
        }
        let matchedPrefix = nsText.substring(with: match.range)
        let origNS = original as NSString
        return regex.firstMatch(in: original, range: NSRange(location: 0, length: origNS.length)) == nil
            && !CloudProcessingSupport.speakerOwnsLeadingEditorialPrefix(matchedPrefix, original: original)
    }

    private static func shouldStructureLongText(
        _ text: String,
        profile: CloudProcessingSupport.CleanupPromptProfile,
        appKey: String?,
        surfaceKind: String?
    ) -> Bool {
        if profile == .message || profile == .emailFragment {
            return false
        }

        let blockedKinds: Set<String> = ["chat", "social", "code", "terminal", "search"]
        if let appKey, blockedKinds.contains(appKey) {
            return false
        }
        if let surfaceKind, blockedKinds.contains(surfaceKind) {
            return false
        }

        let words = text.split(whereSeparator: \.isWhitespace)
        guard words.count >= 70 || text.count >= 420 else {
            return false
        }
        guard !text.contains("\n\n"),
              !text.matches(#"(?m)^\s*(?:[-*]|•)\s+\S"#)
        else {
            return false
        }

        let sentenceCount = sentenceCount(in: text)
        return sentenceCount >= 4
    }

    private static func sentenceCount(in text: String) -> Int {
        var count = 0
        text.enumerateSubstrings(
            in: text.startIndex..<text.endIndex,
            options: [.bySentences, .substringNotRequired]
        ) { _, range, _, _ in
            if !String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                count += 1
            }
        }
        return count
    }
}

private extension String {
    func matches(_ pattern: String) -> Bool {
        range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
