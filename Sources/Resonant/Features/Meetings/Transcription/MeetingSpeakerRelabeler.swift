import Foundation

/// Where a live utterance came from: its channel and its span on that
/// channel's timeline. The transcription engine records one per utterance.
struct MeetingUtteranceSpan: Sendable, Equatable {
    let channel: MeetingAudioRecorder.Channel
    let text: String
    let timestamp: Date
    let start: TimeInterval
    let end: TimeInterval
}

/// Replaces live speaker labels with the meeting's finished Nemotron 3
/// timeline once the meeting ends.
///
/// Live labels were chosen while later audio was still unheard. In Room Mode
/// they came from Sortformer instead. The finished timeline covers the whole
/// channel, so its slots are stable for the entire meeting.
enum MeetingSpeakerRelabeler {

    /// ISO 8601 persistence drops fractional seconds, so a stored utterance's
    /// timestamp can be up to a second before the live one.
    static let timestampTolerance: TimeInterval = 1.5

    /// - Parameters:
    ///   - utterances: The session transcript, as persisted.
    ///   - spans: What the engine recorded for each live utterance.
    ///   - channel: The channel the timeline covers.
    ///   - keepsYou: Room Mode. The one slot that live Voice ID mostly labeled
    ///     "You" keeps that label. Nemotron 3 has no enrollment of its own.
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
                text: utterance.text,
                speaker: speaker,
                timestamp: utterance.timestamp,
                mediaOffsetSeconds: utterance.mediaOffsetSeconds
            )
        }
    }

    /// Pairs each utterance with the unused span of the same text whose
    /// timestamp is nearest, within `timestampTolerance`. On online calls,
    /// the mic is always "You"; preserve that channel even when timestamp
    /// rounding makes identical phrases on both channels indistinguishable.
    static func matchSpans(
        utterances: [MeetingUtterance],
        spans: [MeetingUtteranceSpan],
        isOnlineCall: Bool = false
    ) -> [MeetingUtteranceSpan?] {
        var unusedByText = Dictionary(grouping: spans, by: \.text)
        return utterances.map { utterance in
            guard var candidates = unusedByText[utterance.text] else { return nil }
            let gap = { (span: MeetingUtteranceSpan) in abs(span.timestamp.timeIntervalSince(utterance.timestamp)) }
            let candidateIndices = candidates.indices.filter { index in
                !isOnlineCall || candidates[index].channel == (utterance.speaker == .you ? .mic : .system)
            }
            guard let best = candidateIndices.min(by: { gap(candidates[$0]) < gap(candidates[$1]) }),
                  gap(candidates[best]) <= timestampTolerance else { return nil }
            let span = candidates.remove(at: best)
            unusedByText[utterance.text] = candidates
            return span
        }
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
