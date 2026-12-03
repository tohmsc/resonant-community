import Foundation

enum MicrophoneSelection: Hashable {
    case automatic
    case systemDefault
    case device(String)
}

/// Preference is durable; availability and the route chosen for a capture are not.
/// This policy never opens hardware or rewrites a user's selection.
enum MicrophoneRoutingPolicy {
    /// Whether a capture can use this input now: it is connected, and it is
    /// not the built-in mic behind a closed lid. The router and every picker
    /// (Settings, the indicator's mic card) share this one rule.
    static func isSelectable(_ device: AudioInputDevice, lidClosed: Bool) -> Bool {
        device.isAvailable && !(lidClosed && device.isBuiltIn)
    }

    static func candidates(
        devices: [AudioInputDevice],
        selection: MicrophoneSelection,
        priorityUIDs: [String],
        lidClosed: Bool,
        excluding: Set<String> = []
    ) -> [AudioInputDevice] {
        let available = devices.filter {
            isSelectable($0, lidClosed: lidClosed) && !excluding.contains($0.id)
        }
        let eligible = available.filter { !$0.requiresExplicitSelection }
        var ordered: [AudioInputDevice] = []
        if case .device(let uid) = selection,
           let selected = available.first(where: { $0.id == uid }) {
            ordered.append(selected)
        } else if selection == .systemDefault,
                  let system = eligible.first(where: \.isSystemDefault) {
            ordered.append(system)
        }
        ordered += priorityUIDs.compactMap { uid in eligible.first { $0.id == uid } }
        ordered += initialOrder(eligible)
        var seen = Set<String>()
        return ordered.filter { seen.insert($0.id).inserted }
    }

    /// Seed once from the user's current system input. Newly discovered mics
    /// append to the saved order, so a webcam cannot displace a known good mic.
    /// Explicit-only inputs never join the order; this also prunes an iPhone
    /// that an earlier build ranked while macOS had it as the default.
    static func remembering(devices: [AudioInputDevice], priorityUIDs: [String]) -> [String] {
        var seen = Set(devices.filter(\.requiresExplicitSelection).map(\.id))
        return (priorityUIDs + initialOrder(devices.filter { !$0.requiresExplicitSelection }).map(\.id))
            .filter { seen.insert($0).inserted }
    }

    private static func initialOrder(_ devices: [AudioInputDevice]) -> [AudioInputDevice] {
        devices.sorted {
            if $0.isSystemDefault != $1.isSystemDefault { return $0.isSystemDefault }
            if $0.isBuiltIn != $1.isBuiltIn { return $0.isBuiltIn }
            return $0.id < $1.id
        }
    }

    static func restoredSelection(selectedUID: String?, clamshellUID: String?, previousUID: String?) -> String? {
        if let clamshellUID, selectedUID == clamshellUID { return previousUID }
        return selectedUID
    }
}
