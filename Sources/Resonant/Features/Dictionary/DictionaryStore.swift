import Foundation
import Observation
import SwiftData
import os

struct DictionaryCorrectionSnapshot: Sendable, Equatable {
    let spoken: String
    let written: String
    let regex: NSRegularExpression
    /// The entry only lowercases the word ("Vibe" → "vibe"). Applied everywhere
    /// except sentence starts, where the capital is grammar, not ASR style.
    let isCaseOnlyDowncase: Bool
    /// Normalized apostrophe group key when multiple active entries share the same
    /// apostrophe-normalized spoken form and must match in a single pass.
    let conflictGroupKey: String?

    init(
        spoken: String,
        written: String,
        regex: NSRegularExpression,
        isCaseOnlyDowncase: Bool = false,
        conflictGroupKey: String? = nil
    ) {
        self.spoken = spoken
        self.written = written
        self.regex = regex
        self.isCaseOnlyDowncase = isCaseOnlyDowncase
        self.conflictGroupKey = conflictGroupKey
    }

    static func == (lhs: DictionaryCorrectionSnapshot, rhs: DictionaryCorrectionSnapshot) -> Bool {
        lhs.spoken == rhs.spoken && lhs.written == rhs.written
    }
}

enum DictionaryCorrectionApplier {
    private struct ConflictingGroupMatch {
        let nsRange: NSRange
        let range: Range<String.Index>
        let replacement: String
    }

    static func apply(_ corrections: [DictionaryCorrectionSnapshot], to text: String) -> String {
        guard !corrections.isEmpty else { return text }

        var result = text
        var processedGroups: Set<String> = []
        for correction in corrections {
            if let groupKey = correction.conflictGroupKey {
                guard processedGroups.insert(groupKey).inserted else { continue }
                let group = corrections.filter { $0.conflictGroupKey == groupKey }
                result = applyConflictingGroup(group, to: result)
                continue
            }
            if correction.isCaseOnlyDowncase {
                result = applyDowncase(correction, to: result)
            } else {
                result = correction.regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: correction.written
                )
            }
        }
        return result
    }

    private static func applyConflictingGroup(
        _ group: [DictionaryCorrectionSnapshot],
        to text: String
    ) -> String {
        let fullRange = NSRange(text.startIndex..., in: text)
        var candidates: [ConflictingGroupMatch] = []
        for correction in group {
            let matches = correction.regex.matches(in: text, range: fullRange)
            for match in matches {
                guard let range = Range(match.range, in: text) else { continue }
                if correction.isCaseOnlyDowncase
                    && isSentenceInitial(position: range.lowerBound, in: text) {
                    continue
                }
                let replacement = correction.isCaseOnlyDowncase
                    ? correction.written
                    : correction.regex.replacementString(
                        for: match,
                        in: text,
                        offset: 0,
                        template: correction.written
                    )
                candidates.append(ConflictingGroupMatch(
                    nsRange: match.range,
                    range: range,
                    replacement: replacement
                ))
            }
        }
        guard !candidates.isEmpty else { return text }
        candidates.sort { lhs, rhs in
            if lhs.nsRange.location != rhs.nsRange.location {
                return lhs.nsRange.location < rhs.nsRange.location
            }
            return lhs.nsRange.length > rhs.nsRange.length
        }
        var selected: [ConflictingGroupMatch] = []
        var occupiedEnd = 0
        for candidate in candidates where candidate.nsRange.location >= occupiedEnd {
            selected.append(candidate)
            occupiedEnd = candidate.nsRange.location + candidate.nsRange.length
        }
        var result = text
        for candidate in selected.reversed() {
            result.replaceSubrange(candidate.range, with: candidate.replacement)
        }
        return result
    }

    private static func applyDowncase(
        _ correction: DictionaryCorrectionSnapshot,
        to text: String
    ) -> String {
        let matches = correction.regex.matches(
            in: text,
            range: NSRange(text.startIndex..., in: text)
        )
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            guard !isSentenceInitial(position: range.lowerBound, in: result) else { continue }
            result.replaceSubrange(range, with: correction.written)
        }
        return result
    }

    /// Scans backwards over whitespace and opening quotes/brackets; a match is
    /// sentence-initial when that scan hits the text start, terminal
    /// punctuation, or a line break.
    private static func isSentenceInitial(position: String.Index, in text: String) -> Bool {
        let skippable: Set<Character> = ["\"", "'", "\u{201C}", "\u{2018}", "(", "[", "*", "_"]
        var index = position
        while index > text.startIndex {
            index = text.index(before: index)
            let character = text[index]
            if character.isNewline || ".!?…:".contains(character) { return true }
            if character.isWhitespace || skippable.contains(character) { continue }
            return false
        }
        return true
    }
}

private struct DictionaryReconcileRank: Comparable, Sendable {
    let manualRank: Int
    let timestamp: Date
    let suppressedRank: Int
    let normalizedWritten: String
    let rawSpoken: String
    let rawWritten: String
    let idString: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        let lhsPrimary = (lhs.manualRank, lhs.timestamp, lhs.suppressedRank)
        let rhsPrimary = (rhs.manualRank, rhs.timestamp, rhs.suppressedRank)
        if lhsPrimary != rhsPrimary {
            return lhsPrimary < rhsPrimary
        }
        return (lhs.normalizedWritten, lhs.rawSpoken, lhs.rawWritten, lhs.idString)
            < (rhs.normalizedWritten, rhs.rawSpoken, rhs.rawWritten, rhs.idString)
    }
}

/// Stores user-provided word corrections and applies them during post-processing.
/// Supports both manually added entries (always applied) and auto-learned entries
/// (gated by correction count, ratio, and tier).
@MainActor
@Observable
final class DictionaryStore {
    typealias BoostDecisionDecayer = @MainActor (
        String,
        VocabularyBoostAuditSummary.FalseApplyReason
    ) async -> Int
    typealias BoostCorrelationRecorder = @MainActor (
        VocabularyBoostAudit.CorrectionSignals
    ) -> Void
    typealias WordSuppressionObserver = @MainActor (_ spoken: String, _ written: String) -> Void
    typealias VocabularyTermsObserver = @MainActor () -> Void
    /// Whether a trimmed written form is a proper noun. Called off the main
    /// thread when warming the cache, so it must not touch main-actor state.
    typealias ProperNounClassifier = @Sendable (_ written: String) -> Bool

    struct WorkspaceWord: Codable, Equatable, Sendable {
        let id: UUID
        let spoken: String
        let written: String
        let createdAt: Date
        let correctedCount: Int
        let seenUncorrectedCount: Int
        let isAutoLearned: Bool
        let isSuppressed: Bool
        let spokenIsRealWord: Bool
        let lastSeenAt: Date

        init(word: DictionaryWord) {
            id = word.id
            spoken = word.spoken
            written = word.written
            createdAt = word.createdAt
            correctedCount = word.correctedCount
            seenUncorrectedCount = word.seenUncorrectedCount
            isAutoLearned = word.isAutoLearned
            isSuppressed = word.isSuppressed
            spokenIsRealWord = word.spokenIsRealWord
            lastSeenAt = word.lastSeenAt
        }
    }

    struct WordSnapshot: Sendable {
        let id: UUID
        let spoken: String
        let written: String
        let createdAt: Date
        let correctedCount: Int
        let seenUncorrectedCount: Int
        let isAutoLearned: Bool
        let isSuppressed: Bool
        let spokenIsRealWord: Bool
        let lastSeenAt: Date
        let syncSourceDeviceID: String?

        init(word: DictionaryWord) {
            id = word.id
            spoken = word.spoken
            written = word.written
            createdAt = word.createdAt
            correctedCount = word.correctedCount
            seenUncorrectedCount = word.seenUncorrectedCount
            isAutoLearned = word.isAutoLearned
            isSuppressed = word.isSuppressed
            spokenIsRealWord = word.spokenIsRealWord
            lastSeenAt = word.lastSeenAt
            syncSourceDeviceID = word.syncSourceDeviceID
        }
    }

    private struct ShadowedDuplicateEntry {
        let id: UUID
        let rawKey: String
        let pairKey: String
    }

    private let log = Logger.resonant("DictionaryStore")

    var words: [String: DictionaryWord] = [:]
    private var shadowedDuplicates: [ShadowedDuplicateEntry] = []
    var dataStore: DataStore?
    var dirtyWordIDs: Set<UUID> = []
    var pendingDeletedWordIDs: Set<UUID> = []
    var hasPendingWorkspaceReplacement = false
    var nextWordMutationRevision: UInt64 = 1
    var wordMutationRevisions: [UUID: UInt64] = [:]
    var persistenceTasks: [UUID: Task<Void, Never>] = [:]
    var activePersistenceCount = 0
    var persistenceDrainWaiters: [CheckedContinuation<Void, Never>] = []
    var isWorkspaceWriteSuspended = false
    var isSuppressionStateUnverified = false
    /// Serial tail for read-modify-write mutations of persisted audit JSON.
    /// Independent ModelContexts could otherwise both count the same decision
    /// or overwrite each other's feedback flag.
    private var boostFeedbackTail: Task<Void, Never>?

