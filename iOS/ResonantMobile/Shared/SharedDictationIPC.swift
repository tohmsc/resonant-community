import CoreFoundation
import Foundation
import ResonantSync

/// Shared constants for App Group IPC between `ResonantMobile` and `ResonantKeyboard`.
enum SharedDictationConstants {
    static let appGroupID = "group.com.resonance.resonant.mobile"
    static let urlScheme = "resonantmobile"
    static let warmSessionURLString = "resonantmobile://dictate/warm"
    static let warmHeartbeatIntervalSeconds: TimeInterval = 2.0
    static let warmHeartbeatStaleThreshold: TimeInterval = 6.5
    static let defaultWarmIdleTimeoutSeconds: TimeInterval = 3 * 60
    static let maxCommandAgeSeconds: TimeInterval = 8.0
    static let audioLevelMinPublishIntervalSeconds: TimeInterval = 0.10 // ~10 Hz max

    static let stateDefaultsKey = "resonant.shared.dictation.status.v2"
    static let audioLevelDefaultsKey = "resonant.shared.dictation.audioLevel.v1"
    static let audioLevelTimestampDefaultsKey = "resonant.shared.dictation.audioLevelAt.v1"
    static let statusFileName = "shared-dictation-status.json"
    static let commandQueueFileName = "shared-dictation-commands.json"
    static let dictionaryCacheFileName = "synced-dictionary-cache.json"
}

/// Documented Darwin notification wake-up signals exchanged between `ResonantKeyboard` and `ResonantMobile`.
/// Darwin notifications act purely as wake-up doorbells — actual commands, capture IDs, and
/// document IDs are authenticated through App Group-protected coordinated files.
enum SharedDictationSignal: String, CaseIterable, Sendable {
    // Keyboard -> Containing App (doorbell only; commands live in separate App Group command queue)
    case commandPosted = "com.resonance.resonant.mobile.dictation.command"

    // Containing App -> Keyboard
    case stateChanged = "com.resonance.resonant.mobile.dictation.stateChanged"
    case transcriptReady = "com.resonance.resonant.mobile.dictation.transcriptReady"
    case sessionWarmed = "com.resonance.resonant.mobile.dictation.sessionWarmed"
    case sessionExpired = "com.resonance.resonant.mobile.dictation.sessionExpired"
}

/// Ordered, capture-bound command written exclusively by `ResonantKeyboard` into the App Group
/// command queue file so containing-app heartbeats can never overwrite Start/Stop/Cancel.
struct SharedDictationCommand: Codable, Sendable, Equatable, Identifiable {
    enum Action: String, Codable, Sendable {
        case start
        case stop
        case cancel
    }

    let id: UUID
    let sequence: Int
    let captureID: UUID
    let action: Action
    let documentID: String
    let issuedAt: Date

    init(
        id: UUID = UUID(),
        sequence: Int,
        captureID: UUID,
        action: Action,
        documentID: String,
        issuedAt: Date = Date()
    ) {
        self.id = id
        self.sequence = sequence
        self.captureID = captureID
        self.action = action
        self.documentID = documentID
        self.issuedAt = issuedAt
    }

    func isFresh(at now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince(issuedAt)
        return age >= -1.0 && age <= SharedDictationConstants.maxCommandAgeSeconds
    }
}

private struct SharedDictationCommandQueue: Codable, Sendable {
    var nextSequence: Int = 1
    var commands: [SharedDictationCommand] = []
}

