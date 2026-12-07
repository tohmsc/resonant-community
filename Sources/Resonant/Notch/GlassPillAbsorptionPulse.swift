import SwiftUI

// MARK: Absorption pulse

extension GlassPillProcessingMark {
    /// One beat when a memory whisper lands back in the disc: the six swell
    /// out and settle, the centre dot swells a little, and a faint ring
    /// leaves the mark and fades before it reaches the disc's rim.
    struct AbsorptionPulse: Equatable {
        /// 0 at the start of the beat, 1 at its end.
        var progress: Double
        /// How far out the six sit, against their resting radius.
        var ringScale: CGFloat
        /// The centre dot's size, against its resting size.
        var centreScale: CGFloat
        /// The fading ring, from the disc's centre.
        var haloRadius: CGFloat
        var haloAlpha: Double

        static let rest = AbsorptionPulse(progress: 1, ringScale: 1, centreScale: 1, haloRadius: 0, haloAlpha: 0)
    }

    static let absorptionDuration: Double = MemoryWhisperTimeline.pulseDuration
    /// The six at the top of the beat.
    static let absorptionRingPeak: CGFloat = 1.24
    /// The centre dot at the top of the beat.
    static let absorptionCentrePeak: CGFloat = 1.12
    /// The ring as it leaves the mark.
    static let absorptionHaloAlpha: Double = 0.35
    static let absorptionHaloWidth: CGFloat = 1

    /// The beat `elapsed` seconds after it began. Nil before it, after it,
    /// and always under Reduce Motion (the mark just holds still).
    static func absorptionPulse(
        elapsed: Double,
        reduceMotion: Bool,
        duration: Double = absorptionDuration
    ) -> AbsorptionPulse? {
        guard !reduceMotion, duration > 0, elapsed >= 0, elapsed <= duration else { return nil }
        let p = min(max(elapsed / duration, 0), 1)
        // Out and back in one half sine: exactly at rest at both ends.
        let swell = sin(.pi * p)
        let eased = 1 - (1 - p) * (1 - p)
        let inner = inkSize / 2
        let outer = GlassPillMetrics.disc / 2
        return AbsorptionPulse(
            progress: p,
            ringScale: 1 + (absorptionRingPeak - 1) * CGFloat(swell),
            centreScale: 1 + (absorptionCentrePeak - 1) * CGFloat(swell),
            haloRadius: inner + (outer - inner) * CGFloat(eased),
            haloAlpha: absorptionHaloAlpha * (1 - p) * (1 - p)
        )
    }

    /// The `1 + 6` mark during a beat (or at rest, with nil).
    static func absorptionDots(_ pulse: AbsorptionPulse?, scale: CGFloat = GlassPillProcessingMark.scale) -> [Dot] {
        var dots = resonantDots(scale: scale)
        guard let pulse, !dots.isEmpty else { return dots }
        dots[0].radius *= pulse.centreScale
        for index in dots.indices.dropFirst() {
            dots[index].centre.x *= pulse.ringScale
            dots[index].centre.y *= pulse.ringScale
        }
        return dots
    }
}
