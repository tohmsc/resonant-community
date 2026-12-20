import Foundation

extension CleanupFactGuard {
    private enum ConditionalSense: Equatable {
        case positive
        case when
        case after
        case before
        case negative
        case until
    }

    private enum CueScan {
        case none
        case skip(Int)
        case cue(Int, ConditionalSense, Bool, Bool)
    }

    private struct ConditionalClause {
        let sentenceIndex: Int
        let sense: ConditionalSense
        let isRestrictive: Bool
        let isCandidateOnlyCue: Bool
        let cueToken: String
        let precededByDisjunction: Bool
        let precededByConjunction: Bool
        let actionSubstantive: [String]
        let actionRawTokens: [String]
        let condSubstantive: [String]
        let condRawTokens: [String]
        let coordinatedCondGroups: [[String]]
        let otherInSentence: [String]
        let usedRestrictiveFallback: Bool
    }

    private static func normalizedParticipantPronoun(_ tok: String) -> String? {
        switch tok {
        case "i", "i'm", "i'll", "i've", "i'd":
            return "i"
        case "we", "we're", "we'll", "we've", "we'd":
            return "we"
        case "you", "you're", "you'll", "you've", "you'd":
            return "you"
        case "he", "he's", "he'll", "he'd":
            return "he"
        case "she", "she's", "she'll", "she'd":
            return "she"
        case "they", "they're", "they'll", "they've", "they'd":
            return "they"
        default:
            return conditionalParticipantPronouns.contains(tok) ? tok : nil
        }
    }

    private static func swapsConditionalConjunction(
        rawClause: ConditionalClause,
        candClause: ConditionalClause
    ) -> Bool {
        let rawHasAnd = rawClause.condRawTokens.contains("and")
        let rawHasOr = rawClause.condRawTokens.contains("or")
        let candHasAnd = candClause.condRawTokens.contains("and")
        let candHasOr = candClause.condRawTokens.contains("or")
        if rawClause.actionSubstantive.isEmpty {
            if !rawHasOr && candHasOr {
                return true
            }
            if rawHasOr && !rawHasAnd && candHasAnd && !candHasOr {
                return true
            }
            if rawHasAnd && rawHasOr {
                if candHasOr && !candHasAnd && !actionTokensContainInterior(candClause.actionRawTokens, word: "and") {
                    return true
                }
                if candHasAnd && !candHasOr && !actionTokensContainInterior(candClause.actionRawTokens, word: "or") {
                    return true
                }
            }
            return false
        }
        return (!rawHasOr && candHasOr)
            || (rawHasAnd && !candHasAnd && candHasOr)
            || (rawHasOr && !candHasOr && candHasAnd)
    }

    private static func containsThirdPersonPronoun(_ tokens: [String]) -> Bool {
        for tok in tokens {
            guard let normalized = normalizedParticipantPronoun(tok) else {
                continue
            }
            if conditionalThirdPersonPronouns.contains(normalized) {
                return true
            }
        }
        return false
    }

    private static func actionSubjectPronouns(in tokens: [String]) -> [String] {
        var subjects: [String] = []
        for (idx, tok) in tokens.enumerated() {
            guard let normalized = normalizedParticipantPronoun(tok),
                  conditionalPersonalSubjectPronouns.contains(normalized) else {
                continue
            }
            if tok == "you" {
                let precededByObjectTrigger = idx > 0
                    && isConditionalObjectTrigger(tokens[idx - 1])
                let atObjectListBoundary = idx + 1 == tokens.count
                    || conditionalObjectListFollowers.contains(tokens[idx + 1])
                    || (idx + 2 == tokens.count
                        && conditionalObjectListTrailingAdverbs.contains(tokens[idx + 1]))
                let inCoordinatedObjectList = idx >= 3
                    && (tokens[idx - 1] == "and" || tokens[idx - 1] == "or")
                    && (3...4).contains(where: { offset in
                        idx >= offset && isConditionalObjectTrigger(tokens[idx - offset])
                    })
                    && atObjectListBoundary
                if precededByObjectTrigger || inCoordinatedObjectList {
                    continue
                }
            }
            subjects.append(normalized)
        }
        return subjects
    }

    private static func actionTokensForSubjectPreservation(
        rawActionTokens: [String],
        candActionTokens: [String]
    ) -> ArraySlice<String> {
        let whWords: Set<String> = ["how", "what", "where", "when", "why", "who"]
        if rawActionTokens.count >= 4,
           rawActionTokens[0] == "do",
           rawActionTokens[1] == "you",
           rawActionTokens[2] == "know",
           whWords.contains(rawActionTokens[3]),
           candActionTokens.first == rawActionTokens[3] {
            return rawActionTokens[3...]
        }
        if rawActionTokens.count >= 5,
           ["can", "could", "would", "will"].contains(rawActionTokens[0]),
           rawActionTokens[1] == "you",
           rawActionTokens[2] == "tell" {
            let whIdx = rawActionTokens[3] == "me" ? 4 : 3
            if whIdx < rawActionTokens.count,
               whWords.contains(rawActionTokens[whIdx]),
               candActionTokens.first == rawActionTokens[whIdx] {
                return rawActionTokens[whIdx...]
            }
        }
        var idx = 0
        let leadFillers: Set<String> = ["um", "uh", "erm", "uhh", "umm", "hmm", "so", "hey", "well", "okay"]
        while idx < rawActionTokens.count, leadFillers.contains(rawActionTokens[idx]) {
            idx += 1
        }
        if idx + 2 < rawActionTokens.count,
           rawActionTokens[idx] == "i",
           rawActionTokens[idx + 1] == "mean",
           candActionTokens.first == rawActionTokens[idx + 2] {
            return rawActionTokens[(idx + 2)...]
        }
        if idx < rawActionTokens.count,
           rawActionTokens[idx] == "i" || rawActionTokens[idx] == "i'm" {
            idx += 1
            while idx < rawActionTokens.count,
                  rawActionTokens[idx] == "just"
                    || rawActionTokens[idx] == "really"
                    || rawActionTokens[idx] == "quickly" {
                idx += 1
            }
            if idx < rawActionTokens.count,
               ["wanted", "want", "going", "gonna"].contains(rawActionTokens[idx]),
               let thatIdx = rawActionTokens[(idx + 1)...].firstIndex(of: "that"),
               thatIdx + 1 < rawActionTokens.count,
               !actionSubjectPronouns(in: Array(rawActionTokens[(thatIdx + 1)...])).isEmpty,
               candActionTokens.first != "i",
               candActionTokens.first != "i'm" {
                return rawActionTokens[(thatIdx + 1)...]
            }
        }
        return rawActionTokens[...]
    }

    private static func allowsLeadingFirstPersonRestoration(
        rawClause: ConditionalClause,
        candClause: ConditionalClause
    ) -> Bool {
        guard !rawClause.isRestrictive,
              let rawFirst = rawClause.actionRawTokens.first,
              conditionalDiaryDropVerbs.contains(rawFirst),
              candClause.actionRawTokens.count >= 2,
              normalizedParticipantPronoun(candClause.actionRawTokens[0]) == "i",
              candClause.actionRawTokens[1] == rawFirst else {
            return false
        }
        return true
    }

    private static func hasUnauthorizedAddedParticipantPronoun(
        allowedRawPronouns: [String],
        candRawTokens: [String],
        allowRepeatedNounThirdPerson: Bool = false
    ) -> Bool {
        for (idx, tok) in candRawTokens.enumerated() {
            guard let normalized = normalizedParticipantPronoun(tok),
                  !allowedRawPronouns.contains(normalized) else {
                continue
            }
            if allowRepeatedNounThirdPerson && conditionalThirdPersonPronouns.contains(normalized) {
                continue
            }
            if tok != "you" {
                return true
            }
            let precededByObjectVerb = idx > 0
                && conditionalObjectPronounVerbs.contains(candRawTokens[idx - 1])
            let followedByCoordinator = idx + 1 < candRawTokens.count
                && conditionalParticipantCoordinators.contains(candRawTokens[idx + 1])
            if !precededByObjectVerb || followedByCoordinator {
                return true
            }
        }
        return false
    }

    private static func isConditionalNumericToken(_ tok: String) -> Bool {
        tok.utf8.contains { $0 >= 48 && $0 <= 57 }
    }

    private static func canonicalConditionalNumericToken(_ tok: String) -> String? {
        if isConditionalNumericToken(tok) {
            return tok
        }
        return conditionalSpokenNumberValues[tok]
    }

    private static func isConditionalUnitToken(_ tok: String) -> Bool {
        tok == "usd" || tok == "eur" || tok == "gbp" || tok == "percent"
    }

    private static func conditionalThresholdDirection(
        in tokens: [String],
        unitStart: Int,
        unitEnd: Int
    ) -> String? {
        if unitStart >= 3 {
            switch (tokens[unitStart - 3], tokens[unitStart - 2], tokens[unitStart - 1]) {
            case ("no", "more", "than"),
                ("not", "more", "than"),
                ("not", "greater", "than"),
                ("not", "higher", "than"),
                ("not", "larger", "than"),
                ("not", "bigger", "than"):
                return "le"
            case ("no", "less", "than"),
                ("not", "less", "than"),
                ("no", "fewer", "than"),
                ("not", "fewer", "than"),
                ("not", "lower", "than"),
                ("not", "smaller", "than"):
                return "ge"
            case ("in", "excess", "of"):
                return "gt"
            default:
                break
            }
        }
        if unitStart >= 2 {
            switch (tokens[unitStart - 2], tokens[unitStart - 1]) {
            case ("not", "above"),
                ("not", "over"),
                ("not", "exceeding"),
                ("at", "most"),
                ("up", "to"),
                ("capped", "at"),
                ("maximum", "of"),
                ("max", "of"):
                return "le"
            case ("not", "below"),
                ("not", "under"),
                ("at", "least"),
                ("minimum", "of"),
                ("min", "of"):
                return "ge"
            case ("more", "than"),
                ("greater", "than"),
                ("higher", "than"),
                ("larger", "than"),
                ("bigger", "than"),
                ("upwards", "of"):
                return "gt"
            case ("less", "than"),
                ("fewer", "than"),
                ("lower", "than"),
                ("smaller", "than"),
                ("short", "of"):
                return "lt"
            default:
                break
            }
        }
        if unitStart >= 1 {
            switch tokens[unitStart - 1] {
            case "gt", "above", "over", "exceed", "exceeds", "exceeded", "exceeding", "beyond":
                return "gt"
            case "lt", "below", "under", "beneath", "underneath":
                return "lt"
            case "ge", "minimum", "min":
                return "ge"
            case "le", "maximum", "max":
                return "le"
            default:
                break
            }
        }
        let suffixStarts: [Int]
        if unitEnd < tokens.count {
            let nextTok = tokens[unitEnd]
            let isSkippableNoun = !isConditionalNumericLexeme(nextTok)
                && nextTok != "and"
                && nextTok != "or"
                && !conditionalCueStartWords.contains(nextTok)
            suffixStarts = isSkippableNoun ? [unitEnd, unitEnd + 1] : [unitEnd]
        } else {
            suffixStarts = []
        }
        for sIdx in suffixStarts where sIdx + 1 < tokens.count {
            switch (tokens[sIdx], tokens[sIdx + 1]) {
            case ("or", "more"), ("or", "higher"), ("or", "greater"), ("or", "above"), ("and", "above"), ("and", "up"):
                return "ge"
            case ("or", "less"), ("or", "fewer"), ("or", "lower"), ("or", "below"), ("and", "below"), ("and", "under"):
                return "le"
            default:
                break
            }
        }
        return nil
    }