/// Snapshot of dictation status written exclusively by `ResonantMobile` into `shared-dictation-status.json`.
struct SharedDictationState: Codable, Sendable, Equatable {
    var warmSessionActive: Bool
    var hostIsForeground = false
    var isListening: Bool
    var isTranscribing: Bool
    /// Populated on read from the separate volatile audio-level channel (~10 Hz, zero file I/O).
    var audioLevel: Float
    var partialTranscript: String
    var finalTranscript: String
    /// Capture ID that produced `finalTranscript` (or currently listening capture).
    var activeCaptureID: UUID?
    var finalDocumentID: String?
    var finalCaptureID: UUID?
    var targetDocumentID: String?
    var transcriptSequenceID: Int
    /// Latest completed offline dictation available for 1-tap insertion from `ResonantKeyboard`
    /// even after iOS suspends the containing app.
    var readyForInsertTranscript: String
    var readyForInsertSequenceID: Int
    var lastError: String?
    var activeEngineName: String
    var heartbeatAt: Date?
    var warmExpiresAt: Date?
    /// Highest command sequence acknowledged/consumed by the containing app.
    var lastAckedCommandSequence: Int

    init(
        warmSessionActive: Bool = false,
        isListening: Bool = false,
        isTranscribing: Bool = false,
        audioLevel: Float = 0,
        partialTranscript: String = "",
        finalTranscript: String = "",
        activeCaptureID: UUID? = nil,
        finalCaptureID: UUID? = nil,
        targetDocumentID: String? = nil,
        transcriptSequenceID: Int = 0,
        readyForInsertTranscript: String = "",
        readyForInsertSequenceID: Int = 0,
        lastError: String? = nil,
        activeEngineName: String = "On-Device Speech",
        heartbeatAt: Date? = nil,
        warmExpiresAt: Date? = nil,
        lastAckedCommandSequence: Int = 0
    ) {
        self.warmSessionActive = warmSessionActive
        self.isListening = isListening
        self.isTranscribing = isTranscribing
        self.audioLevel = audioLevel
        self.partialTranscript = partialTranscript
        self.finalTranscript = finalTranscript
        self.activeCaptureID = activeCaptureID
        self.finalCaptureID = finalCaptureID
        self.targetDocumentID = targetDocumentID
        self.transcriptSequenceID = transcriptSequenceID
        self.readyForInsertTranscript = readyForInsertTranscript
        self.readyForInsertSequenceID = readyForInsertSequenceID
        self.lastError = lastError
        self.activeEngineName = activeEngineName
        self.heartbeatAt = heartbeatAt
        self.warmExpiresAt = warmExpiresAt
        self.lastAckedCommandSequence = lastAckedCommandSequence
    }

    private enum CodingKeys: String, CodingKey {
        case warmSessionActive, hostIsForeground, isListening, isTranscribing, audioLevel
        case partialTranscript, finalTranscript, activeCaptureID, finalCaptureID
        case finalDocumentID, targetDocumentID, transcriptSequenceID
        case readyForInsertTranscript, readyForInsertSequenceID
        case lastError, activeEngineName, heartbeatAt, warmExpiresAt, lastAckedCommandSequence
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.warmSessionActive = try c.decodeIfPresent(Bool.self, forKey: .warmSessionActive) ?? false
        self.hostIsForeground = try c.decodeIfPresent(Bool.self, forKey: .hostIsForeground) ?? false
        self.isListening = try c.decodeIfPresent(Bool.self, forKey: .isListening) ?? false
        self.isTranscribing = try c.decodeIfPresent(Bool.self, forKey: .isTranscribing) ?? false
        self.audioLevel = try c.decodeIfPresent(Float.self, forKey: .audioLevel) ?? 0
        self.partialTranscript = try c.decodeIfPresent(String.self, forKey: .partialTranscript) ?? ""
        self.finalTranscript = try c.decodeIfPresent(String.self, forKey: .finalTranscript) ?? ""
        self.activeCaptureID = try c.decodeIfPresent(UUID.self, forKey: .activeCaptureID)
        self.finalDocumentID = try c.decodeIfPresent(String.self, forKey: .finalDocumentID)
        self.finalCaptureID = try c.decodeIfPresent(UUID.self, forKey: .finalCaptureID)
        self.targetDocumentID = try c.decodeIfPresent(String.self, forKey: .targetDocumentID)
        self.transcriptSequenceID = try c.decodeIfPresent(Int.self, forKey: .transcriptSequenceID) ?? 0
        self.readyForInsertTranscript = try c.decodeIfPresent(String.self, forKey: .readyForInsertTranscript) ?? ""
        self.readyForInsertSequenceID = try c.decodeIfPresent(Int.self, forKey: .readyForInsertSequenceID) ?? 0
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        self.activeEngineName = try c.decodeIfPresent(String.self, forKey: .activeEngineName) ?? "On-Device Speech"
        self.heartbeatAt = try c.decodeIfPresent(Date.self, forKey: .heartbeatAt)
        self.warmExpiresAt = try c.decodeIfPresent(Date.self, forKey: .warmExpiresAt)
        self.lastAckedCommandSequence = try c.decodeIfPresent(Int.self, forKey: .lastAckedCommandSequence) ?? 0
    }

