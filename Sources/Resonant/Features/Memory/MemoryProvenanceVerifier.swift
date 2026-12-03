import Foundation

/// Participant metadata from an allowlisted `MemoryExtractionRequest`, used strictly
/// to ground extracted claim owners and mentions without fabricating unreferenced identities.
struct MemoryExtractionParticipant: Codable, Sendable, Equatable, Hashable {
    let displayName: String
    let email: String?
    let speakerKey: String?
    let role: String

    init(
        displayName: String,
        email: String? = nil,
        speakerKey: String? = nil,
        role: String = "attendee"
    ) {
        self.displayName = displayName
        self.email = email
        self.speakerKey = speakerKey
        self.role = role
    }
}

/// Exact UTF-8 byte-bounded transcript or document segment inside a canonical source text.
struct MemoryExtractionSegment: Codable, Sendable, Equatable, Hashable {
    let speakerKey: String?
    let speakerLabel: String?
    let timestampSec: Double?
    let byteStart: Int
    let byteEnd: Int

    init(
        speakerKey: String?,
        speakerLabel: String?,
        timestampSec: Double?,
        byteStart: Int,
        byteEnd: Int
    ) {
        self.speakerKey = speakerKey
        self.speakerLabel = speakerLabel
        self.timestampSec = timestampSec
        self.byteStart = byteStart
        self.byteEnd = byteEnd
    }
}

/// Reversible normalization map from canonical UTF-8 source text to normalized text
/// (collapsed whitespace runs, trimmed ends, straight quotes/apostrophes, ASCII dashes).
///
/// Every byte in the normalized search buffer records the exact `[originalUTF8Start, originalUTF8End)`
/// code-point-aligned byte range in `originalText`, guaranteeing 100% valid UTF-8 boundary resolution
/// for multi-byte Latin (`José García`, `Müller`, `Łukasz`), CJK (`佐藤`), smart quotes, and emoji.
struct NormalizedSourceMap: Sendable, Equatable {
    let originalText: String
    let originalUTF8: [UInt8]
    let normalizedText: String
    let normalizedUTF8: [UInt8]
    let normalizedLowerUTF8: [UInt8]

    /// Parallel to `normalizedUTF8`: exact original UTF-8 start/end byte range for each normalized byte.
    private let normByteOrigStart: [Int]
    private let normByteOrigEnd: [Int]

    /// Parallel to `normalizedLowerUTF8`: exact original UTF-8 start/end byte range for each lowercased normalized byte.
    private let lowerByteOrigStart: [Int]
    private let lowerByteOrigEnd: [Int]

    init(originalText: String) {
        self.originalText = originalText
        let origBytes = Array(originalText.utf8)
        self.originalUTF8 = origBytes

        struct EmittedScalar {
            let scalar: UnicodeScalar
            let origStart: Int
            let origEnd: Int
        }

        var emitted: [EmittedScalar] = []
        emitted.reserveCapacity(originalText.unicodeScalars.count)

        var utf8Offset = 0
        var pendingWhitespaceStart: Int?
        var pendingWhitespaceEnd: Int?

        for scalar in originalText.unicodeScalars {
            let byteLen = scalar.utf8.count
            let scalarStart = utf8Offset
            let scalarEnd = utf8Offset + byteLen
            utf8Offset = scalarEnd

            if Self.isCollapsibleWhitespace(scalar) {
                if !emitted.isEmpty {
                    if pendingWhitespaceStart == nil {
                        pendingWhitespaceStart = scalarStart
                    }
                    pendingWhitespaceEnd = scalarEnd
                }
                continue
            }

            if let wsStart = pendingWhitespaceStart, let wsEnd = pendingWhitespaceEnd {
                emitted.append(EmittedScalar(
                    scalar: UnicodeScalar(0x20),
                    origStart: wsStart,
                    origEnd: wsEnd
                ))
                pendingWhitespaceStart = nil
                pendingWhitespaceEnd = nil
            }

            let normalizedScalar = Self.normalizeScalar(scalar)
            emitted.append(EmittedScalar(
                scalar: normalizedScalar,
                origStart: scalarStart,
                origEnd: scalarEnd
            ))
        }

        // Build case-preserving normalized UTF-8 + reverse byte map
        var normBytes: [UInt8] = []
        var normStarts: [Int] = []
        var normEnds: [Int] = []
        normBytes.reserveCapacity(origBytes.count)
        normStarts.reserveCapacity(origBytes.count)
        normEnds.reserveCapacity(origBytes.count)

        // Build case-insensitive lowercased UTF-8 + reverse byte map
        var lowBytes: [UInt8] = []
        var lowStarts: [Int] = []
        var lowEnds: [Int] = []
        lowBytes.reserveCapacity(origBytes.count)
        lowStarts.reserveCapacity(origBytes.count)
        lowEnds.reserveCapacity(origBytes.count)

        for entry in emitted {
            for b in entry.scalar.utf8 {
                normBytes.append(b)
                normStarts.append(entry.origStart)
                normEnds.append(entry.origEnd)
            }

            let loweredString = String(entry.scalar).lowercased()
            for b in loweredString.utf8 {
                lowBytes.append(b)
                lowStarts.append(entry.origStart)
                lowEnds.append(entry.origEnd)
            }
        }

        self.normalizedUTF8 = normBytes
        self.normalizedText = String(decoding: normBytes, as: UTF8.self)
        self.normByteOrigStart = normStarts
        self.normByteOrigEnd = normEnds

        self.normalizedLowerUTF8 = lowBytes
        self.lowerByteOrigStart = lowStarts
        self.lowerByteOrigEnd = lowEnds
    }

    /// Normalizes a quote string using the exact same rules as `NormalizedSourceMap`.
    static func normalizeQuote(_ raw: String) -> String {
        NormalizedSourceMap(originalText: raw).normalizedText
    }

    /// Normalizes and lowercases a quote string for matching against `normalizedLowerUTF8`.
    static func normalizeLowercasedBytes(_ raw: String) -> [UInt8] {
        NormalizedSourceMap(originalText: raw).normalizedLowerUTF8
    }

    /// Counts non-whitespace Unicode scalars in a normalized string.
    static func nonWhitespaceScalarCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(into: 0) { count, scalar in
            if !isCollapsibleWhitespace(scalar) {
                count += 1
            }
        }
    }

    /// Resolves a UTF-8 byte range in `normalizedText` back to its exact code-point-aligned
    /// UTF-8 byte range in `originalText`. Returns `nil` if out of bounds or mid-scalar.
    func originalByteRange(forNormalizedUTF8Range range: Range<Int>) -> Range<Int>? {
        guard range.lowerBound >= 0,
              range.upperBound > range.lowerBound,
              range.upperBound <= normalizedUTF8.count else {
            return nil
        }
        // Reject mid-scalar starts/ends in the normalized buffer.
        if range.lowerBound > 0 && normByteOrigStart[range.lowerBound] == normByteOrigStart[range.lowerBound - 1] {
            return nil
        }
        if range.upperBound < normalizedUTF8.count && normByteOrigEnd[range.upperBound - 1] == normByteOrigEnd[range.upperBound] {
            return nil
        }
        let origStart = normByteOrigStart[range.lowerBound]
        let origEnd = normByteOrigEnd[range.upperBound - 1]
        guard isValidOriginalByteRange(origStart..<origEnd) else { return nil }
        return origStart..<origEnd
    }

    /// Finds ALL occurrences of `quote` in `originalText` via reversible normalized case-insensitive
    /// matching, returning deduplicated exact original UTF-8 byte ranges in ascending offset order.
    func findAllNormalizedMatches(for quote: String) -> [Range<Int>] {
        let needle = Self.normalizeLowercasedBytes(quote)
        guard !needle.isEmpty, needle.count <= normalizedLowerUTF8.count else {
            return []
        }

        let haystack = normalizedLowerUTF8
        let maxStart = haystack.count - needle.count
        let firstByte = needle[0]

        var results: [Range<Int>] = []
        var seen = Set<Range<Int>>()
        var i = 0
        while i <= maxStart {
            if haystack[i] == firstByte {
                // Ensure `i` starts on an original scalar boundary.
                let validStart = (i == 0) || (lowerByteOrigStart[i] != lowerByteOrigStart[i - 1])
                if validStart {
                    var matched = true
                    var k = 1
                    while k < needle.count {
                        if haystack[i + k] != needle[k] {
                            matched = false
                            break
                        }
                        k += 1
                    }
                    if matched {
                        let endIdx = i + needle.count
                        let validEnd = (endIdx == haystack.count)
                            || (lowerByteOrigEnd[endIdx - 1] != lowerByteOrigEnd[endIdx])
                        if validEnd {
                            let origStart = lowerByteOrigStart[i]
                            let origEnd = lowerByteOrigEnd[endIdx - 1]
                            let candidate = origStart..<origEnd
                            if isValidOriginalByteRange(candidate), seen.insert(candidate).inserted {
                                results.append(candidate)
                            }
                        }
                    }
                }
            }
            i += 1
        }
        return results
    }

    /// Slices the exact verbatim substring from `originalText` at UTF-8 byte offsets `[byteStart, byteEnd)`.
    func verbatimSlice(byteStart: Int, byteEnd: Int) -> String? {
        guard isValidOriginalByteRange(byteStart..<byteEnd) else { return nil }
        return String(bytes: originalUTF8[byteStart..<byteEnd], encoding: .utf8)
    }

    func isValidOriginalByteRange(_ range: Range<Int>) -> Bool {
        guard range.lowerBound >= 0,
              range.upperBound > range.lowerBound,
              range.upperBound <= originalUTF8.count else {
            return false
        }
        if range.lowerBound < originalUTF8.count && (originalUTF8[range.lowerBound] & 0xC0) == 0x80 {
            return false
        }
        if range.upperBound < originalUTF8.count && (originalUTF8[range.upperBound] & 0xC0) == 0x80 {
            return false
        }
        return true
    }

    private static func isCollapsibleWhitespace(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680,
             0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
    }

    private static func normalizeScalar(_ scalar: UnicodeScalar) -> UnicodeScalar {
        switch scalar.value {
        // Smart double quotes & guillemets -> ASCII "
        case 0x201C, 0x201D, 0x201E, 0x201F, 0x00AB, 0x00BB:
            return UnicodeScalar(0x22)
        // Smart single quotes / apostrophes / prime -> ASCII '
        case 0x2018, 0x2019, 0x201A, 0x201B, 0x2032:
            return UnicodeScalar(0x27)
        // Typographic dashes & minus sign -> ASCII -
        case 0x2012, 0x2013, 0x2014, 0x2015, 0x2212:
            return UnicodeScalar(0x2D)
        default:
            return scalar
        }
    }
}

/// Strict provenance verifier enforcing verbatim quote resolution, ambiguity rejection,
/// negation hygiene, relative-date honesty, and grounded owner resolution.
enum MemoryProvenanceVerifier {

    /// Minimum substantive non-whitespace character count for a verifiable quote.
    static let minimumQuoteNonWhitespaceScalars = 6

    /// Maximum timestamp drift (seconds) when disambiguating repeated quotes by timestamp.
    static let timestampMatchToleranceSeconds: Double = 2.0

    struct VerifiedQuoteSpan: Sendable, Equatable {
        let byteStart: Int
        let byteEnd: Int
        let verbatimQuote: String
        let enclosingClause: String
        let quoteRangeInEnclosingClause: Range<Int>?
        let speakerKey: String?
        let speakerLabel: String?
        let timestampSec: Double?

        init(
            byteStart: Int,
            byteEnd: Int,
            verbatimQuote: String,
            enclosingClause: String? = nil,
            quoteRangeInEnclosingClause: Range<Int>? = nil,
            speakerKey: String?,
            speakerLabel: String?,
            timestampSec: Double?
        ) {
            self.byteStart = byteStart
            self.byteEnd = byteEnd
            self.verbatimQuote = verbatimQuote
            self.enclosingClause = enclosingClause ?? verbatimQuote
            self.quoteRangeInEnclosingClause = quoteRangeInEnclosingClause
            self.speakerKey = speakerKey
            self.speakerLabel = speakerLabel
            self.timestampSec = timestampSec
        }
    }

    enum QuoteRejectionReason: Sendable, Equatable {
        case emptyOrTrivialQuote
        case notFound
        case ambiguousMatch(candidateCount: Int)
    }

    enum QuoteVerificationResult: Sendable, Equatable {
        case verified(VerifiedQuoteSpan)
        case rejected(QuoteRejectionReason)
    }

    struct ResolvedOwner: Sendable, Equatable {
        let ownerRole: MemoryClaimOwnerRole
        let ownerRawKey: String
    }

    // MARK: - Strict Quote Verification & Ambiguity Rejection

    /// Verifies `quote` against `sourceMap` using reversible normalized matching.
    ///
    /// - Rejects empty or trivially short quotes (`< 6` non-whitespace scalars).
    /// - Searches inside `windowByteRange` first (if provided), otherwise full canonical text.
    /// - Exact 1 match → returns verified original `[byteStart, byteEnd)` + exact original verbatim slice.
    /// - Multiple repeated matches → disambiguates ONLY when an explicit locator (`speakerKey`
    ///   and/or `timestampSec` matching one unique segment) narrows matches to 1; otherwise DROPS.
    /// - Persisted `speakerKey` and `timestampSec` are ALWAYS taken strictly from the verified
    ///   enclosing canonical source segment (`nil` when unattributed); model-supplied locators are
    ///   used ONLY for disambiguation and NEVER copied onto the persisted span.
    /// - 0 matches → DROPS.
    static func verifyQuote(
        _ quote: String,
        in sourceMap: NormalizedSourceMap,
        segments: [MemoryExtractionSegment] = [],
        speakerKey: String? = nil,
        timestampSec: Double? = nil,
        windowByteRange: Range<Int>? = nil
    ) -> QuoteVerificationResult {
        let normalizedQuote = NormalizedSourceMap.normalizeQuote(quote)
        guard NormalizedSourceMap.nonWhitespaceScalarCount(normalizedQuote) >= minimumQuoteNonWhitespaceScalars else {
            return .rejected(.emptyOrTrivialQuote)
        }

        let allMatches = sourceMap.findAllNormalizedMatches(for: normalizedQuote)
        let scopedMatches: [Range<Int>]
        if let window = windowByteRange {
            scopedMatches = allMatches.filter { $0.lowerBound >= window.lowerBound && $0.upperBound <= window.upperBound }
        } else {
            scopedMatches = allMatches
        }

        guard !scopedMatches.isEmpty else {
            return .rejected(.notFound)
        }

        if scopedMatches.count == 1 {
            return makeVerifiedResult(
                range: scopedMatches[0],
                in: sourceMap,
                segments: segments
            )
        }

        // Multiple matches: disambiguate ONLY with explicit locators (`speakerKey` and/or `timestampSec`)
        // matched against canonical source segments.
        let cleanSpeaker = speakerKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasSpeakerLocator = cleanSpeaker.map { !$0.isEmpty } ?? false
        let hasTimestampLocator = timestampSec != nil

        guard (hasSpeakerLocator || hasTimestampLocator), !segments.isEmpty else {
            return .rejected(.ambiguousMatch(candidateCount: scopedMatches.count))
        }

        var narrowed: [(Range<Int>, MemoryExtractionSegment)] = []
        for matchRange in scopedMatches {
            guard let segment = enclosingSegment(for: matchRange, in: segments) else {
                continue
            }
            if hasSpeakerLocator, let targetSpeaker = cleanSpeaker {
                let segKey = canonicalSourceSpeakerKey(segment.speakerKey)?.lowercased()
                let segLabel = canonicalSourceSpeakerLabel(segment.speakerLabel)?.lowercased()
                guard segKey == targetSpeaker || segLabel == targetSpeaker else {
                    continue
                }
            }
            if let targetTs = timestampSec {
                guard let segTs = segment.timestampSec,
                      abs(segTs - targetTs) <= timestampMatchToleranceSeconds else {
                    continue
                }
            }
            narrowed.append((matchRange, segment))
        }

        guard narrowed.count == 1 else {
            return .rejected(.ambiguousMatch(candidateCount: narrowed.isEmpty ? scopedMatches.count : narrowed.count))
        }

        let (winningRange, winningSegment) = narrowed[0]
        guard let verbatim = sourceMap.verbatimSlice(byteStart: winningRange.lowerBound, byteEnd: winningRange.upperBound) else {
            return .rejected(.notFound)
        }
        let (clause, quoteRangeInClause) = enclosingSourceClauseWithRange(
            for: winningRange,
            in: sourceMap,
            enclosingSegment: winningSegment
        )
        return .verified(VerifiedQuoteSpan(
            byteStart: winningRange.lowerBound,
            byteEnd: winningRange.upperBound,
            verbatimQuote: verbatim,
            enclosingClause: clause,
            quoteRangeInEnclosingClause: quoteRangeInClause,
            speakerKey: canonicalSourceSpeakerKey(winningSegment.speakerKey),
            speakerLabel: canonicalSourceSpeakerLabel(winningSegment.speakerLabel),
            timestampSec: winningSegment.timestampSec
        ))
    }

    private static func makeVerifiedResult(
        range: Range<Int>,
        in sourceMap: NormalizedSourceMap,
        segments: [MemoryExtractionSegment]
    ) -> QuoteVerificationResult {
        guard let verbatim = sourceMap.verbatimSlice(byteStart: range.lowerBound, byteEnd: range.upperBound) else {
            return .rejected(.notFound)
        }
        let seg = enclosingSegment(for: range, in: segments)
        let (clause, quoteRangeInClause) = enclosingSourceClauseWithRange(for: range, in: sourceMap, enclosingSegment: seg)
        return .verified(VerifiedQuoteSpan(
            byteStart: range.lowerBound,
            byteEnd: range.upperBound,
            verbatimQuote: verbatim,
            enclosingClause: clause,
            quoteRangeInEnclosingClause: quoteRangeInClause,
            speakerKey: canonicalSourceSpeakerKey(seg?.speakerKey),
            speakerLabel: canonicalSourceSpeakerLabel(seg?.speakerLabel),
            timestampSec: seg?.timestampSec
        ))
    }

    private static func canonicalSourceSpeakerKey(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "transcript" else {
            return nil
        }
        return trimmed
    }

    private static func canonicalSourceSpeakerLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "transcript" else {
            return nil
        }
        return trimmed
    }

    private static func enclosingSegment(
        for matchRange: Range<Int>,
        in segments: [MemoryExtractionSegment]
    ) -> MemoryExtractionSegment? {
        if let exact = segments.first(where: { $0.byteStart <= matchRange.lowerBound && matchRange.upperBound <= $0.byteEnd }) {
            return exact
        }
        // Fallback: unique segment overlapping the match range.
        let overlapping = segments.filter { $0.byteStart < matchRange.upperBound && matchRange.lowerBound < $0.byteEnd }
        return overlapping.count == 1 ? overlapping[0] : nil
    }

    // MARK: - Enclosing Source Clause Expansion

    private static let clauseDelimiterRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?:\n|[;!?]+|\.(?=\s|$)|,\s*(?:but|however|instead|yet|although|though|so)\s+)"#,
            options: [.caseInsensitive]
        )
    }()

    /// Expands a verified byte range `[byteStart, byteEnd)` to its enclosing source clause
    /// within the enclosing segment, splitting on sentence/clause boundaries (`.`, `!`, `?`, `;`, `\n`)
    /// and contrast boundaries (`, but `, `, however `, `, instead `, `, so `).
    static func enclosingSourceClause(
        for matchRange: Range<Int>,
        in sourceMap: NormalizedSourceMap,
        segments: [MemoryExtractionSegment] = []
    ) -> String {
        let seg = enclosingSegment(for: matchRange, in: segments)
        return enclosingSourceClauseWithRange(for: matchRange, in: sourceMap, enclosingSegment: seg).clause
    }

    private static func enclosingSourceClauseWithRange(
        for matchRange: Range<Int>,
        in sourceMap: NormalizedSourceMap,
        enclosingSegment: MemoryExtractionSegment?
    ) -> (clause: String, quoteRangeInClause: Range<Int>?) {
        let totalBytes = sourceMap.originalUTF8.count
        let boundStart: Int
        let boundEnd: Int
        if let seg = enclosingSegment,
           seg.byteStart >= 0,
           seg.byteEnd <= totalBytes,
           seg.byteStart < seg.byteEnd {
            boundStart = min(seg.byteStart, matchRange.lowerBound)
            boundEnd = max(seg.byteEnd, matchRange.upperBound)
        } else {
            boundStart = 0
            boundEnd = totalBytes
        }

        guard let boundText = sourceMap.verbatimSlice(byteStart: boundStart, byteEnd: boundEnd) else {
            let fallback = sourceMap.verbatimSlice(byteStart: matchRange.lowerBound, byteEnd: matchRange.upperBound) ?? ""
            let fallbackRange = fallback.isEmpty ? nil : 0..<fallback.utf8.count
            return (fallback, fallbackRange)
        }

        let relStart = max(0, matchRange.lowerBound - boundStart)
        let relEnd = max(relStart, matchRange.upperBound - boundStart)

        var clauseRanges: [Range<Int>] = []
        var cursorUTF8 = 0
        let boundUTF8Count = boundText.utf8.count

        if let regex = clauseDelimiterRegex {
            let ns = boundText as NSString
            let matches = regex.matches(in: boundText, options: [], range: NSRange(location: 0, length: ns.length))
            for match in matches {
                guard let swiftRange = Range(match.range, in: boundText) else { continue }
                let delimStart = boundText.utf8.distance(from: boundText.startIndex, to: swiftRange.lowerBound)
                let delimEnd = boundText.utf8.distance(from: boundText.startIndex, to: swiftRange.upperBound)
                if delimStart > cursorUTF8 {
                    clauseRanges.append(cursorUTF8..<delimStart)
                }
                cursorUTF8 = max(cursorUTF8, delimEnd)
            }
        }
        if cursorUTF8 < boundUTF8Count {
            clauseRanges.append(cursorUTF8..<boundUTF8Count)
        }

        let intersecting = clauseRanges.filter { $0.lowerBound < relEnd && relStart < $0.upperBound }
        let rawStartByte: Int
        let rawEndByte: Int
        if let first = intersecting.first, let last = intersecting.last {
            rawStartByte = boundStart + min(first.lowerBound, relStart)
            rawEndByte = boundStart + max(last.upperBound, relEnd)
        } else {
            rawStartByte = boundStart
            rawEndByte = boundEnd
        }

        guard let rawSlice = sourceMap.verbatimSlice(byteStart: rawStartByte, byteEnd: rawEndByte) else {
            let fallback = boundText.trimmingCharacters(in: .whitespacesAndNewlines)
            return (fallback, nil)
        }

        // Trim leading/trailing whitespace while preserving exact UTF-8 byte offsets for the quote.
        var leadTrimBytes = 0
        for scalar in rawSlice.unicodeScalars {
            guard CharacterSet.whitespacesAndNewlines.contains(scalar),
                  rawStartByte + leadTrimBytes + scalar.utf8.count <= matchRange.lowerBound else {
                break
            }
            leadTrimBytes += scalar.utf8.count
        }
        var trailTrimBytes = 0
        for scalar in rawSlice.unicodeScalars.reversed() {
            guard CharacterSet.whitespacesAndNewlines.contains(scalar),
                  rawEndByte - trailTrimBytes - scalar.utf8.count >= matchRange.upperBound else {
                break
            }
            trailTrimBytes += scalar.utf8.count
        }
        let trimmedStart = rawStartByte + leadTrimBytes
        let trimmedEnd = rawEndByte - trailTrimBytes
        let trimmedClause = sourceMap.verbatimSlice(byteStart: trimmedStart, byteEnd: trimmedEnd)
            ?? rawSlice.trimmingCharacters(in: .whitespacesAndNewlines)
        let qStart = matchRange.lowerBound - trimmedStart
        let qEnd = matchRange.upperBound - trimmedStart
        let quoteRange: Range<Int>? = (qStart >= 0 && qStart < qEnd && qEnd <= trimmedClause.utf8.count)
            ? (qStart..<qEnd)
            : nil
        return (trimmedClause, quoteRange)
    }

    // MARK: - Negation & Cancellation Hygiene (Verb-Independent on Full Enclosing Clause)

    /// Preventive/negative subordinate purpose clauses (e.g., `"so [that] ... don't/won't/not/never/avoid/prevent ..."`,
    /// `"in order not to ..."`, `"to avoid ..."`, `"to prevent ..."`, `"lest ..."`, `"make sure/ensure ... don't ..."`).
    /// Located in the enclosing sentence BEFORE stripping anything so any quote overlapping or inside
    /// the negative subordinate clause is rejected as negated, while a positive parent commitment
    /// strictly before the subordinate clause survives when the parent clause itself is non-negated.
    private static let preventiveSubordinateRegexes: [NSRegularExpression] = {
        let patterns = [
            #"\bso\s+(?:that\s+)?(?:[^.;!?\n]{0,40}?\b)?(?:do\s+not|does\s+not|did\s+not|will\s+not|would\s+not|can\s+not|cannot|don't|doesn't|didn't|won't|wouldn't|can't|shouldn't|not|never|avoid\w*|prevent\w*)\b.*$"#,
            #"\bin\s+order\s+(?:not\s+to|to\s+(?:avoid|prevent))\b.*$"#,
            #"\bto\s+(?:avoid|prevent)\b.*$"#,
            #"\blest\b.*$"#,
            #"\b(?:make\s+sure|ensure)\s+(?:that\s+)?(?:[^.;!?\n]{0,40}?\b)?(?:do\s+not|does\s+not|did\s+not|will\s+not|would\s+not|can\s+not|cannot|don't|doesn't|didn't|won't|wouldn't|can't|shouldn't|not|never|avoid\w*|prevent\w*)\b.*$"#,
        ]
        return patterns.compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    }()

    /// General verb-independent English negation & cancellation signal detector.
    private static let generalNegationRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"\b(?:not|never|nevermind|no\s+longer|won't|wouldn't|don't|doesn't|didn't|can't|cannot|shouldn't|shan't|aren't|isn't|wasn't|weren't|cancel|canceled|cancelled|canceling|cancelling|skip|skipped|skipping|drop|dropped|dropping|hold\s+off|decided\s+against|avoid|abandon|abandoned|scrap|scrapped|abort|aborted)\b"#,
            options: [.caseInsensitive]
        )
    }()

    private static let negationStopwords: Set<String> = [
        "a", "an", "the", "to", "for", "of", "in", "on", "at", "by", "as", "or",
        "and", "so", "if", "we", "i", "you", "he", "she", "it", "they", "me",
        "us", "him", "her", "them", "my", "our", "your", "their", "his", "its",
        "that", "this", "these", "those", "with", "from", "into", "onto", "about",
        "then", "than", "will", "ll", "shall", "should", "would", "could", "must",
        "need", "needs", "needed", "have", "has", "had", "do", "does", "did",
        "be", "am", "is", "are", "was", "were", "been", "being", "not", "no",
        "never", "don", "doesn", "didn", "won", "wouldn", "can", "cannot",
        "couldn", "shouldn", "shan", "aren", "isn", "wasn", "weren", "t", "s",
        "ve", "re", "d", "m", "order", "avoid", "avoiding", "avoided", "avoids",
        "prevent", "preventing", "prevented", "prevents", "lest", "make", "sure",
        "ensure", "ensuring", "just", "only", "also", "please", "let", "lets",
    ]

    /// Returns `true` if a commitment is explicitly marked negated OR the claim text, verified quote,
    /// or full enclosing source clause expresses negation or cancellation for ANY verb.
    ///
    /// Positional subordinate-clause hygiene:
    /// - Locates any negative/preventive subordinate clause span BEFORE stripping anything.
    /// - If the verified quote's span falls inside or overlaps the negative subordinate clause
    ///   (e.g., `"call the vendor"` in `"I'll add a check so we don't call the vendor"`), REJECTS as negated.
    /// - If the verified quote's span lies strictly BEFORE the negative subordinate clause
    ///   (e.g., `"I'll add a check"`), evaluates negation ONLY on the parent clause so the positive
    ///   parent commitment survives while `"Don't add a check so we don't call the vendor"` is rejected.
    /// - If the quote spans the full positive parent + trailing preventive clause (e.g.,
    ///   `"I'll add a check so we don't regress latency."`), allows ONLY when `claimText` is grounded
    ///   in the positive parent clause and the parent clause itself is non-negated.
    static func isNegatedCommitment(
        claimText: String,
        quote: String,
        enclosingClause: String? = nil,
        quoteRangeInEnclosingClause: Range<Int>? = nil,
        explicitNegated: Bool
    ) -> Bool {
        if explicitNegated {
            return true
        }
        if containsDirectNegation(claimText) {
            return true
        }

        let effectiveClause = enclosingClause ?? quote
        let clauseMap = NormalizedSourceMap(originalText: effectiveClause)
        guard !clauseMap.normalizedText.isEmpty else {
            return containsDirectNegation(quote)
        }

        guard let subByteRange = earliestPreventiveSubordinateByteRange(in: clauseMap) else {
            // No preventive subordinate clause: evaluate negation strictly on quote and full clause.
            return containsDirectNegation(quote) || containsDirectNegation(effectiveClause)
        }

        // Split enclosing clause strictly at the start of the negative/preventive subordinate clause.
        let parentClause = (subByteRange.lowerBound > 0)
            ? (clauseMap.verbatimSlice(byteStart: 0, byteEnd: subByteRange.lowerBound) ?? "")
            : ""
        let subordinateClause = clauseMap.verbatimSlice(
            byteStart: subByteRange.lowerBound,
            byteEnd: clauseMap.originalUTF8.count
        ) ?? ""

        // Determine the verified quote's original UTF-8 byte range(s) inside `effectiveClause`.
        let quoteByteRanges: [Range<Int>]
        if let explicitRange = quoteRangeInEnclosingClause,
           explicitRange.lowerBound >= 0,
           explicitRange.lowerBound < explicitRange.upperBound,
           explicitRange.upperBound <= clauseMap.originalUTF8.count {
            quoteByteRanges = [explicitRange]
        } else if enclosingClause == nil {
            quoteByteRanges = [0..<clauseMap.originalUTF8.count]
        } else {
            let found = clauseMap.findAllNormalizedMatches(for: quote)
            if found.isEmpty {
                // Quote could not be positioned inside the enclosing clause; fail closed with full-clause check.
                return containsDirectNegation(quote) || containsDirectNegation(effectiveClause)
            }
            quoteByteRanges = found
        }

        let firstParentNonWSByte = firstNonWhitespaceByteOffset(in: parentClause)
        let parentHasSubstantiveContent = NormalizedSourceMap.nonWhitespaceScalarCount(parentClause) >= 4

        for qRange in quoteByteRanges {
            if qRange.upperBound <= subByteRange.lowerBound {
                // Verified quote lies STRICTLY BEFORE (outside) the negative subordinate clause:
                // evaluate negation ONLY on the parent clause and the quote itself, while still
                // blocking any claim whose action verb is explicitly negated in the subordinate
                // clause without being positively committed in the parent clause.
                if containsDirectNegation(parentClause) || containsDirectNegation(quote) {
                    return true
                }
                if claimActionOverridesNegationWithoutPositiveCommitment(
                    claimText: claimText,
                    parentClause: parentClause,
                    negativeSubordinateClause: subordinateClause
                ) {
                    return true
                }
            } else {
                // Verified quote overlaps or falls inside the negative/preventive subordinate clause!
                // Reject unconditionally UNLESS the quote starts at the beginning of a substantive
                // non-negated parent clause (covering the whole sentence) AND `claimText`'s primary
                // action/substantive tokens are grounded in that positive parent clause without
                // lifting negated action tokens from the subordinate clause.
                let coversFullParent = parentHasSubstantiveContent
                    && qRange.lowerBound <= firstParentNonWSByte
                    && claimIsGroundedInPositiveParent(
                        claimText: claimText,
                        parentClause: parentClause,
                        negativeSubordinateClause: subordinateClause
                    )
                if !coversFullParent {
                    return true
                }
                if containsDirectNegation(parentClause) {
                    return true
                }
            }
        }

        return false
    }

    private static func earliestPreventiveSubordinateByteRange(in clauseMap: NormalizedSourceMap) -> Range<Int>? {
        let normText = clauseMap.normalizedText
        guard !normText.isEmpty else { return nil }
        let ns = normText as NSString
        let fullNSRange = NSRange(location: 0, length: ns.length)

        var earliestOrigRange: Range<Int>?
        for regex in preventiveSubordinateRegexes {
            guard let match = regex.firstMatch(in: normText, options: [], range: fullNSRange),
                  let swiftRange = Range(match.range, in: normText) else {
                continue
            }
            let normStart = normText.utf8.distance(from: normText.startIndex, to: swiftRange.lowerBound)
            let normEnd = normText.utf8.distance(from: normText.startIndex, to: swiftRange.upperBound)
            guard let origRange = clauseMap.originalByteRange(forNormalizedUTF8Range: normStart..<normEnd) else {
                continue
            }
            if let existing = earliestOrigRange {
                if origRange.lowerBound < existing.lowerBound {
                    earliestOrigRange = origRange
                }
            } else {
                earliestOrigRange = origRange
            }
        }
        return earliestOrigRange
    }

    private static func firstNonWhitespaceByteOffset(in text: String) -> Int {
        var offset = 0
        for scalar in text.unicodeScalars {
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return offset
            }
            offset += scalar.utf8.count
        }
        return offset
    }

    private static let nounPhraseDeterminers: Set<String> = [
        "the", "a", "an",
        "my", "our", "your", "his", "her", "its", "their",
        "this", "that", "these", "those",
        "some", "any", "all", "each", "every",
        "no", "other", "another", "such", "many", "few", "several", "both",
    ]

    private static let explicitNegationVerbCues: Set<String> = [
        "don't", "doesn't", "didn't", "won't", "wouldn't",
        "can't", "cannot", "couldn't", "shouldn't", "shan't",
        "isn't", "aren't", "wasn't", "weren't",
        "not", "never",
        "avoid", "avoiding", "avoids", "avoided",
        "prevent", "preventing", "prevents", "prevented",
        "without",
    ]

    private static let commitmentModalCues: Set<String> = [
        "i'll", "we'll", "you'll", "he'll", "she'll", "they'll",
        "i'd", "we'd", "you'd", "he'd", "she'd", "they'd",
        "will", "shall", "should", "must", "can", "could", "would",
        "let's", "lets", "gonna", "wanna", "gotta",
    ]

    private static let infinitiveCommitmentIntroducers: Set<String> = [
        "going", "need", "needs", "needed", "have", "has", "had",
        "plan", "plans", "planned", "planning",
        "want", "wants", "wanted",
        "like", "love",
        "try", "tries", "tried", "trying",
        "remember", "promise", "promises", "promised",
        "agree", "agrees", "agreed",
        "decide", "decides", "decided",
        "aim", "aims", "aiming",
        "intend", "intends", "intended",
        "expect", "expects", "expected",
        "ought", "supposed", "scheduled", "ready", "able",
        "committed", "sure", "meant", "set", "about",
    ]

    private static let progressiveSubjectCues: Set<String> = [
        "i'm", "we're", "you're", "he's", "she's", "they're",
    ]

    private static let clauseSubjectPronouns: Set<String> = [
        "i", "we", "you", "he", "she", "they",
    ]

    private static let clauseObjectPronouns: Set<String> = [
        "it", "them", "him", "her", "us", "me", "you",
        "everyone", "someone", "anyone", "everything", "something",
    ]

    private static let leadingImperativeFillers: Set<String> = [
        "please", "ok", "okay", "yes", "yeah", "yep", "sure", "well",
        "so", "actually", "first", "then", "also", "just", "now", "alright",
    ]

    private static let preVerbSkipAdverbs: Set<String> = [
        "ever", "just", "also", "still", "again", "already", "soon", "now",
        "first", "immediately", "directly", "actually", "really", "simply",
        "definitely", "probably", "likely", "quickly", "carefully", "manually",
        "automatically", "accidentally", "inadvertently", "mistakenly",
        "prematurely", "unintentionally", "wrongly", "falsely", "erroneously",
        "silently", "repeatedly", "blindly", "quietly", "publicly", "separately",
        "explicitly", "actively", "always", "further", "rather", "recently",
        "previously", "newly", "partially",
    ]

    private static let nonAdverbLyWords: Set<String> = [
        "apply", "reply", "supply", "comply", "imply", "multiply", "rely",
        "bully", "tally", "rally", "belly", "jelly", "folly", "silly",
        "only", "early", "daily", "weekly", "monthly", "yearly", "quarterly",
    ]

    private static let clausePrepositions: Set<String> = [
        "to", "for", "of", "in", "on", "at", "by", "as", "with", "from",
        "into", "onto", "about", "after", "before", "during", "through",
        "over", "under", "between", "against", "without", "within",
    ]

    private static let sequentialClauseIntroducers: Set<String> = [
        "then", "next", "also", "finally", "afterward", "afterwards", "please",
    ]

    private static let verbGoverningPrepositionsAndParticles: Set<String> = [
        "with", "to", "about",
        "up", "back", "out", "off", "down", "over", "through", "away", "along", "around",
    ]

    private static let embeddedClauseComplementizers: Set<String> = [
        "whether", "if", "why", "when", "where", "who", "whom", "whose", "what", "which", "how",
    ]

    private static let epistemicComplementVerbs: Set<String> = [
        "check", "checks", "checked", "checking",
        "ask", "asks", "asked", "asking",
        "see", "sees", "saw", "seeing",
        "verify", "verifies", "verified", "verifying",
        "confirm", "confirms", "confirmed", "confirming",
        "determine", "determines", "determined", "determining",
        "know", "knows", "knew", "knowing",
        "find", "finds", "found", "finding",
        "figure", "figures", "figured", "figuring",
        "investigate", "investigates", "investigated", "investigating",
        "assess", "assesses", "assessed", "assessing",
        "evaluate", "evaluates", "evaluated", "evaluating",
        "wonder", "wonders", "wondered", "wondering",
        "clarify", "clarifies", "clarified", "clarifying",
        "test", "tests", "tested", "testing",
        "understand", "understands", "understood", "understanding",
        "learn", "learns", "learned", "learning",
    ]

    private static let embeddedClauseAuxiliaries: Set<String> = [
        "can", "could", "may", "might", "will", "would", "shall", "should", "must",
        "is", "are", "was", "were", "be", "been", "being",
        "has", "have", "had", "do", "does", "did",
    ]

    private static let coordinatedVerbExcludedExtras: Set<String> = [
        "and", "or", "but", "nor", "yet", "so",
        "because", "although", "though", "while", "since", "unless", "until", "whereas",
        "may", "might",
    ]

    private static let baseFormEdVerbs: Set<String> = [
        "need", "feed", "seed", "heed", "bleed", "breed", "speed",
        "proceed", "succeed", "exceed", "embed", "shred", "shed", "wed",
    ]

    private static let baseFormSingleSVerbs: Set<String> = [
        "alias", "bias",
    ]

    private static let firstPersonContractedResumptionCues: Set<String> = [
        "i'll", "we'll", "i'm", "we're", "i'd", "we'd", "let's", "lets",
    ]

    private static let firstPersonResumptionFollowups: Set<String> = [
        "will", "shall", "should", "must", "can", "would",
        "am", "are", "need", "have", "plan", "want", "going", "gonna", "gotta",
    ]

    /// Common adjectives that appear in determiner-introduced coordinated modifier pairs
    /// (e.g., `"the open and closed accounts"`, `"the active and archived projects"`), which
    /// must NOT be mistaken for a complete closed object NP preceding a coordinated VP.
    private static let determinerAdjectivePairCues: Set<String> = [
        "open", "closed", "new", "old", "active", "inactive", "pending", "current", "existing",
        "internal", "external", "public", "private", "local", "remote", "primary", "secondary",
        "full", "partial", "free", "paid", "valid", "invalid", "raw", "clean", "live", "draft",
        "final", "read", "write", "inbound", "outbound", "incoming", "outgoing",
    ]

    /// Purely adjectival modifiers (never transitive base verbs) that may immediately follow `"to"`
    /// in prepositional noun phrases (`"to external vendors"`, `"to new clients"`, `"to active accounts"`)
    /// and must not be extracted as purpose-infinitive verbs.
    private static let nonVerbPurposeAdjectives: Set<String> = [
        "new", "old", "active", "inactive", "pending", "current", "existing",
        "internal", "external", "public", "private", "local", "remote",
        "primary", "secondary", "full", "partial", "paid", "valid", "invalid",
        "raw", "final", "inbound", "outbound", "incoming", "outgoing",
        "legal", "senior", "junior", "annual", "monthly", "weekly", "daily",
    ]

    /// Pure binary comparison predicates whose direct object structurally coordinates two
    /// compared items (`"compare the backup and download logs"`, `"contrast the staging
    /// and stream logs"`, `"diff the alpha and beta configs"`, `"distinguish between the
    /// alpha and beta tiers"`). Single-object-capable verbs such as `"cross-check"`,
    /// `"reconcile"`, `"align"`, `"match"`, `"merge"`, `"combine"`, `"pair"`, and
    /// `"correlate"` are intentionally excluded so `"I'll cross-check the invoice and pay
    /// vendors"` and `"I'll reconcile the ledger and submit reports"` never trigger the
    /// strict binary-comparison guard without an explicit trailing comparison cue.
    private static let binaryComparisonVerbs: Set<String> = [
        "compare", "contrast", "diff", "distinguish",
    ]

    /// Inspection/review/verification verbs that can govern a comparative object NP when followed
    /// immediately by an explicit trailing comparison cue (`"side by side"`, `"against each other"`,
    /// `"with each other"`), e.g., `"I'll review the upload and download logs side by side"`,
    /// `"I'll cross-check the staging and stream logs side by side"`, or
    /// `"I'll inspect the alpha and beta timestamps against each other"`.
    private static let trailingComparisonCueGoverningVerbs: Set<String> = [
        "review", "check", "inspect", "audit", "examine", "verify", "crosscheck",
        "evaluate", "assess", "analyze", "analyse", "study", "validate",
        "reconcile", "align", "match", "correlate", "measure", "weigh",
        "view", "read", "scan", "test", "trace",
    ]

    /// Strictly transitive action verbs that are not noun or adjective modifiers in
    /// `<item1> and <cand> <headNoun>` (e.g., `"submit reports"`, `"send reports"`,
    /// `"deliver plans"`, `"finalize drafts"`, `"notify clients"`).
    /// Noun/adjective-capable verbs such as `"email"`, `"call"`, `"file"`, `"pay"`,
    /// `"complete"`, `"chat"`, `"message"`, and `"text"` are intentionally excluded so
    /// `"compare the chat and email logs"`, `"compare the leave and pay policies"`, and
    /// `"compare the partial and complete records"` do not misread the second modifier as
    /// a coordinated VP.
    /// When no explicit comparison cue (`"side by side"`, `"between"`, `"against each other"`,
    /// `"with each other"`) is present, these indicate a coordinated VP rather than the second
    /// half of a binary comparison object.
    private static let unambiguousTransitiveActionVerbs: Set<String> = [
        "submit", "send", "deliver", "publish", "finalize", "prepare",
        "notify", "inform", "remind", "approve", "summarize",
        "escalate", "assign", "confirm", "verify", "validate",
        "collect", "gather", "compile", "generate", "distribute",
        "circulate", "provide", "attach", "propose", "recommend",
        "discuss", "explain", "describe", "resolve",
    ]

    /// Strictly non-compound-noun payable recipients (including `"employee"`/`"employees"` and
    /// `"worker"`/`"workers"`) and invoices that `"pay"` takes as a transitive verb direct object
    /// (`"pay vendors"`, `"pay employees"`, `"pay workers"`, `"pay invoices"`), excluding nouns
    /// that routinely form `"pay <noun>"` compound phrases (`"pay balances"`, `"pay policies"`,
    /// `"pay rates"`, `"pay stubs"`, `"pay bills"`, `"pay staff"`).
    /// Used in `isCoordinatedInsideBinaryComparisonObject` when no explicit comparison cue is
    /// present so `"I'll compare the pricing and pay employees..."` and `"I'll compare the pricing
    /// and pay vendors..."` retain their second VP, while `"I'll compare the leave and pay
    /// balances..."` and `"I'll compare the leave and pay policies..."` continue to reject
    /// `"Pay balances"` / `"Pay policies"`.
    private static let payDirectObjectTargets: Set<String> = [
        "vendor", "vendors",
        "contractor", "contractors",
        "supplier", "suppliers",
        "employee", "employees",
        "worker", "workers",
        "freelancer", "freelancers",
        "consultant", "consultants",
        "landlord", "landlords",
        "creditor", "creditors",
        "lender", "lenders",
        "invoice", "invoices",
    ]

    /// Strictly non-verb bare recipient nouns that can immediately follow `"email <object> to ..."`
    /// as a recipient phrase (e.g. `"email logs to legal"`, `"email logs to vendors"`,
    /// `"email logs to customer service"`). Includes strictly non-verb singulars (`"vendor"`,
    /// `"client"`, `"customer"`, `"contractor"`, `"supplier"`, `"stakeholder"`, `"reviewer"`,
    /// `"auditor"`, `"tester"`, `"manager"`) while excluding verb-capable singulars (`"partner"`,
    /// `"engineer"`, `"team"`) and keeping verb-capable department/group nouns (`"support"`,
    /// `"finance"`, `"staff"`) in `verbCapableEmailRecipientDepartments` so purpose infinitives
    /// such as `"to support the investigation"` are not misread as recipients.
    private static let emailRecipientNouns: Set<String> = [
        "vendor", "vendors",
        "client", "clients",
        "customer", "customers",
        "contractor", "contractors",
        "supplier", "suppliers",
        "partners",
        "stakeholder", "stakeholders",
        "reviewer", "reviewers",
        "auditor", "auditors",
        "tester", "testers",
        "engineers",
        "manager", "managers",
        "teams",
        "employees",
        "legal",
        "hr",
        "ops",
        "sales",
        "leadership",
        "management",
        "everyone",
    ]

    /// Bare department/group nouns that are also transitive verbs (`"to support the investigation"`,
    /// `"to finance the project"`, `"to staff the shift"`). Treated as email recipients only when
    /// no direct object follows in the same clause: end of clause / clause boundary, an immediate
    /// `isPostRecipientPrepositionalContinuation` phrase (a `postRecipientPrepositions` cue not
    /// forming a hyphenated compound modifier, nominal quantifier/intensifier phrase such as
    /// `"at least three teams"`, or unhyphenated pre-nominal compound such as `"on call engineers"`,
    /// while still allowing frequency/adverbial continuations such as `"at least once a week"`,
    /// `"at least daily"`, or `"on demand before Friday"`), or a clause-final
    /// `postRecipientClauseFinalAdverbs` cue (optionally followed by a clause boundary or
    /// `isPostRecipientPrepositionalContinuation`).
    private static let verbCapableEmailRecipientDepartments: Set<String> = [
        "support", "finance", "staff",
    ]

    /// Prepositions that can immediately follow a bare verb-capable recipient department noun to
    /// introduce a time, channel, frequency, or deadline phrase (e.g. `"email logs to support on
    /// Friday"`, `"email logs to support in Slack"`, `"email logs to support at noon"`, `"email logs
    /// to support at least once a week"`, `"email logs to support at least one time a week"`,
    /// `"email logs to support at least three days a week"`, `"email logs to support in particular
    /// today"`, `"email logs to support in particular at least three days a week"`, `"email logs to
    /// support on demand before Friday"`, `"email logs to support on demand at least three days a
    /// week"`, `"email logs to support before Friday"`, `"email logs to support by Friday"`),
    /// guarded via `isPostRecipientPrepositionalContinuation` so hyphenated compound modifiers
    /// (`"on-call engineers"`, `"in-house teams"`, `"at-risk customers"`, `"before-tax income"`),
    /// nominal quantifier/intensifier phrases (`"at least three teams"`, `"at least three time
    /// zones"`, `"at least one time zone"`, `"at least on-call engineers"`, `"at most ten users"`,
    /// `"at least daily builds"`, `"in excess of 500 users"`, `"in particular enterprise clients"`,
    /// `"in particular first responders"`, `"in particular on-call engineers"`, `"in particular at
    /// least three teams"`, `"by far the largest client"`), and unhyphenated compound pre-modifiers
    /// (`"on call engineers"`, `"on demand workflows"`, `"in house teams"`, `"on site staff"`) are
    /// not misread as post-recipient prepositional phrases.
    private static let postRecipientPrepositions: Set<String> = [
        "before", "by", "on", "at", "in",
    ]

    /// Adverbs that can follow a bare verb-capable recipient department noun ONLY when forming a
    /// clause-final adverbial chain or immediately followed by a valid prepositional continuation
    /// via `isTrailingAdverbialTail` (e.g. `"email logs to support first"`, `"email logs to support
    /// today"`, `"email logs to support later today"`, `"email logs to support first on Friday"`,
    /// `"email logs to support later today before Friday"`), excluding pre-nominal adjective/adverb
    /// modifiers such as `"to support first responders"`, `"to support later phases"`, or
    /// `"to support directly affected users"`.
    private static let postRecipientClauseFinalAdverbs: Set<String> = [
        "today", "tomorrow", "tonight", "now", "immediately",
        "first", "soon", "asap", "directly", "promptly", "later",
    ]

    /// Periodic frequency adverbs allowed after `at least` / `at most` or after a counted
    /// frequency cue (`once`/`twice`/`thrice`, `<count> times`, `one time`) when clause-final or
    /// followed by a valid non-comparative prepositional/adverbial continuation (e.g., `"at least
    /// daily"`, `"at least one time weekly"`, `"at least twice daily before Friday"`), excluding
    /// pre-nominal uses such as `"at least daily builds"`.
    private static let postRecipientPeriodicAdverbs: Set<String> = [
        "daily", "weekly", "monthly", "hourly", "quarterly", "annually", "yearly",
    ]

    /// Period introducers that turn frequency cues (`once`/`twice`/`thrice`, `<count> times`,
    /// singular `"one time"` / `"1 time"`) or counted time units (`frequencyRateTimeUnits`) into a
    /// rate/frequency phrase when followed by a complete calendar/rate period noun
    /// (`frequencyRatePeriodNouns`), e.g. `"at least twice a week"`, `"at least thirteen times a
    /// week"`, `"at least one time a week"`, `"at least one time per day"`, `"at least one time
    /// each week"`, `"at least one time every week"`, `"at least three days a week"`, `"at least
    /// two hours per day"`, `"at least one week each quarter"`, distinguishing them from nominal
    /// compounds, bare durations, or non-period noun phrases such as `"at least one time zone"`,
    /// `"at least three days"`, `"at least thirteen times a customer"`, `"at least twice a day-one
    /// launch"`, or `"at least three hours each employee reported"`.
    private static let singularTimePeriodIntroducers: Set<String> = [
        "a", "per", "each", "every",
    ]

    /// Deictic period introducers allowed immediately after frequency cues (`once`/`twice`/`thrice`,
    /// `<count> times`, or singular `"one time"` / `"1 time"`) ONLY when immediately followed by a
    /// complete same-clause, non-hyphenated `frequencyRatePeriodNouns` period noun (e.g., `"at
    /// least twice this week"`, `"at least twice this week before Friday"`, `"at least twice next
    /// week"`, `"at least thirteen times this month"`, `"at least once next quarter"`, `"at least
    /// once that day"`), while rejecting non-period direct objects and hyphenated or bare compound
    /// noun modifiers such as `"at least twice this volume"`, `"at least twice that load"`, `"at
    /// least twice that year-end load"`, `"at least twice this weekend traffic"`, `"at least twice
    /// this customer"`, or `"at least twice next release"`. Kept separate from
    /// `singularTimePeriodIntroducers` so counted time units (`frequencyRateTimeUnits`) continue
    /// to require true rate introducers (`"a"`, `"per"`, `"each"`, `"every"`).
    private static let deicticFrequencyPeriodIntroducers: Set<String> = [
        "this", "next", "that",
    ]

    /// Time units that form counted rate/frequency phrases after `at least`/`at most`/etc. ONLY
    /// when preceded by a real single- or multi-token cardinal count (`frequencyCountEndIndex`)
    /// and immediately followed by a `singularTimePeriodIntroducers` token (`"a"`, `"per"`,
    /// `"each"`, `"every"`) plus a `frequencyRatePeriodNouns` period noun (e.g., `"at least three
    /// days a week"`, `"at least thirteen days a month"`, `"at least twenty-four hours a day"`,
    /// `"at least two hours per day"`, `"at least one week each quarter"`), excluding bare `"at
    /// least three days"`, non-count determiners (`"at least the hours each employee reported"`),
    /// and non-period nouns (`"at least thirteen hours each employee reported"`).
    private static let frequencyRateTimeUnits: Set<String> = [
        "day", "days",
        "hour", "hours",
        "minute", "minutes",
        "week", "weeks",
        "month", "months",
        "year", "years",
    ]

    private static let frequencyUnitCountWords: Set<String> = [
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    ]

    private static let frequencyTeenCountWords: Set<String> = [
        "ten", "eleven", "twelve", "thirteen", "fourteen",
        "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]

    private static let frequencyTensCountWords: Set<String> = [
        "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    ]

    private static let frequencyScaleCountWords: Set<String> = [
        "hundred", "thousand", "million", "billion", "dozen",
    ]

    private static let frequencySmallQuantifierWords: Set<String> = [
        "a", "an", "half", "several", "few", "couple", "multiple", "many", "numerous", "both",
    ]

    /// Count words allowed before `"times"` or a `frequencyRateTimeUnits` token in counted
    /// frequency/rate phrases (e.g., `"at least thirteen times"`, `"at least twenty-one times"`,
    /// `"at least twenty-four hours a day"`, `"at least a dozen times"`, `"at least a few times"`),
    /// covering all ordinary English cardinal units, teens, tens, scales/collectives, and
    /// small-count quantifiers while excluding determiners/possessives such as `"the"`, `"my"`,
    /// `"our"`, `"your"`, `"his"`, `"her"`, `"their"`, `"this"`, `"that"`, `"these"`, `"those"`,
    /// `"all"`, `"any"`, and `"some"`.
    private static let frequencyRateCountWords: Set<String> = {
        var words: Set<String> = ["zero", "dozens", "score"]
        words.formUnion(frequencyUnitCountWords)
        words.formUnion(frequencyTeenCountWords)
        words.formUnion(frequencyTensCountWords)
        words.formUnion(frequencyScaleCountWords)
        words.formUnion(frequencySmallQuantifierWords)
        return words
    }()

    /// Calendar and scheduling period nouns allowed immediately after
    /// `singularTimePeriodIntroducers` (`"a"`, `"per"`, `"each"`, `"every"`) or
    /// `deicticFrequencyPeriodIntroducers` (`"this"`, `"next"`, `"that"`) in frequency/rate
    /// phrases (e.g., `"a week"`, `"per day"`, `"each quarter"`, `"this week"`, `"this week before
    /// Friday"`, `"next week"`, `"this month"`, `"that day"`), provided the period noun stands as a
    /// complete period noun rather than a hyphen-joined or bare compound pre-nominal modifier
    /// (`"year-end load"`, `"month-end close"`, `"day-one launch"`, `"weekend traffic"`,
    /// `"morning load"`), and excluding non-period nouns such as `"employee"`, `"team"`,
    /// `"volume"`, `"load"`, `"customer"`, or `"release"`.
    private static let frequencyRatePeriodNouns: Set<String> = [
        "minute", "hour", "day", "week", "month", "quarter", "year",
        "sprint", "cycle", "shift", "session",
        "weekday", "weekend", "morning", "afternoon", "evening", "night",
    ]

    /// Returns `true` when `token` is a real frequency/rate count word (`frequencyRateCountWords`)
    /// or an ASCII unsigned integer literal (e.g., `"2"`, `"13"`).
    private static func isFrequencyCountToken(_ token: String) -> Bool {
        frequencyRateCountWords.contains(token)
            || (!token.isEmpty && token.allSatisfy { $0.isASCII && $0.isNumber })
    }

    /// Returns the inclusive end index of a single-token or standard multi-token English cardinal
    /// count starting at `startIdx` within the same clause, or `nil` if `richTokens[startIdx]`
    /// does not start a valid frequency/rate count.
    ///
    /// Supports:
    /// - Single-token counts matching `isFrequencyCountToken` (e.g., `"13"`, `"thirteen"`, `"forty"`, `"dozen"`).
    /// - `"a"` followed by same-clause `"few"` or `"couple"` (e.g., `"a few"`, `"a couple"`).
    /// - Compound tens + units, space- or hyphen-joined (e.g., `"twenty-one"`, `"twenty one"`,
    ///   `"twenty-four"`, `"forty-eight"`).
    /// - Multiplier + scale (`"a"`, `"an"`, ASCII digits, or unit/teen/tens/small-count quantifier
    ///   followed by same-clause `"hundred"`, `"thousand"`, `"million"`, `"billion"`, `"dozen"`,
    ///   e.g., `"a hundred"`, `"two hundred"`, `"a dozen"`, `"two dozen"`, `"several dozen"`),
    ///   plus bounded `"hundred [and] <tens[-unit] | teen | unit>"` remainders.
    private static func frequencyCountEndIndex(
        at startIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Int? {
        guard startIdx < richTokens.count,
              !richTokens[startIdx].precededByClauseBoundary,
              !richTokens[startIdx].precededByHyphen else {
            return nil
        }
        let first = richTokens[startIdx].text
        guard isFrequencyCountToken(first) else {
            return nil
        }

        var endIdx = startIdx

        // `"a few"` / `"a couple"` (same clause, non-hyphenated).
        if first == "a",
           endIdx + 1 < richTokens.count,
           !richTokens[endIdx + 1].precededByClauseBoundary,
           !richTokens[endIdx + 1].precededByHyphen,
           richTokens[endIdx + 1].text == "few" || richTokens[endIdx + 1].text == "couple" {
            endIdx += 1
        }

        // Compound tens + units (`twenty-one`, `twenty one`, `twenty-four`, `forty-eight`).
        if endIdx == startIdx,
           frequencyTensCountWords.contains(first),
           endIdx + 1 < richTokens.count,
           !richTokens[endIdx + 1].precededByClauseBoundary,
           frequencyUnitCountWords.contains(richTokens[endIdx + 1].text) {
            endIdx += 1
        }

        // Multiplier + scale (`a hundred`, `two hundred`, `a dozen`, `two dozen`, `several dozen`,
        // `2 hundred`, `twenty-four hundred`, `a few dozen`).
        let isDigits = !first.isEmpty && first.allSatisfy { $0.isASCII && $0.isNumber }
        let canMultiplyScale = isDigits
            || frequencyUnitCountWords.contains(first)
            || frequencyTeenCountWords.contains(first)
            || frequencyTensCountWords.contains(first)
            || frequencySmallQuantifierWords.contains(first)

        if canMultiplyScale,
           endIdx + 1 < richTokens.count,
           !richTokens[endIdx + 1].precededByClauseBoundary,
           frequencyScaleCountWords.contains(richTokens[endIdx + 1].text) {
            endIdx += 1
        }

        // Bounded remainder after `"hundred"` (e.g., `"two hundred and fifty"`, `"one hundred twenty-five"`).
        if richTokens[endIdx].text == "hundred" {
            var remIdx = endIdx + 1
            var sawAnd = false
            if remIdx < richTokens.count,
               !richTokens[remIdx].precededByClauseBoundary,
               !richTokens[remIdx].precededByHyphen,
               richTokens[remIdx].text == "and" {
                sawAnd = true
                remIdx += 1
            }
            if remIdx < richTokens.count,
               !richTokens[remIdx].precededByClauseBoundary,
               (!sawAnd || !richTokens[remIdx].precededByHyphen) {
                let remText = richTokens[remIdx].text
                if frequencyTensCountWords.contains(remText) {
                    endIdx = remIdx
                    if endIdx + 1 < richTokens.count,
                       !richTokens[endIdx + 1].precededByClauseBoundary,
                       frequencyUnitCountWords.contains(richTokens[endIdx + 1].text) {
                        endIdx += 1
                    }
                } else if frequencyTeenCountWords.contains(remText) || frequencyUnitCountWords.contains(remText) {
                    endIdx = remIdx
                }
            }
        }

        return endIdx
    }

    /// Strictly non-standalone pre-nominal qualifiers that cannot form a complete standalone
    /// `the <word>` object of `cross-check` (e.g. `"cross-check the staging and stream logs"`).
    /// Used exclusively inside `isCoordinatedInsideBinaryComparisonObject` for uncued
    /// `cross-check` object coordinations, keeping standalone nouns such as `"invoice"`,
    /// `"ledger"`, `"chat"`, and `"alpha"` excluded so `"I'll cross-check the invoice and pay
    /// vendors"` and `"I'll cross-check the alpha and email testers"` retain their second VP.
    private static let nonStandaloneComparisonQualifiers: Set<String> = [
        "staging", "prod",
        "primary", "secondary",
        "local", "remote",
        "internal", "external",
        "upstream", "downstream",
        "inbound", "outbound",
        "raw", "current", "previous", "prior", "old", "new",
    ]

    /// Operation/process/feature modifiers that commonly form coordinated noun-modifier pairs
    /// before a shared documentation/artifact head noun (`"the backup and restore procedures"`,
    /// `"Stripe billing and refund policies"`, `"setup and install docs"`, `"sync and export settings"`),
    /// distinguishing shared noun modification from independent VP objects such as `"the team"`,
    /// `"the client"`, `"Alice"`, or `"vendors"` paired with a distinct VP like `"and file reports"`.
    private static let compoundNounCoordinationModifiers: Set<String> = [
        "backup", "restore", "recovery", "failover", "rollback",
        "setup", "install", "uninstall", "config", "configure",
        "sync", "import", "export", "migration", "migrate",
        "login", "logout", "signup", "signin", "auth", "onboarding", "offboarding",
        "deploy", "deployment", "release", "build", "test", "testing",
        "billing", "refund", "payment", "payout", "invoicing",
        "audit", "compliance", "archive", "retention", "cleanup",
        "open", "closed", "read", "write", "create", "delete", "edit", "update",
    ]

    private struct CompoundModifierPair: Hashable {
        let first: String
        let second: String
    }

    /// Paired symmetric modifier pairs that form a shared compound-noun coordination inside
    /// `<det> <prev> and <cand> <noun>` or bare `<prev> and <cand> <noun>` (e.g., `"the upload and
    /// download timestamps"`, `"upload and download logs"`, `"import and export settings"`,
    /// `"encrypt and decrypt keys"`), keeping `"upload"` / `"download"` OUT of unconditional
    /// `compoundNounCoordinationModifiers` so `"I'll finish the audit and download logs"` still
    /// retains `"Download logs"`.
    private static let pairedCompoundNounModifiers: Set<CompoundModifierPair> = {
        let pairs: [(String, String)] = [
            ("upload", "download"),
            ("import", "export"),
            ("backup", "restore"),
            ("read", "write"),
            ("open", "closed"),
            ("open", "close"),
            ("create", "delete"),
            ("login", "logout"),
            ("inbound", "outbound"),
            ("input", "output"),
            ("request", "response"),
            ("encrypt", "decrypt"),
            ("push", "pull"),
            ("start", "stop"),
            ("enable", "disable"),
            ("install", "uninstall"),
            ("billing", "refund"),
        ]
        var set: Set<CompoundModifierPair> = []
        set.reserveCapacity(pairs.count * 2)
        for (lhs, rhs) in pairs {
            set.insert(CompoundModifierPair(first: lhs, second: rhs))
            set.insert(CompoundModifierPair(first: rhs, second: lhs))
        }
        return set
    }()

    /// Common documentation/artifact head nouns that appear at the end of compound noun-modifier
    /// coordinations (e.g., `"database backup and restore procedures"`,
    /// `"the backup and restore procedures"`, `"the backup and restore logs"`,
    /// `"the backup and restore reports"`, `"setup and install docs"`,
    /// `"sync and export settings"`, `"billing and refund policies"`),
    /// paired with `compoundNounCoordinationModifiers` to distinguish `<modifier> and <modifier> <headNoun>`
    /// from coordinated VPs such as `"email the team and file reports"` or `"email the team and notify clients"`.
    private static let compoundNounCoordinationHeads: Set<String> = [
        "procedure", "procedures",
        "policy", "policies",
        "doc", "docs", "documentation",
        "setting", "settings",
        "plan", "plans",
        "guide", "guides", "guideline", "guidelines",
        "script", "scripts",
        "test", "tests",
        "step", "steps",
        "workflow", "workflows",
        "rule", "rules",
        "standard", "standards",
        "account", "accounts",
        "permission", "permissions",
        "flow", "flows",
        "runbook", "runbooks",
        "pipeline", "pipelines",
        "config", "configs", "configuration", "configurations",
        "process", "processes",
        "schedule", "schedules",
        "manual", "manuals",
        "checklist", "checklists",
        "control", "controls",
        "option", "options",
        "routine", "routines",
        "operation", "operations",
        "log", "logs",
        "report", "reports",
        "metric", "metrics",
        "record", "records",
        "entry", "entries",
        "event", "events",
        "job", "jobs",
        "task", "tasks",
        "file", "files",
        "history", "histories",
    ]

    private static let subjectFollowingAuxiliaries: Set<String> = {
        var set = commitmentModalCues.union(infinitiveCommitmentIntroducers)
        set.formUnion(["am", "is", "are", "was", "were", "do", "does", "did", "to"])
        return set
    }()

    private static let verbExcludedTokens: Set<String> = {
        var set = negationStopwords
        set.formUnion(nounPhraseDeterminers)
        set.formUnion(commitmentModalCues)
        set.formUnion(progressiveSubjectCues)
        set.formUnion(clauseSubjectPronouns)
        set.formUnion(clauseObjectPronouns)
        return set
    }()

    /// Rule A: Reject if ANY claimed action verb matches an explicit negated verb from
    /// `negativeSubordinateClause` UNLESS top-level (non-embedded) `parentClause` contains a
    /// direct, explicit speaker-endorsed commitment to that exact verb (never via loose `and` /
    /// `and then` coordination or determiner-preceded noun/participle modifiers).
    private static func claimActionOverridesNegationWithoutPositiveCommitment(
        claimText: String,
        parentClause: String,
        negativeSubordinateClause: String
    ) -> Bool {
        let negatedVerbs = extractExplicitNegatedVerbs(in: negativeSubordinateClause)
        guard !negatedVerbs.isEmpty else { return false }
        let allNegatedVariants = negatedVerbs.reduce(into: Set<String>()) {
            $0.formUnion(stemVariants(of: $1))
        }
        let directParentCommittedVariants = extractDirectSpeakerCommittedVerbs(in: parentClause)
            .reduce(into: Set<String>()) { $0.formUnion(stemVariants(of: $1)) }

        let claimActions = extractClaimActions(in: claimText, parentClause: parentClause)
        for verb in claimActions.all {
            let variants = stemVariants(of: verb)
            if !variants.isDisjoint(with: allNegatedVariants),
               variants.isDisjoint(with: directParentCommittedVariants) {
                return true
            }
        }
        return false
    }

    private static func claimIsGroundedInPositiveParent(
        claimText: String,
        parentClause: String,
        negativeSubordinateClause: String
    ) -> Bool {
        let claimTokens = orderedSubstantiveWordTokens(claimText)
        let parentTokens = orderedSubstantiveWordTokens(parentClause)
        guard !claimTokens.isEmpty, !parentTokens.isEmpty else {
            return false
        }

        let parentSplit = splitTopLevelAndEmbeddedComplementClauses(
            orderedRichClauseTokens(parentClause),
            isClaimText: false
        )
        let directParentCommittedVerbs = extractDirectSpeakerCommittedVerbs(from: parentSplit.topLevel)
        let parentPredicates = extractParentPredicateVerbs(
            from: parentSplit.topLevel,
            directCommittedVerbs: directParentCommittedVerbs
        )
        let parentMainPredicateVerbs = parentPredicates.main
        guard !parentMainPredicateVerbs.isEmpty else {
            return false
        }
        let parentMainPredicateVariants = parentMainPredicateVerbs.reduce(into: Set<String>()) {
            $0.formUnion(stemVariants(of: $1))
        }
        let parentPurposeAllowedVariants = parentPredicates.purposeInfinitives.reduce(
            into: parentMainPredicateVariants
        ) {
            $0.formUnion(stemVariants(of: $1))
        }
        let directParentCommittedVariants = directParentCommittedVerbs.reduce(into: Set<String>()) {
            $0.formUnion(stemVariants(of: $1))
        }

        let parentVariantSets = parentTokens.map(stemVariants(of:))
        var parentConceptSets: [Set<String>] = []
        for variants in parentVariantSets {
            if let idx = parentConceptSets.firstIndex(where: { !$0.isDisjoint(with: variants) }) {
                parentConceptSets[idx].formUnion(variants)
            } else {
                parentConceptSets.append(variants)
            }
        }
        let allParentVariants = parentConceptSets.reduce(into: Set<String>()) { $0.formUnion($1) }

        let claimVariantSets = claimTokens.map(stemVariants(of:))
        let allClaimVariants = claimVariantSets.reduce(into: Set<String>()) { $0.formUnion($1) }

        let claimActions = extractClaimActions(in: claimText, parentClause: parentClause)
        guard let primaryClaimAction = claimActions.primary, !claimActions.main.isEmpty else {
            return false
        }

        // Rule A: If ANY claim action verb matches an explicit negated verb from
        // `negativeSubordinateClause`, REJECT unless top-level (non-embedded) `parentClause`
        // contains a direct, explicit speaker-endorsed commitment to that exact verb.
        let negatedSubordinateVerbs = extractExplicitNegatedVerbs(in: negativeSubordinateClause)
        let allNegatedSubordinateVariants = negatedSubordinateVerbs.reduce(into: Set<String>()) {
            $0.formUnion(stemVariants(of: $1))
        }
        if !allNegatedSubordinateVariants.isEmpty {
            let matchesNegatedVerb = claimActions.all.contains { verb in
                !stemVariants(of: verb).isDisjoint(with: allNegatedSubordinateVariants)
            }
            if matchesNegatedVerb {
                for verb in claimActions.all {
                    let variants = stemVariants(of: verb)
                    if !variants.isDisjoint(with: allNegatedSubordinateVariants),
                       variants.isDisjoint(with: directParentCommittedVariants) {
                        return false
                    }
                }
            }
        }

        // Rule B: Grounding checks (for non-negated positive claims as well as same-verb contrasts
        // that passed Rule A):
        // 1a. EVERY primary / coordinated-main claim action verb MUST intersect top-level
        //     `parentMainPredicateVerbs` (NEVER promoted from a `to <X>` purpose/prepositional
        //     phrase like `"to support staff"` -> standalone `"Support staff"`).
        let allMainClaimActionsGrounded = claimActions.main.allSatisfy { verb in
            !stemVariants(of: verb).isDisjoint(with: parentMainPredicateVariants)
        }
        guard allMainClaimActionsGrounded else {
            return false
        }

        // 1b. EVERY purpose-infinitive claim action (`to <verb> <object>`, e.g. `"confirm"` in
        //     `"Email vendors to confirm the order"`, `"delete"` in `"Email vendors to delete records"`)
        //     MUST intersect `parentMainPredicateVerbs ∪ parentPurposeInfinitiveVerbs`.
        let allPurposeClaimActionsGrounded = claimActions.purposeInfinitives.allSatisfy { verb in
            !stemVariants(of: verb).isDisjoint(with: parentPurposeAllowedVariants)
        }
        guard allPurposeClaimActionsGrounded else {
            return false
        }

        // 1c. Defense-in-depth for coordinated (non-first) parent verbs after `and` / `, then`:
        //     when the claim's primary action comes SOLELY from a coordinated verb `V2` (not
        //     `directParentCommittedVerbs`) and `V2` already has its own non-pronoun post-`and`
        //     object in `parentClause`, reject claims whose object tokens are exclusively lifted
        //     from BEFORE `and` (e.g. `"Restore the database"` on
        //     `"I'll document database backup and restore procedures"`).
        let primaryActionVariants = stemVariants(of: primaryClaimAction)
        if primaryActionVariants.isDisjoint(with: directParentCommittedVariants) {
            let matchingCoordinatedEntries = parentPredicates.coordinatedMain.filter {
                !stemVariants(of: $0.verb).isDisjoint(with: primaryActionVariants)
            }
            if !matchingCoordinatedEntries.isEmpty {
                let allClaimActionVariants = claimActions.all.reduce(into: Set<String>()) {
                    $0.formUnion(stemVariants(of: $1))
                }
                let claimObjectTokenVariants = claimVariantSets.filter {
                    $0.isDisjoint(with: allClaimActionVariants)
                }
                if !claimObjectTokenVariants.isEmpty {
                    let supportedBySomeCoordinatedEntry = matchingCoordinatedEntries.contains { entry in
                        guard entry.hasNonPronounPostAndObject else { return true }
                        let hasPostAndObjectToken = claimObjectTokenVariants.contains {
                            !$0.isDisjoint(with: entry.postAndSubstantiveVariants)
                        }
                        if hasPostAndObjectToken {
                            return true
                        }
                        let allLiftedFromPreAnd = claimObjectTokenVariants.allSatisfy {
                            !$0.isDisjoint(with: entry.preAndSubstantiveVariants)
                        }
                        return !allLiftedFromPreAnd
                    }
                    guard supportedBySomeCoordinatedEntry else {
                        return false
                    }
                }
            }
        }

        // 2. Every substantive token of the claim MUST be grounded in `parentClause` (and NO
        //    substantive token may come exclusively from `negativeSubordinateClause`), UNLESS the
        //    claim covers every substantive concept of a multi-token positive parent (e.g.,
        //    "Add latency regression check" preserving both "add" and "check" from
        //    "I'll add a check so we don't regress latency").
        let hasUngroundedToken = claimVariantSets.contains { claimVariants in
            claimVariants.isDisjoint(with: allParentVariants)
        }
        if hasUngroundedToken {
            let coversEntireMultiTokenParent = parentConceptSets.count >= 2
                && parentConceptSets.allSatisfy { !$0.isDisjoint(with: allClaimVariants) }
            guard coversEntireMultiTokenParent else {
                return false
            }
        }

        return true
    }

    private struct ClauseToken {
        let text: String
        let isProperNameCased: Bool
        let precededByClauseBoundary: Bool
        let precededByHardBoundary: Bool
        let precededByHyphen: Bool
    }

    /// Tokenizes a clause into lowercased word tokens while preserving internal apostrophes
    /// (e.g. `"I'll"`, `"don't"`, `"let's"`), proper-name casing hints, clause boundaries
    /// (`,`, `;`, `\n`, `\r`, `.`, `!`, `?`), and direct hyphen/dash joins (`"on-call"`,
    /// `"in-house"`, `"at-risk"`, `"before-tax"`).
    private static func orderedRichClauseTokens(_ raw: String) -> [ClauseToken] {
        let clauseHasLowercase = raw.contains(where: \.isLowercase)
        let chars = Array(raw)
        var tokens: [ClauseToken] = []
        var current = ""
        current.reserveCapacity(16)
        var sawClauseBoundarySinceLastToken = false
        var sawHardBoundarySinceLastToken = false
        var sawHyphenSinceLastToken = false
        var sawNonHyphenSeparatorSinceLastToken = false

        func isApostrophe(_ ch: Character) -> Bool {
            switch ch {
            case "'", "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}", "\u{2032}":
                return true
            default:
                return false
            }
        }

        func isHyphen(_ ch: Character) -> Bool {
            switch ch {
            case "-", "\u{2010}", "\u{2011}", "\u{2013}":
                return true
            default:
                return false
            }
        }

        func flushCurrent() {
            guard !current.isEmpty else { return }
            let lower = current.lowercased()
            let firstIsUpper = current.first?.isUppercase ?? false
            let hasLower = current.dropFirst().contains(where: \.isLowercase)
            let isAllCapsAcronym = current.count >= 2 && current.allSatisfy(\.isUppercase)
            let isProperNameCased = clauseHasLowercase && ((firstIsUpper && hasLower) || isAllCapsAcronym)
            let precededByHyphen = !tokens.isEmpty
                && sawHyphenSinceLastToken
                && !sawNonHyphenSeparatorSinceLastToken
                && !sawClauseBoundarySinceLastToken
            tokens.append(ClauseToken(
                text: lower,
                isProperNameCased: isProperNameCased,
                precededByClauseBoundary: sawClauseBoundarySinceLastToken,
                precededByHardBoundary: sawHardBoundarySinceLastToken,
                precededByHyphen: precededByHyphen
            ))
            current.removeAll(keepingCapacity: true)
            sawClauseBoundarySinceLastToken = false
            sawHardBoundarySinceLastToken = false
            sawHyphenSinceLastToken = false
            sawNonHyphenSeparatorSinceLastToken = false
        }

        for i in chars.indices {
            let ch = chars[i]
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if isApostrophe(ch),
                      !current.isEmpty,
                      i + 1 < chars.count,
                      chars[i + 1].isLetter {
                current.append("'")
            } else {
                flushCurrent()
                if ch == "," {
                    sawClauseBoundarySinceLastToken = true
                    sawNonHyphenSeparatorSinceLastToken = true
                } else if ch == ";" || ch == "\n" || ch == "\r" || ch == "." || ch == "!" || ch == "?" {
                    sawClauseBoundarySinceLastToken = true
                    sawHardBoundarySinceLastToken = true
                    sawNonHyphenSeparatorSinceLastToken = true
                } else if isHyphen(ch) {
                    sawHyphenSinceLastToken = true
                } else {
                    sawNonHyphenSeparatorSinceLastToken = true
                }
            }
        }
        flushCurrent()
        return tokens
    }

    /// Tokenizes a clause into lowercased word tokens while preserving internal apostrophes
    /// (e.g. `"I'll"`, `"don't"`, `"let's"`).
    private static func orderedClauseTokens(_ raw: String) -> [String] {
        orderedRichClauseTokens(raw).map(\.text)
    }

    /// Strips ONLY embedded question/conditional complement clauses (`whether ...`, `if ...`,
    /// `why ...`, `when ...`, `where ...`, `who ...`, `whom ...`, `whose ...`, `what ...`,
    /// `which ...`, `how ...`) and epistemic `that` complement clauses introduced after an
    /// investigative/epistemic verb (`check`, `ask`, `see`, `verify`, `confirm`, ...).
    ///
    /// Does NOT terminate stripping on a bare parenthetical comma (e.g. `, after lunch,`) so
    /// embedded clauses with parenthetical modifiers (`"whether Alice, after lunch, can call Bob"`)
    /// stay fully stripped. Terminates ONLY at:
    /// - hard boundaries (`;`, `\n`, `\r`, `.`, `!`, `?`),
    /// - in `parentClause` (`isClaimText == false`): `and then` ONLY when immediately followed by
    ///   an explicit independent-clause first-person commitment cue (`and then I'll`, `and then I will`,
    ///   `and then we'll`, `and then we will`, `and then let's`, `and then I need to`, ...), NEVER
    ///   on bare `and then <verb>` (so `"whether Alice can first email Pat and then call Bob"` stays
    ///   completely inside the embedded span),
    /// - in `claimText` (`isClaimText == true`): `and then` / `or then` UNLESS the exact
    ///   `<prev> and then <next>` sequence appears verbatim inside one of `parentClause`'s own
    ///   embedded complement clauses,
    /// - `,` followed by an independent-clause resumption cue (`, then`, `, and then`,
    ///   `, and I'll`, `, and I will`, `, and we'll`, `, and we will`, `, I'll`, `, I will`,
    ///   `, we'll`, `, we will`, `, I am going to`, `, we are going to`, `, let's`,
    ///   `, next I'll`, `, next we'll`, `, and <active VP>`, or in `claimText` `, and` / `, then`).
    /// Leading conditionals (e.g. `"If needed, I'll check ..."`) are never stripped at clause start.
    private static func splitTopLevelAndEmbeddedComplementClauses(
        _ richTokens: [ClauseToken],
        isClaimText: Bool = false,
        parentEmbeddedSpans: [[String]] = []
    ) -> (topLevel: [ClauseToken], embeddedSpans: [[String]]) {
        guard richTokens.count >= 2 else { return (richTokens, []) }
        let tokens = richTokens.map(\.text)

        var result: [ClauseToken] = []
        result.reserveCapacity(richTokens.count)
        var embeddedSpans: [[String]] = []

        func containsContiguousSubsequence(_ needle: [String], in haystack: [String]) -> Bool {
            guard !needle.isEmpty, haystack.count >= needle.count else { return false }
            for start in 0...(haystack.count - needle.count) {
                var matched = true
                for offset in 0..<needle.count where haystack[start + offset] != needle[offset] {
                    matched = false
                    break
                }
                if matched {
                    return true
                }
            }
            return false
        }

        func advanceClauseContentStart(from start: Int) -> Int {
            var idx = start
            while idx < tokens.count && leadingImperativeFillers.contains(tokens[idx]) {
                idx += 1
            }
            return idx
        }

        func startsFirstPersonIndependentResumption(at idx: Int) -> Bool {
            guard idx < tokens.count else { return false }
            let t = tokens[idx]
            if firstPersonContractedResumptionCues.contains(t) {
                return true
            }
            if (t == "i" || t == "we"),
               idx + 1 < tokens.count,
               !richTokens[idx + 1].precededByClauseBoundary,
               firstPersonResumptionFollowups.contains(tokens[idx + 1]) {
                return true
            }
            return false
        }

        func isEmbeddedClauseTerminator(at idx: Int) -> Bool {
            guard idx < richTokens.count else { return true }
            let rt = richTokens[idx]
            let t = rt.text

            // 1. Hard clause boundaries (`;`, `\n`, `\r`, `.`, `!`, `?`) always end the embedded span.
            if rt.precededByHardBoundary {
                return true
            }

            // 2. Unpunctuated `and then` (and `or then` in claims):
            //    - In `parentClause`: ONLY exit when followed by an explicit independent-clause
            //      first-person commitment cue (`and then I'll`, `and then we will`, `and then let's`, ...).
            //    - In `claimText`: exit UNLESS `<prev> and then <next>` appears verbatim inside
            //      one of `parentClause`'s own embedded complement spans.
            if (t == "and" || (isClaimText && t == "or")),
               idx + 1 < tokens.count,
               !richTokens[idx + 1].precededByClauseBoundary,
               tokens[idx + 1] == "then" {
                if isClaimText {
                    let isVerbatimInParentEmbedded: Bool = {
                        guard idx > 0,
                              !rt.precededByClauseBoundary,
                              idx + 2 < tokens.count,
                              !richTokens[idx + 2].precededByClauseBoundary,
                              !parentEmbeddedSpans.isEmpty else {
                            return false
                        }
                        let needle = [tokens[idx - 1], t, "then", tokens[idx + 2]]
                        return parentEmbeddedSpans.contains { containsContiguousSubsequence(needle, in: $0) }
                    }()
                    if !isVerbatimInParentEmbedded {
                        return true
                    }
                } else if idx + 2 < tokens.count,
                          !richTokens[idx + 2].precededByClauseBoundary,
                          startsFirstPersonIndependentResumption(at: idx + 2) {
                    return true
                }
            }

            // 3. Bare parenthetical commas (`, after lunch,`) do NOT end the embedded span;
            //    require an independent-clause resumption cue immediately after the comma.
            guard rt.precededByClauseBoundary else {
                return false
            }

            if t == "then" {
                return true
            }
            if startsFirstPersonIndependentResumption(at: idx) {
                return true
            }
            if t == "next",
               idx + 1 < tokens.count,
               !richTokens[idx + 1].precededByClauseBoundary,
               startsFirstPersonIndependentResumption(at: idx + 1) {
                return true
            }
            if t == "and" || (isClaimText && t == "or") {
                let nextIdx = idx + 1
                guard nextIdx < tokens.count, !richTokens[nextIdx].precededByClauseBoundary else {
                    return false
                }
                if startsFirstPersonIndependentResumption(at: nextIdx) {
                    return true
                }
                if let verbIdx = advanceToVerbIndex(
                    from: nextIdx,
                    in: tokens,
                    skippableAuxiliaries: ["to", "then"]
                ) {
                    let verb = tokens[verbIdx]
                    let isActiveVerb = !clausePrepositions.contains(verb)
                        && !embeddedClauseAuxiliaries.contains(verb)
                        && !coordinatedVerbExcludedExtras.contains(verb)
                        && !embeddedClauseComplementizers.contains(verb)
                        && !isPastParticipleNounModifier(at: verbIdx, in: tokens)
                        && !isLikelyPastParticiple(verb)
                        && !isLikelyPluralOrThirdPersonS(verb)
                        && !(richTokens[verbIdx].isProperNameCased && !rt.isProperNameCased)
                    if isActiveVerb {
                        let hasNextSameClause = (verbIdx + 1 < tokens.count)
                            && !richTokens[verbIdx + 1].precededByClauseBoundary
                        if isClaimText {
                            if !hasNextSameClause || !embeddedClauseAuxiliaries.contains(tokens[verbIdx + 1]) {
                                return true
                            }
                        } else if hasNextSameClause && isUnambiguousVPObjectToken(at: verbIdx + 1, in: richTokens) {
                            return true
                        }
                    }
                }
            }
            return false
        }

        var i = 0
        var currentClauseContentStart = advanceClauseContentStart(from: 0)
        var sawEpistemicVerbInClause = false

        while i < richTokens.count {
            if i > 0 && richTokens[i].precededByClauseBoundary {
                sawEpistemicVerbInClause = false
                currentClauseContentStart = advanceClauseContentStart(from: i)
            }

            let tok = tokens[i]
            let isEmbeddedStart: Bool = {
                if tok == "whether" && i > 0 {
                    return true
                }
                guard i > currentClauseContentStart else { return false }
                if embeddedClauseComplementizers.contains(tok) {
                    return true
                }
                if tok == "that", sawEpistemicVerbInClause, i + 1 < tokens.count,
                   !richTokens[i + 1].precededByClauseBoundary {
                    let next = tokens[i + 1]
                    var boundaryIdx = i + 1
                    while boundaryIdx < richTokens.count && !isEmbeddedClauseTerminator(at: boundaryIdx) {
                        boundaryIdx += 1
                    }
                    return nounPhraseDeterminers.contains(next)
                        || clauseSubjectPronouns.contains(next)
                        || commitmentModalCues.contains(next)
                        || progressiveSubjectCues.contains(next)
                        || next == "it" || next == "there" || next == "it's"
                        || tokens[(i + 1)..<boundaryIdx].contains(where: { embeddedClauseAuxiliaries.contains($0) })
                }
                return false
            }()

            if isEmbeddedStart {
                // Remove ONLY the embedded complement span up to the next valid terminator.
                let spanStart = i
                i += 1
                while i < richTokens.count && !isEmbeddedClauseTerminator(at: i) {
                    i += 1
                }
                embeddedSpans.append(Array(tokens[spanStart..<i]))
                continue
            }

            result.append(richTokens[i])
            if epistemicComplementVerbs.contains(tok) {
                sawEpistemicVerbInClause = true
            }
            i += 1
        }

        return (result, embeddedSpans)
    }

    private static func stripEmbeddedComplementClauses(
        _ richTokens: [ClauseToken],
        isClaimText: Bool = false,
        parentEmbeddedSpans: [[String]] = []
    ) -> [ClauseToken] {
        splitTopLevelAndEmbeddedComplementClauses(
            richTokens,
            isClaimText: isClaimText,
            parentEmbeddedSpans: parentEmbeddedSpans
        ).topLevel
    }

    /// Returns `true` ONLY when `richTokens[index]` is an unambiguous VP object/complement
    /// proving that the preceding token is a coordinated/sequential verb rather than a compound
    /// noun modifier (e.g., `"backup and restore procedures"`).
    private static func isUnambiguousVPObjectToken(at index: Int, in richTokens: [ClauseToken]) -> Bool {
        guard index >= 0, index < richTokens.count else { return false }
        let token = richTokens[index]
        return nounPhraseDeterminers.contains(token.text)
            || clauseObjectPronouns.contains(token.text)
            || verbGoverningPrepositionsAndParticles.contains(token.text)
            || token.isProperNameCased
    }

    /// Returns `true` when `richTokens[index]` is a plausible lowercase bare common-noun or
    /// modifier object token (e.g. `"clients"`, `"vendors"`, `"accounts"`), excluding stopwords,
    /// modals, auxiliaries, prepositions, and clause conjunctions.
    private static func isBareNounOrModifierObjectToken(at index: Int, in richTokens: [ClauseToken]) -> Bool {
        guard index >= 0, index < richTokens.count else { return false }
        let tok = richTokens[index].text
        return tok.count >= 2
            && !verbExcludedTokens.contains(tok)
            && !clausePrepositions.contains(tok)
            && !embeddedClauseAuxiliaries.contains(tok)
            && !coordinatedVerbExcludedExtras.contains(tok)
            && !embeddedClauseComplementizers.contains(tok)
    }

    /// Returns `true` when the object immediately preceding `and`/`or` at `conjIdx` forms a
    /// complete closed object NP — a capitalized proper name (`Alice`), an object pronoun
    /// (`him`/`her`/`them`/`it`/`us`), or a determiner-introduced object phrase (`the team`,
    /// `our clients`, `the closed accounts`) whose head is NOT a determiner-introduced adjective
    /// pair (`the open and closed accounts`) — and NEVER an un-determined bare lowercase noun
    /// modifier chain (`database backup` in `database backup and restore procedures`).
    private static func isClosedObjectNPBeforeConjunction(
        at conjIdx: Int,
        afterBaseVerb baseIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Bool {
        guard conjIdx >= baseIdx + 2, conjIdx < richTokens.count else { return false }
        let prevIdx = conjIdx - 1
        let prev = richTokens[prevIdx]

        if prev.isProperNameCased {
            return true
        }
        if clauseObjectPronouns.contains(prev.text) {
            return true
        }

        guard !nounPhraseDeterminers.contains(prev.text),
              !clausePrepositions.contains(prev.text),
              !isLikelyPastParticiple(prev.text) else {
            return false
        }

        let minSearch = max(baseIdx + 1, prevIdx - 3)
        var k = prevIdx
        while k > minSearch {
            if richTokens[k].precededByClauseBoundary {
                break
            }
            k -= 1
            let tok = richTokens[k].text
            if tok == "and" || tok == "or" {
                break
            }
            if nounPhraseDeterminers.contains(tok) {
                if k == prevIdx - 1 && determinerAdjectivePairCues.contains(prev.text) {
                    return false
                }
                return true
            }
        }
        return false
    }

    private static func isLikelyPastParticiple(_ token: String) -> Bool {
        token.count >= 4 && token.hasSuffix("ed") && !baseFormEdVerbs.contains(token)
    }

    private static func isLikelyPluralOrThirdPersonS(_ token: String) -> Bool {
        token.count >= 4
            && token.hasSuffix("s")
            && !token.hasSuffix("ss")
            && !token.hasSuffix("us")
            && !token.hasSuffix("is")
            && !baseFormSingleSVerbs.contains(token)
    }

    private static func isKnownOrLyAdverb(_ token: String) -> Bool {
        if preVerbSkipAdverbs.contains(token) {
            return true
        }
        return token.count >= 6 && token.hasSuffix("ly") && !nonAdverbLyWords.contains(token)
    }

    private static func isAdverbBeforeVerb(_ token: String, nextToken: String?) -> Bool {
        guard isKnownOrLyAdverb(token), let next = nextToken else {
            return false
        }
        return next.count >= 2
            && !negationStopwords.contains(next)
            && !nounPhraseDeterminers.contains(next)
            && !clausePrepositions.contains(next)
    }

    private static let nonPossessiveApostropheSContractions: Set<String> = [
        "let's", "he's", "she's", "it's", "that's", "there's", "what's", "who's", "here's", "where's",
    ]

    private static func isDeterminerOrPossessive(_ token: String) -> Bool {
        nounPhraseDeterminers.contains(token)
            || (token.count >= 4 && token.hasSuffix("'s") && !nonPossessiveApostropheSContractions.contains(token))
    }

    private static func isDeterminerPreceded(at index: Int, in tokens: [String]) -> Bool {
        if index > 0 && nounPhraseDeterminers.contains(tokens[index - 1]) {
            return true
        }
        if index > 1 && nounPhraseDeterminers.contains(tokens[index - 2]) && isKnownOrLyAdverb(tokens[index - 1]) {
            return true
        }
        return false
    }

    private static func isDeterminerOrPossessivePreceded(at index: Int, in tokens: [String]) -> Bool {
        if index > 0 && isDeterminerOrPossessive(tokens[index - 1]) {
            return true
        }
        if index > 1 && isDeterminerOrPossessive(tokens[index - 2]) && isKnownOrLyAdverb(tokens[index - 1]) {
            return true
        }
        return false
    }

    private static func isPastParticipleNounModifier(at index: Int, in tokens: [String]) -> Bool {
        let token = tokens[index]
        guard token.count >= 4, token.hasSuffix("ed"), index + 1 < tokens.count else {
            return false
        }
        let next = tokens[index + 1]
        return next.count >= 2
            && !nounPhraseDeterminers.contains(next)
            && !clauseObjectPronouns.contains(next)
            && !clausePrepositions.contains(next)
            && !negationStopwords.contains(next)
    }

    private static func advanceToVerbIndex(
        from start: Int,
        in tokens: [String],
        skippableAuxiliaries: Set<String>
    ) -> Int? {
        var j = start
        while j < tokens.count {
            let tok = tokens[j]
            if skippableAuxiliaries.contains(tok),
               j + 1 < tokens.count,
               !nounPhraseDeterminers.contains(tokens[j + 1]) {
                j += 1
                continue
            }
            let nextTok = (j + 1 < tokens.count) ? tokens[j + 1] : nil
            if isAdverbBeforeVerb(tok, nextToken: nextTok)
                || (isKnownOrLyAdverb(tok) && (nextTok == "be" || nextTok == "been" || nextTok == "being")) {
                j += 1
                continue
            }
            break
        }
        guard j < tokens.count else { return nil }
        guard !isDeterminerPreceded(at: j, in: tokens) else { return nil }
        let word = tokens[j]
        guard word.count >= 2, !verbExcludedTokens.contains(word) else {
            return nil
        }
        return j
    }

    /// Extracts explicit negated verb(s) directly governed by a negation/prevention cue in
    /// `negativeSubordinateClause` (e.g. `don't close`, `to avoid calling`, `in order not to call`,
    /// `lest we call`, plus coordinated `and`/`or` verbs).
    private static func extractExplicitNegatedVerbs(in negativeSubordinateClause: String) -> [String] {
        let richTokens = orderedRichClauseTokens(negativeSubordinateClause)
        let tokens = richTokens.map(\.text)
        guard !tokens.isEmpty else { return [] }

        var verbIndices: [Int] = []
        var seenIndices: Set<Int> = []

        func recordVerb(at idx: Int) {
            if seenIndices.insert(idx).inserted {
                verbIndices.append(idx)
            }
        }

        func collectCoordinatedNegatedVerbs(after baseIndex: Int) {
            // Immediate coordination: e.g. "don't call and text the vendor", "avoid closing or deleting"
            var cursor = baseIndex
            while cursor + 1 < tokens.count,
                  tokens[cursor + 1] == "and" || tokens[cursor + 1] == "or" {
                guard let nextVerb = advanceToVerbIndex(
                    from: cursor + 2,
                    in: tokens,
                    skippableAuxiliaries: ["to", "be", "being", "have"]
                ) else {
                    break
                }
                recordVerb(at: nextVerb)
                cursor = nextVerb
            }
            // VP-level coordination later in the subordinate clause: e.g. "don't close the account and delete the records"
            // or "don't email Alice and call Bob" or "don't email Alice and notify clients"
            if baseIndex + 2 < tokens.count {
                for m in (baseIndex + 2)..<tokens.count where tokens[m] == "and" || tokens[m] == "or" {
                    let sawSequentialThen = (m + 1 < tokens.count)
                        && !richTokens[m + 1].precededByClauseBoundary
                        && tokens[m + 1] == "then"
                    guard let coordIdx = advanceToVerbIndex(
                        from: m + 1,
                        in: tokens,
                        skippableAuxiliaries: ["to", "then", "be", "being"]
                    ),
                    !isPastParticipleNounModifier(at: coordIdx, in: tokens),
                    !clausePrepositions.contains(tokens[coordIdx]),
                    !coordinatedVerbExcludedExtras.contains(tokens[coordIdx]),
                    coordIdx + 1 < tokens.count else {
                        continue
                    }
                    if richTokens[coordIdx].isProperNameCased && !richTokens[baseIndex].isProperNameCased {
                        continue
                    }
                    guard !richTokens[coordIdx + 1].precededByClauseBoundary else {
                        continue
                    }
                    if isUnambiguousVPObjectToken(at: coordIdx + 1, in: richTokens)
                        || (isBareNounOrModifierObjectToken(at: coordIdx + 1, in: richTokens)
                            && (sawSequentialThen || isClosedObjectNPBeforeConjunction(at: m, afterBaseVerb: baseIndex, in: richTokens))) {
                        recordVerb(at: coordIdx)
                    }
                }
            }
        }

        for i in tokens.indices {
            let tok = tokens[i]
            if explicitNegationVerbCues.contains(tok) {
                if let verbIdx = advanceToVerbIndex(
                    from: i + 1,
                    in: tokens,
                    skippableAuxiliaries: ["to", "be", "being", "have"]
                ) {
                    recordVerb(at: verbIdx)
                    collectCoordinatedNegatedVerbs(after: verbIdx)
                } else if tok.hasPrefix("prevent") {
                    // Handle "prevent <object> from <gerund>" (e.g., "to prevent the build from breaking")
                    let limit = min(tokens.count, i + 6)
                    for m in (i + 1)..<limit where tokens[m] == "from" {
                        if let verbIdx = advanceToVerbIndex(
                            from: m + 1,
                            in: tokens,
                            skippableAuxiliaries: ["being"]
                        ) {
                            recordVerb(at: verbIdx)
                            collectCoordinatedNegatedVerbs(after: verbIdx)
                            break
                        }
                    }
                }
            } else if tok == "lest" {
                // "lest <subject> [modal] [adverb] <verb>" (e.g. "lest we call the vendor")
                var j = i + 1
                if j < tokens.count {
                    if nounPhraseDeterminers.contains(tokens[j]) {
                        j += 2
                    } else {
                        j += 1
                    }
                }
                while j < tokens.count && ["should", "would", "might", "may", "could", "be", "have"].contains(tokens[j]) {
                    j += 1
                }
                if let verbIdx = advanceToVerbIndex(
                    from: j,
                    in: tokens,
                    skippableAuxiliaries: ["be", "have"]
                ) {
                    recordVerb(at: verbIdx)
                    collectCoordinatedNegatedVerbs(after: verbIdx)
                }
            }
        }

        if !verbIndices.isEmpty {
            return verbIndices.map { tokens[$0] }
        }

        // Conservative fallback when a preventive subordinate phrasing lacks an explicit cue above:
        // take the first non-adverb substantive token that is NOT preceded by a determiner.
        for i in tokens.indices {
            let tok = tokens[i]
            if tok.count >= 2,
               !verbExcludedTokens.contains(tok),
               !isDeterminerPreceded(at: i, in: tokens),
               !isKnownOrLyAdverb(tok) {
                return [tok]
            }
        }
        return []
    }

    private static let directFirstPersonContractedModalCues: Set<String> = [
        "i'll", "we'll", "i'd", "we'd", "let's", "lets",
    ]

    private static let directFirstPersonBareModals: Set<String> = [
        "will", "shall", "should", "must", "can", "could", "would",
    ]

    private static let directFirstPersonInfinitiveSubjectCues: Set<String> = [
        "i", "we", "i'm", "we're", "i'll", "we'll", "i'd", "we'd", "i've", "we've",
    ]

    private static let directFirstPersonInfinitiveBridgeAuxiliaries: Set<String> = [
        "am", "are", "will", "shall", "should", "must", "can", "could", "would", "have", "had",
    ]

    /// Extracts ONLY direct, explicit speaker-endorsed committed verbs from the top-level
    /// (non-embedded) `parentClause` — specifically verbs immediately governed by a first-person
    /// commitment cue (`I'll <V>`, `I will <V>`, `we'll <V>`, `we will <V>`, `I'm going to <V>`,
    /// `we're going to <V>`, `I need to <V>`, `we need to <V>`, `I have to <V>`, `we have to <V>`,
    /// `I plan to <V>`, `we plan to <V>`, `let's <V>`, `I should <V>`, `we should <V>`,
    /// `I must <V>`, `we must <V>`, `I can <V>`, `we can <V>`, first-person progressive `I'm <V-ing>`
    /// / `I'll be <V-ing>`, or clause-initial imperative `<V>`).
    ///
    /// STRICTLY EXCLUDES:
    /// - embedded complement clauses (`whether ...`, `if ...`, epistemic `that ...`),
    /// - loose `and` / `or` / `and then` / `, then` coordination without an explicit commitment cue,
    /// - third-person modals (`Alice can call Bob`),
    /// - passive modals/infinitives (`can be closed`, `needs to be closed`), and
    /// - determiner-preceded noun/participle modifiers (`the closed accounts`, `the backup and restore procedures`).
    private static func extractDirectSpeakerCommittedVerbs(in parentClause: String) -> [String] {
        let richTokens = stripEmbeddedComplementClauses(
            orderedRichClauseTokens(parentClause),
            isClaimText: false
        )
        return extractDirectSpeakerCommittedVerbs(from: richTokens)
    }

    private static func extractDirectSpeakerCommittedVerbs(from richTokens: [ClauseToken]) -> [String] {
        let tokens = richTokens.map(\.text)
        guard !tokens.isEmpty else { return [] }

        var verbIndices: [Int] = []
        var seenIndices: Set<Int> = []

        func recordVerb(at idx: Int) {
            guard !isDeterminerPreceded(at: idx, in: tokens),
                  !isPastParticipleNounModifier(at: idx, in: tokens) else {
                return
            }
            if seenIndices.insert(idx).inserted {
                verbIndices.append(idx)
            }
        }

        func isFirstPersonModalCue(at idx: Int) -> Bool {
            guard idx >= 0, idx < tokens.count else { return false }
            let token = tokens[idx]
            if directFirstPersonContractedModalCues.contains(token) {
                return true
            }
            if directFirstPersonBareModals.contains(token),
               idx > 0,
               !richTokens[idx].precededByClauseBoundary,
               tokens[idx - 1] == "i" || tokens[idx - 1] == "we" {
                return true
            }
            return false
        }

        func isFirstPersonPreceded(before idx: Int) -> Bool {
            guard idx > 0, !richTokens[idx].precededByClauseBoundary else { return false }
            let prev = tokens[idx - 1]
            if directFirstPersonInfinitiveSubjectCues.contains(prev) {
                return true
            }
            if idx > 1,
               !richTokens[idx - 1].precededByClauseBoundary,
               (directFirstPersonInfinitiveBridgeAuxiliaries.contains(prev) || isKnownOrLyAdverb(prev)) {
                let prev2 = tokens[idx - 2]
                if directFirstPersonInfinitiveSubjectCues.contains(prev2) {
                    return true
                }
            }
            return false
        }

        for i in tokens.indices {
            let tok = tokens[i]
            if isFirstPersonModalCue(at: i) {
                // NEVER skip `be` here: passive modals (`can be closed`, `will be closed`)
                // are NOT active speaker commitments.
                if let verbIdx = advanceToVerbIndex(
                    from: i + 1,
                    in: tokens,
                    skippableAuxiliaries: []
                ) {
                    let isInfinitiveIntroducerBeforeTo = (infinitiveCommitmentIntroducers.contains(tokens[verbIdx]) || tokens[verbIdx] == "got")
                        && verbIdx + 1 < tokens.count
                        && tokens[verbIdx + 1] == "to"
                    if !isInfinitiveIntroducerBeforeTo {
                        recordVerb(at: verbIdx)
                    }
                }
            } else if (tok == "gonna" || tok == "wanna" || tok == "gotta"),
                      isFirstPersonPreceded(before: i) {
                if let verbIdx = advanceToVerbIndex(
                    from: i + 1,
                    in: tokens,
                    skippableAuxiliaries: []
                ) {
                    recordVerb(at: verbIdx)
                }
            } else if tok == "to",
                      i == 0
                        || (!richTokens[i].precededByClauseBoundary
                            && (infinitiveCommitmentIntroducers.contains(tokens[i - 1]) || tokens[i - 1] == "got")
                            && isFirstPersonPreceded(before: i - 1)) {
                // NEVER skip `be` here so passive infinitives (`needs to be closed`,
                // `going to be closed`) do not authorize an active commitment.
                if let verbIdx = advanceToVerbIndex(
                    from: i + 1,
                    in: tokens,
                    skippableAuxiliaries: []
                ) {
                    recordVerb(at: verbIdx)
                }
            } else {
                let isFirstPersonProgressiveCue: Bool = {
                    if tok == "i'm" || tok == "we're" {
                        return true
                    }
                    if (tok == "am" || tok == "are"),
                       i > 0,
                       !richTokens[i].precededByClauseBoundary,
                       (tokens[i - 1] == "i" || tokens[i - 1] == "we") {
                        return true
                    }
                    if tok == "be", i > 0, !richTokens[i].precededByClauseBoundary {
                        if isFirstPersonModalCue(at: i - 1) {
                            return true
                        }
                        if i > 1,
                           !richTokens[i - 1].precededByClauseBoundary,
                           isKnownOrLyAdverb(tokens[i - 1]),
                           isFirstPersonModalCue(at: i - 2) {
                            return true
                        }
                    }
                    return false
                }()
                if isFirstPersonProgressiveCue,
                   let verbIdx = advanceToVerbIndex(
                       from: i + 1,
                       in: tokens,
                       skippableAuxiliaries: []
                   ) {
                    let candidate = tokens[verbIdx]
                    if candidate.count >= 5,
                       candidate.hasSuffix("ing"),
                       candidate != "going",
                       candidate != "being" {
                        recordVerb(at: verbIdx)
                    }
                }
            }
        }

        // Clause-initial imperative `<V>` or clause-initial first-person finite `<I|we> <V>`,
        // evaluated ONLY at index 0 and after hard boundaries (`;`, `\n`, `\r`, `.`, `!`, `?`).
        var clauseStarts: [Int] = [0]
        for idx in 1..<richTokens.count where richTokens[idx].precededByHardBoundary {
            clauseStarts.append(idx)
        }
        for clauseStart in clauseStarts {
            var startIdx = clauseStart
            while startIdx < tokens.count,
                  leadingImperativeFillers.contains(tokens[startIdx]),
                  (startIdx == clauseStart || !richTokens[startIdx].precededByClauseBoundary) {
                startIdx += 1
            }
            guard startIdx < tokens.count,
                  (startIdx == clauseStart || !richTokens[startIdx].precededByClauseBoundary) else {
                continue
            }

            let lead = tokens[startIdx]
            let hasSameClauseNext = (startIdx + 1 < tokens.count)
                && !richTokens[startIdx + 1].precededByClauseBoundary
            let nextTok = hasSameClauseNext ? tokens[startIdx + 1] : nil

            if lead == "i" || lead == "we" {
                if let verbIdx = advanceToVerbIndex(
                    from: startIdx + 1,
                    in: tokens,
                    skippableAuxiliaries: []
                ) {
                    let word = tokens[verbIdx]
                    if !subjectFollowingAuxiliaries.contains(word) {
                        recordVerb(at: verbIdx)
                    }
                }
            } else if !isDeterminerPreceded(at: startIdx, in: tokens),
                      !verbExcludedTokens.contains(lead),
                      !clausePrepositions.contains(lead),
                      !embeddedClauseAuxiliaries.contains(lead),
                      !coordinatedVerbExcludedExtras.contains(lead),
                      !isLikelyPastParticiple(lead),
                      !isLikelyPluralOrThirdPersonS(lead),
                      !(nextTok.map { subjectFollowingAuxiliaries.contains($0) } ?? false),
                      !(infinitiveCommitmentIntroducers.contains(lead) && nextTok == "to") {
                recordVerb(at: startIdx)
            }
        }

        return verbIndices.map { tokens[$0] }
    }

    private struct CoordinatedParentVerb {
        let verb: String
        let preAndSubstantiveVariants: Set<String>
        let postAndSubstantiveVariants: Set<String>
        let hasNonPronounPostAndObject: Bool
    }

    private struct ParentPredicateVerbs {
        let directCommitted: [String]
        let coordinatedMain: [CoordinatedParentVerb]
        let purposeInfinitives: [String]

        var main: [String] {
            var verbs: [String] = []
            var seen: Set<String> = []
            for verb in directCommitted {
                if seen.insert(verb).inserted {
                    verbs.append(verb)
                }
            }
            for entry in coordinatedMain {
                if seen.insert(entry.verb).inserted {
                    verbs.append(entry.verb)
                }
            }
            return verbs
        }
    }

    private struct ClaimActionVerbs {
        let primary: String?
        let main: [String]
        let purposeInfinitives: [String]

        var all: [String] {
            var verbs: [String] = []
            var seen: Set<String> = []
            for verb in main {
                if seen.insert(verb).inserted {
                    verbs.append(verb)
                }
            }
            for verb in purposeInfinitives {
                if seen.insert(verb).inserted {
                    verbs.append(verb)
                }
            }
            return verbs
        }
    }

    private static func substantiveStemVariants(from richTokens: ArraySlice<ClauseToken>) -> Set<String> {
        var variants: Set<String> = []
        for token in richTokens {
            for word in orderedSubstantiveWordTokens(token.text) {
                variants.formUnion(stemVariants(of: word))
            }
        }
        return variants
    }

    /// Builds the structured sets of top-level predicate verbs in `parentClause` for positive-parent
    /// grounding (Rule B), keeping main predicate verbs strictly separate from purpose infinitives:
    /// 1. `directCommitted` (direct speaker-endorsed commitments in top-level `parentClause`),
    /// 2. `coordinatedMain`: coordinated/sequential active non-`-ed` base verbs immediately after
    ///    `and` / `, and` / `and then` / `, then` in top-level `parentClause` (e.g. `"notify"` in
    ///    `"I'll email vendors and notify clients"`, `"file"` in `"I'll email the team and file reports"`,
    ///    `"call"` in `"I'll email Alice and call Bob"`, `"deploy"` in `"I'll build and deploy"`),
    ///    excluding determiner/possessive-preceded noun/participle modifiers (e.g. `"the open and
    ///    closed accounts"`) and compound noun-modifier coordinations only when there is genuine
    ///    evidence of shared noun modification (`"database backup and restore procedures"`,
    ///    `"the backup and restore procedures"`, `"Stripe billing and refund policies"`),
    /// 3. `purposeInfinitives`: purpose-infinitive active base verbs (`to <verb> <object>`, e.g.
    ///    `"confirm"` in `"I'll email vendors to confirm the order"`), kept SEPARATE from `main`
    ///    so `to <X>` can ONLY authorize secondary purpose actions in a claim and NEVER a standalone
    ///    primary or coordinated-main claim action (e.g. `"to support staff"` cannot authorize
    ///    standalone `"Support staff"`).
    private static func extractParentPredicateVerbs(
        from topLevelRichTokens: [ClauseToken],
        directCommittedVerbs: [String]
    ) -> ParentPredicateVerbs {
        guard !directCommittedVerbs.isEmpty else {
            return ParentPredicateVerbs(directCommitted: [], coordinatedMain: [], purposeInfinitives: [])
        }
        let purposeInfinitives = extractPurposeInfinitiveVerbs(from: topLevelRichTokens)
        let tokens = topLevelRichTokens.map(\.text)
        guard tokens.count >= 3 else {
            return ParentPredicateVerbs(
                directCommitted: directCommittedVerbs,
                coordinatedMain: [],
                purposeInfinitives: purposeInfinitives
            )
        }

        let directCommittedSet = Set(directCommittedVerbs)
        var coordinatedMain: [CoordinatedParentVerb] = []

        for i in 1..<(tokens.count - 1) {
            let tok = tokens[i]
            let isAndCoord = tok == "and"
            let isCommaThenSeq = tok == "then" && topLevelRichTokens[i].precededByClauseBoundary
            guard isAndCoord || isCommaThenSeq else { continue }

            let sawSequentialThen = isCommaThenSeq || (
                i + 1 < tokens.count
                && !topLevelRichTokens[i + 1].precededByClauseBoundary
                && tokens[i + 1] == "then"
            )
            let skippable: Set<String> = isAndCoord ? ["to", "then"] : ["to"]
            guard let candIdx = advanceToVerbIndex(
                from: i + 1,
                in: tokens,
                skippableAuxiliaries: skippable
            ) else {
                continue
            }
            guard !((i + 1)...candIdx).contains(where: { topLevelRichTokens[$0].precededByClauseBoundary }) else {
                continue
            }

            let cand = tokens[candIdx]
            guard !isDeterminerOrPossessivePreceded(at: candIdx, in: tokens),
                  !isPastParticipleNounModifier(at: candIdx, in: tokens),
                  !isLikelyPastParticiple(cand),
                  !isLikelyPluralOrThirdPersonS(cand),
                  !clausePrepositions.contains(cand),
                  !embeddedClauseAuxiliaries.contains(cand),
                  !coordinatedVerbExcludedExtras.contains(cand),
                  !embeddedClauseComplementizers.contains(cand),
                  !(topLevelRichTokens[candIdx].isProperNameCased && !topLevelRichTokens[i].isProperNameCased) else {
                continue
            }

            // Exclude determiner/possessive-preceded modifier/noun coordinations, binary-comparison
            // object coordinations, and compound noun-modifier coordinations ONLY when there is
            // genuine evidence of shared noun modification:
            // - "the open and closed accounts", "the closed and open accounts", end-of-clause
            //   "the deck and report"
            // - "<compareVerb> [the/our/...] <item1> and <cand> <headNoun>" (e.g. "compare the
            //   backup and download logs side by side", "compare the alpha and beta logs",
            //   "contrast the staging and stream logs", "cross-check the alpha and beta logs")
            // - "database backup and restore procedures", "database backup and restore"
            //   (two consecutive bare lowercase noun modifiers before `and`)
            // - "the backup and restore procedures", "Stripe billing and refund policies",
            //   "setup and install docs", "sync and export settings" (an operation/process/feature
            //   modifier paired with a shared documentation/artifact head noun)
            // while preserving genuine VP coordinations such as `"I'll finish the audit and submit reports"`,
            // `"I'll email the team and file reports"`, `"I'll email vendors and notify clients"`,
            // `"I'll email Alice and notify clients"`, `"I'll email the team and call Bob"`, and
            // `"I'll build and deploy"`.
            if isAndCoord,
               !sawSequentialThen,
               !topLevelRichTokens[i].precededByClauseBoundary {
                let prev = tokens[i - 1]
                let hasSameClauseNext = (candIdx + 1 < tokens.count)
                    && !topLevelRichTokens[candIdx + 1].precededByClauseBoundary
                let nextIsUnambiguousVPObject = hasSameClauseNext
                    && isUnambiguousVPObjectToken(at: candIdx + 1, in: topLevelRichTokens)
                let nextIsBareCommonNoun = hasSameClauseNext
                    && !nextIsUnambiguousVPObject
                    && isBareNounOrModifierObjectToken(at: candIdx + 1, in: topLevelRichTokens)

                if i >= 2, isDeterminerOrPossessivePreceded(at: i - 1, in: tokens) {
                    let isCoordinatedModifier = determinerAdjectivePairCues.contains(prev)
                        || isLikelyPastParticiple(prev)
                    let isEndOfClauseDeterminerNoun = candIdx + 1 == tokens.count
                        && !epistemicComplementVerbs.contains(cand)
                    if isCoordinatedModifier || isEndOfClauseDeterminerNoun {
                        continue
                    }
                }

                if candIdx == i + 1, !nextIsUnambiguousVPObject {
                    let prevIsSingularNounOrModifier = !clauseObjectPronouns.contains(prev)
                        && !nounPhraseDeterminers.contains(prev)
                        && !clausePrepositions.contains(prev)
                        && !embeddedClauseAuxiliaries.contains(prev)
                        && !commitmentModalCues.contains(prev)
                        && !directCommittedSet.contains(prev)
                        && !isLikelyPluralOrThirdPersonS(prev)

                    if prevIsSingularNounOrModifier,
                       nextIsBareCommonNoun,
                       isCoordinatedInsideBinaryComparisonObject(
                           conjunctionIndex: i,
                           in: topLevelRichTokens,
                           directCommittedSet: directCommittedSet
                       ) {
                        continue
                    }

                    let prevIsSingularLowercaseNounModifier = !topLevelRichTokens[i - 1].isProperNameCased
                        && prevIsSingularNounOrModifier

                    if prevIsSingularLowercaseNounModifier {
                        let prevPrecededByBareLowercaseNounModifier: Bool = {
                            guard i >= 2,
                                  !topLevelRichTokens[i - 1].precededByClauseBoundary,
                                  !topLevelRichTokens[i - 2].isProperNameCased else {
                                return false
                            }
                            let prev2 = tokens[i - 2]
                            return prev2.count >= 2
                                && !directCommittedSet.contains(prev2)
                                && !isDeterminerOrPossessive(prev2)
                                && !verbExcludedTokens.contains(prev2)
                                && !clausePrepositions.contains(prev2)
                                && !embeddedClauseAuxiliaries.contains(prev2)
                                && !coordinatedVerbExcludedExtras.contains(prev2)
                                && !embeddedClauseComplementizers.contains(prev2)
                        }()
                        if prevPrecededByBareLowercaseNounModifier && (nextIsBareCommonNoun || !hasSameClauseNext) {
                            continue
                        }

                        if nextIsBareCommonNoun {
                            if pairedCompoundNounModifiers.contains(CompoundModifierPair(first: prev, second: cand)) {
                                continue
                            }
                            if compoundNounCoordinationModifiers.contains(prev),
                               compoundNounCoordinationModifiers.contains(cand),
                               compoundNounCoordinationHeads.contains(tokens[candIdx + 1]) {
                                continue
                            }
                        }
                    }
                }
            }

            var postEnd = candIdx + 1
            while postEnd < topLevelRichTokens.count,
                  !topLevelRichTokens[postEnd].precededByClauseBoundary {
                postEnd += 1
            }
            let preAndSubstantiveVariants = substantiveStemVariants(from: topLevelRichTokens[0..<i])
            let postAndSubstantiveVariants = substantiveStemVariants(from: topLevelRichTokens[(candIdx + 1)..<postEnd])
            let hasNonPronounPostAndObject = !postAndSubstantiveVariants.isEmpty
                && (candIdx + 1 < postEnd)
                && !clauseObjectPronouns.contains(tokens[candIdx + 1])

            coordinatedMain.append(
                CoordinatedParentVerb(
                    verb: cand,
                    preAndSubstantiveVariants: preAndSubstantiveVariants,
                    postAndSubstantiveVariants: postAndSubstantiveVariants,
                    hasNonPronounPostAndObject: hasNonPronounPostAndObject
                )
            )
        }

        return ParentPredicateVerbs(
            directCommitted: directCommittedVerbs,
            coordinatedMain: coordinatedMain,
            purposeInfinitives: purposeInfinitives
        )
    }

    /// Returns the ending token index if `richTokens[verbIdx]` begins a pure binary comparison
    /// predicate (`compare`, `contrast`, `diff`, `distinguish`, including inflected forms such as
    /// `comparing`).
    private static func binaryComparisonVerbEndIndex(
        at verbIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Int? {
        let word = richTokens[verbIdx].text
        if !stemVariants(of: word).isDisjoint(with: binaryComparisonVerbs) {
            return verbIdx
        }
        return nil
    }

    /// Returns the ending token index if `richTokens[verbIdx]` begins an inspection/review/
    /// verification verb that can govern a comparative object NP when followed by an explicit
    /// trailing comparison cue (including single-token `crosscheck` and hyphenated/two-token
    /// `cross-check` / `cross-checking`).
    private static func trailingComparisonCueGoverningVerbEndIndex(
        at verbIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Int? {
        let word = richTokens[verbIdx].text
        if !stemVariants(of: word).isDisjoint(with: trailingComparisonCueGoverningVerbs) {
            return verbIdx
        }
        if word == "cross",
           verbIdx + 1 < richTokens.count,
           !richTokens[verbIdx + 1].precededByClauseBoundary,
           !stemVariants(of: richTokens[verbIdx + 1].text).isDisjoint(with: ["check"]) {
            return verbIdx + 1
        }
        return nil
    }

    /// Returns `true` when the same clause right after `afterIdx` contains an explicit comparison
    /// cue (`"side by side"`, `"against each other"`, or `"with each other"`) before any clause
    /// boundary, infinitive/complementizer boundary, or subsequent coordination.
    private static func hasTrailingBinaryComparisonCue(
        after afterIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Bool {
        let maxCueStart = min(richTokens.count - 3, afterIdx + 3)
        guard afterIdx + 1 <= maxCueStart else {
            return false
        }
        var idx = afterIdx + 1
        while idx <= maxCueStart {
            if richTokens[idx].precededByClauseBoundary {
                break
            }
            let t0 = richTokens[idx].text
            if t0 == "and" || t0 == "or" || t0 == "to"
                || embeddedClauseComplementizers.contains(t0)
                || embeddedClauseAuxiliaries.contains(t0)
                || commitmentModalCues.contains(t0) {
                break
            }
            if !richTokens[idx + 1].precededByClauseBoundary,
               !richTokens[idx + 2].precededByClauseBoundary {
                let t1 = richTokens[idx + 1].text
                let t2 = richTokens[idx + 2].text
                if (t0 == "side" && t1 == "by" && t2 == "side")
                    || (t0 == "against" && t1 == "each" && t2 == "other")
                    || (t0 == "with" && t1 == "each" && t2 == "other") {
                    return true
                }
            }
            idx += 1
        }
        return false
    }

    private static func isPostRecipientPrepositionalCue(_ word: String) -> Bool {
        clausePrepositions.contains(word)
            || postRecipientPrepositions.contains(word)
            || word == "until" || word == "till" || word == "since"
    }

    private static func isClauseBoundaryOrPrepositionalContinuation(
        at idx: Int,
        in richTokens: [ClauseToken],
        recursivePrepositionCheck: Bool = true
    ) -> Bool {
        if idx >= richTokens.count || richTokens[idx].precededByClauseBoundary {
            return true
        }
        if richTokens[idx].precededByHyphen {
            return false
        }
        let word = richTokens[idx].text
        if recursivePrepositionCheck && postRecipientPrepositions.contains(word) {
            return isPostRecipientPrepositionalContinuation(at: idx, in: richTokens)
        }
        if isPostRecipientPrepositionalCue(word) {
            return !(idx + 1 < richTokens.count && richTokens[idx + 1].precededByHyphen)
        }
        return false
    }

    /// Returns `true` when `richTokens[startIdx...]` begins with one or more consecutive same-clause
    /// `postRecipientClauseFinalAdverbs` (e.g., `"today"`, `"later today"`, `"first"`) terminated by
    /// a clause boundary or a valid non-hyphenated prepositional continuation (e.g., `"later today
    /// before Friday"`, `"first on Friday"`), while returning `false` when followed by a noun head
    /// or pre-nominal modifier target (`"first responders"`, `"later phases"`).
    ///
    /// Pass `recursivePrepositionCheck: false` after compound-modifier phrases (`"on demand"`,
    /// `"on call"`, `"on site"`, `"on premise(s)"`, `"in house"`) so a trailing non-hyphenated
    /// prepositional phrase is never rejected recursively as a noun head.
    private static func isTrailingAdverbialTail(
        startingAt startIdx: Int,
        in richTokens: [ClauseToken],
        recursivePrepositionCheck: Bool = true
    ) -> Bool {
        var idx = startIdx
        while idx < richTokens.count,
              !richTokens[idx].precededByClauseBoundary,
              !richTokens[idx].precededByHyphen,
              postRecipientClauseFinalAdverbs.contains(richTokens[idx].text) {
            idx += 1
        }
        guard idx > startIdx else {
            return false
        }
        return isClauseBoundaryOrPrepositionalContinuation(
            at: idx,
            in: richTokens,
            recursivePrepositionCheck: recursivePrepositionCheck
        )
    }

    /// Returns `true` when `richTokens[prepIdx]` starts a same-clause post-recipient prepositional
    /// continuation (e.g. `"on Friday"`, `"in Slack"`, `"at noon"`, `"before Friday"`, `"by Friday"`,
    /// `"at least once a week"`, `"at least once a week this month"`, `"at least once a week this
    /// month before Friday"`, `"at least once a week every month"`, `"at least twice a week"`, `"at
    /// least twice this week"`, `"at least twice this week before Friday"`, `"at least twice next
    /// week"`, `"at least three times"`, `"at least thirteen times a week"`, `"at least thirteen
    /// times this month"`, `"at least one time a week"`, `"at least one time each week"`, `"at
    /// least one time every week"`, `"at least one time later today"`, `"at least three days a
    /// week"`, `"at least three days a week next quarter"`, `"at least two hours per day"`, `"at
    /// least one week each quarter"`, `"at least daily"`, `"at least until Friday"`, `"on demand"`,
    /// `"on demand before Friday"`, `"on demand later today"`, `"on demand at least three days a
    /// week"`, `"in particular today"`, `"in particular before Friday"`, `"in particular at least
    /// three days a week"`) rather than a hyphenated compound modifier (`"on-call engineers"`,
    /// `"in-house teams"`, `"at-risk customers"`, `"before-tax income"`), a nominal
    /// quantifier/intensifier or comparative multiplier phrase introducing a direct object (`"at
    /// least three teams"`, `"at least three days"`, `"at least three time zones"`, `"at least one
    /// time zone"`, `"at least thirteen times as many customers"`, `"at least 13 times as many
    /// customers"`, `"at least thirteen times the volume"`, `"at least twice as many customers"`,
    /// `"at least twice this volume"`, `"at least twice that load"`, `"at least twice that year-end
    /// load"`, `"at least twice this weekend traffic"`, `"at least twice a day-one launch"`, `"at
    /// least twice this customer"`, `"at least twice next release"`, `"at least once a week this
    /// month-end close"`, `"at least once a week each employee reported"`, `"at least the hours
    /// each employee reported"`, `"at least three hours each employee reported"`, `"at least the
    /// times each employee reported"`, `"at least on-call engineers"`, `"at most ten users"`, `"at
    /// least daily builds"`, `"in excess of 500 users"`, `"in particular enterprise clients"`, `"in
    /// particular first responders"`, `"in particular on-call engineers"`, `"in particular at least
    /// three teams"`, `"by far the largest client"`), or an unhyphenated compound pre-modifier
    /// followed by a noun head (`"on call engineers"`, `"on demand workflows"`, `"on demand later
    /// phases"`, `"in house teams"`, `"on site staff"`).
    private static func isPostRecipientPrepositionalContinuation(
        at prepIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Bool {
        guard prepIdx < richTokens.count,
              !richTokens[prepIdx].precededByClauseBoundary else {
            return false
        }
        let prep = richTokens[prepIdx].text
        guard postRecipientPrepositions.contains(prep) else {
            return false
        }
        guard prepIdx + 1 < richTokens.count,
              !richTokens[prepIdx + 1].precededByClauseBoundary else {
            return true
        }
        let nextTok = richTokens[prepIdx + 1]
        // Reject hyphenated compound modifiers (`on-call`, `in-house`, `at-risk`, `before-tax`, etc.).
        if nextTok.precededByHyphen {
            return false
        }
        let nextWord = nextTok.text

        func isHyphenJoined(at idx: Int) -> Bool {
            idx < richTokens.count && richTokens[idx].precededByHyphen
        }

        /// Returns `true` when `richTokens[periodIdx]` is a complete same-clause, non-hyphenated
        /// `frequencyRatePeriodNouns` period noun (not hyphen-joined to a following token such as
        /// `"year-end load"`, `"month-end close"`, `"day-one launch"`, and not preceding a bare
        /// compound noun head such as `"weekend traffic"`, `"year end load"`, `"morning load"`).
        /// Permits clause end/boundary, coordination (`"and"` / `"or"`), non-comparative
        /// prepositional continuations (`"this week before Friday"`, `"a week until June"`, `"a
        /// day during peak"`), trailing adverbial tails (`"this week first"`), and — when
        /// `allowTrailingCalendarQualifier` is `true` — one bounded trailing calendar qualifier
        /// (`"this"`/`"next"`/`"that"`/`"each"`/`"every"` + a complete `frequencyRatePeriodNouns`
        /// period noun, e.g., `"a week this month"`, `"a week this month before Friday"`, `"a week
        /// next quarter"`, `"a week every month"`), while rejecting malformed trailing qualifiers
        /// such as `"a week this month-end close"` or `"a week each employee reported"`.
        func isCompleteFrequencyPeriodNoun(
            at periodIdx: Int,
            allowTrailingCalendarQualifier: Bool = true
        ) -> Bool {
            guard periodIdx < richTokens.count,
                  !richTokens[periodIdx].precededByClauseBoundary,
                  !richTokens[periodIdx].precededByHyphen,
                  frequencyRatePeriodNouns.contains(richTokens[periodIdx].text) else {
                return false
            }
            let afterPeriodIdx = periodIdx + 1
            if afterPeriodIdx >= richTokens.count || richTokens[afterPeriodIdx].precededByClauseBoundary {
                return true
            }
            if richTokens[afterPeriodIdx].precededByHyphen {
                return false
            }
            let afterTok = richTokens[afterPeriodIdx].text
            if afterTok == "and" || afterTok == "or" {
                return true
            }
            if afterTok != "as",
               isClauseBoundaryOrPrepositionalContinuation(
                   at: afterPeriodIdx,
                   in: richTokens,
                   recursivePrepositionCheck: false
               ) {
                return true
            }
            if isTrailingAdverbialTail(
                startingAt: afterPeriodIdx,
                in: richTokens,
                recursivePrepositionCheck: false
            ) {
                return true
            }
            if allowTrailingCalendarQualifier,
               deicticFrequencyPeriodIntroducers.contains(afterTok) || afterTok == "each" || afterTok == "every" {
                return isCompleteFrequencyPeriodNoun(
                    at: afterPeriodIdx + 1,
                    allowTrailingCalendarQualifier: false
                )
            }
            return false
        }

        /// Validates what immediately follows a frequency cue (`once`/`twice`/`thrice`,
        /// `<count> times`, or singular `one time`/`1 time`). Accepts clause boundaries, complete
        /// calendar rate or deictic period phrases (`a week`, `a week this month`, `a week this
        /// month before Friday`, `a week every month`, `per day`, `each month`, `every sprint`,
        /// `this week`, `this week before Friday`, `next week`, `this month`, `next quarter`,
        /// `that day`), periodic adverbs (`daily`, `weekly` at clause end or followed by a
        /// non-comparative prepositional phrase), trailing adverbial tails (`today`, `later today`,
        /// `before Friday`), and non-hyphenated non-comparative prepositional continuations
        /// (`before Friday`, `on Monday`, `in Q2`, `until Friday`, `during peak hours`, `for now`),
        /// while rejecting comparative/multiplier direct objects and hyphenated or bare compound
        /// period modifiers (`as many customers`, `the volume`, `this volume`, `that load`, `that
        /// year-end load`, `this weekend traffic`, `a day-one launch`, `a week this month-end
        /// close`, `a week each employee reported`, `this morning load`, `this customer`, `next
        /// release`, `more customers`, `our capacity`, `a customer`, `on-call engineers`, `daily
        /// builds`).
        func isValidFrequencyContinuation(at idx: Int) -> Bool {
            if idx >= richTokens.count || richTokens[idx].precededByClauseBoundary {
                return true
            }
            if richTokens[idx].precededByHyphen {
                return false
            }
            let tok = richTokens[idx].text
            // Explicitly reject comparative/multiplier introducer `"as"` (present in `clausePrepositions`).
            if tok == "as" {
                return false
            }
            if singularTimePeriodIntroducers.contains(tok)
                || deicticFrequencyPeriodIntroducers.contains(tok) {
                return isCompleteFrequencyPeriodNoun(at: idx + 1)
            }
            if postRecipientPeriodicAdverbs.contains(tok) {
                if idx + 1 < richTokens.count,
                   !richTokens[idx + 1].precededByClauseBoundary,
                   richTokens[idx + 1].text == "as" {
                    return false
                }
                return isClauseBoundaryOrPrepositionalContinuation(
                    at: idx + 1,
                    in: richTokens,
                    recursivePrepositionCheck: false
                )
            }
            if isTrailingAdverbialTail(
                startingAt: idx,
                in: richTokens,
                recursivePrepositionCheck: false
            ) {
                return true
            }
            if isPostRecipientPrepositionalCue(tok) && tok != "as" && !isHyphenJoined(at: idx + 1) {
                return true
            }
            return false
        }

        // Handle quantifier/intensifier phrases after `at`: preserve adverbial/frequency/rate
        // continuations (`at least`, `at least once a week`, `at least once a week this month`,
        // `at least once a week this month before Friday`, `at least once a week every month`, `at
        // least twice a week`, `at least twice this week`, `at least twice this week before
        // Friday`, `at least twice next week`, `at least 13 times`, `at least thirteen times`, `at
        // least thirteen times a week`, `at least thirteen times this month`, `at least twenty-one
        // times`, `at least a few times a week`, `at least a dozen times`, `at least one time`,
        // `at least one time a week`, `at least one time per day`, `at least one time each week`,
        // `at least one time every week`, `at least one time later today`, `at least three days a
        // week`, `at least three days a week next quarter`, `at least thirteen days a month`, `at
        // least twenty-four hours a day`, `at least two hours per day`, `at least one week each
        // quarter`, `at least daily`, `at least until Friday`, `at least for now`) while rejecting
        // nominal quantifiers, comparative/multiplier continuations, bare durations, non-count
        // determiners, hyphenated/compound period modifiers, and non-period nouns that introduce a
        // direct object of `support`/`finance`/`staff` (`at least three teams`, `at least three
        // days`, `at least thirteen times as many customers`, `at least 13 times as many
        // customers`, `at least thirteen times the volume`, `at least twice as many customers`,
        // `at least twice this volume`, `at least twice that load`, `at least twice that year-end
        // load`, `at least twice this weekend traffic`, `at least twice a day-one launch`, `at
        // least twice this customer`, `at least twice next release`, `at least once a week this
        // month-end close`, `at least once a week each employee reported`, `at least thirteen time
        // zones`, `at least twenty-one time zones`, `at least one time zone`, `at least the hours
        // each employee reported`, `at least thirteen hours each employee reported`, `at least the
        // times each employee reported`, `at least on-call engineers`, `at most ten users`, `at
        // least daily builds`).
        if prep == "at",
           ["least", "most", "best", "worst", "minimum", "maximum"].contains(nextWord) {
            guard prepIdx + 2 < richTokens.count,
                  !richTokens[prepIdx + 2].precededByClauseBoundary else {
                return true
            }
            let afterQuant = richTokens[prepIdx + 2].text
            if !richTokens[prepIdx + 2].precededByHyphen,
               ["once", "twice", "thrice"].contains(afterQuant) {
                return isValidFrequencyContinuation(at: prepIdx + 3)
            }
            if isClauseBoundaryOrPrepositionalContinuation(at: prepIdx + 2, in: richTokens) {
                return true
            }
            if isTrailingAdverbialTail(startingAt: prepIdx + 2, in: richTokens) {
                return true
            }
            if let countEndIdx = frequencyCountEndIndex(at: prepIdx + 2, in: richTokens) {
                let unitIdx = countEndIdx + 1
                if unitIdx < richTokens.count,
                   !richTokens[unitIdx].precededByClauseBoundary,
                   !richTokens[unitIdx].precededByHyphen {
                    let unit = richTokens[unitIdx].text
                    if unit == "times" {
                        return isValidFrequencyContinuation(at: unitIdx + 1)
                    }
                    if unit == "time" {
                        let isSingularCount = countEndIdx == prepIdx + 2 && (afterQuant == "one" || afterQuant == "1")
                        guard isSingularCount else {
                            return false
                        }
                        return isValidFrequencyContinuation(at: unitIdx + 1)
                    }
                    if frequencyRateTimeUnits.contains(unit) {
                        return unitIdx + 1 < richTokens.count
                            && !richTokens[unitIdx + 1].precededByClauseBoundary
                            && !richTokens[unitIdx + 1].precededByHyphen
                            && singularTimePeriodIntroducers.contains(richTokens[unitIdx + 1].text)
                            && isCompleteFrequencyPeriodNoun(at: unitIdx + 2)
                    }
                }
            }
            if postRecipientPeriodicAdverbs.contains(afterQuant) {
                return isClauseBoundaryOrPrepositionalContinuation(at: prepIdx + 3, in: richTokens)
                    || isTrailingAdverbialTail(startingAt: prepIdx + 3, in: richTokens)
            }
            return false
        }

        // Reject intensifier phrases that introduce a direct object of `support`/`finance`/`staff`
        // (`in excess of 500 users`, `by far the largest client`).
        if prep == "in", nextWord == "excess" {
            return false
        }
        if prep == "by", nextWord == "far" {
            return false
        }

        // Reject unhyphenated compound pre-modifiers (`on call engineers`, `on demand workflows`,
        // `on demand later phases`, `in house teams`, `on site staff`) and focus adverbial
        // `in particular <noun>` (`in particular enterprise clients`, `in particular first
        // responders`, `in particular on-call engineers`, `in particular at least three teams`)
        // ONLY when followed by a same-clause noun head:
        // - Compound-modifier phrases check following prepositions NON-recursively so any
        //   non-hyphenated prepositional continuation (`on demand at least three days a week`,
        //   `on demand before Friday`, `on demand later today`) is never mistaken for a noun head.
        // - Focus adverbial `in particular` keeps the recursive `isPostRecipientPrepositionalContinuation`
        //   check so `in particular at least three teams` is still rejected while
        //   `in particular at least three days a week`, `in particular before Friday`, and
        //   `in particular today` are retained.
        let isCompoundPreModifier = (prep == "on" && ["call", "site", "premise", "premises", "demand"].contains(nextWord))
            || (prep == "in" && nextWord == "house")
        let isFocusAdverbial = (prep == "in" && nextWord == "particular")

        if isCompoundPreModifier || isFocusAdverbial {
            let recursivePrepositionCheck = isFocusAdverbial
            let followedByNounHead: Bool = {
                guard prepIdx + 2 < richTokens.count,
                      !richTokens[prepIdx + 2].precededByClauseBoundary else {
                    return false
                }
                let third = richTokens[prepIdx + 2].text
                if isPostRecipientPrepositionalCue(third) {
                    if richTokens[prepIdx + 2].precededByHyphen {
                        return true
                    }
                    if recursivePrepositionCheck && postRecipientPrepositions.contains(third) {
                        return !isPostRecipientPrepositionalContinuation(at: prepIdx + 2, in: richTokens)
                    }
                    return isHyphenJoined(at: prepIdx + 3)
                }
                if isTrailingAdverbialTail(
                    startingAt: prepIdx + 2,
                    in: richTokens,
                    recursivePrepositionCheck: recursivePrepositionCheck
                ) {
                    return false
                }
                if third == "and" || third == "or" || third == "to"
                    || embeddedClauseComplementizers.contains(third)
                    || embeddedClauseAuxiliaries.contains(third)
                    || commitmentModalCues.contains(third) {
                    return false
                }
                return true
            }()
            if followedByNounHead {
                return false
            }
        }
        return true
    }

    /// Returns `true` when `headIdx` is immediately followed within the same clause by a recipient
    /// `"to <recipient>"` phrase (e.g. `"to Priya"`, `"to the team"`, `"to them"`, `"to vendors"`,
    /// `"to customer service"`, or clause-final / prepositional-phrase-cued `"to support"` /
    /// `"to support first"` / `"to support later today"` / `"to support on Friday"` / `"to support
    /// in Slack"` / `"to support at noon"` / `"to support at least once a week"` / `"to support at
    /// least one time a week"` / `"to support at least one time each week"` / `"to support at least
    /// one time every week"` / `"to support at least three times a week"` / `"to support at least
    /// three days a week"` / `"to support at least daily"` / `"to support in particular today"` /
    /// `"to support in particular at least three days a week"` / `"to support on demand before
    /// Friday"` / `"to support on demand later today"` / `"to support on demand at least three days
    /// a week"` / `"to support before Friday"` / `"to support first on Friday"`), while returning
    /// `false` for purpose infinitives such as `"to verify"`, `"to confirm"`, `"to support the
    /// investigation"`, `"to support customers"`, `"to support first responders"`, `"to support
    /// later phases"`, `"to support on-call engineers"`, `"to support in-house teams"`, `"to support
    /// at-risk customers"`, `"to support at least three teams"`, `"to support at least three days"`,
    /// `"to support at least three time zones"`, `"to support at least one time zone"`, `"to support
    /// at least thirteen times as many customers"`, `"to support at least 13 times as many
    /// customers"`, `"to support at least thirteen times the volume"`, `"to support at least twice
    /// as many customers"`, `"to support at least on-call engineers"`, `"to support at most ten
    /// users"`, `"to support at least daily builds"`, `"to support in particular first responders"`,
    /// `"to support in particular on-call engineers"`, `"to support in particular at least three
    /// teams"`, `"to support on call engineers"`, `"to support on demand workflows"`, or `"to
    /// support on demand later phases"`.
    private static func hasFollowingRecipientToPhrase(
        after headIdx: Int,
        in richTokens: [ClauseToken]
    ) -> Bool {
        guard headIdx + 2 < richTokens.count,
              !richTokens[headIdx + 1].precededByClauseBoundary,
              richTokens[headIdx + 1].text == "to",
              !richTokens[headIdx + 2].precededByClauseBoundary else {
            return false
        }
        let recipient = richTokens[headIdx + 2]
        if recipient.isProperNameCased
            || isDeterminerOrPossessive(recipient.text)
            || clauseObjectPronouns.contains(recipient.text)
            || emailRecipientNouns.contains(recipient.text) {
            return true
        }
        if verbCapableEmailRecipientDepartments.contains(recipient.text) {
            if headIdx + 3 >= richTokens.count || richTokens[headIdx + 3].precededByClauseBoundary {
                return true
            }
            if isPostRecipientPrepositionalContinuation(at: headIdx + 3, in: richTokens) {
                return true
            }
            return isTrailingAdverbialTail(startingAt: headIdx + 3, in: richTokens)
        }
        return false
    }

    /// Returns `true` when `and` at `conjIdx` coordinates the two compared items inside the direct
    /// object of:
    /// 1. a preceding direct-committed pure binary comparison verb in the same clause
    ///    (`<compareVerb> [between] [the/our/...] <item1> and <cand> <next>`), with no intervening
    ///    clause boundary, earlier coordination, or completed prepositional argument
    ///    (`compare X with Y and ...`), whenever either `<item1>` has a shared leading determiner
    ///    (`the/our/these/those/<det> <item1> and <cand> <anyNonStopwordNoun>`), `<next>` is in
    ///    `compoundNounCoordinationHeads`, or an explicit comparison cue (`"side by side"`,
    ///    `"between"`, `"against each other"`, `"with each other"`) is present, AND without an
    ///    explicit comparison cue `<cand>` is neither an unambiguous transitive action verb (such as
    ///    `"submit"`) nor `"pay"` followed by a `payDirectObjectTargets` direct object (strictly
    ///    non-compound-noun payable recipients or `"invoice"`/`"invoices"`), OR
    /// 2. a preceding direct-committed inspection/review verb (`review`, `check`, `inspect`,
    ///    `audit`, `examine`, `verify`, `cross-check`/`crosscheck`, etc.) when either:
    ///    - followed immediately by an explicit trailing comparison cue (`"side by side"`,
    ///      `"against each other"`, `"with each other"`) right after `<cand> <next>`, OR
    ///    - the governing verb is specifically `cross-check`/`crosscheck` with a shared leading
    ///      determiner and a single pre-nominal qualifier before `and` (`<det> <qualifier>`) where
    ///      `<qualifier>` is in `nonStandaloneComparisonQualifiers`, `(<qualifier>, <cand>)` is
    ///      `("alpha", "beta")` / `("beta", "alpha")`, or `(<qualifier>, <cand>)` is
    ///      `("chat", "email")` / `("email", "chat")` with `<next>` in
    ///      `compoundNounCoordinationHeads` (unless `<cand>` is `"email"` followed by a recipient
    ///      `"to <recipient>"` phrase via `hasFollowingRecipientToPhrase`),
    ///    and `<cand>` is neither an unambiguous transitive action verb nor itself a binary
    ///    comparison verb.
    private static func isCoordinatedInsideBinaryComparisonObject(
        conjunctionIndex conjIdx: Int,
        in richTokens: [ClauseToken],
        directCommittedSet: Set<String>
    ) -> Bool {
        guard conjIdx >= 2,
              conjIdx + 2 < richTokens.count,
              !richTokens[conjIdx + 1].precededByClauseBoundary,
              !richTokens[conjIdx + 2].precededByClauseBoundary else {
            return false
        }

        var verbEndIdx: Int?
        var isPureBinaryComparisonVerb = false
        var isCrossCheckVerb = false
        var k = conjIdx - 1
        while k >= 0 {
            let tok = richTokens[k].text
            if tok == "and" || tok == "or" {
                return false
            }
            if directCommittedSet.contains(tok) {
                if let pureEndIdx = binaryComparisonVerbEndIndex(at: k, in: richTokens) {
                    verbEndIdx = pureEndIdx
                    isPureBinaryComparisonVerb = true
                } else if let cueEndIdx = trailingComparisonCueGoverningVerbEndIndex(at: k, in: richTokens) {
                    verbEndIdx = cueEndIdx
                    isCrossCheckVerb = !stemVariants(of: tok).isDisjoint(with: ["crosscheck"])
                        || (cueEndIdx == k + 1 && tok == "cross")
                }
                break
            }
            if richTokens[k].precededByClauseBoundary {
                break
            }
            k -= 1
        }

        guard let endIdx = verbEndIdx else {
            return false
        }

        var item1Start = endIdx + 1
        var hasBetweenCue = false
        if isPureBinaryComparisonVerb,
           item1Start < conjIdx,
           !richTokens[item1Start].precededByClauseBoundary,
           richTokens[item1Start].text == "between" {
            hasBetweenCue = true
            item1Start += 1
        }
        guard item1Start < conjIdx else {
            return false
        }

        let item1Tokens = richTokens[item1Start..<conjIdx]
        guard item1Tokens.count <= 4 else {
            return false
        }
        for token in item1Tokens {
            let t = token.text
            if token.precededByClauseBoundary
                || clausePrepositions.contains(t)
                || embeddedClauseAuxiliaries.contains(t)
                || commitmentModalCues.contains(t)
                || embeddedClauseComplementizers.contains(t)
                || coordinatedVerbExcludedExtras.contains(t) {
                return false
            }
        }

        let cand = richTokens[conjIdx + 1].text
        let next = richTokens[conjIdx + 2].text
        let hasTrailingCue = hasTrailingBinaryComparisonCue(after: conjIdx + 2, in: richTokens)
        let hasExplicitComparisonCue = hasBetweenCue || hasTrailingCue
        let hasSharedLeadingDeterminer = item1Tokens.count >= 2
            && isDeterminerOrPossessive(richTokens[item1Start].text)

        if isPureBinaryComparisonVerb {
            guard hasSharedLeadingDeterminer
                || compoundNounCoordinationHeads.contains(next)
                || hasExplicitComparisonCue else {
                return false
            }
            if !hasExplicitComparisonCue
                && (unambiguousTransitiveActionVerbs.contains(cand)
                    || (cand == "pay" && payDirectObjectTargets.contains(next))) {
                return false
            }
            return true
        }

        let isUncuedCrossCheckModifierPair: Bool = {
            guard isCrossCheckVerb,
                  hasSharedLeadingDeterminer,
                  item1Tokens.count == 2 else {
                return false
            }
            let item1Last = item1Tokens[item1Tokens.endIndex - 1].text
            if nonStandaloneComparisonQualifiers.contains(item1Last) {
                return true
            }
            if (item1Last == "alpha" && cand == "beta")
                || (item1Last == "beta" && cand == "alpha") {
                return true
            }
            if ((item1Last == "chat" && cand == "email")
                || (item1Last == "email" && cand == "chat")),
               compoundNounCoordinationHeads.contains(next),
               !(cand == "email" && hasFollowingRecipientToPhrase(after: conjIdx + 2, in: richTokens)) {
                return true
            }
            return false
        }()

        guard (hasTrailingCue || isUncuedCrossCheckModifierPair),
              !unambiguousTransitiveActionVerbs.contains(cand),
              binaryComparisonVerbEndIndex(at: conjIdx + 1, in: richTokens) == nil else {
            return false
        }
        return true
    }

    /// Extracts purpose-infinitive active base verbs (`to <verb> <object>`, e.g.
    /// `"to confirm the order"`, `"to confirm orders"`, `"to delete records"`, `"to follow up"`,
    /// `"to call Alice"`) while excluding non-purpose prepositional phrases (`"to closed accounts"`,
    /// `"to Alice"`, `"to the vendor"`, `"to them"`, `"to vendors"`, `"to external vendors"`).
    ///
    /// Shared symmetrically by `extractParentPredicateVerbs` (top-level `parentClause`) and
    /// `extractClaimActions` (`claimText`), leaving Rule A's `directSpeakerCommittedVerbs` untouched.
    private static func extractPurposeInfinitiveVerbs(from richTokens: [ClauseToken]) -> [String] {
        let tokens = richTokens.map(\.text)
        guard tokens.count >= 3 else { return [] }

        var verbs: [String] = []
        var seen: Set<String> = []

        for i in 1..<(tokens.count - 1) where tokens[i] == "to" {
            if !richTokens[i].precededByClauseBoundary,
               (infinitiveCommitmentIntroducers.contains(tokens[i - 1]) || tokens[i - 1] == "got") {
                continue
            }
            guard let verbIdx = advanceToVerbIndex(
                from: i + 1,
                in: tokens,
                skippableAuxiliaries: []
            ) else {
                continue
            }
            guard !((i + 1)...verbIdx).contains(where: { richTokens[$0].precededByClauseBoundary }) else {
                continue
            }

            let cand = tokens[verbIdx]
            guard !isDeterminerOrPossessivePreceded(at: verbIdx, in: tokens),
                  !isPastParticipleNounModifier(at: verbIdx, in: tokens),
                  !isLikelyPastParticiple(cand),
                  !isLikelyPluralOrThirdPersonS(cand),
                  !clausePrepositions.contains(cand),
                  !embeddedClauseAuxiliaries.contains(cand),
                  !coordinatedVerbExcludedExtras.contains(cand),
                  !embeddedClauseComplementizers.contains(cand),
                  !nonVerbPurposeAdjectives.contains(cand),
                  !(richTokens[verbIdx].isProperNameCased && !richTokens[i].isProperNameCased) else {
                continue
            }

            guard verbIdx + 1 < tokens.count,
                  !richTokens[verbIdx + 1].precededByClauseBoundary else {
                continue
            }
            let nextIsValidObject = isUnambiguousVPObjectToken(at: verbIdx + 1, in: richTokens)
                || isBareNounOrModifierObjectToken(at: verbIdx + 1, in: richTokens)
                || clausePrepositions.contains(tokens[verbIdx + 1])
            guard nextIsValidObject else {
                continue
            }

            if seen.insert(cand).inserted {
                verbs.append(cand)
            }
        }

        return verbs
    }

    private static func parentTopLevelContainsVerbatimCoordination(
        prev: String,
        conj: String,
        cand: String,
        candNext: String?,
        in parentRichTokens: [ClauseToken]
    ) -> Bool {
        guard parentRichTokens.count >= 3 else { return false }
        for k in 1..<(parentRichTokens.count - 1) {
            guard parentRichTokens[k].text == conj,
                  !parentRichTokens[k].precededByClauseBoundary,
                  parentRichTokens[k - 1].text == prev,
                  parentRichTokens[k + 1].text == cand,
                  !parentRichTokens[k + 1].precededByClauseBoundary else {
                continue
            }
            if let expectedNext = candNext {
                guard k + 2 < parentRichTokens.count,
                      !parentRichTokens[k + 2].precededByClauseBoundary else {
                    continue
                }
                let parentNext = parentRichTokens[k + 2].text
                if parentNext == expectedNext
                    || !stemVariants(of: parentNext).isDisjoint(with: stemVariants(of: expectedNext)) {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    /// Extracts the primary action verb, main/coordinated/sequential action verbs, and
    /// purpose-infinitive (`to <verb>`) action verbs from `claimText`, keeping main actions
    /// strictly separate from purpose-infinitive actions so `to <X>` in `parentClause` can ONLY
    /// authorize secondary purpose actions and NEVER a standalone primary/coordinated claim action.
    private static func extractClaimActions(
        in claimText: String,
        parentClause: String
    ) -> ClaimActionVerbs {
        let parentSplit = splitTopLevelAndEmbeddedComplementClauses(
            orderedRichClauseTokens(parentClause),
            isClaimText: false
        )
        let richTokens = stripEmbeddedComplementClauses(
            orderedRichClauseTokens(claimText),
            isClaimText: true,
            parentEmbeddedSpans: parentSplit.embeddedSpans
        )
        let tokens = richTokens.map(\.text)
        let fallbackPrimary = orderedSubstantiveWordTokens(claimText).first
        guard !tokens.isEmpty else {
            return ClaimActionVerbs(
                primary: fallbackPrimary,
                main: fallbackPrimary.map { [$0] } ?? [],
                purposeInfinitives: []
            )
        }

        var primary: String?
        var mainVerbs: [String] = []
        var seenMain: Set<String> = []
        var purposeVerbs: [String] = []
        var seenPurpose: Set<String> = []

        func record(_ word: String, asPrimaryCandidate: Bool = false) {
            if asPrimaryCandidate, primary == nil {
                primary = word
            }
            if seenMain.insert(word).inserted {
                mainVerbs.append(word)
            }
        }

        func recordPurpose(_ word: String) {
            if seenPurpose.insert(word).inserted {
                purposeVerbs.append(word)
            }
        }

        // 1. Direct modal/infinitive/progressive commitments in `claimText`
        for i in tokens.indices {
            let tok = tokens[i]
            if commitmentModalCues.contains(tok) {
                if let verbIdx = advanceToVerbIndex(from: i + 1, in: tokens, skippableAuxiliaries: []) {
                    let isInfinitiveIntroducerBeforeTo = infinitiveCommitmentIntroducers.contains(tokens[verbIdx])
                        && verbIdx + 1 < tokens.count
                        && tokens[verbIdx + 1] == "to"
                    if !isInfinitiveIntroducerBeforeTo {
                        record(tokens[verbIdx], asPrimaryCandidate: true)
                    }
                }
            } else if tok == "to",
                      i == 0 || infinitiveCommitmentIntroducers.contains(tokens[i - 1]) {
                if let verbIdx = advanceToVerbIndex(from: i + 1, in: tokens, skippableAuxiliaries: []) {
                    record(tokens[verbIdx], asPrimaryCandidate: true)
                }
            } else if progressiveSubjectCues.contains(tok) || tok == "am" || tok == "is" || tok == "are" {
                if let verbIdx = advanceToVerbIndex(from: i + 1, in: tokens, skippableAuxiliaries: []) {
                    let candidate = tokens[verbIdx]
                    if candidate.count >= 5, candidate.hasSuffix("ing"), candidate != "going", candidate != "being" {
                        record(candidate, asPrimaryCandidate: true)
                    }
                }
            }
        }

        // 2. Clause-initial imperative or finite subject+verb at index 0 and hard boundaries
        var hardStarts: [Int] = [0]
        for idx in 1..<richTokens.count where richTokens[idx].precededByHardBoundary {
            hardStarts.append(idx)
        }
        for clauseStart in hardStarts {
            var startIdx = clauseStart
            while startIdx < tokens.count,
                  leadingImperativeFillers.contains(tokens[startIdx]),
                  (startIdx == clauseStart || !richTokens[startIdx].precededByClauseBoundary) {
                startIdx += 1
            }
            guard startIdx < tokens.count,
                  (startIdx == clauseStart || !richTokens[startIdx].precededByClauseBoundary) else {
                continue
            }
            let lead = tokens[startIdx]
            let hasSameClauseNext = (startIdx + 1 < tokens.count)
                && !richTokens[startIdx + 1].precededByClauseBoundary
            let nextTok = hasSameClauseNext ? tokens[startIdx + 1] : nil
            if clauseSubjectPronouns.contains(lead) {
                if let verbIdx = advanceToVerbIndex(from: startIdx + 1, in: tokens, skippableAuxiliaries: []) {
                    let word = tokens[verbIdx]
                    if !subjectFollowingAuxiliaries.contains(word) {
                        record(word, asPrimaryCandidate: clauseStart == 0)
                    }
                }
            } else if !isDeterminerPreceded(at: startIdx, in: tokens),
                      !verbExcludedTokens.contains(lead),
                      !(nextTok.map { subjectFollowingAuxiliaries.contains($0) } ?? false),
                      !(infinitiveCommitmentIntroducers.contains(lead) && nextTok == "to") {
                if clauseStart == 0
                    || (!clausePrepositions.contains(lead)
                        && !embeddedClauseAuxiliaries.contains(lead)
                        && !coordinatedVerbExcludedExtras.contains(lead)
                        && !isLikelyPastParticiple(lead)
                        && !isLikelyPluralOrThirdPersonS(lead)) {
                    record(lead, asPrimaryCandidate: clauseStart == 0)
                }
            }
        }

        // 3. Coordinated actions after `and`/`or` (catching smuggled actions like
        //    `"Email and call the vendor"`, `"Email Alice and notify clients"`,
        //    `"Check whether Alice is available and then call Bob"`, while skipping verbatim
        //    coordinated noun phrases copied straight from `parentClause` such as
        //    `"the backup and restore procedures"`).
        if tokens.count >= 3 {
            for i in 1..<(tokens.count - 1) where tokens[i] == "and" || tokens[i] == "or" {
                let sawSequentialThen = (i + 1 < tokens.count)
                    && !richTokens[i + 1].precededByClauseBoundary
                    && tokens[i + 1] == "then"
                guard let candIdx = advanceToVerbIndex(
                    from: i + 1,
                    in: tokens,
                    skippableAuxiliaries: ["to", "then"]
                ) else {
                    continue
                }
                let cand = tokens[candIdx]
                if isPastParticipleNounModifier(at: candIdx, in: tokens)
                    || isLikelyPastParticiple(cand)
                    || isLikelyPluralOrThirdPersonS(cand)
                    || clausePrepositions.contains(cand)
                    || embeddedClauseAuxiliaries.contains(cand)
                    || coordinatedVerbExcludedExtras.contains(cand)
                    || embeddedClauseComplementizers.contains(cand) {
                    continue
                }
                if richTokens[candIdx].isProperNameCased && !richTokens[i].isProperNameCased {
                    continue
                }

                let hasSameClauseNext = (candIdx + 1 < tokens.count)
                    && !richTokens[candIdx + 1].precededByClauseBoundary
                let candNext: String? = hasSameClauseNext ? tokens[candIdx + 1] : nil

                // Skip verbatim object-NP coordinations copied directly from top-level `parentClause`
                // (e.g. "the backup and restore procedures", "database backup and restore").
                if !sawSequentialThen,
                   i > 1,
                   !richTokens[i].precededByClauseBoundary,
                   !richTokens[candIdx].precededByClauseBoundary,
                   parentTopLevelContainsVerbatimCoordination(
                       prev: tokens[i - 1],
                       conj: tokens[i],
                       cand: cand,
                       candNext: candNext,
                       in: parentSplit.topLevel
                   ) {
                    continue
                }

                if hasSameClauseNext {
                    let nextIsObject = isUnambiguousVPObjectToken(at: candIdx + 1, in: richTokens)
                        || isBareNounOrModifierObjectToken(at: candIdx + 1, in: richTokens)
                        || clausePrepositions.contains(tokens[candIdx + 1])
                    guard i == 1 || sawSequentialThen || nextIsObject else {
                        continue
                    }
                } else {
                    let inDeterminerPhraseCoord = i >= 2
                        && !richTokens[i].precededByClauseBoundary
                        && isDeterminerPreceded(at: i - 1, in: tokens)
                    guard (!inDeterminerPhraseCoord || sawSequentialThen),
                          !richTokens[candIdx].isProperNameCased else {
                        continue
                    }
                }
                record(cand)
            }
        }

        // 4. Sequential clause-head verbs after `;`, `\n`, or `, then` / `, next` / `, finally`
        //    (e.g. `"Check whether Alice is available, then call Bob"`).
        for i in 1..<tokens.count where richTokens[i].precededByClauseBoundary {
            let isHardBoundary = richTokens[i].precededByHardBoundary
            var j = i
            var sawSequentialCue = false
            if j + 1 < tokens.count,
               !richTokens[j + 1].precededByClauseBoundary,
               (tokens[j] == "and" || tokens[j] == "or"),
               sequentialClauseIntroducers.contains(tokens[j + 1]) {
                j += 1
            }
            while j < tokens.count,
                  leadingImperativeFillers.contains(tokens[j]),
                  (j == i || !richTokens[j].precededByClauseBoundary) {
                if sequentialClauseIntroducers.contains(tokens[j]) {
                    sawSequentialCue = true
                }
                j += 1
            }
            guard isHardBoundary || sawSequentialCue,
                  j < tokens.count,
                  (j == i || !richTokens[j].precededByClauseBoundary) else {
                continue
            }
            let cand = tokens[j]
            guard !isDeterminerPreceded(at: j, in: tokens),
                  !verbExcludedTokens.contains(cand),
                  !clausePrepositions.contains(cand),
                  !embeddedClauseAuxiliaries.contains(cand),
                  !coordinatedVerbExcludedExtras.contains(cand),
                  !isPastParticipleNounModifier(at: j, in: tokens),
                  !isLikelyPastParticiple(cand),
                  !isLikelyPluralOrThirdPersonS(cand) else {
                continue
            }
            record(cand)
        }

        // 5. Purpose-infinitive actions in claims (e.g. `"Add a check to call the vendor"`,
        //    `"Email vendors to delete records"`, `"Email vendors to confirm orders"`),
        //    recorded strictly in `purposeInfinitives` (separate from `main`) and sharing the
        //    exact same extraction logic as `extractParentPredicateVerbs`.
        for verb in extractPurposeInfinitiveVerbs(from: richTokens) {
            recordPurpose(verb)
        }

        if primary == nil {
            primary = mainVerbs.first ?? fallbackPrimary
        }
        if mainVerbs.isEmpty, let p = primary {
            mainVerbs = [p]
        }
        return ClaimActionVerbs(
            primary: primary,
            main: mainVerbs,
            purposeInfinitives: purposeVerbs
        )
    }

    private static func orderedSubstantiveWordTokens(_ raw: String) -> [String] {
        let normalized = NormalizedSourceMap.normalizeQuote(raw).lowercased()
        let parts = normalized.components(separatedBy: CharacterSet.alphanumerics.inverted)
        var tokens: [String] = []
        for part in parts where part.count >= 2 && !negationStopwords.contains(part) {
            tokens.append(part)
        }
        return tokens
    }

    private static func stemVariants(of token: String) -> Set<String> {
        var variants: Set<String> = [token]
        if token.count >= 5, token.hasSuffix("ing") {
            let base = String(token.dropLast(3))
            if base.count >= 3 {
                variants.insert(base)
                if base.count >= 4, let last = base.last, base.dropLast().last == last {
                    variants.insert(String(base.dropLast()))
                } else if !base.hasSuffix("e") {
                    variants.insert(base + "e")
                }
            } else if base.count == 2, !base.hasSuffix("e") {
                variants.insert(base + "e")
            }
        } else if token.count >= 5, token.hasSuffix("ied") {
            variants.insert(String(token.dropLast(3)) + "y")
        } else if token.count >= 4, token.hasSuffix("ed") {
            let base = String(token.dropLast(2))
            if base.count >= 3 {
                variants.insert(base)
                if base.count >= 4, let last = base.last, base.dropLast().last == last {
                    variants.insert(String(base.dropLast()))
                } else {
                    variants.insert(base + "e")
                }
            } else if base.count == 2, !base.hasSuffix("e") {
                variants.insert(base + "e")
            }
        } else if token.count >= 5, token.hasSuffix("ies") {
            variants.insert(String(token.dropLast(3)) + "y")
        } else if token.count >= 5, token.hasSuffix("es") {
            let base = String(token.dropLast(2))
            if base.hasSuffix("s") || base.hasSuffix("x") || base.hasSuffix("z")
                || base.hasSuffix("ch") || base.hasSuffix("sh") {
                variants.insert(base)
            }
            if !token.hasSuffix("ss") {
                variants.insert(String(token.dropLast()))
            }
        } else if token.count >= 4, token.hasSuffix("s"), !token.hasSuffix("ss") {
            variants.insert(String(token.dropLast()))
        }
        return variants
    }

    private static func containsDirectNegation(_ raw: String) -> Bool {
        let normalized = NormalizedSourceMap.normalizeQuote(raw).lowercased()
        guard !normalized.isEmpty, let regex = generalNegationRegex else { return false }
        let ns = normalized as NSString
        return regex.firstMatch(in: normalized, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    // MARK: - Source-Grounded Deadline & Relative Date Hygiene

    private static let strictISODateRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})$"#, options: [])
    }()

    private static let sourceISODateRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"\b(\d{4})[-/](\d{1,2})[-/](\d{1,2})\b"#, options: [])
    }()

    private static let sourceMonthDayYearRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"\b(january|jan\.?|february|feb\.?|march|mar\.?|april|apr\.?|may|june|jun\.?|july|jul\.?|august|aug\.?|september|sept\.?|sep\.?|october|oct\.?|november|nov\.?|december|dec\.?)\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})\b"#,
            options: [.caseInsensitive]
        )
    }()

    private static let sourceDayMonthYearRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"\b(\d{1,2})(?:st|nd|rd|th)?\s+(january|jan\.?|february|feb\.?|march|mar\.?|april|apr\.?|may|june|jun\.?|july|jul\.?|august|aug\.?|september|sept\.?|sep\.?|october|oct\.?|november|nov\.?|december|dec\.?),?\s+(\d{4})\b"#,
            options: [.caseInsensitive]
        )
    }()

    private static let sourceNumericMDYRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: #"\b(\d{1,2})/(\d{1,2})/(\d{4})\b"#, options: [])
    }()

    private static let relativeDatePhraseRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"\b(?:(?:by|before|after|until)\s+(?:the\s+)?(?:end\s+of\s+(?:the\s+)?(?:day|week|month|quarter|year|sprint|q[1-4])|(?:next|this|coming)\s+(?:week|month|quarter|sprint|monday|tuesday|wednesday|thursday|friday|saturday|sunday)|(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)|tomorrow|today|tonight|eod|eow|eom|eoq|launch|release)|end\s+of\s+(?:the\s+)?(?:day|week|month|quarter|year|sprint|q[1-4])|(?:next|this|coming)\s+(?:week|month|quarter|sprint|monday|tuesday|wednesday|thursday|friday|saturday|sunday)|tomorrow|today|tonight|eod|eow|eom|eoq)\b"#,
            options: [.caseInsensitive]
        )
    }()

    /// Explicit deadline cue immediately introducing an explicit calendar date
    /// (e.g., `"by 2026-07-15"`, `"due 2026-07-15"`, `"on 2026-10-01"`, `"before July 15, 2026"`,
    /// `"no later than 2026-07-15"`, `"due date: 2026-07-15"`).
    private static let explicitDeadlineCueBeforeDateRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?:^|\b)(?:(?:deliver\s+by|complete\s+by|ship\s+by|send\s+by|finish\s+by|submit\s+by|no\s+later\s+than|due\s+date\s*:?|deadline(?:\s+(?:is|of))?\s*:?|due(?:\s+(?:on|by))?|by|before|on|until|til|till)\s+(?:the\s+)?|(?:due\s+date|deadline)\s*:\s*)$"#,
            options: [.caseInsensitive]
        )
    }()

    /// Unambiguous strict deadline cues directly introducing an explicit calendar date
    /// (excludes bare `"on"`, which must not override a competing relative deadline cue).
    private static let strictDeadlineCueBeforeDateRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?:^|\b)(?:(?:deliver\s+by|complete\s+by|ship\s+by|send\s+by|finish\s+by|submit\s+by|no\s+later\s+than|due\s+date\s*:?|deadline(?:\s+(?:is|of))?\s*:?|due(?:\s+(?:on|by))?|by|before|until|til|till)\s+(?:the\s+)?|(?:due\s+date|deadline)\s*:\s*)$"#,
            options: [.caseInsensitive]
        )
    }()

    /// Artifact-metadata / provenance phrases immediately introducing a calendar date
    /// (e.g., `"issued on 2026-07-15"`, `"dated on 2026-07-15"`, `"created on 2026-07-15"`,
    /// `"signed on 2026-07-15"`, `"invoice from 2026-07-15"`, `"invoice of 2026-07-15"`).
    /// These describe when an artifact was produced, NOT a commitment deadline.
    private static let artifactProvenanceBeforeDateRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"(?:^|\b)(?:(?:issued|dated|created|sent|received|signed|published|filed|recorded|posted|generated|effective|approved|authored|written|prepared|opened|logged|captured|from)\s+(?:on\s+)?|(?:invoices?|reports?|releases?|versions?|builds?|meetings?|notes?|logs?|memos?|statements?|receipts?|contracts?|filings?|bills?|orders?|snapshots?|backups?|drafts?|summar(?:y|ies)|decks?|docs?|documents?|spreadsheets?|transcripts?|emails?|audits?|addend(?:um|a))\s+(?:(?:issued|dated|created|sent|received|signed|published|filed|recorded|posted|generated|effective|from|of)\s+)+(?:on\s+)?)(?:the\s+)?$"#,
            options: [.caseInsensitive]
        )
    }()

    /// Document/artifact nouns directly modified by a preceding calendar date
    /// (e.g., `"the 2026-07-15 invoice"`, `"2026-07-15 report"`), identifying an artifact rather
    /// than a commitment deadline.
    private static let artifactNounAfterDateRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"^\s+(?:invoices?|reports?|releases?|versions?|builds?|meetings?|notes?|logs?|memos?|statements?|receipts?|contracts?|filings?|bills?|orders?|snapshots?|backups?|drafts?|summar(?:y|ies)|decks?|docs?|documents?|spreadsheets?|transcripts?|emails?|audits?|addend(?:um|a))\b"#,
            options: [.caseInsensitive]
        )
    }()

    private struct CalendarDateMatch {
        let year: Int
        let month: Int
        let day: Int
        let date: Date
        let matchedText: String
        let nsRange: NSRange
    }

    /// Validates `dueText` and `dueAtISO` strictly against `sourcePassage` (the verified quote +
    /// enclosing source clause).
    ///
    /// - ONLY persists `dueAt` when `sourcePassage` itself explicitly contains a matching calendar
    ///   date (`YYYY-MM-DD`, `Month D, YYYY`, `D Month YYYY`, or `M/D/YYYY`) introduced by an explicit
    ///   deadline cue (`by`, `due`, `before`, `on`, `until`, `deadline`, `no later than`, etc.) AND
    ///   NOT modifying a document/artifact noun (e.g., `"the 2026-07-15 invoice"`).
    /// - If `sourcePassage` contains a relative phrase (`"tomorrow"`, `"next Friday"`,
    ///   `"end of month"`, `"by Friday"`) and any calendar date present lacks explicit deadline cue
    ///   evidence (e.g., `"I'll send the 2026-07-15 invoice tomorrow"`): sets `dueAt = nil`,
    ///   NEVER promotes the unrelated artifact date to `dueAt`, and preserves `"tomorrow"` in `dueText`.
    static func sanitizeDueDate(
        dueText: String?,
        dueAtISO: String?,
        sourcePassage: String
    ) -> (dueText: String?, dueAt: Date?) {
        let normalizedPassage = NormalizedSourceMap.normalizeQuote(sourcePassage)
        let normalizedPassageLower = normalizedPassage.lowercased()

        let verifiedModelDueText: String? = {
            guard let raw = dueText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return nil
            }
            let normDue = NormalizedSourceMap.normalizeQuote(raw).lowercased()
            guard !normDue.isEmpty, normalizedPassageLower.contains(normDue) else {
                return nil
            }
            return raw
        }()

        let detectedRelative = detectRelativeDatePhrase(in: normalizedPassage)
        let hasCompetingRelativeDeadline = detectedRelative != nil

        let explicitSourceDates = extractExplicitCalendarDates(from: normalizedPassage)
        var deadlineSourceDates: [CalendarDateMatch] = []
        var rejectedSourceDates: [CalendarDateMatch] = []
        for match in explicitSourceDates {
            if isExplicitDeadlineCalendarDate(
                match,
                in: normalizedPassage,
                hasCompetingRelativeDeadline: hasCompetingRelativeDeadline
            ) {
                deadlineSourceDates.append(match)
            } else {
                rejectedSourceDates.append(match)
            }
        }

        let usableModelDueText: String? = {
            guard let verifiedText = verifiedModelDueText else { return nil }
            if containsExcludedArtifactDate(
                verifiedText,
                rejectedSourceDates: rejectedSourceDates,
                deadlineSourceDates: deadlineSourceDates,
                hasCompetingRelativeDeadline: hasCompetingRelativeDeadline
            ) {
                return nil
            }
            return verifiedText
        }()

        if let rawISO = dueAtISO?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawISO.isEmpty,
           let target = parseStrictISODateComponents(rawISO),
           let matchingDeadlineDate = deadlineSourceDates.first(where: {
               $0.year == target.year && $0.month == target.month && $0.day == target.day
           }) {
            return (dueText: usableModelDueText ?? matchingDeadlineDate.matchedText, dueAt: target.date)
        }

        // If the verified model `dueText` itself is a valid explicit YYYY-MM-DD deadline date
        // supported by explicit deadline evidence in `sourcePassage`, persist it.
        if let verifiedText = usableModelDueText,
           let parsed = parseStrictISODateComponents(verifiedText),
           deadlineSourceDates.contains(where: {
               $0.year == parsed.year && $0.month == parsed.month && $0.day == parsed.day
           }) {
            return (dueText: verifiedText, dueAt: parsed.date)
        }

        // No explicit deadline calendar date in source passage: NEVER persist fabricated or artifact dueAt!
        if let verifiedText = usableModelDueText {
            return (dueText: verifiedText, dueAt: nil)
        }

        if let detectedRelative {
            return (dueText: detectedRelative, dueAt: nil)
        }

        return (dueText: nil, dueAt: nil)
    }

    /// Returns `true` when `modelDueText` contains any calendar date rejected as an artifact or
    /// non-deadline date in `sourcePassage` (e.g. `"on 2026-07-15"` or `"issued on 2026-07-15"`
    /// from `"I'll send the invoice issued on 2026-07-15 tomorrow"`), unless `modelDueText` also
    /// contains a verified deadline cue for a different valid deadline date.
    private static func containsExcludedArtifactDate(
        _ modelDueText: String,
        rejectedSourceDates: [CalendarDateMatch],
        deadlineSourceDates: [CalendarDateMatch],
        hasCompetingRelativeDeadline: Bool
    ) -> Bool {
        guard !rejectedSourceDates.isEmpty else { return false }

        let normDue = NormalizedSourceMap.normalizeQuote(modelDueText)
        let normDueLower = normDue.lowercased()
        let datesInDueText = extractExplicitCalendarDates(from: normDue)

        let matchesDate: (CalendarDateMatch, CalendarDateMatch) -> Bool = { lhs, rhs in
            lhs.year == rhs.year && lhs.month == rhs.month && lhs.day == rhs.day
        }

        // Allow `modelDueText` if it explicitly carries a verified deadline cue for a different
        // valid deadline date from `sourcePassage`.
        let hasVerifiedDifferentDeadlineCue = datesInDueText.contains { dueDate in
            deadlineSourceDates.contains { matchesDate($0, dueDate) }
                && !rejectedSourceDates.contains { matchesDate($0, dueDate) }
                && isExplicitDeadlineCalendarDate(
                    dueDate,
                    in: normDue,
                    hasCompetingRelativeDeadline: hasCompetingRelativeDeadline
                )
        }
        if hasVerifiedDifferentDeadlineCue {
            return false
        }

        for rejected in rejectedSourceDates {
            let isAlsoDeadlineDate = deadlineSourceDates.contains { matchesDate($0, rejected) }
            let matchedInDue = datesInDueText.first { matchesDate($0, rejected) }
            let normRejectedText = NormalizedSourceMap.normalizeQuote(rejected.matchedText).lowercased()
            let appearsInDue = matchedInDue != nil || (!normRejectedText.isEmpty && normDueLower.contains(normRejectedText))
            guard appearsInDue else { continue }

            if !isAlsoDeadlineDate {
                return true
            }
            // Same calendar date appeared both as an artifact and as a genuine deadline: reject
            // only if `modelDueText` wraps it with non-deadline text (e.g. "issued on 2026-07-15").
            if normDueLower != normRejectedText,
               let matchedInDue,
               !isExplicitDeadlineCalendarDate(
                   matchedInDue,
                   in: normDue,
                   hasCompetingRelativeDeadline: hasCompetingRelativeDeadline
               ) {
                return true
            }
        }

        return false
    }

    private static func isExplicitDeadlineCalendarDate(
        _ match: CalendarDateMatch,
        in normalizedPassage: String,
        hasCompetingRelativeDeadline: Bool
    ) -> Bool {
        let ns = normalizedPassage as NSString
        let afterLoc = match.nsRange.location + match.nsRange.length
        if afterLoc < ns.length {
            let afterText = ns.substring(from: afterLoc)
            if let artifactRegex = artifactNounAfterDateRegex {
                let afterNS = afterText as NSString
                if artifactRegex.firstMatch(in: afterText, options: [], range: NSRange(location: 0, length: afterNS.length)) != nil {
                    return false
                }
            }
        }
        let beforeText = ns.substring(to: match.nsRange.location)
        let beforeNS = beforeText as NSString
        if let provenanceRegex = artifactProvenanceBeforeDateRegex,
           provenanceRegex.firstMatch(in: beforeText, options: [], range: NSRange(location: 0, length: beforeNS.length)) != nil {
            return false
        }
        let cueRegex = hasCompetingRelativeDeadline
            ? strictDeadlineCueBeforeDateRegex
            : explicitDeadlineCueBeforeDateRegex
        guard let cueRegex else { return false }
        return cueRegex.firstMatch(in: beforeText, options: [], range: NSRange(location: 0, length: beforeNS.length)) != nil
    }

    static func parseStrictISODate(_ raw: String) -> Date? {
        parseStrictISODateComponents(raw)?.date
    }

    private static func parseStrictISODateComponents(_ raw: String) -> (date: Date, year: Int, month: Int, day: Int)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = strictISODateRegex else { return nil }
        let ns = trimmed as NSString
        guard let match = regex.firstMatch(in: trimmed, options: [], range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges == 4,
              let year = Int(ns.substring(with: match.range(at: 1))),
              let month = Int(ns.substring(with: match.range(at: 2))),
              let day = Int(ns.substring(with: match.range(at: 3))),
              let date = makeStrictUTCDate(year: year, month: month, day: day) else {
            return nil
        }
        return (date, year, month, day)
    }

    private static func makeStrictUTCDate(year: Int, month: Int, day: Int) -> Date? {
        guard (1900...2200).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.calendar = cal
        comps.timeZone = cal.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = cal.date(from: comps) else { return nil }
        let roundTrip = cal.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else {
            return nil
        }
        return date
    }

    private static func monthNumber(from rawName: String) -> Int? {
        switch rawName.lowercased().replacingOccurrences(of: ".", with: "") {
        case "january", "jan": return 1
        case "february", "feb": return 2
        case "march", "mar": return 3
        case "april", "apr": return 4
        case "may": return 5
        case "june", "jun": return 6
        case "july", "jul": return 7
        case "august", "aug": return 8
        case "september", "sept", "sep": return 9
        case "october", "oct": return 10
        case "november", "nov": return 11
        case "december", "dec": return 12
        default: return nil
        }
    }

    private static func extractExplicitCalendarDates(from normalizedPassage: String) -> [CalendarDateMatch] {
        var results: [CalendarDateMatch] = []
        let ns = normalizedPassage as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        // 1. YYYY-MM-DD or YYYY/MM/DD
        if let regex = sourceISODateRegex {
            for match in regex.matches(in: normalizedPassage, options: [], range: fullRange) where match.numberOfRanges == 4 {
                if let year = Int(ns.substring(with: match.range(at: 1))),
                   let month = Int(ns.substring(with: match.range(at: 2))),
                   let day = Int(ns.substring(with: match.range(at: 3))),
                   let date = makeStrictUTCDate(year: year, month: month, day: day) {
                    results.append(CalendarDateMatch(
                        year: year,
                        month: month,
                        day: day,
                        date: date,
                        matchedText: ns.substring(with: match.range),
                        nsRange: match.range
                    ))
                }
            }
        }

        // 2. Month D, YYYY
        if let regex = sourceMonthDayYearRegex {
            for match in regex.matches(in: normalizedPassage, options: [], range: fullRange) where match.numberOfRanges == 4 {
                if let month = monthNumber(from: ns.substring(with: match.range(at: 1))),
                   let day = Int(ns.substring(with: match.range(at: 2))),
                   let year = Int(ns.substring(with: match.range(at: 3))),
                   let date = makeStrictUTCDate(year: year, month: month, day: day) {
                    results.append(CalendarDateMatch(
                        year: year,
                        month: month,
                        day: day,
                        date: date,
                        matchedText: ns.substring(with: match.range),
                        nsRange: match.range
                    ))
                }
            }
        }

        // 3. D Month YYYY
        if let regex = sourceDayMonthYearRegex {
            for match in regex.matches(in: normalizedPassage, options: [], range: fullRange) where match.numberOfRanges == 4 {
                if let day = Int(ns.substring(with: match.range(at: 1))),
                   let month = monthNumber(from: ns.substring(with: match.range(at: 2))),
                   let year = Int(ns.substring(with: match.range(at: 3))),
                   let date = makeStrictUTCDate(year: year, month: month, day: day) {
                    results.append(CalendarDateMatch(
                        year: year,
                        month: month,
                        day: day,
                        date: date,
                        matchedText: ns.substring(with: match.range),
                        nsRange: match.range
                    ))
                }
            }
        }

        // 4. M/D/YYYY (and unambiguous D/M/YYYY when first component > 12)
        if let regex = sourceNumericMDYRegex {
            for match in regex.matches(in: normalizedPassage, options: [], range: fullRange) where match.numberOfRanges == 4 {
                if let first = Int(ns.substring(with: match.range(at: 1))),
                   let second = Int(ns.substring(with: match.range(at: 2))),
                   let year = Int(ns.substring(with: match.range(at: 3))) {
                    let matchedText = ns.substring(with: match.range)
                    if let mdyDate = makeStrictUTCDate(year: year, month: first, day: second) {
                        results.append(CalendarDateMatch(year: year, month: first, day: second, date: mdyDate, matchedText: matchedText, nsRange: match.range))
                    } else if first > 12, let dmyDate = makeStrictUTCDate(year: year, month: second, day: first) {
                        results.append(CalendarDateMatch(year: year, month: second, day: first, date: dmyDate, matchedText: matchedText, nsRange: match.range))
                    }
                }
            }
        }

        return results
    }

    private static func detectRelativeDatePhrase(in normalizedPassage: String) -> String? {
        guard let regex = relativeDatePhraseRegex else { return nil }
        let ns = normalizedPassage as NSString
        guard let match = regex.firstMatch(in: normalizedPassage, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let found = ns.substring(with: match.range).trimmingCharacters(in: .whitespacesAndNewlines)
        return found.isEmpty ? nil : found
    }

    // MARK: - Grounded Owner Honesty

    private static let selfReferenceRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"\b(?:i'll|i\s+will|i'm\s+going\s+to|i\s+am\s+going\s+to|let\s+me|i\s+can\s+handle|i\s+can\s+send|i\s+can\s+take|i\s+have\s+to|i\s+need\s+to|i\s+should|my\s+action)\b"#,
            options: [.caseInsensitive]
        )
    }()

    private static let explicitSelfAssignmentRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: #"\b(?:assign(?:ed)?\s+(?:this|that|it)\s+to\s+me|put\s+me\s+down|on\s+me|my\s+(?:responsibility|task|action)|(?:handle|do)\s+(?:this|that|it)\s+myself|count\s+me\s+in)\b"#,
            options: [.caseInsensitive]
        )
    }()

    /// Resolves an extracted claim owner honestly against the verified quote, enclosing source
    /// segment speaker, and allowlisted participants.
    ///
    /// Strict `self` attribution rules:
    /// - Attributes `self` (`ownerRole = .me`) ONLY when:
    ///   (a) source is a user-authored dictation/memo with a first-person commitment, OR
    ///   (b) enclosing verified source segment's speaker is genuinely `you`/`self` with a
    ///       first-person commitment or explicit self-assignment.
    /// - NEVER attributes `self` to an unlabelled meeting utterance (`speakerKey == nil`) or
    ///   another speaker's utterance lacking grounded attribution — returns `unknown` instead.
    static func resolveVerifiedOwner(
        rawOwner: String?,
        verifiedSpan: VerifiedQuoteSpan,
        participants: [MemoryExtractionParticipant],
        sourceType: MemorySourceType
    ) -> ResolvedOwner {
        let cleanOwner = rawOwner?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerOwner = NormalizedSourceMap.normalizeQuote(cleanOwner).lowercased()
        let normalizedQuoteLower = NormalizedSourceMap.normalizeQuote(verifiedSpan.verbatimQuote).lowercased()
        let normalizedClauseLower = NormalizedSourceMap.normalizeQuote(verifiedSpan.enclosingClause).lowercased()

        let verifiedSpeakerKey = canonicalSourceSpeakerKey(verifiedSpan.speakerKey)?.lowercased()
        let isUserAuthoredNote = (sourceType == .dictation || sourceType == .memo)
        let verifiedMeetingSelfSpeaker = (sourceType == .meeting) && (verifiedSpeakerKey == "you" || verifiedSpeakerKey == "self")

        let speakerParticipant: MemoryExtractionParticipant? = {
            if let key = verifiedSpeakerKey,
               !key.isEmpty, key != "you", key != "self", key != "transcript" {
                if let byKey = participants.first(where: { $0.speakerKey?.lowercased() == key }) {
                    return byKey
                }
            }
            if let label = canonicalSourceSpeakerLabel(verifiedSpan.speakerLabel) {
                let normLabel = MemoryIdentityResolver.normalizeName(label)
                let matching = participants.filter { MemoryIdentityResolver.normalizeName($0.displayName) == normLabel }
                if matching.count == 1 {
                    return matching[0]
                }
            }
            return nil
        }()

        let quoteHasFirstPersonCommitment: Bool = {
            guard let regex = selfReferenceRegex else { return false }
            let nsQuote = normalizedQuoteLower as NSString
            if regex.firstMatch(in: normalizedQuoteLower, options: [], range: NSRange(location: 0, length: nsQuote.length)) != nil {
                return true
            }
            let nsClause = normalizedClauseLower as NSString
            return regex.firstMatch(in: normalizedClauseLower, options: [], range: NSRange(location: 0, length: nsClause.length)) != nil
        }()

        let quoteHasExplicitSelfAssignment: Bool = {
            guard let regex = explicitSelfAssignmentRegex else { return false }
            let nsQuote = normalizedQuoteLower as NSString
            if regex.firstMatch(in: normalizedQuoteLower, options: [], range: NSRange(location: 0, length: nsQuote.length)) != nil {
                return true
            }
            let nsClause = normalizedClauseLower as NSString
            return regex.firstMatch(in: normalizedClauseLower, options: [], range: NSRange(location: 0, length: nsClause.length)) != nil
        }()

        // 1. Explicit self-reference tokens from extractor ("self", "me", "I", "I'll", "I will", "you").
        let explicitSelfTokens: Set<String> = ["self", "me", "i", "i'll", "i will", "you"]
        if explicitSelfTokens.contains(lowerOwner) {
            if isUserAuthoredNote {
                if quoteHasFirstPersonCommitment || quoteHasExplicitSelfAssignment {
                    return ResolvedOwner(ownerRole: .me, ownerRawKey: "self")
                }
                return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
            }
            if verifiedMeetingSelfSpeaker {
                if quoteHasFirstPersonCommitment || quoteHasExplicitSelfAssignment {
                    return ResolvedOwner(ownerRole: .me, ownerRawKey: "self")
                }
                return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
            }
            // Another identified speaker said "I'll ...": attribute to that verified speaker if known, else unknown.
            if quoteHasFirstPersonCommitment {
                if let speakerPart = speakerParticipant {
                    return resolvedOwner(fromParticipant: speakerPart)
                }
                if let label = canonicalSourceSpeakerLabel(verifiedSpan.speakerLabel),
                   label.lowercased() != "you" {
                    return ResolvedOwner(ownerRole: .other, ownerRawKey: "name:\(MemoryIdentityResolver.normalizeName(label))")
                }
            }
            // Unlabelled meeting utterance or another speaker without grounded self-attribution -> NEVER force `self`!
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
        }

        // 2. Explicitly unknown / vague / empty owner.
        let unknownTokens: Set<String> = ["", "unknown", "unassigned", "tbd", "none", "n/a", "team", "someone", "anyone", "we", "all", "everyone"]
        if unknownTokens.contains(lowerOwner) {
            if quoteHasFirstPersonCommitment {
                if isUserAuthoredNote || verifiedMeetingSelfSpeaker {
                    return ResolvedOwner(ownerRole: .me, ownerRawKey: "self")
                }
                if let speakerPart = speakerParticipant {
                    return resolvedOwner(fromParticipant: speakerPart)
                }
                if let label = canonicalSourceSpeakerLabel(verifiedSpan.speakerLabel),
                   label.lowercased() != "you" {
                    return ResolvedOwner(ownerRole: .other, ownerRawKey: "name:\(MemoryIdentityResolver.normalizeName(label))")
                }
            }
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
        }

        // 3. Explicit email owner: MUST be grounded in participants or verbatim quote.
        if lowerOwner.contains("@"), !lowerOwner.hasPrefix("@"), !lowerOwner.hasSuffix("@") {
            let participantMatch = participants.contains { $0.email?.lowercased() == lowerOwner }
            if participantMatch || normalizedQuoteLower.contains(lowerOwner) {
                return ResolvedOwner(ownerRole: .other, ownerRawKey: "email:\(lowerOwner)")
            }
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
        }

        // 4. Named owner: verify groundedness in participants, speaker, or verbatim quote.
        let ownerNorm = MemoryIdentityResolver.normalizeName(cleanOwner)
        let ownerTokens = MemoryIdentityResolver.nameTokens(ownerNorm)
        guard !ownerNorm.isEmpty else {
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
        }

        // 4a. Check exact full-name participant matches first.
        let exactParticipants = participants.filter {
            MemoryIdentityResolver.normalizeName($0.displayName) == ownerNorm
        }
        if exactParticipants.count == 1 {
            return resolvedOwner(fromParticipant: exactParticipants[0])
        }
        if exactParticipants.count > 1 {
            // Multiple participants share this exact full name — check if speaker disambiguates uniquely.
            if let sp = speakerParticipant, exactParticipants.contains(sp) {
                return resolvedOwner(fromParticipant: sp)
            }
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "name:\(ownerNorm)")
        }

        // 4b. Check unique token match (e.g., first name "Maria" -> single participant "Maria Chen").
        if !ownerTokens.isEmpty {
            let tokenMatches = participants.filter { participant in
                let pTokens = Set(MemoryIdentityResolver.nameTokens(MemoryIdentityResolver.normalizeName(participant.displayName)))
                return ownerTokens.allSatisfy { pTokens.contains($0) }
            }
            if tokenMatches.count == 1 {
                return resolvedOwner(fromParticipant: tokenMatches[0])
            }
            if tokenMatches.count > 1 {
                // Ambiguous homonym among participants (e.g., two "Alex"es):
                // Only disambiguate if the speaking turn itself uniquely identifies one of them.
                if let sp = speakerParticipant, tokenMatches.contains(sp) {
                    return resolvedOwner(fromParticipant: sp)
                }
                // Keep unmerged ambiguous name key ONLY if mentioned in quote/speaker; never guess email!
                if normalizedQuoteLower.contains(ownerNorm) || speakerMatchesName(verifiedSpan, ownerNorm: ownerNorm) {
                    return ResolvedOwner(ownerRole: .other, ownerRawKey: "name:\(ownerNorm)")
                }
                return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
            }
        }

        // 4c. Check speaker label or verbatim quote mention.
        if speakerMatchesName(verifiedSpan, ownerNorm: ownerNorm) {
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "name:\(ownerNorm)")
        }
        if containsWholePhrase(normalizedQuoteLower, phrase: ownerNorm) {
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "name:\(ownerNorm)")
        }

        // Not supported by quote, speaker, or participants -> refuse fabrication and fall back to unknown!
        return ResolvedOwner(ownerRole: .other, ownerRawKey: "unknown")
    }

    private static func resolvedOwner(fromParticipant participant: MemoryExtractionParticipant) -> ResolvedOwner {
        if let email = participant.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !email.isEmpty {
            return ResolvedOwner(ownerRole: .other, ownerRawKey: "email:\(email)")
        }
        let norm = MemoryIdentityResolver.normalizeName(participant.displayName)
        return ResolvedOwner(ownerRole: .other, ownerRawKey: norm.isEmpty ? "unknown" : "name:\(norm)")
    }

    private static func speakerMatchesName(_ span: VerifiedQuoteSpan, ownerNorm: String) -> Bool {
        guard let label = span.speakerLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty else {
            return false
        }
        let labelNorm = MemoryIdentityResolver.normalizeName(label)
        if labelNorm == ownerNorm { return true }
        let labelTokens = Set(MemoryIdentityResolver.nameTokens(labelNorm))
        let ownerTokens = MemoryIdentityResolver.nameTokens(ownerNorm)
        return !ownerTokens.isEmpty && ownerTokens.allSatisfy { labelTokens.contains($0) }
    }

    private static func containsWholePhrase(_ normalizedHaystack: String, phrase: String) -> Bool {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // For CJK / ideographic scripts (no inter-word whitespace), direct substring check is appropriate.
        let containsCJK = trimmed.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
        }
        if containsCJK {
            return normalizedHaystack.contains(trimmed)
        }
        let escaped = NSRegularExpression.escapedPattern(for: trimmed)
        guard let regex = try? NSRegularExpression(pattern: #"(?<!\p{L})"# + escaped + #"(?!\p{L})"#, options: [.caseInsensitive]) else {
            return normalizedHaystack.contains(trimmed)
        }
        let ns = normalizedHaystack as NSString
        return regex.firstMatch(in: normalizedHaystack, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }
}
