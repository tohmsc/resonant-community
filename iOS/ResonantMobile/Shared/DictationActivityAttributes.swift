import Foundation

#if canImport(ActivityKit)
import ActivityKit

/// Live Activity contract for Resonant's warm background voice-typing session.
/// Compiled into both `ResonantMobile` and any future WidgetKit Live Activity extension.
@available(iOS 16.2, *)
struct DictationActivityAttributes: ActivityAttributes {
    enum SessionPhase: String, Codable, Hashable, Sendable {
        case warm
        case listening
        case transcribing

        var displayLabel: String {
            switch self {
            case .warm: return "Voice Typing Ready"
            case .listening: return "Listening"
            case .transcribing: return "Transcribing"
            }
        }

        var symbolName: String {
            switch self {
            case .warm: return "mic.fill"
            case .listening: return "waveform"
            case .transcribing: return "doc.text"
            }
        }
    }

    struct ContentState: Codable, Hashable, Sendable {
        var phase: SessionPhase
        var engineName: String
        var wordCount: Int
        var warmExpiresAt: Date?
    }

    var sessionID: String
    var startedAt: Date
}
#endif
