import Foundation

/// Where a meeting that is being recorded shows itself on screen. A meeting
/// runs 30–90 minutes beside Zoom, Meet or Teams, so both styles stay small,
/// never cover the call's own controls, keep the elapsed time and microphone in
/// view, and open the notes panel (Stop, Pause, Bookmark, notes) in one click.
///
/// Separate from `DictationIndicatorStyle`: dictation lasts seconds and follows
/// the cursor; a meeting indicator sits still for an hour.
enum MeetingIndicatorStyle: String, Codable, CaseIterable, Sendable {
    /// A tab docked to the right screen edge, at the height you drag it to. It
    /// shows the live audio level; hover for the time, microphone and Stop.
    case screenEdge
    /// Two "ears" beside the camera notch, inside the menu bar's height: a
    /// recording dot and the elapsed time on the left, the microphone on the right.
    case notch

    static let defaultStyle: MeetingIndicatorStyle = .screenEdge

    var displayName: String {
        switch self {
        case .screenEdge: "Screen Edge"
        case .notch: "Top Notch"
        }
    }

    /// The style in effect. The notch overlay can be switched off entirely, and
    /// a meeting must never record without an indicator, so the edge tab takes
    /// over then.
    func resolved(notchHidden: Bool) -> MeetingIndicatorStyle {
        self == .notch && notchHidden ? .screenEdge : self
    }

    /// Whether the notch shows the meeting ears now.
    func showsNotchIndicator(notchHidden: Bool, isCapturing: Bool) -> Bool {
        isCapturing && resolved(notchHidden: notchHidden) == .notch
    }

    /// Whether the floating companion may show its edge tab now: always,
    /// except while a meeting is being captured and the notch carries it.
    /// The "meeting detected" card and the notes panel are never hidden.
    func showsEdgeTab(notchHidden: Bool, isCapturing: Bool) -> Bool {
        !showsNotchIndicator(notchHidden: notchHidden, isCapturing: isCapturing)
    }
}

/// Compact text for the meeting indicators. Mirrored in
/// `WebUI/src/micLabel.ts`; keep the two in step.
enum MeetingIndicatorLabel {
    /// Default length for a microphone label on a meeting indicator.
    static let defaultMicrophoneLength = 14

    /// A short microphone name: "MacBook Pro Microphone" → "MacBook Pro",
    /// "Tobias’s AirPods Pro" → "AirPods Pro", then cut to `maxLength`
    /// characters (ellipsis included), at a word break when one is close.
    /// Nil for a missing or blank name.
    static func shortMicrophoneName(_ name: String?, maxLength: Int = defaultMicrophoneLength) -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        var label = collapsedWhitespace(trimmed)

        // "(Built-in)", "(2)", "(USB Audio)": detail for the full menu, not the indicator.
        if label.hasSuffix(")"), let open = label.lastIndex(of: "(") {
            let rest = label[..<open].trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { label = rest }
        }

        // An owner's name on the first word: "Tobias’s AirPods Pro".
        for marker in ["\u{2019}s ", "'s "] {
            if let range = label.range(of: marker), !label[..<range.lowerBound].contains(" ") {
                let rest = label[range.upperBound...].trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty { label = rest }
                break
            }
        }

        // "Microphone" / "Microphone Array" says nothing next to a mic glyph,
        // except when stripping leaves only a generic modifier like "Built-in".
        label = MicLabelFormatter.stripGenericMicrophoneSuffix(label)

        return truncated(label, maxLength: maxLength)
    }

    /// `text` cut to at most `maxLength` characters with a trailing "…",
    /// preferring the last word break in the second half of the kept text.
    static func truncated(_ text: String, maxLength: Int) -> String {
        let limit = max(2, maxLength)
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit - 1))
        let nextIndex = text.index(text.startIndex, offsetBy: limit - 1)
        var cut = head
        if !text[nextIndex].isWhitespace,
           let space = head.lastIndex(of: " "),
           head.distance(from: head.startIndex, to: space) >= limit / 2 {
            cut = String(head[..<space])
        }
        let trimmedCut = cut.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        return (trimmedCut.isEmpty ? head : trimmedCut) + "\u{2026}"
    }

    /// "4:07", or "1:04:07" past the hour.
    static func elapsed(_ interval: TimeInterval) -> String {
        let totalSeconds = interval.isFinite ? max(0, Int(interval.rounded(.down))) : 0
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// What VoiceOver reads for the indicator, with the full microphone name.
    static func accessibilityLabel(
        elapsed interval: TimeInterval,
        isPaused: Bool,
        microphoneName: String?,
        capturesSystemAudio: Bool
    ) -> String {
        var parts = [isPaused ? "Meeting recording paused" : "Recording meeting", elapsed(interval)]
        if let mic = microphoneName?.trimmingCharacters(in: .whitespacesAndNewlines), !mic.isEmpty {
            parts.append(capturesSystemAudio ? "\(mic) and system audio" : "\(mic) only")
        } else if capturesSystemAudio {
            parts.append("System audio")
        }
        return parts.joined(separator: ", ")
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
