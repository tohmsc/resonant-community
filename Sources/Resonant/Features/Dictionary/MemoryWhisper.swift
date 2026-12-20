import Foundation

/// One learning prompt, said quietly: what the liquid-glass pill, the glass
/// circle and the caret-side capsule all draw. Monochrome, no badge, no
/// countdown, no close button.
struct MemoryWhisper: Equatable, Sendable {
    enum Signal: String, CaseIterable, Sendable {
        case wordLearned
        case editLearned
        case wordSuggestion
        case formatHabit
        case recipientMatch
        case voiceprint
    }

    enum Action: String, Equatable, Sendable {
        case undo
        case keep
        case skip

        var label: String {
            switch self {
            case .undo: return "Undo"
            case .keep: return "Keep"
            case .skip: return "Skip"
            }
        }

        var promptAction: WordLearningPrompt.Action {
            switch self {
            case .undo: return .undo
            case .keep: return .confirm
            case .skip: return .deny
            }
        }
    }

    let promptID: UUID
    let signal: Signal
    /// What was heard, drawn muted ahead of the arrow. Nil when there is no
    /// before and after.
    let lead: String?
    /// What is written from now on, or the message itself.
    let text: String
    /// A neutral SF Symbol ahead of a message with no before and after.
    let symbol: String?
    /// Always on the row (a question needs its answers).
    let standingActions: [Action]
    /// On the caret capsule and the cards only under the pointer; the liquid
    /// drop keeps them in sight, quietly, the whole time.
    let hoverActions: [Action]
    /// "Saved" or "Undone", in place of everything else, once answered.
    let status: String?
    /// Optional app or site scope for edit notifications.
    let surfaceName: String?

    init(
        promptID: UUID,
        signal: Signal,
        lead: String?,
        text: String,
        symbol: String?,
        standingActions: [Action],
        hoverActions: [Action],
        status: String?,
        surfaceName: String? = nil
    ) {
        self.promptID = promptID
        self.signal = signal
        self.lead = lead
        self.text = text
        self.symbol = symbol
        self.standingActions = standingActions
        self.hoverActions = hoverActions
        self.status = status
        self.surfaceName = surfaceName
    }

    /// The actions on the row right now.
    func actions(hovered: Bool) -> [Action] {
        guard status == nil else { return [] }
        return standingActions + (hovered ? hoverActions : [])
    }

    /// True when there is a spoken form to resolve into the written one.
    var morphs: Bool { lead != nil && status == nil }

    /// One line of plain text, for VoiceOver and surfaces without the morph.
    var plainText: String {
        if let status { return status }
        if let lead { return "\(lead) → \(text)" }
        return text
    }
}

extension WordLearningPrompt {
    /// This prompt as a one-row whisper.
    var whisper: MemoryWhisper {
        let status: String? = switch feedback {
        case .active: nil
        case .confirmed(let label), .undone(let label): label
        }
        switch kind {
        case .confirmSuggestion(let pair):
            return MemoryWhisper(
                promptID: id,
                signal: .wordSuggestion,
                lead: pair.spoken,
                text: "\(pair.written)?",
                symbol: nil,
                standingActions: [.keep, .skip],
                hoverActions: [],
                status: status
            )
        case .autoLearned(let pairs):
            let single = singlePair
            let text: String = if let single {
                single.written
            } else if pairs.count == 1, let first = pairs.first {
                "Learned \(first.written)"
            } else {
                "Learned \(pairs.count) words"
            }
            return MemoryWhisper(
                promptID: id,
                signal: .wordLearned,
                lead: single?.spoken,
                text: text,
                symbol: nil,
                standingActions: [],
                hoverActions: [.undo],
                status: status
            )
        case .memory(let note):
            let signal: MemoryWhisper.Signal
            let symbol: String?
            switch note.signal {
            case .formatHabit:
                signal = .formatHabit
                symbol = nil
            case .editLearned:
                signal = .editLearned
                symbol = nil
            case .recipientMatch:
                signal = .recipientMatch
                symbol = "bubble.left"
            case .voiceprint:
                signal = .voiceprint
                symbol = "waveform"
            }
            return MemoryWhisper(
                promptID: id,
                signal: signal,
                lead: note.pair?.spoken,
                text: note.pair?.written ?? note.text,
                symbol: note.pair == nil ? symbol : nil,
                standingActions: [],
                hoverActions: note.isReversible ? [.undo] : [],
                status: status,
                surfaceName: note.surfaceName
            )
        }
    }
}

/// Keeps the quieter memories rare: each is new once, and some kinds are
/// spaced out however many new ones there are. Dates persist in the given
/// defaults, so "once ever" survives a relaunch.
struct MemoryWhisperNoveltyLedger {
    static let storageKey = "memoryWhisperNoveltyLedger.v1"
    /// At most one "Matched <Name>" in this long, whoever it is.
    static let recipientSpacing: TimeInterval = 60 * 60 * 6
    /// At most one formatting habit in this long.
    static let habitSpacing: TimeInterval = 60 * 2
    static let maximumEntries = 240

    let defaults: UserDefaults
    let storageKey: String

    init(defaults: UserDefaults = AppDefaults.suite, storageKey: String = MemoryWhisperNoveltyLedger.storageKey) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    var shownAt: [String: TimeInterval] {
        (defaults.dictionary(forKey: storageKey) as? [String: TimeInterval]) ?? [:]
    }

    private func lastShown(signal: MemoryNote.Signal, in entries: [String: TimeInterval]) -> TimeInterval? {
        let prefix = "\(signal.rawValue):"
        return entries.filter { $0.key.hasPrefix(prefix) }.values.max()
    }

    /// True when this memory has not been whispered before and its kind is
    /// not being whispered too often.
    func canShow(_ note: MemoryNote, now: Date = Date()) -> Bool {
        let entries = shownAt
        // Once ever for the same memory: the voiceprint (one per device),
        // each name, each habit.
        guard entries[note.noveltyKey] == nil else { return false }
        let spacing: TimeInterval = switch note.signal {
        case .voiceprint, .editLearned: 0
        case .recipientMatch: Self.recipientSpacing
        case .formatHabit: Self.habitSpacing
        }
        guard spacing > 0, let last = lastShown(signal: note.signal, in: entries) else { return true }
        return now.timeIntervalSinceReferenceDate - last >= spacing
    }

    func markShown(_ note: MemoryNote, now: Date = Date()) {
        var entries = shownAt
        entries[note.noveltyKey] = now.timeIntervalSinceReferenceDate
        if entries.count > Self.maximumEntries {
            // The voiceprint entry is never dropped: it is once per device.
            let voiceKey = MemoryNote.voiceprint.noveltyKey
            let overflow = entries.count - Self.maximumEntries
            let oldest = entries
                .filter { $0.key != voiceKey }
                .sorted { $0.value < $1.value }
                .prefix(overflow)
            for (key, _) in oldest { entries.removeValue(forKey: key) }
        }
        defaults.set(entries, forKey: storageKey)
    }

    func reset() {
        defaults.removeObject(forKey: storageKey)
    }
}
