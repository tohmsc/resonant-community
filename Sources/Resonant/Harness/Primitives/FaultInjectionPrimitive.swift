import Foundation

/// Structured fault-injection primitive for testing timeout, stall, disk-full,
/// download failure, load failure, and broken-pipe recovery seams deterministically.
enum HarnessFault: Error, LocalizedError, Equatable, Sendable {
    case injectedDownloadFailure(modelID: String)
    case injectedLoadFailure(modelID: String)
    case injectedInsufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case injectedTimeout(operation: String)
    case injectedNetworkError(statusCode: Int, detail: String)

    var errorDescription: String? {
        switch self {
        case .injectedDownloadFailure(let modelID):
            return "Injected download failure for \(modelID)"
        case .injectedLoadFailure(let modelID):
            return "Injected load failure for \(modelID)"
        case .injectedInsufficientDiskSpace(let required, let available):
            return "Injected disk-full check: need \(required) bytes, have \(available) bytes"
        case .injectedTimeout(let operation):
            return "Injected timeout during \(operation)"
        case .injectedNetworkError(let code, let detail):
            return "Injected HTTP \(code): \(detail)"
        }
    }
}

final class HarnessFaultInjector: @unchecked Sendable {
    private struct ArmedEntry {
        let fault: HarnessFault
        var remainingTriggers: Int? // nil == persistent until disarmed
    }

    private var armedFaults: [String: ArmedEntry] = [:]
    private(set) var triggeredPoints: [String] = []

    /// Arms a fault that fires `count` times before automatically disarming (default 1 = one-shot).
    func arm(_ point: String, fault: HarnessFault, count: Int = 1) {
        armedFaults[point] = ArmedEntry(fault: fault, remainingTriggers: max(1, count))
    }

    /// Arms a persistent fault that keeps firing until `disarm(_:)` is called.
    func armPersistent(_ point: String, fault: HarnessFault) {
        armedFaults[point] = ArmedEntry(fault: fault, remainingTriggers: nil)
    }

    func disarm(_ point: String) {
        armedFaults.removeValue(forKey: point)
    }

    func check(_ point: String) throws {
        if let entry = armedFaults[point] {
            triggeredPoints.append(point)
            throw entry.fault
        }
    }

    func consume(_ point: String) throws {
        guard var entry = armedFaults[point] else { return }
        triggeredPoints.append(point)
        if let rem = entry.remainingTriggers {
            if rem <= 1 {
                armedFaults.removeValue(forKey: point)
            } else {
                entry.remainingTriggers = rem - 1
                armedFaults[point] = entry
            }
        }
        throw entry.fault
    }
}
