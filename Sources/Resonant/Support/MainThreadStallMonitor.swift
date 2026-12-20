import Foundation
import os

@MainActor
final class MainThreadStallMonitor {
    static let shared = MainThreadStallMonitor()

    private nonisolated static let log = Logger(
        subsystem: "com.resonance.resonant",
        category: "main-thread"
    )
    private nonisolated static let pollIntervalMilliseconds: Int64 = 500
    private nonisolated static let warningThresholdMilliseconds: Int64 = 1_000
    private nonisolated static let severeThresholdMilliseconds: Int64 = 5_000

    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    private init() {}

    func start() {
        guard task == nil else { return }
        task = Task { @MainActor in
            var lastTick = SuspendingClock.now

            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Self.pollIntervalMilliseconds))
                guard !Task.isCancelled else { break }
                let now = SuspendingClock.now
                let elapsedMilliseconds = DiagnosticTiming.milliseconds(from: lastTick, to: now)
                let stallMilliseconds = elapsedMilliseconds - Self.pollIntervalMilliseconds
                if stallMilliseconds >= Self.warningThresholdMilliseconds {
                    Self.logStall(milliseconds: stallMilliseconds)
                }
                lastTick = now
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Logs through `os.Logger` only. The extra `NSLog` copy wrote to stderr
    /// synchronously on the main actor and showed up as a hang of its own
    /// (APPLE-IOS-F8).
    private nonisolated static func logStall(milliseconds: Int64) {
        let line = "mainActorStall=\(milliseconds)ms"
        if milliseconds >= severeThresholdMilliseconds {
            log.fault("main-thread.stall \(line, privacy: .public)")
        } else {
            log.warning("main-thread.stall \(line, privacy: .public)")
        }
        if LocalTelemetryMirror.shared.isEnabledForCurrentRuntime() {
            LocalTelemetryMirror.shared.recordStall(milliseconds: milliseconds)
        }
    }
}
