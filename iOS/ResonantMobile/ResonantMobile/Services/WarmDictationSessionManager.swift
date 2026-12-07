import AVFoundation
import Foundation
import Observation
import ResonantSync
import UIKit

#if canImport(ActivityKit) && RESONANT_LIVE_ACTIVITY_EXTENSION
import ActivityKit
#endif

/// Offline dictation history item saved locally in `ResonantMobile`.
struct MobileDictationHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let rawText: String
    let engineName: String
    let createdAt: Date
    let wordCount: Int
}

/// Manages user-initiated offline dictation for `ResonantMobile` and `ResonantKeyboard` using
/// 100% documented Apple APIs (App Group coordinated IPC + Darwin wake-up doorbells + on-device Speech).
///
/// Honest iOS lifecycle & App Review invariants:
/// - iOS suspends an idle containing app when the user switches to another app; Darwin notifications
///   do NOT wake a suspended app.
/// - Therefore, `ResonantMobile` supports two honest, reliable workflows:
///   1. **Active Live Capture Handoff**: User starts live dictation in `ResonantMobile` (holding an
///      active `AVAudioSession` capture with `UIBackgroundModes: audio` only while actively listening);
///      switching back to Messages/Notes/Slack lets `ResonantKeyboard` stop & insert the live transcript.
///   2. **In-App Dictate -> 1-Tap Keyboard Insert**: User dictates offline inside `ResonantMobile`,
///      which saves the dictionary-corrected result to `readyForInsertTranscript` in the App Group so
///      `ResonantKeyboard` can insert it with 1 tap even after iOS suspends `ResonantMobile`.
/// - Never plays fake silent audio while idle (compliant with App Review §2.5.4).
/// - Binds every keyboard-initiated capture to an immutable `(captureID, documentID)` pair; a Stop
///   from a different document cancels rather than routing text to the wrong field.
@MainActor
@Observable
final class WarmDictationSessionManager {
    private(set) var isWarmSessionActive: Bool = false
    private(set) var isListening: Bool = false
    private(set) var isTranscribing: Bool = false
    private(set) var livePartialTranscript: String = ""
    private(set) var liveAudioLevel: Float = 0
    private(set) var warmExpiresAt: Date?
    private(set) var lastDictationText: String?
    private(set) var lastError: String?
    private(set) var recentDictations: [MobileDictationHistoryEntry] = []

    var idleTimeoutSeconds: TimeInterval = SharedDictationConstants.defaultWarmIdleTimeoutSeconds

    private static let enginePreferenceKey = "resonant.mobile.dictationEngine"

    let nanoModelStore: CohereTranscribe2NanoModelStore
    private(set) var selectedEnginePreference: MobileDictationEnginePreference

    @ObservationIgnored private let ipc: SharedDictationIPC
    @ObservationIgnored private let dictionaryCache: SharedDictionaryCache
    @ObservationIgnored private var engine: any MobileDictationEngine
    @ObservationIgnored private let darwinObserver = DarwinNotificationObserver()
    @ObservationIgnored private var heartbeatTimer: Timer?
    @ObservationIgnored private var activeCaptureID: UUID?
    @ObservationIgnored private var activeDocumentID: String?
    @ObservationIgnored private var hostIsForeground = false
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var historyURL: URL

    #if canImport(ActivityKit) && RESONANT_LIVE_ACTIVITY_EXTENSION
    @ObservationIgnored private var activeLiveActivityID: String?
    #endif

    init(
        ipc: SharedDictationIPC = .shared,
        dictionaryCache: SharedDictionaryCache = .shared,
        engine: (any MobileDictationEngine)? = nil,
        nanoModelStore: CohereTranscribe2NanoModelStore? = nil
    ) {
        self.ipc = ipc
        self.dictionaryCache = dictionaryCache
        let store = nanoModelStore ?? CohereTranscribe2NanoModelStore()
        self.nanoModelStore = store
        let savedRaw = UserDefaults.standard.string(forKey: Self.enginePreferenceKey)
        let savedPref = savedRaw.flatMap(MobileDictationEnginePreference.init(rawValue:))
            ?? (store.isDownloaded ? .cohere2Nano : .appleSpeech)
        let resolvedPref: MobileDictationEnginePreference =
            (savedPref == .cohere2Nano && !store.isDownloaded) ? .appleSpeech : savedPref
        self.selectedEnginePreference = resolvedPref
        self.engine = engine ?? MobileDictationEngineFactory.make(
            preference: resolvedPref,
            modelStore: store
        )

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.historyURL = appSupport
            .appendingPathComponent("ResonantMobile", isDirectory: true)
            .appendingPathComponent("dictation-history.json")

        store.onDownloadCompleted = { [weak self] in
            self?.selectEnginePreference(.cohere2Nano)
        }

        loadHistory()
        if let latest = recentDictations.first?.text, !latest.isEmpty {
            lastDictationText = latest
        }
        subscribeToKeyboardDoorbell()
        observeAudioSessionNotifications()
    }

