import Foundation

/// A spoken → written correction pair surfaced to the user for confirmation or
/// one-click undo.
struct WordLearningPair: Equatable, Hashable, Sendable {
    let spoken: String
    let written: String

    init(spoken: String, written: String) {
        self.spoken = spoken
        self.written = written
    }

    var normalizedSpokenKey: String {
        spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var normalizedWrittenKey: String {
        written.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Interactive word-learning card shown by the active dictation indicator after
/// a post-paste correction or near-miss detection.
struct WordLearningPrompt: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case confirmSuggestion(pair: WordLearningPair)
        case autoLearned(pairs: [WordLearningPair])
    }

    enum DismissReason: String, Equatable, Sendable {
        case timeout
        case userClosed
        case preempted
    }

    enum Action: Equatable, Sendable {
        case confirm
        case deny
        case undo
        case dismiss(reason: DismissReason)
    }

    enum FeedbackState: Equatable, Sendable {
        case active
        case confirmed(label: String)
        case undone(label: String)

        var isActive: Bool {
            if case .active = self { return true }
            return false
        }
    }

    static let defaultDuration: TimeInterval = 5.0
    static let feedbackDisplayDuration: TimeInterval = 0.9

    let id: UUID
    let kind: Kind
    let duration: TimeInterval
    let createdAt: Date
    var feedback: FeedbackState

    init(
        id: UUID = UUID(),
        kind: Kind,
        duration: TimeInterval = WordLearningPrompt.defaultDuration,
        createdAt: Date = Date(),
        feedback: FeedbackState = .active
    ) {
        self.id = id
        self.kind = kind
        self.duration = max(0, duration)
        self.createdAt = createdAt
        self.feedback = feedback
    }

    var isSuggestion: Bool {
        if case .confirmSuggestion = kind { return true }
        return false
    }

    var title: String {
        switch kind {
        case .confirmSuggestion(let pair):
            return "Learn “\(pair.written)”?"
        case .autoLearned(let pairs):
            guard let first = pairs.first else { return "Learned word" }
            return pairs.count == 1
                ? "Learned “\(first.written)”"
                : "Learned \(pairs.count) words"
        }
    }

    var singlePair: WordLearningPair? {
        switch kind {
        case .confirmSuggestion(let pair):
            return pair
        case .autoLearned(let pairs):
            guard pairs.count == 1 else { return nil }
            let first = pairs[0]
            return first.normalizedSpokenKey.isEmpty ? nil : first
        }
    }

    var detailText: String? {
        if let pair = singlePair {
            return "\(pair.spoken) → \(pair.written)"
        }
        if case .autoLearned(let pairs) = kind, pairs.count > 1 {
            return pairs.map { "“\($0.written)”" }.joined(separator: ", ")
        }
        return "Applied automatically"
    }

    var spokenKeys: [String] {
        switch kind {
        case .confirmSuggestion(let pair):
            let key = pair.normalizedSpokenKey
            return key.isEmpty ? [] : [key]
        case .autoLearned(let pairs):
            return pairs.map(\.normalizedSpokenKey).filter { !$0.isEmpty }
        }
    }

    var accessibilityAnnouncement: String {
        switch kind {
        case .confirmSuggestion(let pair):
            return "Learn \(pair.written)? Corrected from \(pair.spoken)."
        case .autoLearned(let pairs):
            if pairs.count == 1, let first = pairs.first {
                return "Learned \(first.written). Now applied automatically."
            }
            let list = pairs.map(\.written).joined(separator: ", ")
            return "Learned \(pairs.count) words: \(list)."
        }
    }
}

/// Hover-pausable countdown supporting the 5-second auto-dismiss progress bar.
struct WordLearningCountdown: Equatable, Sendable {
    static let resumeGraceFloor: TimeInterval = 1.2

    let totalDuration: TimeInterval
    private(set) var remainingAtAnchor: TimeInterval
    private(set) var anchorDate: Date
    private(set) var isPaused: Bool

    init(duration: TimeInterval, now: Date = Date()) {
        let clamped = max(0, duration)
        self.totalDuration = clamped
        self.remainingAtAnchor = clamped
        self.anchorDate = now
        self.isPaused = false
    }

