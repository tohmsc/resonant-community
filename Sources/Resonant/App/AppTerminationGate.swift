import Foundation
import os

/// Process-wide latch flipped as soon as app termination starts draining or
/// times out, preventing background ASR/CoreML workers from starting new
/// `MLModel.prediction` / MPSGraph evaluations while `exit()` runs C++ static
/// destructors (`__cxa_finalize_ranges`).
enum AppTerminationGate {
    private static let terminating = OSAllocatedUnfairLock(initialState: false)

    static var isTerminating: Bool {
        terminating.withLock { $0 }
    }

    static func markTerminating() {
        terminating.withLock { $0 = true }
    }

    #if DEBUG
    static func resetForTesting() {
        terminating.withLock { $0 = false }
    }
    #endif
}
