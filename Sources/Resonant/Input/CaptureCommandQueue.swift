import Foundation

/// Serialized lifecycle command emitted by `HotkeyManager` for a single capture generation.
enum CaptureCommand: Equatable, Sendable {
    case start(generation: UInt64, mode: DictationMode, triggerUptime: TimeInterval)
    case promoteToMemo(generation: UInt64)
    case lock(generation: UInt64)
    case end(generation: UInt64, mode: DictationMode, stopUptime: TimeInterval, effectiveEndUptime: TimeInterval?)

    var generation: UInt64 {
        switch self {
        case .start(let generation, _, _),
             .promoteToMemo(let generation),
             .lock(let generation),
             .end(let generation, _, _, _):
            return generation
        }
    }
}

/// Task-local execution metadata identifying which `CaptureCommandQueue` drain invocation
/// and command generation triggered an async lifecycle callback.
struct CaptureTaskCommandContext: Equatable, Sendable {
    let queueID: UUID
    let drainID: UUID
    let generation: UInt64
    let isStart: Bool
}

private enum CaptureTaskCommandStorage {
    @TaskLocal static var active: CaptureTaskCommandContext?
}

/// Strictly FIFO, single-task async command drain queue for capture lifecycle transitions.
///
/// Running all commands sequentially inside a single `@MainActor` drain loop guarantees
/// cross-generation ordering (e.g. `end(1)` waits for `start(1)` and `start(2)` waits for
/// `end(1)`) without introducing extra `Task.yield()` hops between consecutive commands.
@MainActor
final class CaptureCommandQueue {
    private struct StartCompletionWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct PriorWorkWaiter {
        let id: UUID
        let beforeGeneration: UInt64
        let continuation: CheckedContinuation<Void, Never>
    }

    private static let generationHistoryWindow: UInt64 = 64
    private let queueID = UUID()

    var onStart: ((DictationMode) async -> Void)?
    var onPromoteToMemo: (() async -> Bool)?
    var onLock: (() async -> Void)?
    var onEnd: ((DictationMode) async -> Void)?
    var onStartCompleted: ((UInt64) -> Void)?

    private var pending: [CaptureCommand] = []
    private var executingCommand: CaptureCommand?
    private var drainTask: Task<Void, Never>?
    private var drainTaskID: UUID?

    private var stoppedGenerations: Set<UInt64> = []
    private var rejectedGenerations: Set<UInt64> = []
    private var startCompletionWaiters: [UInt64: [StartCompletionWaiter]] = [:]
    private var priorWorkWaiters: [PriorWorkWaiter] = []
    private var cancelledInFlightStarts: [(id: UUID, mode: DictationMode)] = []

    private var preparedStartUptime: TimeInterval?
    private var activeStartUptime: TimeInterval?
    private var activeStopUptime: TimeInterval?
    private var activeEffectiveEndUptime: TimeInterval?

    init() {}

    // MARK: - Uptime channels

    /// Stores an upfront trigger-down uptime from speculative capture preparation before `.start` runs.
    func setPreparedStartUptime(_ uptime: TimeInterval?) {
        preparedStartUptime = uptime
    }

    /// Consumes the start uptime for the active start (or prepared fallback) and clears stale end uptimes.
    func consumeStartUptime() -> TimeInterval? {
        defer {
            activeStartUptime = nil
            preparedStartUptime = nil
            activeStopUptime = nil
            activeEffectiveEndUptime = nil
        }
        return activeStartUptime ?? preparedStartUptime
    }

    /// Consumes the stop uptime supplied to the current `.end` command.
    func consumeStopUptime() -> TimeInterval? {
        defer { activeStopUptime = nil }
        return activeStopUptime
    }

    /// Consumes the effective end uptime supplied to the current `.end` command.
    func consumeEffectiveEndUptime() -> TimeInterval? {
        defer { activeEffectiveEndUptime = nil }
        return activeEffectiveEndUptime
    }

    // MARK: - Inspection

    var executingGeneration: UInt64? {
        executingCommand?.generation
    }

