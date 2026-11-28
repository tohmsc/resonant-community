import Foundation
import Observation

/// Isolated observable audio meter for live meeting waveform bars and companion UI.
/// Keeping high-frequency meter updates isolated prevents full transcript/editor
/// SwiftUI view invalidations during active recording.
@MainActor
@Observable
final class MeetingLiveAudioMeter {
    nonisolated static let barCount = 12
    private static let levelEpsilon: Float = 0.008

    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0
    private(set) var barLevels: [Float] = Array(repeating: 0, count: barCount)
    private(set) var isPaused = false

    func update(micLevel: Float, systemLevel: Float) {
        if isPaused {
            if self.micLevel != 0 || self.systemLevel != 0 || barLevels.contains(where: { $0 > 0 }) {
                self.micLevel = 0
                self.systemLevel = 0
                barLevels = Array(repeating: 0, count: Self.barCount)
            }
            return
        }

        let clampedMic = min(1, max(0, micLevel))
        let clampedSystem = min(1, max(0, systemLevel))
        let micChanged = abs(clampedMic - self.micLevel) > Self.levelEpsilon || (clampedMic == 0 && self.micLevel != 0)
        let systemChanged = abs(clampedSystem - self.systemLevel) > Self.levelEpsilon || (clampedSystem == 0 && self.systemLevel != 0)

        guard micChanged || systemChanged || barLevels.contains(where: { $0 > 0.01 }) else {
            return
        }

        self.micLevel = clampedMic
        self.systemLevel = clampedSystem
        let peak = max(clampedMic, clampedSystem * 0.92)
        barLevels = Self.computeBars(peak: peak, previousBars: barLevels, isPaused: false)
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            micLevel = 0
            systemLevel = 0
            barLevels = Array(repeating: 0, count: Self.barCount)
        }
    }

    func reset() {
        isPaused = false
        micLevel = 0
        systemLevel = 0
        barLevels = Array(repeating: 0, count: Self.barCount)
    }

    nonisolated static func pollingInterval(for loadLevel: SystemLoadLevel) -> Duration {
        switch loadLevel {
        case .nominal:
            return .milliseconds(66)
        case .constrained:
            return .milliseconds(125)
        case .critical:
            return .milliseconds(250)
        }
    }

    nonisolated static func computeBars(
        peak: Float,
        previousBars: [Float],
        isPaused: Bool
    ) -> [Float] {
        guard !isPaused else {
            return Array(repeating: 0, count: barCount)
        }
        let clampedPeak = min(1, max(0, peak))
        // Normalize typical voice RMS (0.01...0.25) into expressive bar heights.
        let normalized = min(1, max(0, pow(clampedPeak * 4.2, 0.72)))
        var next = previousBars.count == barCount ? previousBars : Array(repeating: Float(0), count: barCount)
        next.removeFirst()
        next.append(normalized)
        return next
    }
}
