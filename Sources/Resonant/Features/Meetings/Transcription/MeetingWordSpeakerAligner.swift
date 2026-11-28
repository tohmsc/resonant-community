import Foundation

/// Aligns word-level ASR timestamps with continuous speaker probabilities and
/// splits multi-speaker VAD segments along natural word/turn boundaries via
/// Viterbi decoding.
enum MeetingWordSpeakerAligner {

    private static let minimumWordEvidenceScore: Float = 0.25

    struct AlignedTurn: Sendable, Equatable {
        let text: String
        let speaker: MeetingSpeaker
        let start: TimeInterval
        let end: TimeInterval
        let words: [MeetingTranscribedWord]
    }

    /// Reconciles backend-produced word timings against the displayed transcript
    /// text so punctuation and casing remain intact while timestamps stay bounded
    /// and monotonic within `[0, duration]`.
    static func alignWords(
        text: String,
        rawWords: [MeetingTranscribedWord],
        duration: TimeInterval
    ) -> [MeetingTranscribedWord] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !rawWords.isEmpty else { return [] }

        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }

        let chosenTexts: [String]
        if tokens.count == rawWords.count {
            chosenTexts = tokens
        } else {
            let normalizedTokens = normalizeForComparison(tokens.joined(separator: " "))
            let normalizedRaw = normalizeForComparison(rawWords.map(\.text).joined(separator: " "))
            guard !normalizedTokens.isEmpty, normalizedTokens == normalizedRaw else {
                // Token counts diverged (for example contractions or punctuation splits).
                // Keep rawWords if they faithfully cover the same words so alignment still works.
                return []
            }
            chosenTexts = rawWords.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        }

        var result: [MeetingTranscribedWord] = []
        result.reserveCapacity(chosenTexts.count)
        var previousEnd: TimeInterval = 0

        for (index, wordText) in chosenTexts.enumerated() {
            let raw = rawWords[index]
            let cleanText = wordText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanText.isEmpty else { continue }

            var start = raw.startOffset.isFinite ? raw.startOffset : previousEnd
            var end = raw.endOffset.isFinite ? raw.endOffset : start
            if safeDuration > 0 {
                start = min(safeDuration, max(0, start))
                end = min(safeDuration, max(start, end))
            } else {
                start = max(0, start)
                end = max(start, end)
            }
            if start < previousEnd {
                start = previousEnd
            }
            if end < start {
                end = start
            }
            previousEnd = end
            result.append(MeetingTranscribedWord(text: cleanText, startOffset: start, endOffset: end))
        }

        return result
    }

    /// Splits a transcribed utterance whose `words` have absolute timeline offsets
    /// into one or more speaker-attributed turns using Viterbi dynamic programming.
    static func splitIntoTurns(
        text: String,
        words: [MeetingTranscribedWord],
        segmentStart: TimeInterval,
        segmentEnd: TimeInterval,
        fallback: MeetingSpeaker,
        speakerScores: (_ start: Float, _ end: Float) -> [MeetingSpeaker: Float]
    ) -> [AlignedTurn] {
        let clampedStart = segmentStart
        let clampedEnd = max(segmentStart, segmentEnd)
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedText.isEmpty else { return [] }
        guard words.count >= 2 else {
            let scores = queryScores(from: clampedStart, to: clampedEnd, using: speakerScores)
            let chosen = bestSpeaker(in: scores) ?? fallback
            return [AlignedTurn(
                text: trimmedText,
                speaker: chosen,
                start: clampedStart,
                end: clampedEnd,
                words: words
            )]
        }

        // Collect per-word raw scores across a minimum +-50 ms window so point-like
        // CTC tokens still capture surrounding diarizer frames.
        var perWordRawScores: [[MeetingSpeaker: Float]] = []
        perWordRawScores.reserveCapacity(words.count)
        var candidateSet = Set<MeetingSpeaker>()

        for word in words {
            let scores = queryScores(from: word.startOffset, to: word.endOffset, using: speakerScores)
                .filter { $0.value >= minimumWordEvidenceScore }
            perWordRawScores.append(scores)
            for (speaker, score) in scores where score >= minimumWordEvidenceScore {
                candidateSet.insert(speaker)
            }
        }

        guard !candidateSet.isEmpty else {
            let wholeScores = queryScores(from: clampedStart, to: clampedEnd, using: speakerScores)
                .filter { $0.value >= minimumWordEvidenceScore }
            let chosen = bestSpeaker(in: wholeScores) ?? fallback
            return [AlignedTurn(
                text: trimmedText,
                speaker: chosen,
                start: clampedStart,
                end: clampedEnd,
                words: words
            )]
        }

        let candidates = candidateSet.sorted { lhs, rhs in
            speakerSortKey(lhs) < speakerSortKey(rhs)
        }
        if candidates.count == 1, let onlySpeaker = candidates.first {
            return [AlignedTurn(
                text: trimmedText,
                speaker: onlySpeaker,
                start: words.first?.startOffset ?? clampedStart,
                end: words.last?.endOffset ?? clampedEnd,
                words: words
            )]
        }

        // Normalize relative distributions across active candidates and scale by
        // absolute confidence so weak acoustic leaks (< 0.45) cannot match a switch
        // penalty and fabricate phantom turns.
        let wordCount = words.count
        let speakerCount = candidates.count
        var emissions = [[Double]](
            repeating: [Double](repeating: 0, count: speakerCount),
            count: wordCount
        )

        for wordIndex in 0..<wordCount {
            let raw = perWordRawScores[wordIndex]
            let total = raw.values.reduce(0, +)
            let maxScore = raw.values.max() ?? 0
            guard total > 0, maxScore > 0 else { continue }
            let confidence = Double(min(1.0, maxScore / 0.45))
            for speakerIndex in 0..<speakerCount {
                let score = raw[candidates[speakerIndex]] ?? 0
                emissions[wordIndex][speakerIndex] = (Double(score / total)) * confidence
            }
        }

        // Viterbi DP maximizing sum(emissions) - sum(switchPenalty).
        var dp = [[Double]](
            repeating: [Double](repeating: -.infinity, count: speakerCount),
            count: wordCount
        )
        var backpointer = [[Int]](
            repeating: [Int](repeating: 0, count: speakerCount),
            count: wordCount
        )

        for s in 0..<speakerCount {
            dp[0][s] = emissions[0][s]
        }

        for i in 1..<wordCount {
            let penalty = switchPenalty(previous: words[i - 1], current: words[i])
            for curr in 0..<speakerCount {
                let emission = emissions[i][curr]
                var bestScore = -Double.infinity
                var bestPrev = 0
                for prev in 0..<speakerCount {
                    let candidateScore = dp[i - 1][prev] + emission - (prev == curr ? 0 : penalty)
                    if candidateScore > bestScore {
                        bestScore = candidateScore
                        bestPrev = prev
                    }
                }
                dp[i][curr] = bestScore
                backpointer[i][curr] = bestPrev
            }
        }

        var path = [Int](repeating: 0, count: wordCount)
        var bestLastScore = -Double.infinity
        var bestLastState = 0
        for s in 0..<speakerCount {
            if dp[wordCount - 1][s] > bestLastScore {
                bestLastScore = dp[wordCount - 1][s]
                bestLastState = s
            }
        }
        path[wordCount - 1] = bestLastState
        for i in stride(from: wordCount - 1, through: 1, by: -1) {
            path[i - 1] = backpointer[i][path[i]]
        }

        // Post-Viterbi smoothing: absorb isolated 1-word interior islands that lack
        // a punctuation boundary and have only weak emission support.
        if wordCount >= 3 {
            for i in 1..<(wordCount - 1) {
                let prev = path[i - 1]
                let curr = path[i]
                let next = path[i + 1]
                if prev == next && curr != prev {
                    let hasBoundary = endsSentence(words[i - 1].text)
                        || endsClause(words[i - 1].text)
                        || endsSentence(words[i].text)
                    let margin = emissions[i][curr] - emissions[i][prev]
                    if !hasBoundary && margin < 0.30 {
                        path[i] = prev
                    }
                }
            }
        }

        // Group consecutive words assigned to the same speaker into turns.
        var turns: [AlignedTurn] = []
        var runStartIndex = 0
        for i in 1...wordCount {
            let isEnd = (i == wordCount) || (path[i] != path[runStartIndex])
            guard isEnd else { continue }

            let slice = Array(words[runStartIndex..<i])
            let speaker = candidates[path[runStartIndex]]
            let turnText = slice.map(\.text).joined(separator: " ")
            let turnStart = slice.first?.startOffset ?? clampedStart
            let turnEnd = slice.last?.endOffset ?? clampedEnd
            turns.append(AlignedTurn(
                text: turnText,
                speaker: speaker,
                start: turnStart,
                end: max(turnStart, turnEnd),
                words: slice
            ))
            runStartIndex = i
        }

        return turns
    }

    // MARK: - Private Helpers

    private static func queryScores(
        from start: TimeInterval,
        to end: TimeInterval,
        using speakerScores: (_ start: Float, _ end: Float) -> [MeetingSpeaker: Float]
    ) -> [MeetingSpeaker: Float] {
        let duration = end - start
        if duration >= 0.08 {
            return speakerScores(Float(start), Float(end))
        }
        let mid = (start + end) * 0.5
        let qStart = Float(max(0, mid - 0.05))
        let qEnd = Float(max(Double(qStart) + 0.10, mid + 0.05))
        return speakerScores(qStart, qEnd)
    }

    private static func switchPenalty(
        previous: MeetingTranscribedWord,
        current: MeetingTranscribedWord
    ) -> Double {
        let gap = max(0, current.startOffset - previous.endOffset)
        if endsSentence(previous.text) || gap >= 0.30 {
            return 0.18
        }
        if endsClause(previous.text) || gap >= 0.15 {
            return 0.38
        }
        return 0.72
    }

    private static func endsSentence(_ word: String) -> Bool {
        guard let last = word.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return last == "." || last == "?" || last == "!" || last == "…"
    }

    private static func endsClause(_ word: String) -> Bool {
        guard let last = word.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return last == "," || last == ";" || last == ":" || last == "—" || last == "-"
    }

    private static func bestSpeaker(in scores: [MeetingSpeaker: Float]) -> MeetingSpeaker? {
        scores.filter { $0.value >= minimumWordEvidenceScore }
            .max { lhs, rhs in
                lhs.value != rhs.value
                    ? lhs.value < rhs.value
                    : speakerSortKey(lhs.key) > speakerSortKey(rhs.key)
            }?
            .key
    }

    private static func speakerSortKey(_ speaker: MeetingSpeaker) -> (Int, Int, String) {
        switch speaker {
        case .you:
            return (0, 0, "")
        case .them:
            return (1, 0, "")
        case .participant(let id):
            if let index = MeetingSpeaker.participantIndex(for: id) {
                return (2, index, id)
            }
            return (3, Int.max, id)
        }
    }

    private static func normalizeForComparison(_ value: String) -> String {
        value.lowercased()
            .components(separatedBy: .alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
