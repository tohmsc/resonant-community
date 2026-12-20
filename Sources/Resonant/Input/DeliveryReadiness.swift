import Foundation

/// Checks immediately, then at most three more times. The timeout is an
/// elapsed-time budget, including the reads, rather than a mandatory sleep.
@MainActor
enum DeliveryReadiness {
    static func wait(
        timeout: Duration,
        ready: () -> Bool
    ) async -> Bool {
        let start = ContinuousClock.now
        let deadline = start.advanced(by: timeout)
        for fraction in [0.0, 0.08, 0.25, 1.0] {
            if fraction > 0 {
                // A slow accessibility read can itself consume the budget.
                // Do not replay overdue checks back-to-back in that case.
                guard ContinuousClock.now < deadline else { return false }
                do { try await ContinuousClock().sleep(until: start.advanced(by: timeout * fraction)) }
                catch { return false }
            }
            guard !Task.isCancelled else { return false }
            if ready() { return true }
        }
        return false
    }
}