    private let boostDecisionDecayer: BoostDecisionDecayer?
    private let boostCorrelationRecorder: BoostCorrelationRecorder
    @ObservationIgnored var onWordSuppressed: WordSuppressionObserver?
    @ObservationIgnored var onWordsDeleted: (([UUID]) throws -> Void)?
    @ObservationIgnored var onVocabularyTermsChanged: VocabularyTermsObserver?

    private var regexCache: [String: NSRegularExpression] = [:]
    private var sortedKeysCache: [String]?
    private var cachedCorrectionSnapshot: [DictionaryCorrectionSnapshot]?

    // MARK: - Thresholds

    /// Auto-learned proper-noun corrections apply after a single deliberate fix
    /// when the spoken form is not a known dictionary word.
    static let tier0Threshold = 1

    /// Auto-learned proper-noun corrections whose spoken form is a real word
    /// (e.g. "labs" → "Alabs", "Purcell" → "Vercel") require repeated evidence
    /// so a single typo or one-off name cannot hijack an everyday word.
    static let realWordProperNounThreshold = 2

    /// Auto-learned non-word corrections apply after this many observations.
    static let tier1Threshold = 2

    /// Auto-learned real-word corrections need a higher bar.
    static let tier2Threshold = 5

    /// Case-only downcase preferences ("Vibe" → "vibe") sit between: a style
    /// choice worth repeating evidence, but not the full real-word bar.
    static let caseDowncaseThreshold = 3

    /// Minimum correction ratio for auto-learned entries to be applied silently.
    static let minimumCorrectionRatio = 0.6

    /// Relaxed ratio guard for the non-word proper-noun fast path — still blocks
    /// learning a word the user has repeatedly left uncorrected.
    static let fastPathMinimumCorrectionRatio = 0.5

    /// Notification posted when an auto-learned word first crosses its apply threshold.
    static let didAutoLearnWordNotification = Notification.Name("resonant.dictionaryWordAutoLearned")

    /// Lazily-computed proper-noun-ness of written forms, keyed by written text.
    /// Not persisted on DictionaryWord, so recomputed per process from the written form.
    @ObservationIgnored private var properNounCache: [String: Bool] = [:]
    private let properNounClassifier: ProperNounClassifier
    /// Serial tail of off-main classification passes; see
    /// `warmProperNounClassifications()`.
    @ObservationIgnored private var properNounWarmUp: Task<Void, Never>?

    init(
        boostDecisionDecayer: BoostDecisionDecayer? = nil,
        boostCorrelationRecorder: @escaping BoostCorrelationRecorder = {
            VocabularyBoostCorrelationRecorder.record($0)
        },
        properNounClassifier: @escaping ProperNounClassifier = {
            CorrectionDiffEngine.isProperNoun(spoken: "", written: $0)
        }
    ) {
        self.boostDecisionDecayer = boostDecisionDecayer
        self.boostCorrelationRecorder = boostCorrelationRecorder
        self.properNounClassifier = properNounClassifier
    }

    func setup(store: DataStore) {
        performCheckedSetup(store: store)
    }

    func setupAsync(store: DataStore) async {
        await performCheckedSetupAsync(store: store)
    }

    nonisolated static func reconcileEntries<Entry>(
        _ items: [Entry],
        id: (Entry) -> UUID,
        spoken: (Entry) -> String,
        written: (Entry) -> String,
        isAutoLearned: (Entry) -> Bool,
        isSuppressed: (Entry) -> Bool,
        timestamp: (Entry) -> Date
    ) -> [String: Entry] {
        reconcileEntriesDetailed(
            items,
            id: id,
            spoken: spoken,
            written: written,
            isAutoLearned: isAutoLearned,
            isSuppressed: isSuppressed,
            timestamp: timestamp
        ).reconciled
    }

    private nonisolated static func reconcileEntriesDetailed<Entry>(
        _ items: [Entry],
        id: (Entry) -> UUID,
        spoken: (Entry) -> String,
        written: (Entry) -> String,
        isAutoLearned: (Entry) -> Bool,
        isSuppressed: (Entry) -> Bool,
        timestamp: (Entry) -> Date
    ) -> (reconciled: [String: Entry], dropped: [Entry]) {
        // Phase 1: Manual active rows veto any auto-learned duplicate of the same
        // apostrophe-normalized (spoken, written) pair, and any suppressed row vetoes
        // auto-learned active duplicates of that pair regardless of input order.
        let manualPairs = Set(
            items.compactMap { item -> String? in
                guard !isAutoLearned(item), !isSuppressed(item) else { return nil }
                return apostropheNormalizedPairKey(spoken: spoken(item), written: written(item))
            }
        )
        let suppressedPairs = Set(
            items.compactMap { item -> String? in
                guard isSuppressed(item) else { return nil }
                return apostropheNormalizedPairKey(spoken: spoken(item), written: written(item))
            }
        )
        var dropped: [Entry] = []
        let candidates: [Entry]
        if manualPairs.isEmpty && suppressedPairs.isEmpty {
            candidates = items
        } else {
            var filtered: [Entry] = []
            filtered.reserveCapacity(items.count)
            for item in items {
                guard isAutoLearned(item) else {
                    filtered.append(item)
                    continue
                }
                let pairKey = apostropheNormalizedPairKey(spoken: spoken(item), written: written(item))
                if manualPairs.contains(pairKey) || (!isSuppressed(item) && suppressedPairs.contains(pairKey)) {
                    dropped.append(item)
                } else {
                    filtered.append(item)
                }
            }
            candidates = filtered
        }

        // Phase 2: Select a unique winner per raw lowercased spoken key using a
        // strictly transitive total order (manual overrides auto-learned, then newer
        // timestamp, then suppressed, then normalized/raw forms and UUID tie-breaker).
        var reconciled: [String: (entry: Entry, rank: DictionaryReconcileRank)] = [:]
        for item in candidates {
            let rawSpoken = spoken(item)
            let rawWritten = written(item)
            let key = rawSpoken.lowercased()
            let rank = DictionaryReconcileRank(
                manualRank: isAutoLearned(item) ? 0 : 1,
                timestamp: timestamp(item),
                suppressedRank: isSuppressed(item) ? 1 : 0,
                normalizedWritten: apostropheNormalizedText(rawWritten),
                rawSpoken: rawSpoken,
                rawWritten: rawWritten,
                idString: id(item).uuidString
            )
            if let existing = reconciled[key] {
                if existing.rank < rank {
                    dropped.append(existing.entry)
                    reconciled[key] = (item, rank)
                } else {
                    dropped.append(item)
                }
            } else {
                reconciled[key] = (item, rank)
            }
        }
        return (reconciled.mapValues(\.entry), dropped)
    }

    func applySetupSnapshots(_ snapshots: [WordSnapshot], store: DataStore) {
        dataStore = store
        let result = Self.reconcileEntriesDetailed(
            snapshots.map(Self.makeWord(from:)),
            id: \.id,
            spoken: \.spoken,
            written: \.written,
            isAutoLearned: \.isAutoLearned,
            isSuppressed: \.isSuppressed,
            timestamp: { max($0.lastSeenAt, $0.createdAt) }
        )
        words = result.reconciled
        let winningIDs = Set(result.reconciled.values.map(\.id))
        shadowedDuplicates = result.dropped.compactMap { entry in
            guard !winningIDs.contains(entry.id) else { return nil }
            return ShadowedDuplicateEntry(
                id: entry.id,
                rawKey: entry.spoken.lowercased(),
                pairKey: Self.apostropheNormalizedPairKey(spoken: entry.spoken, written: entry.written)
            )
        }
        dirtyWordIDs.removeAll()
        pendingDeletedWordIDs.removeAll()
        hasPendingWorkspaceReplacement = false
        nextWordMutationRevision &+= 1
        wordMutationRevisions.removeAll()
        invalidateCaches()
        warmProperNounClassifications()
    }

    // MARK: - Apply corrections

    func applyCorrections(to text: String) -> String {
        guard !words.isEmpty else { return text }

        return DictionaryCorrectionApplier.apply(correctionSnapshot(), to: text)
    }

