import XCTest
@testable import Resonant

final class WebSurfaceLifecycleStateMachineTests: XCTestCase {

    typealias Machine = WebSurfaceLifecycleStateMachine

    private let mainTopics: Set<Machine.ObserverTopic> = [.feed, .recording, .meetings, .mcp, .models, .organization, .updates, .appleNotes, .localSync]

    // MARK: Topics

    func testEachSurfaceObservesOnlyWhatItsPageShows() {
        XCTAssertEqual(Machine.requiredTopics(for: .main), mainTopics)
        XCTAssertEqual(Machine.requiredTopics(for: .companion), [.meetings])
        XCTAssertEqual(Machine.requiredTopics(for: .auth), [.authClose])
        XCTAssertEqual(Machine.requiredTopics(for: .onboarding), [.models, .recording, .onboarding])
    }

    func testStartsIdleWithNothingRunning() {
        let machine = Machine(surface: .main)
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.observationGeneration, 0)
        XCTAssertTrue(machine.activeTopics.isEmpty)
        XCTAssertFalse(machine.isMicLevelTimerRunning)
        XCTAssertFalse(machine.isMeetingLevelTimerRunning)
        XCTAssertFalse(machine.isCurrent(generation: 0), "nothing is current before the first show")
    }

    // MARK: Show / hide

    func testShowStartsTheSurfacesObserversUnderANewGeneration() {
        for surface in [Machine.Surface.main, .companion, .auth, .onboarding] {
            var machine = Machine(surface: surface)
            let commands = machine.handle(.show)
            XCTAssertEqual(commands, [.startObservers(Machine.requiredTopics(for: surface), generation: 1), .pushRefreshAll], "\(surface)")
            XCTAssertEqual(machine.phase, .visible)
            XCTAssertEqual(machine.observationGeneration, 1)
            XCTAssertEqual(machine.activeTopics, Machine.requiredTopics(for: surface))
            XCTAssertTrue(machine.isCurrent(generation: 1))
        }
    }

    func testShowWhileVisibleOnlyRefreshes() {
        var machine = Machine(surface: .main)
        _ = machine.handle(.show)
        XCTAssertEqual(machine.handle(.show), [.pushRefreshAll], "no second set of observers")
        XCTAssertEqual(machine.observationGeneration, 1)
        XCTAssertEqual(machine.activeTopics, mainTopics)
    }

    /// The host's refresh re-reads audio facts and may reconcile the timers
    /// again, so `.pushRefreshAll` must come after any timer command.
    func testTimerCommandsPrecedeTheRefreshOnShow() {
        var main = Machine(surface: .main)
        _ = main.handle(.dictationAudioActiveChanged(true))
        let firstShow = main.handle(.show)
        XCTAssertEqual(firstShow.last, .pushRefreshAll)
        XCTAssertEqual(firstShow, [.startObservers(mainTopics, generation: 1), .setMicLevelTimer(running: true), .pushRefreshAll])

        var companion = Machine(surface: .companion)
        _ = companion.handle(.show)
        _ = companion.handle(.streamsMeetingLevelsChanged(true))
        _ = companion.handle(.meetingRecordingChanged(true))
        _ = companion.handle(.hide)
        _ = companion.handle(.meetingRecordingChanged(false))
        XCTAssertEqual(companion.handle(.show), [.startObservers([.meetings], generation: 3), .pushRefreshAll],
                       "recording stopped while hidden: the timer is not restarted")
        XCTAssertEqual(companion.handle(.meetingRecordingChanged(true)), [.setMeetingLevelTimer(running: true)])
        XCTAssertEqual(companion.handle(.show), [.pushRefreshAll], "already running: a re-show only refreshes")
    }

    func testHideStopsObserversAndIsIdempotent() {
        var machine = Machine(surface: .main)
        XCTAssertEqual(machine.handle(.hide), [], "hiding a never-shown surface does nothing")
        XCTAssertEqual(machine.phase, .idle)
        XCTAssertEqual(machine.observationGeneration, 0)

        _ = machine.handle(.show)
        XCTAssertEqual(machine.handle(.hide), [.stopObservers(generation: 2)])
        XCTAssertEqual(machine.phase, .hidden)
        XCTAssertTrue(machine.activeTopics.isEmpty)
        XCTAssertFalse(machine.isCurrent(generation: 1), "callbacks armed while visible are stale")

        XCTAssertEqual(machine.handle(.hide), [], "second hide: no duplicate stop")
        XCTAssertEqual(machine.observationGeneration, 2)
    }

    func testReshowAfterHideRestartsUnderAFreshGeneration() {
        var machine = Machine(surface: .companion)
        _ = machine.handle(.show)
        _ = machine.handle(.hide)
        XCTAssertEqual(machine.handle(.show), [.startObservers([.meetings], generation: 3), .pushRefreshAll])
        XCTAssertFalse(machine.isCurrent(generation: 1))
        XCTAssertFalse(machine.isCurrent(generation: 2))
        XCTAssertTrue(machine.isCurrent(generation: 3))
    }

    // MARK: Mic level timer

    func testMicTimerRunsOnlyWhileTheMainWindowIsVisibleAndAudioIsLive() {
        var machine = Machine(surface: .main)
        XCTAssertEqual(machine.handle(.dictationAudioActiveChanged(true)), [], "not visible yet")
        XCTAssertFalse(machine.isMicLevelTimerRunning)

        XCTAssertEqual(machine.handle(.show), [
            .startObservers(mainTopics, generation: 1), .setMicLevelTimer(running: true), .pushRefreshAll,
        ])
        XCTAssertTrue(machine.isMicLevelTimerRunning)
        XCTAssertEqual(machine.handle(.dictationAudioActiveChanged(true)), [], "already running")

        XCTAssertEqual(machine.handle(.dictationAudioActiveChanged(false)), [.setMicLevelTimer(running: false), .pushMicLevelZero])
        XCTAssertFalse(machine.isMicLevelTimerRunning)
        XCTAssertEqual(machine.handle(.dictationAudioActiveChanged(false)), [], "no duplicate zero")
    }

    func testHideStopsTheMicTimerAndZeroesTheLevelOnce() {
        var machine = Machine(surface: .main)
        _ = machine.handle(.show)
        _ = machine.handle(.dictationAudioActiveChanged(true))
        XCTAssertEqual(machine.handle(.hide), [.stopObservers(generation: 2), .setMicLevelTimer(running: false), .pushMicLevelZero])
        XCTAssertFalse(machine.isMicLevelTimerRunning)
        XCTAssertTrue(machine.dictationAudioActive, "the fact is kept for the next show")
        XCTAssertEqual(machine.handle(.hide), [])

        XCTAssertEqual(machine.handle(.show), [
            .startObservers(mainTopics, generation: 3), .setMicLevelTimer(running: true), .pushRefreshAll,
        ])
    }

    func testMicTimerNeverRunsOnTheCompanionOrSignIn() {
        for surface in [Machine.Surface.companion, .auth] {
            var machine = Machine(surface: surface)
            _ = machine.handle(.show)
            XCTAssertEqual(machine.handle(.dictationAudioActiveChanged(true)), [], "\(surface)")
            XCTAssertFalse(machine.isMicLevelTimerRunning)
        }
    }

    // MARK: Meeting level timer

    func testMeetingTimerNeedsAVisibleStreamingCompanionAndARecording() {
        var machine = Machine(surface: .companion)
        XCTAssertEqual(machine.handle(.streamsMeetingLevelsChanged(true)), [])
        XCTAssertEqual(machine.handle(.meetingRecordingChanged(true)), [], "not visible yet")

        XCTAssertEqual(machine.handle(.show), [
            .startObservers([.meetings], generation: 1), .setMeetingLevelTimer(running: true), .pushRefreshAll,
        ])
        XCTAssertTrue(machine.isMeetingLevelTimerRunning)

        XCTAssertEqual(machine.handle(.meetingRecordingChanged(false)), [.setMeetingLevelTimer(running: false)])
        XCTAssertEqual(machine.handle(.meetingRecordingChanged(true)), [.setMeetingLevelTimer(running: true)])
        XCTAssertEqual(machine.handle(.streamsMeetingLevelsChanged(false)), [.setMeetingLevelTimer(running: false)])
        XCTAssertEqual(machine.handle(.streamsMeetingLevelsChanged(true)), [.setMeetingLevelTimer(running: true)])

        XCTAssertEqual(machine.handle(.hide), [.stopObservers(generation: 2), .setMeetingLevelTimer(running: false)])
        XCTAssertFalse(machine.isMeetingLevelTimerRunning)
    }

    func testMeetingTimerNeverRunsOnTheMainWindow() {
        var machine = Machine(surface: .main)
        _ = machine.handle(.show)
        XCTAssertEqual(machine.handle(.streamsMeetingLevelsChanged(true)), [])
        XCTAssertEqual(machine.handle(.meetingRecordingChanged(true)), [])
        XCTAssertFalse(machine.isMeetingLevelTimerRunning)
    }

    // MARK: Tear-down

    func testTearDownIsTerminal() {
        var machine = Machine(surface: .main)
        _ = machine.handle(.show)
        _ = machine.handle(.dictationAudioActiveChanged(true))

        XCTAssertEqual(machine.handle(.tearDown), [
            .stopObservers(generation: 2), .setMicLevelTimer(running: false), .pushMicLevelZero, .cancelAuthAttempt,
        ])
        XCTAssertEqual(machine.phase, .tornDown)
        XCTAssertTrue(machine.isTornDown)
        XCTAssertFalse(machine.isCurrent(generation: 1))
        XCTAssertFalse(machine.isCurrent(generation: 2), "nothing is current once torn down")

        let events: [Machine.Event] = [
            .show, .hide, .tearDown,
            .dictationAudioActiveChanged(true), .meetingRecordingChanged(true), .streamsMeetingLevelsChanged(true),
        ]
        for event in events {
            XCTAssertEqual(machine.handle(event), [], "\(event) after tear-down")
        }
        XCTAssertEqual(machine.phase, .tornDown)
        XCTAssertEqual(machine.observationGeneration, 2)
        XCTAssertTrue(machine.activeTopics.isEmpty)
        XCTAssertFalse(machine.isMicLevelTimerRunning)
        XCTAssertFalse(machine.isMeetingLevelTimerRunning)
    }

    func testTearDownStopsTheMeetingTimer() {
        var machine = Machine(surface: .companion)
        _ = machine.handle(.streamsMeetingLevelsChanged(true))
        _ = machine.handle(.meetingRecordingChanged(true))
        _ = machine.handle(.show)
        XCTAssertEqual(machine.handle(.tearDown), [
            .stopObservers(generation: 2), .setMeetingLevelTimer(running: false), .cancelAuthAttempt,
        ])
    }

    func testTearDownBeforeShowStillCancelsSignIn() {
        var machine = Machine(surface: .auth)
        XCTAssertEqual(machine.handle(.tearDown), [.stopObservers(generation: 1), .cancelAuthAttempt])
        XCTAssertEqual(machine.handle(.show), [])
    }

    // MARK: Invariants under arbitrary sequences

    func testInvariantsHoldForLongPseudoRandomEventSequences() {
        let events: [Machine.Event] = [
            .show, .hide, .tearDown,
            .dictationAudioActiveChanged(true), .dictationAudioActiveChanged(false),
            .meetingRecordingChanged(true), .meetingRecordingChanged(false),
            .streamsMeetingLevelsChanged(true), .streamsMeetingLevelsChanged(false),
        ]
        for surface in [Machine.Surface.main, .companion, .auth] {
            for seed: UInt64 in [1, 7, 42, 2026] {
                var rng = SplitMix64(seed: seed)
                var machine = Machine(surface: surface)
                var micRunning = false
                var meetingRunning = false
                for step in 0..<1_500 {
                    // Tear-down is rare so most of the run exercises live states.
                    var event = events[Int(rng.next() % UInt64(events.count))]
                    if event == .tearDown, rng.next() % 50 != 0 { event = .show }
                    let before = machine
                    let commands = machine.handle(event)
                    let context = "\(surface) seed \(seed) step \(step) \(event)"

                    if before.isTornDown {
                        XCTAssertEqual(commands, [], context)
                        XCTAssertEqual(machine, before, context)
                        continue
                    }
                    XCTAssertGreaterThanOrEqual(machine.observationGeneration, before.observationGeneration, context)
                    XCTAssertEqual(machine.isMicLevelTimerRunning, machine.shouldRunMicLevelTimer, context)
                    XCTAssertEqual(machine.isMeetingLevelTimerRunning, machine.shouldRunMeetingLevelTimer, context)
                    if machine.isVisible {
                        XCTAssertEqual(machine.activeTopics, Machine.requiredTopics(for: surface), context)
                    } else {
                        XCTAssertTrue(machine.activeTopics.isEmpty, context)
                    }
                    if surface != .main { XCTAssertFalse(machine.isMicLevelTimerRunning, context) }
                    if surface != .companion { XCTAssertFalse(machine.isMeetingLevelTimerRunning, context) }

                    if let refresh = commands.firstIndex(of: .pushRefreshAll) {
                        XCTAssertEqual(refresh, commands.count - 1, "refresh is always last: \(context)")
                    }
                    // Replaying the commands gives the same timer state the machine reports.
                    for command in commands {
                        switch command {
                        case .setMicLevelTimer(let running):
                            XCTAssertNotEqual(running, micRunning, "timer commands only on change: \(context)")
                            micRunning = running
                        case .setMeetingLevelTimer(let running):
                            XCTAssertNotEqual(running, meetingRunning, "timer commands only on change: \(context)")
                            meetingRunning = running
                        case .startObservers(let topics, let generation):
                            XCTAssertEqual(topics, Machine.requiredTopics(for: surface), context)
                            XCTAssertEqual(generation, machine.observationGeneration, context)
                            XCTAssertNotEqual(before.phase, .visible, "observers start once per show: \(context)")
                        case .cancelAuthAttempt:
                            XCTAssertTrue(machine.isTornDown, context)
                        case .stopObservers, .pushMicLevelZero, .pushRefreshAll:
                            break
                        }
                    }
                    XCTAssertEqual(micRunning, machine.isMicLevelTimerRunning, context)
                    XCTAssertEqual(meetingRunning, machine.isMeetingLevelTimerRunning, context)
                }
            }
        }
    }
}

/// A small deterministic generator, so a failing sequence can be replayed.
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
