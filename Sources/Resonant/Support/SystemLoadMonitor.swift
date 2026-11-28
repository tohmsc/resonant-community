import Foundation
import Observation
import os

/// How much optional work the app should shed, derived from thermal state and
/// Low Power Mode. Transcription itself is never degraded — only work that
/// competes with it (animations, the live preview, background polling).
enum SystemLoadLevel: Int, Comparable, Sendable {
    /// Run everything at full fidelity.
    case nominal
    /// The Mac is warm or in Low Power Mode: slow animations down.
    case constrained
    /// The Mac is thermally throttling: drop optional work entirely.
    case critical

    static func < (lhs: SystemLoadLevel, rhs: SystemLoadLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static func resolve(
        thermalState: ProcessInfo.ThermalState,
        isLowPowerModeEnabled: Bool
    ) -> SystemLoadLevel {
        switch thermalState {
        case .serious, .critical:
            return .critical
        case .fair:
            return .constrained
        case .nominal:
            return isLowPowerModeEnabled ? .constrained : .nominal
        @unknown default:
            return isLowPowerModeEnabled ? .constrained : .nominal
        }
    }

    /// Stretches an animation frame interval so continuous redraws cost less
    /// while the machine is under load.
    func animationInterval(_ nominalInterval: TimeInterval) -> TimeInterval {
        switch self {
        case .nominal: nominalInterval
        case .constrained: nominalInterval * 2
        case .critical: nominalInterval * 4
        }
    }

    var allowsLiveTranscriptPreview: Bool { self < .critical }
    var allowsAmbientPolling: Bool { self < .critical }
}

@MainActor
@Observable
final class SystemLoadMonitor {
    static let shared = SystemLoadMonitor()

    private(set) var level: SystemLoadLevel

    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private let log = Logger.resonant("SystemLoadMonitor")

    private init() {
        level = Self.currentLevel()
        for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
            // Both notifications can be posted off the main thread.
            let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                Task { @MainActor in
                    SystemLoadMonitor.shared.refresh()
                }
            }
            observers.append(observer)
        }
    }

    private func refresh() {
        let resolved = Self.currentLevel()
        guard resolved != level else { return }
        log.notice("System load level changed from=\(String(describing: self.level), privacy: .public) to=\(String(describing: resolved), privacy: .public)")
        level = resolved
    }

    private static func currentLevel() -> SystemLoadLevel {
        let info = ProcessInfo.processInfo
        return SystemLoadLevel.resolve(
            thermalState: info.thermalState,
            isLowPowerModeEnabled: info.isLowPowerModeEnabled
        )
    }
}
