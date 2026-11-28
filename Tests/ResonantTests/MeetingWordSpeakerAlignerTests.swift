import XCTest
@testable import Resonant

final class MeetingWordSpeakerAlignerTests: XCTestCase {

    func testAlignWordsPreservesTranscriptPunctuationWhenTokenCountsMatch() {
        let raw = [
            MeetingTranscribedWord(text: "hello", startOffset: 0.1, endOffset: 0.4),
            MeetingTranscribedWord(text: "world", startOffset: 0.45, endOffset: 0.9),
        ]
        let aligned = MeetingWordSpeakerAligner.alignWords(
            text: "Hello, world!",
            rawWords: raw,
            duration: 1.0
        )

        XCTAssertEqual(aligned.map(\.text), ["Hello,", "world!"])
        XCTAssertEqual(aligned[0].startOffset, 0.1, accuracy: 0.001)
        XCTAssertEqual(aligned[1].endOffset, 0.9, accuracy: 0.001)
    }

    func testAlignWordsClampsAndEnforcesMonotonicOffsets() {
        let raw = [
            MeetingTranscribedWord(text: "one", startOffset: -0.2, endOffset: 0.5),
            MeetingTranscribedWord(text: "two", startOffset: 0.4, endOffset: 1.6),
        ]
        let aligned = MeetingWordSpeakerAligner.alignWords(
            text: "one two",
            rawWords: raw,
            duration: 1.2
        )

        XCTAssertEqual(aligned[0].startOffset, 0.0, accuracy: 0.001)
        XCTAssertEqual(aligned[0].endOffset, 0.5, accuracy: 0.001)
        XCTAssertEqual(aligned[1].startOffset, 0.5, accuracy: 0.001)
        XCTAssertEqual(aligned[1].endOffset, 1.2, accuracy: 0.001)
    }

    func testSplitIntoTurnsSplitsTwoSpeakersAtSentenceBoundary() {
        let words = [
            MeetingTranscribedWord(text: "Can", startOffset: 0.0, endOffset: 0.3),
            MeetingTranscribedWord(text: "we", startOffset: 0.3, endOffset: 0.5),
            MeetingTranscribedWord(text: "ship", startOffset: 0.5, endOffset: 0.8),
            MeetingTranscribedWord(text: "today?", startOffset: 0.8, endOffset: 1.2),
            MeetingTranscribedWord(text: "Yes", startOffset: 1.5, endOffset: 1.8),
            MeetingTranscribedWord(text: "let's", startOffset: 1.8, endOffset: 2.1),
            MeetingTranscribedWord(text: "do", startOffset: 2.1, endOffset: 2.3),
            MeetingTranscribedWord(text: "it.", startOffset: 2.3, endOffset: 2.6),
        ]
        let alice = MeetingSpeaker.participant(id: "SPEAKER_0")
        let bob = MeetingSpeaker.participant(id: "SPEAKER_1")

        let turns = MeetingWordSpeakerAligner.splitIntoTurns(
            text: "Can we ship today? Yes let's do it.",
            words: words,
            segmentStart: 0.0,
            segmentEnd: 2.6,
            fallback: .them
        ) { start, end in
            let mid = (start + end) * 0.5
            return mid < 1.35 ? [alice: 0.9, bob: 0.1] : [alice: 0.1, bob: 0.9]
        }

        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].speaker, alice)
        XCTAssertEqual(turns[0].text, "Can we ship today?")
        XCTAssertEqual(turns[0].start, 0.0, accuracy: 0.001)
        XCTAssertEqual(turns[0].end, 1.2, accuracy: 0.001)

        XCTAssertEqual(turns[1].speaker, bob)
        XCTAssertEqual(turns[1].text, "Yes let's do it.")
        XCTAssertEqual(turns[1].start, 1.5, accuracy: 0.001)
        XCTAssertEqual(turns[1].end, 2.6, accuracy: 0.001)
    }

    func testSplitIntoTurnsSuppressesMidClauseSingleWordBlip() {
        let words = [
            MeetingTranscribedWord(text: "We", startOffset: 0.0, endOffset: 0.2),
            MeetingTranscribedWord(text: "already", startOffset: 0.2, endOffset: 0.5),
            MeetingTranscribedWord(text: "fixed", startOffset: 0.5, endOffset: 0.8),
            MeetingTranscribedWord(text: "that", startOffset: 0.8, endOffset: 1.0),
            MeetingTranscribedWord(text: "yesterday", startOffset: 1.0, endOffset: 1.4),
        ]
        let alice = MeetingSpeaker.participant(id: "SPEAKER_0")
        let bob = MeetingSpeaker.participant(id: "SPEAKER_1")

        let turns = MeetingWordSpeakerAligner.splitIntoTurns(
            text: "We already fixed that yesterday",
            words: words,
            segmentStart: 0.0,
            segmentEnd: 1.4,
            fallback: .them
        ) { start, end in
            let mid = (start + end) * 0.5
            // Brief 1-word dip to bob with no punctuation or pause should be absorbed.
            if mid >= 0.45 && mid <= 0.85 {
                return [alice: 0.42, bob: 0.58]
            }
            return [alice: 0.95, bob: 0.05]
        }

        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].speaker, alice)
        XCTAssertEqual(turns[0].text, "We already fixed that yesterday")
    }

    func testWeakAcousticLeakDoesNotFabricatePhantomSpeakerTurn() {
        let words = [
            MeetingTranscribedWord(text: "Hello", startOffset: 0.0, endOffset: 0.3),
            MeetingTranscribedWord(text: "world.", startOffset: 0.3, endOffset: 0.6),
            MeetingTranscribedWord(text: "How", startOffset: 0.9, endOffset: 1.2),
            MeetingTranscribedWord(text: "are", startOffset: 1.2, endOffset: 1.4),
            MeetingTranscribedWord(text: "you", startOffset: 1.4, endOffset: 1.7),
            MeetingTranscribedWord(text: "today", startOffset: 1.7, endOffset: 2.0),
        ]
        let alice = MeetingSpeaker.participant(id: "SPEAKER_0")
        let bob = MeetingSpeaker.participant(id: "SPEAKER_1")

        let turns = MeetingWordSpeakerAligner.splitIntoTurns(
            text: "Hello world. How are you today",
            words: words,
            segmentStart: 0.0,
            segmentEnd: 2.0,
            fallback: .them
        ) { start, _ in
            // Faint 0.16 bleed after a sentence break (below 0.18 switch penalty once scaled).
            return start < 0.7 ? [alice: 0.92] : [bob: 0.16]
        }

        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].speaker, alice)
    }
}
