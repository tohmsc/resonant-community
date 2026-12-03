import XCTest
@testable import Resonant

final class MeetingEchoSuppressorTests: XCTestCase {

    private func utterance(_ text: String, speaker: MeetingSpeaker, at offset: TimeInterval) -> MeetingUtterance {
        MeetingUtterance(
            text: text,
            speaker: speaker,
            timestamp: Date(timeIntervalSince1970: offset)
        )
    }

    // MARK: - Basic Suppression

    func testSuppressesIdenticalUtteranceWithinWindow() {
        var mic = [utterance("the quick brown fox jumps over", speaker: .you, at: 10.0)]
        let system = [utterance("the quick brown fox jumps over", speaker: .them, at: 10.5)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertTrue(mic.isEmpty)
    }

    func testKeepsUtteranceOutsideTimeWindow() {
        var mic = [utterance("the quick brown fox jumps over", speaker: .you, at: 10.0)]
        let system = [utterance("the quick brown fox jumps over", speaker: .them, at: 15.0)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1)
    }

    func testKeepsShortUtterancesBelowMinimumWordCount() {
        var mic = [utterance("yes okay", speaker: .you, at: 10.0)]
        let system = [utterance("yes okay", speaker: .them, at: 10.2)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1, "Utterances below minimum word count should not be suppressed")
    }

    // MARK: - Similarity Thresholds

    func testSuppressesHighJaccardSimilarity() {
        // Same words, minor difference — should exceed 0.78 threshold
        var mic = [utterance("we should schedule the follow up meeting soon", speaker: .you, at: 10.0)]
        let system = [utterance("we should schedule the follow up meeting", speaker: .them, at: 10.3)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertTrue(mic.isEmpty)
    }

    func testKeepsLowSimilarityUtterances() {
        var mic = [utterance("I think we should revisit the architecture", speaker: .you, at: 10.0)]
        let system = [utterance("the deployment pipeline needs more testing capacity", speaker: .them, at: 10.3)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1)
    }

    // MARK: - Subset Detection

    func testSuppressesMicSubsetOfSystem() {
        var mic = [utterance("the project timeline looks good", speaker: .you, at: 10.0)]
        let system = [utterance("the project timeline looks good and we can proceed", speaker: .them, at: 10.2)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertTrue(mic.isEmpty)
    }

    func testSuppressesSystemSubsetOfMic() {
        var mic = [utterance("the project timeline looks good and we can proceed", speaker: .you, at: 10.0)]
        let system = [utterance("the project timeline looks good", speaker: .them, at: 10.2)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertTrue(mic.isEmpty)
    }

    // MARK: - Edge Cases

    func testNoOpWithEmptySystemUtterances() {
        var mic = [utterance("hello world this is a test", speaker: .you, at: 10.0)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: [])

        XCTAssertEqual(mic.count, 1)
    }

    func testNoOpWithEmptyMicUtterances() {
        var mic: [MeetingUtterance] = []
        let system = [utterance("hello world this is a test", speaker: .them, at: 10.0)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertTrue(mic.isEmpty)
    }

    func testSelectivelySuppressesFromMultipleMicUtterances() {
        var mic = [
            utterance("the quarterly report needs final review before submission", speaker: .you, at: 10.0),
            utterance("I agree we should prioritize the mobile release", speaker: .you, at: 15.0),
            utterance("the quarterly report needs final review before submission", speaker: .you, at: 20.0),
        ]
        let system = [
            utterance("the quarterly report needs final review before submission", speaker: .them, at: 10.2),
            utterance("the quarterly report needs final review before submission", speaker: .them, at: 20.1),
        ]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1)
        XCTAssertEqual(mic[0].text, "I agree we should prioritize the mobile release")
    }

    func testCustomWindowParameter() {
        var mic = [utterance("the design review is scheduled for next week", speaker: .you, at: 10.0)]
        let system = [utterance("the design review is scheduled for next week", speaker: .them, at: 11.0)]

        // 0.5s window — 1.0s delta should NOT suppress
        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system, window: 0.5)

        XCTAssertEqual(mic.count, 1)
    }

    func testDoesNotSuppressOnEmptyOrSingleWordSystemUtterance() {
        var mic = [utterance("the quarterly roadmap review starts right now", speaker: .you, at: 10.0)]
        let system = [
            utterance("...", speaker: .them, at: 10.1),
            utterance("the", speaker: .them, at: 10.2),
            utterance("now", speaker: .them, at: 10.3),
        ]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1)
    }

    func testDoesNotSuppressRepeatedSingleWordBelowSystemMinimumEvidence() {
        var mic = [utterance("no no no no", speaker: .you, at: 10.0)]
        let system = [utterance("no", speaker: .them, at: 10.2)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1)
    }

    func testDoesNotSuppressLongMicUtteranceOnShortSystemSubsetBelowRatio() {
        var mic = [utterance(
            "the project timeline looks good and we should review architecture deployment capacity tomorrow morning",
            speaker: .you,
            at: 10.0
        )]
        let system = [utterance("the project timeline looks good", speaker: .them, at: 10.2)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertEqual(mic.count, 1)
    }

    func testSuppressesFourWordEchoWithRepeatedToken() {
        var mic = [utterance("I think I can", speaker: .you, at: 10.0)]
        let system = [utterance("I think I can", speaker: .them, at: 10.2)]

        MeetingEchoSuppressor.suppress(micUtterances: &mic, systemUtterances: system)

        XCTAssertTrue(mic.isEmpty)
    }

    // MARK: - Acoustic Short-Utterance Gate

    func testAcousticGateSuppressesShortEchoBleedButKeepsDirectUserBackchannel() {
        let gate = MeetingAcousticEchoGate()
        let now = Date(timeIntervalSince1970: 1_000)

        gate.recordSystemUtterance(utterance("yeah okay let us move forward", speaker: .them, at: 1_000))
        // Strong loudspeaker playback (0.20) leaking weakly into mic (0.04 => ratio 0.20 < 0.85).
        gate.recordSystemEnergy(samples: [Float](repeating: 0.20, count: 800), uptime: 500.0)
        gate.recordMicEnergy(samples: [Float](repeating: 0.04, count: 800), uptime: 500.0)

        XCTAssertTrue(gate.shouldSuppressShortMicEcho(
            micText: "yeah okay",
            micTimestamp: now.addingTimeInterval(0.3),
            micStartUptime: 500.0,
            micEndUptime: 500.2
        ))

        // Direct user backchannel at 510s: user speaks loudly into mic (0.35 vs system 0.08 => ratio > 0.85).
        gate.recordSystemUtterance(utterance("yeah sounds good", speaker: .them, at: 1_010))
        gate.recordSystemEnergy(samples: [Float](repeating: 0.08, count: 800), uptime: 510.0)
        gate.recordMicEnergy(samples: [Float](repeating: 0.35, count: 800), uptime: 510.0)

        XCTAssertFalse(gate.shouldSuppressShortMicEcho(
            micText: "yeah",
            micTimestamp: now.addingTimeInterval(10.2),
            micStartUptime: 510.0,
            micEndUptime: 510.2
        ))
    }

    func testAcousticGatePreservesRealReplyWithUncorrelatedEnvelopeAndModerateMicRatio() {
        let gate = MeetingAcousticEchoGate()
        let now = Date(timeIntervalSince1970: 2_000)

        // System plays loud phrase at [100.00, 100.10], then goes quiet while user speaks
        // overlapping "okay" at [100.15, 100.25] with mic 0.14 vs earlier sys peak 0.25.
        gate.recordSystemUtterance(utterance("is that okay", speaker: .them, at: 2_000))
        gate.recordSystemEnergy(samples: [Float](repeating: 0.25, count: 800), uptime: 100.00)
        gate.recordSystemEnergy(samples: [Float](repeating: 0.24, count: 800), uptime: 100.05)
        gate.recordSystemEnergy(samples: [Float](repeating: 0.01, count: 800), uptime: 100.15)
        gate.recordSystemEnergy(samples: [Float](repeating: 0.01, count: 800), uptime: 100.20)
        gate.recordMicEnergy(samples: [Float](repeating: 0.14, count: 800), uptime: 100.15)
        gate.recordMicEnergy(samples: [Float](repeating: 0.14, count: 800), uptime: 100.20)

        XCTAssertFalse(gate.shouldSuppressShortMicEcho(
            micText: "okay",
            micTimestamp: now.addingTimeInterval(0.20),
            micStartUptime: 100.15,
            micEndUptime: 100.25
        ))

        XCTAssertFalse(MeetingAudioTransport.bluetooth.allowsAcousticEchoGate)
        XCTAssertFalse(MeetingAudioTransport.usb.allowsAcousticEchoGate)
        XCTAssertTrue(MeetingAudioTransport.builtIn.allowsAcousticEchoGate)
    }
}
