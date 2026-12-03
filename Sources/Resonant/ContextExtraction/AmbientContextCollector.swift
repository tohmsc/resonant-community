import AppKit
import Foundation
import SwiftData

/// Adaptive poll backoff for clipboard inspection while idle.
/// Base polling fires every 5s, so intervals progress 5s → 10s → 20s → 30s and
/// reset immediately when the clipboard, frontmost app, or window context changes.
struct AmbientClipboardPollBackoff: Sendable, Equatable {
    private static let schedule = [1, 2, 4, 6]

    private(set) var scheduleIndex = 0
    private(set) var ticksUntilNextPoll = 0

    mutating func reset() {
        scheduleIndex = 0
        ticksUntilNextPoll = 0
    }

    mutating func shouldPollOnTick(hasBaseline: Bool) -> Bool {
        guard hasBaseline else { return true }
        if ticksUntilNextPoll > 0 {
            ticksUntilNextPoll -= 1
            return false
        }
        return true
    }

    mutating func recordPollResult(didChange: Bool) {
        if didChange {
            reset()
        } else {
            scheduleIndex = min(scheduleIndex + 1, Self.schedule.count - 1)
            ticksUntilNextPoll = Self.schedule[scheduleIndex] - 1
        }
    }
}

/// Passively captures screen context to build a dense activity log for ambient AI agents.
///
/// Two-tier capture strategy:
/// - **Lightweight poll** (every 5s): reads only window title + URL — costs microseconds.
/// - **Full snapshot** (on change): walks the AX tree for visible text, field content, tabs, etc.
///
/// Also monitors clipboard changes and app switches. AX work, pasteboard reads
/// and the screen-lock check all run off the main thread; the frontmost app
/// comes from activation notifications instead of per-tick NSWorkspace calls.
@MainActor
@Observable
final class AmbientContextCollector {
    typealias CorrectionSnapshotExtractor = @MainActor (
        pid_t,
        String?
    ) async -> CorrectionHotSnapshot?
    typealias FrontmostProcessIdentifierProvider = @MainActor () -> pid_t?

    private struct TrackedTask {
        let id: UUID
        let task: Task<Void, Never>
    }

    /// How a written snapshot is found again for its dwell-time update.
    struct SnapshotReference: Sendable, Equatable {
        let id: UUID
        /// Permanent store ID, or nil if the save didn't yield one.
        let persistentID: PersistentIdentifier?
    }

    private struct PendingSnapshotFinalization: Sendable {
        let snapshot: SnapshotReference
        let dwellDurationSeconds: TimeInterval
    }

    struct PollRequest: Sendable {
        let processIdentifier: pid_t
        let bundleId: String
    }

    struct PollSnapshot: Sendable {
        let isScreenLocked: Bool
        let windowTitle: String
        let browserURL: String
    }

    typealias PollSnapshotProvider = @Sendable (pid_t, String) -> PollSnapshot

    struct NotificationHint: Sendable {
        let appName: String
        let bundleId: String?
        let title: String?
        let body: String?
        let url: String?
        let receivedAt: Date
    }

    private let contextExtractor: ContextExtractor
    private let dataStore: DataStore
    private let settingsManager: SettingsManager
    private let activityStreamWriter: ActivityStreamWriter
    private let correctionSnapshotExtractor: CorrectionSnapshotExtractor
    private let frontmostProcessIdentifierProvider: FrontmostProcessIdentifierProvider
    private let frontmostApplicationTracker: AmbientFrontmostApplicationTracker
    private let clipboardReader: AmbientClipboardReader
    private let pollSnapshotProvider: PollSnapshotProvider

    // Observers
    private var appSwitchObserver: NSObjectProtocol?
    private var pollTimer: Timer?
    private var triggerTasks: [UUID: Task<Void, Never>] = [:]
    private var finalizationTask: TrackedTask?
    private var lifecycleGeneration: UInt64 = 0

