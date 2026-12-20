import Foundation

/// Something Resonant remembered that is not a single dictionary word: a
/// formatting habit, the person you are writing to, or your voice. Each is
/// shown once, quietly, when it first takes effect.
struct MemoryNote: Equatable, Hashable, Sendable {
    enum Signal: String, CaseIterable, Sendable {
        /// A formatting or casing preference first became active.
        case formatHabit
        /// A post-paste edit became a learned style exemplar.
        case editLearned
        /// A misheard name was repaired from the open conversation.
        case recipientMatch
        /// The first passive voice enrollment succeeded.
        case voiceprint
    }

    let signal: Signal
    /// What the whisper says when there is no before and after to show,
    /// e.g. "No periods in Slack", "Matched Anna".
    let text: String
    /// The rewrite the habit makes, when it is one (`iphone` to `iPhone`).
    let pair: WordLearningPair?
    /// What Undo takes back (a preference or exemplar id). Nil when the
    /// memory cannot be reversed from the whisper.
    let undoToken: String?
    /// What makes this memory the same memory the next time it comes up,
    /// for the novelty caps (`MemoryWhisperNoveltyLedger`).
    let noveltyKey: String
    /// Optional app or site where an edit was learned.
    let surfaceName: String?

    init(
        signal: Signal,
        text: String,
        pair: WordLearningPair? = nil,
        undoToken: String? = nil,
        noveltyKey: String? = nil,
        surfaceName: String? = nil
    ) {
        self.signal = signal
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pair = pair
        self.undoToken = undoToken
        self.surfaceName = surfaceName
        let fallback = pair.map { "\($0.normalizedSpokenKey)>\($0.normalizedWrittenKey)" }
            ?? text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.noveltyKey = "\(signal.rawValue):\(noveltyKey ?? fallback)"
    }

    var isReversible: Bool { undoToken != nil }

    static func formatHabit(
        spoken: String? = nil,
        written: String,
        preferenceID: String?,
        noveltyKey: String? = nil
    ) -> MemoryNote {
        let trimmedSpoken = spoken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedWritten = written.trimmingCharacters(in: .whitespacesAndNewlines)
        let pair: WordLearningPair? = trimmedSpoken.isEmpty || trimmedSpoken == trimmedWritten
            ? nil
            : WordLearningPair(spoken: trimmedSpoken, written: trimmedWritten)
        return MemoryNote(
            signal: .formatHabit,
            text: trimmedWritten,
            pair: pair,
            undoToken: preferenceID,
            noveltyKey: noveltyKey ?? preferenceID
        )
    }

    static func recipientMatch(name: String) -> MemoryNote {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return MemoryNote(
            signal: .recipientMatch,
            text: "Matched \(trimmed)",
            noveltyKey: trimmed.lowercased()
        )
    }

    static let voiceprint = MemoryNote(signal: .voiceprint, text: "Learned your voice", noveltyKey: "device")
}

extension MemoryNote {
    /// The card title on the surfaces that still draw a card.
    var title: String {
        switch signal {
        case .formatHabit:
            return pair == nil ? text : "Learned “\(text)”"
        case .editLearned:
            return "Learned edit"
        case .recipientMatch, .voiceprint:
            return text
        }
    }

    var detailText: String {
        switch signal {
        case .formatHabit, .editLearned: return "Applied from now on"
        case .recipientMatch: return "From the open conversation"
        case .voiceprint: return "Used to pick you out in meetings"
        }
    }

    var accessibilityAnnouncement: String {
        if signal == .editLearned, let pair {
            return "Learned edit: \(pair.spoken) to \(pair.written)."
        }
        if let pair {
            return "Learned \(pair.written). Now written this way."
        }
        return "\(text)."
    }
}