    /// True only when the containing app is currently alive (actively foregrounded or holding
    /// an active audio capture session) with a fresh heartbeat.
    func isWarmSessionAlive(at now: Date = Date()) -> Bool {
        guard warmSessionActive, hostIsForeground || isListening || isTranscribing, let heartbeatAt else { return false }
        if now.timeIntervalSince(heartbeatAt) > SharedDictationConstants.warmHeartbeatStaleThreshold {
            return false
        }
        if !isListening && !isTranscribing, let warmExpiresAt, now >= warmExpiresAt {
            return false
        }
        return true
    }
}

/// App Group state + coordinated command queue + volatile meter channel + Darwin doorbell bridge
/// shared by `ResonantMobile` and `ResonantKeyboard`.
///
/// Cross-process lock separation:
/// - `shared-dictation-status.json`: written ONLY by `ResonantMobile` (app status + ack cursor).
/// - `shared-dictation-commands.json`: written ONLY by `ResonantKeyboard` (ordered command queue).
/// - Volatile audio level: written to App Group `UserDefaults` at <= 10 Hz (never touches JSON files).
final class SharedDictationIPC: @unchecked Sendable {
    static let shared = SharedDictationIPC()

    let appGroupID: String
    private let lock = NSLock()
    private var lastAudioLevelWriteAt: TimeInterval = 0

    init(appGroupID: String = SharedDictationConstants.appGroupID) {
        self.appGroupID = appGroupID
    }

    var sharedContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    private var userDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    private var statusFileURL: URL? {
        sharedContainerURL?.appendingPathComponent(SharedDictationConstants.statusFileName)
    }

    private var commandQueueFileURL: URL? {
        sharedContainerURL?.appendingPathComponent(SharedDictationConstants.commandQueueFileName)
    }

    // MARK: - App-Owned Status Channel

    func readState() -> SharedDictationState {
        var state = lock.withLock {
            readStatusLocked()
        }
        state.audioLevel = readEphemeralAudioLevel(isListening: state.isListening)
        return state
    }

    func writeState(_ state: SharedDictationState) {
        lock.withLock {
            writeStatusLocked(state)
        }
    }

    @discardableResult
    func updateState(_ mutate: (inout SharedDictationState) -> Void) -> SharedDictationState {
        lock.withLock {
            var current = readStatusLocked()
            mutate(&current)
            writeStatusLocked(current)
            return current
        }
    }

    // MARK: - Volatile Ephemeral Audio Level Channel (~10 Hz, Zero File I/O)

    func publishEphemeralAudioLevel(_ level: Float, force: Bool = false) {
        let now = Date().timeIntervalSinceReferenceDate
        let shouldWrite: Bool = lock.withLock {
            if !force && (now - lastAudioLevelWriteAt) < SharedDictationConstants.audioLevelMinPublishIntervalSeconds {
                return false
            }
            lastAudioLevelWriteAt = now
            return true
        }
        guard shouldWrite else { return }
        let clamped = max(0, min(1, level))
        userDefaults?.set(clamped, forKey: SharedDictationConstants.audioLevelDefaultsKey)
        userDefaults?.set(now, forKey: SharedDictationConstants.audioLevelTimestampDefaultsKey)
    }