    var isExecutingStart: Bool {
        if case .start = executingCommand {
            return true
        }
        return false
    }

    var cancelledInFlightStartMode: DictationMode? {
        cancelledInFlightStarts.last?.mode
    }

    var currentTaskCommand: CaptureTaskCommandContext? {
        guard let context = CaptureTaskCommandStorage.active,
              context.queueID == queueID else {
            return nil
        }
        return context
    }

    func cancelledInFlightStartMode(for drainID: UUID) -> DictationMode? {
        cancelledInFlightStarts.last(where: { $0.id == drainID })?.mode
    }

    var latestPendingStartGeneration: UInt64? {
        for command in pending.reversed() {
            if case .start(let generation, _, _) = command {
                return generation
            }
        }
        if case .start(let generation, _, _) = executingCommand {
            return generation
        }
        return nil
    }

    var hasInFlightOrQueuedStart: Bool {
        if isExecutingStart {
            return true
        }
        return pending.contains { command in
            if case .start = command {
                return true
            }
            return false
        }
    }

    func hasQueuedStart(for generation: UInt64) -> Bool {
        pending.contains { command in
            if case .start(let queuedGeneration, _, _) = command {
                return queuedGeneration == generation
            }
            return false
        }
    }

    func hasExecutingOrQueuedStart(for generation: UInt64) -> Bool {
        if case .start(let executingGeneration, _, _) = executingCommand,
           executingGeneration == generation {
            return true
        }
        return hasQueuedStart(for: generation)
    }

    func hasPendingWorkBefore(generation: UInt64) -> Bool {
        if let executingGeneration = executingCommand?.generation,
           executingGeneration < generation {
            return true
        }
        return pending.contains { $0.generation < generation }
    }

    var currentDrainTask: Task<Void, Never>? {
        drainTask
    }

    func hasPendingWork(for generation: UInt64) -> Bool {
        if executingCommand?.generation == generation {
            return true
        }
        return pending.contains { $0.generation == generation }
    }

    func hasPendingWorkExcluding(generation: UInt64?) -> Bool {
        if let executingCommand, executingCommand.generation != generation {
            return true
        }
        return pending.contains { $0.generation != generation }
    }

    // MARK: - Queue mutations

    /// Appends a command if permitted by generation rejection and terminal stop state, starting drain if idle.
    func enqueue(_ command: CaptureCommand) {
        switch command {
        case .start(let generation, _, _):
            pruneGenerationHistory(relativeTo: generation)
            guard !rejectedGenerations.contains(generation),
                  !stoppedGenerations.contains(generation) else {
                return
            }
            pending.append(command)

        case .promoteToMemo(let generation):
            guard !stoppedGenerations.contains(generation),
                  !rejectedGenerations.contains(generation) else {
                return
            }
            pending.append(command)

        case .lock(let generation):
            guard !stoppedGenerations.contains(generation),
                  !rejectedGenerations.contains(generation),
                  executingCommand != .lock(generation: generation),
                  !pending.contains(.lock(generation: generation)) else {
                return
            }
            pending.append(command)

        case .end(let generation, _, _, _):
            guard !stoppedGenerations.contains(generation),
                  !rejectedGenerations.contains(generation) else {
                return
            }
            stoppedGenerations.insert(generation)
            // A terminal stop supersedes any unexecuted lock, while keeping any
            // already-queued promoteToMemo so endMemo() sees the promoted mode.
            pending.removeAll { queued in
                if case .lock(generation: generation) = queued {
                    return true
                }
                return false
            }
            pending.append(command)
        }

        startDrainIfNeeded()
    }

    /// Marks `generation` rejected, purges all queued commands for it, and wakes start and prior-work waiters.
    func markRejected(generation: UInt64) {
        rejectedGenerations.insert(generation)
        pending.removeAll { $0.generation == generation }
        resumeStartCompletionWaiters(for: generation)
        resumeSatisfiedPriorWorkWaiters()
    }

