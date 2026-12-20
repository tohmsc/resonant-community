import Foundation

/// Keeps completed words when their audio leaves the bounded preview window.
/// Only words in the overlapping window remain replaceable by later inference.
/// Text history is inexpensive; retaining its PCM or decoder jobs is not.
struct DictationPreviewTranscript {
    private struct Word {
        var text: String
        let start: Double
        var end: Double
    }

    private var confirmed: String
    private var confirmedWords: [Word] = []
    private var confirmedThrough = -Double.infinity
    private var pending: [Word] = []

    init(initialConfirmed: String = "") {
        self.confirmed = initialConfirmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var text: String {
        let pendingText = pending.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !confirmed.isEmpty else { return pendingText }
        guard !pendingText.isEmpty else { return confirmed }
        let needsSpace = CohereTranscribe2Adapter.shouldInsertSpace(between: confirmed, and: pendingText)
        return needsSpace ? "\(confirmed) \(pendingText)" : "\(confirmed)\(pendingText)"
    }

    mutating func update(tokens: [TranscriptTokenTiming], windowStart: Double) -> String {
        var words: [Word] = []
        for token in tokens where token.startTime.isFinite && token.endTime.isFinite && !token.token.isEmpty {
            let start = windowStart + token.startTime
            let end = windowStart + token.endTime
            let startsNewWord = words.isEmpty
                || token.token.first?.isWhitespace == true
                || (token.token.first.map(CohereTranscribe2Adapter.isCJKCharacter) ?? false)
            if startsNewWord {
                words.append(Word(text: token.token, start: start, end: end))
            } else {
                // Keep subword pieces and punctuation with their whole word,
                // including when the next audio window cuts through that word.
                words[words.count - 1].text += token.token
                words[words.count - 1].end = max(words[words.count - 1].end, end)
            }
        }
        // A silence/failed hypothesis must not erase the displayed history.
        guard !words.isEmpty else { return text }

        for word in pending.prefix(while: { $0.start < windowStart }) {
            appendConfirmedWord(word)
        }
        // Audio times distinguish overlapping words from real repeated speech.
        // Retain a complete old word crossing the boundary, not its new fragment.
        pending = words.filter { $0.start >= confirmedThrough }
        return text
    }

    /// Drops preview words starting before `cutTimeSeconds` (now committed by authoritative ASR),
    /// retaining timestamped words after the cut so forced mid-speech splits never erase live text.
    mutating func dropWords(before cutTimeSeconds: Double) {
        let remainingConfirmed = confirmedWords.filter { $0.start >= cutTimeSeconds }
        let remainingPending = pending.filter { $0.start >= cutTimeSeconds }
        confirmed = ""
        confirmedWords = []
        confirmedThrough = cutTimeSeconds
        for word in remainingConfirmed {
            appendConfirmedWord(word)
        }
        pending = remainingPending
    }

    private mutating func appendConfirmedWord(_ word: Word) {
        confirmedWords.append(word)
        let value = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            let needsSpace = !confirmed.isEmpty
                && CohereTranscribe2Adapter.shouldInsertSpace(between: confirmed, and: value)
            confirmed += (needsSpace ? " " : "") + value
        }
        confirmedThrough = max(confirmedThrough, word.end)
    }
}
