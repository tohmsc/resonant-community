import Foundation

/// Where a live utterance came from: its channel and its span on that
/// channel's timeline. The transcription engine records one per utterance.
struct MeetingUtteranceSpan: Sendable, Equatable {
    let utteranceID: UUID?
    let channel: MeetingAudioRecorder.Channel
    let text: String
    let timestamp: Date
    let start: TimeInterval
    let end: TimeInterval
    let words: [MeetingTranscribedWord]

    init(
        utteranceID: UUID? = nil,
        channel: MeetingAudioRecorder.Channel,
        text: String,
        timestamp: Date,
        start: TimeInterval,
        end: TimeInterval,
        words: [MeetingTranscribedWord] = []
    ) {
        self.utteranceID = utteranceID
        self.channel = channel
        self.text = text
        self.timestamp = timestamp
        self.start = start
        self.end = end
        self.words = words
    }
}

/// Replaces live speaker labels with the meeting's finished diarization
/// timeline once the meeting ends.
///
/// Live labels were chosen while later audio was still unheard. In Room Mode
/// they came from Sortformer instead. The finished timeline covers the whole
/// channel, so its slots are stable for the entire meeting.
enum MeetingSpeakerRelabeler {

    struct RelabelResult: Sendable {
        let utterances: [MeetingUtterance]
        /// Maps raw diarizer speaker keys (e.g. `"S1"`, `"3"`) to canonical
        /// storage keys (e.g. `"participant:SPEAKER_0"`, `"you"`).
        let rawKeyToStorageKey: [String: String]
        /// Channel-relative `[start, end)` speech spans collected per final
        /// storage key (used by downstream UI-correlation & voiceprint quality checks).
        let channelSpansByStorageKey: [String: [(start: TimeInterval, end: TimeInterval)]]
    }

    /// ISO 8601 persistence drops fractional seconds, so a stored utterance's
    /// timestamp can be up to a second before the live one.
    static let timestampTolerance: TimeInterval = 1.5

    /// - Parameters:
    ///   - utterances: The session transcript, as persisted.
    ///   - spans: What the engine recorded for each live utterance.
    ///   - channel: The channel the timeline covers.
    ///   - keepsYou: Room Mode. The one slot that live Voice ID mostly labeled
    ///     "You" keeps that label.
    ///   - dominantSpeaker: Slot that spoke most in a channel-timeline range.
    static func relabel(
        utterances: [MeetingUtterance],
        spans: [MeetingUtteranceSpan],
        channel: MeetingAudioRecorder.Channel,
        keepsYou: Bool,
        dominantSpeaker: (_ start: Float, _ end: Float) -> Int?
    ) -> [MeetingUtterance] {
        let matched = matchSpans(utterances: utterances, spans: spans, isOnlineCall: channel == .system)
        let slots: [Int?] = matched.map { span in
            guard let span, span.channel == channel else { return nil }
            return dominantSpeaker(Float(span.start), Float(max(span.start, span.end)))
        }

        let youSlot = keepsYou ? youSlot(utterances: utterances, slots: slots, matched: matched) : nil

        // Number the remaining slots by first appearance, so the transcript
        // reads Speaker 1, 2, 3 with no gaps.
        var participantIDs: [Int: String] = [:]
        for slot in slots.compactMap({ $0 }) where slot != youSlot && participantIDs[slot] == nil {
            participantIDs[slot] = "SPEAKER_\(participantIDs.count)"
        }

        return zip(utterances, slots).map { utterance, slot in
            guard let slot else { return utterance }
            let speaker: MeetingSpeaker = slot == youSlot ? .you : .participant(id: participantIDs[slot]!)
            guard speaker != utterance.speaker else { return utterance }
            return MeetingUtterance(
                id: utterance.id,
                text: utterance.text,
                speaker: speaker,
                timestamp: utterance.timestamp,
                mediaOffsetSeconds: utterance.mediaOffsetSeconds
            )
        }
    }

