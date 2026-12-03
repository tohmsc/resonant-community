import Foundation

/// Coordinates post-window launch work so synchronous observer and service
/// wiring runs immediately after the primary window appears, while slow async
/// bootstrap tasks run concurrently and cancel cleanly on shutdown.
@MainActor
final class AppLaunchCoordinator {
    private(set) var maintenanceTask: Task<Void, Never>?
    private(set) var modelPreparationTask: Task<Void, Never>?
    private(set) var meetingBootstrapTask: Task<Void, Never>?
    private var isShutDown = false
    private var generation: UInt64 = 0

    var hasActiveTasks: Bool {
        maintenanceTask != nil || modelPreparationTask != nil || meetingBootstrapTask != nil
    }

    func completePostWindowLaunch(
        wireObserversAndServices: () -> Void,
        runMaintenance: @escaping @MainActor () async -> Void,
        runModelPreparation: @escaping @MainActor () async -> Void,
        runMeetingBootstrap: (@MainActor () async -> Void)?
    ) {
        guard !isShutDown else { return }

        cancelInFlightTasks()
        generation &+= 1
        let activeGeneration = generation

        // Wire every lightweight observer and listener before awaiting any
        // slow model load, calendar prompt, or crash-recovery scan.
        wireObserversAndServices()
        guard !isShutDown, generation == activeGeneration else { return }

        maintenanceTask = Task { @MainActor [weak self] in
            defer {
                if self?.generation == activeGeneration {
                    self?.maintenanceTask = nil
                }
            }
            await runMaintenance()
        }

        modelPreparationTask = Task { @MainActor [weak self] in
            defer {
                if self?.generation == activeGeneration {
                    self?.modelPreparationTask = nil
                }
            }
            await runModelPreparation()
        }

        if let runMeetingBootstrap {
            meetingBootstrapTask = Task { @MainActor [weak self] in
                defer {
                    if self?.generation == activeGeneration {
                        self?.meetingBootstrapTask = nil
                    }
                }
                await runMeetingBootstrap()
            }
        }
    }

    func cancelAll() {
        isShutDown = true
        generation &+= 1
        cancelInFlightTasks()
    }

    private func cancelInFlightTasks() {
        maintenanceTask?.cancel()
        maintenanceTask = nil
        modelPreparationTask?.cancel()
        modelPreparationTask = nil
        meetingBootstrapTask?.cancel()
        meetingBootstrapTask = nil
    }
}
