import Foundation
import os

/// Deterministic virtual clock for state-machine and deadline testing without wall-clock flakiness.
final class HarnessVirtualClock: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    private let epoch: Date

    init(epoch: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
        self.epoch = epoch
    }

    var nowSeconds: TimeInterval {
        lock.withLock { $0 }
    }

    var nowDate: Date {
        epoch.addingTimeInterval(nowSeconds)
    }

    @discardableResult
    func advance(by seconds: TimeInterval) -> Date {
        let current = lock.withLock { state -> TimeInterval in
            state += seconds
            return state
        }
        return epoch.addingTimeInterval(current)
    }
}

/// High-resolution monotonic stopwatch for span and inference benchmarking.
struct HarnessStopwatch: Sendable {
    private let clock = ContinuousClock()
    private let startInstant: ContinuousClock.Instant

    init() {
        self.startInstant = clock.now
    }

    func elapsedMs() -> Double {
        let duration = startInstant.duration(to: clock.now)
        return Double(duration.components.seconds) * 1_000.0
            + Double(duration.components.attoseconds) / 1e15
    }

    func elapsedSeconds() -> Double {
        elapsedMs() / 1_000.0
    }
}

enum HarnessStatsMath {
    static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clamped = min(max(p, 0), 1)
        let index = Int((Double(sorted.count - 1) * clamped).rounded())
        return sorted[index]
    }

    static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    static func round4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }
}
