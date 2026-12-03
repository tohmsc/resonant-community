import Foundation

/// Hard daily spend, token, retry, and concurrency caps for background AI memory extraction.
struct MemoryExtractionBudgetLimits: Codable, Sendable, Equatable {
    let maxDailyRequests: Int
    let maxDailyInputTokens: Int
    let maxDailyOutputTokens: Int
    let maxRetriesPerSource: Int
    let maxConcurrentExtractions: Int

    static let `default` = MemoryExtractionBudgetLimits(
        maxDailyRequests: 100,
        maxDailyInputTokens: 300_000,
        maxDailyOutputTokens: 60_000,
        maxRetriesPerSource: 2,
        maxConcurrentExtractions: 1
    )

    init(
        maxDailyRequests: Int = 100,
        maxDailyInputTokens: Int = 300_000,
        maxDailyOutputTokens: Int = 60_000,
        maxRetriesPerSource: Int = 2,
        maxConcurrentExtractions: Int = 1
    ) {
        self.maxDailyRequests = max(0, maxDailyRequests)
        self.maxDailyInputTokens = max(0, maxDailyInputTokens)
        self.maxDailyOutputTokens = max(0, maxDailyOutputTokens)
        self.maxRetriesPerSource = max(0, maxRetriesPerSource)
        self.maxConcurrentExtractions = max(1, maxConcurrentExtractions)
    }
}

/// Persisted per-UTC-day extraction budget state stored at `memory_extraction_budget.json`
/// inside the workspace-isolated memory directory (`0o600`, Time Machine excluded, wiped on `clearWorkspace()`).
struct MemoryExtractionBudgetState: Codable, Sendable, Equatable {
    var utcDay: String
    var requestsUsed: Int
    var inputTokensUsed: Int
    var outputTokensUsed: Int
    var retriesBySourceKey: [String: Int]

    init(
        utcDay: String,
        requestsUsed: Int = 0,
        inputTokensUsed: Int = 0,
        outputTokensUsed: Int = 0,
        retriesBySourceKey: [String: Int] = [:]
    ) {
        self.utcDay = utcDay
        self.requestsUsed = requestsUsed
        self.inputTokensUsed = inputTokensUsed
        self.outputTokensUsed = outputTokensUsed
        self.retriesBySourceKey = retriesBySourceKey
    }
}

enum MemoryExtractionBudgetError: LocalizedError, Sendable, Equatable {
    case corruptOrUnreadableLedger(String)

    var errorDescription: String? {
        switch self {
        case .corruptOrUnreadableLedger(let message):
            return "Memory extraction budget ledger is unreadable or malformed: \(message)"
        }
    }
}

enum MemoryExtractionBudgetDenialReason: String, Codable, Sendable, Equatable {
    case dailyRequestCapExceeded = "daily_request_cap_exceeded"
    case dailyInputTokenCapExceeded = "daily_input_token_cap_exceeded"
    case dailyOutputTokenCapExceeded = "daily_output_token_cap_exceeded"
    case sourceRetryCapExceeded = "source_retry_cap_exceeded"
    case concurrencyCapExceeded = "concurrency_cap_exceeded"
    case persistenceFailed = "budget_persistence_failed"
    case corruptOrUnreadableLedger = "corrupt_or_unreadable_ledger"
    case workspaceEpochMismatch = "workspace_epoch_mismatch"
}

struct MemoryExtractionBudgetReservation: Sendable, Equatable {
    let utcDay: String
    let estimatedInputTokens: Int
    let estimatedOutputTokens: Int
    let workspaceEpoch: UInt64
    let sourceKey: String?
    let wasRetry: Bool

    init(
        utcDay: String,
        estimatedInputTokens: Int,
        estimatedOutputTokens: Int,
        workspaceEpoch: UInt64 = 0,
        sourceKey: String? = nil,
        wasRetry: Bool = false
    ) {
        self.utcDay = utcDay
        self.estimatedInputTokens = estimatedInputTokens
        self.estimatedOutputTokens = estimatedOutputTokens
        self.workspaceEpoch = workspaceEpoch
        self.sourceKey = sourceKey
        self.wasRetry = wasRetry
    }
}

