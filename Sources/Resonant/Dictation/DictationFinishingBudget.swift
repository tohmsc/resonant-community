import Foundation

enum DictationFinishingMode: String, CaseIterable {
    case fast, balanced, thorough

    var title: String {
        switch self {
        case .fast: "Fast"
        case .balanced: "Balanced"
        case .thorough: "Thorough"
        }
    }

    var budget: Duration {
        switch self {
        case .fast: .milliseconds(1_500)
        case .balanced: .seconds(8)
        case .thorough: .seconds(12)
        }
    }
}

/// One deadline for all optional polish, including retries and quality repair.
/// A late result has no delivery authority. Cancellation releases the caller
/// even when a provider does not cooperate; its task only retires its resources.
@MainActor
struct DictationFinishingBudget {
    private let deadline: ContinuousClock.Instant

    init(duration: Duration) {
        deadline = ContinuousClock.now.advanced(by: duration)
    }

    func value<T: Sendable>(
        _ operation: @escaping @MainActor () async -> T
    ) async -> T? {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        let gate = FirstResultGate<T?>()
        let work = Task { @MainActor in
            let result = await operation()
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return }
            _ = await gate.resolve(result)
        }
        let timer = Task {
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            _ = await gate.resolve(nil)
        }
        let result = await withTaskCancellationHandler {
            await gate.value()
        } onCancel: {
            work.cancel()
            Task { _ = await gate.resolve(nil) }
        }
        work.cancel()
        timer.cancel()
        return result
    }
}