    /// Relabels utterances against any finished speaker timeline (Nemotron 3 slot keys
    /// or OfflineDiarizer `"S1"`..`"Sn"` keys), splitting multi-speaker spans at word
    /// boundaries when word timings are present.
    static func relabelAndSplit(
        utterances: [MeetingUtterance],
        spans: [MeetingUtteranceSpan],
        channel: MeetingAudioRecorder.Channel,
        keepsYou: Bool,
        youSpeakerKey: String? = nil,
        speakerScores: (_ start: Float, _ end: Float) -> [String: Float]
    ) -> RelabelResult {
        let matched = matchSpans(utterances: utterances, spans: spans, isOnlineCall: channel == .system)

        struct DraftPiece {
            let sourceUtterance: MeetingUtterance
            let text: String
            let rawSpeakerKey: String?
            let timestamp: Date
            let mediaOffsetSeconds: TimeInterval?
            let spanStart: TimeInterval
            let spanEnd: TimeInterval
        }

        var draftPieces: [DraftPiece] = []
        draftPieces.reserveCapacity(utterances.count)

        for (utterance, span) in zip(utterances, matched) {
            guard let span, span.channel == channel else {
                draftPieces.append(DraftPiece(
                    sourceUtterance: utterance,
                    text: utterance.text,
                    rawSpeakerKey: nil,
                    timestamp: utterance.timestamp,
                    mediaOffsetSeconds: utterance.mediaOffsetSeconds,
                    spanStart: 0,
                    spanEnd: 0
                ))
                continue
            }

            if span.words.count >= 2 {
                let rawKeyPrefix = "RAW:"
                let turns = MeetingWordSpeakerAligner.splitIntoTurns(
                    text: utterance.text,
                    words: span.words,
                    segmentStart: span.start,
                    segmentEnd: max(span.start, span.end),
                    fallback: utterance.speaker,
                    speakerScores: { start, end in
                        let scores = speakerScores(start, end)
                        var mapped: [MeetingSpeaker: Float] = [:]
                        for (rawKey, score) in scores where score > 0 {
                            mapped[.participant(id: rawKeyPrefix + rawKey)] = score
                        }
                        return mapped
                    }
                )
                if !turns.isEmpty {
                    let isSingleTurn = turns.count == 1
                    for (turnIndex, turn) in turns.enumerated() {
                        let rawKey: String?
                        if case .participant(let id) = turn.speaker, id.hasPrefix(rawKeyPrefix) {
                            rawKey = String(id.dropFirst(rawKeyPrefix.count))
                        } else {
                            rawKey = nil
                        }
                        let delta = max(0, turn.start - span.start)
                        let turnText = isSingleTurn ? utterance.text : turn.text
                        let turnTimestamp = turnIndex == 0 ? utterance.timestamp : utterance.timestamp.addingTimeInterval(delta)
                        let turnMediaOffset = utterance.mediaOffsetSeconds.map { max(0, $0 + delta) }
                        draftPieces.append(DraftPiece(
                            sourceUtterance: utterance,
                            text: turnText,
                            rawSpeakerKey: rawKey,
                            timestamp: turnTimestamp,
                            mediaOffsetSeconds: turnMediaOffset,
                            spanStart: turn.start,
                            spanEnd: turn.end
                        ))
                    }
                    continue
                }
            }

            let scores = speakerScores(Float(span.start), Float(max(span.start, span.end)))
            let bestKey = scores
                .filter { $0.value > 0 }
                .max { lhs, rhs in lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key }?
                .key
            draftPieces.append(DraftPiece(
                sourceUtterance: utterance,
                text: utterance.text,
                rawSpeakerKey: bestKey,
                timestamp: utterance.timestamp,
                mediaOffsetSeconds: utterance.mediaOffsetSeconds,
                spanStart: span.start,
                spanEnd: max(span.start, span.end)
            ))
        }

        let resolvedYouKey: String?
        if let explicitYou = youSpeakerKey {
            resolvedYouKey = explicitYou
        } else if keepsYou {
            var youSeconds: [String: TimeInterval] = [:]
            var totalSeconds: [String: TimeInterval] = [:]
            for piece in draftPieces {
                guard let key = piece.rawSpeakerKey else { continue }
                let duration = max(piece.spanEnd - piece.spanStart, 0)
                totalSeconds[key, default: 0] += duration
                if piece.sourceUtterance.speaker == .you {
                    youSeconds[key, default: 0] += duration
                }
            }
            resolvedYouKey = youSeconds
                .filter { key, seconds in seconds > (totalSeconds[key] ?? 0) / 2 }
                .max { lhs, rhs in lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key }?
                .key
        } else {
            resolvedYouKey = nil
        }

        var participantIDs: [String: String] = [:]
        var rawKeyToStorageKey: [String: String] = [:]
        if let resolvedYouKey {
            rawKeyToStorageKey[resolvedYouKey] = MeetingSpeaker.you.storageKey
        }
        for piece in draftPieces {
            guard let key = piece.rawSpeakerKey, key != resolvedYouKey else { continue }
            if participantIDs[key] == nil {
                let canonical = "SPEAKER_\(participantIDs.count)"
                participantIDs[key] = canonical
                rawKeyToStorageKey[key] = MeetingSpeaker.participant(id: canonical).storageKey
            }
        }

        var channelSpansByStorageKey: [String: [(start: TimeInterval, end: TimeInterval)]] = [:]
        var usedOriginalIDs = Set<UUID>()
        let relabeledPieces: [(index: Int, timestamp: Date, speaker: MeetingSpeaker)] = draftPieces.enumerated()
            .compactMap { idx, piece in
                guard let key = piece.rawSpeakerKey else { return nil }
                let resolved: MeetingSpeaker = (key == resolvedYouKey) ? .you : .participant(id: participantIDs[key]!)
                return (index: idx, timestamp: piece.timestamp, speaker: resolved)
            }
        var outputItems: [(originalIndex: Int, utterance: MeetingUtterance)] = []
        outputItems.reserveCapacity(draftPieces.count)

        for (pieceIndex, piece) in draftPieces.enumerated() {
            let finalSpeaker: MeetingSpeaker
            if let key = piece.rawSpeakerKey {
                finalSpeaker = (key == resolvedYouKey) ? .you : .participant(id: participantIDs[key]!)
                if piece.spanEnd > piece.spanStart {
                    channelSpansByStorageKey[finalSpeaker.storageKey, default: []]
                        .append((start: piece.spanStart, end: piece.spanEnd))
                }
            } else if !participantIDs.isEmpty,
                      case .participant = piece.sourceUtterance.speaker,
                      !keepsYou || piece.sourceUtterance.speaker != .you {
                // Never leave stale live `SPEAKER_n` labels from an earlier namespace
                // colliding with newly numbered offline `SPEAKER_0..k` IDs on this track.
                let nearest = relabeledPieces
                    .filter { abs($0.timestamp.timeIntervalSince(piece.timestamp)) <= 2.5 }
                    .min {
                        abs($0.timestamp.timeIntervalSince(piece.timestamp))
                            < abs($1.timestamp.timeIntervalSince(piece.timestamp))
                    }
                finalSpeaker = nearest?.speaker ?? .them
            } else {
                finalSpeaker = piece.sourceUtterance.speaker
            }

            let utteranceID: UUID
            if !usedOriginalIDs.contains(piece.sourceUtterance.id) {
                utteranceID = piece.sourceUtterance.id
                usedOriginalIDs.insert(utteranceID)
            } else {
                utteranceID = UUID()
            }

            outputItems.append((
                originalIndex: pieceIndex,
                utterance: MeetingUtterance(
                    id: utteranceID,
                    text: piece.text,
                    speaker: finalSpeaker,
                    timestamp: piece.timestamp,
                    mediaOffsetSeconds: piece.mediaOffsetSeconds
                )
            ))
        }

        let sortedOutput = outputItems.sorted { lhs, rhs in
            if lhs.utterance.timestamp != rhs.utterance.timestamp {
                return lhs.utterance.timestamp < rhs.utterance.timestamp
            }
            return lhs.originalIndex < rhs.originalIndex
        }.map(\.utterance)

        return RelabelResult(
            utterances: sortedOutput,
            rawKeyToStorageKey: rawKeyToStorageKey,
            channelSpansByStorageKey: channelSpansByStorageKey
        )
    }