    /// Cancels all queued work, marks any active execution rejected/stopped, clears uptimes, and wakes waiters.
    func cancelAllPending() {
        pending.removeAll()
        preparedStartUptime = nil
        activeStartUptime = nil
        activeStopUptime = nil
        activeEffectiveEndUptime = nil
        if let command = executingCommand {
            stoppedGenerations.insert(command.generation)
            rejectedGenerations.insert(command.generation)
            if case .start(_, let mode, _) = command, let drainID = drainTaskID {
                cancelledInFlightStarts.append((id: drainID, mode: mode))
            }
        }
        let taskToCancel = drainTask
        drainTask = nil
        drainTaskID = nil
        executingCommand = nil
        taskToCancel?.cancel()
        resumeAllStartCompletionWaiters()
        resumeAllPriorWorkWaiters()
    }

    /// Suspends until the `.start` command for `generation` finishes, or returns immediately if not pending/executing.
    func waitUntilStartFinishes(generation: UInt64) async {
        guard !rejectedGenerations.contains(generation),
              hasExecutingOrQueuedStart(for: generation) else {
            return
        }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled,
                      !rejectedGenerations.contains(generation),
                      hasExecutingOrQueuedStart(for: generation) else {
                    continuation.resume()
                    return
                }
                startCompletionWaiters[generation, default: []].append(
                    StartCompletionWaiter(id: waiterID, continuation: continuation)
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelStartCompletionWaiter(id: waiterID, generation: generation)
            }
        }
    }

    /// Suspends until all queued/executing commands strictly before `generation` finish, or returns immediately.
    func waitUntilPriorWorkFinishes(before generation: UInt64) async {
        guard !Task.isCancelled,
              hasPendingWorkBefore(generation: generation) else {
            return
        }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled,
                      hasPendingWorkBefore(generation: generation) else {
                    continuation.resume()
                    return
                }
                priorWorkWaiters.append(
                    PriorWorkWaiter(
                        id: waiterID,
                        beforeGeneration: generation,
                        continuation: continuation
                    )
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPriorWorkWaiter(id: waiterID)
            }
        }
    }

    // MARK: - Drain loop

    private func startDrainIfNeeded() {
        guard drainTask == nil, !pending.isEmpty else {
            return
        }
        let drainID = UUID()
        drainTaskID = drainID
        drainTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, self?.drainTaskID == drainID {
                guard let command = self?.popNextCommand() else {
                    break
                }
                self?.executingCommand = command
                await self?.execute(command, drainID: drainID)
                if self?.drainTaskID == drainID {
                    self?.executingCommand = nil
                    self?.resumeSatisfiedPriorWorkWaiters()
                }
            }
            self?.finishDrain(id: drainID)
        }
    }

    private func popNextCommand() -> CaptureCommand? {
        guard !pending.isEmpty else {
            return nil
        }
        return pending.removeFirst()
    }

    private func finishDrain(id drainID: UUID) {
        guard drainTaskID == drainID else { return }
        executingCommand = nil
        drainTask = nil
        drainTaskID = nil
        resumeSatisfiedPriorWorkWaiters()
        startDrainIfNeeded()
    }

    private func execute(_ command: CaptureCommand, drainID: UUID) async {
        let isStart: Bool
        if case .start = command {
            isStart = true
        } else {
            isStart = false
        }
        let context = CaptureTaskCommandContext(
            queueID: queueID,
            drainID: drainID,
            generation: command.generation,
            isStart: isStart
        )
        await CaptureTaskCommandStorage.$active.withValue(context) {
            switch command {
            case .start(let generation, let mode, let triggerUptime):
                defer {
                    cancelledInFlightStarts.removeAll { $0.id == drainID }
                    if drainTaskID == drainID {
                        activeStartUptime = nil
                        executingCommand = nil
                    }
                    resumeStartCompletionWaiters(for: generation)
                }
                guard !Task.isCancelled,
                      drainTaskID == drainID,
                      !rejectedGenerations.contains(generation) else {
                    return
                }
                activeStartUptime = triggerUptime
                await onStart?(mode)
                if drainTaskID == drainID {
                    activeStartUptime = nil
                    executingCommand = nil
                }
                if !Task.isCancelled,
                   drainTaskID == drainID,
                   !rejectedGenerations.contains(generation),
                   !stoppedGenerations.contains(generation) {
                    onStartCompleted?(generation)
                }

            case .promoteToMemo(let generation):
                guard !Task.isCancelled,
                      drainTaskID == drainID,
                      !rejectedGenerations.contains(generation) else {
                    return
                }
                let promoted: Bool
                if let onPromoteToMemo {
                    promoted = await onPromoteToMemo()
                } else {
                    promoted = false
                }
                if !promoted,
                   !Task.isCancelled,
                   drainTaskID == drainID,
                   !rejectedGenerations.contains(generation),
                   !stoppedGenerations.contains(generation) {
                    let fallbackStart = CaptureCommand.start(
                        generation: generation,
                        mode: .memo,
                        triggerUptime: activeStartUptime ?? 0
                    )
                    let startContext = CaptureTaskCommandContext(
                        queueID: queueID,
                        drainID: drainID,
                        generation: generation,
                        isStart: true
                    )
                    executingCommand = fallbackStart
                    defer {
                        cancelledInFlightStarts.removeAll { $0.id == drainID }
                        if drainTaskID == drainID {
                            executingCommand = nil
                        }
                        resumeStartCompletionWaiters(for: generation)
                    }
                    await CaptureTaskCommandStorage.$active.withValue(startContext) {
                        await onStart?(.memo)
                    }
                }

            case .lock(let generation):
                guard !Task.isCancelled,
                      drainTaskID == drainID,
                      !stoppedGenerations.contains(generation),
                      !rejectedGenerations.contains(generation) else {
                    return
                }
                activeStopUptime = nil
                activeEffectiveEndUptime = nil
                await onLock?()

            case .end(let generation, let mode, let stopUptime, let effectiveEndUptime):
                guard !Task.isCancelled,
                      drainTaskID == drainID,
                      !rejectedGenerations.contains(generation) else {
                    return
                }
                activeStopUptime = stopUptime
                activeEffectiveEndUptime = effectiveEndUptime
                await onEnd?(mode)
            }
        }
    }

    // MARK: - Helpers

    private func pruneGenerationHistory(relativeTo generation: UInt64) {
        guard generation > Self.generationHistoryWindow else {
            return
        }
        let cutoff = generation - Self.generationHistoryWindow
        stoppedGenerations = stoppedGenerations.filter { $0 >= cutoff }
        rejectedGenerations = rejectedGenerations.filter { $0 >= cutoff }
    }

    private func resumeStartCompletionWaiters(for generation: UInt64) {
        guard let waiters = startCompletionWaiters.removeValue(forKey: generation) else {
            return
        }
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func resumeAllStartCompletionWaiters() {
        let allWaiters = startCompletionWaiters.values.flatMap { $0 }
        startCompletionWaiters.removeAll()
        for waiter in allWaiters {
            waiter.continuation.resume()
        }
    }

    private func cancelStartCompletionWaiter(id: UUID, generation: UInt64) {
        guard var waiters = startCompletionWaiters[generation],
              let index = waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            startCompletionWaiters.removeValue(forKey: generation)
        } else {
            startCompletionWaiters[generation] = waiters
        }
        waiter.continuation.resume()
    }

    private func resumeSatisfiedPriorWorkWaiters() {
        var remaining: [PriorWorkWaiter] = []
        var satisfied: [PriorWorkWaiter] = []
        for waiter in priorWorkWaiters {
            if hasPendingWorkBefore(generation: waiter.beforeGeneration) {
                remaining.append(waiter)
            } else {
                satisfied.append(waiter)
            }
        }
        priorWorkWaiters = remaining
        for waiter in satisfied {
            waiter.continuation.resume()
        }
    }

    private func resumeAllPriorWorkWaiters() {
        let waiters = priorWorkWaiters
        priorWorkWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    private func cancelPriorWorkWaiter(id: UUID) {
        guard let index = priorWorkWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = priorWorkWaiters.remove(at: index)
        waiter.continuation.resume()
    }
}