    func correctionSnapshot() -> [DictionaryCorrectionSnapshot] {
        if let cached = cachedCorrectionSnapshot {
            return cached
        }
        let applicableKeys = sortedKeys().filter { spoken in
            guard let entry = words[spoken] else { return false }
            return shouldApply(entry)
        }
        var apostropheVariantCounts: [String: Int] = [:]
        for spoken in applicableKeys {
            let normalized = Self.apostropheNormalizedKey(spoken)
            guard normalized.contains("'") else { continue }
            apostropheVariantCounts[normalized, default: 0] += 1
        }
        let snapshot: [DictionaryCorrectionSnapshot] = applicableKeys.compactMap { spoken in
            guard let entry = words[spoken] else { return nil }
            let normalized = Self.apostropheNormalizedKey(spoken)
            let hasApostrophe = normalized.contains("'")
            let variantCount = apostropheVariantCounts[normalized] ?? 0
            let matchEquivalent = hasApostrophe && variantCount == 1
            guard let regex = regex(for: spoken, matchEquivalentApostrophes: matchEquivalent) else {
                return nil
            }
            return DictionaryCorrectionSnapshot(
                spoken: spoken,
                written: entry.written,
                regex: regex,
                isCaseOnlyDowncase: Self.isCaseDowncaseEntry(entry),
                conflictGroupKey: (hasApostrophe && variantCount > 1) ? normalized : nil
            )
        }
        cachedCorrectionSnapshot = snapshot
        return snapshot
    }

    /// A pair that only lowercases the word ("Vibe" → "vibe").
    private static func isCaseDowncaseEntry(_ entry: DictionaryWord) -> Bool {
        entry.written == entry.written.lowercased()
            && entry.spoken.lowercased() == entry.written.lowercased()
            && entry.spoken != entry.written
    }

    /// Determines whether an entry should be applied during post-processing.
    private func shouldApply(_ entry: DictionaryWord) -> Bool {
        if entry.isSuppressed { return false }
        if entry.isAutoLearned,
           Self.apostropheNormalizedKey(entry.spoken).contains("'"),
           hasSuppressedMapping(spoken: entry.spoken, written: entry.written) {
            return false
        }
        if !entry.isAutoLearned { return true }

        if Self.isCaseDowncaseEntry(entry) {
            return Self.meetsEvidence(
                entry,
                threshold: Self.caseDowncaseThreshold,
                minimumRatio: Self.minimumCorrectionRatio
            )
        }

        // The proper-noun fast path only relaxes the standard bar, so its
        // spell-checked classification decides nothing outside the band
        // between the two bars. Asking only there keeps most passes off
        // NSSpellChecker (APPLE-IOS-QP).
        if Self.meetsStandardEvidence(entry) { return true }
        let fastPathThreshold = entry.spokenIsRealWord
            ? Self.realWordProperNounThreshold
            : Self.tier0Threshold
        let fastPathRatio = entry.spokenIsRealWord
            ? Self.minimumCorrectionRatio
            : Self.fastPathMinimumCorrectionRatio
        guard Self.meetsEvidence(
            entry,
            threshold: fastPathThreshold,
            minimumRatio: fastPathRatio
        ) else { return false }
        return isProperNounWritten(entry.written)
    }

    /// The bar an auto-learned pair clears without the proper-noun fast path:
    /// tier 1 for a non-word spoken form, tier 2 for a real word. It implies
    /// the corresponding proper-noun fast-path bar for both shapes, because
    /// `tier0Threshold <= tier1Threshold`, `realWordProperNounThreshold <= tier2Threshold`,
    /// and `fastPathMinimumCorrectionRatio <= minimumCorrectionRatio`.
    private static func meetsStandardEvidence(_ entry: DictionaryWord) -> Bool {
        meetsEvidence(
            entry,
            threshold: entry.spokenIsRealWord ? tier2Threshold : tier1Threshold,
            minimumRatio: minimumCorrectionRatio
        )
    }

    /// The count-and-ratio test every tier shares: enough deliberate fixes, and
    /// not a form the user keeps leaving alone.
    private static func meetsEvidence(
        _ entry: DictionaryWord,
        threshold: Int,
        minimumRatio: Double
    ) -> Bool {
        guard entry.correctedCount >= threshold else { return false }
        let total = entry.correctedCount + entry.seenUncorrectedCount
        guard total > 0 else { return false }
        return Double(entry.correctedCount) / Double(total) >= minimumRatio
    }

    /// Whether an entry may additionally bias the *decode* — a strictly higher
    /// bar than applying it as post-processing text.
    ///
    /// The two consumers carry very different risk. A stored pair rewrites text
    /// only where the decode literally emitted `spoken`, so a bad pair stays
    /// inert until that exact token appears. Handing `written` to the CTC
    /// rescorer instead enters it into acoustic competition with every
    /// similar-sounding word of every future dictation — one bad admission
    /// ("Tees → Thijs") then overwrites unrelated real speech ("things").
    ///
    /// So the proper-noun fast path stays a text-layer affordance: one
    /// deliberate fix is enough to rewrite that exact token, while reaching the
    /// decode costs the standard evidence for the pair's shape — its relaxed
    /// ratio included, or a name the user half-accepts would still slip in.
    /// Case-only preferences never qualify: they carry no acoustic information.
    ///
    /// Equal to `shouldApply(entry)` plus the standard evidence, without
    /// asking `shouldApply`: the standard bar implies the fast path's, so the
    /// proper-noun classification can't change the answer. Every vocabulary
    /// change re-runs this per entry on the main thread, and the classification
    /// is a spell-server round trip; at launch that was one per learned word
    /// (APPLE-IOS-QP).
    private func shouldBoostAtDecode(_ entry: DictionaryWord) -> Bool {
        if entry.isSuppressed { return false }
        if entry.isAutoLearned,
           Self.apostropheNormalizedKey(entry.spoken).contains("'"),
           hasSuppressedMapping(spoken: entry.spoken, written: entry.written) {
            return false
        }
        guard entry.isAutoLearned else { return true }
        guard !Self.isCaseDowncaseEntry(entry) else { return false }
        return Self.meetsStandardEvidence(entry)
    }

    /// Cached proper-noun classification of a written form (fast-path eligibility).
    private func isProperNounWritten(_ written: String) -> Bool {
        let trimmed = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let cached = properNounCache[trimmed] { return cached }
        let result = properNounClassifier(trimmed)
        properNounCache[trimmed] = result
        return result
    }

