import AppKit
import Foundation
import os

@MainActor
final class MeetingContextDetector {

    private let log = Logger.resonant("MeetingDetector")

    struct DetectedMeeting: Sendable, Equatable {
        let app: MeetingApp
        let windowTitle: String?
        let browserURL: String?
        let calendarHint: MeetingCalendarHint?
        let autoStartEligible: Bool
        let isMicOnlyFallback: Bool

        init(
            app: MeetingApp,
            windowTitle: String?,
            browserURL: String?,
            calendarHint: MeetingCalendarHint?,
            autoStartEligible: Bool,
            isMicOnlyFallback: Bool = false
        ) {
            self.app = app
            self.windowTitle = windowTitle
            self.browserURL = browserURL
            self.calendarHint = calendarHint
            self.autoStartEligible = autoStartEligible
            self.isMicOnlyFallback = isMicOnlyFallback
        }

        func replacingCalendarHint(_ calendarHint: MeetingCalendarHint?) -> DetectedMeeting {
            DetectedMeeting(
                app: app,
                windowTitle: windowTitle,
                browserURL: browserURL,
                calendarHint: calendarHint,
                autoStartEligible: autoStartEligible,
                isMicOnlyFallback: isMicOnlyFallback
            )
        }

        var isCalendarOnly: Bool {
            app.bundleID.caseInsensitiveCompare(MeetingContextDetector.calendarOnlyBundleID) == .orderedSame
        }

        var promptSignature: String {
            let normalizedBundleID = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let calendarEventID = calendarHint?.id.trimmedNilIfEmpty?.lowercased() {
                return "calendar|\(calendarEventID)"
            }
            if let normalizedMeetingURL = MeetingContextDetector.normalizedPromptMeetingURL(
                browserURL ?? calendarHint?.conferencingURL
            ) {
                return "url|\(normalizedMeetingURL)"
            }
            if let windowTitle = windowTitle?.trimmedNilIfEmpty {
                let normalizedWindowTitle = MeetingContextDetector.normalizedText(windowTitle)
                guard !normalizedWindowTitle.isEmpty else {
                    return "\(normalizedBundleID)|app|\(app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
                }
                return "\(normalizedBundleID)|title|\(normalizedWindowTitle)"
            }
            return "\(normalizedBundleID)|app|\(app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        }

        var promptSuppressionKey: String {
            let normalizedBundleID = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let calendarEventID = calendarHint?.id.trimmedNilIfEmpty?.lowercased() {
                return "calendar|\(calendarEventID)"
            }
            if let normalizedMeetingURL = MeetingContextDetector.normalizedPromptMeetingURL(
                browserURL ?? calendarHint?.conferencingURL
            ) {
                return "url|\(normalizedMeetingURL)"
            }
            return "\(normalizedBundleID)|app"
        }

        var hasStablePromptIdentity: Bool {
            calendarHint?.id.trimmedNilIfEmpty != nil
                || MeetingContextDetector.normalizedPromptMeetingURL(
                    browserURL ?? calendarHint?.conferencingURL
                ) != nil
        }

        /// Whether two sightings are the same call, not just the same app:
        /// a different calendar event, meeting link, or call provider in the
        /// same browser is a new call. Without either, the same app counts as the same call.
        func isSameCall(as other: DetectedMeeting) -> Bool {
            if let a = calendarHint?.id.trimmedNilIfEmpty, let b = other.calendarHint?.id.trimmedNilIfEmpty {
                return a.caseInsensitiveCompare(b) == .orderedSame
            }
            if let a = MeetingContextDetector.normalizedLifecycleURL(browserURL ?? calendarHint?.conferencingURL),
               let b = MeetingContextDetector.normalizedLifecycleURL(other.browserURL ?? other.calendarHint?.conferencingURL) {
                return a == b
            }
            if !isMicOnlyFallback && !other.isMicOnlyFallback,
               !isCalendarOnly && !other.isCalendarOnly,
               app.name.caseInsensitiveCompare(other.app.name) != .orderedSame {
                return false
            }
            return true
        }

        func matchesLifecycleIdentity(of other: DetectedMeeting) -> Bool {
            if app.bundleID.caseInsensitiveCompare(other.app.bundleID) == .orderedSame {
                return true
            }

            if promptSignature == other.promptSignature {
                return true
            }

            guard hasStablePromptIdentity || other.hasStablePromptIdentity else {
                return false
            }
            return promptSuppressionKey == other.promptSuppressionKey
        }
    }

    var onMeetingDetected: ((DetectedMeeting) async -> Void)?
    var onDetectedMeetingCleared: (() async -> Void)?
    var onMeetingJoined: ((DetectedMeeting) async -> Void)?
    var onLifecycleMeetingUpdated: ((DetectedMeeting) async -> Void)?
    var shouldEndTrackedMeeting: ((MeetingEndCandidate) async -> Bool)?
    var onMeetingLeft: ((DetectedMeeting, LifecycleSignal) async -> Void)?

    private(set) var currentMeeting: DetectedMeeting?

    private let contextExtractor: ContextExtractor
    private let settingsManager: SettingsManager
    private let injectedAudioSignalSource: (any MeetingAudioSignalSource)?
    private let injectedCameraSignalSource: (any MeetingCameraSignalSource)?
    private let calendarHintSource: any MeetingCalendarHintSource
    private var audioSignalSource: (any MeetingAudioSignalSource)?
    private var cameraSignalSource: (any MeetingCameraSignalSource)?

    private struct LifecycleTrackingState {
        var meeting: DetectedMeeting
        var weakEndSignalCount = 0
    }

    struct MeetingEndCandidate: Equatable {
        let meeting: DetectedMeeting
        let lifecycleSignal: LifecycleSignal
        let isCameraActive: Bool
    }

    private struct DismissedPromptState {
        let suppressionKey: String
        let suppressedUntil: Date
        let survivesDetectionDrop: Bool
    }

    enum LifecycleSignal: Equatable {
        case active(DetectedMeeting)
        case ambiguous
        case weakEndSignal
        case strongEndSignal
    }

    enum BrowserTabLifecycleMatch: Equatable {
        case unreadable
        case activeMeeting(DetectedMeeting)
        case expectedTabStillOpenWithoutCallUI
        case expectedTabClosed
    }

    private var appSwitchObserver: NSObjectProtocol?
    private var appTerminationObserver: NSObjectProtocol?
    private let browserURLObserver = BrowserURLChangeObserver()
    private var pendingBrowserEventTask: Task<Void, Never>?
    private var audioSignalTask: Task<Void, Never>?
    private var audioProcessSignalTask: Task<Void, Never>?
    private var audioOutputProcessSignalTask: Task<Void, Never>?
    private var cameraSignalTask: Task<Void, Never>?
    private var pendingDetectionTask: Task<Void, Never>?
    private var pendingAudioDetectionTask: Task<Void, Never>?
    private var lifecycleTrackingState: LifecycleTrackingState?
    private var lifecyclePollingTask: Task<Void, Never>?
    /// Bumped whenever tracking starts or stops, so an evaluation that was
    /// suspended across that change can tell its result is out of date.
    private var lifecycleGeneration = 0
    private let runningApplications: RunningApplicationsProvider
    private let audioDetectionDebounceNanoseconds: UInt64
    private var lastPromptSignature: String?
    private var lastPromptedAt: Date?
    private var recordedPromptSignature: String?
    private var dismissedPromptState: DismissedPromptState?
    private var isMicrophoneActive = false
    private(set) var isCameraActive = false
    private var isMicrophoneDetectionReady = false
    private var activeMicProcessBundleIDs: [String] = []
    private var activeOutputProcessBundleIDs: [String] = []
    private var observedLifecycleAudioCanonicalBundleIDs: Set<String> = []

    /// Call apps whose CoreAudio output runs inside an out-of-process system helper
    /// (e.g. `com.apple.WebKit.GPU` or `com.apple.avconferenced`), so absence from
    /// the app's own bundle ID output list must not trigger app-audio drop stops.
    private nonisolated static let unattributablePerProcessAudioBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.kagi.kagimacos",
        "com.duckduckgo.macos.browser",
        "com.apple.facetime",
    ]

    private static let settleDelay: UInt64 = 900_000_000
    private static let browserEventSettleDelay: UInt64 = 150_000_000
    private nonisolated static let audioDetectionDebounce: UInt64 = 3_000_000_000
    private static let repromptCooldown: TimeInterval = 15 * 60
    private static let dismissedPromptFallbackDuration: TimeInterval = 2 * 60 * 60
    private static let lifecyclePollInterval: UInt64 = 6_000_000_000
    private static let weakEndSignalThreshold = 2
    private static let calendarStartLeadTime: TimeInterval = 10 * 60
    private static let calendarEndGracePeriod: TimeInterval = 10 * 60
    private static let autoStartCalendarMatchThreshold = 4
    nonisolated static let calendarOnlyBundleID = "com.resonance.resonant.calendar"
    private static let calendarOnlyAppName = "Scheduled meeting"

    typealias RunningApplicationsProvider =
        () async -> MeetingCandidateApplications.RunningApplications<NSRunningApplication>

    init(
        contextExtractor: ContextExtractor,
        settingsManager: SettingsManager,
        audioSignalSource: (any MeetingAudioSignalSource)? = nil,
        cameraSignalSource: (any MeetingCameraSignalSource)? = nil,
        calendarHintSource: any MeetingCalendarHintSource,
        runningApplications: @escaping RunningApplicationsProvider = { await MeetingCandidateApplications.running() },
        audioDetectionDebounceNanoseconds: UInt64 = MeetingContextDetector.audioDetectionDebounce
    ) {
        self.runningApplications = runningApplications
        self.audioDetectionDebounceNanoseconds = audioDetectionDebounceNanoseconds
        self.contextExtractor = contextExtractor
        self.settingsManager = settingsManager
        self.injectedAudioSignalSource = audioSignalSource
        self.injectedCameraSignalSource = cameraSignalSource
        self.calendarHintSource = calendarHintSource
    }

