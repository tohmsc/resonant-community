import Foundation

extension CleanupFactGuard {
    enum CurrencyUnit: String, Hashable {
        case usd, eur, gbp, chf, cad, aud, nzd, hkd, sgd
        case jpy, cny, yenOrYuan
        case inr, krw, pln, sek, nok, dkk, nokOrDkk, czk, brl, mxn, zar, aed, sar, ils, tryLira, rub, uah, thb, php
    }

    private enum CurrencyKind: Hashable {
        case unit(CurrencyUnit)
        case centSubunit
        case pennySubunit

        func isUnitCompatible(with resultUnit: CurrencyUnit) -> Bool {
            switch self {
            case let .unit(origUnit):
                if origUnit == resultUnit { return true }
                if (origUnit == .jpy || origUnit == .cny) && resultUnit == .yenOrYuan { return true }
                if origUnit == .yenOrYuan && (resultUnit == .jpy || resultUnit == .cny) { return true }
                if (origUnit == .nok || origUnit == .dkk) && resultUnit == .nokOrDkk { return true }
                if origUnit == .nokOrDkk && (resultUnit == .nok || resultUnit == .dkk) { return true }
                return false
            case .centSubunit:
                return Self.centCurrencies.contains(resultUnit)
            case .pennySubunit:
                return resultUnit == .gbp || resultUnit == .usd
            }
        }

        func isCompatible(with resultKind: CurrencyKind) -> Bool {
            if self == resultKind { return true }
            switch (self, resultKind) {
            case (_, let .unit(resUnit)):
                return isUnitCompatible(with: resUnit)
            case (let .unit(origUnit), .centSubunit):
                return Self.centCurrencies.contains(origUnit)
            case (let .unit(origUnit), .pennySubunit):
                return origUnit == .gbp || origUnit == .usd
            default:
                return false
            }
        }

        private static let centCurrencies: Set<CurrencyUnit> = [
            .usd, .eur, .cad, .aud, .nzd, .hkd, .sgd, .zar,
        ]
    }

    private struct CurrencyMention {
        let kind: CurrencyKind
        let value: Decimal?
        let rawNumber: String?
        let hasQuantity: Bool
        let isSingularArticle: Bool
        let isStrict: Bool
        let isRangeSecondary: Bool
        let range: NSRange
        let maskRange: NSRange
    }

    static func numberOrCurrencyRejectionReason(original: String, result: String) -> String? {
        let effectiveOriginal = monetaryEffectiveOriginal(original: original, result: result)
        let allowDuplicateDrops = !CloudProcessingSupport.hasSelfCorrectionCue(original)
            && CloudProcessingSupport.isCuelessRestartCleanup(original: effectiveOriginal, result: result)

        let evaluation = evaluateMonetaryDrift(
            original: effectiveOriginal,
            result: result,
            allowDuplicateDrops: allowDuplicateDrops
        )
        if let rejection = evaluation.rejectionReason {
            return rejection
        }

        if evaluation.origMaskRanges.isEmpty && evaluation.resMaskRanges.isEmpty {
            return introducesNumber(original: effectiveOriginal, result: result) ? "number-changed" : nil
        }

        let originalHadDigits = effectiveOriginal.contains(where: { $0.isASCII && $0.isNumber })
        let maskedOriginal = maskRanges(evaluation.origMaskRanges, in: effectiveOriginal)
        let maskedResult = maskRanges(evaluation.resMaskRanges, in: result)
        // If masking matched monetary spans removed the last source digit (e.g.
        // "Shipping is $50 for two boxes" -> "$50 for 20 boxes"), do not let
        // introducesNumber's spelled-number bypass waive newly introduced digits.
        if originalHadDigits,
           !maskedOriginal.contains(where: { $0.isASCII && $0.isNumber }),
           maskedResult.contains(where: { $0.isASCII && $0.isNumber }) {
            return "number-changed"
        }
        return introducesNumber(original: maskedOriginal, result: maskedResult) ? "number-changed" : nil
    }

    /// Rejects cleanup output that swaps one currency for another (e.g.
    /// `190,000 euro` → `$190,000`), stamps a currency symbol onto a bare
    /// number (`two thousand` → `$2,000`, `15,000` → `$15,000`), moves currencies
    /// across payees (`€500 ... £500` → `£500 ... €500`), changes monetary value,
    /// sign, or magnitude (`$5 million` → `$5`, `-$500` → `$500`, `50 dollars`
    /// → `50 cents`), or drops an explicit currency outside a self-correction.
    static func changesCurrency(original: String, result: String) -> Bool {
        let effectiveOriginal = monetaryEffectiveOriginal(original: original, result: result)
        let allowDuplicateDrops = !CloudProcessingSupport.hasSelfCorrectionCue(original)
            && CloudProcessingSupport.isCuelessRestartCleanup(original: effectiveOriginal, result: result)

        return evaluateMonetaryDrift(
            original: effectiveOriginal,
            result: result,
            allowDuplicateDrops: allowDuplicateDrops
        ).rejectionReason != nil
    }

    /// Scopes self-correction clause stripping per sentence so an abandoned
    /// monetary clause ("50 euros, no wait, 60 dollars") is discarded, while a
    /// non-monetary correction in the same sentence ("Pay €500 on Monday, no
    /// wait, Tuesday") keeps the earlier €500 mention intact.
    private static func monetaryEffectiveOriginal(original: String, result: String) -> String {
        guard CloudProcessingSupport.hasSelfCorrectionCue(original),
              !CloudProcessingSupport.hasSelfCorrectionCue(result) else {
            return original
        }
        let sentences = QuestionInference.semanticSentences(in: original)
        guard !sentences.isEmpty else { return original }
        var kept: [String] = []
        for sentence in sentences {
            guard CloudProcessingSupport.hasSelfCorrectionCue(sentence) else {
                kept.append(sentence)
                continue
            }
            let tail = CloudProcessingSupport.intendedSentences(in: sentence, comparingTo: result)
                .joined(separator: " ")
            if tail.isEmpty {
                kept.append(sentence)
                continue
            }
            let tailMentions = extractCurrencyMentions(in: tail, counterpart: result)
            let sentenceMentions = extractCurrencyMentions(in: sentence, counterpart: result)
            // Keep full sentence if the correction tail did not replace any monetary
            // mention (e.g. "Pay €500 on Monday, no wait, Tuesday").
            if tailMentions.isEmpty && !sentenceMentions.isEmpty {
                kept.append(sentence)
            } else {
                kept.append(tail)
            }
        }
        let joined = kept.joined(separator: " ")
        return joined.isEmpty ? original : joined
    }

    private struct MonetaryEvaluation {
        let rejectionReason: String?
        let origMaskRanges: [NSRange]
        let resMaskRanges: [NSRange]
    }

