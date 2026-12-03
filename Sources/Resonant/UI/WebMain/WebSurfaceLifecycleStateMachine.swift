import Foundation

/// The lifecycle of one web surface (main window, floating companion,
/// sign-in window, or onboarding window) as a pure value. `WebUIBridge` feeds
/// it events and runs the commands it returns; nothing here touches AppKit,
/// WebKit or `AppState`, so every transition is unit-tested on its own.
///
/// Invariants:
/// - `.tornDown` is terminal. Entering it stops observers and both timers,
///   cancels any sign-in attempt and bumps `observationGeneration`; after that
///   every event is ignored.
/// - Observers run only while `.visible`, and only the topics the surface
///   needs (`requiredTopics(for:)`). Every start and stop bumps
///   `observationGeneration`, so an observation callback armed before a hide or
///   tear-down sees a stale generation and does nothing.
/// - The mic level timer runs only on a visible main or onboarding window while audio is live.
/// - The meeting level timer runs only on a visible companion that streams
///   levels while a meeting records.
/// - `.hide` when not visible is a no-op; `.show` when visible only refreshes.
struct WebSurfaceLifecycleStateMachine: Sendable, Equatable {

    /// Which window a bridge serves.
    enum Surface: Equatable, Sendable {
        case main, companion, auth, onboarding
    }

    enum Phase: Equatable, Sendable {
        /// Built, never shown.
        case idle
        case visible
        /// Closed, miniaturized or ordered out; can be shown again.
        case hidden
        /// Released for good. Terminal.
        case tornDown
    }

    /// What a surface listens to while visible.
    enum ObserverTopic: Hashable, Sendable, CaseIterable {
        case feed
        case recording
        case meetings
        case mcp
        case models
        /// `.organizationChanged` notifications (folders, tags).
        case organization
        /// `.authWindowClosedWhileUnauthenticated` notifications.
        case authClose
        /// Sparkle update availability state on `AppState`.
        case updates
        /// Onboarding permission/practice state polling & observations.
        case onboarding
        /// Apple Notes backup sync status & progress notifications.
        case appleNotes
        /// Local offline iPhone P2P sync status & pairing notifications.
        case localSync
    }

    enum Event: Equatable, Sendable {
        case show
        case hide
        case tearDown
        /// The main/onboarding window's level source (dictation, memo or an unpaused meeting) went live or quiet.
        case dictationAudioActiveChanged(Bool)
        case meetingRecordingChanged(Bool)
        case streamsMeetingLevelsChanged(Bool)
    }

    enum Command: Equatable, Sendable {
        case startObservers(Set<ObserverTopic>, generation: UInt64)
        case stopObservers(generation: UInt64)
        case setMicLevelTimer(running: Bool)
        case setMeetingLevelTimer(running: Bool)
        /// Tell the page the mic went quiet (the level timer just stopped).
        case pushMicLevelZero
        case pushRefreshAll
        case cancelAuthAttempt
    }

    let surface: Surface
    private(set) var phase: Phase = .idle
    private(set) var observationGeneration: UInt64 = 0
    private(set) var activeTopics: Set<ObserverTopic> = []
    private(set) var isMicLevelTimerRunning = false
    private(set) var isMeetingLevelTimerRunning = false
    private(set) var dictationAudioActive = false
    private(set) var meetingRecording = false
    private(set) var streamsMeetingLevels = false

    init(surface: Surface) {
        self.surface = surface
    }

    /// Each surface observes only what its page shows.
    static func requiredTopics(for surface: Surface) -> Set<ObserverTopic> {
        switch surface {
        case .main: [.feed, .recording, .meetings, .mcp, .models, .organization, .updates, .appleNotes, .localSync]
        case .companion: [.meetings]
        case .auth: [.authClose]
        case .onboarding: [.models, .recording, .onboarding]
        }
    }

    var requiredTopics: Set<ObserverTopic> { Self.requiredTopics(for: surface) }

    var isVisible: Bool { phase == .visible }
    var isTornDown: Bool { phase == .tornDown }

    var shouldRunMicLevelTimer: Bool {
        phase == .visible && (surface == .main || surface == .onboarding) && dictationAudioActive
    }

    var shouldRunMeetingLevelTimer: Bool {
        phase == .visible && surface == .companion && streamsMeetingLevels && meetingRecording
    }

    /// Whether an observation armed with `generation` may still act: only
    /// while visible and nothing has stopped or restarted observers since.
    func isCurrent(generation: UInt64) -> Bool {
        phase == .visible && generation == observationGeneration
    }

    /// Applies `event` and returns, in order, what the host must do.
    mutating func handle(_ event: Event) -> [Command] {
        guard phase != .tornDown else { return [] }
        switch event {
        case .show:
            return show()
        case .hide:
            return hide()
        case .tearDown:
            return tearDown()
        case .dictationAudioActiveChanged(let active):
            dictationAudioActive = active
            return reconcileTimers()
        case .meetingRecordingChanged(let recording):
            meetingRecording = recording
            return reconcileTimers()
        case .streamsMeetingLevelsChanged(let streams):
            streamsMeetingLevels = streams
            return reconcileTimers()
        }
    }

    // MARK: Transitions

    private mutating func show() -> [Command] {
        // Timer commands come before the refresh: the host's refresh re-reads
        // audio facts and may reconcile again, and that must be the last word.
        if phase == .visible {
            // Already observing: just bring the page up to date.
            return reconcileTimers() + [.pushRefreshAll]
        }
        phase = .visible
        observationGeneration &+= 1
        activeTopics = requiredTopics
        return [.startObservers(activeTopics, generation: observationGeneration)] + reconcileTimers() + [.pushRefreshAll]
    }

    private mutating func hide() -> [Command] {
        guard phase == .visible else { return [] }
        phase = .hidden
        observationGeneration &+= 1
        activeTopics = []
        return [.stopObservers(generation: observationGeneration)] + reconcileTimers()
    }

    private mutating func tearDown() -> [Command] {
        phase = .tornDown
        observationGeneration &+= 1
        activeTopics = []
        // reconcileTimers() stops both timers: neither may run once torn down.
        return [.stopObservers(generation: observationGeneration)] + reconcileTimers() + [.cancelAuthAttempt]
    }

    private mutating func reconcileTimers() -> [Command] {
        var commands: [Command] = []
        let micWanted = shouldRunMicLevelTimer
        if micWanted != isMicLevelTimerRunning {
            isMicLevelTimerRunning = micWanted
            commands.append(.setMicLevelTimer(running: micWanted))
            if !micWanted { commands.append(.pushMicLevelZero) }
        }
        let meetingWanted = shouldRunMeetingLevelTimer
        if meetingWanted != isMeetingLevelTimerRunning {
            isMeetingLevelTimerRunning = meetingWanted
            commands.append(.setMeetingLevelTimer(running: meetingWanted))
        }
        return commands
    }
}