    func readEphemeralAudioLevel(isListening: Bool) -> Float {
        guard isListening, let defaults = userDefaults else { return 0 }
        let updatedAt = defaults.double(forKey: SharedDictationConstants.audioLevelTimestampDefaultsKey)
        let age = Date().timeIntervalSinceReferenceDate - updatedAt
        guard age >= -1.0 && age <= 1.0 else { return 0 }
        return max(0, min(1, defaults.float(forKey: SharedDictationConstants.audioLevelDefaultsKey)))
    }

    // MARK: - Keyboard-Owned Ordered Command Queue (NSFileCoordinator)

    /// Appends a fresh, ordered, capture-bound command into `shared-dictation-commands.json`
    /// and rings the Darwin doorbell. Containing-app heartbeats never touch this file.
    @discardableResult
    func sendCommand(
        _ action: SharedDictationCommand.Action,
        captureID: UUID,
        documentID: String
    ) -> SharedDictationCommand? {
        guard let url = commandQueueFileURL else { return nil }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var result: SharedDictationCommand?
        var error: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &error) { url in
            do {
                var queue: SharedDictationCommandQueue
                if FileManager.default.fileExists(atPath: url.path) {
                    queue = try SyncJSONCodec.decode(SharedDictationCommandQueue.self, from: Data(contentsOf: url))
                } else {
                    queue = SharedDictationCommandQueue()
                }
                let command = SharedDictationCommand(sequence: queue.nextSequence, captureID: captureID,
                                                     action: action, documentID: documentID)
                queue.nextSequence += 1
                queue.commands.removeAll { !$0.isFresh() }
                queue.commands.append(command)
                try SyncJSONCodec.encode(queue).write(to: url, options: .atomic)
                result = command
            } catch {
                return
            }
        }
        if result != nil { post(.commandPosted) }
        return result
    }

    /// Reads all unacknowledged commands in strict FIFO sequence order and advances the app's
    /// `lastAckedCommandSequence` cursor in `shared-dictation-status.json`.
    func drainFreshCommands(at now: Date = Date()) -> [SharedDictationCommand] {
        lock.withLock {
            var status = readStatusLocked()
            let queue = readCommandQueueLocked()
            let pending = queue.commands
                .filter { $0.sequence > status.lastAckedCommandSequence }
                .sorted { $0.sequence < $1.sequence }
            guard let maxSeq = pending.last?.sequence else { return [] }
            status.lastAckedCommandSequence = maxSeq
            writeStatusLocked(status)
            return pending.filter { $0.isFresh(at: now) }
        }
    }

    /// Advances the app's ack cursor past any stale pre-existing commands when arming a fresh session.
    func acknowledgeExistingCommands() {
        lock.withLock {
            var status = readStatusLocked()
            let queue = readCommandQueueLocked()
            let maxSeq = max(status.lastAckedCommandSequence, (queue.commands.map(\.sequence).max() ?? 0))
            if maxSeq != status.lastAckedCommandSequence {
                status.lastAckedCommandSequence = maxSeq
                writeStatusLocked(status)
            }
        }
    }

    func post(_ signal: SharedDictationSignal) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(signal.rawValue as CFString),
            nil,
            nil,
            true
        )
    }

    // MARK: - Coordinated File I/O

    private func readStatusLocked() -> SharedDictationState {
        if let fileURL = statusFileURL,
           let data = coordinatedRead(from: fileURL),
           let decoded = try? SyncJSONCodec.decode(SharedDictationState.self, from: data) {
            return decoded
        }
        if let data = userDefaults?.data(forKey: SharedDictationConstants.stateDefaultsKey),
           let decoded = try? SyncJSONCodec.decode(SharedDictationState.self, from: data) {
            return decoded
        }
        return SharedDictationState()
    }

    private func writeStatusLocked(_ state: SharedDictationState) {
        var persisted = state
        // Keep volatile audio level out of the JSON file so status writes remain small and clean.
        persisted.audioLevel = 0
        guard let data = try? SyncJSONCodec.encode(persisted) else { return }
        userDefaults?.set(data, forKey: SharedDictationConstants.stateDefaultsKey)
        if let fileURL = statusFileURL {
            coordinatedWrite(data, to: fileURL)
        }
    }

    private func readCommandQueueLocked() -> SharedDictationCommandQueue {
        if let fileURL = commandQueueFileURL,
           let data = coordinatedRead(from: fileURL),
           let decoded = try? SyncJSONCodec.decode(SharedDictationCommandQueue.self, from: data) {
            return decoded
        }
        return SharedDictationCommandQueue()
    }

    private func coordinatedRead(from url: URL) -> Data? {
        var result: Data?
        var coordinatorError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readURL in
            result = try? Data(contentsOf: readURL)
        }
        return result
    }

    private func coordinatedWrite(_ data: Data, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var coordinatorError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { writeURL in
            try? data.write(to: writeURL, options: .atomic)
        }
    }
}

