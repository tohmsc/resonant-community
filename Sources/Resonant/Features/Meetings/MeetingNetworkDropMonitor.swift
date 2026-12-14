import Foundation
import Network

/// Observes system network path transitions so a sudden Wi-Fi / VPN drop can
/// be recognized as a connection glitch instead of an intentional meeting end.
@MainActor
final class MeetingNetworkDropMonitor {

    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.resonance.resonant.meeting-network-drop")
    private(set) var lastNetworkDropAt: Date?
    private(set) var isNetworkUnavailable = false
    private var hasInitialPath = false
    private var wasSatisfied = false
    private var lastInterfaceNames: Set<String> = []

    func start() {
        guard monitor == nil else { return }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let interfaceNames = Set(path.availableInterfaces.map(\.name))
            Task { @MainActor [weak self] in
                self?.applyPathUpdate(satisfied: satisfied, interfaceNames: interfaceNames, now: Date())
            }
        }
        monitor = pathMonitor
        pathMonitor.start(queue: queue)
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        hasInitialPath = false
        wasSatisfied = false
        lastInterfaceNames = []
        isNetworkUnavailable = false
        lastNetworkDropAt = nil
    }

    func applyPathUpdate(satisfied: Bool, interfaceNames: Set<String>, now: Date = Date()) {
        isNetworkUnavailable = !satisfied
        if !hasInitialPath {
            hasInitialPath = true
            wasSatisfied = satisfied
            lastInterfaceNames = interfaceNames
            return
        }

        if wasSatisfied && !satisfied {
            lastNetworkDropAt = now
        } else if wasSatisfied
            && satisfied
            && !lastInterfaceNames.isEmpty
            && !interfaceNames.isEmpty
            && interfaceNames != lastInterfaceNames {
            lastNetworkDropAt = now
        }

        wasSatisfied = satisfied
        lastInterfaceNames = interfaceNames
    }

    func hadRecentNetworkDrop(within window: TimeInterval = 15, now: Date = Date()) -> Bool {
        if isNetworkUnavailable {
            return true
        }
        guard let lastNetworkDropAt else {
            return false
        }
        let elapsed = now.timeIntervalSince(lastNetworkDropAt)
        return elapsed >= 0 && elapsed <= window
    }
}
