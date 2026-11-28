import Foundation

/// Owns a dictation's identity, terminal state, and monotonic timeline. Gesture
/// handling only starts/stops this session: hold and toggle share every stage.
@MainActor
final class DictationSession {
    enum Phase: String { case preparing, capturing, finalizing, delivering, completed, failed, cancelled }
    let id: String
    let gesture: String
    let triggerUptime: TimeInterval
    private(set) var phase: Phase = .preparing
    private var resultClaimed = false
    private(set) var firstAudioUptime: TimeInterval?
    private(set) var firstPartialUptime: TimeInterval?
    private(set) var stopUptime: TimeInterval?
    private(set) var deliveryUptime: TimeInterval?
    private(set) var deliveryEvidence: String?
    private(set) var finalTextUptime: TimeInterval?

    init(id: String = UUID().uuidString.lowercased(), gesture: String, triggerUptime: TimeInterval) {
        self.id = id
        self.gesture = gesture
        self.triggerUptime = triggerUptime
    }

    /// Only one result handler may ever own delivery/persistence. A cancelled
    /// first handler still claims ownership so it can retire its artifacts.
    func claimResultProcessing() -> Bool {
        guard !resultClaimed else { return false }
        resultClaimed = true
        return true
    }

    var isTerminal: Bool { [.completed, .failed, .cancelled].contains(phase) }

    @discardableResult
    func transition(to next: Phase, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard !isTerminal else { return false }
        switch (phase, next) {
        case (_, .failed), (_, .cancelled),
             (.preparing, .capturing), (.preparing, .finalizing),
             (.capturing, .finalizing), (.finalizing, .delivering),
             (.delivering, .completed): break
        default: return false
        }
        phase = next
        if next == .finalizing { stopUptime = stopUptime ?? uptime }
        if next == .delivering { finalTextUptime = uptime }
        return true
    }

    func recordAudio(at uptime: TimeInterval) {
        guard !isTerminal, uptime >= triggerUptime else { return }
        firstAudioUptime = min(firstAudioUptime ?? uptime, uptime)
    }

    func recordPartial(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard phase == .capturing, firstPartialUptime == nil else { return }
        firstPartialUptime = uptime
    }

    func recordDelivery(evidence: String, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard phase == .delivering, deliveryUptime == nil else { return }
        deliveryUptime = uptime
        deliveryEvidence = evidence
    }

    func readyMetrics(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String: Any] {
        var metrics: [String: Any] = ["session_id": id, "gesture": gesture, "phase": phase.rawValue]
        if let stopUptime { metrics["stop_to_ready_ms"] = Int(max(0, uptime - stopUptime) * 1_000) }
        return metrics
    }

    /// No stage of one dictation takes this long. A longer span means two
    /// clocks were mixed, and is not reported.
    static let maximumPlausibleSpan: TimeInterval = 10 * 60

    func apply(to event: inout PerformanceExperiments.DictationLatencyEvent) {
        func ms(_ start: TimeInterval?, _ end: TimeInterval?) -> Int? {
            guard let start, let end, end >= start, end - start <= Self.maximumPlausibleSpan else { return nil }
            return Int(((end - start) * 1_000).rounded())
        }
        event.sessionID = id
        event.gesture = gesture
        event.triggerToAudioMs = ms(triggerUptime, firstAudioUptime)
        event.triggerToPartialMs = ms(triggerUptime, firstPartialUptime)
        event.stopToFinalTextMs = ms(stopUptime, finalTextUptime)
        event.stopToDeliveryMs = ms(stopUptime, deliveryUptime)
        event.deliveryEvidence = deliveryEvidence
    }
}
