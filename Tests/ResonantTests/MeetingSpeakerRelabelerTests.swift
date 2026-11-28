import XCTest
@testable import Resonant

final class MeetingSpeakerRelabelerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func utterance(_ text: String, _ speaker: MeetingSpeaker, at seconds: TimeInterval) -> MeetingUtterance {
        // Persisted timestamps lose fractional seconds.
        MeetingUtterance(text: text, speaker: speaker, timestamp: base.addingTimeInterval(seconds.rounded(.down)))
    }

    private func span(
        _ text: String,
        _ channel: MeetingAudioRecorder.Channel,
        _ start: TimeInterval,
        _ end: TimeInterval
    ) -> MeetingUtteranceSpan {
        MeetingUtteranceSpan(channel: channel, text: text, timestamp: base.addingTimeInterval(start), start: start, end: end)
    }

    /// Slot timeline on the recording: slot 3 until 10 s, slot 5 after.
    private func slot(_ start: Float, _ end: Float) -> Int? {
        let mid = (start + end) / 2
        return mid < 10 ? 3 : 5
    }

    func testOnlineCallRelabelsOnlySystemChannelAndNumbersByAppearance() {
        let utterances = [
            utterance("hello", .you, at: 1.4),
            utterance("hi there", .them, at: 2.6),
            utterance("next topic", .participant(id: "SPEAKER_0"), at: 12.2),
        ]
        let spans = [
            span("hello", .mic, 1.4, 2.5),
            span("hi there", .system, 2.6, 5),
            span("next topic", .system, 12.2, 15),
        ]
        let result = MeetingSpeakerRelabeler.relabel(
            utterances: utterances, spans: spans, channel: .system,
            keepsYou: false, dominantSpeaker: slot
        )
        XCTAssertEqual(result.map(\.speaker), [.you, .participant(id: "SPEAKER_0"), .participant(id: "SPEAKER_1")])
        XCTAssertEqual(result.map(\.text), utterances.map(\.text))
        XCTAssertEqual(result.map(\.timestamp), utterances.map(\.timestamp))
    }

    func testQueriesUseTheUtteranceSpanOnTheChannelTimeline() {
        var queried: [(Float, Float)] = []
        _ = MeetingSpeakerRelabeler.relabel(
            utterances: [utterance("hi", .them, at: 2.3)],
            spans: [span("hi", .system, 2.3, 4.1)],
            channel: .system, keepsYou: false,
            dominantSpeaker: { start, end in queried.append((start, end)); return 0 }
        )
        XCTAssertEqual(queried.count, 1)
        XCTAssertEqual(queried[0].0, 2.3, accuracy: 0.001)
        XCTAssertEqual(queried[0].1, 4.1, accuracy: 0.001)
    }

    func testIdenticalPhrasesOnBothChannelsKeepTheirChannelAttribution() {
        for roundedTimestamps in [false, true] {
            for remoteFirst in [false, true] {
                let mic = MeetingUtterance(text: "Yes.", speaker: .you, timestamp: base.addingTimeInterval(5))
                let remote = MeetingUtterance(
                    text: "Yes.", speaker: .them,
                    timestamp: base.addingTimeInterval(roundedTimestamps ? 5 : 5.8)
                )
                let utterances = remoteFirst ? [remote, mic] : [mic, remote]
                let spans = [span("Yes.", .mic, 5, 5.7), span("Yes.", .system, 5.8, 6.5)]
                var queried: [Float] = []
                let result = MeetingSpeakerRelabeler.relabel(
                    utterances: utterances, spans: spans, channel: .system, keepsYou: false,
                    dominantSpeaker: { start, _ in queried.append(start); return 3 }
                )

                let expected: [MeetingSpeaker] = remoteFirst
                    ? [.participant(id: "SPEAKER_0"), .you]
                    : [.you, .participant(id: "SPEAKER_0")]
                XCTAssertEqual(result.map(\.speaker), expected)
                XCTAssertEqual(queried, [5.8])
            }
        }
    }

    func testMissingMicSpanCannotConsumeARemoteSpan() {
        let result = MeetingSpeakerRelabeler.relabel(
            utterances: [utterance("Yes.", .you, at: 5), utterance("Yes.", .them, at: 5.8)],
            spans: [span("Yes.", .system, 5.8, 6.5)],
            channel: .system, keepsYou: false, dominantSpeaker: { _, _ in 3 }
        )

        XCTAssertEqual(result.map(\.speaker), [.you, .participant(id: "SPEAKER_0")])
    }

    func testUnmatchedOrSilentUtterancesKeepLiveLabels() {
        let utterances = [
            utterance("no span recorded", .them, at: 3),
            utterance("silent span", .them, at: 20),
        ]
        let result = MeetingSpeakerRelabeler.relabel(
            utterances: utterances,
            spans: [span("silent span", .system, 20, 22)],
            channel: .system, keepsYou: false,
            dominantSpeaker: { _, _ in nil }
        )
        XCTAssertEqual(result.map(\.speaker), [.them, .them])
    }

    func testRoomModeKeepsYouOnTheSlotLiveVoiceIDMostlyLabeledYou() {
        let utterances = [
            utterance("my update", .you, at: 1),
            utterance("still me", .participant(id: "SPEAKER_2"), at: 4),
            utterance("and me", .you, at: 7),
            utterance("someone else", .participant(id: "SPEAKER_1"), at: 12),
        ]
        let spans = [
            span("my update", .mic, 1, 3),
            span("still me", .mic, 4, 5),
            span("and me", .mic, 7, 9),
            span("someone else", .mic, 12, 14),
        ]
        let result = MeetingSpeakerRelabeler.relabel(
            utterances: utterances, spans: spans, channel: .mic,
            keepsYou: true, dominantSpeaker: slot
        )
        XCTAssertEqual(result.map(\.speaker), [.you, .you, .you, .participant(id: "SPEAKER_0")])
    }

    func testRoomModeWithoutAYouMajorityLabelsEveryoneAsParticipants() {
        let utterances = [
            utterance("first", .participant(id: "SPEAKER_0"), at: 1),
            utterance("second", .you, at: 12),
            utterance("third", .participant(id: "SPEAKER_1"), at: 15),
        ]
        let spans = [span("first", .mic, 1, 3), span("second", .mic, 12, 13), span("third", .mic, 15, 18)]
        let result = MeetingSpeakerRelabeler.relabel(
            utterances: utterances, spans: spans, channel: .mic,
            keepsYou: true, dominantSpeaker: slot
        )
        XCTAssertEqual(
            result.map(\.speaker),
            [.participant(id: "SPEAKER_0"), .participant(id: "SPEAKER_1"), .participant(id: "SPEAKER_1")]
        )
    }

    func testRepeatedTextMatchesTheNearestSpanOnce() {
        let utterances = [utterance("yes", .them, at: 5), utterance("yes", .them, at: 30)]
        let spans = [span("yes", .system, 30.4, 31), span("yes", .system, 5.7, 6)]
        let matched = MeetingSpeakerRelabeler.matchSpans(utterances: utterances, spans: spans)
        XCTAssertEqual(matched.map { $0?.start }, [5.7, 30.4])
    }

    func testSpanOutsideToleranceIsNotMatched() {
        let matched = MeetingSpeakerRelabeler.matchSpans(
            utterances: [utterance("yes", .them, at: 5)],
            spans: [span("yes", .system, 9, 10)]
        )
        XCTAssertNil(matched[0])
    }
}
