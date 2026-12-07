import Foundation

/// Something Resonant remembered that is not a single dictionary word: a
/// formatting habit, the person you are writing to, or your voice. Each is
/// shown once, quietly, when it first takes effect.
struct MemoryNote: Equatable, Hashable, Sendable {
    enum Signal: String, CaseIterable, Sendable {
        /// A formatting or casing preference first became active.
        case formatHabit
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
    /// What Undo takes back (a preference id). Nil when the
    /// memory cannot be reversed from the whisper.
    let undoToken: String?
    /// What makes this memory the same memory the next time it comes up,
    /// for the novelty caps (`MemoryWhisperNoveltyLedger`).
    let noveltyKey: String

    init(
        signal: Signal,
        text: String,
        pair: WordLearningPair? = nil,
        undoToken: String? = nil,
        noveltyKey: String? = nil
    ) {
        self.signal = signal
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pair = pair
        self.undoToken = undoToken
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
        case .recipientMatch, .voiceprint:
            return text
        }
    }

    var detailText: String {
        switch signal {
        case .formatHabit: return "Applied from now on"
        case .recipientMatch: return "From the open conversation"
        case .voiceprint: return "Used to pick you out in meetings"
        }
    }

    var accessibilityAnnouncement: String {
        if let pair {
            return "Learned \(pair.written). Now written this way."
        }
        return "\(text)."
    }
}

extension WordLearningPrompt {
    /// How long a passive whisper stays out on the liquid-glass surfaces
    /// before it is absorbed (`MemoryWhisperTimeline.absorbAt`).
    static let passiveWhisperDuration: TimeInterval = 2.8

    /// Nothing is asked of you: it shows, and goes by itself.
    var isPassive: Bool { !isSuggestion }

    /// The memory this prompt carries when it is not a dictionary word.
    var memoryNote: MemoryNote? {
        if case .memory(let note) = kind { return note }
        return nil
    }

    /// True when Undo takes this prompt's learning back.
    var isUndoable: Bool {
        switch kind {
        case .confirmSuggestion: return false
        case .autoLearned: return true
        case .memory(let note): return note.isReversible
        }
    }

    /// The same prompt with another time on screen (the liquid-glass
    /// surfaces hold a passive whisper for less than a card).
    func withDuration(_ duration: TimeInterval) -> WordLearningPrompt {
        WordLearningPrompt(id: id, kind: kind, duration: duration, createdAt: createdAt, feedback: feedback)
    }
}
