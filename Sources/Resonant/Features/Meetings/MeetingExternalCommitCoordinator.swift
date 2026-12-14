import Foundation

/// Defers irreversible external meeting side effects (recap emails, Apple Notes
/// auto-sync) after an auto-stop so rapid rejoins can cancel them cleanly.
@MainActor
final class MeetingExternalCommitCoordinator {

    static let defaultAutoStopCommitDelaySeconds: TimeInterval = 75

    private struct PendingEntry {
        let generation: UInt64
        let task: Task<Void, Never>
        let action: @MainActor () async -> Void
    }

    private var nextGeneration: UInt64 = 0
    private var pendingEntries: [UUID: PendingEntry] = [:]

    func schedule(
        meetingID: UUID,
        delaySeconds: TimeInterval = defaultAutoStopCommitDelaySeconds,
        action: @escaping @MainActor () async -> Void
    ) {
        pendingEntries.removeValue(forKey: meetingID)?.task.cancel()

        nextGeneration &+= 1
        let generation = nextGeneration
        let clampedDelay = max(0, delaySeconds)

        let task = Task { @MainActor [weak self] in
            if clampedDelay > 0 {
                let nanos = UInt64(clampedDelay * 1_000_000_000)
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            guard let entry = self.pendingEntries[meetingID], entry.generation == generation else {
                return
            }
            self.pendingEntries.removeValue(forKey: meetingID)
            await entry.action()
        }

        pendingEntries[meetingID] = PendingEntry(
            generation: generation,
            task: task,
            action: action
        )
    }

    func cancel(meetingID: UUID) {
        pendingEntries.removeValue(forKey: meetingID)?.task.cancel()
    }

    func cancelAll() {
        let snapshot = Array(pendingEntries.values)
        pendingEntries.removeAll()
        for entry in snapshot {
            entry.task.cancel()
        }
    }

    func hasPendingCommit(for meetingID: UUID) -> Bool {
        pendingEntries[meetingID] != nil
    }

    func flushAllForShutdown() async {
        let snapshot = Array(pendingEntries.values)
        pendingEntries.removeAll()
        for entry in snapshot {
            entry.task.cancel()
        }
        for entry in snapshot {
            await entry.action()
        }
    }
}