    private static func evaluateMonetaryDrift(
        original: String,
        result: String,
        allowDuplicateDrops: Bool
    ) -> MonetaryEvaluation {
        let origMentions = extractCurrencyMentions(in: original, counterpart: result)
        let resMentions = extractCurrencyMentions(in: result, counterpart: original)
        if origMentions.isEmpty && resMentions.isEmpty {
            return MonetaryEvaluation(rejectionReason: nil, origMaskRanges: [], resMaskRanges: [])
        }

        var matchedOrigIndices: [Int] = []
        var matchedResIndices: [Int] = []
        var origCursor = 0

        // Match in strictly monotonic document order so currencies cannot move
        // between payees/clauses (e.g. "Paris €500 ... London £500" swapped).
        for (resIdx, res) in resMentions.enumerated() {
            if let matchIdx = findMonotonicMatch(for: res, in: origMentions, startingAt: origCursor) {
                matchedOrigIndices.append(matchIdx)
                matchedResIndices.append(resIdx)
                origCursor = matchIdx + 1
                continue
            }
            let reason = classifyUnmatchedResult(res, allOriginals: origMentions, allResults: resMentions, startingAt: origCursor)
            return MonetaryEvaluation(rejectionReason: reason, origMaskRanges: [], resMaskRanges: [])
        }

        let matchedOrigSet = Set(matchedOrigIndices)
        for (index, orig) in origMentions.enumerated() where !matchedOrigSet.contains(index) {
            guard orig.isStrict, !orig.isRangeSecondary else { continue }
            if allowDuplicateDrops,
               matchedOrigIndices.contains(where: { origMentions[$0].kind == orig.kind && origMentions[$0].value == orig.value }) {
                continue
            }
            return MonetaryEvaluation(rejectionReason: "currency-changed", origMaskRanges: [], resMaskRanges: [])
        }

        // Only mask matched monetary spans whose numeric token representation changed
        // (e.g. "50 cents" -> "$0.50", "1.500,50 euros" -> "€1,500.50", "$5 million" -> "$5,000,000",
        // "fifty dollars" -> "$50") so unchanged digit spans stay visible to introducesNumber.
        var origMasks: [NSRange] = []
        var resMasks: [NSRange] = []
        for (oIdx, rIdx) in zip(matchedOrigIndices, matchedResIndices) {
            let orig = origMentions[oIdx]
            let res = resMentions[rIdx]
            guard orig.hasQuantity && res.hasQuantity else { continue }
            if orig.isRangeSecondary || res.isRangeSecondary || orig.rawNumber == nil || res.rawNumber == nil || orig.rawNumber != res.rawNumber {
                origMasks.append(orig.maskRange)
                resMasks.append(res.maskRange)
            }
        }
        return MonetaryEvaluation(rejectionReason: nil, origMaskRanges: origMasks, resMaskRanges: resMasks)
    }

    private static func findMonotonicMatch(
        for res: CurrencyMention,
        in originals: [CurrencyMention],
        startingAt start: Int
    ) -> Int? {
        guard start < originals.count else { return nil }
        for idx in start..<originals.count {
            let orig = originals[idx]
            guard orig.kind.isCompatible(with: res.kind) else { continue }
            if valuesMatch(orig: orig, res: res) {
                return idx
            }
        }
        return nil
    }

    private static func valuesMatch(orig: CurrencyMention, res: CurrencyMention) -> Bool {
        if let resVal = res.value {
            guard let origVal = orig.value else { return false }
            return origVal == resVal
        }
        if res.hasQuantity {
            // Vague quantity ("a few dollars") only matches vague quantity, never a
            // standalone non-quantified mention or concrete value.
            return orig.hasQuantity && orig.value == nil
        }
        // Standalone currency mention ("Euro", "in USD"): matches standalone,
        // or a non-strictly-digit mention if rephrased cleanly.
        return !orig.hasQuantity || orig.value == nil
    }

    private static func classifyUnmatchedResult(
        _ res: CurrencyMention,
        allOriginals: [CurrencyMention],
        allResults: [CurrencyMention],
        startingAt start: Int
    ) -> String {
        // Distinguish same-currency value/magnitude/sign drift ("$5 million" -> "$5",
        // "-$500" -> "$500", "two cents" -> "$0.99", "€10..€20" -> "€10..€99") from
        // currency swaps/inventions ("€100k & $6k" -> "$100k & €6k", "invoice 123, $50" -> "$123, $50").
        guard let resVal = res.value, start < allOriginals.count else {
            return "currency-changed"
        }
        // If original already has this exact value in a different currency, it's a currency swap.
        if allOriginals.contains(where: { $0.value == resVal && !$0.kind.isCompatible(with: res.kind) }) {
            return "currency-changed"
        }
        // If result has more mentions compatible with this currency than original, a currency was invented.
        let origCompatCount = allOriginals.filter { $0.kind.isCompatible(with: res.kind) }.count
        let resCompatCount = allResults.filter { res.kind.isCompatible(with: $0.kind) }.count
        if resCompatCount > origCompatCount {
            return "currency-changed"
        }
        let sameCurrencyDifferentValue = allOriginals[start...].contains { orig in
            guard !orig.isSingularArticle, let origVal = orig.value, origVal != resVal else { return false }
            if case .unit = orig.kind, case .unit = res.kind {
                return orig.kind.isCompatible(with: res.kind)
            }
            if (orig.kind == .centSubunit || orig.kind == .pennySubunit),
               case let .unit(resUnit) = res.kind,
               orig.kind.isUnitCompatible(with: resUnit),
               resVal > 0 && resVal < 1 {
                return true
            }
            return false
        }
        return sameCurrencyDifferentValue ? "number-changed" : "currency-changed"
    }

    private static func maskRanges(_ ranges: [NSRange], in text: String) -> String {
        guard !ranges.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for range in ranges.sorted(by: { $0.location > $1.location }) {
            guard range.location >= 0, NSMaxRange(range) <= mutable.length else { continue }
            mutable.replaceCharacters(in: range, with: String(repeating: " ", count: range.length))
        }
        return mutable as String
    }

    // MARK: - Extraction

    private static let numberCorePattern = #"(?:[0-9]{1,3}(?:[,.\s\u00A0][0-9]{3})+(?:[.,][0-9]+)?|[0-9]+(?:[.,][0-9]+)?|\.[0-9]+)"#
    private static let magnitudeGroupPattern = #"((?:[kKmMbB]\b|(?i:bn|mm|mn)\b|[ \u00A0]+(?i:thousand|million|billion|trillion|hundred|grand|tausend|millionen|milliarden?)\b)?)"#