enum MemoryExtractionBudgetReservationResult: Sendable, Equatable {
    case admitted(MemoryExtractionBudgetReservation)
    case denied(MemoryExtractionBudgetDenialReason)
}

/// Atomically tracks and persists per-UTC-day request/token/retry budgets and enforces
/// extraction concurrency caps. Budget is reserved and persisted BEFORE every chargeable
/// provider call (and every retry) so crashes or loops can never exceed daily caps.
///
/// Safety guarantees:
/// - **Fail-closed ledger loading:** unreadable (`EACCES`/I/O error) or malformed existing
///   `memory_extraction_budget.json` fails closed without overwriting prior spend evidence.
/// - **Monotonic workspace epoch fencing:** `wipe()` / `resetForWorkspaceClear()` atomically
///   increments `workspaceEpoch`, causing any late-returning usage reconciliation or release
///   from an earlier epoch to discard silently without recreating `memory_extraction_budget.json`.
actor MemoryExtractionBudgetTracker {
    nonisolated let paths: MemoryStoragePaths
    let limits: MemoryExtractionBudgetLimits
    private let fileManager: FileManager
    private let clock: @Sendable () -> Date

    private var cachedState: MemoryExtractionBudgetState?
    private var activeExtractions: Int = 0
    private var workspaceEpoch: UInt64 = 0
    #if DEBUG
    private var debugHookBeforeReserveReturn: (@Sendable () async -> Void)?

    func setDebugHookBeforeReserveReturn(_ hook: (@Sendable () async -> Void)?) {
        self.debugHookBeforeReserveReturn = hook
    }
    #endif

    init(
        paths: MemoryStoragePaths,
        limits: MemoryExtractionBudgetLimits = .default,
        fileManager: FileManager = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.paths = paths
        self.limits = limits
        self.fileManager = fileManager
        self.clock = clock
    }

    func currentWorkspaceEpoch() -> UInt64 {
        workspaceEpoch
    }

    /// Acquires a concurrency slot if `activeExtractions < limits.maxConcurrentExtractions`.
    func tryAcquireConcurrencySlot() -> Bool {
        guard activeExtractions < limits.maxConcurrentExtractions else {
            return false
        }
        activeExtractions += 1
        return true
    }

    func releaseConcurrencySlot() {
        activeExtractions = max(0, activeExtractions - 1)
    }

    func hasAvailableConcurrencySlot() -> Bool {
        activeExtractions < limits.maxConcurrentExtractions
    }

    func currentActiveExtractions() -> Int {
        activeExtractions
    }

    /// Strictly validates that `raw` is an exact canonical 10-byte ASCII `yyyy-MM-dd` Gregorian
    /// date with ZERO leading/trailing whitespace or non-ASCII digits.
    static func isCanonicalUTCDayKey(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard bytes.count == 10 else { return false }
        guard bytes[4] == 0x2D, bytes[7] == 0x2D else { return false } // '-'
        for idx in [0, 1, 2, 3, 5, 6, 8, 9] {
            guard (0x30...0x39).contains(bytes[idx]) else { return false } // ASCII '0'...'9'
        }
        return MemoryProvenanceVerifier.parseStrictISODate(raw) != nil
    }

    /// Loads the persisted budget ledger for the current UTC day.
    ///
    /// Returns a fresh zero ledger ONLY when `memory_extraction_budget.json` does not exist
    /// (`ENOENT` / `NSFileReadNoSuchFileError`) OR validly decodes with a valid prior UTC day
    /// (`utcDay < todayKey`). Fails closed by throwing `MemoryExtractionBudgetError.corruptOrUnreadableLedger`
    /// on any read error, malformed JSON, invalid schema, non-canonical `utcDay` (including whitespace
    /// padding), or future-dated ledger — NEVER overwriting the existing file on disk.
    func loadLedger() throws -> MemoryExtractionBudgetState {
        let today = Self.utcDayString(for: clock())
        if let cached = cachedState, cached.utcDay == today {
            return cached
        }

        let data: Data
        do {
            data = try Data(contentsOf: paths.extractionBudgetURL)
        } catch {
            if Self.isFileNotFoundError(error) {
                return MemoryExtractionBudgetState(utcDay: today)
            }
            throw MemoryExtractionBudgetError.corruptOrUnreadableLedger(error.localizedDescription)
        }

        let decoded: MemoryExtractionBudgetState
        do {
            decoded = try JSONDecoder().decode(MemoryExtractionBudgetState.self, from: data)
        } catch {
            throw MemoryExtractionBudgetError.corruptOrUnreadableLedger(error.localizedDescription)
        }

        guard Self.isCanonicalUTCDayKey(decoded.utcDay),
              decoded.requestsUsed >= 0,
              decoded.inputTokensUsed >= 0,
              decoded.outputTokensUsed >= 0,
              decoded.retriesBySourceKey.values.allSatisfy({ $0 >= 0 }) else {
            throw MemoryExtractionBudgetError.corruptOrUnreadableLedger("Malformed budget ledger schema or UTC day key.")
        }

        if decoded.utcDay == today {
            cachedState = decoded
            return decoded
        }
        if decoded.utcDay < today {
            return MemoryExtractionBudgetState(utcDay: today)
        }
        throw MemoryExtractionBudgetError.corruptOrUnreadableLedger(
            "Budget ledger UTC day \(decoded.utcDay) is ahead of current UTC day \(today)."
        )
    }

    /// Returns the live persisted budget state rolled over to the current UTC day.
    /// Throws `MemoryExtractionBudgetError.corruptOrUnreadableLedger` if an existing ledger is unreadable or corrupt.
    func snapshot() throws -> MemoryExtractionBudgetState {
        try loadLedger()
    }

    /// Atomically checks and reserves budget BEFORE a chargeable request or retry fires.
    /// Persists the incremented counters to disk (`0o600`, backup-excluded) immediately.
    func reserveChargeableRequest(
        sourceKey: String,
        estimatedInputTokens: Int,
        estimatedOutputTokens: Int,
        isRetry: Bool,
        expectedEpoch: UInt64? = nil
    ) async -> MemoryExtractionBudgetReservationResult {
        if let expectedEpoch, expectedEpoch != workspaceEpoch {
            return .denied(.workspaceEpochMismatch)
        }
        if Task.isCancelled {
            return .denied(.workspaceEpochMismatch)
        }

        var state: MemoryExtractionBudgetState
        do {
            state = try loadLedger()
        } catch {
            // Fail closed: block all reservations and NEVER overwrite an unreadable/corrupt ledger!
            return .denied(.corruptOrUnreadableLedger)
        }

        let estIn = max(1, estimatedInputTokens)
        let estOut = max(1, estimatedOutputTokens)

        if isRetry {
            let retriesSoFar = state.retriesBySourceKey[sourceKey] ?? 0
            if retriesSoFar >= limits.maxRetriesPerSource {
                return .denied(.sourceRetryCapExceeded)
            }
        }
        if state.requestsUsed + 1 > limits.maxDailyRequests {
            return .denied(.dailyRequestCapExceeded)
        }
        if state.inputTokensUsed + estIn > limits.maxDailyInputTokens {
            return .denied(.dailyInputTokenCapExceeded)
        }
        if state.outputTokensUsed + estOut > limits.maxDailyOutputTokens {
            return .denied(.dailyOutputTokenCapExceeded)
        }

        state.requestsUsed += 1
        state.inputTokensUsed += estIn
        state.outputTokensUsed += estOut
        if isRetry {
            state.retriesBySourceKey[sourceKey, default: 0] += 1
        }

        let reservedEpoch = workspaceEpoch
        do {
            try persist(state)
            cachedState = state
        } catch {
            // Fail closed: if budget persistence fails, do not fire an untracked chargeable call.
            return .denied(.persistenceFailed)
        }

        #if DEBUG
        if let hook = debugHookBeforeReserveReturn {
            await hook()
        }
        #endif

        if let expectedEpoch, expectedEpoch != workspaceEpoch {
            return .denied(.workspaceEpochMismatch)
        }
        if reservedEpoch != workspaceEpoch {
            return .denied(.workspaceEpochMismatch)
        }

        return .admitted(MemoryExtractionBudgetReservation(
            utcDay: state.utcDay,
            estimatedInputTokens: estIn,
            estimatedOutputTokens: estOut,
            workspaceEpoch: reservedEpoch,
            sourceKey: isRetry ? sourceKey : nil,
            wasRetry: isRetry
        ))
    }

    /// Reconciles actual provider-reported token counts against the pre-call estimate.
    /// Discards silently without writing `memory_extraction_budget.json` if the workspace epoch
    /// has advanced (e.g., `clearWorkspace()` wiped the budget), the task was cancelled,
    /// the budget file no longer exists on disk, or the existing ledger is unreadable/corrupt.
    func reconcileActualUsage(
        reservation: MemoryExtractionBudgetReservation,
        expectedEpoch: UInt64,
        actualInputTokens: Int?,
        actualOutputTokens: Int?
    ) {
        guard workspaceEpoch == expectedEpoch,
              reservation.workspaceEpoch == expectedEpoch,
              !Task.isCancelled else {
            return
        }
        guard fileManager.fileExists(atPath: paths.extractionBudgetURL.path) else {
            return
        }
        guard var state = try? loadLedger() else {
            return
        }
        guard state.utcDay == reservation.utcDay else { return }

        var changed = false
        if let actualIn = actualInputTokens, actualIn >= 0 {
            let delta = actualIn - reservation.estimatedInputTokens
            state.inputTokensUsed = max(0, state.inputTokensUsed + delta)
            changed = true
        }
        if let actualOut = actualOutputTokens, actualOut >= 0 {
            let delta = actualOut - reservation.estimatedOutputTokens
            state.outputTokensUsed = max(0, state.outputTokensUsed + delta)
            changed = true
        }
        guard changed else { return }
        guard workspaceEpoch == expectedEpoch, !Task.isCancelled else { return }
        try? persist(state)
        cachedState = state
    }

    /// Releases an unused reservation if and only if the workspace epoch still matches
    /// and the task has not been cancelled after a wipe. Never recreates a wiped file.
    func release(
        reservation: MemoryExtractionBudgetReservation,
        expectedEpoch: UInt64
    ) {
        guard workspaceEpoch == expectedEpoch,
              reservation.workspaceEpoch == expectedEpoch,
              !Task.isCancelled else {
            return
        }
        guard fileManager.fileExists(atPath: paths.extractionBudgetURL.path) else {
            return
        }
        guard var state = try? loadLedger(), state.utcDay == reservation.utcDay else {
            return
        }
        state.requestsUsed = max(0, state.requestsUsed - 1)
        state.inputTokensUsed = max(0, state.inputTokensUsed - reservation.estimatedInputTokens)
        state.outputTokensUsed = max(0, state.outputTokensUsed - reservation.estimatedOutputTokens)
        if reservation.wasRetry, let sourceKey = reservation.sourceKey,
           let currentRetries = state.retriesBySourceKey[sourceKey] {
            let updated = max(0, currentRetries - 1)
            if updated == 0 {
                state.retriesBySourceKey.removeValue(forKey: sourceKey)
            } else {
                state.retriesBySourceKey[sourceKey] = updated
            }
        }
        try? persist(state)
        cachedState = state
    }

    /// Atomically increments `workspaceEpoch`, clears in-memory state, and removes the persisted
    /// budget file (invoked on `clearWorkspace()`).
    func wipe() throws {
        workspaceEpoch &+= 1
        cachedState = nil
        let url = paths.extractionBudgetURL
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    /// Alias for `wipe()` used during workspace clear resets.
    func resetForWorkspaceClear() throws {
        try wipe()
    }

    static func estimateTokens(forText text: String) -> Int {
        // Conservative approximation (~4 UTF-8 bytes per token, minimum 1).
        max(1, (text.utf8.count + 3) / 4)
    }

    static func utcDayString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Internals

    private static func isFileNotFoundError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            if underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(ENOENT) {
                return true
            }
            if underlying.domain == NSCocoaErrorDomain && underlying.code == NSFileReadNoSuchFileError {
                return true
            }
        }
        return false
    }

    private func persist(_ state: MemoryExtractionBudgetState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        try paths.writeSecureAtomically(data, to: paths.extractionBudgetURL, fileManager: fileManager)
    }
}