    // Dedup state — `lastSnapshotKey` is the canonical key set only in `captureSnapshot`.
    // `lastLightweightPollKey` tracks lightweight poll transitions separately so fallback
    // discrepancies against `lastSnapshotKey` don't reset clipboard backoff on every tick.
    private var lastSnapshotKey: String?
    private var lastLightweightPollKey: String?
    private var lastSnapshotTimestamp: Date?
    private var lastSnapshot: SnapshotReference?
    /// Nil until the first background read records the clipboard that
    /// predates polling as the baseline.
    private var lastClipboardChangeCount: Int?
    private var lastClipboardText: String?
    private var pendingNotificationHint: NotificationHint?
    private var clipboardPollBackoff = AmbientClipboardPollBackoff()

    private static let minimumSnapshotInterval: TimeInterval = 0.5
    private static let settleDelay: UInt64 = 200_000_000 // 200ms
    private static let pollInterval: TimeInterval = 5.0
    private var isCapturing = false
    private(set) var isActive = false

    init(
        contextExtractor: ContextExtractor,
        dataStore: DataStore,
        settingsManager: SettingsManager,
        activityStreamWriter: ActivityStreamWriter,
        correctionSnapshotExtractor: CorrectionSnapshotExtractor? = nil,
        frontmostProcessIdentifierProvider: @escaping FrontmostProcessIdentifierProvider = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        clipboardReader: AmbientClipboardReader = AmbientClipboardReader(),
        pollSnapshotProvider: PollSnapshotProvider? = nil
    ) {
        self.contextExtractor = contextExtractor
        self.dataStore = dataStore
        self.settingsManager = settingsManager
        self.activityStreamWriter = activityStreamWriter
        self.correctionSnapshotExtractor = correctionSnapshotExtractor ?? { [contextExtractor] processIdentifier, _ in
            guard let app = NSRunningApplication(
                processIdentifier: processIdentifier
            ) else { return nil }
            return await contextExtractor.extractCorrectionHotSnapshot(from: app)
        }
        self.frontmostProcessIdentifierProvider = frontmostProcessIdentifierProvider
        self.frontmostApplicationTracker = AmbientFrontmostApplicationTracker()
        // No pasteboard read here: `changeCount` is a synchronous XPC call
        // (APPLE-IOS-GF). The first poll's background read sets the baseline.
        self.clipboardReader = clipboardReader
        self.pollSnapshotProvider = pollSnapshotProvider ?? { pid, bundleId in
            Self.collectPollSnapshot(for: PollRequest(processIdentifier: pid, bundleId: bundleId))
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !isActive else { return }
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        isActive = true
        lastLightweightPollKey = nil
        clipboardPollBackoff.reset()

        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.enqueueAppSwitch(app, generation: generation)
            }
        }
        frontmostApplicationTracker.begin()

