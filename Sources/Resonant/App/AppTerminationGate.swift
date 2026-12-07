import Foundation
import os

/// Process-wide latch flipped as soon as app termination starts draining or
/// times out, preventing background ASR/CoreML workers from starting new
/// `MLModel.prediction` / MPSGraph evaluations while `exit()` runs C++ static
/// destructors (`__cxa_finalize_ranges`).
enum AppTerminationGate {
    private struct State {
        var isTerminating = false
        var didTeardownTimeOut = false
        var observers: [UUID: @Sendable () -> Void] = [:]
        var teardownObservers: [UUID: @Sendable () -> Bool] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static var isTerminating: Bool {
        state.withLock { $0.isTerminating }
    }

    static var didTeardownTimeOut: Bool {
        state.withLock { $0.didTeardownTimeOut }
    }

    @discardableResult
    static func registerObserver(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0.observers[id] = handler }
        return id
    }

    static func unregisterObserver(_ id: UUID) {
        state.withLock { _ = $0.observers.removeValue(forKey: id) }
    }

    /// Registers a bounded synchronous teardown callback invoked when application
    /// termination begins. Returning `false` signals teardown timed out and static
    /// C++ destructors in native runtimes must be bypassed via `_exit(0)`.
    @discardableResult
    static func registerTeardownObserver(_ handler: @escaping @Sendable () -> Bool) -> UUID {
        let id = UUID()
        state.withLock { $0.teardownObservers[id] = handler }
        return id
    }

    static func unregisterTeardownObserver(_ id: UUID) {
        state.withLock { _ = $0.teardownObservers.removeValue(forKey: id) }
    }

    @discardableResult
    static func markTerminating() -> Bool {
        let (callbacks, teardownCallbacks): ([@Sendable () -> Void], [@Sendable () -> Bool]) = state.withLock { current in
            current.isTerminating = true
            return (Array(current.observers.values), Array(current.teardownObservers.values))
        }
        for callback in callbacks {
            callback()
        }
        var allQuiesced = true
        for teardown in teardownCallbacks {
            if !teardown() {
                allQuiesced = false
            }
        }
        if !allQuiesced {
            state.withLock { $0.didTeardownTimeOut = true }
        }
        return allQuiesced
    }

    #if DEBUG
    static func resetForTesting() {
        state.withLock { current in
            current.isTerminating = false
            current.didTeardownTimeOut = false
            current.observers.removeAll()
            current.teardownObservers.removeAll()
        }
    }
    #endif
}