    private static func extractConditionalNumericValues(from tokens: [String]) -> [String] {
        var values: [String] = []
        var idx = 0
        var lastClaimedUnitIdx = -1
        while idx < tokens.count {
            let tok = tokens[idx]
            let numStart = idx
            var numEnd = idx
            var valStr: String?
            if isConditionalNumericToken(tok) {
                valStr = tok
                numEnd = idx + 1
            } else if tok == "one",
                      idx > 0,
                      conditionalPronominalOnePreceders.contains(tokens[idx - 1]) {
                idx += 1
                continue
            } else if let unitVal = conditionalSpokenIntValues[tok] {
                var total = 0
                var current = unitVal
                var consumed = 1
                while idx + consumed < tokens.count {
                    let next = tokens[idx + consumed]
                    if next == "hundred", current > 0 && current < 100 {
                        current *= 100
                        consumed += 1
                    } else if next == "thousand", current > 0 && current < 1000 {
                        total += current * 1000
                        current = 0
                        consumed += 1
                    } else if next == "and",
                              current >= 100,
                              idx + consumed + 1 < tokens.count,
                              let afterAnd = conditionalSpokenIntValues[tokens[idx + consumed + 1]],
                              afterAnd < 100 {
                        current += afterAnd
                        consumed += 2
                    } else if let nextVal = conditionalSpokenIntValues[next] {
                        let mergesTensUnit = current % 100 >= 20 && current % 10 == 0 && nextVal > 0 && nextVal < 10
                        let mergesAfterScale = (current >= 100 && current % 100 == 0 && nextVal < 100)
                            || (total > 0 && current == 0 && nextVal < 1000)
                        if mergesTensUnit || mergesAfterScale {
                            current += nextVal
                            consumed += 1
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }
                valStr = String(total + current)
                numEnd = idx + consumed
            }
            guard let resolvedVal = valStr else {
                idx += 1
                continue
            }
            var unitStart = numStart
            var unitEnd = numEnd
            var unit: String?
            if numStart > 0,
               lastClaimedUnitIdx != numStart - 1,
               isConditionalUnitToken(tokens[numStart - 1]) {
                unit = tokens[numStart - 1]
                unitStart = numStart - 1
                lastClaimedUnitIdx = numStart - 1
            } else if numEnd < tokens.count, isConditionalUnitToken(tokens[numEnd]) {
                unit = tokens[numEnd]
                unitEnd = numEnd + 1
                lastClaimedUnitIdx = numEnd
            } else if numEnd + 1 < tokens.count,
                      tokens[numEnd] == "us",
                      tokens[numEnd + 1] == "usd" {
                unit = "usd"
                unitEnd = numEnd + 2
                lastClaimedUnitIdx = numEnd + 1
            }
            var sig = resolvedVal
            if let unit {
                sig += ":\(unit)"
            }
            if let dir = conditionalThresholdDirection(in: tokens, unitStart: unitStart, unitEnd: unitEnd) {
                sig += ":\(dir)"
            }
            values.append(sig)
            idx = max(numEnd, unitEnd)
        }
        return values
    }

    private static func numericValuesPreserved(raw: [String], cand: [String]) -> Bool {
        for val in raw {
            let rawCount = raw.filter { $0 == val }.count
            let candCount = cand.filter { $0 == val }.count
            if candCount < rawCount {
                return false
            }
        }
        return true
    }

    private static func extractConditionalUnits(from tokens: [String]) -> [String] {
        tokens.filter { tok in
            tok == "usd" || tok == "eur" || tok == "gbp" || tok == "percent"
        }
    }

    private static func conditionalUnitsPreserved(
        raw: [String],
        cand: [String],
        allowCandDuplicates: Bool
    ) -> Bool {
        guard numericValuesPreserved(raw: raw, cand: cand) else { return false }
        guard cand.allSatisfy({ raw.contains($0) }) else { return false }
        if !allowCandDuplicates && !numericValuesPreserved(raw: cand, cand: raw) {
            return false
        }
        return true
    }

    private static func isConditionalNumericLexeme(_ tok: String) -> Bool {
        canonicalConditionalNumericToken(tok) != nil || tok == "hundred" || tok == "thousand"
    }

    private static func conditionalTokensMatch(
        _ lhs: String,
        _ rhs: String,
        exactTokens: Set<String>
    ) -> Bool {
        if lhs == rhs { return true }
        let lhsNum = canonicalConditionalNumericToken(lhs)
        let rhsNum = canonicalConditionalNumericToken(rhs)
        if lhsNum != nil || rhsNum != nil {
            return lhsNum != nil && lhsNum == rhsNum
        }
        if exactTokens.contains(lhs) || exactTokens.contains(rhs) { return false }
        return conditionalTokensMatchLoosely(lhs, rhs)
    }

    private static func rawClausesShareCondition(
        _ first: ConditionalClause,
        _ second: ConditionalClause,
        in candClause: ConditionalClause,
        exactTokens: Set<String>
    ) -> Bool {
        guard conditionalSensesCompatible(raw: first.sense, cand: second.sense),
              conditionalSensesCompatible(raw: second.sense, cand: first.sense) else {
            return false
        }
        let sharesAny = first.condSubstantive.contains { aTok in
            second.condSubstantive.contains { bTok in
                conditionalTokensMatch(aTok, bTok, exactTokens: exactTokens)
            }
        }
        guard sharesAny else { return false }
        if !first.actionSubstantive.isEmpty && !second.actionSubstantive.isEmpty {
            let firstCovered = first.condSubstantive.allSatisfy { aTok in
                second.condSubstantive.contains { bTok in
                    conditionalTokensMatch(aTok, bTok, exactTokens: exactTokens)
                }
            }
            let secondCovered = second.condSubstantive.allSatisfy { bTok in
                first.condSubstantive.contains { aTok in
                    conditionalTokensMatch(bTok, aTok, exactTokens: exactTokens)
                }
            }
            return firstCovered && secondCovered
        }
        if !candClause.actionSubstantive.isEmpty {
            guard !candClause.condSubstantive.isEmpty else { return false }
            return candClause.condSubstantive.allSatisfy { candTok in
                first.condSubstantive.contains { aTok in
                    conditionalTokensMatch(candTok, aTok, exactTokens: exactTokens)
                } && second.condSubstantive.contains { bTok in
                    conditionalTokensMatch(candTok, bTok, exactTokens: exactTokens)
                }
            }
        }
        let firstCovered = !first.condSubstantive.isEmpty && first.condSubstantive.allSatisfy { aTok in
            second.condSubstantive.contains { bTok in
                conditionalTokensMatch(aTok, bTok, exactTokens: exactTokens)
            }
        }
        let secondCovered = !second.condSubstantive.isEmpty && second.condSubstantive.allSatisfy { bTok in
            first.condSubstantive.contains { aTok in
                conditionalTokensMatch(bTok, aTok, exactTokens: exactTokens)
            }
        }
        return firstCovered && secondCovered
    }

    private static func isConditionalObjectTrigger(_ token: String) -> Bool {
        conditionalObjectPronounVerbs.contains(token)
            || conditionalActionObjectTriggers.contains(token)
    }

    private static func coordinatedGroupTargets(
        groups: [[String]],
        groupIndex: Int,
        exactTokens: Set<String>
    ) -> [String] {
        let group = groups[groupIndex]
        let distinctive = group.filter { tok in
            !groups.enumerated().contains { otherIdx, otherGroup in
                otherIdx != groupIndex && otherGroup.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                }
            }
        }
        let baseTargets = distinctive.isEmpty ? group : distinctive
        if groupIndex == groups.count - 1
            && baseTargets.count >= 2
            && baseTargets.last == group.last {
            var trimmed = baseTargets
            while trimmed.count > 1,
                  let last = trimmed.last,
                  conditionalTrailingPredicateTokens.contains(last) {
                trimmed.removeLast()
            }
            if trimmed.count < baseTargets.count {
                return trimmed
            }
            return Array(baseTargets.dropLast())
        }
        return baseTargets
    }

    private static func isCompatibleConjunctiveActionSplitPartner(
        rawClause: ConditionalClause,
        partner: ConditionalClause,
        exactTokens: Set<String>
    ) -> Bool {
        guard actionTokensContainInterior(rawClause.actionRawTokens, word: "and"),
              !actionTokensContainInterior(rawClause.actionRawTokens, word: "or"),
              !actionTokensContainInterior(partner.actionRawTokens, word: "or"),
              !partner.precededByDisjunction,
              !partner.actionSubstantive.isEmpty,
              !swapsConditionalConjunction(rawClause: rawClause, candClause: partner),
              conditionalSensesCompatible(raw: rawClause.sense, cand: partner.sense),
              conditionalSensesCompatible(raw: partner.sense, cand: rawClause.sense) else {
            return false
        }
        let rawCondNums = extractConditionalNumericValues(from: rawClause.condRawTokens)
        let partnerCondNums = extractConditionalNumericValues(from: partner.condRawTokens)
        guard numericValuesPreserved(raw: rawCondNums, cand: partnerCondNums),
              numericValuesPreserved(raw: partnerCondNums, cand: rawCondNums) else {
            return false
        }
        if !rawCondNums.isEmpty || !partnerCondNums.isEmpty {
            guard conditionalUnitsPreserved(
                raw: extractConditionalUnits(from: rawClause.condRawTokens),
                cand: extractConditionalUnits(from: partner.condRawTokens),
                allowCandDuplicates: false
            ) else {
                return false
            }
        }
        let allActionsInRaw = partner.actionSubstantive.allSatisfy { actTok in
            rawClause.actionSubstantive.contains { rawTok in
                conditionalTokensMatch(actTok, rawTok, exactTokens: exactTokens)
            }
        }
        guard allActionsInRaw else { return false }
        var allowedActionPronouns = rawClause.actionRawTokens.compactMap {
            normalizedParticipantPronoun($0)
        }
        if allowsLeadingFirstPersonRestoration(rawClause: rawClause, candClause: partner) {
            allowedActionPronouns.append("i")
        }
        let actionAllowsRepeatedNounThirdPerson = rawClause.actionSubstantive.contains { rawTok in
            rawClause.condSubstantive.contains {
                conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
            } && !partner.actionSubstantive.contains {
                conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
            }
        }
        guard !hasUnauthorizedAddedParticipantPronoun(
            allowedRawPronouns: allowedActionPronouns,
            candRawTokens: partner.actionRawTokens,
            allowRepeatedNounThirdPerson: actionAllowsRepeatedNounThirdPerson
        ) else {
            return false
        }
        let partnerPronouns = partner.condRawTokens.compactMap { normalizedParticipantPronoun($0) }
        let rawPronouns = Set(rawClause.condRawTokens.compactMap { normalizedParticipantPronoun($0) })
        guard partnerPronouns.allSatisfy({ rawPronouns.contains($0) }) else {
            return false
        }
        let partnerCondInRaw = partner.condSubstantive.allSatisfy { candTok in
            rawClause.condSubstantive.contains { rawTok in
                conditionalTokensMatch(candTok, rawTok, exactTokens: exactTokens)
            }
        }
        let rawCondInPartner = rawClause.condSubstantive.allSatisfy { rawTok in
            partner.condSubstantive.contains { candTok in
                conditionalTokensMatch(rawTok, candTok, exactTokens: exactTokens)
            }
        }
        return partnerCondInRaw && rawCondInPartner
    }

    private static func splitSiblingActionMatches(
        rawClause: ConditionalClause,
        sibling: ConditionalClause,
        exactTokens: Set<String>
    ) -> Bool {
        if rawClause.actionSubstantive.isEmpty {
            guard sibling.actionSubstantive.isEmpty else { return false }
            let allowedCondPronouns = rawClause.condRawTokens.compactMap {
                normalizedParticipantPronoun($0)
            }
            return !hasUnauthorizedAddedParticipantPronoun(
                allowedRawPronouns: allowedCondPronouns,
                candRawTokens: sibling.actionRawTokens,
                allowRepeatedNounThirdPerson: false
            )
        }
        if sibling.actionSubstantive.isEmpty {
            return sibling.actionRawTokens.allSatisfy { tok in
                normalizedParticipantPronoun(tok) == nil && !isConditionalSubstantiveToken(tok)
            }
        }
        let allSibActionsInRaw = sibling.actionSubstantive.allSatisfy { sibTok in
            rawClause.actionSubstantive.contains { rawTok in
                conditionalTokensMatch(sibTok, rawTok, exactTokens: exactTokens)
            }
        }
        guard allSibActionsInRaw else { return false }
        let missingExactOrNumeric = rawClause.actionSubstantive.contains { actTok in
            exactTokens.contains(actTok) && !sibling.actionSubstantive.contains(actTok)
        }
        let rawActionNums = extractConditionalNumericValues(from: rawClause.actionRawTokens)
        let sibActionNums = extractConditionalNumericValues(from: sibling.actionRawTokens)
        let actionUnitsOK = (!rawActionNums.isEmpty || !sibActionNums.isEmpty)
            ? conditionalUnitsPreserved(
                raw: extractConditionalUnits(from: rawClause.actionRawTokens),
                cand: extractConditionalUnits(from: sibling.actionRawTokens),
                allowCandDuplicates: false
            )
            : true
        guard !missingExactOrNumeric,
              numericValuesPreserved(raw: rawActionNums, cand: sibActionNums),
              actionUnitsOK else {
            return false
        }
        let lexicalRawActions = rawClause.actionSubstantive.filter { tok in
            rawActionNums.isEmpty || !isConditionalNumericLexeme(tok)
        }
        let coverageRawActions = lexicalRawActions.isEmpty
            ? rawClause.actionSubstantive
            : lexicalRawActions
        let coveredActions = coverageRawActions.filter { actTok in
            sibling.actionSubstantive.contains { sibTok in
                conditionalTokensMatch(actTok, sibTok, exactTokens: exactTokens)
            }
        }.count
        guard coveredActions * 100 >= coverageRawActions.count * 60 else { return false }
        var allowedActionPronouns = rawClause.actionRawTokens.compactMap {
            normalizedParticipantPronoun($0)
        }
        if allowsLeadingFirstPersonRestoration(rawClause: rawClause, candClause: sibling) {
            allowedActionPronouns.append("i")
        }
        let actionAllowsRepeatedNounThirdPerson = rawClause.actionSubstantive.contains { rawTok in
            rawClause.condSubstantive.contains {
                conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
            } && !sibling.actionSubstantive.contains {
                conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
            }
        }
        guard !hasUnauthorizedAddedParticipantPronoun(
            allowedRawPronouns: allowedActionPronouns,
            candRawTokens: sibling.actionRawTokens,
            allowRepeatedNounThirdPerson: actionAllowsRepeatedNounThirdPerson
        ) else {
            return false
        }
        let preservedSlice = actionTokensForSubjectPreservation(
            rawActionTokens: rawClause.actionRawTokens,
            candActionTokens: sibling.actionRawTokens
        )
        let requiredSubjects = actionSubjectPronouns(in: Array(preservedSlice))
        let rawSubjectsAll = actionSubjectPronouns(in: rawClause.actionRawTokens)
        let siblingSubjectSet = Set(actionSubjectPronouns(in: sibling.actionRawTokens))
        let promotedObjectYou = siblingSubjectSet.contains("you")
            && !rawSubjectsAll.contains("you")
        return requiredSubjects.allSatisfy { siblingSubjectSet.contains($0) }
            && !promotedObjectYou
    }

    private static func isAuthorizedCandidateOnlyClause(
        _ candClause: ConditionalClause,
        rawCandidateOnlyClauses: [ConditionalClause],
        rawSentences: [String],
        exactTokens: Set<String>
    ) -> Bool {
        guard candClause.isCandidateOnlyCue else { return false }
        guard !candClause.condSubstantive.isEmpty else { return true }
        let candCondNums = extractConditionalNumericValues(from: candClause.condRawTokens)
        let candCondCov = candClause.condSubstantive.filter {
            candCondNums.isEmpty || !isConditionalNumericLexeme($0)
        }
        let candCondEff = candCondCov.isEmpty ? candClause.condSubstantive : candCondCov
        let candActNums = extractConditionalNumericValues(from: candClause.actionRawTokens)
        let candActCov = candClause.actionSubstantive.filter {
            candActNums.isEmpty || !isConditionalNumericLexeme($0)
        }
        let candActEff = candActCov.isEmpty ? candClause.actionSubstantive : candActCov
        let matchedExisting = rawCandidateOnlyClauses.contains { rawCandOnly in
            guard rawCandOnly.cueToken == candClause.cueToken else { return false }
            let rawCondNums = extractConditionalNumericValues(from: rawCandOnly.condRawTokens)
            guard numericValuesPreserved(raw: rawCondNums, cand: candCondNums),
                  numericValuesPreserved(raw: candCondNums, cand: rawCondNums) else {
                return false
            }
            let rawCondCov = rawCandOnly.condSubstantive.filter {
                rawCondNums.isEmpty || !isConditionalNumericLexeme($0)
            }
            let rawCondEff = rawCondCov.isEmpty ? rawCandOnly.condSubstantive : rawCondCov
            let condBidirectional = rawCondEff.allSatisfy { rawTok in
                candCondEff.contains { candTok in
                    conditionalTokensMatch(rawTok, candTok, exactTokens: exactTokens)
                }
            } && candCondEff.allSatisfy { candTok in
                rawCondEff.contains { rawTok in
                    conditionalTokensMatch(rawTok, candTok, exactTokens: exactTokens)
                }
            }
            guard condBidirectional else { return false }
            if rawCandOnly.actionSubstantive.isEmpty && candClause.actionSubstantive.isEmpty {
                return true
            }
            if rawCandOnly.actionSubstantive.isEmpty || candClause.actionSubstantive.isEmpty {
                let rawHasNotPossible = rawCandOnly.actionRawTokens.contains("not")
                    && rawCandOnly.actionRawTokens.contains("possible")
                let candHasNotPossible = candClause.actionRawTokens.contains("not")
                    && candClause.actionRawTokens.contains("possible")
                let rawHasImpossible = rawCandOnly.actionRawTokens.contains("impossible")
                let candHasImpossible = candClause.actionRawTokens.contains("impossible")
                return (rawHasNotPossible && candHasImpossible)
                    || (candHasNotPossible && rawHasImpossible)
            }
            let rawActNums = extractConditionalNumericValues(from: rawCandOnly.actionRawTokens)
            guard numericValuesPreserved(raw: rawActNums, cand: candActNums),
                  numericValuesPreserved(raw: candActNums, cand: rawActNums) else {
                return false
            }
            let rawActCov = rawCandOnly.actionSubstantive.filter {
                rawActNums.isEmpty || !isConditionalNumericLexeme($0)
            }
            let rawActEff = rawActCov.isEmpty ? rawCandOnly.actionSubstantive : rawActCov
            let coveredRaw = rawActEff.filter { rawTok in
                candActEff.contains { candTok in
                    conditionalTokensMatch(rawTok, candTok, exactTokens: exactTokens)
                }
            }.count
            let coveredCand = candActEff.filter { candTok in
                rawActEff.contains { rawTok in
                    conditionalTokensMatch(rawTok, candTok, exactTokens: exactTokens)
                }
            }.count
            return coveredRaw * 100 >= rawActEff.count * 60
                && coveredCand * 100 >= candActEff.count * 60
        }
        if matchedExisting {
            return true
        }
        if candClause.cueToken == "without" {
            return rawSentences.contains { sentence in
                let sentTokens = tokenizeConditionalWords(sentence)
                guard sentTokens.contains("no") || sentTokens.contains("not") else {
                    return false
                }
                let condInSent = candCondEff.allSatisfy { candTok in
                    sentTokens.contains { rawTok in
                        conditionalTokensMatch(candTok, rawTok, exactTokens: exactTokens)
                    }
                }
                guard condInSent else { return false }
                if candActEff.isEmpty {
                    return true
                }
                let coveredAct = candActEff.filter { candTok in
                    sentTokens.contains { rawTok in
                        conditionalTokensMatch(candTok, rawTok, exactTokens: exactTokens)
                    }
                }.count
                return coveredAct * 100 >= candActEff.count * 60
            }
        }
        return false
    }

    private static func hasUnauthorizedUnmatchedCandidateClause(
        rawClauses: [ConditionalClause],
        candClauses: [ConditionalClause],
        candAssignments: [[Int]],
        exactTokens: Set<String>,
        rawCandidateOnlyClauses: [ConditionalClause],
        rawSentences: [String]
    ) -> Bool {
        for (candIdx, candClause) in candClauses.enumerated() {
            guard candAssignments[candIdx].isEmpty else {
                continue
            }
            if candClause.isCandidateOnlyCue,
               isAuthorizedCandidateOnlyClause(
                   candClause,
                   rawCandidateOnlyClauses: rawCandidateOnlyClauses,
                   rawSentences: rawSentences,
                   exactTokens: exactTokens
               ) {
                continue
            }
            let candPronouns = candClause.condRawTokens.compactMap { normalizedParticipantPronoun($0) }
            if candClause.precededByDisjunction || candClause.precededByConjunction {
                let requiredCoordinator = candClause.precededByDisjunction ? "or" : "and"
                let authorized = candClauses.indices.contains { matchedCandIdx in
                    let assignedRawIndices = candAssignments[matchedCandIdx]
                    guard !assignedRawIndices.isEmpty else { return false }
                    let matchedSentence = candClauses[matchedCandIdx].sentenceIndex
                    guard matchedSentence == candClause.sentenceIndex
                        || matchedSentence + 1 == candClause.sentenceIndex else {
                        return false
                    }
                    return assignedRawIndices.contains { rawIdx in
                        let rawClause = rawClauses[rawIdx]
                        guard rawClause.condRawTokens.contains(requiredCoordinator) else { return false }
                        guard splitSiblingActionMatches(
                            rawClause: rawClause,
                            sibling: candClause,
                            exactTokens: exactTokens
                        ) else {
                            return false
                        }
                        let rawPronouns = Set(
                            rawClause.condRawTokens.compactMap { normalizedParticipantPronoun($0) }
                        )
                        guard candPronouns.allSatisfy({ rawPronouns.contains($0) }) else {
                            return false
                        }
                        return candClause.condSubstantive.allSatisfy { candTok in
                            rawClause.condSubstantive.contains { rawTok in
                                conditionalTokensMatch(candTok, rawTok, exactTokens: exactTokens)
                            }
                        }
                    }
                }
                if !authorized {
                    return true
                }
                continue
            }
            let hasMatchedLaterCoordinatedPartner = candClauses.indices.contains { otherIdx in
                guard otherIdx > candIdx,
                      !candAssignments[otherIdx].isEmpty else {
                    return false
                }
                let partner = candClauses[otherIdx]
                return partner.sentenceIndex == candClause.sentenceIndex
                    && (partner.precededByDisjunction || partner.precededByConjunction)
            }
            if hasMatchedLaterCoordinatedPartner {
                return true
            }
            let authorizedActionSplit = candClauses.indices.contains { matchedCandIdx in
                let assignedRawIndices = candAssignments[matchedCandIdx]
                guard !assignedRawIndices.isEmpty,
                      abs(candClauses[matchedCandIdx].sentenceIndex - candClause.sentenceIndex) <= 1 else {
                    return false
                }
                return assignedRawIndices.contains { rawIdx in
                    isCompatibleConjunctiveActionSplitPartner(
                        rawClause: rawClauses[rawIdx],
                        partner: candClause,
                        exactTokens: exactTokens
                    )
                }
            }
            if !authorizedActionSplit {
                return true
            }
        }
        return false
    }

    private static func hasChangedClauseGroupConnectors(
        rawClauses: [ConditionalClause],
        candClauses: [ConditionalClause],
        candAssignments: [[Int]]
    ) -> Bool {
        let rawSentences = Set(rawClauses.map(\.sentenceIndex))
        for rawSent in rawSentences {
            let rawIndices = rawClauses.indices.filter { rawClauses[$0].sentenceIndex == rawSent }
            let rawSet = Set(rawIndices)
            let candIndices = candAssignments.indices.filter { candIdx in
                candAssignments[candIdx].contains { rawSet.contains($0) }
            }
            guard candIndices.count >= 2 else { continue }
            let rawDisj = rawIndices.filter { rawClauses[$0].precededByDisjunction }.count
            let candDisj = candIndices.filter { candClauses[$0].precededByDisjunction }.count
            let rawConj = rawIndices.filter { rawClauses[$0].precededByConjunction }.count
            let candConj = candIndices.filter { candClauses[$0].precededByConjunction }.count
            let candSentenceCount = Set(candIndices.map { candClauses[$0].sentenceIndex }).count
            let hasRestrictiveClause = rawIndices.contains { rawClauses[$0].isRestrictive }
            if candDisj != rawDisj {
                return true
            }
            if rawDisj > 0 && candConj > rawConj {
                return true
            }
            if candSentenceCount == 1 && candConj != rawConj {
                return true
            }
            if hasRestrictiveClause && candIndices.count == rawIndices.count && candConj < rawConj {
                return true
            }
        }
        return false
    }

    private static func canAssignConditionalClauses(
        rawIndex: Int,
        rawClauses: [ConditionalClause],
        candClauses: [ConditionalClause],
        matchingCandIndices: [[Int]],
        exactTokens: Set<String>,
        rawCandidateOnlyClauses: [ConditionalClause],
        rawSentences: [String],
        candAssignments: inout [[Int]],
        stepsRemaining: inout Int
    ) -> Bool {
        if rawIndex == rawClauses.count {
            return !hasUnauthorizedUnmatchedCandidateClause(
                rawClauses: rawClauses,
                candClauses: candClauses,
                candAssignments: candAssignments,
                exactTokens: exactTokens,
                rawCandidateOnlyClauses: rawCandidateOnlyClauses,
                rawSentences: rawSentences
            ) && !hasChangedClauseGroupConnectors(
                rawClauses: rawClauses,
                candClauses: candClauses,
                candAssignments: candAssignments
            )
        }
        guard stepsRemaining > 0 else { return false }
        stepsRemaining -= 1
        let currentRaw = rawClauses[rawIndex]
        for candIdx in matchingCandIndices[rawIndex] {
            let sharesAllExisting = candAssignments[candIdx].allSatisfy { prevRawIdx in
                rawClausesShareCondition(
                    rawClauses[prevRawIdx],
                    currentRaw,
                    in: candClauses[candIdx],
                    exactTokens: exactTokens
                )
            }
            guard sharesAllExisting else { continue }
            candAssignments[candIdx].append(rawIndex)
            if canAssignConditionalClauses(
                rawIndex: rawIndex + 1,
                rawClauses: rawClauses,
                candClauses: candClauses,
                matchingCandIndices: matchingCandIndices,
                exactTokens: exactTokens,
                rawCandidateOnlyClauses: rawCandidateOnlyClauses,
                rawSentences: rawSentences,
                candAssignments: &candAssignments,
                stepsRemaining: &stepsRemaining
            ) {
                return true
            }
            candAssignments[candIdx].removeLast()
        }
        return false
    }

    static func changesConditionalClause(original: String, result: String) -> Bool {
        let rawAllTokens = tokenizeConditionalWords(original)
        let rawClauses = extractConditionalClauses(from: original, isCandidate: false)
        if rawClauses.isEmpty {
            let candClauses = extractConditionalClauses(from: result, isCandidate: true)
            let hasCandOnly = candClauses.contains(where: \.isCandidateOnlyCue)
            let rawSentences = hasCandOnly ? splitConditionalSentences(original) : []
            let rawCandidateOnlyClauses = hasCandOnly
                ? extractConditionalClauses(from: original, isCandidate: true).filter(\.isCandidateOnlyCue)
                : []
            return candClauses.contains { candClause in
                if candClause.isCandidateOnlyCue {
                    return !isAuthorizedCandidateOnlyClause(
                        candClause,
                        rawCandidateOnlyClauses: rawCandidateOnlyClauses,
                        rawSentences: rawSentences,
                        exactTokens: []
                    )
                }
                return candClause.isRestrictive
                    || candClause.condSubstantive.contains { candTok in
                        !rawAllTokens.contains { rawTok in
                            conditionalTokensMatchLoosely(candTok, rawTok)
                        }
                    }
            }
        }
        let candClauses = extractConditionalClauses(from: result, isCandidate: true)
        let candAllTokens = tokenizeConditionalWords(result)
        let hasCandOnly = candClauses.contains(where: \.isCandidateOnlyCue)
        let rawSentences = hasCandOnly ? splitConditionalSentences(original) : []
        let rawCandidateOnlyClauses = hasCandOnly
            ? extractConditionalClauses(from: original, isCandidate: true).filter(\.isCandidateOnlyCue)
            : []

        var rawVocab: [String] = []
        var seenVocab: Set<String> = []
        for tok in rawAllTokens where isConditionalSubstantiveToken(tok) {
            if seenVocab.insert(tok).inserted {
                rawVocab.append(tok)
            }
        }
        for clause in rawClauses {
            for tok in clause.condSubstantive + clause.actionSubstantive + clause.otherInSentence {
                if seenVocab.insert(tok).inserted {
                    rawVocab.append(tok)
                }
            }
        }
        var exactTokens: Set<String> = []
        if rawVocab.count > 1 {
            for i in 0..<(rawVocab.count - 1) {
                for j in (i + 1)..<rawVocab.count where conditionalTokensMatchLoosely(rawVocab[i], rawVocab[j]) {
                    exactTokens.insert(rawVocab[i])
                    exactTokens.insert(rawVocab[j])
                }
            }
        }

        var matchingCandIndices: [[Int]] = []
        matchingCandIndices.reserveCapacity(rawClauses.count)

        for (rawIdx, rawClause) in rawClauses.enumerated() {
            let distinctiveCond = rawClause.condSubstantive.filter { condTok in
                !rawClause.otherInSentence.contains {
                    conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                }
            }
            let otherRawConds: [String] = rawClauses.enumerated().flatMap { idx, clause in
                idx == rawIdx ? [] : clause.condSubstantive
            }
            let competingCond = distinctiveCond.filter { condTok in
                !otherRawConds.contains {
                    conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                }
            }
            let requiredCond = competingCond.isEmpty ? distinctiveCond : competingCond
            let sharedCondTokens = rawClause.condSubstantive.filter { tok in
                otherRawConds.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                } && !rawClause.actionSubstantive.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                }
            }
            let rawSentenceClauseCount = rawClauses.filter {
                $0.sentenceIndex == rawClause.sentenceIndex
            }.count

            let otherRawActions: [String] = rawClauses.enumerated().flatMap { idx, clause in
                idx == rawIdx ? [] : clause.actionSubstantive
            }
            let competingOtherCondTokens = otherRawConds.filter { tok in
                !rawClause.condSubstantive.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                } && !rawClause.actionSubstantive.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                }
            }
            let competingOtherClauseTokens = (otherRawConds + otherRawActions).filter { tok in
                !rawClause.actionSubstantive.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                } && !rawClause.condSubstantive.contains {
                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                }
            }
            let nonOtherActions = rawClause.actionSubstantive.filter { actTok in
                !otherRawActions.contains {
                    conditionalTokensMatch(actTok, $0, exactTokens: exactTokens)
                }
            }
            let nonCondActions = nonOtherActions.filter { actTok in
                !rawClause.condSubstantive.contains {
                    conditionalTokensMatch(actTok, $0, exactTokens: exactTokens)
                }
            }
            let actionTargets = nonCondActions.isEmpty ? nonOtherActions : nonCondActions
            let requiredActions = actionTargets.isEmpty ? rawClause.actionSubstantive : actionTargets
            let allowedRawPronouns = rawClause.condRawTokens.compactMap {
                normalizedParticipantPronoun($0)
            }
            let requiredRawPronouns = rawClause.usedRestrictiveFallback
                ? allowedRawPronouns
                : allowedRawPronouns.filter { conditionalPersonalSubjectPronouns.contains($0) }
            let rawActionUnsegmented = rawClause.actionRawTokens.isEmpty
            let rawSentenceHasDisjunction = rawClauses.contains {
                $0.sentenceIndex == rawClause.sentenceIndex
                    && ($0.precededByDisjunction || $0.condRawTokens.contains("or"))
            }

            var matchesForRaw: [Int] = []
            for (candIdx, candClause) in candClauses.enumerated() {
                guard conditionalSensesCompatible(raw: rawClause.sense, cand: candClause.sense) else {
                    continue
                }
                if swapsConditionalConjunction(rawClause: rawClause, candClause: candClause) {
                    continue
                }
                if !rawActionUnsegmented {
                    let rawActionHasOr = actionTokensContainInterior(rawClause.actionRawTokens, word: "or")
                    let candActionHasOr = actionTokensContainInterior(candClause.actionRawTokens, word: "or")
                    if rawActionHasOr && !candActionHasOr {
                        let hasDisjunctiveSplit = candClauses.contains { otherCand in
                            otherCand.precededByDisjunction
                                && (otherCand.sentenceIndex == candClause.sentenceIndex
                                    || otherCand.sentenceIndex == candClause.sentenceIndex + 1)
                        }
                        if !hasDisjunctiveSplit {
                            continue
                        }
                    } else if !rawActionHasOr && candActionHasOr {
                        continue
                    }
                }
                let actionSplitPartners: [ConditionalClause]
                if !rawActionUnsegmented,
                   actionTokensContainInterior(rawClause.actionRawTokens, word: "and"),
                   !actionTokensContainInterior(rawClause.actionRawTokens, word: "or"),
                   !candClause.actionSubstantive.isEmpty,
                   candClause.actionSubstantive.allSatisfy({ actTok in
                       rawClause.actionSubstantive.contains { rawTok in
                           conditionalTokensMatch(actTok, rawTok, exactTokens: exactTokens)
                       }
                   }) {
                    actionSplitPartners = candClauses.enumerated().compactMap { otherIdx, otherCand in
                        guard otherIdx != candIdx,
                              abs(otherCand.sentenceIndex - candClause.sentenceIndex) <= 1,
                              isCompatibleConjunctiveActionSplitPartner(
                                  rawClause: rawClause,
                                  partner: otherCand,
                                  exactTokens: exactTokens
                              ) else {
                            return nil
                        }
                        return otherCand
                    }
                } else {
                    actionSplitPartners = []
                }
                let candActionSubstantivePool = actionSplitPartners.isEmpty
                    ? candClause.actionSubstantive
                    : (candClause.actionSubstantive + actionSplitPartners.flatMap(\.actionSubstantive))
                let candActionRawPool = actionSplitPartners.isEmpty
                    ? candClause.actionRawTokens
                    : (candClause.actionRawTokens + actionSplitPartners.flatMap(\.actionRawTokens))
                let introducedClauseDisjunction = candClause.precededByDisjunction
                    && !rawClause.precededByDisjunction
                    && (rawClause.precededByConjunction || !rawSentenceHasDisjunction)
                let weakenedClauseDisjunctionToConjunction = rawClause.precededByDisjunction
                    && candClause.precededByConjunction
                if introducedClauseDisjunction || weakenedClauseDisjunctionToConjunction {
                    continue
                }
                if !candClause.actionSubstantive.isEmpty && !otherRawConds.isEmpty {
                    let pullsCompetingOtherCond = candClause.condSubstantive.contains { candTok in
                        competingOtherCondTokens.contains {
                            conditionalTokensMatch(candTok, $0, exactTokens: exactTokens)
                        }
                    }
                    if pullsCompetingOtherCond {
                        continue
                    }
                }
                let condAllowsRepeatedNounThirdPerson = rawClause.condSubstantive.contains { rawTok in
                    rawClause.otherInSentence.contains {
                        conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
                    } && !candClause.condSubstantive.contains {
                        conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
                    }
                }
                let addedConditionPronoun = hasUnauthorizedAddedParticipantPronoun(
                    allowedRawPronouns: allowedRawPronouns,
                    candRawTokens: candClause.condRawTokens,
                    allowRepeatedNounThirdPerson: condAllowsRepeatedNounThirdPerson
                )
                var allowedActionPronouns = rawActionUnsegmented
                    ? allowedRawPronouns
                    : rawClause.actionRawTokens.compactMap { normalizedParticipantPronoun($0) }
                if !rawActionUnsegmented,
                   allowsLeadingFirstPersonRestoration(rawClause: rawClause, candClause: candClause) {
                    allowedActionPronouns.append("i")
                }
                let actionAllowsRepeatedNounThirdPerson: Bool
                if rawActionUnsegmented {
                    actionAllowsRepeatedNounThirdPerson = condAllowsRepeatedNounThirdPerson
                } else {
                    actionAllowsRepeatedNounThirdPerson = rawClause.actionSubstantive.contains { rawTok in
                        rawClause.condSubstantive.contains {
                            conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
                        } && !candClause.actionSubstantive.contains {
                            conditionalTokensMatch(rawTok, $0, exactTokens: exactTokens)
                        }
                    }
                }
                let addedActionPronoun = hasUnauthorizedAddedParticipantPronoun(
                    allowedRawPronouns: allowedActionPronouns,
                    candRawTokens: candClause.actionRawTokens,
                    allowRepeatedNounThirdPerson: actionAllowsRepeatedNounThirdPerson
                )
                let addedTrailingDisjunction = rawClause.condRawTokens.last != "or"
                    && candClause.condRawTokens.last == "or"
                if addedConditionPronoun || addedActionPronoun || addedTrailingDisjunction {
                    continue
                }
                let droppedActionSubject: Bool
                if !rawActionUnsegmented {
                    let preservedSlice = actionTokensForSubjectPreservation(
                        rawActionTokens: rawClause.actionRawTokens,
                        candActionTokens: candClause.actionRawTokens
                    )
                    let requiredActionSubjects = actionSubjectPronouns(in: Array(preservedSlice))
                    let rawActionSubjectsAll = actionSubjectPronouns(in: rawClause.actionRawTokens)
                    let candActionPool = candActionRawPool.isEmpty
                        ? candClause.condRawTokens
                        : candActionRawPool
                    let candActionSubjectSet = Set(actionSubjectPronouns(in: candActionPool))
                    let promotedObjectYou = candActionSubjectSet.contains("you")
                        && !rawActionSubjectsAll.contains("you")
                    droppedActionSubject = !requiredActionSubjects.allSatisfy {
                        candActionSubjectSet.contains($0)
                    } || promotedObjectYou
                } else {
                    let rawSubjects = actionSubjectPronouns(in: rawClause.condRawTokens)
                    let candSubjects = actionSubjectPronouns(
                        in: candClause.condRawTokens + candClause.actionRawTokens
                    )
                    droppedActionSubject = Set(rawSubjects).contains { subj in
                        let rawCount = rawSubjects.filter { $0 == subj }.count
                        let candCount = candSubjects.filter { $0 == subj }.count
                        return candCount < rawCount
                    }
                }
                if droppedActionSubject {
                    continue
                }
                if !requiredRawPronouns.isEmpty {
                    let candPronounTokens = rawActionUnsegmented
                        ? (candClause.condRawTokens + candClause.actionRawTokens)
                        : candClause.condRawTokens
                    let candNormalizedPronouns = Set(candPronounTokens.compactMap {
                        normalizedParticipantPronoun($0)
                    })
                    let preservedRequiredPronouns = !(rawClause.usedRestrictiveFallback || rawClause.isRestrictive)
                        || requiredRawPronouns.allSatisfy { candNormalizedPronouns.contains($0) }
                    if !preservedRequiredPronouns {
                        continue
                    }
                }
                let siblingCondSubstantive: [String]
                let siblingCondRawTokens: [String]
                if rawSentenceClauseCount == 1 {
                    let rawHasAnd = rawClause.condRawTokens.contains("and")
                    let rawHasOr = rawClause.condRawTokens.contains("or")
                    let matchedSiblings = candClauses.enumerated().compactMap { otherIdx, otherCand -> ConditionalClause? in
                        guard otherIdx != candIdx,
                              otherCand.sentenceIndex == candClause.sentenceIndex,
                              conditionalSensesCompatible(raw: rawClause.sense, cand: otherCand.sense),
                              (otherCand.precededByConjunction && rawHasAnd)
                                  || (otherCand.precededByDisjunction && rawHasOr),
                              splitSiblingActionMatches(
                                  rawClause: rawClause,
                                  sibling: otherCand,
                                  exactTokens: exactTokens
                              ) else {
                            return nil
                        }
                        return otherCand
                    }
                    siblingCondSubstantive = matchedSiblings.flatMap(\.condSubstantive)
                    siblingCondRawTokens = matchedSiblings.flatMap(\.condRawTokens)
                } else {
                    siblingCondSubstantive = []
                    siblingCondRawTokens = []
                }
                if rawClause.isRestrictive && !rawClause.coordinatedCondGroups.isEmpty {
                    let candHasThirdPerson = containsThirdPersonPronoun(candClause.condRawTokens)
                    let groups = rawClause.coordinatedCondGroups
                    let allGroupsCovered = groups.indices.allSatisfy { gIdx in
                        let targets = coordinatedGroupTargets(
                            groups: groups,
                            groupIndex: gIdx,
                            exactTokens: exactTokens
                        )
                        return targets.allSatisfy { tok in
                            let inCand = candClause.condSubstantive.contains {
                                conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                            }
                            if inCand {
                                return true
                            }
                            let inSibling = siblingCondSubstantive.contains {
                                conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                            }
                            if inSibling {
                                return true
                            }
                            return candHasThirdPerson && rawClause.otherInSentence.contains {
                                conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                            }
                        }
                    }
                    if !allGroupsCovered {
                        continue
                    }
                }
                if !candClause.coordinatedCondGroups.isEmpty {
                    let candGroups = candClause.coordinatedCondGroups
                    let rawCondPool = rawClause.actionSubstantive.isEmpty
                        ? (rawClause.condSubstantive + rawClause.actionSubstantive)
                        : rawClause.condSubstantive
                    let addedGroupCount = candGroups.count > rawClause.coordinatedCondGroups.count
                    let candGroupsSupported = candGroups.indices.allSatisfy { gIdx in
                        let targets = coordinatedGroupTargets(
                            groups: candGroups,
                            groupIndex: gIdx,
                            exactTokens: exactTokens
                        )
                        let hasTarget = targets.allSatisfy { tok in
                            rawCondPool.contains {
                                conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                            }
                        }
                        if !hasTarget {
                            return false
                        }
                        if addedGroupCount {
                            return candGroups[gIdx].allSatisfy { tok in
                                rawCondPool.contains {
                                    conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
                                }
                            }
                        }
                        return true
                    }
                    if !candGroupsSupported {
                        continue
                    }
                }
                let addedSingleClauseConjunction = !rawClause.actionSubstantive.isEmpty
                    && !rawClause.condRawTokens.contains("and")
                    && candClause.condRawTokens.contains("and")
                    && candClause.condSubstantive.contains { candTok in
                        !rawClause.condSubstantive.contains { rawTok in
                            conditionalTokensMatch(candTok, rawTok, exactTokens: exactTokens)
                        }
                    }
                if addedSingleClauseConjunction {
                    continue
                }
                if !sharedCondTokens.isEmpty {
                    let candCondPool = rawClause.actionSubstantive.isEmpty
                        ? (candClause.condSubstantive + candClause.actionSubstantive)
                        : candClause.condSubstantive
                    let droppedSharedCond = sharedCondTokens.contains { sharedTok in
                        !candCondPool.contains { candTok in
                            conditionalTokensMatch(sharedTok, candTok, exactTokens: exactTokens)
                        }
                    }
                    if droppedSharedCond {
                        continue
                    }
                }
                let rawNumericConds = extractConditionalNumericValues(from: rawClause.condRawTokens)
                let candCondRawPool = (rawClause.actionSubstantive.isEmpty
                    ? (candClause.condRawTokens + candClause.actionRawTokens)
                    : candClause.condRawTokens) + siblingCondRawTokens
                let candNumericConds = extractConditionalNumericValues(from: candCondRawPool)
                if !rawNumericConds.isEmpty
                    && !numericValuesPreserved(raw: rawNumericConds, cand: candNumericConds) {
                    continue
                }
                if !rawNumericConds.isEmpty || !candNumericConds.isEmpty {
                    let condUnitsOK = conditionalUnitsPreserved(
                        raw: extractConditionalUnits(from: rawClause.condRawTokens),
                        cand: extractConditionalUnits(from: candCondRawPool),
                        allowCandDuplicates: !siblingCondRawTokens.isEmpty
                    )
                    if !condUnitsOK {
                        continue
                    }
                }
                let rawActionNums = extractConditionalNumericValues(from: rawClause.actionRawTokens)
                let lexicalRequiredCond = requiredCond.filter { tok in
                    rawNumericConds.isEmpty || !isConditionalNumericLexeme(tok)
                }
                let coverageRequiredCond = lexicalRequiredCond.isEmpty
                    ? requiredCond
                    : lexicalRequiredCond
                let lexicalDistinctiveCond = distinctiveCond.filter { tok in
                    rawNumericConds.isEmpty || !isConditionalNumericLexeme(tok)
                }
                let coverageDistinctiveCond = lexicalDistinctiveCond.isEmpty
                    ? distinctiveCond
                    : lexicalDistinctiveCond
                let lexicalRequiredActions = requiredActions.filter { tok in
                    rawActionNums.isEmpty || !isConditionalNumericLexeme(tok)
                }
                let coverageRequiredActions = lexicalRequiredActions.isEmpty
                    ? requiredActions
                    : lexicalRequiredActions
                let condOK: Bool
                if !requiredCond.isEmpty {
                    let combinedCand = candClause.condSubstantive + candClause.actionSubstantive
                    if rawClause.actionSubstantive.isEmpty {
                        let anyInCond = distinctiveCond.contains { condTok in
                            candClause.condSubstantive.contains {
                                conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                            }
                        }
                        if !anyInCond {
                            condOK = false
                        } else {
                            let coveredRequired = coverageRequiredCond.filter { condTok in
                                combinedCand.contains {
                                    conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                                }
                            }.count
                            let coveredDistinctive = coverageDistinctiveCond.filter { condTok in
                                combinedCand.contains {
                                    conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                                }
                            }.count
                            let enoughCoverage = coveredRequired * 100 >= coverageRequiredCond.count * 60
                                && coveredDistinctive * 100 >= coverageDistinctiveCond.count * 60
                            let pullsCompeting = (coveredRequired < coverageRequiredCond.count || coveredDistinctive < coverageDistinctiveCond.count)
                                && combinedCand.contains { candTok in
                                    competingOtherClauseTokens.contains {
                                        conditionalTokensMatch(candTok, $0, exactTokens: exactTokens)
                                    }
                                }
                            condOK = enoughCoverage && !pullsCompeting
                        }
                    } else {
                        let anyInCond = requiredCond.contains { condTok in
                            candClause.condSubstantive.contains {
                                conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                            }
                        }
                        if !anyInCond {
                            condOK = false
                        } else if !otherRawConds.isEmpty && !competingCond.isEmpty {
                            let coveredInCond = coverageRequiredCond.filter { condTok in
                                candClause.condSubstantive.contains {
                                    conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                                }
                            }.count
                            let pullsCompetingCond = coveredInCond < coverageRequiredCond.count
                                && candClause.condSubstantive.contains { candTok in
                                    competingOtherClauseTokens.contains {
                                        conditionalTokensMatch(candTok, $0, exactTokens: exactTokens)
                                    }
                                }
                            condOK = coveredInCond * 100 >= coverageRequiredCond.count * 60 && !pullsCompetingCond
                        } else {
                            let coveredInClause = coverageRequiredCond.filter { condTok in
                                combinedCand.contains {
                                    conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                                }
                            }.count
                            condOK = coveredInClause * 100 >= coverageRequiredCond.count * 60
                        }
                    }
                } else {
                    condOK = rawClause.condSubstantive.contains { condTok in
                        guard candClause.condSubstantive.contains(where: {
                            conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                        }) else {
                            return false
                        }
                        let candCount = candAllTokens.filter {
                            conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                        }.count
                        let otherCount = rawClause.otherInSentence.filter {
                            conditionalTokensMatch(condTok, $0, exactTokens: exactTokens)
                        }.count
                        return candCount > otherCount
                    }
                }
                guard condOK else { continue }

                if !rawClause.actionSubstantive.isEmpty {
                    guard !candActionSubstantivePool.isEmpty else { continue }
                    let splitLeadingActionPrefix = actionSplitPartners.isEmpty
                        && isPunctuationSplitLeadingActionPrefix(
                            rawClause: rawClause,
                            candClause: candClause,
                            candAllTokens: candAllTokens,
                            exactTokens: exactTokens
                        )
                    let requiredExactActionSlice: ArraySlice<String>
                    if splitLeadingActionPrefix {
                        let prefixCount = rawClause.actionSubstantive.count - candClause.actionSubstantive.count
                        requiredExactActionSlice = rawClause.actionSubstantive[prefixCount...]
                    } else {
                        requiredExactActionSlice = rawClause.actionSubstantive[...]
                    }
                    let missingExactAction = requiredExactActionSlice.contains { actTok in
                        exactTokens.contains(actTok) && !candActionSubstantivePool.contains(actTok)
                    }
                    let candActionNums = extractConditionalNumericValues(from: candActionRawPool)
                    let missingActionNumeric = !numericValuesPreserved(
                        raw: rawActionNums,
                        cand: candActionNums
                    )
                    let missingOrInventedActionUnit = (!rawActionNums.isEmpty || !candActionNums.isEmpty)
                        && !conditionalUnitsPreserved(
                            raw: extractConditionalUnits(from: rawClause.actionRawTokens),
                            cand: extractConditionalUnits(from: candActionRawPool),
                            allowCandDuplicates: !actionSplitPartners.isEmpty
                        )
                    let missingExactCond = distinctiveCond.contains { condTok in
                        exactTokens.contains(condTok) && !candClause.condSubstantive.contains(condTok)
                    }
                    let swappedRepeatedCond = rawClause.condSubstantive.contains { condTok in
                        exactTokens.contains(condTok)
                            && !candClause.condSubstantive.contains(condTok)
                            && candClause.condSubstantive.contains { candTok in
                                candTok != condTok
                                    && exactTokens.contains(candTok)
                                    && conditionalTokensMatchLoosely(condTok, candTok)
                                    && !rawClause.condSubstantive.contains(candTok)
                            }
                    }
                    if missingExactAction || missingActionNumeric || missingOrInventedActionUnit || missingExactCond || swappedRepeatedCond {
                        continue
                    }
                    let coveredActions = coverageRequiredActions.filter { actTok in
                        candActionSubstantivePool.contains {
                            conditionalTokensMatch(actTok, $0, exactTokens: exactTokens)
                        }
                    }.count
                    guard splitLeadingActionPrefix || coveredActions * 100 >= coverageRequiredActions.count * 60 else { continue }
                    if !splitLeadingActionPrefix,
                       actionSplitPartners.isEmpty,
                       isRejectedActionPrefixSplit(
                           rawClause: rawClause,
                           candClause: candClause,
                           candAllTokens: candAllTokens,
                           exactTokens: exactTokens
                       ) {
                        continue
                    }
                    if coveredActions < coverageRequiredActions.count {
                        let pullsCompetingAction = candActionSubstantivePool.contains { candAct in
                            competingOtherClauseTokens.contains {
                                conditionalTokensMatch(candAct, $0, exactTokens: exactTokens)
                            }
                        }
                        if pullsCompetingAction {
                            continue
                        }
                    }
                } else {
                    let combinedCand = candClause.condSubstantive + candClause.actionSubstantive
                    let missingExactToken = rawClause.condSubstantive.contains { tok in
                        exactTokens.contains(tok) && !combinedCand.contains(tok)
                    }
                    if missingExactToken {
                        continue
                    }
                }
                matchesForRaw.append(candIdx)
            }
            if matchesForRaw.isEmpty {
                return true
            }
            matchingCandIndices.append(matchesForRaw)
        }
        var candAssignments = Array(repeating: [Int](), count: candClauses.count)
        var stepsRemaining = 4096
        let assigned = canAssignConditionalClauses(
            rawIndex: 0,
            rawClauses: rawClauses,
            candClauses: candClauses,
            matchingCandIndices: matchingCandIndices,
            exactTokens: exactTokens,
            rawCandidateOnlyClauses: rawCandidateOnlyClauses,
            rawSentences: rawSentences,
            candAssignments: &candAssignments,
            stepsRemaining: &stepsRemaining
        )
        return !assigned
    }

    private static func canonicalIndependentActionStarter(_ token: String) -> String? {
        let canonical = token == "lets" ? "let's" : token
        return conditionalIndependentActionStarters.contains(canonical) ? canonical : nil
    }

    private static func hasValidIndependentSplitStarter(
        splitGap: ArraySlice<String>,
        candActionRawTokens: [String]
    ) -> Bool {
        guard !splitGap.isEmpty,
              !splitGap.contains(where: { conditionalActionSplitBoundaryWords.contains($0) }),
              let candFirst = candActionRawTokens.first,
              let canonicalStarter = canonicalIndependentActionStarter(candFirst) else {
            return false
        }
        return splitGap.contains { canonicalIndependentActionStarter($0) == canonicalStarter }
    }

    private static func isPunctuationSplitLeadingActionPrefix(
        rawClause: ConditionalClause,
        candClause: ConditionalClause,
        candAllTokens: [String],
        exactTokens: Set<String>
    ) -> Bool {
        guard !rawClause.isRestrictive,
              rawClause.sense == .before || rawClause.sense == .after else {
            return false
        }
        let leadFillers: Set<String> = [
            "um", "uh", "erm", "uhh", "umm", "hmm", "so", "well", "okay", "alright", "hey",
        ]
        var leadIdx = 0
        while leadIdx < rawClause.actionRawTokens.count,
              leadFillers.contains(rawClause.actionRawTokens[leadIdx]) {
            leadIdx += 1
        }
        guard leadIdx < rawClause.actionRawTokens.count else { return false }
        let leadIntroWords: Set<String> = [
            "here's", "heres", "what's", "whats", "where's", "wheres",
            "when's", "whens", "who's", "whos", "how's", "hows",
            "what", "where", "when", "who", "why", "how",
        ]
        let leadToken = rawClause.actionRawTokens[leadIdx]
        let hasValidLead = leadIntroWords.contains(leadToken)
            || (leadToken == "here"
                && leadIdx + 1 < rawClause.actionRawTokens.count
                && (rawClause.actionRawTokens[leadIdx + 1] == "is"
                    || rawClause.actionRawTokens[leadIdx + 1] == "are"))
        guard hasValidLead else { return false }
        let suffixCount = candClause.actionSubstantive.count
        guard suffixCount >= 2, suffixCount < rawClause.actionSubstantive.count else {
            return false
        }
        let prefixCount = rawClause.actionSubstantive.count - suffixCount
        for offset in 0..<suffixCount {
            if !conditionalTokensMatch(
                rawClause.actionSubstantive[prefixCount + offset],
                candClause.actionSubstantive[offset],
                exactTokens: exactTokens
            ) {
                return false
            }
        }
        var matchPos = suffixCount - 1
        var firstMatchedRawIdx: Int?
        for idx in rawClause.actionRawTokens.indices.reversed() {
            if conditionalTokensMatch(
                rawClause.actionRawTokens[idx],
                candClause.actionSubstantive[matchPos],
                exactTokens: exactTokens
            ) {
                if matchPos == 0 {
                    firstMatchedRawIdx = idx
                    break
                }
                matchPos -= 1
            }
        }
        guard let firstMatchedRawIdx,
              let lastPrefixSubstIdx = rawClause.actionRawTokens[..<firstMatchedRawIdx]
                  .lastIndex(where: { isConditionalSubstantiveToken($0) }),
              lastPrefixSubstIdx < firstMatchedRawIdx else {
            return false
        }
        let splitGap = rawClause.actionRawTokens[(lastPrefixSubstIdx + 1)..<firstMatchedRawIdx]
        guard hasValidIndependentSplitStarter(
            splitGap: splitGap,
            candActionRawTokens: candClause.actionRawTokens
        ) else {
            return false
        }
        if !extractConditionalNumericValues(from: Array(rawClause.actionRawTokens[..<firstMatchedRawIdx])).isEmpty {
            return false
        }
        var candActionStartIdx: Int?
        let candRaw = candClause.actionRawTokens
        if !candRaw.isEmpty, candRaw.count <= candAllTokens.count {
            for start in 0...(candAllTokens.count - candRaw.count) {
                if Array(candAllTokens[start..<(start + candRaw.count)]) == candRaw {
                    candActionStartIdx = start
                    break
                }
            }
        }
        if candActionStartIdx == nil {
            var subIdx = 0
            var firstIdx: Int?
            for (candIdx, candTok) in candAllTokens.enumerated() {
                if conditionalTokensMatch(
                    candClause.actionSubstantive[subIdx],
                    candTok,
                    exactTokens: exactTokens
                ) {
                    if firstIdx == nil { firstIdx = candIdx }
                    subIdx += 1
                    if subIdx == candClause.actionSubstantive.count {
                        candActionStartIdx = firstIdx
                        break
                    }
                }
            }
        }
        guard let candActionStartIdx else { return false }
        var searchIdx = 0
        for tok in rawClause.actionSubstantive[..<prefixCount] {
            var matchedIdx: Int?
            for candIdx in searchIdx..<candActionStartIdx {
                let candTok = candAllTokens[candIdx]
                let matches = exactTokens.contains(tok)
                    ? (candTok == tok)
                    : conditionalTokensMatch(tok, candTok, exactTokens: exactTokens)
                if matches {
                    matchedIdx = candIdx
                    break
                }
            }
            guard let matchedIdx else { return false }
            searchIdx = matchedIdx + 1
            let movedToCandCond = candClause.condSubstantive.contains {
                conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
            } && !rawClause.condSubstantive.contains {
                conditionalTokensMatch(tok, $0, exactTokens: exactTokens)
            }
            if movedToCandCond {
                return false
            }
        }
        return true
    }

    private static func isRejectedActionPrefixSplit(
        rawClause: ConditionalClause,
        candClause: ConditionalClause,
        candAllTokens: [String],
        exactTokens: Set<String>
    ) -> Bool {
        let suffixCount = candClause.actionSubstantive.count
        guard suffixCount > 0, suffixCount < rawClause.actionSubstantive.count else {
            return false
        }
        let prefixCount = rawClause.actionSubstantive.count - suffixCount
        for offset in 0..<suffixCount {
            if !conditionalTokensMatch(
                rawClause.actionSubstantive[prefixCount + offset],
                candClause.actionSubstantive[offset],
                exactTokens: exactTokens
            ) {
                return false
            }
        }
        var matchPos = suffixCount - 1
        var firstMatchedRawIdx: Int?
        for idx in rawClause.actionRawTokens.indices.reversed() {
            if conditionalTokensMatch(
                rawClause.actionRawTokens[idx],
                candClause.actionSubstantive[matchPos],
                exactTokens: exactTokens
            ) {
                if matchPos == 0 {
                    firstMatchedRawIdx = idx
                    break
                }
                matchPos -= 1
            }
        }
        guard let firstMatchedRawIdx,
              let lastPrefixSubstIdx = rawClause.actionRawTokens[..<firstMatchedRawIdx]
                  .lastIndex(where: { isConditionalSubstantiveToken($0) }),
              lastPrefixSubstIdx < firstMatchedRawIdx else {
            return false
        }
        let splitGap = rawClause.actionRawTokens[(lastPrefixSubstIdx + 1)..<firstMatchedRawIdx]
        let hasValidIndependentStarter = hasValidIndependentSplitStarter(
            splitGap: splitGap,
            candActionRawTokens: candClause.actionRawTokens
        )
        let prefixTokens = rawClause.actionSubstantive[..<prefixCount]
        if !hasValidIndependentStarter, prefixTokens.contains(where: { tok in
            candAllTokens.contains { conditionalTokensMatch(tok, $0, exactTokens: exactTokens) }
        }) {
            return true
        }
        var candActionStartIdx: Int?
        let candRaw = candClause.actionRawTokens
        if !candRaw.isEmpty, candRaw.count <= candAllTokens.count {
            for start in 0...(candAllTokens.count - candRaw.count) {
                if Array(candAllTokens[start..<(start + candRaw.count)]) == candRaw {
                    candActionStartIdx = start
                    break
                }
            }
        }
        if let startIdx = candActionStartIdx {
            let tail = candAllTokens[startIdx...]
            if prefixTokens.contains(where: { tok in
                tail.contains { conditionalTokensMatch(tok, $0, exactTokens: exactTokens) }
            }) {
                return true
            }
        }
        return false
    }

    private static func conditionalSensesCompatible(raw: ConditionalSense, cand: ConditionalSense) -> Bool {
        switch raw {
        case .positive:
            return cand == .positive || cand == .when
        case .when:
            return cand == .when || cand == .positive || cand == .after
        case .after:
            return cand == .after || cand == .when
        case .before:
            return cand == .before
        case .negative:
            return cand == .negative
        case .until:
            return cand == .until
        }
    }

    private static func followedBySpaceAndNumericOrCurrency(_ chars: [Character], from start: Int) -> Bool {
        var j = start
        while j < chars.count && chars[j] == " " {
            j += 1
        }
        guard j < chars.count else { return false }
        let nextCh = chars[j]
        return (nextCh.isASCII && nextCh.isNumber)
            || nextCh == "$"
            || nextCh == "\u{20AC}"
            || nextCh == "\u{00A3}"
    }

    private static func expandConditionalUnitSymbols(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(text.count)
        var idx = 0
        while idx < chars.count {
            let ch = chars[idx]
            let prevIsDigit = idx > 0 && chars[idx - 1].isASCII && chars[idx - 1].isNumber
            let nextIsDigit = idx + 1 < chars.count && chars[idx + 1].isASCII && chars[idx + 1].isNumber
            if ch == ">", idx + 1 < chars.count, chars[idx + 1] == "=",
               followedBySpaceAndNumericOrCurrency(chars, from: idx + 2) {
                out.append(" ge ")
                idx += 2
            } else if ch == "<", idx + 1 < chars.count, chars[idx + 1] == "=",
                      followedBySpaceAndNumericOrCurrency(chars, from: idx + 2) {
                out.append(" le ")
                idx += 2
            } else if ch == "\u{2265}",
                      followedBySpaceAndNumericOrCurrency(chars, from: idx + 1) {
                out.append(" ge ")
                idx += 1
            } else if ch == "\u{2264}",
                      followedBySpaceAndNumericOrCurrency(chars, from: idx + 1) {
                out.append(" le ")
                idx += 1
            } else if ch == ">",
                      (idx == 0 || (chars[idx - 1] != "-" && chars[idx - 1] != "=")),
                      followedBySpaceAndNumericOrCurrency(chars, from: idx + 1) {
                out.append(" gt ")
                idx += 1
            } else if ch == "<",
                      followedBySpaceAndNumericOrCurrency(chars, from: idx + 1) {
                out.append(" lt ")
                idx += 1
            } else if ch == "$" && (prevIsDigit || nextIsDigit) {
                out.append(" usd ")
                idx += 1
            } else if ch == "\u{20AC}" && (prevIsDigit || nextIsDigit) {
                out.append(" eur ")
                idx += 1
            } else if ch == "\u{00A3}" && (prevIsDigit || nextIsDigit) {
                out.append(" gbp ")
                idx += 1
            } else if ch == "%" && prevIsDigit {
                out.append(" percent ")
                idx += 1
            } else {
                out.append(ch)
                idx += 1
            }
        }
        return out
    }

    private static func canonicalConditionalCurrencyWord(_ token: String) -> String {
        switch token {
        case "dollar", "dollars":
            return "usd"
        case "euro", "euros":
            return "eur"
        case "pound", "pounds":
            return "gbp"
        default:
            return token
        }
    }

    private static func stripNumericGroupingCommas(_ text: String) -> String {
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(text.count)
        for idx in chars.indices {
            let ch = chars[idx]
            let isGroupingComma = ch == ","
                && idx > 0
                && chars[idx - 1].isASCII && chars[idx - 1].isNumber
                && idx + 3 < chars.count
                && chars[idx + 1].isASCII && chars[idx + 1].isNumber
                && chars[idx + 2].isASCII && chars[idx + 2].isNumber
                && chars[idx + 3].isASCII && chars[idx + 3].isNumber
                && (idx + 4 == chars.count || !(chars[idx + 4].isASCII && chars[idx + 4].isNumber))
            if !isGroupingComma {
                out.append(ch)
            }
        }
        return out
    }

    private static func tokenizeConditionalWords(_ text: String) -> [String] {
        let normalized = expandConditionalUnitSymbols(
            stripNumericGroupingCommas(text)
                .replacingOccurrences(of: "\u{2019}", with: "'")
                .replacingOccurrences(of: "\u{2018}", with: "'")
        )
        return normalized
            .split(whereSeparator: { ch in !ch.isLetter && !ch.isNumber && ch != "'" })
            .map { slice in
                var s = slice.lowercased()
                while s.hasPrefix("'") { s.removeFirst() }
                while s.hasSuffix("'") { s.removeLast() }
                return canonicalConditionalCurrencyWord(s)
            }
            .filter { !$0.isEmpty }
    }

    private static func isInteriorPeriod(_ text: String, periodIndex: String.Index) -> Bool {
        guard periodIndex > text.startIndex else { return false }
        let afterIndex = text.index(after: periodIndex)
        guard afterIndex < text.endIndex else { return false }
        let prev = text[text.index(before: periodIndex)]
        let next = text[afterIndex]
        return (prev.isLetter || prev.isNumber) && (next.isLetter || next.isNumber)
    }

    private static func isHonorificBeforePeriod(_ text: String, periodIndex: String.Index) -> Bool {
        let prefix = text[..<periodIndex]
        var cursor = prefix.endIndex
        while cursor > prefix.startIndex {
            let prev = prefix.index(before: cursor)
            let ch = prefix[prev]
            guard ch.isASCII, ch.isLetter else { break }
            cursor = prev
        }
        guard cursor < prefix.endIndex else { return false }
        if cursor > prefix.startIndex {
            let beforeWord = prefix[prefix.index(before: cursor)]
            if beforeWord.isLetter || beforeWord.isNumber {
                return false
            }
        }
        let word = prefix[cursor...].lowercased()
        guard conditionalHonorifics.contains(word) else { return false }
        let afterIndex = text.index(after: periodIndex)
        return !text[afterIndex...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func splitConditionalSentences(_ text: String) -> [String] {
        var out: [String] = []
        var start = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            let nextIdx = text.index(after: idx)
            if conditionalSentenceBoundaries.contains(ch) {
                if ch == ".", isInteriorPeriod(text, periodIndex: idx) || isHonorificBeforePeriod(text, periodIndex: idx) {
                    idx = nextIdx
                    continue
                }
                let slice = text[start..<idx].trimmingCharacters(in: .whitespacesAndNewlines)
                if !slice.isEmpty {
                    out.append(slice)
                }
                start = nextIdx
            }
            idx = nextIdx
        }
        let tail = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            out.append(tail)
        }
        return out
    }

    private static func isLiteralNoWait(in seg: [String], at tokIdx: Int) -> Bool {
        if tokIdx > 0 && noWaitPrecedingNonCueWords.contains(seg[tokIdx - 1]) {
            return true
        }
        if tokIdx + 2 < seg.count {
            let afterWait = seg[tokIdx + 2]
            if noWaitFollowingNouns.contains(afterWait) {
                return true
            }
            let hasInvertedQuestionSubject = tokIdx + 3 < seg.count
                && invertedQuestionSubjectPronouns.contains(seg[tokIdx + 3])
            if clausePredicateWords.contains(afterWait) && !hasInvertedQuestionSubject {
                return true
            }
        }
        return false
    }

    private static func segmentsContainConditionalCue(_ segments: [[String]]) -> Bool {
        for seg in segments {
            var i = 0
            while i < seg.count {
                switch parseConditionalCue(tokens: seg, idx: i, isCandidate: false) {
                case .cue:
                    return true
                case let .skip(skipLen):
                    i += skipLen
                case .none:
                    i += 1
                }
            }
        }
        return false
    }

    private static func trimSegmentsAfterSelfCorrection(_ segVecs: [[String]]) -> [[String]] {
        var lastRestart: (segIdx: Int, cueTokIdx: Int, resumeTokIdx: Int, isFullRestart: Bool)?
        for (segIdx, seg) in segVecs.enumerated() {
            for tokIdx in seg.indices {
                if seg[tokIdx] == "nevermind" {
                    lastRestart = (segIdx, tokIdx, tokIdx + 1, true)
                } else if tokIdx + 1 < seg.count {
                    switch (seg[tokIdx], seg[tokIdx + 1]) {
                    case ("scratch", "that"), ("never", "mind"):
                        lastRestart = (segIdx, tokIdx, tokIdx + 2, true)
                    case ("no", "wait"):
                        if !isLiteralNoWait(in: seg, at: tokIdx) {
                            lastRestart = (segIdx, tokIdx, tokIdx + 2, false)
                        }
                    case ("wait", "no"), ("i", "meant"), ("actually", "no"):
                        lastRestart = (segIdx, tokIdx, tokIdx + 2, false)
                    default:
                        break
                    }
                }
            }
        }
        guard let restart = lastRestart else {
            return segVecs
        }
        var prefixSegments: [[String]] = []
        if restart.segIdx > 0 {
            prefixSegments.append(contentsOf: segVecs[0..<restart.segIdx])
        }
        if restart.cueTokIdx > 0 {
            prefixSegments.append(Array(segVecs[restart.segIdx][0..<restart.cueTokIdx]))
        }
        var suffixSegments: [[String]] = []
        if restart.resumeTokIdx < segVecs[restart.segIdx].count {
            suffixSegments.append(Array(segVecs[restart.segIdx][restart.resumeTokIdx...]))
        }
        if restart.segIdx + 1 < segVecs.count {
            suffixSegments.append(contentsOf: segVecs[(restart.segIdx + 1)...])
        }
        let prefixHasCondCue = segmentsContainConditionalCue(prefixSegments)
        let suffixHasCondCue = segmentsContainConditionalCue(suffixSegments)
        let suffixTokens = suffixSegments.flatMap { $0 }
        var prefixActionLeadTokens: [String] = []
        for seg in prefixSegments {
            var firstCuePos = seg.count
            var scanIdx = 0
            while scanIdx < seg.count {
                switch parseConditionalCue(tokens: seg, idx: scanIdx, isCandidate: false) {
                case .cue:
                    firstCuePos = scanIdx
                    scanIdx = seg.count
                case let .skip(skipLen):
                    scanIdx += skipLen
                case .none:
                    scanIdx += 1
                }
            }
            if let leadTok = seg[0..<firstCuePos].first(where: { isConditionalSubstantiveToken($0) }) {
                prefixActionLeadTokens.append(leadTok)
            }
        }
        let firstSuffixSubstantive = suffixTokens.first {
            isConditionalSubstantiveToken($0)
        }
        let restartsPrefixAction: Bool
        if let firstSuffix = firstSuffixSubstantive {
            restartsPrefixAction = prefixActionLeadTokens.contains {
                conditionalTokensMatchLoosely($0, firstSuffix)
            }
        } else {
            restartsPrefixAction = false
        }
        let suffixOverridesToUnconditional = suffixTokens.contains { tok in
            tok == "now" || tok == "immediately" || tok == "anyway"
                || tok == "regardless" || tok == "cancel" || tok == "skip"
                || tok == "forget" || tok == "abort"
        }
        let suffixReplacesAction = restartsPrefixAction && suffixOverridesToUnconditional
        if restart.isFullRestart
            || !prefixHasCondCue
            || suffixHasCondCue
            || suffixReplacesAction {
            return suffixSegments
        }
        if !prefixSegments.isEmpty && !suffixTokens.isEmpty {
            var lastSeg = prefixSegments[prefixSegments.count - 1]
            if !segmentsContainConditionalCue([lastSeg]) {
                if lastSeg.count >= 2,
                   let tail = lastSeg.last,
                   isConditionalSubstantiveToken(tail) || isConditionalNumericToken(tail),
                   !conditionalCueStartWords.contains(tail) {
                    lastSeg.removeLast()
                }
                lastSeg.append(contentsOf: suffixTokens)
                prefixSegments[prefixSegments.count - 1] = lastSeg
            } else {
                var lastCueEndIdx = 0
                var scanIdx = 0
                while scanIdx < lastSeg.count {
                    switch parseConditionalCue(tokens: lastSeg, idx: scanIdx, isCandidate: false) {
                    case let .cue(cueLen, _, _, _):
                        lastCueEndIdx = scanIdx + cueLen
                        scanIdx += cueLen
                    case let .skip(skipLen):
                        scanIdx += skipLen
                    case .none:
                        scanIdx += 1
                    }
                }
                if lastCueEndIdx < lastSeg.count {
                    let condTailCount = lastSeg.count - lastCueEndIdx
                    let tail = lastSeg[lastSeg.count - 1]
                    if !conditionalTrailingPredicateTokens.contains(tail) {
                        if isConditionalSubstantiveToken(tail) || isConditionalNumericToken(tail) {
                            lastSeg.removeLast()
                        }
                        lastSeg.append(contentsOf: suffixTokens)
                        prefixSegments[prefixSegments.count - 1] = lastSeg
                    } else if condTailCount >= 2,
                              let suffixLast = suffixTokens.last,
                              suffixLast == tail {
                        let dropCount = min(condTailCount, suffixTokens.count)
                        lastSeg.removeLast(dropCount)
                        lastSeg.append(contentsOf: suffixTokens)
                        prefixSegments[prefixSegments.count - 1] = lastSeg
                    }
                }
            }
        }
        return prefixSegments
    }

    private static func isConditionalSubstantiveToken(_ tok: String) -> Bool {
        if isConditionalNumericToken(tok) {
            return true
        }
        return tok.count >= 3 && !conditionalStopwords.contains(tok)
    }

    private static func conditionalSubstantiveTokens(_ slice: ArraySlice<String>) -> [String] {
        slice.filter { isConditionalSubstantiveToken($0) }
    }

    private static func conditionalFallbackTokens(_ slice: ArraySlice<String>) -> [String] {
        slice.compactMap { tok in
            guard !conditionalFallbackExcluded.contains(tok) else { return nil }
            return normalizedParticipantPronoun(tok) ?? tok
        }
    }

    private static func extractCoordinatedCondGroups(from rawSlices: [[String]]) -> [[String]] {
        var groups: [[String]] = []
        for slice in rawSlices {
            for subSlice in slice.split(whereSeparator: { $0 == "and" || $0 == "or" }) {
                let substantive = conditionalSubstantiveTokens(subSlice)
                if !substantive.isEmpty {
                    groups.append(substantive)
                }
            }
        }
        return groups.count >= 2 ? groups : []
    }

    private static func conditionalEditDistanceAtMostOne(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs)
        let b = Array(rhs)
        if abs(a.count - b.count) > 1 { return false }
        var i = 0
        var j = 0
        var edits = 0
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                i += 1
                j += 1
                continue
            }
            edits += 1
            if edits > 1 { return false }
            if a.count > b.count {
                i += 1
            } else if b.count > a.count {
                j += 1
            } else {
                i += 1
                j += 1
            }
        }
        if i < a.count || j < b.count {
            edits += 1
        }
        return edits <= 1
    }

    private static func conditionalTokensMatchLoosely(_ rawTok: String, _ candTok: String) -> Bool {
        if rawTok == candTok { return true }
        if rawTok.count >= 5, candTok.count >= 5 {
            let sharedPrefix = zip(rawTok, candTok).prefix(while: { $0 == $1 }).count
            if sharedPrefix >= 4 { return true }
            return conditionalEditDistanceAtMostOne(rawTok, candTok)
        }
        return rawTok.count >= 4 && candTok.count >= 4 && conditionalEditDistanceAtMostOne(rawTok, candTok)
    }

    private static func parseConditionalCue(tokens: [String], idx: Int, isCandidate: Bool) -> CueScan {
        let cur = tokens[idx]
        let next: String? = (idx + 1 < tokens.count) ? tokens[idx + 1] : nil
        let next2: String? = (idx + 2 < tokens.count) ? tokens[idx + 2] : nil
        if cur == "as", next == "long", next2 == "as" {
            return .cue(3, .positive, true, false)
        }
        if cur == "once", next == "again" {
            return .skip(2)
        }
        if let next,
           (cur == "once" && next == "more") || (cur == "if" && next == "anything"),
           !tokens[(idx + 2)...].contains(where: { isConditionalSubstantiveToken($0) }) {
            return .skip(2)
        }
        if let next {
            switch (cur, next) {
            case ("only", "after"), ("only", "once"):
                return .cue(2, .after, true, false)
            case ("only", "before"):
                return .cue(2, .before, true, false)
            case ("only", "until"):
                return .cue(2, .until, true, false)
            case ("only", "if"):
                return .cue(2, .positive, true, false)
            case ("only", "when"):
                return .cue(2, .when, true, false)
            case ("prior", "to"):
                return .cue(2, .before, true, false)
            case ("subject", "to"),
                ("provided", "that"),
                ("assuming", "that"),
                ("in", "case"),
                ("contingent", "on"),
                ("contingent", "upon"):
                return .cue(2, .positive, true, false)
            case ("except", "if"), ("except", "when"):
                return .cue(2, .negative, true, false)
            default:
                break
            }
        }
        switch cur {
        case "unless", "except":
            return .cue(1, .negative, true, false)
        case "until":
            return .cue(1, .until, true, false)
        case "before":
            return .cue(1, .before, false, false)
        case "pending":
            return .cue(1, .after, true, false)
        case "after":
            return .cue(1, .after, false, false)
        case "if":
            return .cue(1, .positive, false, false)
        case "when":
            return .cue(1, .when, false, false)
        case "once":
            return .cue(1, .after, false, false)
        default:
            if isCandidate {
                switch cur {
                case "following", "upon":
                    return .cue(1, .after, true, true)
                case "without":
                    return .cue(1, .negative, true, true)
                case "provided", "assuming", "contingent", "requires", "requiring":
                    return .cue(1, .positive, true, true)
                case "whenever":
                    return .cue(1, .when, true, true)
                default:
                    return .none
                }
            }
            return .none
        }
    }

    private static func startsWithCoordinator(_ seg: [String]) -> Bool {
        guard let first = seg.first else { return false }
        return first == "and" || first == "but" || first == "or" || first == "so"
    }

    private static func actionTokensContainInterior(_ tokens: [String], word: String) -> Bool {
        let start = startsWithCoordinator(tokens) ? 1 : 0
        guard start < tokens.count else { return false }
        return tokens[start...].contains(word)
    }

    private static func nearestNonConditionalActionIndex(
        segVecs: [[String]],
        nonCondSegments: [Int],
        segIdx: Int,
        pos: Int
    ) -> Int? {
        let isLeading = segIdx == 0 || (pos > 0 && startsWithCoordinator(segVecs[segIdx]))
        let forwardNonCoord = {
            nonCondSegments.first { idx in idx > segIdx && !startsWithCoordinator(segVecs[idx]) }
        }
        let backward = {
            nonCondSegments.last { idx in idx < segIdx }
        }
        if isLeading {
            return forwardNonCoord()
                ?? backward()
                ?? nonCondSegments.min(by: { abs($0 - segIdx) < abs($1 - segIdx) })
        }
        return backward()
            ?? forwardNonCoord()
            ?? nonCondSegments.min(by: { abs($0 - segIdx) < abs($1 - segIdx) })
    }

    private static func normalizeLeadingSTTIll(_ tokens: [String]) -> [String] {
        var normalized = tokens
        for idx in normalized.indices where normalized[idx] == "ill" {
            guard idx + 1 < normalized.count else { continue }
            let validLead = idx == 0 || conditionalIllLeadTokens.contains(normalized[idx - 1])
            let follower = normalized[idx + 1]
            if validLead && !conditionalIllAdjectiveFollowers.contains(follower) {
                normalized[idx] = "i'll"
            }
        }
        return normalized
    }

    private static func extractConditionalClauses(from text: String, isCandidate: Bool) -> [ConditionalClause] {
        var clauses: [ConditionalClause] = []
        for (sentenceIndex, sentence) in splitConditionalSentences(text).enumerated() {
            var segVecs: [[String]] = stripNumericGroupingCommas(sentence)
                .split(whereSeparator: { conditionalSegmentPunctuation.contains($0) })
                .map { normalizeLeadingSTTIll(tokenizeConditionalWords(String($0))) }
                .filter { !$0.isEmpty }
            if !isCandidate {
                segVecs = trimSegmentsAfterSelfCorrection(segVecs)
            }
            guard !segVecs.isEmpty else { continue }
            var segCues: [[(pos: Int, cueLen: Int, sense: ConditionalSense, isRestrictive: Bool, isCandidateOnly: Bool)]] = []
            segCues.reserveCapacity(segVecs.count)
            var nonCondSegments: [Int] = []

            for (segIdx, segTokens) in segVecs.enumerated() {
                var cues: [(pos: Int, cueLen: Int, sense: ConditionalSense, isRestrictive: Bool, isCandidateOnly: Bool)] = []
                var i = 0
                while i < segTokens.count {
                    switch parseConditionalCue(tokens: segTokens, idx: i, isCandidate: isCandidate) {
                    case let .cue(cueLen, sense, isRestrictive, isCandidateOnly):
                        cues.append((i, cueLen, sense, isRestrictive, isCandidateOnly))
                        i += cueLen
                    case let .skip(skipLen):
                        i += skipLen
                    case .none:
                        i += 1
                    }
                }
                if cues.isEmpty {
                    nonCondSegments.append(segIdx)
                }
                segCues.append(cues)
            }

            var inheritedAction: [String] = []
            var inheritedActionRaw: [String] = []

            for (segIdx, cues) in segCues.enumerated() where !cues.isEmpty {
                let segTokens = segVecs[segIdx]
                var chainActionStart = 0
                var chainActionEnd = cues[0].pos

                for (k, cue) in cues.enumerated() {
                    let condStart = cue.pos + cue.cueLen
                    let condEnd: Int
                    let nextChain: (start: Int, end: Int)?
                    if k + 1 < cues.count {
                        let nextPos = cues[k + 1].pos
                        let splitConj = (condStart..<nextPos).reversed().first { conjIdx in
                            guard segTokens[conjIdx] == "and" || segTokens[conjIdx] == "but" else {
                                return false
                            }
                            let leftHasCond = segTokens[condStart..<conjIdx].contains(where: {
                                isConditionalSubstantiveToken($0)
                            }) || ((cue.isRestrictive || isCandidate)
                                && !conditionalFallbackTokens(segTokens[condStart..<conjIdx]).isEmpty)
                            let rightHasContent = segTokens[(conjIdx + 1)..<nextPos].contains(where: {
                                isConditionalSubstantiveToken($0)
                            })
                            return leftHasCond && rightHasContent
                        }
                        if let conjIdx = splitConj {
                            condEnd = conjIdx
                            nextChain = (conjIdx + 1, nextPos)
                        } else {
                            condEnd = nextPos
                            nextChain = nil
                        }
                    } else {
                        condEnd = segTokens.count
                        nextChain = nil
                    }

                    var condSubstantive = conditionalSubstantiveTokens(segTokens[condStart..<condEnd])
                    var localAction = conditionalSubstantiveTokens(
                        segTokens[chainActionStart..<chainActionEnd]
                    )
                    var localActionRawTokens = Array(segTokens[chainActionStart..<chainActionEnd])
                    var absorbedSegIndices: Set<Int> = []
                    if k + 1 == cues.count {
                        var nextIdx = segIdx + 1
                        while nextIdx < segVecs.count, segCues[nextIdx].isEmpty {
                            if segVecs[nextIdx].first == "or" {
                                condSubstantive.append(
                                    contentsOf: conditionalSubstantiveTokens(segVecs[nextIdx][...])
                                )
                                absorbedSegIndices.insert(nextIdx)
                                nextIdx += 1
                            } else if segVecs[nextIdx].first == "and",
                                      cue.isRestrictive || isCandidate,
                                      let condPredicate = condSubstantive.last,
                                      condSubstantive.count >= 2
                                        || segTokens[condStart..<condEnd].contains(where: {
                                            normalizedParticipantPronoun($0) != nil
                                        }),
                                      conditionalSubstantiveTokens(segVecs[nextIdx][...]).contains(where: {
                                          conditionalTokensMatchLoosely(condPredicate, $0)
                                      }) {
                                condSubstantive.append(
                                    contentsOf: conditionalSubstantiveTokens(segVecs[nextIdx][...])
                                )
                                absorbedSegIndices.insert(nextIdx)
                                nextIdx += 1
                            } else if !localAction.isEmpty, !startsWithCoordinator(segVecs[nextIdx]) {
                                var scanIdx = nextIdx + 1
                                while scanIdx < segVecs.count,
                                      segCues[scanIdx].isEmpty,
                                      !startsWithCoordinator(segVecs[scanIdx]) {
                                    scanIdx += 1
                                }
                                if scanIdx < segVecs.count,
                                   segCues[scanIdx].isEmpty,
                                   let firstTok = segVecs[scanIdx].first,
                                   firstTok == "and" || firstTok == "or" {
                                    for absIdx in nextIdx...scanIdx {
                                        condSubstantive.append(
                                            contentsOf: conditionalSubstantiveTokens(segVecs[absIdx][...])
                                        )
                                        absorbedSegIndices.insert(absIdx)
                                    }
                                    nextIdx = scanIdx + 1
                                } else {
                                    break
                                }
                            } else {
                                break
                            }
                        }
                    }
                    var condRawTokens = Array(segTokens[condStart..<condEnd])
                    var rawSlices: [[String]] = [Array(segTokens[condStart..<condEnd])]
                    for absIdx in absorbedSegIndices.sorted() {
                        condRawTokens.append(contentsOf: segVecs[absIdx])
                        rawSlices.append(segVecs[absIdx])
                    }
                    let precededByDisjunction: Bool
                    let precededByConjunction: Bool
                    if k == 0 {
                        precededByDisjunction = segTokens.first == "or"
                            || (cue.pos > 0 && segTokens[cue.pos - 1] == "or")
                        precededByConjunction = segTokens.first == "and"
                            || (cue.pos > 0 && segTokens[cue.pos - 1] == "and")
                    } else {
                        let prevEnd = cues[k - 1].pos + cues[k - 1].cueLen
                        precededByDisjunction = (cue.pos > 0 && segTokens[cue.pos - 1] == "or")
                            || (cue.pos >= 2 && cue.pos - 2 >= prevEnd && segTokens[cue.pos - 2] == "or")
                        precededByConjunction = (cue.pos > 0 && segTokens[cue.pos - 1] == "and")
                            || (cue.pos >= 2 && cue.pos - 2 >= prevEnd && segTokens[cue.pos - 2] == "and")
                    }
                    let coordinatedCondGroups = (condRawTokens.contains("and") || condRawTokens.contains("or"))
                        ? extractCoordinatedCondGroups(from: rawSlices)
                        : []
                    var usedRestrictiveFallback = false
                    if condSubstantive.isEmpty, cue.isRestrictive || isCandidate {
                        condSubstantive = conditionalFallbackTokens(segTokens[condStart..<condEnd])
                        for absIdx in absorbedSegIndices.sorted() {
                            condSubstantive.append(contentsOf: conditionalFallbackTokens(segVecs[absIdx][...]))
                        }
                        usedRestrictiveFallback = !condSubstantive.isEmpty
                    }
                    if !condSubstantive.isEmpty {
                        var usedInheritedAction = false
                        if localAction.isEmpty {
                            let availableNonCond = nonCondSegments.filter {
                                !absorbedSegIndices.contains($0)
                            }
                            if let targetIdx = nearestNonConditionalActionIndex(
                                segVecs: segVecs,
                                nonCondSegments: availableNonCond,
                                segIdx: segIdx,
                                pos: cue.pos
                            ) {
                                localAction = conditionalSubstantiveTokens(segVecs[targetIdx][...])
                                localActionRawTokens.append(contentsOf: segVecs[targetIdx])
                            } else if precededByDisjunction || precededByConjunction,
                                      localActionRawTokens.isEmpty || startsWithCoordinator(localActionRawTokens),
                                      !inheritedActionRaw.isEmpty {
                                localAction = inheritedAction
                                localActionRawTokens.append(contentsOf: inheritedActionRaw)
                                usedInheritedAction = true
                            }
                        }
                        if !usedInheritedAction,
                           !localAction.isEmpty || (!localActionRawTokens.isEmpty && !startsWithCoordinator(localActionRawTokens)) {
                            inheritedAction = localAction
                            inheritedActionRaw = localActionRawTokens
                        }
                        var otherInSentence: [String] = []
                        for (otherSegIdx, otherSeg) in segVecs.enumerated() {
                            if otherSegIdx != segIdx {
                                if !absorbedSegIndices.contains(otherSegIdx) {
                                    otherInSentence.append(contentsOf: conditionalSubstantiveTokens(otherSeg[...]))
                                }
                            } else {
                                otherInSentence.append(contentsOf: conditionalSubstantiveTokens(otherSeg[..<cue.pos]))
                                if condEnd < otherSeg.count {
                                    otherInSentence.append(contentsOf: conditionalSubstantiveTokens(otherSeg[condEnd...]))
                                }
                            }
                        }
                        clauses.append(ConditionalClause(
                            sentenceIndex: sentenceIndex,
                            sense: cue.sense,
                            isRestrictive: cue.isRestrictive,
                            isCandidateOnlyCue: cue.isCandidateOnly,
                            cueToken: segTokens[cue.pos],
                            precededByDisjunction: precededByDisjunction,
                            precededByConjunction: precededByConjunction,
                            actionSubstantive: localAction,
                            actionRawTokens: localActionRawTokens,
                            condSubstantive: condSubstantive,
                            condRawTokens: condRawTokens,
                            coordinatedCondGroups: coordinatedCondGroups,
                            otherInSentence: otherInSentence,
                            usedRestrictiveFallback: usedRestrictiveFallback
                        ))
                    }

                    if let nextChain {
                        chainActionStart = nextChain.start
                        chainActionEnd = nextChain.end
                    }
                }
            }
        }
        return clauses
    }

    private static let conditionalSentenceBoundaries: Set<Character> = [
        ".", "!", "?", ";", "\n", "\r", "\r\n",
    ]

    private static let conditionalSegmentPunctuation: Set<Character> = [
        ",", ":", "\u{2014}", "\u{2013}",
    ]

    private static let conditionalHonorifics: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st",
    ]

    private static let conditionalFallbackExcluded: Set<String> = [
        "um", "uh", "erm", "uhh", "umm", "hmm", "and", "or", "but",
    ]

    private static let conditionalParticipantPronouns: Set<String> = [
        "i", "me", "my", "mine", "myself",
        "we", "us", "our", "ours", "ourselves",
        "you", "your", "yours", "yourself", "yourselves",
        "he", "him", "his", "himself",
        "she", "her", "hers", "herself",
        "they", "them", "their", "theirs", "themselves",
    ]

    private static let conditionalPersonalSubjectPronouns: Set<String> = [
        "i", "we", "you", "he", "she", "they",
    ]

    private static let conditionalThirdPersonPronouns: Set<String> = [
        "he", "him", "his", "himself",
        "she", "her", "hers", "herself",
        "they", "them", "their", "theirs", "themselves",
    ]

    private static let conditionalObjectPronounVerbs: Set<String> = [
        "tell", "told", "telling", "let", "give", "gave",
        "ask", "asked", "inform", "notify", "advise",
        "remind", "instruct", "direct",
    ]

    private static let conditionalActionObjectTriggers: Set<String> = [
        "send", "sent", "email", "call", "text", "message",
        "pay", "show", "update", "thank", "help", "ping",
        "to", "for", "with", "from", "about", "of",
    ]

    private static let conditionalDiaryDropVerbs: Set<String> = [
        "need", "needed", "want", "wanted", "have", "had", "got",
        "think", "thought", "hope", "hoped", "plan", "planned",
        "going", "gonna", "trying", "tried", "wish", "prefer",
        "expect", "believe", "guess", "suppose", "assume",
        "figure", "figured", "forget", "forgot", "remember", "remembered",
    ]

    private static let conditionalParticipantCoordinators: Set<String> = [
        "and", "or", "nor", "either", "both", "neither",
    ]

    private static let conditionalObjectListFollowers: Set<String> = [
        "to", "for", "with", "from", "about", "of", "by", "at", "on", "in",
        "via", "before", "after", "until", "during", "through", "without",
        "the", "a", "an", "this", "that", "these", "those", "my", "our",
        "his", "her", "their",
    ]

    private static let conditionalObjectListTrailingAdverbs: Set<String> = [
        "today", "tomorrow", "tonight", "now", "soon", "later",
        "immediately", "directly", "first", "next", "again", "too",
        "instead", "please", "asap", "here", "there",
    ]

    private static let conditionalIllLeadTokens: Set<String> = [
        "and", "or", "but", "then", "if", "when", "once", "unless",
        "until", "after", "before", "that", "um", "uh", "erm", "uhh",
        "umm", "hmm", "well", "okay", "hey", "yeah",
    ]

    private static let conditionalIllAdjectiveFollowers: Set<String> = [
        "health", "effect", "effects", "will", "advised", "equipped",
        "suited", "fated", "conceived", "tempered", "mannered", "gotten",
        "timed", "treated", "treatment", "humor", "humour", "feeling",
        "feelings", "and", "or", "but", "if", "when", "once", "unless",
        "until", "after", "before",
    ]

    private static let conditionalSpokenNumberValues: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "ten": "10", "eleven": "11", "twelve": "12", "thirteen": "13",
        "fourteen": "14", "fifteen": "15", "sixteen": "16", "seventeen": "17",
        "eighteen": "18", "nineteen": "19", "twenty": "20", "thirty": "30",
        "forty": "40", "fifty": "50", "sixty": "60", "seventy": "70",
        "eighty": "80", "ninety": "90",
    ]

    private static let conditionalSpokenIntValues: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
        "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
        "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30,
        "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
        "eighty": 80, "ninety": 90,
    ]

    private static let conditionalPronominalOnePreceders: Set<String> = [
        "no", "the", "this", "that", "which", "another", "new", "old", "other",
    ]

    private static let conditionalCueStartWords: Set<String> = [
        "if", "when", "once", "unless", "until", "before", "after", "except",
        "only", "pending", "prior", "subject", "provided", "assuming",
        "contingent", "in", "as",
    ]

    private static let conditionalTrailingPredicateTokens: Set<String> = [
        "approve", "approves", "approved", "approval",
        "confirm", "confirms", "confirmed", "confirmation",
        "sign", "signs", "signed", "signoff",
        "agree", "agrees", "agreed", "agreement",
        "consent", "consents", "consented",
        "accept", "accepts", "accepted",
        "pass", "passes", "passed",
        "fail", "fails", "failed",
        "object", "objects", "objected",
        "cancel", "cancels", "canceled", "cancelled",
        "give", "gives", "gave", "given",
        "written", "writing", "verbally", "verbal", "email",
        "first", "before", "today", "tomorrow", "ahead", "ready", "done",
        "complete", "completed", "finish", "finishes", "finished",
        "clear", "clears", "cleared", "ok", "okay",
    ]

    private static let conditionalActionSplitBoundaryWords: Set<String> = [
        "and", "or", "but", "nor", "to", "that", "which", "who", "whom", "whose",
        "whether", "for", "of", "from", "by", "with", "without", "about",
        "into", "onto", "as", "than", "not", "never", "no",
    ]

    private static let conditionalIndependentActionStarters: Set<String> = [
        "please", "let's", "lets",
        "i", "i'm", "i'll", "i've", "i'd",
        "we", "we're", "we'll", "we've", "we'd",
        "you", "you're", "you'll", "you've", "you'd",
        "they", "they're", "they'll",
        "he", "he's", "he'll",
        "she", "she's", "she'll",
    ]

    private static let conditionalStopwords: Set<String> = [
        "um", "uh", "erm", "uhh", "umm", "hmm", "so", "basically", "actually",
        "just", "really", "quickly", "probably", "possibly", "maybe", "please",
        "well", "okay", "like", "kind", "sort", "wanted", "want", "say",
        "saying", "tell", "let", "know", "going", "gonna", "ahead", "think",
        "guess", "mean", "get", "got", "make", "makes", "sure", "yeah",
        "hey", "hello", "the", "and", "for", "that", "this", "with", "from",
        "what", "who", "how", "why", "you", "your", "our", "their", "his",
        "her", "its", "they", "them", "she", "him", "are", "was", "were",
        "been", "being", "have", "has", "had", "does", "did", "will",
        "would", "can", "could", "should", "may", "might", "must", "shall",
        "into", "onto", "about", "here", "there", "then", "now", "very",
        "quite", "also", "too", "all", "any", "some", "such", "than",
        "not", "don't", "doesn't", "didn't", "won't", "can't", "isn't",
        "aren't", "wasn't", "weren't", "let's", "i'm", "i'll", "i've",
        "i'd", "we're", "we'll", "we've", "we'd", "you're", "you'll",
        "you've", "you'd", "he's", "he'll", "he'd", "she's", "she'll",
        "she'd", "they're", "they'll", "they've", "they'd", "possible",
        "needed", "chance", "sense", "mind", "works",
        "alright", "lets", "heres", "whats", "thats", "theres",
        "here's", "what's", "that's", "there's",
        "cant", "dont", "wont", "didnt", "doesnt",
        "isnt", "arent", "wasnt", "werent",
    ]
}