        let timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.enqueuePollTick(generation: generation)
            }
        }
        timer.tolerance = 1.0
        pollTimer = timer

    }

    func stop() {
        beginStop(finalizePendingSnapshot: true)
    }

    /// Retires every app-switch/poll capture and joins the optional dwell-time
    /// finalization. Once this returns, the collector cannot mutate SwiftData or
    /// the ambient stream until `start()` creates a new lifecycle generation.
    func stopAndWait(finalizePendingSnapshot: Bool = true) async {
        if isActive {
            beginStop(finalizePendingSnapshot: finalizePendingSnapshot)
        }
        let finalization = finalizationTask
        await finalization?.task.value
        if finalizationTask?.id == finalization?.id {
            finalizationTask = nil
        }
    }

    private func beginStop(finalizePendingSnapshot shouldFinalize: Bool) {
        guard isActive else { return }
        if let observer = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appSwitchObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
        isActive = false
        lifecycleGeneration &+= 1
        let stoppedGeneration = lifecycleGeneration

        let triggers = Array(triggerTasks.values)
        triggerTasks.removeAll()
        triggers.forEach { $0.cancel() }
        let pendingFinalization = takePendingSnapshotFinalization(at: Date())
        let precedingFinalization = finalizationTask?.task

        let finalizationID = UUID()
        let task = Task { @MainActor [weak self] in
            await precedingFinalization?.value
            for trigger in triggers {
                await trigger.value
            }
            guard let self, !Task.isCancelled else { return }
            if shouldFinalize, let pendingFinalization {
                await self.finalizePendingSnapshot(
                    pendingFinalization,
                    stoppedGeneration: stoppedGeneration
                )
            }
            if self.finalizationTask?.id == finalizationID {
                self.finalizationTask = nil
            }
        }
        finalizationTask = TrackedTask(id: finalizationID, task: task)
    }

    func recordNotificationHint(_ hint: NotificationHint) {
        pendingNotificationHint = hint
        clipboardPollBackoff.reset()
        guard isActive else { return }
        enqueuePollTick(generation: lifecycleGeneration)
    }

    private func enqueueAppSwitch(_ app: NSRunningApplication, generation: UInt64) {
        guard isGenerationActive(generation) else { return }
        frontmostApplicationTracker.activated(app)
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.handleAppSwitch(app, generation: generation)
            self.triggerTasks.removeValue(forKey: id)
        }
        triggerTasks[id] = task
    }

    private func enqueuePollTick(generation: UInt64) {
        guard isGenerationActive(generation) else { return }
        // App switches still produce snapshots; only the periodic re-scan is shed.
        guard SystemLoadMonitor.shared.level.allowsAmbientPolling else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.handlePollTick(generation: generation)
            self.triggerTasks.removeValue(forKey: id)
        }
        triggerTasks[id] = task
    }

    private func isGenerationActive(_ generation: UInt64) -> Bool {
        isActive && lifecycleGeneration == generation
    }

    // MARK: - App switch

    private func handleAppSwitch(_ app: NSRunningApplication, generation: UInt64) async {
        guard isGenerationActive(generation), isEnabled() else { return }
        let bundleId = app.bundleIdentifier ?? ""
        if shouldExclude(bundleId: bundleId) { return }
        lastLightweightPollKey = nil
        clipboardPollBackoff.reset()

        // Settle delay — capture `app` locally so a subsequent switch can't change it
        try? await Task.sleep(nanoseconds: Self.settleDelay)
        guard !Task.isCancelled, isGenerationActive(generation) else { return }

        await captureSnapshot(for: app, generation: generation, refreshClipboard: true)
    }

    // MARK: - Poll tick (lightweight)

    private func handlePollTick(generation: UInt64) async {
        guard isGenerationActive(generation), isEnabled() else { return }

        // Kept current by the activation observer. Asking NSWorkspace here
        // blocked the main thread on every tick (APPLE-IOS-3P).
        guard let app = frontmostApplicationTracker.application else { return }
        let bundleId = app.bundleIdentifier ?? ""
        if shouldExclude(bundleId: bundleId) { return }

        await performPollTick(
            processIdentifier: app.processIdentifier,
            bundleId: bundleId,
            generation: generation,
            captureApp: app
        )
    }

    func runPollTickForTesting(
        processIdentifier: pid_t = 1234,
        bundleId: String = "com.example.editor"
    ) async {
        let wasActive = isActive
        if !wasActive {
            lifecycleGeneration &+= 1
            isActive = true
        }
        defer {
            if !wasActive {
                isActive = false
            }
        }
        guard !shouldExclude(bundleId: bundleId), isEnabled() else { return }
        await performPollTick(
            processIdentifier: processIdentifier,
            bundleId: bundleId,
            generation: lifecycleGeneration,
            captureApp: nil
        )
    }

    func seedSnapshotKeyForTesting(bundleId: String, windowTitle: String, browserURL: String) {
        let key = CapturedContext(
            bundleId: bundleId,
            windowTitle: windowTitle,
            browserURL: browserURL
        ).persistenceKey
        lastSnapshotKey = key
        lastLightweightPollKey = key
    }

    private func performPollTick(
        processIdentifier: pid_t,
        bundleId: String,
        generation: UInt64,
        captureApp: NSRunningApplication?
    ) async {
        let pollSnapshot = await Task.detached(priority: .utility) { [pollSnapshotProvider] in
            pollSnapshotProvider(processIdentifier, bundleId)
        }.value
        guard !Task.isCancelled, isGenerationActive(generation) else { return }
        // Check screen lock before spawning the clipboard worker process.
        if pollSnapshot.isScreenLocked { return }

        let key = CapturedContext(
            bundleId: bundleId,
            windowTitle: pollSnapshot.windowTitle,
            browserURL: pollSnapshot.browserURL
        ).persistenceKey
        let pollKeyChanged = key != lastLightweightPollKey
        lastLightweightPollKey = key
        if pollKeyChanged {
            clipboardPollBackoff.reset()
        }

        if clipboardPollBackoff.shouldPollOnTick(hasBaseline: lastClipboardChangeCount != nil) {
            let lastChangeCount = lastClipboardChangeCount
            // Pasteboard reads block on the pasteboard daemon (APPLE-IOS-GF/F5),
            // so they run on the reader's queue; while one is stuck, ticks skip it.
            let clipboardResult = await clipboardReader.readResult(since: lastChangeCount)
            guard !Task.isCancelled, isGenerationActive(generation) else { return }
            applyClipboardResult(clipboardResult)
        }

        let contextChanged = key != lastSnapshotKey || pendingNotificationHint != nil
        if contextChanged, let captureApp {
            await captureSnapshot(for: captureApp, generation: generation)
        }
    }

    private func applyClipboardResult(_ result: AmbientClipboardReader.PollResult) {
        switch result {
        case .baseline(let changeCount):
            if lastClipboardChangeCount == nil {
                lastClipboardChangeCount = changeCount
            }
            clipboardPollBackoff.recordPollResult(didChange: false)
        case .changed(let changeCount, let text):
            lastClipboardChangeCount = changeCount
            lastClipboardText = text
            clipboardPollBackoff.recordPollResult(didChange: true)
        case .unchanged:
            clipboardPollBackoff.recordPollResult(didChange: false)
        case .unavailable:
            // Preserve the current schedule on transient/busy reads instead of backing off.
            break
        }
    }

    // MARK: - Full snapshot capture (single code path for both triggers)

    private func captureSnapshot(
        for app: NSRunningApplication,
        generation: UInt64,
        refreshClipboard: Bool = false
    ) async {
        guard isGenerationActive(generation), !Task.isCancelled else { return }
        guard !isCapturing else { return }
        let bundleId = app.bundleIdentifier ?? ""
        if shouldExclude(bundleId: bundleId) { return }

        if let lastTimestamp = lastSnapshotTimestamp,
           Date().timeIntervalSince(lastTimestamp) < Self.minimumSnapshotInterval {
            return
        }

        isCapturing = true
        defer { isCapturing = false }

        // CGSessionCopyCurrentDictionary waits on WindowServer; called from
        // the main actor it hung the app (APPLE-IOS-32). The capture is
        // already claimed, so no second trigger starts one during this await.
        let isScreenLocked = await Task.detached(priority: .utility) {
            Self.isScreenLocked()
        }.value
        guard !isScreenLocked, isGenerationActive(generation), !Task.isCancelled else { return }

        let pid = app.processIdentifier
        let lastChangeCount = lastClipboardChangeCount
        async let contextTask = contextExtractor.extract(
            from: app,
            allowBrowserAutomationFallback: false
        )
        async let browserTabsTask = Task.detached(priority: .utility) {
            Self.extractBrowserTabs(pid: pid, bundleId: bundleId)
        }.value
        async let clipboardRefreshTask: AmbientClipboardReader.PollResult? = refreshClipboard
            ? await clipboardReader.readResult(since: lastChangeCount)
            : nil
        let (context, browserTabs, refreshedClipboard) = await (contextTask, browserTabsTask, clipboardRefreshTask)
        guard isGenerationActive(generation), !Task.isCancelled else { return }
        if let refreshedClipboard {
            applyClipboardResult(refreshedClipboard)
        }

        let storedContext = LocalContextPersistencePolicy.ambientContext(from: context)
        let key = storedContext.persistenceKey
        let now = Date()
        let notificationHint = matchingNotificationHint(for: storedContext, now: now)
        guard key != lastSnapshotKey || notificationHint != nil else { return }

        // Stream events are built inside the background writes: re-fetching by
        // ID on the main context scanned the unindexed snapshot table (APPLE-IOS-59).
        if let previous = lastSnapshot, let prevTimestamp = lastSnapshotTimestamp {
            let dwellDurationSeconds = now.timeIntervalSince(prevTimestamp)
            let prevEvent = await dataStore.performBackgroundWrite { context -> (AmbientStreamEvent, Date)? in
                guard let snapshot = Self.persistedSnapshot(for: previous, in: context) else { return nil }
                snapshot.dwellDurationSeconds = dwellDurationSeconds
                return (ActivityStreamWriter.makeAmbientEvent(from: snapshot), snapshot.timestamp)
            }
            guard isGenerationActive(generation), !Task.isCancelled else { return }
            if let (event, timestamp) = prevEvent ?? nil {
                await activityStreamWriter.writeAmbientEvent(event, timestamp: timestamp)
                guard isGenerationActive(generation), !Task.isCancelled else { return }
            }
        }

        let snapshotID = UUID()
        let clipboardText = lastClipboardText
        let written = await dataStore.performBackgroundWrite { context -> (AmbientStreamEvent, SnapshotReference) in
            let snapshot = AmbientContextSnapshot(
                id: snapshotID,
                timestamp: now,
                appName: storedContext.storedAppName,
                bundleId: storedContext.storedBundleId,
                windowTitle: storedContext.windowTitle,
                browserURL: storedContext.browserURL,
                codeFileName: storedContext.codeFileName,
                slackRecipient: storedContext.slackRecipient,
                focusedFieldContent: storedContext.focusedFieldContent,
                visibleTextSnippetsJSON: encodeJSONStringArray(storedContext.visibleTextSnippets),
                dwellDurationSeconds: nil,
                clipboardText: clipboardText,
                browserTabsJSON: encodeJSONStringArray(browserTabs),
                notificationAppName: notificationHint?.appName,
                notificationBundleId: notificationHint?.bundleId,
                notificationTitle: notificationHint?.title,
                notificationBody: notificationHint?.body,
                notificationURL: notificationHint?.url,
                notificationReceivedAt: notificationHint?.receivedAt
            )
            let reference = try Self.insertSnapshot(snapshot, in: context)
            return (ActivityStreamWriter.makeAmbientEvent(from: snapshot), reference)
        }
        guard isGenerationActive(generation), !Task.isCancelled else { return }
        if let (currentEvent, reference) = written {
            await activityStreamWriter.writeCurrentAmbientEvent(currentEvent)
            guard isGenerationActive(generation), !Task.isCancelled else { return }
            lastSnapshot = reference
        }

        lastSnapshotKey = key
        lastSnapshotTimestamp = now
    }

    private func matchingNotificationHint(
        for context: CapturedContext,
        now: Date
    ) -> NotificationHint? {
        guard let hint = pendingNotificationHint else { return nil }
        guard now.timeIntervalSince(hint.receivedAt) <= 10 * 60 else {
            pendingNotificationHint = nil
            return nil
        }

        let contextBundle = normalizedNonEmpty(context.bundleId)
        let hintBundle = normalizedNonEmpty(hint.bundleId)
        let contextApp = normalizedNonEmpty(context.appName)
        let hintApp = normalizedNonEmpty(hint.appName)
        let contextHost = context.browserURL
            .flatMap(URL.init(string:))?
            .host(percentEncoded: false)?
            .lowercased()
        let hintHost = hint.url
            .flatMap(URL.init(string:))?
            .host(percentEncoded: false)?
            .lowercased()

        let matches = (contextBundle != nil && contextBundle == hintBundle)
            || (contextHost != nil && contextHost == hintHost)
            || appNamesMatch(contextApp, hintApp)

        guard matches else { return nil }
        pendingNotificationHint = nil
        return hint
    }

    private func normalizedNonEmpty(_ value: String?) -> String? {
        let normalized = value?
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized, !normalized.isEmpty else { return nil }
        return normalized
    }

    private func appNamesMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        if lhs == rhs { return true }

        let ignored: Set<String> = ["app", "web", "browser", "desktop", "google", "chrome", "safari"]
        let lhsTokens = Set(lhs.split { !$0.isLetter && !$0.isNumber }.map(String.init))
            .filter { $0.count >= 4 && !ignored.contains($0) }
        let rhsTokens = Set(rhs.split { !$0.isLetter && !$0.isNumber }.map(String.init))
            .filter { $0.count >= 4 && !ignored.contains($0) }
        return !lhsTokens.isDisjoint(with: rhsTokens)
    }

    // MARK: - Browser tab extraction

    private nonisolated static func extractBrowserTabs(pid: pid_t, bundleId: String) -> [String] {
        guard BrowserCatalog.isBrowser(bundleId) else { return [] }

        let axApp = AXUIElementCreateApplication(pid)
        var tabs: [String] = []

        ContextExtractor.walkTree(element: axApp, depth: 0, maxDepth: 6) { element in
            guard tabs.count < 30 else { return false }

            var role: AnyObject?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)

            if role as? String == "AXRadioButton" || role as? String == "AXButton" {
                var titleRef: AnyObject?
                if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = titleRef as? String,
                   title.count > 2,
                   title.count < 200 {
                    tabs.append(title)
                }
            }
            return true
        }

        return Array(Set(tabs)).sorted()
    }

    // MARK: - Privacy helpers

    private func isEnabled() -> Bool {
        settingsManager.ambientContextEnabled
            && settingsManager.contextMetadataEnabled
            && !settingsManager.hipaaMode
    }

    private func shouldExclude(bundleId: String) -> Bool {
        if bundleId == Bundle.main.bundleIdentifier { return true }
        return settingsManager.ambientExcludedBundleIds.contains(bundleId)
    }

    private nonisolated static func collectPollSnapshot(for request: PollRequest) -> PollSnapshot {
        let isScreenLocked = isScreenLocked()
        guard !isScreenLocked else {
            return PollSnapshot(
                isScreenLocked: true,
                windowTitle: "",
                browserURL: ""
            )
        }

        let axApp = AXUIElementCreateApplication(request.processIdentifier)
        let windowTitle = ContextExtractor.windowTitle(axApp: axApp)
        let browserURL = BrowserCatalog.isBrowser(request.bundleId)
            ? ContextExtractor.browserURL(
                axApp: axApp,
                focusedElement: ContextExtractor.focusedElement(axApp: axApp)
            )
            : ""

        let resolvedContext: (String, String)
        if BrowserCatalog.isBrowser(request.bundleId),
           let browserContext = BrowserAutomationSupport.fallbackContext(
                bundleId: request.bundleId,
                currentWindowTitle: windowTitle,
                currentURL: browserURL,
                allowUserPrompt: false
           ) {
            resolvedContext = (
                windowTitle.isEmpty ? (browserContext.windowTitle ?? "") : windowTitle,
                browserURL.isEmpty ? (browserContext.browserURL ?? "") : browserURL
            )
        } else {
            resolvedContext = (windowTitle, browserURL)
        }

        return PollSnapshot(
            isScreenLocked: false,
            windowTitle: resolvedContext.0,
            browserURL: resolvedContext.1
        )
    }

    /// Blocks in SkyLight while WindowServer is busy, so callers run it off the
    /// main actor (APPLE-IOS-32).
    private nonisolated static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    private func truncate(_ text: String, max: Int) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(max))
    }

    private func takePendingSnapshotFinalization(at time: Date) -> PendingSnapshotFinalization? {
        guard let snapshot = lastSnapshot, let lastTimestamp = lastSnapshotTimestamp else { return nil }

        lastSnapshot = nil
        lastSnapshotTimestamp = nil
        lastSnapshotKey = nil
        return PendingSnapshotFinalization(
            snapshot: snapshot,
            dwellDurationSeconds: max(time.timeIntervalSince(lastTimestamp), 0)
        )
    }

    /// Inserts and saves `snapshot`, returning how to find it again. The save
    /// happens here because only a saved row has a permanent store ID; a
    /// temporary one is not valid in a fetch predicate.
    nonisolated static func insertSnapshot(
        _ snapshot: AmbientContextSnapshot,
        in context: ModelContext
    ) throws -> SnapshotReference {
        context.insert(snapshot)
        try context.save()
        let persistentID = snapshot.persistentModelID
        return SnapshotReference(
            id: snapshot.id,
            persistentID: persistentID.storeIdentifier == nil ? nil : persistentID
        )
    }

    /// The previous snapshot, for its dwell-time update. `id` is unindexed, so
    /// fetching by it read the whole snapshot table (236 MB on one Mac) from
    /// disk on every app or window switch. The permanent store ID is a
    /// primary-key lookup. A deleted row comes back as nil.
    nonisolated static func persistedSnapshot(
        for reference: SnapshotReference,
        in context: ModelContext
    ) -> AmbientContextSnapshot? {
        if let persistentID = reference.persistentID {
            var descriptor = FetchDescriptor<AmbientContextSnapshot>(
                predicate: #Predicate { $0.persistentModelID == persistentID }
            )
            descriptor.fetchLimit = 1
            return try? context.fetch(descriptor).first
        }
        let snapshotID = reference.id
        var descriptor = FetchDescriptor<AmbientContextSnapshot>(
            predicate: #Predicate { $0.id == snapshotID }
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    private func finalizePendingSnapshot(
        _ finalization: PendingSnapshotFinalization,
        stoppedGeneration: UInt64
    ) async {
        let snapshot = finalization.snapshot
        let dwellDurationSeconds = finalization.dwellDurationSeconds
        let finalEvent = await dataStore.performBackgroundWrite { context -> (AmbientStreamEvent, Date)? in
            guard let persisted = Self.persistedSnapshot(for: snapshot, in: context) else { return nil }
            persisted.dwellDurationSeconds = dwellDurationSeconds
            return (ActivityStreamWriter.makeAmbientEvent(from: persisted), persisted.timestamp)
        }
        // A fresh start owns current.json. Never let an older stop erase it.
        guard !Task.isCancelled,
              !isActive,
              lifecycleGeneration == stoppedGeneration
        else { return }
        if let (event, timestamp) = finalEvent ?? nil {
            await activityStreamWriter.writeAmbientEvent(event, timestamp: timestamp)
        }
        guard !Task.isCancelled,
              !isActive,
              lifecycleGeneration == stoppedGeneration
        else { return }
        await activityStreamWriter.clearCurrentAmbientSnapshot()
    }
}

// MARK: - Correction readback fallback

extension AmbientContextCollector: AmbientFieldContentProviding {
    /// On-demand correction extraction over the background AX path. It is
    /// independent of ambient-history collection and never persists the full
    /// field value. The frontmost PID is checked on both sides of the await so
    /// an app switch cannot relabel a snapshot from another process.
    func correctionHotSnapshot(
        for app: NSRunningApplication?
    ) async -> CorrectionHotSnapshot? {
        guard let app else { return nil }
        return await correctionHotSnapshot(
            expectedProcessIdentifier: app.processIdentifier,
            expectedBundleIdentifier: app.bundleIdentifier
        )
    }

    /// Testable identity-only surface. Production callers enter through the
    /// `NSRunningApplication` overload, while both paths retain the same
    /// before/after frontmost-process checks around extraction.
    func correctionHotSnapshot(
        expectedProcessIdentifier expectedPID: pid_t,
        expectedBundleIdentifier: String?
    ) async -> CorrectionHotSnapshot? {
        let beforePID = frontmostProcessIdentifierProvider()
        guard beforePID == expectedPID else { return nil }

        let snapshot = await correctionSnapshotExtractor(
            expectedPID,
            expectedBundleIdentifier
        )
        guard !Task.isCancelled else { return nil }
        let afterPID = frontmostProcessIdentifierProvider()
        return Self.validatedCorrectionSnapshot(
            expectedProcessIdentifier: expectedPID,
            expectedBundleIdentifier: expectedBundleIdentifier,
            beforeProcessIdentifier: beforePID,
            afterProcessIdentifier: afterPID,
            snapshot: snapshot
        )
    }

    /// Compatibility surface for callers that have not migrated to the
    /// identity-bearing snapshot. CorrectionObserver never uses this API.
    func currentFieldContent(for app: NSRunningApplication?) async -> String? {
        await correctionHotSnapshot(for: app)?.fullFieldContent
    }

    static func validatedCorrectionSnapshot(
        expectedProcessIdentifier: pid_t,
        expectedBundleIdentifier: String?,
        beforeProcessIdentifier: pid_t?,
        afterProcessIdentifier: pid_t?,
        snapshot: CorrectionHotSnapshot?
    ) -> CorrectionHotSnapshot? {
        guard beforeProcessIdentifier == expectedProcessIdentifier,
              afterProcessIdentifier == expectedProcessIdentifier,
              let snapshot,
              snapshot.processIdentifier == expectedProcessIdentifier else {
            return nil
        }
        if let expectedBundleIdentifier {
            guard snapshot.bundleIdentifier == expectedBundleIdentifier else {
                return nil
            }
        }
        return snapshot
    }
}