    func start() {
        guard appSwitchObserver == nil, audioSignalTask == nil else { return }

        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor [weak self] in
                self?.handleAppActivation(app)
            }
        }

        appTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor [weak self] in
                await self?.handleAppTermination(app)
            }
        }

        let audioSignalSource = activeAudioSignalSource()
        let cameraSignalSource = activeCameraSignalSource()

        isMicrophoneActive = audioSignalSource.currentValue()
        activeMicProcessBundleIDs = audioSignalSource.currentActiveProcessBundleIDs()
        activeOutputProcessBundleIDs = audioSignalSource.currentActiveOutputProcessBundleIDs()
        isMicrophoneDetectionReady = false
        audioSignalTask = Task { [weak self, audioSignalSource] in
            guard let self else { return }
            if self.isMicrophoneActive {
                await self.handleMicrophoneSignal(true)
            }
            for await isActive in audioSignalSource.signals {
                guard !Task.isCancelled else { break }
                await self.handleMicrophoneSignal(isActive)
            }
        }

        audioProcessSignalTask = Task { [weak self, audioSignalSource] in
            guard let self else { return }
            if !Self.canonicalCallAppBundleIDs(from: self.activeMicProcessBundleIDs).isEmpty && !self.isMicrophoneActive {
                self.scheduleAudioDetectionDebounce()
            }
            for await bundleIDs in audioSignalSource.activeProcessBundleIDSignals {
                guard !Task.isCancelled else { break }
                await self.handleActiveMicProcessesChanged(bundleIDs)
            }
        }

        audioOutputProcessSignalTask = Task { [weak self, audioSignalSource] in
            guard let self else { return }
            for await bundleIDs in audioSignalSource.activeOutputProcessBundleIDSignals {
                guard !Task.isCancelled else { break }
                self.activeOutputProcessBundleIDs = bundleIDs
                self.observedLifecycleAudioCanonicalBundleIDs.formUnion(
                    Self.canonicalCallAppBundleIDs(from: bundleIDs)
                )
            }
        }

        isCameraActive = cameraSignalSource.currentValue()
        cameraSignalTask = Task { [weak self, cameraSignalSource] in
            guard let self else { return }
            if self.isCameraActive {
                await self.handleCameraSignal(true)
            }
            for await isActive in cameraSignalSource.signals {
                guard !Task.isCancelled else { break }
                await self.handleCameraSignal(isActive)
            }
        }

        browserURLObserver.onBrowserEvent = { [weak self] app in
            self?.handleBrowserURLEvent(app)
        }
        browserURLObserver.start()

        Task { [weak self] in
            await self?.reevaluateDetection()
        }
    }

    func stop() {
        browserURLObserver.stop()
        pendingBrowserEventTask?.cancel()
        pendingBrowserEventTask = nil
        audioSignalTask?.cancel()
        audioSignalTask = nil
        audioProcessSignalTask?.cancel()
        audioProcessSignalTask = nil
        audioOutputProcessSignalTask?.cancel()
        audioOutputProcessSignalTask = nil
        cameraSignalTask?.cancel()
        cameraSignalTask = nil
        pendingDetectionTask?.cancel()
        pendingDetectionTask = nil
        pendingAudioDetectionTask?.cancel()
        pendingAudioDetectionTask = nil
        setCurrentMeeting(nil)
        stopLifecycleTracking()
        isMicrophoneActive = false
        isCameraActive = false
        isMicrophoneDetectionReady = false
        activeMicProcessBundleIDs = []
        activeOutputProcessBundleIDs = []
        observedLifecycleAudioCanonicalBundleIDs = []

        if let appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appSwitchObserver)
            self.appSwitchObserver = nil
        }

        if let appTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appTerminationObserver)
            self.appTerminationObserver = nil
        }

        releaseSignalSourcesIfNeeded()
    }

    private func activeAudioSignalSource() -> any MeetingAudioSignalSource {
        if let audioSignalSource { return audioSignalSource }
        let source = injectedAudioSignalSource ?? CoreAudioMeetingAudioSignalSource()
        audioSignalSource = source
        return source
    }

    private func activeCameraSignalSource() -> any MeetingCameraSignalSource {
        if let cameraSignalSource { return cameraSignalSource }
        let source = injectedCameraSignalSource ?? CoreMediaIOMeetingCameraSignalSource()
        cameraSignalSource = source
        return source
    }

    private func releaseSignalSourcesIfNeeded() {
        if injectedAudioSignalSource == nil {
            audioSignalSource = nil
        }
        if injectedCameraSignalSource == nil {
            cameraSignalSource = nil
        }
    }

    func evaluateFrontmostApplication() async {
        guard let app = NSWorkspace.shared.frontmostApplication else {
            if !shouldPreserveActiveMicFallbackCurrentMeeting {
                setCurrentMeeting(nil)
            }
            return
        }
        await evaluate(app)
    }

    func reevaluateDetection() async {
        await evaluateFrontmostApplication()
        guard Self.shouldScanForActiveMeeting(
            isMicrophoneDetectionReady: isMicrophoneDetectionReady,
            isCameraActive: isCameraActive,
            isCalendarHintsEnabled: settingsManager.meetingUseCalendarHints
        ) else { return }
        await scanRunningApplicationsForActiveMeeting()
    }

    func beginLifecycleTracking(for meeting: DetectedMeeting) {
        lifecycleGeneration &+= 1
        observedLifecycleAudioCanonicalBundleIDs =
            Self.canonicalCallAppBundleIDs(from: activeMicProcessBundleIDs)
            .union(Self.canonicalCallAppBundleIDs(from: activeOutputProcessBundleIDs))
        lifecycleTrackingState = LifecycleTrackingState(meeting: meeting)
        ensureLifecyclePolling()
    }

    func stopLifecycleTracking() {
        lifecyclePollingTask?.cancel()
        lifecyclePollingTask = nil
        lifecycleGeneration &+= 1
        lifecycleTrackingState = nil
        observedLifecycleAudioCanonicalBundleIDs = []
    }

    func refreshLifecycleTracking() async {
        await evaluateTrackedMeeting()
    }

    func isBundleIDHoldingMicrophone(_ bundleID: String) -> Bool {
        Self.isBundleIDHoldingMicrophone(
            bundleID,
            activeMicProcessBundleIDs: activeMicProcessBundleIDs
        )
    }

    var supportsPerProcessAudioInspection: Bool {
        if let audioSignalSource {
            return audioSignalSource.supportsPerProcessAudioInspection
        }
        if let injectedAudioSignalSource {
            return injectedAudioSignalSource.supportsPerProcessAudioInspection
        }
        if #available(macOS 14.2, *) { return true }
        return false
    }

    func isBundleIDProducingAudioOutput(_ bundleID: String) -> Bool {
        Self.isBundleIDInActiveAudioProcesses(
            bundleID,
            activeBundleIDs: activeOutputProcessBundleIDs
        )
    }

    func trackedAppOutputState(for bundleID: String) -> Bool? {
        observedLifecycleAudioCanonicalBundleIDs.formUnion(
            Self.canonicalCallAppBundleIDs(from: activeMicProcessBundleIDs)
        )
        observedLifecycleAudioCanonicalBundleIDs.formUnion(
            Self.canonicalCallAppBundleIDs(from: activeOutputProcessBundleIDs)
        )
        return Self.trackedAppOutputState(
            for: bundleID,
            supportsInspection: supportsPerProcessAudioInspection,
            activeOutputBundleIDs: activeOutputProcessBundleIDs,
            observedCanonicalAudioBundleIDs: observedLifecycleAudioCanonicalBundleIDs
        )
    }

    nonisolated static func trackedAppOutputState(
        for bundleID: String,
        supportsInspection: Bool,
        activeOutputBundleIDs: [String],
        observedCanonicalAudioBundleIDs: Set<String>
    ) -> Bool? {
        guard supportsInspection else { return nil }
        let target = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty, !unattributablePerProcessAudioBundleIDs.contains(target) else {
            return nil
        }
        if isBundleIDInActiveAudioProcesses(target, activeBundleIDs: activeOutputBundleIDs) {
            return true
        }
        guard observedCanonicalAudioBundleIDs.contains(target) else {
            return nil
        }
        return false
    }

    func detectActiveMeetingForLazyAttachment() async -> DetectedMeeting? {
        if let currentMeeting, !currentMeeting.isCalendarOnly {
            return currentMeeting
        }
        let calendarHints = await activeCalendarHints()
        if let detected = await detectMeetingAcrossRunningApplications(calendarHints: calendarHints) {
            return detected
        }
        return Self.detectMeetingFromActiveMicProcesses(
            activeMicProcessBundleIDs,
            calendarHints: calendarHints
        )
    }

    func requestCalendarAuthorizationIfNeeded(userInitiated: Bool = false) async -> Bool {
        await calendarHintSource.requestAuthorizationIfNeeded(userInitiated: userInitiated)
    }

    func recordPromptDismissal(for meeting: DetectedMeeting, now: Date = Date()) {
        dismissedPromptState = DismissedPromptState(
            suppressionKey: meeting.promptSuppressionKey,
            suppressedUntil: Self.dismissedPromptDeadline(for: meeting, now: now),
            survivesDetectionDrop: meeting.hasStablePromptIdentity
        )
    }

    func markMeetingRecorded(for meeting: DetectedMeeting?) {
        recordedPromptSignature = meeting?.promptSignature
    }

    func clearPromptCooldown() {
        lastPromptSignature = nil
        lastPromptedAt = nil
        recordedPromptSignature = nil
    }

    private func handleBrowserURLEvent(_ app: NSRunningApplication) {
        log.info("handleBrowserURLEvent bundle=\(app.bundleIdentifier ?? "nil", privacy: .public)")
        pendingBrowserEventTask?.cancel()
        pendingBrowserEventTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.browserEventSettleDelay)
            guard !Task.isCancelled else { return }
            await self?.evaluate(app)
        }
    }

    private func handleAppActivation(_ app: NSRunningApplication) {
        pendingDetectionTask?.cancel()
        pendingDetectionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.settleDelay)
            guard !Task.isCancelled else { return }
            await self?.evaluate(app)
        }
    }

    private func handleAppTermination(_ app: NSRunningApplication) async {
        guard let bundleID = app.bundleIdentifier?.lowercased(),
              let trackedMeeting = lifecycleTrackingState?.meeting,
              trackedMeeting.app.bundleID.lowercased() == bundleID
        else {
            return
        }

        await requestTrackedMeetingEnd(trackedMeeting, signal: .strongEndSignal)
    }

    private var shouldPreserveActiveMicFallbackCurrentMeeting: Bool {
        currentMeeting.map {
            $0.isMicOnlyFallback && Self.isBundleIDHoldingMicrophone(
                $0.app.bundleID,
                activeMicProcessBundleIDs: activeMicProcessBundleIDs
            )
        } ?? false
    }

    func evaluate(_ app: NSRunningApplication) async {
        log.info("evaluate bundle=\(app.bundleIdentifier ?? "nil", privacy: .public)")
        if let ownBundleID = Bundle.main.bundleIdentifier,
           app.bundleIdentifier == ownBundleID {
            return
        }

        let hadCurrentMeetingBeforeEvaluate = currentMeeting != nil

        let context = await contextExtractor.extract(
            from: app,
            captureRichContext: true,
            allowBrowserAutomationFallback: false
        )
        let browserHost = Self.sanitizedLogHost(for: context.browserURL)
        log.info("extracted browserHost=\(browserHost, privacy: .public)")
        if let detectedMeeting = Self.detectMeeting(from: context) {
            log.info("detectMeeting=yes bundle=\(detectedMeeting.app.bundleID, privacy: .public) eligible=\(detectedMeeting.autoStartEligible)")
            let matchedHint = Self.bestCalendarHint(for: detectedMeeting, hints: await activeCalendarHints())
            let enrichedMeeting = detectedMeeting.replacingCalendarHint(matchedHint)
            setCurrentMeeting(enrichedMeeting)
            if settingsManager.meetingRecordingEnabled,
               settingsManager.meetingJoinPromptEnabled,
               Self.shouldPromptImmediately(enrichedMeeting) {
                await deliverPromptIfNeeded(for: enrichedMeeting)
            }
        } else {
            log.info("detectMeeting=no")
            // Keep an active mic-only background call intact while its app still holds the mic
            // so switching to an unrelated app does not erase a "Not now" dismissal.
            if !shouldPreserveActiveMicFallbackCurrentMeeting {
                setCurrentMeeting(nil)
            }
        }

        log.info("gating micReady=\(self.isMicrophoneDetectionReady) camera=\(self.isCameraActive) calendarHints=\(self.settingsManager.meetingUseCalendarHints) promptEnabled=\(self.settingsManager.meetingJoinPromptEnabled)")
        guard Self.shouldScanForActiveMeeting(
            isMicrophoneDetectionReady: isMicrophoneDetectionReady,
            isCameraActive: isCameraActive,
            isCalendarHintsEnabled: settingsManager.meetingUseCalendarHints
        ) else {
            if hadCurrentMeetingBeforeEvaluate && currentMeeting == nil {
                await onDetectedMeetingCleared?()
            }
            return
        }
        await scanRunningApplicationsForActiveMeeting(preferredBundleID: app.bundleIdentifier)
        if hadCurrentMeetingBeforeEvaluate && currentMeeting == nil {
            await onDetectedMeetingCleared?()
        }
    }

    /// Camera activation is a high-confidence meeting signal — no debounce, immediate scan.
    private func handleCameraSignal(_ isActive: Bool) async {
        isCameraActive = isActive
        guard isActive else { return }

        guard settingsManager.meetingRecordingEnabled,
              settingsManager.meetingJoinPromptEnabled || settingsManager.meetingAutoStartEnabled
        else {
            return
        }

        await scanRunningApplicationsForActiveMeeting()
    }

    private func handleMicrophoneSignal(_ isActive: Bool) async {
        isMicrophoneActive = isActive

        guard isActive else {
            if Self.canonicalCallAppBundleIDs(from: activeMicProcessBundleIDs).isEmpty {
                pendingAudioDetectionTask?.cancel()
                pendingAudioDetectionTask = nil
                isMicrophoneDetectionReady = false
                await clearMicOnlyCurrentMeetingIfNeeded()
            }
            return
        }

        pendingAudioDetectionTask?.cancel()
        pendingAudioDetectionTask = nil
        scheduleAudioDetectionDebounce()
    }

    private func handleActiveMicProcessesChanged(_ bundleIDs: [String]) async {
        let previousCallApps = Self.canonicalCallAppBundleIDs(from: activeMicProcessBundleIDs)
        let newCallApps = Self.canonicalCallAppBundleIDs(from: bundleIDs)
        activeMicProcessBundleIDs = bundleIDs
        observedLifecycleAudioCanonicalBundleIDs.formUnion(newCallApps)

        if newCallApps.isEmpty {
            await clearMicOnlyCurrentMeetingIfNeeded()
            if !isMicrophoneActive {
                pendingAudioDetectionTask?.cancel()
                pendingAudioDetectionTask = nil
                isMicrophoneDetectionReady = false
            }
            return
        }

        let currentMicFallbackReleased = currentMeeting.map { meeting in
            meeting.isMicOnlyFallback
                && !Self.isBundleIDHoldingMicrophone(
                    meeting.app.bundleID,
                    activeMicProcessBundleIDs: bundleIDs
                )
        } ?? false
        if currentMicFallbackReleased {
            setCurrentMeeting(nil)
        }

        let addedCallApps = newCallApps.subtracting(previousCallApps)
        if !addedCallApps.isEmpty {
            pendingAudioDetectionTask?.cancel()
            pendingAudioDetectionTask = nil
            scheduleAudioDetectionDebounce()
        } else if currentMicFallbackReleased {
            if isMicrophoneDetectionReady {
                await scanRunningApplicationsForActiveMeeting()
                if currentMeeting == nil {
                    await onDetectedMeetingCleared?()
                }
            } else if pendingAudioDetectionTask == nil {
                scheduleAudioDetectionDebounce()
            }
        }
    }

    private func clearMicOnlyCurrentMeetingIfNeeded() async {
        guard let currentMeeting, currentMeeting.isMicOnlyFallback else {
            return
        }
        setCurrentMeeting(nil)
        await onDetectedMeetingCleared?()
    }

    private func scheduleAudioDetectionDebounce() {
        guard settingsManager.meetingRecordingEnabled,
              settingsManager.meetingJoinPromptEnabled
                || settingsManager.meetingAutoStartEnabled
                || !settingsManager.meetingTimelineAutoRecordEventIDs.isEmpty
        else {
            return
        }

        isMicrophoneDetectionReady = false
        let debounceNanoseconds = audioDetectionDebounceNanoseconds
        pendingAudioDetectionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: debounceNanoseconds)
            guard !Task.isCancelled else { return }
            await self?.finishAudioDetectionDebounce()
        }
    }

    private func finishAudioDetectionDebounce() async {
        pendingAudioDetectionTask = nil
        guard isMicrophoneActive || !Self.canonicalCallAppBundleIDs(from: activeMicProcessBundleIDs).isEmpty else {
            return
        }
        isMicrophoneDetectionReady = true
        await scanRunningApplicationsForActiveMeeting()
    }

    private func scanRunningApplicationsForActiveMeeting(preferredBundleID: String? = nil) async {
        guard settingsManager.meetingRecordingEnabled else { return }
        let perEventAutoRecord = isMarkedForAutoRecord(preferredBundleID: preferredBundleID)
        guard settingsManager.meetingJoinPromptEnabled || settingsManager.meetingAutoStartEnabled || perEventAutoRecord else { return }
        let calendarHints = await activeCalendarHints()
        let contextDetected = await detectMeetingAcrossRunningApplications(
            preferredBundleID: preferredBundleID,
            calendarHints: calendarHints
        )
        // Re-read live post-await mic state so a call that released the mic while
        // tab/context extraction was running never triggers a stale fallback prompt.
        let micFallbackMeeting = (contextDetected == nil && isMicrophoneDetectionReady)
            ? Self.detectMeetingFromActiveMicProcesses(
                activeMicProcessBundleIDs,
                calendarHints: calendarHints
            )
            : nil
        guard let detectedMeeting =
            contextDetected
            ?? micFallbackMeeting
            ?? Self.calendarOnlyMeeting(from: calendarHints)
        else {
            return
        }

        let hasRuntimeMeetingSignal = isMicrophoneDetectionReady || isCameraActive
        let calendarPrimed = Self.isCalendarAutomationPrimed(detectedMeeting) || detectedMeeting.isCalendarOnly
        guard hasRuntimeMeetingSignal || calendarPrimed else { return }

        setCurrentMeeting(detectedMeeting)

        let matchedEventAutoRecord = isMarkedForAutoRecord(eventID: detectedMeeting.calendarHint?.id)

        if matchedEventAutoRecord {
            if Self.shouldStartMarkedAutoRecord(
                detectedMeeting,
                hasRuntimeMeetingSignal: hasRuntimeMeetingSignal
            ) {
                await onMeetingJoined?(detectedMeeting)
            } else if detectedMeeting.isMicOnlyFallback, settingsManager.meetingJoinPromptEnabled {
                await deliverPromptIfNeeded(for: detectedMeeting)
            }
        } else if settingsManager.meetingJoinPromptEnabled {
            await deliverPromptIfNeeded(for: detectedMeeting)
        } else if settingsManager.meetingAutoStartEnabled && Self.shouldAutoStart(detectedMeeting) {
            await onMeetingJoined?(detectedMeeting)
        }
    }

    private func isMarkedForAutoRecord(eventID: String?) -> Bool {
        guard let eventID = eventID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !eventID.isEmpty else {
            return false
        }
        return settingsManager.meetingTimelineAutoRecordEventIDs.contains(eventID)
    }

    /// Quick pre-gate: if any currently active calendar event is flagged for auto-record,
    /// force the scan to proceed even when the global autoStart/joinPrompt toggles are off.
    private func isMarkedForAutoRecord(preferredBundleID: String?) -> Bool {
        guard !settingsManager.meetingTimelineAutoRecordEventIDs.isEmpty else { return false }
        return true
    }

    private func detectMeetingAcrossRunningApplications(
        preferredBundleID: String? = nil,
        calendarHints: [MeetingCalendarHint]
    ) async -> DetectedMeeting? {
        var bestMatch: DetectedMeeting?
        var bestScore = Int.min

        for app in await orderedMeetingCandidateApplications(preferredBundleID: preferredBundleID) {
            let context = await contextExtractor.extract(
                from: app,
                captureRichContext: true,
                allowBrowserAutomationFallback: false
            )
            let detectedMeeting: DetectedMeeting?
            if let contextMeeting = Self.detectMeeting(from: context) {
                detectedMeeting = contextMeeting
            } else {
                detectedMeeting = await detectBrowserMeetingAcrossTabs(from: app)
            }
            guard let detectedMeeting else {
                log.debug("scan_candidate_no_match bundle=\(app.bundleIdentifier ?? "nil", privacy: .public)")
                continue
            }

            let matchedHint = Self.bestCalendarHint(for: detectedMeeting, hints: calendarHints)
            let enrichedMeeting = detectedMeeting.replacingCalendarHint(matchedHint)
            let score = matchedHint.map { Self.calendarMatchScore(for: detectedMeeting, hint: $0) } ?? 0

            if bestMatch == nil || score > bestScore {
                bestMatch = enrichedMeeting
                bestScore = score
            }
        }

        return bestMatch
    }

    private func inspectBrowserTabsForLifecycle(
        from app: NSRunningApplication,
        expected: DetectedMeeting
    ) async -> BrowserTabLifecycleMatch {
        guard BrowserCatalog.isBrowser(app.bundleIdentifier) else {
            return .unreadable
        }
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? BrowserCatalog.displayName(for: bundleID) ?? ""

        let snapshot = await Task.detached(priority: .utility) {
            BrowserAutomationSupport.allTabSnapshot(
                bundleId: bundleID,
                allowUserPrompt: false
            )
        }.value

        return Self.matchBrowserTabsForLifecycle(
            tabContexts: snapshot.tabs,
            readableTabCount: snapshot.readableTabCount,
            hadUnreadableTabs: snapshot.hadUnreadableTabs,
            appName: appName,
            bundleID: bundleID,
            expected: expected
        )
    }

    static func matchBrowserTabsForLifecycle(
        tabContexts: [BrowserAutomationSupport.TabContext],
        readableTabCount: Int? = nil,
        hadUnreadableTabs: Bool = false,
        appName: String,
        bundleID: String,
        expected: DetectedMeeting
    ) -> BrowserTabLifecycleMatch {
        let totalReadableTabs = readableTabCount ?? tabContexts.count
        guard totalReadableTabs > 0 else {
            return .unreadable
        }

        let expectedMessagingURL: String?
        if let expectedURL = expected.browserURL,
           let expectedHost = normalizedHost(from: expectedURL),
           browserMessagingCallName(host: expectedHost) != nil {
            expectedMessagingURL = normalizedLifecycleURL(expectedURL)
        } else {
            expectedMessagingURL = nil
        }
        var sawExpectedMessagingTab = false
        var sawTabWithMissingURL = hadUnreadableTabs

        for tabContext in tabContexts {
            if tabContext.browserURL?.trimmedNilIfEmpty == nil {
                sawTabWithMissingURL = true
            }
            var context = ContextExtractor.Context()
            context.appName = appName
            context.bundleId = bundleID
            context.windowTitle = tabContext.windowTitle ?? ""
            context.browserURL = tabContext.browserURL ?? ""

            if looksLikeExplicitMeetingEnd(context, expected: expected) {
                continue
            }

            if let detectedMeeting = Self.detectMeeting(from: context),
               detectedMeeting.app.bundleID.caseInsensitiveCompare(expected.app.bundleID) == .orderedSame,
               detectedMeeting.isSameCall(as: expected) {
                return .activeMeeting(detectedMeeting)
            }

            if let expectedMessagingURL,
               let tabURL = normalizedLifecycleURL(context.browserURL),
               tabURL == expectedMessagingURL {
                sawExpectedMessagingTab = true
            }
        }

        if sawExpectedMessagingTab {
            return .expectedTabStillOpenWithoutCallUI
        }
        return sawTabWithMissingURL ? .unreadable : .expectedTabClosed
    }

    private func detectBrowserMeetingAcrossTabs(from app: NSRunningApplication) async -> DetectedMeeting? {
        guard BrowserCatalog.isBrowser(app.bundleIdentifier) else { return nil }
        let bundleID = app.bundleIdentifier ?? ""
        let appName = app.localizedName ?? BrowserCatalog.displayName(for: bundleID) ?? ""

        let tabContexts = await Task.detached(priority: .utility) {
            BrowserAutomationSupport.allTabContexts(
                bundleId: bundleID,
                allowUserPrompt: false
            )
        }.value

        for tabContext in tabContexts {
            var context = ContextExtractor.Context()
            context.appName = appName
            context.bundleId = bundleID
            context.windowTitle = tabContext.windowTitle ?? ""
            context.browserURL = tabContext.browserURL ?? ""

            if let detectedMeeting = Self.detectMeeting(from: context) {
                let browserHost = Self.sanitizedLogHost(for: context.browserURL)
                log.info("detectMeeting=browser_tab bundle=\(bundleID, privacy: .public) host=\(browserHost, privacy: .public)")
                return detectedMeeting
            }
        }

        if !tabContexts.isEmpty {
            log.debug("browser_tab_scan_no_match bundle=\(bundleID, privacy: .public) tabs=\(tabContexts.count)")
        }
        return nil
    }

    private static func sanitizedLogHost(for rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "none" }
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            return host
        }
        return "redacted"
    }

    /// Launch Services is read off the main thread (APPLE-IOS-90); see
    /// `MeetingCandidateApplications`.
    private func orderedMeetingCandidateApplications(preferredBundleID: String? = nil) async -> [NSRunningApplication] {
        MeetingCandidateApplications.ordered(
            await runningApplications(),
            ownBundleID: Bundle.main.bundleIdentifier,
            preferredBundleID: preferredBundleID,
            canHostMeeting: Self.canHostMeeting(bundleID:)
        )
    }

    private func deliverPromptIfNeeded(for detectedMeeting: DetectedMeeting) async {
        let now = Date()
        if shouldSuppressDismissedPrompt(for: detectedMeeting, now: now) {
            return
        }
        guard Self.shouldPrompt(
            signature: detectedMeeting.promptSignature,
            lastSignature: lastPromptSignature,
            lastPromptedAt: lastPromptedAt,
            now: now
        ) else {
            return
        }

        lastPromptSignature = detectedMeeting.promptSignature
        lastPromptedAt = now
        await onMeetingDetected?(detectedMeeting)
    }

    private func ensureLifecyclePolling() {
        guard lifecyclePollingTask == nil else { return }

        lifecyclePollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.lifecyclePollInterval)
                guard !Task.isCancelled else { return }
                await self?.evaluateTrackedMeeting()
            }
        }
    }

    private func evaluateTrackedMeeting() async {
        guard var tracking = lifecycleTrackingState else { return }
        // The application lookups below suspend while Launch Services is
        // read in the background. Tracking can stop, or restart for another
        // recording, in that time; a result for the old tracking must not
        // end the new one.
        let generation = lifecycleGeneration
        if tracking.meeting.isCalendarOnly {
            let promotedMeeting = await promotedCalendarOnlyLifecycleMeeting(from: tracking.meeting)
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            if let promotedMeeting {
                lifecycleTrackingState = LifecycleTrackingState(meeting: promotedMeeting)
                setCurrentMeeting(promotedMeeting)
                await onLifecycleMeetingUpdated?(promotedMeeting)
                return
            }

            if Self.calendarSuggestsMeetingEnded(tracking.meeting, now: Date()) {
                await requestTrackedMeetingEnd(tracking.meeting, signal: .weakEndSignal)
            }
            return
        }

        let running = await runningApplications()
        guard generation == lifecycleGeneration, !Task.isCancelled else { return }
        guard let runningApp = MeetingCandidateApplications.first(
            in: running,
            bundleID: tracking.meeting.app.bundleID
        ) else {
            await requestTrackedMeetingEnd(tracking.meeting, signal: .strongEndSignal)
            return
        }

        let context = await contextExtractor.extract(
            from: runningApp,
            captureRichContext: true,
            allowBrowserAutomationFallback: false
        )
        guard generation == lifecycleGeneration, !Task.isCancelled else { return }
        // From the off-main snapshot: reading `frontmostApplication` here
        // would block the main thread on Launch Services every poll.
        let isFrontmostTrackedApp =
            running.frontmostBundleID?.lowercased()
            == tracking.meeting.app.bundleID.lowercased()

        // Evaluate explicit foreground end text before inspecting background tabs so a
        // duplicate pre-join/background tab cannot override "You left the meeting" / "Meeting ended".
        // URL-only landing pages (e.g., opening meet.google.com/landing in a second tab while
        // the original room is still live and holding the mic) still inspect background tabs.
        let explicitMeetingEndText = Self.looksLikeExplicitMeetingEndText(context, expected: tracking.meeting)
        let frontMeeting = Self.detectMeeting(from: context)
        let frontMatchesExpected = frontMeeting.map {
            $0.app.bundleID.caseInsensitiveCompare(tracking.meeting.app.bundleID) == .orderedSame
                && $0.isSameCall(as: tracking.meeting)
        } ?? false

        // For browser meetings with a known URL, inspect all open tabs before trusting
        // browser-wide mic ownership: if we can read the browser's tabs and the meeting
        // tab is gone, another tab holding the mic must not keep the ended call alive.
        var browserTabMatch: BrowserTabLifecycleMatch?
        if !explicitMeetingEndText,
           !frontMatchesExpected,
           tracking.meeting.browserURL?.trimmedNilIfEmpty != nil,
           BrowserCatalog.isBrowser(tracking.meeting.app.bundleID) {
            let inspection = await inspectBrowserTabsForLifecycle(
                from: runningApp,
                expected: tracking.meeting
            )
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            browserTabMatch = inspection
        }

        let trackedAppHoldingMic = Self.isBundleIDHoldingMicrophone(
            tracking.meeting.app.bundleID,
            activeMicProcessBundleIDs: activeMicProcessBundleIDs
        )

        let signal = Self.resolveLifecycleSignal(
            for: context,
            expected: tracking.meeting,
            isFrontmostApp: isFrontmostTrackedApp,
            isTrackedAppHoldingMic: trackedAppHoldingMic,
            browserTabMatch: browserTabMatch
        )

        switch signal {
        case .active(let updatedMeeting):
            tracking.meeting = Self.mergeCalendarHint(from: tracking.meeting, into: updatedMeeting)
            tracking.weakEndSignalCount = 0
            lifecycleTrackingState = tracking
            await onLifecycleMeetingUpdated?(tracking.meeting)
        case .ambiguous:
            if Self.calendarSuggestsMeetingEnded(tracking.meeting, now: Date()) {
                await requestTrackedMeetingEnd(tracking.meeting, signal: .weakEndSignal)
                return
            }
            tracking.weakEndSignalCount = 0
            lifecycleTrackingState = tracking
            if !trackedAppHoldingMic, shouldEndTrackedMeeting != nil {
                await requestTrackedMeetingEnd(tracking.meeting, signal: .ambiguous)
            }
        case .weakEndSignal:
            if Self.calendarSuggestsMeetingEnded(tracking.meeting, now: Date()) {
                await requestTrackedMeetingEnd(tracking.meeting, signal: .weakEndSignal)
                return
            }
            tracking.weakEndSignalCount += 1
            lifecycleTrackingState = tracking
            guard tracking.weakEndSignalCount >= Self.weakEndSignalThreshold else { return }
            await requestTrackedMeetingEnd(tracking.meeting, signal: .weakEndSignal)
        case .strongEndSignal:
            await requestTrackedMeetingEnd(tracking.meeting, signal: .strongEndSignal)
        }
    }

    private func promotedCalendarOnlyLifecycleMeeting(
        from calendarOnlyMeeting: DetectedMeeting
    ) async -> DetectedMeeting? {
        guard let hint = calendarOnlyMeeting.calendarHint else { return nil }
        guard let detectedMeeting = await detectMeetingAcrossRunningApplications(calendarHints: [hint]) else {
            return nil
        }
        guard Self.shouldPromoteCalendarOnlyLifecycle(
            from: calendarOnlyMeeting,
            to: detectedMeeting,
            now: Date()
        ) else {
            return nil
        }

        return Self.mergeCalendarHint(from: calendarOnlyMeeting, into: detectedMeeting)
    }

    private func activeCalendarHints(now: Date = Date()) async -> [MeetingCalendarHint] {
        guard settingsManager.meetingUseCalendarHints else { return [] }
        return await calendarHintSource.activeMeetingHints(now: now)
    }

    private func requestTrackedMeetingEnd(
        _ meeting: DetectedMeeting,
        signal: LifecycleSignal
    ) async {
        let candidate = MeetingEndCandidate(
            meeting: meeting,
            lifecycleSignal: signal,
            isCameraActive: isCameraActive
        )
        if let shouldEndTrackedMeeting {
            // Tracking can stop, or restart for another recording, while
            // the end is being confirmed; an answer about the old meeting
            // must not stop the new recording.
            let generation = lifecycleGeneration
            let shouldEnd = await shouldEndTrackedMeeting(candidate)
            guard shouldEnd, generation == lifecycleGeneration else { return }
        }

        await handleTrackedMeetingEnded(meeting, signal: signal)
    }

    private func handleTrackedMeetingEnded(
        _ meeting: DetectedMeeting,
        signal: LifecycleSignal
    ) async {
        stopLifecycleTracking()
        let hadCurrentMeeting = currentMeeting != nil
        if currentMeeting?.app.bundleID.lowercased() == meeting.app.bundleID.lowercased() {
            setCurrentMeeting(nil)
        }
        if hadCurrentMeeting && currentMeeting == nil {
            await onDetectedMeetingCleared?()
        }
        await onMeetingLeft?(meeting, signal)
    }

    private func setCurrentMeeting(_ meeting: DetectedMeeting?) {
        currentMeeting = meeting
        if meeting == nil {
            if dismissedPromptState?.survivesDetectionDrop != true {
                dismissedPromptState = nil
            }
            if let recorded = recordedPromptSignature, recorded == lastPromptSignature {
                lastPromptSignature = nil
                lastPromptedAt = nil
                recordedPromptSignature = nil
            }
        }
    }

    private func shouldSuppressDismissedPrompt(for meeting: DetectedMeeting, now: Date) -> Bool {
        guard let dismissedPromptState else { return false }
        guard Self.shouldSuppressDismissedPrompt(
            suppressionKey: meeting.promptSuppressionKey,
            dismissedPromptKey: dismissedPromptState.suppressionKey,
            dismissedUntil: dismissedPromptState.suppressedUntil,
            now: now
        ) else {
            self.dismissedPromptState = nil
            return false
        }
        return true
    }

    static func shouldPrompt(
        signature: String,
        lastSignature: String?,
        lastPromptedAt: Date?,
        now: Date = Date()
    ) -> Bool {
        guard let lastSignature, let lastPromptedAt else { return true }
        guard lastSignature == signature else { return true }
        return now.timeIntervalSince(lastPromptedAt) >= repromptCooldown
    }

    static func shouldSuppressDismissedPrompt(
        suppressionKey: String,
        dismissedPromptKey: String?,
        dismissedUntil: Date?,
        now: Date = Date()
    ) -> Bool {
        guard let dismissedPromptKey, let dismissedUntil else { return false }
        guard dismissedPromptKey == suppressionKey else { return false }
        return now < dismissedUntil
    }

    static func shouldScanForActiveMeeting(
        isMicrophoneDetectionReady: Bool,
        isCameraActive: Bool,
        isCalendarHintsEnabled: Bool
    ) -> Bool {
        isMicrophoneDetectionReady || isCameraActive || isCalendarHintsEnabled
    }

    static func resolveLifecycleSignal(
        for context: ContextExtractor.Context,
        expected: DetectedMeeting,
        isFrontmostApp: Bool,
        isTrackedAppHoldingMic: Bool,
        browserTabMatch: BrowserTabLifecycleMatch? = nil
    ) -> LifecycleSignal {
        if looksLikeExplicitMeetingEndText(context, expected: expected) {
            return .strongEndSignal
        }

        if looksLikeExplicitMeetingEndURL(context, expected: expected) {
            if isTrackedAppHoldingMic {
                switch browserTabMatch {
                case .activeMeeting(let matchedMeeting):
                    return .active(matchedMeeting)
                case .unreadable:
                    return .active(expected)
                case .expectedTabStillOpenWithoutCallUI, .expectedTabClosed, nil:
                    break
                }
            }
            return .strongEndSignal
        }

        if let browserTabMatch {
            switch browserTabMatch {
            case .activeMeeting(let matchedMeeting):
                return .active(matchedMeeting)
            case .expectedTabClosed:
                return lifecycleSignal(
                    for: context,
                    expected: expected,
                    isFrontmostApp: isFrontmostApp,
                    isTrackedAppHoldingMic: false
                )
            case .expectedTabStillOpenWithoutCallUI, .unreadable:
                break
            }
        }

        return lifecycleSignal(
            for: context,
            expected: expected,
            isFrontmostApp: isFrontmostApp,
            isTrackedAppHoldingMic: isTrackedAppHoldingMic
        )
    }

    static func lifecycleSignal(
        for context: ContextExtractor.Context,
        expected: DetectedMeeting,
        isFrontmostApp: Bool,
        isTrackedAppHoldingMic: Bool = false
    ) -> LifecycleSignal {
        if looksLikeExplicitMeetingEnd(context, expected: expected) {
            return .strongEndSignal
        }

        // Mic-only fallback recordings have no verified tab/window identity: track them strictly
        // by microphone ownership so opening an unrelated pre-join tab (e.g., Google Meet) in
        // the same browser never hijacks the tracked call, and releasing the mic always ends cleanly.
        if expected.isMicOnlyFallback {
            return isTrackedAppHoldingMic ? .active(expected) : .weakEndSignal
        }

        if let detectedMeeting = detectMeeting(from: context),
           detectedMeeting.app.bundleID.caseInsensitiveCompare(expected.app.bundleID) == .orderedSame,
           detectedMeeting.isSameCall(as: expected) {
            return .active(detectedMeeting)
        }

        if isTrackedAppHoldingMic {
            return .active(expected)
        }

        if expected.browserURL?.trimmedNilIfEmpty != nil || BrowserCatalog.isBrowser(expected.app.bundleID) {
            return .weakEndSignal
        }

        return isFrontmostApp ? .weakEndSignal : .ambiguous
    }

    static func shouldAutoStopAfterMicrophoneInactivity(_ signal: LifecycleSignal) -> Bool {
        switch signal {
        case .weakEndSignal, .strongEndSignal:
            return true
        case .active, .ambiguous:
            return false
        }
    }

    static func canHostMeeting(bundleID: String?) -> Bool {
        guard let normalizedBundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalizedBundleID.isEmpty
        else {
            return false
        }

        return BrowserCatalog.isBrowser(normalizedBundleID) || nativeMeetingBundleIDs.contains(normalizedBundleID)
    }

    /// Non-call microphone users (screen recorders, voice-memo apps, dictation tools, rival note-takers)
    /// that must never trigger a Meeting Companion prompt from per-process mic detection.
    private nonisolated static let excludedMicProcessBundlePrefixes: [String] = [
        "com.resonance",
        "com.granola.app",
        "com.superduper.superwhisper",
        "com.seewillow",
        "com.apple.siri",
        "com.apple.speechrecognitioncore",
        "com.apple.corespeech",
        "com.apple.replayd",
        "com.apple.quicktimeplayerx",
        "com.apple.voicememos",
        "tv.tella",
        "com.loom",
        "com.timpler.screenstudio",
        "com.obsproject",
        "com.descript",
        "com.cleanshot",
        "pl.maketheweb.cleanshotx",
        "com.telestream.screenflow",
        "com.techsmith.camtasia",
    ]

    private nonisolated static let nativeMeetingBundleIDsByLongestPrefix: [String] =
        nativeMeetingBundleIDs.sorted { $0.count > $1.count }

    private nonisolated static let browserBundleIDsByLongestPrefix: [String] =
        BrowserCatalog.allBundleIDs.sorted { $0.count > $1.count }

    /// Maps a CoreAudio mic-holding process bundle ID (including browser/Electron helpers such as
    /// `com.aircbrowser.Airc.helper` or `com.microsoft.teams2.modulehost`) to its canonical
    /// meeting-capable app bundle ID, or returns `nil` for non-call / excluded processes.
    nonisolated static func canonicalCallAppBundleID(forMicProcessBundleID rawBundleID: String) -> String? {
        let normalized = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        if excludedMicProcessBundlePrefixes.contains(where: { normalized == $0 || normalized.hasPrefix($0 + ".") }) {
            return nil
        }

        if nativeMeetingBundleIDs.contains(normalized) || BrowserCatalog.isBrowser(normalized) {
            return normalized
        }

        if normalized.hasPrefix("com.microsoft.teams2.") {
            return "com.microsoft.teams2"
        }
        if normalized.hasPrefix("com.microsoft.teams.") {
            return "com.microsoft.teams"
        }
        if normalized.hasPrefix("us.zoom.") {
            return "us.zoom.xos"
        }

        for candidate in nativeMeetingBundleIDsByLongestPrefix where normalized.hasPrefix(candidate + ".") {
            return candidate
        }
        for browser in browserBundleIDsByLongestPrefix where normalized.hasPrefix(browser + ".") {
            return browser
        }

        return nil
    }

    nonisolated static func canonicalCallAppBundleIDs(from rawBundleIDs: [String]) -> Set<String> {
        Set(rawBundleIDs.compactMap(canonicalCallAppBundleID(forMicProcessBundleID:)))
    }

    nonisolated static func isBundleIDHoldingMicrophone(
        _ bundleID: String,
        activeMicProcessBundleIDs: [String]
    ) -> Bool {
        isBundleIDInActiveAudioProcesses(bundleID, activeBundleIDs: activeMicProcessBundleIDs)
    }

    nonisolated static func isBundleIDInActiveAudioProcesses(
        _ bundleID: String,
        activeBundleIDs: [String]
    ) -> Bool {
        let target = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return false }
        return canonicalCallAppBundleIDs(from: activeBundleIDs).contains(target)
    }

    /// Fallback detection when an eligible call app or browser holds the microphone but window/tab
    /// context alone did not identify a call (e.g. background Teams/Telegram or an unreadable browser tab).
    /// Always sets `autoStartEligible = false` so the Meeting Companion asks without forcing a recording.
    static func detectMeetingFromActiveMicProcesses(
        _ rawBundleIDs: [String],
        calendarHints: [MeetingCalendarHint]
    ) -> DetectedMeeting? {
        let canonical = canonicalCallAppBundleIDs(from: rawBundleIDs)
        guard !canonical.isEmpty else { return nil }

        // Prefer dedicated native call apps over generic browsers if both hold the mic at once.
        let ordered = canonical.sorted { lhs, rhs in
            let lhsNative = nativeMeetingBundleIDs.contains(lhs)
            let rhsNative = nativeMeetingBundleIDs.contains(rhs)
            if lhsNative != rhsNative { return lhsNative }
            return lhs < rhs
        }

        guard let chosenBundleID = ordered.first else { return nil }
        let displayName = micFallbackDisplayName(for: chosenBundleID)
        let baseMeeting = DetectedMeeting(
            app: MeetingApp(bundleID: chosenBundleID, name: displayName),
            windowTitle: nil,
            browserURL: nil,
            calendarHint: nil,
            autoStartEligible: false,
            isMicOnlyFallback: true
        )
        let matchedHint = bestCalendarHint(for: baseMeeting, hints: calendarHints)
        return DetectedMeeting(
            app: baseMeeting.app,
            windowTitle: nil,
            browserURL: nil,
            calendarHint: matchedHint,
            autoStartEligible: false,
            isMicOnlyFallback: true
        )
    }

    private static func micFallbackDisplayName(for canonicalBundleID: String) -> String {
        switch canonicalBundleID {
        case "us.zoom.xos":
            return "Zoom"
        case "com.microsoft.teams", "com.microsoft.teams2":
            return "Teams"
        case "cisco-systems.spark", "com.webex.meetingmanager":
            return "Webex"
        case "com.apple.facetime":
            return "FaceTime"
        case "com.tinyspeck.slackmacgap":
            return "Slack Huddle"
        case "com.hnc.discord", "com.discord", "com.ranchero.discord":
            return "Discord Call"
        default:
            if let messagingName = nativeMessagingCallName(bundleID: canonicalBundleID) {
                return messagingName
            }
            if let browserName = BrowserCatalog.displayName(for: canonicalBundleID) {
                return "\(browserName) Call"
            }
            return "Call"
        }
    }

    static func detectMeeting(from context: ContextExtractor.Context) -> DetectedMeeting? {
        let bundleID = context.bundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else { return nil }

        if let browserMeeting = detectBrowserMeeting(from: context) {
            return browserMeeting
        }

        return detectNativeMeeting(from: context)
    }

    static func bestCalendarHint(
        for detectedMeeting: DetectedMeeting,
        hints: [MeetingCalendarHint]
    ) -> MeetingCalendarHint? {
        var bestHint: MeetingCalendarHint?
        var bestScore = 0

        for hint in hints {
            let score = calendarMatchScore(for: detectedMeeting, hint: hint)
            guard score > bestScore else { continue }
            bestScore = score
            bestHint = hint
        }

        return bestHint
    }

    static func calendarMatchScore(for detectedMeeting: DetectedMeeting, hint: MeetingCalendarHint) -> Int {
        let hintText = hint.searchableText
        let providerTerms = providerTerms(for: detectedMeeting.app.name)
        let titleTerms = normalizedTerms(from: detectedMeeting.windowTitle)

        var score = 0

        if let browserURL = detectedMeeting.browserURL,
           let conferencingURL = hint.conferencingURL,
           let browserHost = normalizedHost(from: browserURL),
           let hintHost = normalizedHost(from: conferencingURL),
           browserHostsMatch(browserHost, hintHost) {
            score += 8
        }

        if providerTerms.contains(where: hintText.contains) {
            score += 4
        }

        if !titleTerms.isEmpty && titleTerms.contains(where: hintText.contains) {
            score += 2
        }

        return score
    }

    static func calendarSuggestsMeetingEnded(_ meeting: DetectedMeeting, now: Date = Date()) -> Bool {
        guard let scheduledEnd = meeting.calendarHint?.endDate else { return false }
        return now >= scheduledEnd.addingTimeInterval(calendarEndGracePeriod)
    }

    static func shouldPromoteCalendarOnlyLifecycle(
        from calendarOnlyMeeting: DetectedMeeting,
        to detectedMeeting: DetectedMeeting,
        now: Date = Date()
    ) -> Bool {
        guard calendarOnlyMeeting.isCalendarOnly,
              !detectedMeeting.isCalendarOnly,
              let hint = calendarOnlyMeeting.calendarHint
        else {
            return false
        }

        let isWithinScheduledWindow =
            now >= hint.startDate.addingTimeInterval(-calendarStartLeadTime)
            && now <= hint.endDate.addingTimeInterval(calendarEndGracePeriod)
        guard isWithinScheduledWindow else { return false }

        return calendarMatchScore(for: detectedMeeting, hint: hint) >= autoStartCalendarMatchThreshold
    }

    static func shouldAutoStart(_ meeting: DetectedMeeting) -> Bool {
        // Per-process mic fallback is strictly ask-only (never forces auto-recording,
        // even when a calendar event with a conferencing URL matches the provider name).
        guard !meeting.isMicOnlyFallback else { return false }

        if let hint = meeting.calendarHint,
           hint.conferencingURL?.trimmedNilIfEmpty != nil,
           calendarMatchScore(for: meeting, hint: hint) >= autoStartCalendarMatchThreshold {
            return true
        }

        return meeting.autoStartEligible
    }

    static func shouldPromptImmediately(_ meeting: DetectedMeeting) -> Bool {
        guard !meeting.isCalendarOnly else { return false }
        return meeting.autoStartEligible || shouldAutoStart(meeting)
    }

    static func shouldStartMarkedAutoRecord(
        _ meeting: DetectedMeeting,
        hasRuntimeMeetingSignal: Bool,
        now: Date = Date()
    ) -> Bool {
        guard !meeting.isMicOnlyFallback else { return false }

        guard let hint = meeting.calendarHint else {
            return hasRuntimeMeetingSignal && shouldAutoStart(meeting)
        }

        let scheduledWindowHasStarted =
            now >= hint.startDate
            && now <= hint.endDate.addingTimeInterval(calendarEndGracePeriod)

        if meeting.isCalendarOnly {
            return scheduledWindowHasStarted
        }

        guard hasRuntimeMeetingSignal else {
            return false
        }

        return scheduledWindowHasStarted || shouldAutoStart(meeting)
    }

    static func isCalendarAutomationPrimed(_ meeting: DetectedMeeting, now: Date = Date()) -> Bool {
        guard let hint = meeting.calendarHint,
              hint.conferencingURL?.trimmedNilIfEmpty != nil
        else {
            return false
        }

        let isWithinScheduledWindow =
            now >= hint.startDate.addingTimeInterval(-calendarStartLeadTime)
            && now <= hint.endDate.addingTimeInterval(calendarEndGracePeriod)
        guard isWithinScheduledWindow else { return false }

        return calendarMatchScore(for: meeting, hint: hint) >= autoStartCalendarMatchThreshold
    }

    private static func detectBrowserMeeting(from context: ContextExtractor.Context) -> DetectedMeeting? {
        guard let host = normalizedHost(from: context.browserURL) else { return nil }
        let evidence = normalizedText(
            ([context.windowTitle, context.browserURL] + context.visibleTextSnippets).joined(separator: " ")
        )

        if let meetingName = browserConferencingMeetingName(host: host) {
            guard browserMeetingPageState(host: host, browserURL: context.browserURL) == .active else {
                return nil
            }
            if !hasActiveMessagingCallControls(in: context),
               containsAny(evidence, keywords: explicitEndKeywords) {
                return nil
            }

            return DetectedMeeting(
                app: MeetingApp(bundleID: context.bundleId, name: meetingName),
                windowTitle: context.windowTitle.trimmedNilIfEmpty,
                browserURL: context.browserURL.trimmedNilIfEmpty,
                calendarHint: nil,
                autoStartEligible: browserAutoStartEligible(
                    host: host,
                    context: context,
                    evidence: evidence
                )
            )
        }

        if let meetingName = browserMessagingCallName(host: host),
           looksLikeMessagingCall(in: context, evidence: evidence) {
            return DetectedMeeting(
                app: MeetingApp(bundleID: context.bundleId, name: meetingName),
                windowTitle: context.windowTitle.trimmedNilIfEmpty,
                browserURL: context.browserURL.trimmedNilIfEmpty,
                calendarHint: nil,
                autoStartEligible: browserAutoStartEligible(
                    host: host,
                    context: context,
                    evidence: evidence
                )
            )
        }

        return nil
    }

    private static func browserConferencingMeetingName(host: String) -> String? {
        return switch host {
        case let host where host == "meet.google.com":
            "Google Meet"
        case let host where host.hasSuffix(".zoom.us") || host == "zoom.us":
            "Zoom"
        case let host where host == "teams.microsoft.com" || host == "teams.live.com":
            "Teams"
        case let host where host.hasSuffix(".webex.com") || host == "webex.com":
            "Webex"
        case let host where host == "meet.proton.me":
            "Proton Meet"
        case "v.ringcentral.com", "meetings.ringcentral.com", "app.ringcentral.com":
            "RingCentral"
        case "global.gotomeeting.com", "app.gotomeeting.com", "meet.goto.com", "gotomeet.me":
            "GoTo Meeting"
        case "meet.jit.si":
            "Jitsi Meet"
        case let host where host == "8x8.vc" || host.hasSuffix(".8x8.vc"):
            "Jitsi Meet"
        case let host where host == "whereby.com" || host.hasSuffix(".whereby.com"):
            "Whereby"
        case "app.chime.aws", "chime.aws":
            "Amazon Chime"
        case "meeting.zoho.com", "meet.zoho.com":
            "Zoho Meeting"
        case "meetings.dialpad.com":
            "Dialpad Meetings"
        default:
            nil
        }
    }

    private static func browserMessagingCallName(host: String) -> String? {
        return switch host {
        case "app.slack.com":
            "Slack Huddle"
        case "discord.com", "canary.discord.com", "ptb.discord.com":
            "Discord Call"
        case "chat.google.com":
            "Google Chat Call"
        case "messenger.com", "www.messenger.com":
            "Messenger Call"
        case let host where host == "facebook.com" || host.hasSuffix(".facebook.com"):
            "Messenger Call"
        case "instagram.com", "www.instagram.com":
            "Instagram Call"
        case "web.skype.com":
            "Skype Call"
        case "web.whatsapp.com":
            "WhatsApp Call"
        case "web.telegram.org":
            "Telegram Call"
        default:
            nil
        }
    }

    static func calendarOnlyMeeting(
        from hints: [MeetingCalendarHint],
        now: Date = Date()
    ) -> DetectedMeeting? {
        let sortedHints = hints.sorted { lhs, rhs in
            let lhsInProgress = now >= lhs.startDate && now <= lhs.endDate
            let rhsInProgress = now >= rhs.startDate && now <= rhs.endDate
            if lhsInProgress != rhsInProgress {
                return lhsInProgress
            }

            let lhsHasConferenceURL = lhs.conferencingURL?.trimmedNilIfEmpty != nil
            let rhsHasConferenceURL = rhs.conferencingURL?.trimmedNilIfEmpty != nil
            if lhsHasConferenceURL != rhsHasConferenceURL {
                return lhsHasConferenceURL
            }

            let lhsDistance = abs(lhs.startDate.timeIntervalSince(now))
            let rhsDistance = abs(rhs.startDate.timeIntervalSince(now))
            if lhsDistance != rhsDistance {
                return lhsDistance < rhsDistance
            }

            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }

        guard let hint = sortedHints.first else { return nil }

        return DetectedMeeting(
            app: MeetingApp(bundleID: calendarOnlyBundleID, name: calendarOnlyAppName),
            windowTitle: hint.title,
            browserURL: hint.conferencingURL?.trimmedNilIfEmpty,
            calendarHint: hint,
            autoStartEligible: false
        )
    }

    private static func detectNativeMeeting(from context: ContextExtractor.Context) -> DetectedMeeting? {
        let bundleID = context.bundleId.lowercased()
        let title = normalizedText(context.windowTitle)
        let evidence = normalizedText(
            ([context.windowTitle] + context.visibleTextSnippets).joined(separator: " ")
        )

        switch bundleID {
        case "us.zoom.xos":
            guard containsAny(evidence, keywords: commonCallKeywords + ["zoom meeting"]) else {
                return nil
            }
            return makeDetectedMeeting(
                name: "Zoom",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        case "com.microsoft.teams", "com.microsoft.teams2":
            guard containsAny(evidence, keywords: commonCallKeywords + ["teams meeting", "present now"]) else {
                return nil
            }
            return makeDetectedMeeting(
                name: "Teams",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        case "cisco-systems.spark", "com.webex.meetingmanager":
            guard containsAny(evidence, keywords: commonCallKeywords + ["webex"]) else {
                return nil
            }
            return makeDetectedMeeting(
                name: "Webex",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        case "com.apple.facetime":
            guard containsAny(evidence, keywords: commonCallKeywords + ["facetime"])
                || (!title.isEmpty && title != "facetime")
            else {
                return nil
            }
            return makeDetectedMeeting(
                name: "FaceTime",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        case "com.tinyspeck.slackmacgap":
            guard containsAny(evidence, keywords: ["huddle", "call", "video call", "voice call"]) else {
                return nil
            }
            return makeDetectedMeeting(
                name: "Slack Huddle",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        case let bundleID where nativeMessagingCallName(bundleID: bundleID) != nil:
            guard looksLikeMessagingCall(in: context, evidence: evidence) else {
                return nil
            }
            return makeDetectedMeeting(
                name: nativeMessagingCallName(bundleID: bundleID) ?? "Call",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        case "com.hnc.discord", "com.discord", "com.ranchero.discord":
            guard containsAny(evidence, keywords: ["call", "voice", "video", "stage", "watch stream"]) else {
                return nil
            }
            return makeDetectedMeeting(
                name: "Discord Call",
                context: context,
                autoStartEligible: nativeAutoStartEligible(bundleID: bundleID, evidence: evidence)
            )
        default:
            return nil
        }
    }

    nonisolated static let nativeMeetingBundleIDs: Set<String> = [
        "us.zoom.xos",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "cisco-systems.spark",
        "com.webex.meetingmanager",
        "com.apple.facetime",
        "com.tinyspeck.slackmacgap",
        "com.facebook.archon",
        "com.facebook.messenger",
        "net.whatsapp.whatsapp",
        "ru.keepcoder.telegram",
        "org.telegram.desktop",
        "org.whispersystems.signal-desktop",
        "com.skype.skype",
        "com.viber.osx",
        "jp.naver.line.mac",
        "com.tencent.xinwechat",
        "com.tencent.wechat",
        "com.hnc.discord",
        "com.discord",
        "com.ranchero.discord",
    ]

    nonisolated private static func normalizedPromptMeetingURL(_ rawURL: String?) -> String? {
        guard let normalizedMeetingURL = EventKitMeetingCalendarHintSource.normalizedMeetingURL(rawURL) else {
            return nil
        }
        return normalizedLifecycleURL(normalizedMeetingURL)
    }

    private nonisolated static let zohoRoomQueryParameterNames: Set<String> = [
        "id",
        "key",
        "meeting",
        "meetingid",
        "meeting_id",
        "meetingkey",
        "meeting_key",
        "sessionid",
        "session_id",
        "roomid",
        "room_id",
    ]

    nonisolated static func normalizedLifecycleURL(_ rawURL: String?) -> String? {
        guard let rawURL else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              let host = components.host?.lowercased(),
              host.contains(".")
        else {
            return nil
        }
        components.scheme = "https"
        components.host = host
        if host == "meeting.zoho.com" || host == "meet.zoho.com" {
            if let queryItems = components.queryItems, !queryItems.isEmpty {
                let roomQueryItems = queryItems
                    .compactMap { item -> URLQueryItem? in
                        let name = item.name.lowercased()
                        guard zohoRoomQueryParameterNames.contains(name) else {
                            return nil
                        }
                        return URLQueryItem(
                            name: name,
                            value: item.value?.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    }
                    .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
                components.queryItems = roomQueryItems.isEmpty ? nil : roomQueryItems
            } else {
                components.query = nil
            }
        } else {
            components.query = nil
        }
        if host == "web.telegram.org" || host == "chat.google.com" {
            let trimmedFragment = components.fragment?.trimmingCharacters(in: .whitespacesAndNewlines)
            components.fragment = trimmedFragment?.isEmpty == false ? trimmedFragment : nil
        } else {
            components.fragment = nil
        }
        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if (host == "zoom.us" || host.hasSuffix(".zoom.us")),
           let meetingID = normalizedZoomMeetingID(fromPath: trimmedPath) {
            return "https://zoom.us/meeting/\(meetingID)"
        }
        if host == "meet.google.com" {
            components.path = trimmedPath.isEmpty ? "" : "/\(trimmedPath.lowercased())"
        } else {
            components.path = trimmedPath.isEmpty ? "" : "/\(trimmedPath)"
        }
        return components.string
    }

    private nonisolated static func normalizedZoomMeetingID(fromPath path: String) -> String? {
        let segments = path.split(separator: "/").map(String.init)
        for index in segments.indices {
            let segment = segments[index].lowercased()
            if segment == "j" || segment == "wc" {
                for candidate in segments[(index + 1)...] {
                    if candidate.count >= 9, candidate.allSatisfy(\.isNumber) {
                        return candidate
                    }
                }
            }
        }
        return nil
    }

    private static func dismissedPromptDeadline(for meeting: DetectedMeeting, now: Date) -> Date {
        let minimumDeadline = now.addingTimeInterval(repromptCooldown)
        guard let scheduledEnd = meeting.calendarHint?.endDate else {
            return now.addingTimeInterval(dismissedPromptFallbackDuration)
        }
        return max(
            minimumDeadline,
            scheduledEnd.addingTimeInterval(calendarEndGracePeriod)
        )
    }

    private static let commonCallKeywords = [
        "meeting",
        "call",
        "webinar",
        "huddle",
        "mute",
        "unmute",
        "camera",
        "microphone",
        "raise hand",
        "participants",
        "leave",
        "end call",
        "share screen",
        "recording",
    ]

    private static let explicitEndKeywords = [
        "meeting ended",
        "call ended",
        "you left the meeting",
        "you left the call",
        "this meeting has ended",
        "this call has ended",
        "huddle ended",
        "webinar has ended",
    ]

    private static let strongCallUIKeywords = [
        "mute",
        "unmute",
        "participants",
        "share screen",
        "screen share",
        "recording",
        "raise hand",
        "leave call",
        "end call",
        "disconnect",
        "deafen",
        "present now",
        "watch stream",
        "leave huddle",
    ]

    private static func makeDetectedMeeting(
        name: String,
        context: ContextExtractor.Context,
        autoStartEligible: Bool
    ) -> DetectedMeeting {
        DetectedMeeting(
            app: MeetingApp(bundleID: context.bundleId, name: name),
            windowTitle: context.windowTitle.trimmedNilIfEmpty,
            browserURL: context.browserURL.trimmedNilIfEmpty,
            calendarHint: nil,
            autoStartEligible: autoStartEligible
        )
    }

    private static func nativeAutoStartEligible(bundleID: String, evidence: String) -> Bool {
        let providerKeywords: [String]
        switch bundleID {
        case "us.zoom.xos":
            providerKeywords = ["zoom meeting", "zoom workplace"]
        case "com.microsoft.teams", "com.microsoft.teams2":
            providerKeywords = ["teams meeting", "present now"]
        case "cisco-systems.spark", "com.webex.meetingmanager":
            providerKeywords = ["webex"]
        case "com.apple.facetime":
            providerKeywords = ["facetime", "mic mode"]
        case "com.tinyspeck.slackmacgap":
            providerKeywords = ["huddle", "leave huddle"]
        case "com.facebook.archon", "com.facebook.messenger":
            providerKeywords = ["messenger call", "voice call", "video call", "end call"]
        case "net.whatsapp.whatsapp":
            providerKeywords = ["voice call", "video call", "end call"]
        case "ru.keepcoder.telegram", "org.telegram.desktop":
            providerKeywords = ["voice chat", "video chat", "end call"]
        case "org.whispersystems.signal-desktop":
            providerKeywords = ["voice call", "video call", "end call"]
        case "com.skype.skype":
            providerKeywords = ["skype call", "voice call", "video call", "end call"]
        case "com.viber.osx":
            providerKeywords = ["viber call", "voice call", "video call", "end call"]
        case "jp.naver.line.mac":
            providerKeywords = ["line call", "voice call", "video call", "end call"]
        case "com.tencent.xinwechat", "com.tencent.wechat":
            providerKeywords = ["wechat call", "voice call", "video call", "end call"]
        case "com.hnc.discord", "com.discord", "com.ranchero.discord":
            providerKeywords = ["watch stream", "disconnect", "deafen"]
        default:
            providerKeywords = []
        }

        return containsAny(evidence, keywords: strongCallUIKeywords + providerKeywords)
    }

    private static func browserAutoStartEligible(
        host: String,
        context: ContextExtractor.Context,
        evidence: String
    ) -> Bool {
        if containsAny(evidence, keywords: strongCallUIKeywords) {
            return true
        }

        let normalizedURL = context.browserURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedURL.isEmpty else { return false }

        switch host {
        case "meet.google.com":
            return browserMeetingPageState(host: host, browserURL: normalizedURL) == .active
        case let host where host.hasSuffix(".zoom.us") || host == "zoom.us":
            return normalizedURL.contains("/j/")
                || normalizedURL.contains("/wc/")
                || normalizedURL.contains("/join")
        case let host where host == "teams.microsoft.com" || host == "teams.live.com":
            return normalizedURL.contains("meetup-join")
        case let host where host.hasSuffix(".webex.com") || host == "webex.com":
            return normalizedURL.contains("/meet/")
                || normalizedURL.contains("/join/")
        case "meet.proton.me":
            return normalizedURL.contains("/join/")
        case "v.ringcentral.com", "meetings.ringcentral.com", "app.ringcentral.com":
            return normalizedURL.contains("/join")
                || normalizedURL.contains("/meeting")
                || normalizedURL.contains("/video")
        case "global.gotomeeting.com", "app.gotomeeting.com", "meet.goto.com", "gotomeet.me":
            return normalizedURL.contains("/join")
                || normalizedURL.contains("/meeting")
                || normalizedURL.contains("meet.goto.com/")
                || normalizedURL.contains("gotomeet.me/")
        case "meet.jit.si":
            return browserMeetingPageState(host: host, browserURL: normalizedURL) == .active
        case let host where host == "8x8.vc" || host.hasSuffix(".8x8.vc"):
            return browserMeetingPageState(host: host, browserURL: normalizedURL) == .active
        case let host where host == "whereby.com" || host.hasSuffix(".whereby.com"):
            return browserMeetingPageState(host: host, browserURL: normalizedURL) == .active
        case "app.chime.aws", "chime.aws":
            return normalizedURL.contains("/meetings")
                || normalizedURL.contains("/meeting")
        case "meeting.zoho.com", "meet.zoho.com":
            return normalizedURL.contains("/meeting")
                || normalizedURL.contains("/join")
        case "meetings.dialpad.com":
            return browserMeetingPageState(host: host, browserURL: normalizedURL) == .active
        case let host where browserMessagingCallName(host: host) != nil:
            return looksLikeMessagingCall(in: context, evidence: evidence)
        default:
            return false
        }
    }

    private static func looksLikeExplicitMeetingEnd(
        _ context: ContextExtractor.Context,
        expected: DetectedMeeting
    ) -> Bool {
        looksLikeExplicitMeetingEndText(context, expected: expected)
            || looksLikeExplicitMeetingEndURL(context, expected: expected)
    }

    private static func looksLikeExplicitMeetingEndURL(
        _ context: ContextExtractor.Context,
        expected: DetectedMeeting
    ) -> Bool {
        guard let contextHost = normalizedHost(from: context.browserURL) else {
            return false
        }
        let expectedHost = expected.browserURL.flatMap(normalizedHost(from:))

        if let expectedHost, !browserHostsMatch(contextHost, expectedHost) {
            return false
        }

        guard browserMeetingPageState(host: contextHost, browserURL: context.browserURL) == .ended else {
            return false
        }

        if expectedHost != nil {
            return true
        }
        if let pageMeetingName = browserConferencingMeetingName(host: contextHost),
           pageMeetingName.caseInsensitiveCompare(expected.app.name) == .orderedSame {
            return true
        }
        return false
    }

    private static func looksLikeExplicitMeetingEndText(
        _ context: ContextExtractor.Context,
        expected: DetectedMeeting
    ) -> Bool {
        let contextHost = normalizedHost(from: context.browserURL)
        let expectedHost = expected.browserURL.flatMap(normalizedHost(from:))

        // A mic-only browser fallback has no known tab URL, so an unrelated tab's title/text
        // (e.g., an email titled "Meeting ended") must not terminate the recording while the
        // browser holds the mic.
        if expected.isMicOnlyFallback && expectedHost == nil && BrowserCatalog.isBrowser(expected.app.bundleID) {
            return false
        }

        // When the tracked meeting has a known host, only accept explicit end text from a tab
        // whose readable host matches (an unreadable or unrelated foreground URL like a mail tab
        // titled "Meeting ended" cannot terminate a live background browser meeting).
        if let expectedHost {
            guard let contextHost, browserHostsMatch(contextHost, expectedHost) else {
                return false
            }
        }

        // On the same host, a different room/channel URL (e.g., an ended Slack huddle in C789
        // while C456 is still live, or a different Meet room) cannot end the tracked meeting
        // unless the page is a generic provider landing/end route (e.g., meet.google.com/landing).
        if let contextHost,
           let contextURL = normalizedLifecycleURL(context.browserURL),
           let expectedURL = normalizedLifecycleURL(expected.browserURL),
           contextURL != expectedURL,
           browserMeetingPageState(host: contextHost, browserURL: context.browserURL) != .ended {
            return false
        }

        let evidence = normalizedText(
            ([context.windowTitle, context.browserURL] + context.visibleTextSnippets).joined(separator: " ")
        )

        // Active call controls on screen (e.g., "Leave huddle" or standalone "Camera" + "Share screen"
        // buttons) override historical chat messages like an older "Huddle ended" line in Slack scrollback.
        if hasActiveMessagingCallControls(in: context) {
            return false
        }

        let providerKeywords: [String]
        switch expected.app.name.lowercased() {
        case let name where name.contains("google meet"):
            providerKeywords = ["you left the meeting"]
        case let name where name.contains("slack"):
            providerKeywords = ["huddle ended"]
        default:
            providerKeywords = []
        }

        return containsAny(evidence, keywords: explicitEndKeywords + providerKeywords)
    }

    private static func containsAny(_ text: String, keywords: [String]) -> Bool {
        keywords.contains { text.contains($0) }
    }

    private static func providerTerms(for meetingAppName: String) -> [String] {
        let normalizedName = meetingAppName.lowercased()
        switch normalizedName {
        case let name where name.contains("google meet"):
            return ["google meet", "meet.google.com", "meet"]
        case let name where name.contains("zoom"):
            return ["zoom", "zoom meeting"]
        case let name where name.contains("teams"):
            return ["teams", "microsoft teams"]
        case let name where name.contains("webex"):
            return ["webex"]
        case let name where name.contains("facetime"):
            return ["facetime"]
        case let name where name.contains("slack"):
            return ["slack", "huddle"]
        case let name where name.contains("messenger"):
            return ["messenger", "facebook"]
        case let name where name.contains("whatsapp"):
            return ["whatsapp", "whatsapp call"]
        case let name where name.contains("telegram"):
            return ["telegram", "telegram call"]
        case let name where name.contains("signal"):
            return ["signal", "signal call"]
        case let name where name.contains("google chat"):
            return ["google chat", "chat.google.com"]
        case let name where name.contains("instagram"):
            return ["instagram", "instagram call"]
        case let name where name.contains("skype"):
            return ["skype", "skype call"]
        case let name where name.contains("viber"):
            return ["viber", "viber call"]
        case let name where name.contains("line"):
            return ["line", "line call"]
        case let name where name.contains("wechat"):
            return ["wechat", "wechat call"]
        case let name where name.contains("discord"):
            return ["discord", "voice", "video"]
        case let name where name.contains("proton"):
            return ["proton meet", "meet.proton.me", "proton"]
        case let name where name.contains("ringcentral"):
            return ["ringcentral", "v.ringcentral.com"]
        case let name where name.contains("goto"):
            return ["goto meeting", "gotomeeting", "meet.goto.com"]
        case let name where name.contains("jitsi"):
            return ["jitsi", "meet.jit.si"]
        case let name where name.contains("whereby"):
            return ["whereby"]
        case let name where name.contains("chime"):
            return ["amazon chime", "chime.aws"]
        case let name where name.contains("zoho"):
            return ["zoho meeting", "meeting.zoho.com"]
        case let name where name.contains("dialpad"):
            return ["dialpad", "dialpad meetings"]
        default:
            return [normalizedName]
        }
    }

    private static func normalizedTerms(from text: String?) -> [String] {
        guard let text else { return [] }
        return text
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 4 }
    }

    private static func browserHostsMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || lhs.hasSuffix(".\(rhs)") || rhs.hasSuffix(".\(lhs)")
    }

    private static func hasActiveMessagingCallControls(in context: ContextExtractor.Context) -> Bool {
        let snippets = ([context.windowTitle] + context.visibleTextSnippets)
            .map(normalizedText)
            .filter { !$0.isEmpty }

        // Require exact standalone AX control labels so prose chat messages like
        // "I had to leave huddle early" or "Camera broke" / "Microphone failed"
        // never override an explicit "Huddle ended" screen.
        if snippets.contains(where: { activeMessagingCallControlKeywordSet.contains($0) }) {
            return true
        }

        var matchedControls: Set<String> = []
        for snippet in snippets {
            if messagingCallControlKeywordSet.contains(snippet) {
                matchedControls.insert(snippet)
                if matchedControls.count >= 2 {
                    return true
                }
            }
        }
        return false
    }

    private static func looksLikeMessagingCall(
        in context: ContextExtractor.Context,
        evidence: String
    ) -> Bool {
        if hasActiveMessagingCallControls(in: context) {
            return true
        }

        if containsAny(evidence, keywords: explicitEndKeywords + ["huddle ended"]) {
            return false
        }

        return containsAny(evidence, keywords: explicitMessagingCallKeywords)
    }

    private static func nativeMessagingCallName(bundleID: String) -> String? {
        return switch bundleID {
        case "com.facebook.archon", "com.facebook.messenger":
            "Messenger Call"
        case "net.whatsapp.whatsapp":
            "WhatsApp Call"
        case "ru.keepcoder.telegram", "org.telegram.desktop":
            "Telegram Call"
        case "org.whispersystems.signal-desktop":
            "Signal Call"
        case "com.skype.skype":
            "Skype Call"
        case "com.viber.osx":
            "Viber Call"
        case "jp.naver.line.mac":
            "LINE Call"
        case "com.tencent.xinwechat", "com.tencent.wechat":
            "WeChat Call"
        default:
            nil
        }
    }

    private static func mergeCalendarHint(from existing: DetectedMeeting, into updated: DetectedMeeting) -> DetectedMeeting {
        guard updated.calendarHint == nil, let existingHint = existing.calendarHint else {
            return updated
        }
        return updated.replacingCalendarHint(existingHint)
    }

    private static func normalizedHost(from rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        return URLComponents(string: withScheme)?.host?.lowercased()
    }

    nonisolated private static func normalizedText(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private enum BrowserMeetingPageState {
        case active
        case ended
        case ignore
    }

    private static let explicitMessagingCallKeywords = [
        "audio call",
        "voice call",
        "video call",
        "incoming call",
        "outgoing call",
        "call in progress",
        "return to call",
        "join call",
        "joined the call",
        "leave call",
        "end call",
        "calling",
        "ringing",
        "huddle",
        "leave huddle",
        "start huddle",
        "voice chat",
        "video chat",
        "2 participants",
        "two participants",
        "2 people",
        "two people",
        "2 speakers",
        "two speakers",
    ]

    private static let activeMessagingCallControlKeywordSet: Set<String> = [
        "leave huddle",
        "leave call",
        "end call",
        "return to call",
        "call in progress",
    ]

    private static let messagingCallControlKeywordSet: Set<String> = [
        "mute",
        "unmute",
        "microphone",
        "camera",
        "speaker",
        "participants",
        "share screen",
        "screen share",
    ]

    private static func browserMeetingPageState(host: String, browserURL: String?) -> BrowserMeetingPageState {
        guard let browserURL = browserURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !browserURL.isEmpty
        else {
            return .ignore
        }

        let withScheme = browserURL.contains("://") ? browserURL : "https://\(browserURL)"
        guard let components = URLComponents(string: withScheme) else {
            return .ignore
        }

        let path = components.path.lowercased()
        let normalizedPath =
            path == "/" ? "" : path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        switch host {
        case "meet.google.com":
            if ["", "landing", "new"].contains(normalizedPath) {
                return normalizedPath == "landing" ? .ended : .ignore
            }
            return looksLikeGoogleMeetRoomCode(normalizedPath) ? .active : .ignore
        case let host where host.hasSuffix(".zoom.us") || host == "zoom.us":
            if normalizedPath.contains("/j/")
                || normalizedPath.hasPrefix("j/")
                || normalizedPath.contains("/wc/")
                || normalizedPath.hasPrefix("wc/")
                || normalizedPath.contains("/join")
                || normalizedPath.hasPrefix("join") {
                return .active
            }
            return .ignore
        case let host where host == "teams.microsoft.com" || host == "teams.live.com":
            if normalizedPath.contains("meetup-join") || normalizedPath.hasPrefix("meet/") {
                return .active
            }
            return .ignore
        case let host where host.hasSuffix(".webex.com") || host == "webex.com":
            if normalizedPath.contains("/meet/")
                || normalizedPath.hasPrefix("meet/")
                || normalizedPath.contains("/join/")
                || normalizedPath.hasPrefix("join/") {
                return .active
            }
            return .ignore
        case "meet.proton.me":
            return normalizedPath.hasPrefix("join/") ? .active : .ignore
        case "v.ringcentral.com", "meetings.ringcentral.com", "app.ringcentral.com":
            if normalizedPath.contains("join")
                || normalizedPath.contains("meeting")
                || normalizedPath.contains("video") {
                return .active
            }
            return .ignore
        case "global.gotomeeting.com", "app.gotomeeting.com":
            if normalizedPath.contains("join") || normalizedPath.contains("meeting") {
                return .active
            }
            return .ignore
        case "meet.goto.com", "gotomeet.me", "meet.jit.si", "meetings.dialpad.com":
            return normalizedPath.isEmpty ? .ignore : .active
        case let host where host == "8x8.vc" || host.hasSuffix(".8x8.vc"):
            return normalizedPath.isEmpty ? .ignore : .active
        case let host where host == "whereby.com" || host.hasSuffix(".whereby.com"):
            guard !normalizedPath.isEmpty,
                  !["login", "user", "signup", "pricing"].contains(normalizedPath)
            else {
                return .ignore
            }
            return .active
        case "app.chime.aws", "chime.aws":
            if normalizedPath.contains("meetings") || normalizedPath.contains("meeting") {
                return .active
            }
            return .ignore
        case "meeting.zoho.com", "meet.zoho.com":
            if normalizedPath.contains("meeting")
                || normalizedPath.contains("join")
                || components.query?.lowercased().contains("meeting") == true {
                return .active
            }
            return .ignore
        default:
            return .ignore
        }
    }

    private static func looksLikeGoogleMeetRoomCode(_ value: String) -> Bool {
        let parts = value.split(separator: "-")
        guard parts.count == 3 else { return false }
        let expectedLengths = [3, 4, 3]
        for (part, length) in zip(parts, expectedLengths) {
            guard part.count == length, part.allSatisfy(\.isLetter) else {
                return false
            }
        }
        return true
    }
}

private extension String {
    var trimmedNilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