    private static let wordCurrencyAlternation: String = {
        wordCurrencyTokens.keys
            .sorted { $0.count > $1.count }
            .map { key in
                NSRegularExpression.escapedPattern(for: key)
                    .replacingOccurrences(of: " ", with: #"[-\s]+"#)
            }
            .joined(separator: "|")
    }()

    private static let isoCodeAlternation =
        "USD|EUR|GBP|CHF|CAD|AUD|NZD|HKD|SGD|JPY|CNY|RMB|INR|KRW|PLN|SEK|NOK|DKK|CZK|BRL|MXN|ZAR|AED|SAR|ILS|TRY|RUB|UAH|THB|PHP"

    private static let standaloneISOAlternation =
        "USD|EUR|GBP|CHF|AUD|NZD|HKD|JPY|CNY|RMB|INR|KRW|PLN|SEK|NOK|DKK|CZK|BRL|MXN|AED|ILS|RUB|UAH|THB"

    private static let suffixCurrencyTokenPattern: String =
        #"(?:\$(?![\p{L}\p{N}$])|€|£|¥|￥|₹|₩|₪|₺|₽|₴|฿|₱|zł\b|Kč\b|(?:"#
            + isoCodeAlternation
            + #")\b|(?i:(?:"#
            + wordCurrencyAlternation
            + #"))\b)"#

    private static let prefixSymbolAmountRegex = compileRegex(
        #"(?<![\p{L}\p{N}$€£¥￥₹₩₪₺₽₴฿₱])([\-−])?(US\$|CA\$|AU\$|NZ\$|HK\$|SG\$|MX\$|JP¥|CN¥|C\$|A\$|S\$|R\$|\$|€|£|¥|￥|₹|₩|₪|₺|₽|₴|฿|₱)[ \u00A0]?([\-−])?("#
            + numberCorePattern + #")"# + magnitudeGroupPattern
    )

    private static let prefixISOAmountRegex = compileRegex(
        #"(?<![\p{L}\p{N}])([\-−])?("# + isoCodeAlternation + #")[ \u00A0]+([\-−])?("#
            + numberCorePattern + #")"# + magnitudeGroupPattern
    )

    private static let suffixAmountRegex = compileRegex(
        #"(?<![\p{L}\p{N}$€£¥￥₹₩₪₺₽₴฿₱])([\-−])?("# + numberCorePattern + #")"#
            + magnitudeGroupPattern + #"[ \u00A0-]*("# + suffixCurrencyTokenPattern + #")"#
    )

    private static let trailingQualifierRegex = compileRegex(#"^[ \u00A0]+("# + suffixCurrencyTokenPattern + #")"#)

    private static let rangeForwardNumberRegex = compileRegex(
        #"^[ \u00A0]*(?:to|or|-|–|—)[ \u00A0]*([\-−])?("# + numberCorePattern + #")"# + magnitudeGroupPattern
    )

    private static let rangeBackwardExplicitRegex = compileRegex(
        #"(?<![\p{L}\p{N}$€£¥￥₹₩₪₺₽₴฿₱])([\-−])?("# + numberCorePattern + #")"#
            + magnitudeGroupPattern
            + #"(?:[ \u00A0]*(?:to|or|and|-|–|—|/)[ \u00A0]*|,[ \u00A0]*(?:or|and)[ \u00A0]*)$"#
    )

    private static let rangeBackwardCommaRegex = compileRegex(
        #"(?<![\p{L}\p{N}$€£¥￥₹₩₪₺₽₴฿₱])([\-−])?("# + numberCorePattern + #")"#
            + magnitudeGroupPattern
            + #",[ \u00A0]*$"#
    )

    private static let standaloneCurrencyRegex = compileRegex(
        #"(?<![\p{L}\p{N}])(€|£|¥|￥|₹|₩|₪|₺|₽|₴|฿|₱|zł\b|Kč\b|(?:"#
            + standaloneISOAlternation
            + #")\b|(?i:(?:"#
            + wordCurrencyAlternation
            + #"))\b)"#
    )

    private static let lbUnitRegex = compileRegex(#"\b(?:lbs?|kilograms?|kilos?|kg|oz|ounces?|grams?)\b"#, options: [.caseInsensitive])

    private static func extractCurrencyMentions(in text: String, counterpart: String) -> [CurrencyMention] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var consumed: [NSRange] = []
        var mentions: [CurrencyMention] = []

        func overlapsConsumed(_ range: NSRange) -> Bool {
            consumed.contains { NSIntersectionRange($0, range).length > 0 }
        }

        // 1. Prefix symbol amounts ("-$500", "$5 million", "€4,000", "CA$50", "$50 CAD").
        for match in prefixSymbolAmountRegex.matches(in: text, range: fullRange) where !overlapsConsumed(match.range) {
            let rawSymbol = nsText.substring(with: match.range(at: 2))
            guard var unit = prefixSymbolUnits[rawSymbol] else { continue }
            var fullMatchRange = match.range
            let isNegative = isNegativeMatch(
                leadingSignRange: match.range(at: 1),
                innerSignRange: match.range(at: 3),
                matchLocation: match.range.location,
                in: nsText
            )
            let rawNumber = nsText.substring(with: match.range(at: 4))
            let rawMag = nsText.substring(with: match.range(at: 5))

            let afterPos = NSMaxRange(fullMatchRange)
            if afterPos < nsText.length {
                let tail = nsText.substring(from: afterPos)
                let tailNS = tail as NSString
                if let qMatch = trailingQualifierRegex.firstMatch(in: tail, range: NSRange(location: 0, length: tailNS.length)),
                   let qualified = resolveTrailingQualifier(
                       baseSymbol: rawSymbol,
                       baseUnit: unit,
                       qualifier: tailNS.substring(with: qMatch.range(at: 1))
                   ) {
                    unit = qualified
                    fullMatchRange.length += qMatch.range.length
                }
            }

            let scaled = parseDecimalAmount(rawNumber, magnitude: rawMag, isNegative: isNegative)
            consumed.append(fullMatchRange)
            mentions.append(CurrencyMention(
                kind: .unit(unit),
                value: scaled,
                rawNumber: rawNumber,
                hasQuantity: true,
                isSingularArticle: false,
                isStrict: true,
                isRangeSecondary: false,
                range: fullMatchRange,
                maskRange: fullMatchRange
            ))
            appendForwardRangeNumbers(after: NSMaxRange(fullMatchRange), unit: unit, in: nsText, consumed: &consumed, mentions: &mentions)
        }

        // 2. Prefix ISO amounts ("EUR 190,000", "CHF 500", "CAD 12,000").
        for match in prefixISOAmountRegex.matches(in: text, range: fullRange) where !overlapsConsumed(match.range) {
            let rawISO = nsText.substring(with: match.range(at: 2))
            let rawNumber = nsText.substring(with: match.range(at: 4))
            if isAmbiguousTechVersion(code: rawISO, number: rawNumber, matchRange: match.range, in: text, counterpart: counterpart) {
                continue
            }
            guard let (kind, isStrict) = parseCurrencyToken(rawISO), case let .unit(unit) = kind else { continue }
            let isNegative = isNegativeMatch(
                leadingSignRange: match.range(at: 1),
                innerSignRange: match.range(at: 3),
                matchLocation: match.range.location,
                in: nsText
            )
            let rawMag = nsText.substring(with: match.range(at: 5))
            let scaled = parseDecimalAmount(rawNumber, magnitude: rawMag, isNegative: isNegative)
            consumed.append(match.range)
            mentions.append(CurrencyMention(
                kind: .unit(unit),
                value: scaled,
                rawNumber: rawNumber,
                hasQuantity: true,
                isSingularArticle: false,
                isStrict: isStrict,
                isRangeSecondary: false,
                range: match.range,
                maskRange: match.range
            ))
            appendForwardRangeNumbers(after: NSMaxRange(match.range), unit: unit, in: nsText, consumed: &consumed, mentions: &mentions)
        }

        // 3. Suffix amounts ("190,000 euro", "50-dollar", "50$", "50 cents", "10 to 20 dollars").
        for match in suffixAmountRegex.matches(in: text, range: fullRange) where !overlapsConsumed(match.range) {
            let rawNumber = nsText.substring(with: match.range(at: 2))
            let rawMag = nsText.substring(with: match.range(at: 3))
            let rawCurrency = nsText.substring(with: match.range(at: 4))
            guard let (kind, baseStrict) = parseCurrencyToken(rawCurrency) else { continue }

            // Context-aware disambiguation for weight-ambiguous "pound(s)" / "Pfund".
            var isStrict = baseStrict
            if isPoundWeightWord(rawCurrency) {
                let poundClass = classifyPoundContext(at: match.range, in: text, counterpart: counterpart)
                if poundClass == .weight { continue }
                isStrict = (poundClass == .strictCurrency)
            }

            let isNegative = isNegativeMatch(
                leadingSignRange: match.range(at: 1),
                innerSignRange: NSRange(location: NSNotFound, length: 0),
                matchLocation: match.range.location,
                in: nsText
            )
            let baseVal = parseDecimalAmount(rawNumber, magnitude: rawMag, isNegative: isNegative)
            let scaled = applySubunitScale(baseVal, kind: kind)
            consumed.append(match.range)
            mentions.append(CurrencyMention(
                kind: kind,
                value: scaled,
                rawNumber: rawNumber,
                hasQuantity: true,
                isSingularArticle: false,
                isStrict: isStrict,
                isRangeSecondary: false,
                range: match.range,
                maskRange: match.range
            ))

            appendBackwardRangeNumbers(
                before: match.range.location,
                kind: kind,
                isStrict: isStrict,
                in: nsText,
                consumed: &consumed,
                mentions: &mentions
            )
        }

        // 4. Spelled-number and standalone currency words ("fifteen dollars", "fifty kronor", "two cents", "Euro").
        var lastStandalone: (kind: CurrencyKind, endLocation: Int)?
        for match in standaloneCurrencyRegex.matches(in: text, range: fullRange) where !overlapsConsumed(match.range) {
            let rawToken = nsText.substring(with: match.range(at: 1))
            guard let (kind, baseStrict) = parseCurrencyToken(rawToken) else { continue }

            if isPoundWeightWord(rawToken) {
                let poundClass = classifyPoundContext(at: match.range, in: text, counterpart: counterpart)
                if poundClass == .weight { continue }
            }

            let spelled = extractSpelledNumberBefore(location: match.range.location, in: nsText)
            if !spelled.hasQuantity && numberRequiredWords.contains(rawToken.lowercased()) { continue }

            var isStrict = baseStrict
            if isPoundWeightWord(rawToken) {
                isStrict = classifyPoundContext(at: match.range, in: text, counterpart: counterpart) == .strictCurrency
            }

            if !spelled.hasQuantity, let prev = lastStandalone, prev.kind == kind, match.range.location >= prev.endLocation {
                let gap = nsText.substring(with: NSRange(location: prev.endLocation, length: match.range.location - prev.endLocation))
                if gap.allSatisfy({ $0.isWhitespace || $0 == "," }) {
                    consumed.append(match.range)
                    lastStandalone = (kind, NSMaxRange(match.range))
                    continue
                }
            }

            consumed.append(match.range)
            if spelled.values.count > 1 {
                let totalSpan = NSRange(
                    location: spelled.spanStart,
                    length: NSMaxRange(match.range) - spelled.spanStart
                )
                for (offset, val) in spelled.values.enumerated() {
                    let scaled = applySubunitScale(val, kind: kind)
                    mentions.append(CurrencyMention(
                        kind: kind,
                        value: scaled,
                        rawNumber: nil,
                        hasQuantity: true,
                        isSingularArticle: false,
                        isStrict: isStrict,
                        isRangeSecondary: offset + 1 < spelled.values.count,
                        range: NSRange(location: spelled.spanStart + offset, length: 1),
                        maskRange: totalSpan
                    ))
                }
            } else {
                let val = spelled.values.first.flatMap { applySubunitScale($0, kind: kind) }
                let maskSpan = spelled.hasQuantity
                    ? NSRange(location: spelled.spanStart, length: NSMaxRange(match.range) - spelled.spanStart)
                    : match.range
                mentions.append(CurrencyMention(
                    kind: kind,
                    value: val,
                    rawNumber: nil,
                    hasQuantity: spelled.hasQuantity,
                    isSingularArticle: spelled.isSingularArticle,
                    isStrict: isStrict,
                    isRangeSecondary: false,
                    range: match.range,
                    maskRange: maskSpan
                ))
            }
            lastStandalone = spelled.hasQuantity ? nil : (kind, NSMaxRange(match.range))
        }

        let sorted = mentions.sorted { $0.range.location < $1.range.location }
        return mergeAdjacentSubunitMentions(sorted, in: nsText)
    }

    /// Merges "<whole currency> and <subunit>" (e.g. "five dollars and fifty cents",
    /// "€50 and 20 cents") into one combined Decimal mention ("5.50", "50.20").
    private static func mergeAdjacentSubunitMentions(
        _ mentions: [CurrencyMention],
        in nsText: NSString
    ) -> [CurrencyMention] {
        guard mentions.count >= 2 else { return mentions }
        var merged: [CurrencyMention] = []
        var idx = 0
        while idx < mentions.count {
            let current = mentions[idx]
            if idx + 1 < mentions.count {
                let next = mentions[idx + 1]
                if case let .unit(unit) = current.kind,
                   (next.kind == .centSubunit || next.kind == .pennySubunit),
                   next.kind.isUnitCompatible(with: unit),
                   let curVal = current.value,
                   let nextVal = next.value,
                   abs(nextVal) < 1,
                   NSMaxRange(current.maskRange) <= next.maskRange.location {
                    let gap = nsText.substring(with: NSRange(
                        location: NSMaxRange(current.maskRange),
                        length: next.maskRange.location - NSMaxRange(current.maskRange)
                    )).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if gap.isEmpty || gap == "and" || gap == "," || gap == ", and" || gap == "und" {
                        let combinedVal = curVal < 0 ? (curVal - abs(nextVal)) : (curVal + abs(nextVal))
                        let combinedMask = NSUnionRange(current.maskRange, next.maskRange)
                        merged.append(CurrencyMention(
                            kind: current.kind,
                            value: combinedVal,
                            rawNumber: nil,
                            hasQuantity: true,
                            isSingularArticle: false,
                            isStrict: current.isStrict,
                            isRangeSecondary: current.isRangeSecondary,
                            range: current.range,
                            maskRange: combinedMask
                        ))
                        idx += 2
                        continue
                    }
                }
            }
            merged.append(current)
            idx += 1
        }
        return merged
    }

    private static func appendForwardRangeNumbers(
        after startLocation: Int,
        unit: CurrencyUnit,
        in nsText: NSString,
        consumed: inout [NSRange],
        mentions: inout [CurrencyMention]
    ) {
        guard startLocation < nsText.length else { return }
        let tail = nsText.substring(from: startLocation)
        let tailNS = tail as NSString
        guard let nextMatch = rangeForwardNumberRegex.firstMatch(in: tail, range: NSRange(location: 0, length: tailNS.length)) else {
            return
        }

        let afterNext = NSMaxRange(nextMatch.range)
        if afterNext < tailNS.length {
            let afterTail = tailNS.substring(from: afterNext)
            if afterTail.hasPrefix("%") || trailingQualifierRegex.firstMatch(
                in: afterTail,
                range: NSRange(location: 0, length: (afterTail as NSString).length)
            ) != nil {
                return
            }
        }

        let fullRangeInOrig = NSRange(location: startLocation + nextMatch.range.location, length: nextMatch.range.length)
        let numRangeInOrig = NSRange(location: startLocation + nextMatch.range(at: 2).location, length: nextMatch.range(at: 2).length)
        guard !consumed.contains(where: { NSIntersectionRange($0, numRangeInOrig).length > 0 }) else { return }

        let isNeg = nextMatch.range(at: 1).location != NSNotFound
        let rawNum = tailNS.substring(with: nextMatch.range(at: 2))
        let rawMag = tailNS.substring(with: nextMatch.range(at: 3))
        consumed.append(numRangeInOrig)
        mentions.append(CurrencyMention(
            kind: .unit(unit),
            value: parseDecimalAmount(rawNum, magnitude: rawMag, isNegative: isNeg),
            rawNumber: rawNum,
            hasQuantity: true,
            isSingularArticle: false,
            isStrict: true,
            isRangeSecondary: true,
            range: numRangeInOrig,
            maskRange: fullRangeInOrig
        ))
    }

    /// Expands coordinated monetary lists/ranges before a suffix currency
    /// ("10 to 20 dollars", "10, 20, or 30 euros") without grabbing unrelated
    /// comma-separated numbers ("invoice 123, 50 dollars", "invoice 123, 40 or 50 dollars").
    private static func appendBackwardRangeNumbers(
        before initialCursor: Int,
        kind: CurrencyKind,
        isStrict: Bool,
        in nsText: NSString,
        consumed: inout [NSRange],
        mentions: inout [CurrencyMention]
    ) {
        var cursor = initialCursor
        var sawSerialListComma = false
        for step in 0..<4 where cursor > 0 {
            let prefixSlice = nsText.substring(to: cursor)
            let prefixNS = prefixSlice as NSString
            let prefixFull = NSRange(location: 0, length: prefixNS.length)
            let prevMatch: NSTextCheckingResult
            if let explicit = rangeBackwardExplicitRegex.firstMatch(in: prefixSlice, range: prefixFull) {
                prevMatch = explicit
                let matchedText = prefixNS.substring(with: explicit.range).lowercased()
                if matchedText.contains(", or") || matchedText.contains(", and") {
                    sawSerialListComma = true
                }
            } else if step > 0, sawSerialListComma, let comma = rangeBackwardCommaRegex.firstMatch(in: prefixSlice, range: prefixFull) {
                prevMatch = comma
            } else {
                break
            }

            let prevNumRange = prevMatch.range(at: 2)
            if consumed.contains(where: { NSIntersectionRange($0, prevNumRange).length > 0 }) { break }

            // Never pull an identifier/reference number ("invoice 123", "order 45") into a price list.
            let beforeNum = prefixNS.substring(to: prevNumRange.location)
                .lowercased()
                .split { !($0.isLetter || $0 == "#") }
                .map(String.init)
            if let prevWord = beforeNum.last, nonMonetaryIdentifierWords.contains(prevWord) {
                break
            }

            let isNeg = prevMatch.range(at: 1).location != NSNotFound
            let rawNum = prefixNS.substring(with: prevNumRange)
            let rawMag = prefixNS.substring(with: prevMatch.range(at: 3))
            let val = applySubunitScale(parseDecimalAmount(rawNum, magnitude: rawMag, isNegative: isNeg), kind: kind)
            let maskSpan = prevMatch.range(at: 1).location != NSNotFound
                ? NSUnionRange(prevMatch.range(at: 1), NSUnionRange(prevNumRange, prevMatch.range(at: 3)))
                : NSUnionRange(prevNumRange, prevMatch.range(at: 3))

            consumed.append(prevNumRange)
            mentions.append(CurrencyMention(
                kind: kind,
                value: val,
                rawNumber: rawNum,
                hasQuantity: true,
                isSingularArticle: false,
                isStrict: isStrict,
                isRangeSecondary: true,
                range: prevNumRange,
                maskRange: maskSpan
            ))
            cursor = maskSpan.location
        }
    }

    // MARK: - Spelled Number Parsing

    private struct SpelledNumberResult {
        let hasQuantity: Bool
        let isSingularArticle: Bool
        let values: [Decimal]
        let spanStart: Int
    }

    private static func extractSpelledNumberBefore(location: Int, in nsText: NSString) -> SpelledNumberResult {
        guard location > 0 else { return SpelledNumberResult(hasQuantity: false, isSingularArticle: false, values: [], spanStart: location) }
        let prefix = nsText.substring(to: location)
        let clauseStartIdx = prefix.lastIndex(where: { ".!?\n;:(".contains($0) })
            .map { prefix.index(after: $0) } ?? prefix.startIndex
        let clauseOffset = (String(prefix[..<clauseStartIdx]) as NSString).length
        let clause = String(prefix[clauseStartIdx...])
        let clauseNS = clause as NSString

        let tokenMatches = spelledTokenRegex.matches(in: clause, range: NSRange(location: 0, length: clauseNS.length))
        guard !tokenMatches.isEmpty else {
            return SpelledNumberResult(hasQuantity: false, isSingularArticle: false, values: [], spanStart: location)
        }

        // Verify only whitespace/hyphens separate the last token from the currency word.
        let lastMatchEnd = NSMaxRange(tokenMatches[tokenMatches.count - 1].range)
        let trailingGap = clauseNS.substring(from: lastMatchEnd)
        guard trailingGap.allSatisfy({ $0.isWhitespace || $0 == "-" || $0 == "–" || $0 == "—" }) else {
            return SpelledNumberResult(hasQuantity: false, isSingularArticle: false, values: [], spanStart: location)
        }

        let tokens = tokenMatches.map { clauseNS.substring(with: $0.range).lowercased() }
        let lastToken = tokens[tokens.count - 1]

        if vagueQuantityWords.contains(lastToken) {
            let start = clauseOffset + tokenMatches[tokens.count - 1].range.location
            return SpelledNumberResult(hasQuantity: true, isSingularArticle: false, values: [], spanStart: start)
        }
        guard isSpelledNumberWord(lastToken) || singularArticleWords.contains(lastToken) else {
            return SpelledNumberResult(hasQuantity: false, isSingularArticle: false, values: [], spanStart: location)
        }

        var groups: [[String]] = []
        var idx = tokens.count - 1
        var earliestTokenIdx = idx
        while idx >= 0 {
            var group: [String] = []
            while idx >= 0, isSpelledNumberWord(tokens[idx]) || singularArticleWords.contains(tokens[idx]) || tokens[idx] == "minus" || tokens[idx] == "negative" || tokens[idx] == "point" || tokens[idx] == "komma" {
                group.insert(tokens[idx], at: 0)
                earliestTokenIdx = idx
                idx -= 1
            }
            if group.isEmpty { break }
            // Compound cardinal like "two hundred and fifty" -> merge into one value
            // unless preceded by "between" (e.g. "between one hundred and fifty").
            while idx >= 1,
                  tokens[idx] == "and",
                  scaleCardinalValues[tokens[idx - 1]] != nil,
                  let rightVal = parseSpelledCardinal(group),
                  rightVal < Decimal(scaleCardinalValues[tokens[idx - 1]] ?? 0),
                  !tokens[0..<idx].contains("between") {
                idx -= 1
                while idx >= 0, isSpelledNumberWord(tokens[idx]) || singularArticleWords.contains(tokens[idx]) || tokens[idx] == "minus" || tokens[idx] == "negative" {
                    group.insert(tokens[idx], at: 0)
                    earliestTokenIdx = idx
                    idx -= 1
                }
            }
            groups.insert(group, at: 0)
            guard idx >= 1, rangeConnectors.contains(tokens[idx]),
                  isSpelledNumberWord(tokens[idx - 1]) || singularArticleWords.contains(tokens[idx - 1]),
                  groups.count < 4 else { break }
            idx -= 1
        }

        let parsedValues = groups.compactMap(parseSpelledCardinal)
        let spanStart = clauseOffset + tokenMatches[earliestTokenIdx].range.location
        if parsedValues.isEmpty {
            return SpelledNumberResult(hasQuantity: false, isSingularArticle: false, values: [], spanStart: location)
        }
        let isSingular = groups.count == 1 && groups[0].count == 1 && singularArticleWords.contains(groups[0][0])
        return SpelledNumberResult(hasQuantity: true, isSingularArticle: isSingular, values: parsedValues, spanStart: spanStart)
    }

    private static let spelledTokenRegex = compileRegex(#"[\p{L}\p{N}']+"#)

    private static func isSpelledNumberWord(_ word: String) -> Bool {
        smallCardinalValues[word] != nil || scaleCardinalValues[word] != nil || word == "half" || word == "quarter"
    }

    private static func parseSpelledCardinal(_ rawTokens: [String]) -> Decimal? {
        var tokens = rawTokens
        var negative = false
        if let first = tokens.first, first == "minus" || first == "negative" {
            negative = true
            tokens.removeFirst()
        }
        guard !tokens.isEmpty else { return nil }
        if tokens.count == 1, singularArticleWords.contains(tokens[0]) {
            return negative ? Decimal(-1) : Decimal(1)
        }

        // Handle spoken decimals ("two point five million", "three point two five").
        if let pointIdx = tokens.firstIndex(where: { $0 == "point" || $0 == "komma" }),
           pointIdx + 1 < tokens.count {
            let intTokens = Array(tokens[..<pointIdx])
            let intVal: Decimal
            if intTokens.isEmpty {
                intVal = 0
            } else if let parsedInt = parseSpelledCardinal(intTokens) {
                intVal = parsedInt
            } else {
                return nil
            }
            var fracTokens = Array(tokens[(pointIdx + 1)...])
            var trailingScale: Decimal = 1
            while let last = fracTokens.last, let scale = scaleCardinalValues[last] {
                trailingScale *= Decimal(scale)
                fracTokens.removeLast()
            }
            guard !fracTokens.isEmpty else { return nil }
            var fracDigits = ""
            for token in fracTokens {
                guard let small = smallCardinalValues[token] else { return nil }
                fracDigits += String(small)
            }
            guard let decimalPart = Decimal(string: "0." + fracDigits, locale: Locale(identifier: "en_US_POSIX")) else {
                return nil
            }
            let combined = (intVal + decimalPart) * trailingScale
            return negative ? -combined : combined
        }

        var total: Decimal = 0
        var current: Decimal = 0
        var sawValue = false

        for token in tokens {
            if singularArticleWords.contains(token) {
                if current == 0 { current = 1 }
                sawValue = true
            } else if token == "half" {
                current = Decimal(string: "0.5") ?? 0
                sawValue = true
            } else if token == "quarter" {
                current = Decimal(string: "0.25") ?? 0
                sawValue = true
            } else if let small = smallCardinalValues[token] {
                current += Decimal(small)
                sawValue = true
            } else if let scale = scaleCardinalValues[token] {
                let factor = Decimal(scale)
                let base = current == 0 ? Decimal(1) : current
                if scale == 100 {
                    current = base * factor
                } else {
                    total += base * factor
                    current = 0
                }
                sawValue = true
            }
        }
        guard sawValue else { return nil }
        let result = total + current
        return negative ? -result : result
    }

    // MARK: - Context Disambiguation (Pounds & Tech ISO Codes)

    private enum PoundClassification {
        case weight
        case strictCurrency
        case ambiguousCurrency
    }

    private static func isPoundWeightWord(_ token: String) -> Bool {
        let lower = token.lowercased()
        return lower == "pound" || lower == "pounds" || lower == "pfund"
    }

    private static func classifyPoundContext(at range: NSRange, in text: String, counterpart: String) -> PoundClassification {
        let localWords = localSubclauseWords(around: range, in: text)
        let hasWeightCue = !localWords.isDisjoint(with: weightContextWords)
        let hasMoneyCue = !localWords.isDisjoint(with: moneyContextWords)
        if hasWeightCue && !hasMoneyCue { return .weight }
        if hasMoneyCue && !hasWeightCue { return .strictCurrency }
        if hasWeightCue && hasMoneyCue {
            // Disambiguate within the same subclause by preferring the word closest to "pounds".
            return nearestPoundCue(around: range, in: text)
        }
        let counterNS = counterpart as NSString
        if lbUnitRegex.firstMatch(in: counterpart, range: NSRange(location: 0, length: counterNS.length)) != nil {
            return .ambiguousCurrency
        }
        return .strictCurrency
    }

    private static func isAmbiguousTechVersion(
        code: String,
        number: String,
        matchRange: NSRange,
        in text: String,
        counterpart: String
    ) -> Bool {
        guard techAmbiguousISOCodes.contains(code) else { return false }
        let escapedCode = NSRegularExpression.escapedPattern(for: code)
        let escapedNum = NSRegularExpression.escapedPattern(for: number)
        let versionPattern = #"(?i)\b"# + escapedCode + #"\s+(?:version|v\.?)\s*"# + escapedNum + #"\b"#
        if counterpart.range(of: versionPattern, options: .regularExpression) != nil {
            return true
        }
        // Only suppress on local version cues (not generic words like "upgrade"/"server",
        // which also occur with real prices like "The upgrade is CAD 500 for the server").
        let localWords = localSubclauseWords(around: matchRange, in: text)
        if !localWords.isDisjoint(with: explicitVersionWords) && localWords.isDisjoint(with: moneyContextWords) {
            return true
        }
        return false
    }

    private static func localSubclauseWords(around range: NSRange, in text: String) -> Set<String> {
        let nsText = text as NSString
        let prefix = nsText.substring(to: max(0, min(range.location, nsText.length)))
        let suffixStart = max(0, min(NSMaxRange(range), nsText.length))
        let suffix = nsText.substring(from: suffixStart)
        let leftStart = prefix.lastIndex(where: { ".!?\n;,".contains($0) }).map { prefix.index(after: $0) } ?? prefix.startIndex
        let rightEnd = suffix.firstIndex(where: { ".!?\n;,".contains($0) }) ?? suffix.endIndex
        let leftWords = String(prefix[leftStart...]).lowercased().split { !$0.isLetter }.map(String.init)
        let rightWords = String(suffix[..<rightEnd]).lowercased().split { !$0.isLetter }.map(String.init)
        let trimmedLeft: ArraySlice<String>
        if let conjIdx = leftWords.lastIndex(where: { subclauseConjunctions.contains($0) }) {
            trimmedLeft = leftWords[(conjIdx + 1)...]
        } else {
            trimmedLeft = leftWords[...]
        }
        let trimmedRight: ArraySlice<String>
        if let conjIdx = rightWords.firstIndex(where: { subclauseConjunctions.contains($0) }) {
            trimmedRight = rightWords[..<conjIdx]
        } else {
            trimmedRight = rightWords[...]
        }
        return Set(trimmedLeft).union(trimmedRight)
    }

    private static func nearestPoundCue(around range: NSRange, in text: String) -> PoundClassification {
        let nsText = text as NSString
        let prefix = nsText.substring(to: max(0, min(range.location, nsText.length)))
        let suffix = nsText.substring(from: max(0, min(NSMaxRange(range), nsText.length)))
        let leftWords = Array(prefix.lowercased().split { !$0.isLetter }.map(String.init).suffix(4).reversed())
        let rightWords = Array(suffix.lowercased().split { !$0.isLetter }.map(String.init).prefix(4))
        for distance in 0..<4 {
            if distance < leftWords.count {
                if weightContextWords.contains(leftWords[distance]) { return .weight }
                if moneyContextWords.contains(leftWords[distance]) { return .strictCurrency }
            }
            if distance < rightWords.count {
                if weightContextWords.contains(rightWords[distance]) { return .weight }
                if moneyContextWords.contains(rightWords[distance]) { return .strictCurrency }
            }
        }
        return .strictCurrency
    }

    // MARK: - Numeric Parsing Helpers

    private static func isNegativeMatch(
        leadingSignRange: NSRange,
        innerSignRange: NSRange,
        matchLocation: Int,
        in nsText: NSString
    ) -> Bool {
        if leadingSignRange.location != NSNotFound || innerSignRange.location != NSNotFound {
            return true
        }
        guard matchLocation > 0 else { return false }
        let prefix = nsText.substring(to: matchLocation).lowercased()
        return prefix.range(of: #"\b(?:minus|negative)[ \u00A0]+$"#, options: .regularExpression) != nil
    }

    private static func parseDecimalAmount(_ raw: String, magnitude: String, isNegative: Bool) -> Decimal? {
        let normalized = normalizeCurrencyAmount(raw)
        guard var decimal = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }
        let magKey = magnitude.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let factor = magnitudeMultipliers[magKey] {
            decimal *= Decimal(factor)
        }
        return isNegative ? -decimal : decimal
    }

    private static func applySubunitScale(_ value: Decimal?, kind: CurrencyKind) -> Decimal? {
        guard let value else { return nil }
        if kind == .centSubunit || kind == .pennySubunit {
            return value * (Decimal(string: "0.01", locale: Locale(identifier: "en_US_POSIX")) ?? 0)
        }
        return value
    }

    private static func resolveTrailingQualifier(
        baseSymbol: String,
        baseUnit: CurrencyUnit,
        qualifier: String
    ) -> CurrencyUnit? {
        guard let (qKind, _) = parseCurrencyToken(qualifier), case let .unit(qUnit) = qKind else { return nil }
        if qUnit == baseUnit { return baseUnit }
        if baseSymbol == "$" && dollarQualifiedUnits.contains(qUnit) { return qUnit }
        if (baseSymbol == "¥" || baseSymbol == "￥") && (qUnit == .jpy || qUnit == .cny) { return qUnit }
        return nil
    }

    private static func parseCurrencyToken(_ token: String) -> (CurrencyKind, Bool)? {
        if let exact = exactCurrencyTokens[token] { return exact }
        let normalized = token.lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return wordCurrencyTokens[normalized]
    }

    private static func normalizeCurrencyAmount(_ raw: String) -> String {
        let value = raw.hasPrefix(".") ? "0" + raw : raw
        if value.range(of: #"^[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil {
            return value.replacingOccurrences(of: ",", with: "")
        }
        // Only treat dots as European thousands separators when the integer part
        // starts with 1-9 AND either has a trailing comma decimal ("1.500,50")
        // or two+ dot groups ("1.000.000"), so "$0.125" never becomes "$125".
        if value.range(of: #"^[1-9][0-9]{0,2}(?:\.[0-9]{3})+,[0-9]+$"#, options: .regularExpression) != nil
            || value.range(of: #"^[1-9][0-9]{0,2}(?:\.[0-9]{3}){2,}$"#, options: .regularExpression) != nil {
            return value.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
        }
        if value.range(of: #"^[0-9]{1,3}(?:[ \u00A0][0-9]{3})+(?:[.,][0-9]+)?$"#, options: .regularExpression) != nil {
            return value.replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\u{00A0}", with: "")
                .replacingOccurrences(of: ",", with: ".")
        }
        return value.replacingOccurrences(of: ",", with: ".")
    }

    private static func compileRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid currency guard regex: \(error)")
        }
    }

    // MARK: - Lookup Tables

    private static let prefixSymbolUnits: [String: CurrencyUnit] = [
        "$": .usd, "US$": .usd, "CA$": .cad, "C$": .cad, "AU$": .aud, "A$": .aud,
        "NZ$": .nzd, "HK$": .hkd, "SG$": .sgd, "S$": .sgd, "MX$": .mxn, "R$": .brl,
        "€": .eur, "£": .gbp, "JP¥": .jpy, "CN¥": .cny, "¥": .yenOrYuan, "￥": .yenOrYuan,
        "₹": .inr, "₩": .krw, "₪": .ils, "₺": .tryLira, "₽": .rub, "₴": .uah, "฿": .thb, "₱": .php,
    ]

    private static let exactCurrencyTokens: [String: (CurrencyKind, Bool)] = [
        "$": (.unit(.usd), true),
        "€": (.unit(.eur), true), "£": (.unit(.gbp), true), "¥": (.unit(.yenOrYuan), true),
        "￥": (.unit(.yenOrYuan), true), "₹": (.unit(.inr), true), "₩": (.unit(.krw), true),
        "₪": (.unit(.ils), true), "₺": (.unit(.tryLira), true), "₽": (.unit(.rub), true),
        "₴": (.unit(.uah), true), "฿": (.unit(.thb), true), "₱": (.unit(.php), true),
        "zł": (.unit(.pln), true), "Kč": (.unit(.czk), true),
        "USD": (.unit(.usd), true), "EUR": (.unit(.eur), true), "GBP": (.unit(.gbp), true),
        "CHF": (.unit(.chf), true), "CAD": (.unit(.cad), true), "AUD": (.unit(.aud), true),
        "NZD": (.unit(.nzd), true), "HKD": (.unit(.hkd), true), "SGD": (.unit(.sgd), true),
        "JPY": (.unit(.jpy), true), "CNY": (.unit(.cny), true), "RMB": (.unit(.cny), true),
        "INR": (.unit(.inr), true), "KRW": (.unit(.krw), true), "PLN": (.unit(.pln), true),
        "SEK": (.unit(.sek), true), "NOK": (.unit(.nok), true), "DKK": (.unit(.dkk), true),
        "CZK": (.unit(.czk), true), "BRL": (.unit(.brl), true), "MXN": (.unit(.mxn), true),
        "ZAR": (.unit(.zar), true), "AED": (.unit(.aed), true), "SAR": (.unit(.sar), true),
        "ILS": (.unit(.ils), true), "TRY": (.unit(.tryLira), true), "RUB": (.unit(.rub), true),
        "UAH": (.unit(.uah), true), "THB": (.unit(.thb), true), "PHP": (.unit(.php), true),
    ]

    private static let wordCurrencyTokens: [String: (CurrencyKind, Bool)] = [
        "dollar": (.unit(.usd), true), "dollars": (.unit(.usd), true),
        "us dollar": (.unit(.usd), true), "us dollars": (.unit(.usd), true),
        "u.s. dollar": (.unit(.usd), true), "u.s. dollars": (.unit(.usd), true),
        "united states dollar": (.unit(.usd), true), "united states dollars": (.unit(.usd), true),
        "american dollar": (.unit(.usd), true), "american dollars": (.unit(.usd), true),
        "buck": (.unit(.usd), true), "bucks": (.unit(.usd), true),
        "canadian dollar": (.unit(.cad), true), "canadian dollars": (.unit(.cad), true),
        "australian dollar": (.unit(.aud), true), "australian dollars": (.unit(.aud), true),
        "new zealand dollar": (.unit(.nzd), true), "new zealand dollars": (.unit(.nzd), true),
        "hong kong dollar": (.unit(.hkd), true), "hong kong dollars": (.unit(.hkd), true),
        "singapore dollar": (.unit(.sgd), true), "singapore dollars": (.unit(.sgd), true),
        "euro": (.unit(.eur), true), "euros": (.unit(.eur), true),
        "british pound": (.unit(.gbp), true), "british pounds": (.unit(.gbp), true),
        "british pound sterling": (.unit(.gbp), true), "british pounds sterling": (.unit(.gbp), true),
        "pound sterling": (.unit(.gbp), true), "pounds sterling": (.unit(.gbp), true),
        "quid": (.unit(.gbp), true),
        "pound": (.unit(.gbp), false), "pounds": (.unit(.gbp), false), "pfund": (.unit(.gbp), false),
        "swiss franc": (.unit(.chf), true), "swiss francs": (.unit(.chf), true),
        "schweizer franken": (.unit(.chf), true), "franc": (.unit(.chf), true),
        "francs": (.unit(.chf), true), "franken": (.unit(.chf), true),
        "yen": (.unit(.jpy), true), "yuan": (.unit(.cny), true), "renminbi": (.unit(.cny), true),
        "rupee": (.unit(.inr), true), "rupees": (.unit(.inr), true),
        "zloty": (.unit(.pln), true), "złoty": (.unit(.pln), true),
        "mexican peso": (.unit(.mxn), true), "mexican pesos": (.unit(.mxn), true),
        "philippine peso": (.unit(.php), true), "philippine pesos": (.unit(.php), true),
        "turkish lira": (.unit(.tryLira), true), "turkish liras": (.unit(.tryLira), true),
        "shekel": (.unit(.ils), true), "shekels": (.unit(.ils), true),
        "dirham": (.unit(.aed), true), "dirhams": (.unit(.aed), true),
        "riyal": (.unit(.sar), true), "riyals": (.unit(.sar), true),
        "ruble": (.unit(.rub), true), "rubles": (.unit(.rub), true),
        "rouble": (.unit(.rub), true), "roubles": (.unit(.rub), true),
        "baht": (.unit(.thb), true),
        "krona": (.unit(.sek), true), "kronor": (.unit(.sek), true),
        "krone": (.unit(.nokOrDkk), false), "kroner": (.unit(.nokOrDkk), false),
        "cent": (.centSubunit, false), "cents": (.centSubunit, false),
        "penny": (.pennySubunit, false), "pennies": (.pennySubunit, false), "pence": (.pennySubunit, false),
    ]

    private static let magnitudeMultipliers: [String: Int64] = [
        "k": 1_000, "thousand": 1_000, "tausend": 1_000, "grand": 1_000,
        "hundred": 100, "hundert": 100,
        "m": 1_000_000, "mm": 1_000_000, "mn": 1_000_000, "million": 1_000_000, "millionen": 1_000_000,
        "b": 1_000_000_000, "bn": 1_000_000_000, "billion": 1_000_000_000,
        "milliarde": 1_000_000_000, "milliarden": 1_000_000_000,
        "trillion": 1_000_000_000_000,
    ]

    private static let smallCardinalValues: [String: Int64] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90, "dozen": 12, "couple": 2,
        "zwei": 2, "drei": 3, "vier": 4, "fünf": 5, "sechs": 6, "sieben": 7, "acht": 8, "neun": 9,
        "zehn": 10, "elf": 11, "zwölf": 12, "zwanzig": 20, "dreißig": 30, "vierzig": 40, "fünfzig": 50,
        "sechzig": 60, "siebzig": 70, "achtzig": 80, "neunzig": 90,
    ]

    private static let scaleCardinalValues: [String: Int64] = [
        "hundred": 100, "hundert": 100,
        "thousand": 1_000, "tausend": 1_000, "grand": 1_000,
        "million": 1_000_000, "millionen": 1_000_000,
        "billion": 1_000_000_000, "milliarde": 1_000_000_000, "milliarden": 1_000_000_000,
        "trillion": 1_000_000_000_000,
    ]

    private static let numberRequiredWords: Set<String> = [
        "pound", "pounds", "pfund", "buck", "bucks", "franc", "francs", "franken",
    ]

    private static let dollarQualifiedUnits: Set<CurrencyUnit> = [
        .usd, .cad, .aud, .nzd, .hkd, .sgd, .mxn,
    ]

    private static let rangeConnectors: Set<String> = ["to", "or", "and"]
    private static let vagueQuantityWords: Set<String> = ["few", "several"]
    private static let singularArticleWords: Set<String> = ["a", "an", "ein", "eine", "einen", "einem"]

    private static let techAmbiguousISOCodes: Set<String> = ["PHP", "CAD", "SGD", "TRY", "SAR", "ZAR"]

    private static let explicitVersionWords: Set<String> = ["version", "v", "release", "runtime", "compiler"]

    private static let subclauseConjunctions: Set<String> = ["and", "but", "while", "whereas", "which", "that", "because", "although", "though"]

    private static let nonMonetaryIdentifierWords: Set<String> = [
        "invoice", "order", "number", "no", "num", "id", "ticket", "item", "step",
        "page", "room", "box", "part", "track", "line", "case", "ref", "reference",
        "po", "receipt", "account", "contract", "unit", "batch", "lot", "#",
    ]

    private static let weightContextWords: Set<String> = [
        "weigh", "weighs", "weighed", "weighing", "weight", "heavy", "heavier", "heaviest",
        "light", "lighter", "mass", "lift", "lifted", "lifting", "bench", "squat", "deadlift",
        "carry", "carrying", "package", "parcel", "luggage", "baggage", "suitcase", "cargo",
        "freight", "lbs", "lb", "kg", "kilo", "kilos", "kilogram", "kilograms", "ounce", "ounces",
        "oz", "gram", "grams", "stone", "ton", "tons", "lost", "gained", "shed", "muscle", "body",
        "flour", "sugar", "rice", "meat", "chicken", "beef", "apples", "potatoes", "coffee",
        "wiegt", "gewicht", "mehl", "zucker",
    ]

    private static let moneyContextWords: Set<String> = [
        "cost", "costs", "costing", "charge", "charges", "charged", "charging", "pay", "pays",
        "paid", "paying", "payment", "payments", "price", "priced", "pricing", "fee", "fees",
        "rate", "rates", "budget", "invoice", "bill", "billed", "quote", "quoted", "salary",
        "wage", "rent", "deposit", "refund", "tip", "fine", "tax", "spend", "spent", "spending",
        "save", "saved", "saving", "worth", "owe", "owes", "owed", "earn", "earns", "earned",
        "profit", "revenue", "sales", "cheap", "expensive", "afford", "buy", "bought", "sell",
        "sold", "discount", "total", "per", "contractor", "client", "vendor",
        "kostet", "kosten", "zahlen", "bezahlen", "preis", "gebühr",
    ]
}
