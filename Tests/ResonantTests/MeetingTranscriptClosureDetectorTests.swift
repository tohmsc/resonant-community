@testable import Resonant
import XCTest

final class MeetingTranscriptClosureDetectorTests: XCTestCase {

    func testMutualFarewellRequiresYouAndRemoteWithinWindow() {
        let base = Date(timeIntervalSince1970: 2_000)
        let utterances = [
            MeetingUtterance(text: "Alright, talk soon! Bye!", speaker: .you, timestamp: base),
            MeetingUtterance(text: "Thanks everyone, see you later!", speaker: .them, timestamp: base.addingTimeInterval(4)),
        ]

        let assessment = MeetingTranscriptClosureDetector.assess(
            utterances: utterances,
            now: base.addingTimeInterval(6)
        )

        XCTAssertTrue(assessment.hasMutualFarewell)
        XCTAssertFalse(assessment.hasSingleFarewell)
        XCTAssertFalse(assessment.hasGlitchVeto)
    }

    func testSingleSidedFarewellDoesNotQualifyAsMutual() {
        let base = Date(timeIntervalSince1970: 2_000)
        let utterances = [
            MeetingUtterance(text: "Okay, bye!", speaker: .you, timestamp: base),
        ]

        let assessment = MeetingTranscriptClosureDetector.assess(
            utterances: utterances,
            now: base.addingTimeInterval(3)
        )

        XCTAssertFalse(assessment.hasMutualFarewell)
        XCTAssertTrue(assessment.hasSingleFarewell)
    }

    func testAntiFarewellGuardAndLongSentencePreventFalseFarewell() {
        let base = Date(timeIntervalSince1970: 2_000)
        let utterances = [
            MeetingUtterance(text: "Before we say bye let us review Q4 budget", speaker: .you, timestamp: base),
            MeetingUtterance(
                text: "Yesterday I said goodbye to the whole onboarding team before moving back to the main office",
                speaker: .participant(id: "SPEAKER_1"),
                timestamp: base.addingTimeInterval(2)
            ),
            MeetingUtterance(text: "See you tomorrow", speaker: .them, timestamp: base.addingTimeInterval(4)),
        ]

        let assessment = MeetingTranscriptClosureDetector.assess(
            utterances: utterances,
            now: base.addingTimeInterval(6)
        )

        XCTAssertFalse(assessment.hasMutualFarewell)
    }

    func testGlitchVetoPhrasesDetectConnectionOrAudioDrops() {
        let base = Date(timeIntervalSince1970: 2_000)
        let utterances = [
            MeetingUtterance(text: "Can you hear me? My audio died, let me rejoin.", speaker: .you, timestamp: base),
            MeetingUtterance(text: "Bye", speaker: .them, timestamp: base.addingTimeInterval(2)),
        ]

        let assessment = MeetingTranscriptClosureDetector.assess(
            utterances: utterances,
            now: base.addingTimeInterval(4)
        )

        XCTAssertTrue(assessment.hasGlitchVeto)
    }

    @MainActor
    func testNetworkDropMonitorTracksLossAndInterfaceSwitchWithinWindow() {
        let monitor = MeetingNetworkDropMonitor()
        let t0 = Date(timeIntervalSince1970: 5_000)

        monitor.applyPathUpdate(satisfied: true, interfaceNames: ["en0"], now: t0)
        XCTAssertFalse(monitor.hadRecentNetworkDrop(within: 15, now: t0))

        monitor.applyPathUpdate(satisfied: false, interfaceNames: ["en0"], now: t0.addingTimeInterval(2))
        XCTAssertTrue(monitor.hadRecentNetworkDrop(within: 15, now: t0.addingTimeInterval(2)))

        monitor.applyPathUpdate(satisfied: true, interfaceNames: ["en0"], now: t0.addingTimeInterval(5))
        XCTAssertTrue(monitor.hadRecentNetworkDrop(within: 15, now: t0.addingTimeInterval(12)))
        XCTAssertFalse(monitor.hadRecentNetworkDrop(within: 15, now: t0.addingTimeInterval(20)))

        monitor.applyPathUpdate(satisfied: true, interfaceNames: ["en1"], now: t0.addingTimeInterval(30))
        XCTAssertTrue(monitor.hadRecentNetworkDrop(within: 15, now: t0.addingTimeInterval(35)))
    }

    @MainActor
    func testExternalCommitCoordinatorCancelAndFlushSemantics() async throws {
        let coordinator = MeetingExternalCommitCoordinator()
        let firstID = UUID()
        let secondID = UUID()
        var executed: [UUID] = []

        coordinator.schedule(meetingID: firstID, delaySeconds: 0.05) {
            executed.append(firstID)
        }
        coordinator.cancel(meetingID: firstID)
        XCTAssertFalse(coordinator.hasPendingCommit(for: firstID))

        coordinator.schedule(meetingID: secondID, delaySeconds: 30) {
            executed.append(secondID)
        }
        XCTAssertTrue(coordinator.hasPendingCommit(for: secondID))

        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(executed, [])

        await coordinator.flushAllForShutdown()
        XCTAssertEqual(executed, [secondID])
        XCTAssertFalse(coordinator.hasPendingCommit(for: secondID))
    }
}