    /// Pairs each utterance with its span. Prefers exact `utteranceID` matching when
    /// available, falling back to unused span of the same text whose timestamp is nearest,
    /// within `timestampTolerance`. On online calls, the mic is always "You"; preserve
    /// that channel even when timestamp rounding makes identical phrases on both channels
    /// indistinguishable.
    static func matchSpans(
        utterances: [MeetingUtterance],
        spans: [MeetingUtteranceSpan],
        isOnlineCall: Bool = false
    ) -> [MeetingUtteranceSpan?] {
        var spanByID: [UUID: MeetingUtteranceSpan] = [:]
        var matchedIDs = Set<UUID>()
        for span in spans {
            if let id = span.utteranceID {
                spanByID[id] = span
            }
        }

        var results = [MeetingUtteranceSpan?](repeating: nil, count: utterances.count)
        for (index, utterance) in utterances.enumerated() {
            if let exact = spanByID[utterance.id],
               !isOnlineCall || exact.channel == (utterance.speaker == .you ? .mic : .system) {
                results[index] = exact
                matchedIDs.insert(utterance.id)
            }
        }

        let remainingSpans = spans.filter { span in
            guard let id = span.utteranceID else { return true }
            return !matchedIDs.contains(id)
        }
        var unusedByText = Dictionary(grouping: remainingSpans, by: \.text)

        for (index, utterance) in utterances.enumerated() where results[index] == nil {
            guard var candidates = unusedByText[utterance.text] else { continue }
            let gap = { (span: MeetingUtteranceSpan) in abs(span.timestamp.timeIntervalSince(utterance.timestamp)) }
            let candidateIndices = candidates.indices.filter { candidateIndex in
                !isOnlineCall || candidates[candidateIndex].channel == (utterance.speaker == .you ? .mic : .system)
            }
            guard let best = candidateIndices.min(by: { gap(candidates[$0]) < gap(candidates[$1]) }),
                  gap(candidates[best]) <= timestampTolerance else { continue }
            let span = candidates.remove(at: best)
            unusedByText[utterance.text] = candidates
            results[index] = span
        }

        return results
    }

    /// The slot whose speech live Voice ID labeled "You" for more than half
    /// of its duration. When several qualify, the one with the most "You" time wins.
    private static func youSlot(
        utterances: [MeetingUtterance],
        slots: [Int?],
        matched: [MeetingUtteranceSpan?]
    ) -> Int? {
        var youSeconds: [Int: TimeInterval] = [:]
        var totalSeconds: [Int: TimeInterval] = [:]
        for (index, utterance) in utterances.enumerated() {
            guard let slot = slots[index], let span = matched[index] else { continue }
            let duration = max(span.end - span.start, 0)
            totalSeconds[slot, default: 0] += duration
            if utterance.speaker == .you {
                youSeconds[slot, default: 0] += duration
            }
        }
        return youSeconds
            .filter { slot, seconds in seconds > (totalSeconds[slot] ?? 0) / 2 }
            .max { lhs, rhs in lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key }?
            .key
    }
}