    func remaining(at now: Date) -> TimeInterval {
        if isPaused {
            return max(0, remainingAtAnchor)
        }
        let elapsed = max(0, now.timeIntervalSince(anchorDate))
        return max(0, remainingAtAnchor - elapsed)
    }

    func progress(at now: Date) -> Double {
        guard totalDuration > 0 else { return 0 }
        return min(max(remaining(at: now) / totalDuration, 0), 1)
    }

    mutating func pause(at now: Date) {
        guard !isPaused else { return }
        remainingAtAnchor = remaining(at: now)
        anchorDate = now
        isPaused = true
    }

    mutating func resume(at now: Date) {
        guard isPaused else { return }
        remainingAtAnchor = min(totalDuration, max(remainingAtAnchor, Self.resumeGraceFloor))
        anchorDate = now
        isPaused = false
    }
}

/// Which surface renders an active learning prompt based on the user's chosen
/// dictation indicator.
enum LearningPromptSurface: Equatable, Sendable {
    case notch
    case bottomPill
    case floating(anchorStyle: DictationIndicatorStyle)

    var analyticsName: String {
        switch self {
        case .notch:
            return "notch"
        case .bottomPill:
            return "bottomPill"
        case .floating(let anchorStyle):
            return "floating:\(anchorStyle.rawValue)"
        }
    }
}

enum LearningPromptSurfaceRouter {
    static func resolve(style: DictationIndicatorStyle, notchHidden: Bool) -> LearningPromptSurface {
        switch style {
        case .notch:
            return notchHidden ? .floating(anchorStyle: .notch) : .notch
        case .bottomPill:
            return .bottomPill
        case .glassOrb, .caretDot, .bezelSlit, .menuBarGlyph, .leftMarginSliver, .cornerChamfer, .windowCornerPip:
            return .floating(anchorStyle: style)
        }
    }
}

/// Queues pending learning prompts while dictation/overlay UI is busy, batches
/// auto-learned notices, and enforces suggestion cooldowns only when presented.
struct WordLearningPromptQueue: Equatable, Sendable {
    static let maximumPendingItems = 4
    static let maximumAutoLearnedBatchSize = 5
    static let maximumPendingAge: TimeInterval = 60
    static let suggestionPairCooldown: TimeInterval = 60 * 60 * 24
    static let suggestionBurstSpacing: TimeInterval = 20

    private(set) var pending: [WordLearningPrompt] = []
    private(set) var lastSuggestionShownAtBySpoken: [String: Date] = [:]
    private(set) var lastAnySuggestionShownAt: Date?

    func canPromptSuggestion(spoken: String, now: Date = Date()) -> Bool {
        let spokenKey = spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !spokenKey.isEmpty else { return false }
        if let lastAny = lastAnySuggestionShownAt,
           now.timeIntervalSince(lastAny) < Self.suggestionBurstSpacing {
            return false
        }
        return !isPairOnCooldown(spokenKey: spokenKey, now: now)
    }

    mutating func markSuggestionPresented(spoken: String, now: Date = Date()) {
        let spokenKey = spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !spokenKey.isEmpty else { return }
        lastSuggestionShownAtBySpoken[spokenKey] = now
        lastAnySuggestionShownAt = now
    }

    @discardableResult
    mutating func enqueueSuggestion(
        spoken: String,
        written: String,
        activePrompt: WordLearningPrompt? = nil,
        duration: TimeInterval = WordLearningPrompt.defaultDuration,
        now: Date = Date()
    ) -> Bool {
        pruneExpired(now: now)

        let trimmedSpoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWritten = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSpoken.isEmpty,
              !trimmedWritten.isEmpty,
              trimmedSpoken != trimmedWritten else {
            return false
        }

        let pair = WordLearningPair(spoken: trimmedSpoken, written: trimmedWritten)
        let spokenKey = pair.normalizedSpokenKey
        guard !isPairOnCooldown(spokenKey: spokenKey, now: now) else { return false }
        guard !containsSpokenKey(spokenKey, in: activePrompt),
              !pending.contains(where: { containsSpokenKey(spokenKey, in: $0) }) else {
            return false
        }
        guard pending.count < Self.maximumPendingItems else { return false }

        pending.append(WordLearningPrompt(
            kind: .confirmSuggestion(pair: pair),
            duration: duration,
            createdAt: now
        ))
        return true
    }