    /// Classifies the written forms the fast path may ask about off the main
    /// thread, so the first dictation after launch or a sync reads a warm
    /// cache instead of making a synchronous spell-server round trip per
    /// learned word (APPLE-IOS-QP). Passes run one after another, so a later
    /// pass skips what an earlier one classified. Results are what the lazy
    /// path would compute, and never replace an answer cached meanwhile.
    private func warmProperNounClassifications() {
        let predecessor = properNounWarmUp
        properNounWarmUp = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            let pending = self.unclassifiedWrittenForms()
            guard !pending.isEmpty else { return }
            let classify = self.properNounClassifier
            let results = await Task.detached(priority: .utility) {
                pending.map { (written: $0, isProperNoun: classify($0)) }
            }.value
            for result in results where self.properNounCache[result.written] == nil {
                self.properNounCache[result.written] = result.isProperNoun
            }
        }
    }

    /// Trimmed written forms of entries whose eligibility can still depend on
    /// the proper-noun classification, minus those already classified.
    private func unclassifiedWrittenForms() -> Set<String> {
        Set(words.values.compactMap { entry -> String? in
            guard entry.isAutoLearned,
                  !entry.isSuppressed,
                  !Self.isCaseDowncaseEntry(entry) else { return nil }
            let written = entry.written.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !written.isEmpty, properNounCache[written] == nil else { return nil }
            return written
        })
    }

    func waitForProperNounWarmUpForTesting() async {
        await properNounWarmUp?.value
    }

    // MARK: - Auto-learn

    /// Records an auto-learned correction from user editing behavior.
    private static let autoLearnTrimSet: CharacterSet = .whitespacesAndNewlines.union(.punctuationCharacters)

    nonisolated static func apostropheNormalizedText(_ text: String) -> String {
        EditExemplarSemanticGuard.normalizeApostrophesForMatching(
            text.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    nonisolated static func apostropheNormalizedKey(_ text: String) -> String {
        apostropheNormalizedText(text).lowercased()
    }

    private nonisolated static func apostropheNormalizedPairKey(spoken: String, written: String) -> String {
        "\(apostropheNormalizedKey(spoken))\u{1F}\(apostropheNormalizedText(written))"
    }

    private static func deterministicVariant(
        _ entries: [DictionaryWord],
        preferSuppressed: Bool = false
    ) -> DictionaryWord? {
        entries.max { lhs, rhs in
            if preferSuppressed, lhs.isSuppressed != rhs.isSuppressed {
                return !lhs.isSuppressed && rhs.isSuppressed
            }
            let lhsTime = max(lhs.lastSeenAt, lhs.createdAt)
            let rhsTime = max(rhs.lastSeenAt, rhs.createdAt)
            if lhsTime != rhsTime {
                return lhsTime < rhsTime
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func isSameCorrectionDirection(
        entryWritten: String,
        spokenNormalizedKey: String,
        normalizedWrittenText: String,
        normalizedWrittenKey: String
    ) -> Bool {
        let existingWrittenText = apostropheNormalizedText(entryWritten)
        let existingWrittenKey = existingWrittenText.lowercased()
        return normalizedWrittenKey == spokenNormalizedKey
            ? existingWrittenText == normalizedWrittenText
            : existingWrittenKey == normalizedWrittenKey
    }

    private func entriesMatchingSpoken(_ spoken: String) -> [DictionaryWord] {
        let trimmed = spoken.trimmingCharacters(in: Self.autoLearnTrimSet)
        guard !trimmed.isEmpty else { return [] }
        let rawKey = trimmed.lowercased()
        let normalizedKey = Self.apostropheNormalizedKey(trimmed)
        guard normalizedKey.contains("'") else {
            return words[rawKey].map { [$0] } ?? []
        }
        return words.values.filter { Self.apostropheNormalizedKey($0.spoken) == normalizedKey }
    }

    private func existingManualEntryMatchingSpoken(_ spoken: String) -> DictionaryWord? {
        entriesMatchingSpoken(spoken).first { !$0.isAutoLearned }
    }

    private func autoLearnTargetEntry(
        rawKey: String,
        normalizedKey: String,
        normalizedWrittenText: String,
        normalizedWrittenKey: String
    ) -> DictionaryWord? {
        let exact = words[rawKey]
        if let exact {
            guard exact.isAutoLearned else { return nil }
            if !exact.isSuppressed
                || Self.isSameCorrectionDirection(
                    entryWritten: exact.written,
                    spokenNormalizedKey: normalizedKey,
                    normalizedWrittenText: normalizedWrittenText,
                    normalizedWrittenKey: normalizedWrittenKey
                ) {
                return exact
            }
        }
        guard normalizedKey.contains("'") else { return exact }
        let autoVariants = words.values.filter {
            $0.isAutoLearned
                && $0.id != exact?.id
                && Self.apostropheNormalizedKey($0.spoken) == normalizedKey
        }
        let sameDirectionMatches = autoVariants.filter {
            Self.isSameCorrectionDirection(
                entryWritten: $0.written,
                spokenNormalizedKey: normalizedKey,
                normalizedWrittenText: normalizedWrittenText,
                normalizedWrittenKey: normalizedWrittenKey
            )
        }
        if let sameDirection = Self.deterministicVariant(sameDirectionMatches, preferSuppressed: true) {
            return sameDirection
        }
        return Self.deterministicVariant(autoVariants.filter { !$0.isSuppressed }) ?? exact
    }

    @discardableResult func recordAutoCorrection(
        spoken: String,
        written: String,
        spokenIsRealWord: Bool,
        writtenIsProperNoun: Bool = false
    ) -> Bool {
        guard !isAutoLearningBlocked else { return false }
        let trimmedSpoken = spoken.trimmingCharacters(in: Self.autoLearnTrimSet)
        let trimmedWritten = written.trimmingCharacters(in: Self.autoLearnTrimSet)
        guard !trimmedSpoken.isEmpty, !trimmedWritten.isEmpty else { return false }
        guard trimmedSpoken != trimmedWritten else { return false }
        if hasSuppressedMapping(spoken: trimmedSpoken, written: trimmedWritten) {
            return false
        }
        if existingManualEntryMatchingSpoken(trimmedSpoken) != nil {
            return false
        }

        let key = trimmedSpoken.lowercased()
        let normalizedKey = Self.apostropheNormalizedKey(trimmedSpoken)
        let normalizedWrittenText = Self.apostropheNormalizedText(trimmedWritten)
        let normalizedWrittenKey = normalizedWrittenText.lowercased()

        // Seed the fast-path cache from the caller's classification so eligibility
        // matches the diff engine's decision even for edge-case spellchecker terms.
        if writtenIsProperNoun {
            properNounCache[trimmedWritten] = true
        }

        // Check if this reverses an existing correction. If we have
        // "libary → library" stored under words["libary"], and the user changes
        // "library" back to "libary", we receive spoken="library" written="libary".
        // The existing entry lives under words["libary"] (the writtenKey side).
        // Case-only pairs share one key and are handled below instead — without
        // this guard, re-recording "iphone → iPhone" would suppress itself.
        if normalizedWrittenKey != normalizedKey {
            let reversedEntries = entriesMatchingSpoken(trimmedWritten).filter {
                $0.isAutoLearned && Self.apostropheNormalizedKey($0.written) == normalizedKey
            }
            if !reversedEntries.isEmpty {
                for reversed in reversedEntries where !reversed.isSuppressed {
                    reversed.isSuppressed = true
                    reversed.lastSeenAt = Date()
                    reversed.syncSourceDeviceID = nil
                    markDirty(reversed)
                    notifyWordSuppressed(reversed)
                    log.info("Suppressed correction '\(reversed.spoken)' → '\(reversed.written)' (user reversed)")
                }
                return false
            }
        }

        if let existing = autoLearnTargetEntry(
            rawKey: key,
            normalizedKey: normalizedKey,
            normalizedWrittenText: normalizedWrittenText,
            normalizedWrittenKey: normalizedWrittenKey
        ) {
            let existingWrittenKey = Self.apostropheNormalizedKey(existing.written)
            // Same correction direction — increment. Case-only pairs must match
            // exactly: for them, a case-insensitive match is the *opposite*
            // direction ("thijs → Thijs" stored, "Thijs → thijs" received).
            let sameDirection = Self.isSameCorrectionDirection(
                entryWritten: existing.written,
                spokenNormalizedKey: normalizedKey,
                normalizedWrittenText: normalizedWrittenText,
                normalizedWrittenKey: normalizedWrittenKey
            )
            if sameDirection {
                let wasEligible = shouldApply(existing)
                existing.correctedCount += 1
                if existing.isAutoLearned && spokenIsRealWord {
                    existing.spokenIsRealWord = true
                }
                existing.lastSeenAt = Date()
                markDirty(existing)
                log.debug("Auto-correction '\(trimmedSpoken)' → '\(trimmedWritten)' count=\(existing.correctedCount)")
                return postAutoLearnedIfNewlyEligible(existing, wasEligible: wasEligible)
            }

            // Case flip of the same word — the user reversed a stored case
            // preference; suppress rather than flip-flop.
            if normalizedWrittenKey == normalizedKey,
               existing.isAutoLearned,
               existingWrittenKey == normalizedWrittenKey {
                existing.isSuppressed = true
                existing.lastSeenAt = Date()
                existing.syncSourceDeviceID = nil
                markDirty(existing)
                notifyWordSuppressed(existing)
                log.info("Suppressed case preference '\(existing.spoken)' → '\(existing.written)' (user reversed)")
                return false
            }

            // Different target — update the replacement.
            existing.written = trimmedWritten
            existing.correctedCount = 1
            existing.seenUncorrectedCount = 0
            existing.isSuppressed = false
            existing.spokenIsRealWord = spokenIsRealWord
            existing.lastSeenAt = Date()
            existing.syncSourceDeviceID = nil
            markDirty(existing)
            invalidateCaches()
            return postAutoLearnedIfNewlyEligible(existing, wasEligible: false)
        }

        // New auto-learned entry
        let word = DictionaryWord(
            spoken: trimmedSpoken,
            written: trimmedWritten,
            correctedCount: 1,
            isAutoLearned: true,
            spokenIsRealWord: spokenIsRealWord,
            lastSeenAt: Date()
        )
        words[key] = word
        markDirty(word)
        invalidateCaches()
        log.info("Auto-learned correction '\(trimmedSpoken)' → '\(trimmedWritten)' realWord=\(spokenIsRealWord)")
        return postAutoLearnedIfNewlyEligible(word, wasEligible: false)
    }

    /// Posts the auto-learned notification when an entry crosses its apply threshold
    /// on this call (was not eligible before, is now).
    @discardableResult
    private func postAutoLearnedIfNewlyEligible(_ entry: DictionaryWord, wasEligible: Bool) -> Bool {
        guard !wasEligible, shouldApply(entry) else { return false }
        NotificationCenter.default.post(
            name: Self.didAutoLearnWordNotification,
            object: nil,
            userInfo: ["spoken": entry.spoken, "written": entry.written]
        )
        return true
    }

    /// Increment the "seen but not corrected" counter for words the user left alone.
    /// Call `saveChanges()` separately after a batch of updates.
    func recordUncorrected(spoken: String) {
        guard !isAutoLearningBlocked else { return }
        let trimmed = spoken.trimmingCharacters(in: Self.autoLearnTrimSet)
        guard !trimmed.isEmpty else { return }
        let rawKey = trimmed.lowercased()
        let normalizedKey = Self.apostropheNormalizedKey(trimmed)
        let target: DictionaryWord?
        if let exact = words[rawKey], (!exact.isAutoLearned || !exact.isSuppressed) {
            target = exact
        } else if normalizedKey.contains("'") {
            target = Self.deterministicVariant(words.values.filter {
                $0.isAutoLearned
                    && !$0.isSuppressed
                    && Self.apostropheNormalizedKey($0.spoken) == normalizedKey
            })
        } else {
            target = nil
        }
        guard let existing = target,
              existing.isAutoLearned,
              !existing.isSuppressed else { return }
        // Seeing the corrected form on screen means the entry did its job —
        // that is confirmation, not counter-evidence. Matters most for
        // case-only entries, whose key equals their own written form.
        guard Self.apostropheNormalizedText(trimmed) != Self.apostropheNormalizedText(existing.written) else { return }
        existing.seenUncorrectedCount += 1
        existing.lastSeenAt = Date()
        markDirty(existing)
    }

    // MARK: - Learn suggestions

    /// Whether any entry (learning, applied, or suppressed) exists for this
    /// spoken form. Used to avoid prompting about pairs already being tracked.
    func hasEntry(spoken: String) -> Bool {
        !entriesMatchingSpoken(spoken).isEmpty
    }

    /// Confirms a learn suggestion only after dictionary persistence succeeds,
    /// rolling back in-memory state if the SwiftData write fails.
    @discardableResult
    func acceptSuggestionConfirmingPersistence(
        spoken: String,
        written: String,
        shouldContinue: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        guard !isAutoLearningBlocked else { return false }
        if let shouldContinue, !shouldContinue() { return false }
        let trimmedSpoken = spoken.trimmingCharacters(in: Self.autoLearnTrimSet)
        let trimmedWritten = written.trimmingCharacters(in: Self.autoLearnTrimSet)
        guard !trimmedSpoken.isEmpty,
              !trimmedWritten.isEmpty,
              trimmedSpoken != trimmedWritten,
              !hasEntry(spoken: trimmedSpoken) else {
            return false
        }
        await waitForScheduledAndActivePersistence()
        guard !isAutoLearningBlocked, !isWorkspaceWriteSuspended, !hasEntry(spoken: trimmedSpoken) else {
            return false
        }
        if let shouldContinue, !shouldContinue() { return false }

        let key = trimmedSpoken.lowercased()
        let word = DictionaryWord(spoken: trimmedSpoken, written: trimmedWritten)
        words[key] = word
        markDirty(word)
        let expectedRevision = wordMutationRevisions[word.id]
        invalidateCaches()
        if dataStore != nil {
            let saved = await saveChanges()
            let stillMatches = words[key]?.id == word.id
                && wordMutationRevisions[word.id] == expectedRevision
            if !saved || dirtyWordIDs.contains(word.id) || !stillMatches {
                if stillMatches {
                    words.removeValue(forKey: key)
                    dirtyWordIDs.remove(word.id)
                    bumpWordMutationRevision(for: word.id)
                    invalidateCaches()
                }
                return false
            }
        } else {
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
        log.info("Accepted learn suggestion '\(trimmedSpoken)' → '\(trimmedWritten)'")
        return true
    }

    /// The user declined a learn suggestion: record a suppressed auto-learned
    /// entry so the pair is neither applied nor offered again.
    func declineSuggestion(spoken: String, written: String) {
        guard !isAutoLearningBlocked else { return }
        let trimmedSpoken = spoken.trimmingCharacters(in: Self.autoLearnTrimSet)
        let trimmedWritten = written.trimmingCharacters(in: Self.autoLearnTrimSet)
        guard !trimmedSpoken.isEmpty, !trimmedWritten.isEmpty else { return }
        guard existingManualEntryMatchingSpoken(trimmedSpoken) == nil else { return }

        let key = trimmedSpoken.lowercased()
        let normalizedKey = Self.apostropheNormalizedKey(trimmedSpoken)
        let normalizedWritten = Self.apostropheNormalizedText(trimmedWritten)
        func findMatchingApostropheVariant() -> DictionaryWord? {
            guard normalizedKey.contains("'") else { return nil }
            return Self.deterministicVariant(
                self.words.values.filter {
                    $0.isAutoLearned
                        && Self.apostropheNormalizedKey($0.spoken) == normalizedKey
                        && Self.apostropheNormalizedText($0.written) == normalizedWritten
                },
                preferSuppressed: true
            )
        }
        let existingTarget: DictionaryWord?
        if let exact = words[key] {
            if Self.apostropheNormalizedText(exact.written) == normalizedWritten {
                existingTarget = exact
            } else if let matchingVariant = findMatchingApostropheVariant() {
                existingTarget = matchingVariant
            } else {
                // Ignore stale declines when the exact spoken key now holds an active
                // or suppressed mapping for a different correction target.
                return
            }
        } else {
            existingTarget = findMatchingApostropheVariant()
        }

        var invalidatedWrittenForm: String?
        let suppressedEntry: DictionaryWord
        if let existing = existingTarget {
            guard existing.isAutoLearned else { return }
            invalidatedWrittenForm = existing.written
            existing.isSuppressed = true
            existing.lastSeenAt = Date()
            existing.syncSourceDeviceID = nil
            markDirty(existing)
            suppressedEntry = existing
        } else {
            let word = DictionaryWord(
                spoken: trimmedSpoken,
                written: trimmedWritten,
                isAutoLearned: true,
                isSuppressed: true,
                lastSeenAt: Date()
            )
            words[key] = word
            markDirty(word)
            invalidateCaches()
            suppressedEntry = word
        }
        log.info("Declined learn suggestion '\(trimmedSpoken)' → '\(trimmedWritten)'")
        notifyWordSuppressed(suppressedEntry)
        schedulePersistence { store in await store.saveChanges() }
        if let invalidatedWrittenForm {
            invalidateBoostTermIfNeeded(
                writtenForm: invalidatedWrittenForm,
                reason: .dictionarySuppressed
            )
        }
    }

    /// Flush in-memory changes (e.g. after a batch of `recordUncorrected` calls)
    /// and any pending duplicate/manual deletions in one SwiftData transaction,
    /// or replace all persisted rows when a workspace import is pending.
    @discardableResult
    func saveChanges() async -> Bool {
        await waitForActivePersistence()
        guard !isWorkspaceWriteSuspended else { return false }
        guard let dataStore else { return true }
        guard hasPendingWorkspaceReplacement || !dirtyWordIDs.isEmpty || !pendingDeletedWordIDs.isEmpty else {
            return true
        }
        beginPersistence()
        defer { endPersistence() }

        if hasPendingWorkspaceReplacement {
            let snapshots = words.values.map(WordSnapshot.init(word:))
            hasPendingWorkspaceReplacement = false
            dirtyWordIDs.removeAll()
            pendingDeletedWordIDs.removeAll()
            let saved = await dataStore.performBackgroundWrite { context in
                let snapshotIDs = Set(snapshots.map(\.id))
                let existingWords = try context.fetch(FetchDescriptor<DictionaryWord>())
                var existingByID: [UUID: DictionaryWord] = [:]
                existingByID.reserveCapacity(min(existingWords.count, snapshots.count))
                for existing in existingWords {
                    if snapshotIDs.contains(existing.id), existingByID[existing.id] == nil {
                        existingByID[existing.id] = existing
                    } else {
                        context.delete(existing)
                    }
                }
                for snapshot in snapshots {
                    if let existing = existingByID[snapshot.id] {
                        Self.apply(snapshot, to: existing)
                    } else {
                        context.insert(Self.makeWord(from: snapshot))
                    }
                }
                return true
            } ?? false

            if !saved {
                hasPendingWorkspaceReplacement = true
            } else {
                NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
            }
            return saved
        }

        let liveIDs = Set(words.values.map(\.id))
        let dirtyIDs = dirtyWordIDs
        let snapshots = words.values
            .filter { dirtyIDs.contains($0.id) }
            .map(WordSnapshot.init(word:))
        let idsToDelete = Array(pendingDeletedWordIDs.subtracting(liveIDs))
        dirtyWordIDs.removeAll()
        pendingDeletedWordIDs.removeAll()
        guard !snapshots.isEmpty || !idsToDelete.isEmpty else { return true }

        let saved = await dataStore.performBackgroundWrite { context in
            for wordID in idsToDelete {
                var descriptor = FetchDescriptor<DictionaryWord>(
                    predicate: #Predicate { $0.id == wordID }
                )
                descriptor.fetchLimit = 1
                if let persisted = try context.fetch(descriptor).first {
                    context.delete(persisted)
                }
            }
            for snapshot in snapshots {
                let wordID = snapshot.id
                var descriptor = FetchDescriptor<DictionaryWord>(
                    predicate: #Predicate { $0.id == wordID }
                )
                descriptor.fetchLimit = 1
                if let word = try context.fetch(descriptor).first {
                    Self.apply(snapshot, to: word)
                } else {
                    context.insert(Self.makeWord(from: snapshot))
                }
            }
            return true
        } ?? false

        if !saved {
            let currentLiveIDs = Set(words.values.map(\.id))
            dirtyWordIDs.formUnion(snapshots.map(\.id).filter { currentLiveIDs.contains($0) })
            pendingDeletedWordIDs.formUnion(idsToDelete.filter { !currentLiveIDs.contains($0) })
        } else {
            NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
        }
        return saved
    }

    // MARK: - Manual Add / Remove

    func add(spoken: String, written: String) {
        guard !isWorkspaceWriteSuspended else { return }
        let trimmedSpoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWritten = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSpoken.isEmpty, !trimmedWritten.isEmpty else { return }
        guard trimmedSpoken != trimmedWritten else { return }

        let key = trimmedSpoken.lowercased()
        let existing = words[key]
        let newPairKey = Self.apostropheNormalizedPairKey(spoken: trimmedSpoken, written: trimmedWritten)
        var pairKeys: Set<String> = [newPairKey]
        var invalidatedCandidates: [String] = []
        if let existing {
            pairKeys.insert(Self.apostropheNormalizedPairKey(spoken: existing.spoken, written: existing.written))
            invalidatedCandidates.append(existing.written)
        }
        let redundantEntries = words.filter { otherKey, other in
            otherKey != key
                && other.isAutoLearned
                && Self.apostropheNormalizedPairKey(spoken: other.spoken, written: other.written) == newPairKey
        }
        invalidatedCandidates.append(contentsOf: redundantEntries.map(\.value.written))

        guard removeShadowedAndRedundantEntries(
            rawKeys: [key],
            pairKeys: pairKeys,
            redundantKeys: Array(redundantEntries.keys),
            excluding: existing.map { [$0.id] } ?? []
        ) != nil else { return }

        if let existing {
            existing.spoken = trimmedSpoken
            existing.written = trimmedWritten
            existing.isAutoLearned = false
            existing.isSuppressed = false
            existing.lastSeenAt = Date()
            existing.syncSourceDeviceID = nil
            markDirty(existing)
            invalidateCaches()
        } else {
            let word = DictionaryWord(spoken: trimmedSpoken, written: trimmedWritten)
            words[key] = word
            markDirty(word)
            invalidateCaches()
        }
        schedulePersistence { store in await store.saveChanges() }
        invalidateReplacedBoostTerms(candidates: invalidatedCandidates, replacement: trimmedWritten)
        NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
    }

    /// Atomically edits a Settings pair in memory so a spoken-key rename is
    /// not misread as deletion before the replacement is visible. Changing the
    /// written form is genuine counter-evidence for the old boost term.
    func update(oldSpoken: String, spoken: String, written: String) {
        guard !isWorkspaceWriteSuspended else { return }
        let oldKey = oldSpoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedSpoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWritten = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldKey.isEmpty,
              !trimmedSpoken.isEmpty,
              !trimmedWritten.isEmpty,
              trimmedSpoken != trimmedWritten
        else { return }
        guard let existing = words[oldKey] else {
            add(spoken: trimmedSpoken, written: trimmedWritten)
            return
        }

        let newKey = trimmedSpoken.lowercased()
        let collision = (newKey != oldKey && words[newKey]?.id != existing.id) ? words[newKey] : nil
        let survivingID = collision?.id ?? existing.id
        let newPairKey = Self.apostropheNormalizedPairKey(spoken: trimmedSpoken, written: trimmedWritten)
        var pairKeys: Set<String> = [
            Self.apostropheNormalizedPairKey(spoken: existing.spoken, written: existing.written),
            newPairKey,
        ]
        if let collision {
            pairKeys.insert(Self.apostropheNormalizedPairKey(spoken: collision.spoken, written: collision.written))
        }
        let redundantEntries = words.filter { otherKey, other in
            otherKey != oldKey
                && otherKey != newKey
                && other.isAutoLearned
                && Self.apostropheNormalizedPairKey(spoken: other.spoken, written: other.written) == newPairKey
        }
        var invalidatedCandidates = [existing.written]
        if let collision {
            invalidatedCandidates.append(collision.written)
        }
        invalidatedCandidates.append(contentsOf: redundantEntries.map(\.value.written))

        guard removeShadowedAndRedundantEntries(
            rawKeys: [oldKey, newKey],
            pairKeys: pairKeys,
            extraRemovedIDs: collision != nil ? [existing.id] : [],
            redundantKeys: Array(redundantEntries.keys),
            excluding: [survivingID]
        ) != nil else { return }

        if let collision {
            words.removeValue(forKey: oldKey)
            collision.spoken = trimmedSpoken
            collision.written = trimmedWritten
            collision.isAutoLearned = false
            collision.isSuppressed = false
            collision.lastSeenAt = Date()
            collision.syncSourceDeviceID = nil
            markDirty(collision)
        } else {
            if newKey != oldKey {
                words.removeValue(forKey: oldKey)
                words[newKey] = existing
            }
            existing.spoken = trimmedSpoken
            existing.written = trimmedWritten
            existing.isAutoLearned = false
            existing.isSuppressed = false
            existing.lastSeenAt = Date()
            existing.syncSourceDeviceID = nil
            markDirty(existing)
        }

        invalidateCaches()
        schedulePersistence { store in await store.saveChanges() }
        invalidateReplacedBoostTerms(candidates: invalidatedCandidates, replacement: trimmedWritten)
        NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
    }

    func remove(spoken: String) {
        guard !isWorkspaceWriteSuspended else { return }
        let key = spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let word = words[key] {
            let wordPairKey = Self.apostropheNormalizedPairKey(spoken: word.spoken, written: word.written)
            let invalidatedWrittenForm = word.written
            guard removeShadowedAndRedundantEntries(
                rawKeys: [key],
                pairKeys: [wordPairKey],
                extraRemovedIDs: [word.id],
                redundantKeys: [key]
            ) != nil else { return }
            invalidateCaches()
            if dataStore != nil {
                schedulePersistence { store in await store.saveChanges() }
            }
            invalidateBoostTermIfNeeded(
                writtenForm: invalidatedWrittenForm,
                reason: .dictionaryRemoved
            )
        }
        NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
    }

    /// Suppress an auto-learned entry so it stops being applied.
    func suppress(spoken: String) {
        guard !isWorkspaceWriteSuspended else { return }
        let key = spoken.lowercased()
        guard let entry = words[key] else { return }
        let now = Date()
        var invalidatedWrittenForms = [entry.written]
        entry.isSuppressed = true
        entry.lastSeenAt = now
        entry.syncSourceDeviceID = nil
        markDirty(entry)
        notifyWordSuppressed(entry)

        let pairKey = Self.apostropheNormalizedPairKey(spoken: entry.spoken, written: entry.written)
        for (otherKey, other) in words where otherKey != key
            && other.isAutoLearned
            && !other.isSuppressed
            && Self.apostropheNormalizedPairKey(spoken: other.spoken, written: other.written) == pairKey {
            invalidatedWrittenForms.append(other.written)
            other.isSuppressed = true
            other.lastSeenAt = now
            other.syncSourceDeviceID = nil
            markDirty(other)
            notifyWordSuppressed(other)
        }

        schedulePersistence { store in await store.saveChanges() }
        invalidateReplacedBoostTerms(
            candidates: invalidatedWrittenForms,
            replacement: nil,
            reason: .dictionarySuppressed
        )
        NotificationCenter.default.post(name: .workspaceRoamingSettingsChanged, object: nil)
    }

    private func matchingShadowedDuplicateIDs(
        rawKeys: Set<String>,
        pairKeys: Set<String>
    ) -> [UUID] {
        let direct = shadowedDuplicates.filter {
            rawKeys.contains($0.rawKey) || pairKeys.contains($0.pairKey)
        }
        guard !direct.isEmpty else { return [] }
        let expandedPairKeys = pairKeys.union(direct.map(\.pairKey))
        return shadowedDuplicates.compactMap { duplicate in
            (rawKeys.contains(duplicate.rawKey) || expandedPairKeys.contains(duplicate.pairKey))
                ? duplicate.id
                : nil
        }
    }

    private func deduplicatedIDs(
        _ ids: [UUID],
        excluding excludedIDs: Set<UUID> = []
    ) -> [UUID] {
        var seen = excludedIDs
        return ids.filter { seen.insert($0).inserted }
    }

    private func removeShadowedAndRedundantEntries(
        rawKeys: Set<String>,
        pairKeys: Set<String>,
        extraRemovedIDs: [UUID] = [],
        redundantKeys: [String],
        excluding excludedIDs: Set<UUID> = []
    ) -> [UUID]? {
        let redundantIDs = redundantKeys.compactMap { words[$0]?.id }
        let removedIDs = deduplicatedIDs(
            extraRemovedIDs + redundantIDs + matchingShadowedDuplicateIDs(rawKeys: rawKeys, pairKeys: pairKeys),
            excluding: excludedIDs
        )
        if !removedIDs.isEmpty {
            do {
                try onWordsDeleted?(removedIDs)
            } catch {
                return nil
            }
            for redundantKey in redundantKeys {
                words.removeValue(forKey: redundantKey)
            }
            let removedIDSet = Set(removedIDs)
            shadowedDuplicates.removeAll { removedIDSet.contains($0.id) }
            dirtyWordIDs.subtract(removedIDSet)
            pendingDeletedWordIDs.formUnion(removedIDSet)
            for removedID in removedIDs {
                bumpWordMutationRevision(for: removedID)
            }
        }
        return removedIDs
    }

    private func invalidateReplacedBoostTerms(
        candidates: [String],
        replacement: String?,
        reason: VocabularyBoostAuditSummary.FalseApplyReason = .dictionaryReplaced
    ) {
        let replacementKey = replacement.map(VocabularyBoostAuditSummary.normalizedTermKey)
        let invalidatedByKey = candidates.reduce(
            into: [String: String]()
        ) { result, writtenForm in
            let key = VocabularyBoostAuditSummary.normalizedTermKey(writtenForm)
            guard !key.isEmpty, replacementKey != key else { return }
            result[key] = result[key] ?? writtenForm
        }
        for invalidatedWrittenForm in invalidatedByKey.values {
            invalidateBoostTermIfNeeded(
                writtenForm: invalidatedWrittenForm,
                reason: reason
            )
        }
    }

    var allWords: [DictionaryWord] {
        Array(words.values).sorted { $0.spoken.localizedCaseInsensitiveCompare($1.spoken) == .orderedAscending }
    }

    /// Unsorted dictionary entries for callers that do not require display
    /// ordering, avoiding main-actor ICU collation at launch (APPLE-IOS-14A).
    var unsortedWords: [DictionaryWord] {
        Array(words.values)
    }

    /// Whether the dictionary currently vetoes this exact case-only written
    /// form. Personalization consults this when creating a new word-casing
    /// preference, covering the suppress-first / learn-later ordering.
    func hasSuppressedCasingMapping(preferredValue: String) -> Bool {
        let preferred = preferredValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preferred.isEmpty else { return false }
        let normalized = preferred.lowercased()
        return words.values.contains { word in
            let spoken = word.spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let written = word.written.trimmingCharacters(in: .whitespacesAndNewlines)
            return word.isSuppressed
                && spoken != written
                && spoken.lowercased() == normalized
                && written == preferred
                && written.lowercased() == normalized
        }
    }

    /// Every active entry's written form. The word-boundary checks count
    /// these as words: a join or split that produces one is the user's own.
    func knownWrittenForms() -> [String] {
        allWords.filter { !$0.isSuppressed }.map(\.written)
    }

    /// Prompt-level bias for the cloud cleanup pass. A term here only nudges a
    /// model that can already see the whole transcript, so it keeps the same
    /// bar as post-processing replacement.
    func cloudDictionaryTerms(limit: Int = 50) -> [String] {
        dictionaryTerms(limit: limit, admits: shouldApply).map(\.text)
    }

    /// Active recognition-bias terms with enough provenance for the decode
    /// guard to distinguish user-curated entries from learned ones. The scan
    /// continues after `limit` so a later manual duplicate can upgrade an
    /// already-admitted auto-learned written form.
    func vocabularyBoostTerms(limit: Int = 50) -> [VocabularyBoostTerm] {
        dictionaryTerms(limit: limit, admits: shouldBoostAtDecode)
    }

    private func dictionaryTerms(
        limit: Int,
        admits: (DictionaryWord) -> Bool
    ) -> [VocabularyBoostTerm] {
        var indexByKey: [String: Int] = [:]
        var terms: [VocabularyBoostTerm] = []

        for entry in allWords {
            guard admits(entry) else { continue }
            let trimmed = entry.written.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard !trimmed.allSatisfy({ $0.isNumber || $0 == "." || $0 == "," }) else { continue }

            let key = trimmed.lowercased()
            let source: VocabularyBoostTermSource = entry.isAutoLearned ? .autoLearned : .manual
            if let index = indexByKey[key] {
                if source.privilegeRank > terms[index].source.privilegeRank {
                    terms[index] = VocabularyBoostTerm(text: terms[index].text, source: source)
                }
                continue
            }
            guard terms.count < limit else { continue }
            indexByKey[key] = terms.count
            terms.append(VocabularyBoostTerm(text: trimmed, source: source))
        }

        return terms
    }

    func workspaceSnapshot() -> [WorkspaceWord] {
        allWords.map(WorkspaceWord.init(word:))
    }

    /// Unsorted copy for off-main export sorting so ICU collation never blocks
    /// `@MainActor` (APPLE-IOS-14A / APPLE-IOS-14R).
    func unsortedWorkspaceSnapshot() -> [WorkspaceWord] {
        words.values.map(WorkspaceWord.init(word:))
    }

    func mergeWorkspaceWords(_ workspaceWords: [WorkspaceWord]) {
        guard !isWorkspaceWriteSuspended else { return }
        let remoteWords = Self.reconcileEntries(
            workspaceWords,
            id: \.id,
            spoken: \.spoken,
            written: \.written,
            isAutoLearned: \.isAutoLearned,
            isSuppressed: \.isSuppressed,
            timestamp: { max($0.lastSeenAt, $0.createdAt) }
        )
        let localWords = allWords.reduce(into: [String: WorkspaceWord]()) { result, word in
            result[word.spoken.lowercased()] = WorkspaceWord(word: word)
        }
        guard remoteWords.count != localWords.count || remoteWords.contains(where: { localWords[$0.key] != $0.value }) else {
            return
        }

        let newlySuppressed = remoteWords.compactMap { key, remote -> WorkspaceWord? in
            guard remote.isSuppressed else { return nil }
            if let local = localWords[key],
               local.isSuppressed,
               local.spoken == remote.spoken,
               local.written == remote.written {
                return nil
            }
            return remote
        }

        words = remoteWords.mapValues(Self.makeWord(from:))
        shadowedDuplicates.removeAll()
        dirtyWordIDs.removeAll()
        pendingDeletedWordIDs.removeAll()
        hasPendingWorkspaceReplacement = false
        nextWordMutationRevision &+= 1
        wordMutationRevisions.removeAll()
        invalidateCaches()
        warmProperNounClassifications()
        for word in newlySuppressed {
            onWordSuppressed?(word.spoken, word.written)
        }

        guard dataStore != nil else {
            hasPendingWorkspaceReplacement = false
            return
        }
        hasPendingWorkspaceReplacement = true
        schedulePersistence { store in
            await store.saveChanges()
        }
    }

    var canApplySyncedWords: Bool {
        !isWorkspaceWriteSuspended
            && !hasPendingWorkspaceReplacement
            && dirtyWordIDs.isEmpty
            && pendingDeletedWordIDs.isEmpty
            && persistenceTasks.isEmpty
            && activePersistenceCount == 0
    }

    /// Incoming rows replace the in-memory dictionary. Finish local edits first so reload
    /// cannot discard a pending correction or let an older background save overwrite the peer.
    func flushForSync() async throws {
        guard !isWorkspaceWriteSuspended else { throw CancellationError() }
        await waitForScheduledAndActivePersistence()
        try Task.checkCancellation()
        guard !isWorkspaceWriteSuspended else { throw CancellationError() }
        if hasPendingWorkspaceReplacement || !dirtyWordIDs.isEmpty || !pendingDeletedWordIDs.isEmpty {
            let saved = await saveChanges()
            if !saved || hasPendingWorkspaceReplacement || !dirtyWordIDs.isEmpty || !pendingDeletedWordIDs.isEmpty {
                throw LocalSyncPersistenceError.saveFailed("Local dictionary edits are pending.")
            }
        }
    }

    /// Suspends new mutations and joins every persistence task already
    /// admitted. This prevents an old correction from repopulating SwiftData
    /// after a workspace clear commits.
    func quiesceForWorkspaceClear() async {
        isWorkspaceWriteSuspended = true
        let tasks = Array(persistenceTasks.values)
        persistenceTasks.removeAll()
        tasks.forEach { $0.cancel() }
        for task in tasks {
            await task.value
        }
        boostFeedbackTail = nil
        await waitForActivePersistence()
    }

    func clearWorkspaceData() {
        words.removeAll()
        shadowedDuplicates.removeAll()
        dirtyWordIDs.removeAll()
        pendingDeletedWordIDs.removeAll()
        hasPendingWorkspaceReplacement = false
        nextWordMutationRevision &+= 1
        wordMutationRevisions.removeAll()
        boostFeedbackTail = nil
        invalidateCaches()
    }

    func resumeAfterWorkspaceClear() {
        isWorkspaceWriteSuspended = false
        if hasPendingWorkspaceReplacement || !dirtyWordIDs.isEmpty || !pendingDeletedWordIDs.isEmpty {
            schedulePersistence { store in await store.saveChanges() }
        }
    }

    private func schedulePersistence(
        _ operation: @escaping @MainActor (DictionaryStore) async -> Void
    ) {
        guard !isWorkspaceWriteSuspended else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.persistenceTasks.removeValue(forKey: id) }
            guard !Task.isCancelled, !self.isWorkspaceWriteSuspended else { return }
            await operation(self)
        }
        persistenceTasks[id] = task
    }

    /// Explicit dictionary removal/suppression is counter-evidence for recent
    /// matching applies even if the pair has since fallen below eligibility.
    /// Another active alias still supplying the written form prevents decay.
    func invalidateBoostTermIfNeeded(
        writtenForm: String,
        reason: VocabularyBoostAuditSummary.FalseApplyReason
    ) {
        guard !hasActiveWrittenForm(writtenForm) else { return }
        scheduleBoostFeedback(writtenForm: writtenForm, reason: reason)
    }

    private func hasActiveWrittenForm(_ writtenForm: String) -> Bool {
        let key = VocabularyBoostAuditSummary.normalizedTermKey(writtenForm)
        guard !key.isEmpty else { return false }
        return words.values.contains { entry in
            shouldApply(entry)
                && VocabularyBoostAuditSummary.normalizedTermKey(entry.written) == key
        }
    }

    func notifyWordSuppressed(_ word: DictionaryWord) {
        onWordSuppressed?(word.spoken, word.written)
    }

    private func scheduleBoostFeedback(
        writtenForm: String,
        reason: VocabularyBoostAuditSummary.FalseApplyReason
    ) {
        guard !isWorkspaceWriteSuspended else { return }
        let predecessor = boostFeedbackTail
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            defer { self.persistenceTasks.removeValue(forKey: id) }
            guard !Task.isCancelled, !self.isWorkspaceWriteSuspended else { return }

            let count: Int
            if let boostDecisionDecayer = self.boostDecisionDecayer {
                count = await boostDecisionDecayer(writtenForm, reason)
            } else if let dataStore = self.dataStore {
                count = await dataStore.flagRecentVocabularyBoostFalseApplies(
                    writtenForm: writtenForm,
                    reason: reason
                )
            } else {
                return
            }

            guard !Task.isCancelled, count > 0 else { return }
            self.boostCorrelationRecorder(VocabularyBoostAudit.CorrectionSignals(
                removedAppliedTermCount: count,
                insertedVetoedTermCount: 0
            ))
        }
        boostFeedbackTail = task
        persistenceTasks[id] = task
    }

    func waitForActivePersistence() async {
        while activePersistenceCount > 0 {
            await withCheckedContinuation { persistenceDrainWaiters.append($0) }
        }
    }

    func waitForScheduledAndActivePersistence() async {
        while !persistenceTasks.isEmpty || activePersistenceCount > 0 {
            for task in Array(persistenceTasks.values) {
                await task.value
            }
            await waitForActivePersistence()
        }
    }

    private func beginPersistence() {
        activePersistenceCount += 1
    }

    private func endPersistence() {
        activePersistenceCount = max(0, activePersistenceCount - 1)
        guard activePersistenceCount == 0 else { return }
        let waiters = persistenceDrainWaiters
        persistenceDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    // MARK: - Cache

    func invalidateCaches() {
        regexCache.removeAll()
        sortedKeysCache = nil
        cachedCorrectionSnapshot = nil
        onVocabularyTermsChanged?()
    }

    private func sortedKeys() -> [String] {
        if let cached = sortedKeysCache { return cached }
        let sorted = words.keys.sorted { $0.count > $1.count }
        sortedKeysCache = sorted
        return sorted
    }

    private static func regexPattern(for spoken: String, matchEquivalentApostrophes: Bool) -> String {
        guard matchEquivalentApostrophes else {
            return #"(?i)\b"# + NSRegularExpression.escapedPattern(for: spoken) + #"\b"#
        }
        let body = spoken
            .split(omittingEmptySubsequences: false) {
                $0 == "'" || $0 == "\u{2018}" || $0 == "\u{2019}"
            }
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: "['\u{2018}\u{2019}]")
        return #"(?i)\b"# + body + #"\b"#
    }

    private func regex(
        for spoken: String,
        matchEquivalentApostrophes: Bool = false
    ) -> NSRegularExpression? {
        let cacheKey = matchEquivalentApostrophes ? "eq\u{1F}\(spoken)" : spoken
        if let cached = regexCache[cacheKey] { return cached }
        let pattern = Self.regexPattern(
            for: spoken,
            matchEquivalentApostrophes: matchEquivalentApostrophes
        )
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCache[cacheKey] = regex
        return regex
    }

    func bumpWordMutationRevision(for wordID: UUID) {
        wordMutationRevisions[wordID] = nextWordMutationRevision
        nextWordMutationRevision &+= 1
    }

    func markDirty(_ word: DictionaryWord) {
        dirtyWordIDs.insert(word.id)
        bumpWordMutationRevision(for: word.id)
        cachedCorrectionSnapshot = nil
        // `DictionaryWord` is a reference type, so eligibility-changing field
        // mutations do not trigger the dictionary's own Observation registrar.
        // Notify the one AppState resolver after every accepted mutation; its
        // controller remains single-flight and cheap when eligibility is stable.
        onVocabularyTermsChanged?()
    }

    private nonisolated static func cloneWord(_ word: DictionaryWord) -> DictionaryWord {
        DictionaryWord(
            id: word.id,
            spoken: word.spoken,
            written: word.written,
            createdAt: word.createdAt,
            correctedCount: word.correctedCount,
            seenUncorrectedCount: word.seenUncorrectedCount,
            isAutoLearned: word.isAutoLearned,
            isSuppressed: word.isSuppressed,
            spokenIsRealWord: word.spokenIsRealWord,
            lastSeenAt: word.lastSeenAt
        )
    }

    private nonisolated static func apply(_ snapshot: WordSnapshot, to word: DictionaryWord) {
        word.spoken = snapshot.spoken
        word.written = snapshot.written
        word.createdAt = snapshot.createdAt
        word.correctedCount = snapshot.correctedCount
        word.seenUncorrectedCount = snapshot.seenUncorrectedCount
        word.isAutoLearned = snapshot.isAutoLearned
        word.isSuppressed = snapshot.isSuppressed
        word.spokenIsRealWord = snapshot.spokenIsRealWord
        word.lastSeenAt = snapshot.lastSeenAt
        word.syncSourceDeviceID = snapshot.syncSourceDeviceID
    }

    private nonisolated static func makeWord(from snapshot: WordSnapshot) -> DictionaryWord {
        DictionaryWord(
            id: snapshot.id,
            spoken: snapshot.spoken,
            written: snapshot.written,
            createdAt: snapshot.createdAt,
            correctedCount: snapshot.correctedCount,
            seenUncorrectedCount: snapshot.seenUncorrectedCount,
            isAutoLearned: snapshot.isAutoLearned,
            isSuppressed: snapshot.isSuppressed,
            spokenIsRealWord: snapshot.spokenIsRealWord,
            lastSeenAt: snapshot.lastSeenAt,
            syncSourceDeviceID: snapshot.syncSourceDeviceID
        )
    }

    private nonisolated static func makeWord(from snapshot: WorkspaceWord) -> DictionaryWord {
        DictionaryWord(
            id: snapshot.id,
            spoken: snapshot.spoken,
            written: snapshot.written,
            createdAt: snapshot.createdAt,
            correctedCount: snapshot.correctedCount,
            seenUncorrectedCount: snapshot.seenUncorrectedCount,
            isAutoLearned: snapshot.isAutoLearned,
            isSuppressed: snapshot.isSuppressed,
            spokenIsRealWord: snapshot.spokenIsRealWord,
            lastSeenAt: snapshot.lastSeenAt
        )
    }

    private nonisolated static func update(_ word: DictionaryWord, from snapshot: WorkspaceWord) {
        word.spoken = snapshot.spoken
        word.written = snapshot.written
        word.createdAt = snapshot.createdAt
        word.correctedCount = snapshot.correctedCount
        word.seenUncorrectedCount = snapshot.seenUncorrectedCount
        word.isAutoLearned = snapshot.isAutoLearned
        word.isSuppressed = snapshot.isSuppressed
        word.spokenIsRealWord = snapshot.spokenIsRealWord
        word.lastSeenAt = snapshot.lastSeenAt
    }
}