    deinit {
        darwinObserver.removeAll()
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var activeEngineName: String {
        engine.engineName
    }

    func selectEnginePreference(_ preference: MobileDictationEnginePreference) {
        guard !isListening, !isTranscribing else { return }
        if preference == .cohere2Nano {
            nanoModelStore.refreshState()
            guard nanoModelStore.isDownloaded else { return }
        }
        selectedEnginePreference = preference
        UserDefaults.standard.set(preference.rawValue, forKey: Self.enginePreferenceKey)
        if let cohereEngine = engine as? CohereTranscribe2NanoMobileEngine {
            cohereEngine.unloadModel()
        }
        engine = MobileDictationEngineFactory.make(
            preference: preference,
            modelStore: nanoModelStore
        )
        _ = ipc.updateState { state in
            state.activeEngineName = self.engine.engineName
        }
        ipc.post(.stateChanged)
    }

    func downloadNanoModel() {
        nanoModelStore.startDownload()
    }

    func cancelNanoDownload() {
        nanoModelStore.cancelDownload()
    }

    func removeNanoModel() {
        guard !isListening, !isTranscribing else { return }
        if selectedEnginePreference == .cohere2Nano {
            selectEnginePreference(.appleSpeech)
        }
        nanoModelStore.removeModel()
    }

    // MARK: - User-Initiated Live Dictation Lifecycle

    func setHostForeground(_ active: Bool) {
        hostIsForeground = active
        ipc.updateState { state in
            state.hostIsForeground = active
            state.warmSessionActive = self.isWarmSessionActive
            state.isListening = self.isListening
            state.isTranscribing = self.isTranscribing
            if active { state.heartbeatAt = Date() }
        }
        ipc.post(.stateChanged)
    }

    /// Arms the session for active foreground/live-capture voice typing.
    /// When `startListeningImmediately` is true (e.g., user tapped Dictate or deep-linked from
    /// a shortcut), microphone capture begins immediately so iOS keeps audio active across app switch.
    @discardableResult
    func activateWarmSession(startListeningImmediately: Bool = false) async -> Bool {
        lastError = nil
        let granted = await engine.requestPermissions()
        guard granted else {
            let message = "Allow Microphone and Speech Recognition access in Settings for offline voice typing."
            lastError = message
            publishError(message)
            return false
        }

        ipc.acknowledgeExistingCommands()
        let now = Date()
        let expires = now.addingTimeInterval(idleTimeoutSeconds)
        isWarmSessionActive = true
        warmExpiresAt = expires

        _ = ipc.updateState { state in
            state.warmSessionActive = true
            state.isListening = self.isListening
            state.isTranscribing = self.isTranscribing
            state.partialTranscript = self.livePartialTranscript
            state.lastError = nil
            state.activeEngineName = self.engine.engineName
            state.heartbeatAt = now
            state.warmExpiresAt = expires
        }
        ipc.publishEphemeralAudioLevel(0, force: true)

        startHeartbeatTimer()
        startOrUpdateLiveActivity(phase: .warm, wordCount: 0, expiresAt: expires)
        ipc.post(.sessionWarmed)
        ipc.post(.stateChanged)

        if startListeningImmediately && !isListening && !isTranscribing {
            await startInAppCapture()
        }
        return true
    }

    /// Starts live on-device dictation directly inside `ResonantMobile` (e.g., Sync tab or handoff sheet).
    /// Because real audio capture is active, iOS keeps `AVAudioSession` alive if the user switches
    /// straight to another app to stop & insert from `ResonantKeyboard`, OR the user can tap Stop here
    /// and insert the saved transcript with 1 tap from `ResonantKeyboard` later (even if suspended).
    @discardableResult
    func startInAppCapture() async -> Bool {
        if !isWarmSessionActive {
            let armed = await activateWarmSession(startListeningImmediately: false)
            guard armed else { return false }
        }
        let captureID = UUID()
        await handleStartDictationRequest(captureID: captureID, documentID: nil)
        return isListening
    }

    /// Stops an in-app live dictation capture and publishes the dictionary-corrected transcript
    /// to `readyForInsertTranscript` in the App Group container for 1-tap keyboard insertion.
    func stopInAppCapture() async {
        guard isListening else { return }
        await handleStopDictationRequest(captureID: activeCaptureID, documentID: activeDocumentID)
    }

    /// Cleanly disarms the session, cancelling any in-flight capture and releasing `AVAudioSession`.
    func deactivateWarmSession(reason: String? = nil) async {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil

        if isListening || isTranscribing {
            await engine.cancel()
        }
        (engine as? CohereTranscribe2NanoMobileEngine)?.unloadWhenIdle()
        releaseAudioSession()

        isWarmSessionActive = false
        isListening = false
        isTranscribing = false
        livePartialTranscript = ""
        liveAudioLevel = 0
        activeCaptureID = nil
        activeDocumentID = nil
        warmExpiresAt = nil

        ipc.publishEphemeralAudioLevel(0, force: true)
        _ = ipc.updateState { state in
            state.warmSessionActive = false
            state.isListening = false
            state.isTranscribing = false
            state.partialTranscript = ""
            state.activeCaptureID = nil
            state.targetDocumentID = nil
            state.lastError = reason
            state.heartbeatAt = nil
            state.warmExpiresAt = nil
        }

        endLiveActivity()
        ipc.post(.sessionExpired)
        ipc.post(.stateChanged)
    }

    // MARK: - Authenticated Ordered Command Dispatch

    private func subscribeToKeyboardDoorbell() {
        darwinObserver.observe(.commandPosted) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.processPendingAppGroupCommands()
            }
        }
    }

    @ObservationIgnored private var processingCommands = false

    private func processPendingAppGroupCommands() async {
        // Security invariant: never act without an explicitly armed session and fresh queued commands.
        guard isWarmSessionActive, !processingCommands else { return }
        processingCommands = true
        defer { processingCommands = false }
        while isWarmSessionActive {
            let commands = ipc.drainFreshCommands()
            guard !commands.isEmpty else { return }

            for command in commands {
                switch command.action {
                case .start:
                    guard hostIsForeground else { continue }
                    await handleStartDictationRequest(
                        captureID: command.captureID,
                        documentID: command.documentID
                    )
                case .stop:
                    await handleStopDictationRequest(
                        captureID: command.captureID,
                        documentID: command.documentID
                    )
                case .cancel:
                    await handleCancelDictationRequest(captureID: command.captureID)
                }
            }
        }
    }

    func handleStartDictationRequest(captureID: UUID, documentID: String?) async {
        guard isWarmSessionActive, !isListening, !isTranscribing else { return }

        lastError = nil
        resetIdleTimeout()
        activeCaptureID = captureID
        activeDocumentID = documentID
        livePartialTranscript = ""
        liveAudioLevel = 0

        do {
            try activateCaptureAudioSession()
            isListening = true
            isTranscribing = false

            let now = Date()
            ipc.publishEphemeralAudioLevel(0, force: true)
            _ = ipc.updateState { state in
                state.warmSessionActive = true
                state.isListening = true
                state.isTranscribing = false
                state.partialTranscript = ""
                state.activeCaptureID = captureID
                state.targetDocumentID = documentID
                state.lastError = nil
                state.heartbeatAt = now
                state.warmExpiresAt = self.warmExpiresAt
            }
            startOrUpdateLiveActivity(phase: .listening, wordCount: 0, expiresAt: warmExpiresAt)
            ipc.post(.stateChanged)

            try await engine.startStreaming(
                locale: .current,
                onPartial: { [weak self] partial in
                    guard let self, self.isListening, self.activeCaptureID == captureID else { return }
                    self.livePartialTranscript = partial
                    _ = self.ipc.updateState { state in
                        state.partialTranscript = partial
                        state.heartbeatAt = Date()
                    }
                    self.ipc.post(.stateChanged)
                },
                onLevel: { [weak self] level in
                    guard let self, self.isListening, self.activeCaptureID == captureID else { return }
                    self.liveAudioLevel = level
                    // Ephemeral 10 Hz meter channel: zero atomic JSON file I/O.
                    self.ipc.publishEphemeralAudioLevel(level)
                }
            )
        } catch {
            guard activeCaptureID == captureID else { return }
            isListening = false
            isTranscribing = false
            livePartialTranscript = ""
            liveAudioLevel = 0
            activeCaptureID = nil
            activeDocumentID = nil
            releaseAudioSession()
            ipc.publishEphemeralAudioLevel(0, force: true)
            lastError = error.localizedDescription
            publishError(error.localizedDescription)
            startOrUpdateLiveActivity(phase: .warm, wordCount: 0, expiresAt: warmExpiresAt)
        }
    }

    func handleStopDictationRequest(captureID: UUID? = nil, documentID: String? = nil) async {
        guard isListening else { return }

        // Ignore delayed commands for a previous capture. A focus change within
        // the current capture cancels delivery to its original field.
        if let requestedCaptureID = captureID,
           let boundCaptureID = activeCaptureID,
           requestedCaptureID != boundCaptureID {
            return
        }
        if let boundDoc = activeDocumentID,
           let stopDoc = documentID,
           stopDoc != boundDoc {
            await handleCancelDictationRequest(captureID: activeCaptureID)
            return
        }

        let boundCaptureID = activeCaptureID
        // If capture started in-app (`activeDocumentID == nil`), deliver to the keyboard field that stopped it;
        // if capture started from a keyboard field (`activeDocumentID != nil`), strictly preserve `boundDoc`.
        let deliveryDoc = activeDocumentID ?? documentID

        isListening = false
        isTranscribing = true
        liveAudioLevel = 0
        resetIdleTimeout()
        ipc.publishEphemeralAudioLevel(0, force: true)

        _ = ipc.updateState { state in
            state.isListening = false
            state.isTranscribing = true
            state.heartbeatAt = Date()
        }
        startOrUpdateLiveActivity(phase: .transcribing, wordCount: 0, expiresAt: warmExpiresAt)
        ipc.post(.stateChanged)

        let bgTask = BackgroundTaskGuard()
        bgTask.begin { [weak self] in
            Task { @MainActor [weak self] in
                await self?.engine.cancel()
                bgTask.end()
            }
        }
        defer { bgTask.end() }

        do {
            let rawText = try await engine.stopAndFinalize()
            guard activeCaptureID == boundCaptureID, isTranscribing else { return }
            releaseAudioSession()

            let processed = dictionaryCache.apply(to: rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            isTranscribing = false
            livePartialTranscript = ""
            activeCaptureID = nil
            activeDocumentID = nil
            let wordCount = processed.split { $0.isWhitespace }.count

            if !processed.isEmpty {
                lastDictationText = processed
                appendHistory(rawText: rawText, processedText: processed, wordCount: wordCount)
            }

            _ = ipc.updateState { state in
                state.isListening = false
                state.isTranscribing = false
                state.partialTranscript = ""
                state.activeCaptureID = nil
                if !processed.isEmpty {
                    if let deliveryDoc {
                        state.finalTranscript = processed
                        state.finalCaptureID = boundCaptureID
                        state.finalDocumentID = deliveryDoc
                        state.transcriptSequenceID += 1
                    } else {
                        state.readyForInsertTranscript = processed
                        state.readyForInsertSequenceID += 1
                    }
                }
                state.lastError = nil
                state.heartbeatAt = Date()
                state.warmExpiresAt = self.warmExpiresAt
            }

            startOrUpdateLiveActivity(phase: .warm, wordCount: wordCount, expiresAt: warmExpiresAt)
            if !processed.isEmpty {
                ipc.post(.transcriptReady)
            }
            ipc.post(.stateChanged)
        } catch {
            guard activeCaptureID == boundCaptureID, isTranscribing else { return }
            isTranscribing = false
            livePartialTranscript = ""
            activeCaptureID = nil
            activeDocumentID = nil
            releaseAudioSession()
            lastError = error.localizedDescription
            publishError(error.localizedDescription)
            startOrUpdateLiveActivity(phase: .warm, wordCount: 0, expiresAt: warmExpiresAt)
        }
    }

    func handleCancelDictationRequest(captureID: UUID? = nil) async {
        if let requestedID = captureID,
           let boundID = activeCaptureID,
           requestedID != boundID {
            return
        }
        await engine.cancel()
        releaseAudioSession()
        isListening = false
        isTranscribing = false
        livePartialTranscript = ""
        liveAudioLevel = 0
        activeCaptureID = nil
        activeDocumentID = nil
        resetIdleTimeout()
        ipc.publishEphemeralAudioLevel(0, force: true)

        _ = ipc.updateState { state in
            state.isListening = false
            state.isTranscribing = false
            state.partialTranscript = ""
            state.activeCaptureID = nil
            state.targetDocumentID = nil
            state.heartbeatAt = Date()
        }

        if isWarmSessionActive {
            startOrUpdateLiveActivity(phase: .warm, wordCount: 0, expiresAt: warmExpiresAt)
        }
        ipc.post(.stateChanged)
    }

    // MARK: - Audio Session Helpers

    private func activateCaptureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.defaultToSpeaker, .allowBluetooth, .duckOthers]
        )
        try session.setActive(true)
    }

    private func releaseAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func resetIdleTimeout() {
        warmExpiresAt = Date().addingTimeInterval(idleTimeoutSeconds)
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(
            withTimeInterval: SharedDictationConstants.warmHeartbeatIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.tickHeartbeat()
            }
        }
    }

    private func tickHeartbeat() async {
        guard isWarmSessionActive else { return }
        let now = Date()
        if !isListening && !isTranscribing, let expires = warmExpiresAt, now >= expires {
            await deactivateWarmSession(reason: nil)
            return
        }
        _ = ipc.updateState { state in
            state.warmSessionActive = true
            state.heartbeatAt = now
            state.warmExpiresAt = self.warmExpiresAt
        }
    }

    private func observeAudioSessionNotifications() {
        let session = AVAudioSession.sharedInstance()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                return
            }
            Task { @MainActor [weak self] in
                if type == .began, self?.isListening == true {
                    await self?.handleStopDictationRequest(
                        captureID: self?.activeCaptureID,
                        documentID: self?.activeDocumentID
                    )
                }
            }
        }
    }

    private func publishError(_ message: String) {
        ipc.publishEphemeralAudioLevel(0, force: true)
        _ = ipc.updateState { state in
            state.isListening = false
            state.isTranscribing = false
            state.activeCaptureID = nil
            state.lastError = message
        }
        ipc.post(.stateChanged)
    }

    // MARK: - Optional Live Activity (Enabled Only When Presentation Extension Target Is Present)

    private func startOrUpdateLiveActivity(
        phase: DictationActivityAttributes.SessionPhase,
        wordCount: Int,
        expiresAt: Date?
    ) {
        #if canImport(ActivityKit) && RESONANT_LIVE_ACTIVITY_EXTENSION
        guard #available(iOS 16.2, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let contentState = DictationActivityAttributes.ContentState(
            phase: phase,
            engineName: engine.engineName,
            wordCount: wordCount,
            warmExpiresAt: expiresAt
        )
        let content = ActivityContent(state: contentState, staleDate: expiresAt)

        if let existing = Activity<DictationActivityAttributes>.activities.first(where: { $0.id == activeLiveActivityID }) {
            Task { await existing.update(content) }
        } else {
            let attributes = DictationActivityAttributes(
                sessionID: UUID().uuidString,
                startedAt: Date()
            )
            if let activity = try? Activity<DictationActivityAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            ) {
                activeLiveActivityID = activity.id
            }
        }
        #else
        _ = (phase, wordCount, expiresAt)
        #endif
    }

    private func endLiveActivity() {
        #if canImport(ActivityKit) && RESONANT_LIVE_ACTIVITY_EXTENSION
        guard #available(iOS 16.2, *) else { return }
        let targetID = activeLiveActivityID
        activeLiveActivityID = nil
        for activity in Activity<DictationActivityAttributes>.activities {
            if targetID == nil || activity.id == targetID {
                Task { await activity.end(nil, dismissalPolicy: .immediate) }
            }
        }
        #endif
    }

    // MARK: - Local Offline Dictation History

    private func loadHistory() {
        guard let data = try? Data(contentsOf: historyURL),
              let decoded = try? SyncJSONCodec.decode([MobileDictationHistoryEntry].self, from: data) else {
            return
        }
        recentDictations = decoded
    }

    private func appendHistory(rawText: String, processedText: String, wordCount: Int) {
        let entry = MobileDictationHistoryEntry(
            id: UUID(),
            text: processedText,
            rawText: rawText,
            engineName: engine.engineName,
            createdAt: Date(),
            wordCount: wordCount
        )
        recentDictations.insert(entry, at: 0)
        if recentDictations.count > 200 {
            recentDictations = Array(recentDictations.prefix(200))
        }
        try? FileManager.default.createDirectory(
            at: historyURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? SyncJSONCodec.encode(recentDictations) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }
}

private final class BackgroundTaskGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    func begin(onExpire: @escaping @Sendable () -> Void) {
        let id = UIApplication.shared.beginBackgroundTask(
            withName: "ResonantMobileDictationFinalize",
            expirationHandler: onExpire
        )
        lock.withLock {
            self.taskID = id
        }
    }

    func end() {
        let id = lock.withLock { () -> UIBackgroundTaskIdentifier in
            let current = taskID
            taskID = .invalid
            return current
        }
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}