    @discardableResult
    mutating func enqueueAutoLearned(
        spoken: String?,
        written: String,
        activePrompt: WordLearningPrompt? = nil,
        duration: TimeInterval = WordLearningPrompt.defaultDuration,
        now: Date = Date()
    ) -> Bool {
        pruneExpired(now: now)

        let trimmedWritten = written.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSpoken = spoken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedWritten.isEmpty else { return false }

        let pair = WordLearningPair(spoken: trimmedSpoken, written: trimmedWritten)
        let writtenKey = pair.normalizedWrittenKey
        guard !containsWrittenKey(writtenKey, in: activePrompt),
              !pending.contains(where: { containsWrittenKey(writtenKey, in: $0) }) else {
            return false
        }

        if let batchIndex = pending.firstIndex(where: { prompt in
            if case .autoLearned(let pairs) = prompt.kind {
                return pairs.count < Self.maximumAutoLearnedBatchSize
            }
            return false
        }), case .autoLearned(var pairs) = pending[batchIndex].kind {
            pairs.append(pair)
            pending[batchIndex] = WordLearningPrompt(
                id: pending[batchIndex].id,
                kind: .autoLearned(pairs: pairs),
                duration: pending[batchIndex].duration,
                createdAt: now
            )
            return true
        }

        guard pending.count < Self.maximumPendingItems else { return false }
        pending.append(WordLearningPrompt(
            kind: .autoLearned(pairs: [pair]),
            duration: duration,
            createdAt: now
        ))
        return true
    }

    mutating func dequeueNext(now: Date = Date()) -> WordLearningPrompt? {
        pruneExpired(now: now)

        var index = 0
        while index < pending.count {
            let candidate = pending[index]
            switch candidate.kind {
            case .autoLearned:
                pending.remove(at: index)
                return candidate
            case .confirmSuggestion(let pair):
                if isPairOnCooldown(spokenKey: pair.normalizedSpokenKey, now: now) {
                    pending.remove(at: index)
                    continue
                }
                if canPromptSuggestion(spoken: pair.spoken, now: now) {
                    pending.remove(at: index)
                    return candidate
                }
                // Keep queued until global burst spacing clears, while allowing
                // waiting auto-learned confirmations to surface first.
                index += 1
            }
        }
        return nil
    }

    func nextSuggestionRetryDelay(now: Date = Date()) -> TimeInterval? {
        guard pending.contains(where: \.isSuggestion),
              let lastAny = lastAnySuggestionShownAt else {
            return nil
        }
        let elapsed = now.timeIntervalSince(lastAny)
        guard elapsed < Self.suggestionBurstSpacing else { return nil }
        return max(0.05, Self.suggestionBurstSpacing - elapsed)
    }

    mutating func clear() {
        pending.removeAll()
        lastSuggestionShownAtBySpoken.removeAll()
        lastAnySuggestionShownAt = nil
    }

    private mutating func pruneExpired(now: Date) {
        pending.removeAll { item in
            now.timeIntervalSince(item.createdAt) > Self.maximumPendingAge
        }
    }

    private func isPairOnCooldown(spokenKey: String, now: Date) -> Bool {
        guard let lastPair = lastSuggestionShownAtBySpoken[spokenKey] else { return false }
        return now.timeIntervalSince(lastPair) < Self.suggestionPairCooldown
    }

    private func containsSpokenKey(_ spokenKey: String, in prompt: WordLearningPrompt?) -> Bool {
        guard let prompt, !spokenKey.isEmpty else { return false }
        return prompt.spokenKeys.contains(spokenKey)
    }

    private func containsWrittenKey(_ writtenKey: String, in prompt: WordLearningPrompt?) -> Bool {
        guard let prompt, !writtenKey.isEmpty else { return false }
        switch prompt.kind {
        case .confirmSuggestion(let pair):
            return pair.normalizedWrittenKey == writtenKey
        case .autoLearned(let pairs):
            return pairs.contains { $0.normalizedWrittenKey == writtenKey }
        }
    }
}