/// Manages `CFNotificationCenterGetDarwinNotifyCenter()` subscriptions cleanly with RAII teardown.
final class DarwinNotificationObserver: @unchecked Sendable {
    private final class Registration {
        let name: String
        let callback: @Sendable () -> Void

        init(name: String, callback: @escaping @Sendable () -> Void) {
            self.name = name
            self.callback = callback
        }
    }

    private let lock = NSLock()
    private var registrations: [Registration] = []

    init() {}

    deinit {
        removeAll()
    }

    func observe(_ signal: SharedDictationSignal, handler: @escaping @Sendable () -> Void) {
        let reg = Registration(name: signal.rawValue, callback: handler)
        let pointer = Unmanaged.passUnretained(reg).toOpaque()

        lock.withLock {
            registrations.append(reg)
        }

        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            pointer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let registration = Unmanaged<Registration>.fromOpaque(observer).takeUnretainedValue()
                registration.callback()
            },
            signal.rawValue as CFString,
            nil,
            .deliverImmediately
        )
    }

    func removeAll() {
        let current = lock.withLock { () -> [Registration] in
            let copy = registrations
            registrations.removeAll()
            return copy
        }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for reg in current {
            let pointer = Unmanaged.passUnretained(reg).toOpaque()
            CFNotificationCenterRemoveObserver(
                center,
                pointer,
                CFNotificationName(reg.name as CFString),
                nil
            )
        }
    }
}

/// Shared offline custom dictionary cache stored inside the App Group container so
/// synced Mac dictionary entries are immediately accessible to both app and keyboard.
final class SharedDictionaryCache: @unchecked Sendable {
    static let shared = SharedDictionaryCache()

    private let appGroupID: String
    private let lock = NSLock()

    init(appGroupID: String = SharedDictationConstants.appGroupID) {
        self.appGroupID = appGroupID
    }

    private var fileURL: URL {
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return container.appendingPathComponent(SharedDictationConstants.dictionaryCacheFileName)
        }
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return fallback
            .appendingPathComponent("ResonantMobile", isDirectory: true)
            .appendingPathComponent(SharedDictationConstants.dictionaryCacheFileName)
    }

    func loadEntries() -> [SyncDictionaryEntry] {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL),
                  let entries = try? SyncJSONCodec.decode([SyncDictionaryEntry].self, from: data) else {
                return []
            }
            return entries
        }
    }

    func saveEntries(_ entries: [SyncDictionaryEntry]) {
        lock.withLock {
            let url = fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? SyncJSONCodec.encode(entries) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func apply(to text: String) -> String {
        let entries = loadEntries()
        return SyncDictionaryApplier.apply(to: text, entries: entries)
    }
}
