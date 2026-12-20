import Accelerate
import CryptoKit
import Darwin
import Foundation

enum MeetingVoiceprintVaultError: LocalizedError {
    case corruptVault
    case secureFileWriteFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .corruptVault:
            return "Stored participant voiceprints file is damaged and was not overwritten."
        case .secureFileWriteFailed(let code):
            return "Could not write local voiceprint securely (errno \(code))."
        }
    }
}

/// Local-only persistence for 256-D WeSpeaker speaker voiceprints and recent
/// meeting cluster embeddings.
///
/// Stored solely under `<resonantRoot>/VoiceProfile/` with `0o700` directories,
/// `0o600` files created securely before write, and Time Machine exclusions.
/// All read-modify-write and clear operations serialize per root directory.
struct MeetingVoiceprintVault: Sendable {

    static let embeddingDimension = 256
    static let maxExemplarsPerSpeaker = 5
    static let maxContributionsPerSpeaker = 20
    static let defaultMinimumEnrollmentSpeechSeconds: Double = 3.0
    static let minimumUpdateCentroidSimilarity: Float = 0.55

    // Matching thresholds (256-D WeSpeaker L2-normalized cosine similarity).
    static let calendarAutoAssignThreshold: Float = 0.72
    static let calendarAutoAssignMargin: Float = 0.06
    static let calendarSuggestThreshold: Float = 0.62
    static let globalAutoAssignThreshold: Float = 0.80
    static let globalAutoAssignMargin: Float = 0.08
    static let globalSuggestThreshold: Float = 0.70

    private static let maxRetainedMeetingClusterFiles = 100
    private static let maxMeetingClusterAgeSeconds: TimeInterval = 30 * 24 * 60 * 60

    struct MeetingContribution: Codable, Sendable, Equatable {
        let meetingID: UUID
        let embedding: [Float]
        let speechSeconds: Double
        let recordedAt: Date
        var sourcePersonKey: String? = nil
        var sourceDisplayName: String? = nil
        var sourceEmail: String? = nil

        init(
            meetingID: UUID,
            embedding: [Float],
            speechSeconds: Double,
            recordedAt: Date,
            sourcePersonKey: String? = nil,
            sourceDisplayName: String? = nil,
            sourceEmail: String? = nil
        ) {
            self.meetingID = meetingID
            self.embedding = embedding
            self.speechSeconds = speechSeconds
            self.recordedAt = recordedAt
            self.sourcePersonKey = sourcePersonKey
            self.sourceDisplayName = sourceDisplayName
            self.sourceEmail = sourceEmail
        }
    }

    struct MergedVoiceprintSnapshot: Codable, Sendable, Equatable {
        let personKey: String
        var displayName: String
        var email: String?
        var centroid: [Float]
        var exemplars: [[Float]]
        var totalSpeechSeconds: Double
        var sampleCount: Int
        var lastUpdatedAt: Date
        var contributions: [MeetingContribution]?
    }

    struct SpeakerVoiceprint: Codable, Sendable, Equatable {
        let personKey: String
        var displayName: String
        var email: String?
        var centroid: [Float]
        var exemplars: [[Float]]
        var totalSpeechSeconds: Double
        var sampleCount: Int
        var lastUpdatedAt: Date
        var contributions: [MeetingContribution]?
        var aliasKeys: [String]? = nil
        var aliasEmails: [String]? = nil
        var mergedSources: [MergedVoiceprintSnapshot]? = nil

        init(
            personKey: String,
            displayName: String,
            email: String?,
            centroid: [Float],
            exemplars: [[Float]],
            totalSpeechSeconds: Double,
            sampleCount: Int,
            lastUpdatedAt: Date,
            contributions: [MeetingContribution]? = nil,
            aliasKeys: [String]? = nil,
            aliasEmails: [String]? = nil,
            mergedSources: [MergedVoiceprintSnapshot]? = nil
        ) {
            self.personKey = personKey
            self.displayName = displayName
            self.email = email
            self.centroid = centroid
            self.exemplars = exemplars
            self.totalSpeechSeconds = totalSpeechSeconds
            self.sampleCount = sampleCount
            self.lastUpdatedAt = lastUpdatedAt
            self.contributions = contributions
            self.aliasKeys = aliasKeys
            self.aliasEmails = aliasEmails
            self.mergedSources = mergedSources
        }

        var allPersonKeys: Set<String> {
            var keys = Set<String>()
            for raw in [personKey] {
                for variant in MeetingVoiceprintVault.personKeyVariants(for: raw) {
                    keys.insert(variant)
                }
            }
            if let primaryEmailNorm = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !primaryEmailNorm.isEmpty {
                keys.insert(primaryEmailNorm)
            }
            for raw in aliasKeys ?? [] {
                for variant in MeetingVoiceprintVault.personKeyVariants(for: raw) {
                    keys.insert(variant)
                }
            }
            for raw in aliasEmails ?? [] {
                let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !norm.isEmpty {
                    keys.insert(norm)
                }
            }
            return keys
        }

        var allEmails: [String] {
            var seen = Set<String>()
            var out: [String] = []
            if let primary = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !primary.isEmpty,
               seen.insert(primary).inserted {
                out.append(primary)
            }
            let sortedAliases = (aliasEmails ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
                .sorted()
            for alias in sortedAliases where seen.insert(alias).inserted {
                out.append(alias)
            }
            return out
        }

        func matches(keyOrEmail rawKey: String) -> Bool {
            let variants = MeetingVoiceprintVault.personKeyVariants(for: rawKey)
            guard !variants.isEmpty else { return false }
            let keys = allPersonKeys
            return variants.contains { keys.contains($0) }
        }

        func matches(candidate: CandidatePerson) -> Bool {
            let keys = allPersonKeys
            if MeetingVoiceprintVault.personKeyVariants(for: candidate.personKey).contains(where: { keys.contains($0) }) {
                return true
            }
            if let candidateEmail = candidate.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !candidateEmail.isEmpty,
               keys.contains(candidateEmail) {
                return true
            }
            return false
        }
    }

    struct VaultMergeUndoSnapshot: Codable, Sendable, Equatable {
        let mergedPrimaryKey: String
        let mergedSourceKeys: [String]
        let previousEntriesByKey: [String: SpeakerVoiceprint]
        var postMergeEntry: SpeakerVoiceprint? = nil
        var postMergeSecondaryEntries: [String: SpeakerVoiceprint]? = nil
        var clearGeneration: UInt64? = nil
        var rootPath: String? = nil
    }

    struct CanonicalEnrollmentTarget: Sendable, Equatable {
        let personKey: String
        let displayName: String?
        let email: String?
        let aliasKeys: [String]
        let aliasEmails: [String]
    }

    static func personKeyVariants(for rawKey: String) -> [String] {
        let norm = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { return [] }
        if norm.contains("@") && !norm.hasPrefix("name:") {
            return [norm]
        }
        let bare = norm.hasPrefix("name:")
            ? String(norm.dropFirst("name:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            : norm
        guard !bare.isEmpty else { return [] }
        return bare == norm ? [bare, "name:\(bare)"] : [bare, "name:\(bare)"]
    }

    struct CandidatePerson: Sendable, Equatable {
        let personKey: String
        let displayName: String
        let email: String?

        init(personKey: String? = nil, displayName: String, email: String? = nil) {
            let normalizedEmail = email?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .nilIfEmpty
            let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            self.displayName = cleanName.isEmpty ? (normalizedEmail ?? "Participant") : cleanName
            self.email = normalizedEmail
            if let explicitKey = personKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !explicitKey.isEmpty {
                self.personKey = explicitKey
            } else if let normalizedEmail {
                self.personKey = normalizedEmail
            } else {
                self.personKey = "name:\(self.displayName.lowercased())"
            }
        }
    }

    struct VoiceprintMatch: Sendable, Equatable {
        let candidate: CandidatePerson
        let similarity: Float
        let isAutoAssignable: Bool
    }

    struct MeetingClusterEmbedding: Codable, Sendable, Equatable {
        let storageKey: String
        let embedding: [Float]
        let cleanSpeechSeconds: Double
    }

    private struct VaultPayload: Codable {
        var version: Int = 1
        var voiceprints: [String: SpeakerVoiceprint]
    }

    private struct MeetingClustersPayload: Codable {
        var version: Int = 1
        var savedAt: Date
        var clusters: [MeetingClusterEmbedding]
    }

    private enum VaultReadState {
        case missing
        case valid(VaultPayload)
        case corrupt
    }

    private struct FileStatKey: Equatable, Sendable {
        let dev: dev_t
        let ino: UInt64
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        static func capture(path: String) -> FileStatKey? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return FileStatKey(
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                ctimeSec: st.st_ctimespec.tv_sec,
                ctimeNsec: st.st_ctimespec.tv_nsec
            )
        }
    }

    /// Process-wide serializer + monotonic clear generation tracker keyed by standardized vault path.
    private final class CoordinatorRegistry: @unchecked Sendable {
        final class RootCoordinator: @unchecked Sendable {
            private let lock = NSRecursiveLock()
            private var clearGeneration: UInt64 = 0
            private var mutationRevision: UInt64 = 0
            private var cachedSnapshot: (stat: FileStatKey, snapshot: VoiceprintSnapshot)?

            func withLock<T>(
                expectedClearGeneration: UInt64? = nil,
                _ body: (_ currentGeneration: UInt64) throws -> T
            ) rethrows -> (executed: Bool, value: T?) {
                lock.lock()
                defer { lock.unlock() }
                if let expectedClearGeneration, expectedClearGeneration != clearGeneration {
                    return (false, nil)
                }
                return (true, try body(clearGeneration))
            }

            func bumpClearGeneration() {
                lock.lock()
                clearGeneration &+= 1
                mutationRevision &+= 1
                cachedSnapshot = nil
                lock.unlock()
            }

            func bumpMutationRevision() {
                lock.lock()
                mutationRevision &+= 1
                cachedSnapshot = nil
                lock.unlock()
            }

            func cachedVoiceprintSnapshot(for statKey: FileStatKey) -> VoiceprintSnapshot? {
                guard let cachedSnapshot, cachedSnapshot.stat == statKey else { return nil }
                return cachedSnapshot.snapshot
            }

            func storeVoiceprintSnapshot(_ snapshot: VoiceprintSnapshot, for statKey: FileStatKey) {
                cachedSnapshot = (statKey, snapshot)
            }

            func clearVoiceprintSnapshotCache() {
                cachedSnapshot = nil
            }

            func currentGeneration() -> UInt64 {
                lock.lock()
                defer { lock.unlock() }
                return clearGeneration
            }

            func currentMutationRevision() -> UInt64 {
                lock.lock()
                defer { lock.unlock() }
                return mutationRevision
            }
        }

        static let shared = CoordinatorRegistry()
        private let registryLock = NSLock()
        private var coordinators: [String: RootCoordinator] = [:]

        func coordinator(for rootURL: URL) -> RootCoordinator {
            let key = rootURL.standardizedFileURL.path
            registryLock.lock()
            defer { registryLock.unlock() }
            if let existing = coordinators[key] {
                return existing
            }
            let created = RootCoordinator()
            coordinators[key] = created
            return created
        }
    }

    let rootURL: URL
    private let fileManager: FileManager

    init(
        rootURL: URL = MeetingVoiceprintVault.defaultRootURL(),
        fileManager: FileManager = .default
    ) {
        self.rootURL = rootURL
        self.fileManager = fileManager
    }

    private var coordinator: CoordinatorRegistry.RootCoordinator {
        CoordinatorRegistry.shared.coordinator(for: rootURL)
    }

    private var vaultURL: URL {
        rootURL.appendingPathComponent("speaker-voiceprints.json", isDirectory: false)
    }

    private var meetingClustersDirectoryURL: URL {
        rootURL.appendingPathComponent("meeting-clusters", isDirectory: true)
    }

    struct VaultStateFingerprint: Sendable, Equatable {
        let clearGeneration: UInt64
        let fileExists: Bool
        let contentDigestHex: String?
    }

    func currentClearGeneration() -> UInt64 {
        coordinator.currentGeneration()
    }

    func currentMutationRevision() -> UInt64 {
        coordinator.currentMutationRevision()
    }

    /// Captures a thread-safe fingerprint of both the in-process monotonic clear generation
    /// and the on-disk `speaker-voiceprints.json` file contents so workspace-clear abort
    /// recovery can detect ANY vault revocation or mutation that happened during quiescence.
    func stateFingerprint() -> VaultStateFingerprint {
        let (_, fingerprint) = coordinator.withLock { currentGen -> VaultStateFingerprint in
            do {
                let data = try Data(contentsOf: vaultURL)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return VaultStateFingerprint(
                    clearGeneration: currentGen,
                    fileExists: true,
                    contentDigestHex: digest
                )
            } catch where Self.isExplicitNoSuchFileError(error) {
                return VaultStateFingerprint(
                    clearGeneration: currentGen,
                    fileExists: false,
                    contentDigestHex: nil
                )
            } catch {
                // Any unreadable/permission state conservatively forces a refresh.
                return VaultStateFingerprint(
                    clearGeneration: currentGen,
                    fileExists: true,
                    contentDigestHex: "unreadable:\(UUID().uuidString)"
                )
            }
        }
        return fingerprint ?? VaultStateFingerprint(
            clearGeneration: currentClearGeneration(),
            fileExists: false,
            contentDigestHex: nil
        )
    }

    var voiceprintCount: Int {
        loadAllVoiceprints().count
    }

    var isVaultCorrupt: Bool {
        let (_, state) = coordinator.withLock { _ in
            readVaultPayloadState()
        }
        if case .some(.corrupt) = state {
            return true
        }
        return false
    }

    /// Point-in-time decoded & pre-indexed snapshot of the voiceprint vault.
    /// Load once per meeting-detail or speaker-fusion pass to avoid repeated
    /// file locks, disk reads, and JSON decodes.
    struct VoiceprintSnapshot: Sendable {
        let allVoiceprints: [SpeakerVoiceprint]
        private let sanitizedByKey: [String: SpeakerVoiceprint]
        private let sanitizedByAliasKey: [String: (order: Int, voiceprint: SpeakerVoiceprint)]
        private let uniqueByLowerName: [String: SpeakerVoiceprint]

        static let empty = VoiceprintSnapshot(voiceprints: [:])

        init(voiceprints: [String: SpeakerVoiceprint]) {
            self.allVoiceprints = voiceprints.values.sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            var byKey: [String: SpeakerVoiceprint] = [:]
            var byAlias: [String: (order: Int, voiceprint: SpeakerVoiceprint)] = [:]
            var byName: [String: SpeakerVoiceprint] = [:]
            var ambiguousNames: Set<String> = []

            for (order, entry) in voiceprints.sorted(by: { $0.key < $1.key }).enumerated() {
                guard let vp = MeetingVoiceprintVault.sanitizedVoiceprint(entry.value) else { continue }
                byKey[entry.key] = vp
                for aliasKey in vp.allPersonKeys where byAlias[aliasKey] == nil {
                    byAlias[aliasKey] = (order, vp)
                }
                let foldedName = MeetingVoiceprintVault.foldedDisplayName(vp.displayName)
                if ambiguousNames.contains(foldedName) {
                    continue
                }
                if byName[foldedName] == nil {
                    byName[foldedName] = vp
                } else {
                    byName.removeValue(forKey: foldedName)
                    ambiguousNames.insert(foldedName)
                }
            }
            self.sanitizedByKey = byKey
            self.sanitizedByAliasKey = byAlias
            self.uniqueByLowerName = byName
        }

        var isEmpty: Bool { allVoiceprints.isEmpty }

        func voiceprint(for candidate: CandidatePerson) -> SpeakerVoiceprint? {
            if let direct = sanitizedByKey[candidate.personKey] {
                return direct
            }
            var bestAlias: (order: Int, voiceprint: SpeakerVoiceprint)?
            for variant in MeetingVoiceprintVault.personKeyVariants(for: candidate.personKey) {
                if let hit = sanitizedByAliasKey[variant],
                   bestAlias == nil || hit.order < bestAlias!.order {
                    bestAlias = hit
                }
            }
            if let candidateEmail = candidate.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !candidateEmail.isEmpty,
               let hit = sanitizedByAliasKey[candidateEmail],
               bestAlias == nil || hit.order < bestAlias!.order {
                bestAlias = hit
            }
            if let bestAlias {
                return bestAlias.voiceprint
            }
            let lowerTrimmed = candidate.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowerTrimmed.isEmpty && !lowerTrimmed.contains("@") {
                if let byNameKey = sanitizedByKey["name:\(lowerTrimmed)"] {
                    return byNameKey
                }
                if let byPlainKey = sanitizedByKey[lowerTrimmed] {
                    return byPlainKey
                }
            }
            return uniqueByLowerName[MeetingVoiceprintVault.foldedDisplayName(candidate.displayName)]
        }

        func similarityMatrix(
            clusterEmbeddings: [String: [Float]],
            candidates: [CandidatePerson]
        ) -> [String: [String: Float]] {
            guard !clusterEmbeddings.isEmpty, !candidates.isEmpty, !sanitizedByKey.isEmpty else {
                return [:]
            }
            var matchedVoiceprints: [(personKey: String, vp: SpeakerVoiceprint)] = []
            matchedVoiceprints.reserveCapacity(min(candidates.count, sanitizedByKey.count + 4))
            for candidate in candidates {
                if let vp = voiceprint(for: candidate) {
                    matchedVoiceprints.append((candidate.personKey, vp))
                }
            }
            guard !matchedVoiceprints.isEmpty else { return [:] }

            var scores: [String: [String: Float]] = [:]
            for (clusterKey, rawEmbedding) in clusterEmbeddings {
                guard let embedding = MeetingVoiceprintVault.l2Normalize(rawEmbedding) else { continue }
                var row: [String: Float] = [:]
                for item in matchedVoiceprints {
                    row[item.personKey] = MeetingVoiceprintVault.similarity(embedding: embedding, to: item.vp)
                }
                if !row.isEmpty {
                    scores[clusterKey] = row
                }
            }
            return scores
        }

        func matchClusters(
            clusterEmbeddings: [String: [Float]],
            calendarCandidates: [CandidatePerson],
            allowGlobalFallback: Bool = false
        ) -> [String: VoiceprintMatch] {
            guard !clusterEmbeddings.isEmpty, !allVoiceprints.isEmpty else { return [:] }

            let activeCandidates: [CandidatePerson]
            let isGlobalFallback: Bool
            if !calendarCandidates.isEmpty {
                activeCandidates = calendarCandidates
                isGlobalFallback = false
            } else if allowGlobalFallback {
                activeCandidates = allVoiceprints.map {
                    CandidatePerson(personKey: $0.personKey, displayName: $0.displayName, email: $0.email)
                }
                isGlobalFallback = true
            } else {
                return [:]
            }

            var enrolledEntries: [(candidate: CandidatePerson, voiceprint: SpeakerVoiceprint)] = []
            var entryIndexByVoiceprintKey: [String: Int] = [:]
            for candidate in activeCandidates {
                guard let vp = voiceprint(for: candidate) else { continue }
                if let existingIndex = entryIndexByVoiceprintKey[vp.personKey] {
                    let existing = enrolledEntries[existingIndex].candidate
                    let existingIsCanonical = existing.personKey == vp.personKey
                        || (vp.email != nil && existing.email?.lowercased() == vp.email?.lowercased())
                    let candidateIsCanonical = candidate.personKey == vp.personKey
                        || (vp.email != nil && candidate.email?.lowercased() == vp.email?.lowercased())
                    if candidateIsCanonical && !existingIsCanonical {
                        enrolledEntries[existingIndex] = (candidate, vp)
                    }
                    continue
                }
                entryIndexByVoiceprintKey[vp.personKey] = enrolledEntries.count
                enrolledEntries.append((candidate, vp))
            }
            guard !enrolledEntries.isEmpty else { return [:] }

            let clusterKeys = clusterEmbeddings.keys.sorted()
            let autoThreshold = isGlobalFallback
                ? MeetingVoiceprintVault.globalAutoAssignThreshold
                : MeetingVoiceprintVault.calendarAutoAssignThreshold
            let autoMargin = isGlobalFallback
                ? MeetingVoiceprintVault.globalAutoAssignMargin
                : MeetingVoiceprintVault.calendarAutoAssignMargin
            let suggestThreshold = isGlobalFallback
                ? MeetingVoiceprintVault.globalSuggestThreshold
                : MeetingVoiceprintVault.calendarSuggestThreshold

            var matrix: [[Double]] = []
            matrix.reserveCapacity(clusterKeys.count)
            for clusterKey in clusterKeys {
                guard let embedding = MeetingVoiceprintVault.l2Normalize(clusterEmbeddings[clusterKey] ?? []) else {
                    matrix.append(Array(repeating: 0, count: enrolledEntries.count))
                    continue
                }
                let row = enrolledEntries.map { entry -> Double in
                    Double(MeetingVoiceprintVault.similarity(embedding: embedding, to: entry.voiceprint))
                }
                matrix.append(row)
            }

            let assignment = HungarianSolver.maxScoreAssignment(scores: matrix)
            var matches: [String: VoiceprintMatch] = [:]
            for (rowIndex, colIndex) in assignment.enumerated() where colIndex >= 0 {
                let similarity = Float(matrix[rowIndex][colIndex])
                guard similarity >= suggestThreshold else { continue }

                let runnerUp = matrix[rowIndex].enumerated()
                    .filter { $0.offset != colIndex }
                    .map { Float($0.element) }
                    .max() ?? 0
                let hasMargin = enrolledEntries.count < 2 || (similarity - runnerUp) >= autoMargin
                let isAuto = similarity >= autoThreshold && hasMargin

                matches[clusterKeys[rowIndex]] = VoiceprintMatch(
                    candidate: enrolledEntries[colIndex].candidate,
                    similarity: similarity,
                    isAutoAssignable: isAuto
                )
            }
            return matches
        }
    }

    func loadVoiceprintSnapshot() -> VoiceprintSnapshot {
        let coord = coordinator
        let (_, snapshot) = coord.withLock { _ -> VoiceprintSnapshot in
            guard let statKey = FileStatKey.capture(path: vaultURL.path) else {
                coord.clearVoiceprintSnapshotCache()
                return .empty
            }
            if let cached = coord.cachedVoiceprintSnapshot(for: statKey) {
                return cached
            }
            guard let payload = readValidPayloadOrNil() else {
                coord.clearVoiceprintSnapshotCache()
                return .empty
            }
            let built = VoiceprintSnapshot(voiceprints: payload.voiceprints)
            coord.storeVoiceprintSnapshot(built, for: statKey)
            return built
        }
        return snapshot ?? .empty
    }

    func loadAllVoiceprints() -> [SpeakerVoiceprint] {
        loadVoiceprintSnapshot().allVoiceprints
    }

    func voiceprint(forPersonKey personKey: String) -> SpeakerVoiceprint? {
        let key = personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        let (_, match) = coordinator.withLock { _ -> SpeakerVoiceprint? in
            guard let payload = readValidPayloadOrNil() else { return nil }
            if let direct = Self.sanitizedVoiceprint(payload.voiceprints[key]) {
                return direct
            }
            for rawVP in payload.voiceprints.values {
                guard let vp = Self.sanitizedVoiceprint(rawVP), vp.matches(keyOrEmail: key) else {
                    continue
                }
                return vp
            }
            return nil
        }
        return match ?? nil
    }

    /// Resolves a stored voiceprint for `candidate` using personKey, email, or unique display-name match.
    func voiceprint(for candidate: CandidatePerson) -> SpeakerVoiceprint? {
        loadVoiceprintSnapshot().voiceprint(for: candidate)
    }

    @discardableResult
    func enrollOrUpdate(
        personKey: String? = nil,
        displayName: String,
        email: String? = nil,
        embedding: [Float],
        speechSeconds: Double,
        minimumSpeechSeconds: Double = defaultMinimumEnrollmentSpeechSeconds,
        sourceMeetingID: UUID? = nil,
        expectedClearGeneration: UInt64? = nil,
        allowOutlierOverride: Bool = false,
        canonicalTarget: CanonicalEnrollmentTarget? = nil,
        now: Date = Date()
    ) throws -> Bool {
        guard speechSeconds.isFinite, speechSeconds >= minimumSpeechSeconds else {
            return false
        }
        guard let normalizedEmbedding = Self.l2Normalize(embedding) else {
            return false
        }

        let candidate = CandidatePerson(personKey: personKey, displayName: displayName, email: email)
        guard !candidate.displayName.isEmpty else { return false }

        let (executed, enrolled) = try coordinator.withLock(expectedClearGeneration: expectedClearGeneration) { _ -> Bool in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                payload = VaultPayload(voiceprints: [:])
            case .valid(let existing):
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }

            let targetVP = Self.enrollIntoPayload(
                &payload,
                candidate: candidate,
                normalizedEmbedding: normalizedEmbedding,
                speechSeconds: speechSeconds,
                sourceMeetingID: sourceMeetingID,
                allowOutlierOverride: allowOutlierOverride,
                canonicalTarget: canonicalTarget,
                now: now
            )
            guard targetVP else { return false }

            try writeVaultPayload(payload)
            return true
        }
        return executed ? (enrolled ?? false) : false
    }

    /// Atomically removes any prior contribution from `meetingID` under `previousDisplayName`
    /// and optionally enrolls `newDisplayName` in the same locked vault transaction.
    @discardableResult
    func replaceMeetingContribution(
        meetingID: UUID,
        previousDisplayName: String?,
        previousEmail: String?,
        newDisplayName: String?,
        newEmail: String?,
        embedding: [Float]?,
        speechSeconds: Double,
        expectedClearGeneration: UInt64? = nil,
        previousCanonicalTarget: CanonicalEnrollmentTarget? = nil,
        newCanonicalTarget: CanonicalEnrollmentTarget? = nil,
        now: Date = Date()
    ) throws -> Bool {
        let normalizedNew = embedding.flatMap(Self.l2Normalize)
        let (executed, mutated) = try coordinator.withLock(expectedClearGeneration: expectedClearGeneration) { _ -> Bool in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                payload = VaultPayload(voiceprints: [:])
            case .valid(let existing):
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }

            var didChange = false
            if let previousDisplayName,
               !previousDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let prevCandidate = CandidatePerson(displayName: previousDisplayName, email: previousEmail)
                if removeContribution(
                    for: prevCandidate,
                    canonicalTarget: previousCanonicalTarget,
                    allowCanonicalMeetingWideFallback: false,
                    meetingID: meetingID,
                    in: &payload,
                    now: now
                ) {
                    didChange = true
                }
            }

            if let newDisplayName,
               !newDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let normalizedNew,
               speechSeconds.isFinite,
               speechSeconds >= Self.defaultMinimumEnrollmentSpeechSeconds {
                let newCandidate = CandidatePerson(displayName: newDisplayName, email: newEmail)
                if Self.enrollIntoPayload(
                    &payload,
                    candidate: newCandidate,
                    normalizedEmbedding: normalizedNew,
                    speechSeconds: speechSeconds,
                    sourceMeetingID: meetingID,
                    allowOutlierOverride: true,
                    canonicalTarget: newCanonicalTarget,
                    now: now
                ) {
                    didChange = true
                }
            }

            guard didChange else { return false }
            try writeVaultPayload(payload)
            return true
        }
        return executed ? (mutated ?? false) : false
    }

    /// Removes any contribution recorded from `meetingID` for a specific person,
    /// rolling back mistaken manual aliases without leaving orphaned/poisoned voiceprints.
    @discardableResult
    func removeMeetingContribution(
        meetingID: UUID,
        personKey: String? = nil,
        displayName: String? = nil,
        email: String? = nil,
        expectedClearGeneration: UInt64? = nil,
        now: Date = Date()
    ) throws -> Bool {
        let lookupCandidate: CandidatePerson?
        if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lookupCandidate = CandidatePerson(personKey: personKey, displayName: displayName, email: email)
        } else if let personKey, !personKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lookupCandidate = CandidatePerson(personKey: personKey, displayName: personKey, email: email)
        } else {
            return false
        }
        guard let candidate = lookupCandidate else { return false }

        let (executed, removed) = try coordinator.withLock(expectedClearGeneration: expectedClearGeneration) { _ -> Bool in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                return false
            case .valid(let existing):
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }

            guard removeContribution(
                for: candidate,
                canonicalTarget: nil,
                allowCanonicalMeetingWideFallback: true,
                meetingID: meetingID,
                in: &payload,
                now: now
            ) else {
                return false
            }
            try writeVaultPayload(payload)
            return true
        }
        return executed ? (removed ?? false) : false
    }

    private func removeContribution(
        for candidate: CandidatePerson,
        canonicalTarget: CanonicalEnrollmentTarget? = nil,
        allowCanonicalMeetingWideFallback: Bool = false,
        meetingID: UUID,
        in payload: inout VaultPayload,
        now: Date
    ) -> Bool {
        var matched = resolveVoiceprint(for: candidate, in: payload.voiceprints)
        if matched == nil, let canonicalTarget {
            let lookupTarget = CandidatePerson(
                personKey: canonicalTarget.personKey,
                displayName: canonicalTarget.displayName ?? candidate.displayName,
                email: canonicalTarget.email ?? candidate.email
            )
            matched = resolveVoiceprint(for: lookupTarget, in: payload.voiceprints)
        }
        guard let matched, let sanitized = Self.sanitizedVoiceprint(matched) else {
            return false
        }

        var contribs = sanitized.contributions ?? []
        let isMerged = Self.isMergedVoiceprint(sanitized)
        let candVars = Self.candidateVariants(for: candidate)
        let hasLiveMeeting = contribs.contains { $0.meetingID == meetingID }
        let hasSourceMeeting = sanitized.mergedSources?.contains {
            ($0.contributions ?? []).contains { $0.meetingID == meetingID }
        } == true
        guard hasLiveMeeting || hasSourceMeeting else {
            return false
        }

        let matchVariants: Set<String>?
        if !isMerged {
            matchVariants = nil
        } else {
            let matchesLiveForCandidate = contribs.contains {
                $0.meetingID == meetingID && Self.contributionMatchesCandidate(
                    $0,
                    fallbackSourceKey: sanitized.personKey,
                    fallbackSourceEmail: sanitized.email,
                    candidateVariants: candVars
                )
            }
            let matchesSourceForCandidate = sanitized.mergedSources?.contains { src in
                (src.contributions ?? []).contains {
                    $0.meetingID == meetingID && Self.contributionMatchesCandidate(
                        $0,
                        fallbackSourceKey: src.personKey,
                        fallbackSourceEmail: src.email,
                        candidateVariants: candVars
                    )
                }
            } == true
            if matchesLiveForCandidate || matchesSourceForCandidate {
                matchVariants = candVars
            } else if allowCanonicalMeetingWideFallback,
                      Self.identityMatchesCandidate(
                          sourceKey: sanitized.personKey,
                          sourceEmail: sanitized.email,
                          candidateVariants: candVars
                      ) {
                matchVariants = nil
            } else {
                return false
            }
        }

        if let matchVariants {
            contribs.removeAll {
                $0.meetingID == meetingID && Self.contributionMatchesCandidate(
                    $0,
                    fallbackSourceKey: sanitized.personKey,
                    fallbackSourceEmail: sanitized.email,
                    candidateVariants: matchVariants
                )
            }
        } else {
            contribs.removeAll { $0.meetingID == meetingID }
        }

        var updatedSources = sanitized.mergedSources.map {
            Self.removingContributions(
                forMeetingID: meetingID,
                matchingCandidateVariants: matchVariants,
                from: $0,
                now: now
            )
        }
        if let sources = updatedSources, sources.isEmpty {
            updatedSources = nil
        }

        if let rebuilt = Self.rebuiltAfterContributionRemoval(
            base: sanitized,
            remainingContribs: contribs,
            updatedSources: updatedSources,
            now: now
        ) {
            payload.voiceprints[sanitized.personKey] = rebuilt
        } else {
            payload.voiceprints.removeValue(forKey: sanitized.personKey)
        }
        return true
    }

    /// Removes all saved cluster embeddings AND any per-meeting contributions inside
    /// `speaker-voiceprints.json` associated with `meetingID` (e.g. when a meeting is deleted).
    func removeAllContributions(forMeetingID meetingID: UUID, now: Date = Date()) {
        _ = coordinator.withLock { _ in
            let url = meetingClustersDirectoryURL.appendingPathComponent("\(meetingID.uuidString.lowercased()).json")
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
            guard case .valid(var payload) = readVaultPayloadState() else { return }
            var changed = false
            for (key, rawVP) in payload.voiceprints {
                guard let sanitized = Self.sanitizedVoiceprint(rawVP) else { continue }
                let hadDirectContrib = sanitized.contributions?.contains(where: { $0.meetingID == meetingID }) == true
                let hadSourceContrib = sanitized.mergedSources?.contains(where: {
                    $0.contributions?.contains(where: { $0.meetingID == meetingID }) == true
                }) == true
                guard hadDirectContrib || hadSourceContrib else { continue }
                changed = true

                var contribs = sanitized.contributions ?? []
                contribs.removeAll { $0.meetingID == meetingID }
                var updatedSources = sanitized.mergedSources.map {
                    Self.removingContributions(
                        forMeetingID: meetingID,
                        matchingCandidateVariants: nil,
                        from: $0,
                        now: now
                    )
                }
                if let sources = updatedSources, sources.isEmpty {
                    updatedSources = nil
                }

                if let rebuilt = Self.rebuiltAfterContributionRemoval(
                    base: sanitized,
                    remainingContribs: contribs,
                    updatedSources: updatedSources,
                    now: now
                ) {
                    payload.voiceprints[key] = rebuilt
                } else {
                    payload.voiceprints.removeValue(forKey: key)
                }
            }
            if changed {
                try? writeVaultPayload(payload)
            }
        }
    }

    /// Atomically merges `sourceKeys` (and optional unenrolled alias emails/keys) into
    /// `primaryKey`, combining contributions/exemplars, deduplicating aliases, and returning
    /// an exact pre-merge snapshot for one-click Undo.
    @discardableResult
    func mergeVoiceprints(
        primaryKey rawPrimaryKey: String,
        sourceKeys rawSourceKeys: [String],
        preferredDisplayName: String? = nil,
        preferredEmail: String? = nil,
        attachUnenrolledAliases: [(key: String, email: String?)] = [],
        expectedClearGeneration: UInt64? = nil,
        now: Date = Date()
    ) throws -> (merged: SpeakerVoiceprint?, undo: VaultMergeUndoSnapshot?) {
        let primaryLookup = rawPrimaryKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !primaryLookup.isEmpty else { return (nil, nil) }

        let (executed, result) = try coordinator.withLock(expectedClearGeneration: expectedClearGeneration) { clearGen -> (SpeakerVoiceprint?, VaultMergeUndoSnapshot?) in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                payload = VaultPayload(voiceprints: [:])
            case .valid(let existing):
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }

            func findEntry(forKeyOrEmail lookup: String) -> (dictKey: String, vp: SpeakerVoiceprint)? {
                let norm = lookup.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !norm.isEmpty else { return nil }
                if let direct = Self.sanitizedVoiceprint(payload.voiceprints[norm]) {
                    return (norm, direct)
                }
                for (dictKey, rawVP) in payload.voiceprints.sorted(by: { $0.key < $1.key }) {
                    if let vp = Self.sanitizedVoiceprint(rawVP), vp.matches(keyOrEmail: norm) {
                        return (dictKey, vp)
                    }
                }
                return nil
            }

            let allLookupKeys = [primaryLookup] + rawSourceKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            var matchedEntriesByDictKey: [String: SpeakerVoiceprint] = [:]
            for lookup in allLookupKeys where !lookup.isEmpty {
                if let found = findEntry(forKeyOrEmail: lookup) {
                    matchedEntriesByDictKey[found.dictKey] = found.vp
                }
            }

            guard !matchedEntriesByDictKey.isEmpty else {
                return (nil, nil)
            }

            let primaryExisting = findEntry(forKeyOrEmail: primaryLookup)
            let fallbackEntry = matchedEntriesByDictKey
                .sorted(by: { $0.key < $1.key })
                .first
                .map { (dictKey: $0.key, vp: $0.value) }
            guard let chosenEntry = primaryExisting ?? fallbackEntry else {
                return (nil, nil)
            }
            let orderedOthers = matchedEntriesByDictKey
                .filter { $0.key != chosenEntry.dictKey }
                .sorted { $0.key < $1.key }
                .map(\.value)

            let cleanPrefEmail = preferredEmail?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .nilIfEmpty
            let cleanPrefName = preferredDisplayName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty

            let effectivePrimaryKey = primaryExisting != nil
                ? chosenEntry.vp.personKey
                : primaryLookup
            let effectivePrimaryKeyVariants = Set(Self.personKeyVariants(for: effectivePrimaryKey))
            let normalizedMergeSourceKeys: Set<String> = {
                var keys = Set(rawSourceKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
                for alias in attachUnenrolledAliases {
                    let normKey = alias.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !normKey.isEmpty { keys.insert(normKey) }
                    if let email = alias.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !email.isEmpty {
                        keys.insert(email)
                    }
                }
                return keys
            }()
            let effectivePrimaryEmail: String? = {
                if let cleanPrefEmail { return cleanPrefEmail }
                if primaryExisting != nil {
                    if let existingEmail = chosenEntry.vp.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                       !existingEmail.isEmpty,
                       !effectivePrimaryKeyVariants.contains(existingEmail),
                       normalizedMergeSourceKeys.contains(existingEmail)
                           || (chosenEntry.vp.aliasKeys ?? []).contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == existingEmail }) {
                        return nil
                    }
                    return chosenEntry.vp.email
                }
                return (primaryLookup.contains("@") && !primaryLookup.hasPrefix("name:")) ? primaryLookup : nil
            }()

            let effectiveDisplayName: String = {
                if let cleanPrefName, !cleanPrefName.contains("@") || chosenEntry.vp.displayName.contains("@") {
                    return cleanPrefName
                }
                if !chosenEntry.vp.displayName.contains("@") {
                    return chosenEntry.vp.displayName
                }
                if let humanOther = orderedOthers.first(where: { !$0.displayName.contains("@") }) {
                    return humanOther.displayName
                }
                return cleanPrefName ?? chosenEntry.vp.displayName
            }()

            var allParticipatingKeys = Set<String>()
            var allParticipatingEmails = Set<String>()
            var combinedContributions: [MeetingContribution] = []
            var legacySnapshotsByKey: [String: MergedVoiceprintSnapshot] = [:]
            var liveBucketsByKey: [String: (personKey: String, displayName: String, email: String?, contributions: [MeetingContribution])] = [:]

            let appendLiveContributions = { (contribs: [MeetingContribution], defaultKey: String, defaultName: String, defaultEmail: String?) in
                for item in contribs {
                    let hasExplicitSource = item.sourcePersonKey?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty == false
                    let rawSourceKey = hasExplicitSource ? (item.sourcePersonKey ?? defaultKey) : defaultKey
                    let normKey = rawSourceKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !normKey.isEmpty else { continue }
                    let itemEmail = hasExplicitSource ? item.sourceEmail : (item.sourceEmail ?? defaultEmail)
                    if var bucket = liveBucketsByKey[normKey] {
                        bucket.contributions.append(item)
                        if bucket.email == nil, let itemEmail {
                            bucket.email = itemEmail
                        }
                        liveBucketsByKey[normKey] = bucket
                    } else {
                        liveBucketsByKey[normKey] = (
                            personKey: rawSourceKey,
                            displayName: item.sourceDisplayName ?? defaultName,
                            email: itemEmail,
                            contributions: [item]
                        )
                    }
                }
            }

            let allVoiceprintsToMerge = [chosenEntry.vp] + orderedOthers
            for vp in allVoiceprintsToMerge {
                allParticipatingKeys.formUnion(vp.allPersonKeys)
                for e in vp.allEmails {
                    allParticipatingEmails.insert(e)
                }
                let vpKeyVariants = Set(Self.personKeyVariants(for: vp.personKey))
                let vpOwnEmail: String? = {
                    guard let rawEmail = vp.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                          !rawEmail.isEmpty else {
                        return nil
                    }
                    if vpKeyVariants.contains(rawEmail) {
                        return vp.email
                    }
                    let isBorrowedAlias = normalizedMergeSourceKeys.contains(rawEmail)
                        || (vp.aliasKeys ?? []).contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == rawEmail }
                        || (vp.aliasEmails ?? []).contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == rawEmail }
                    return isBorrowedAlias ? nil : vp.email
                }()
                let taggedContribs = (vp.contributions ?? []).map { item in
                    var copy = item
                    if copy.sourcePersonKey == nil {
                        copy.sourcePersonKey = vp.personKey
                        copy.sourceDisplayName = vp.displayName
                        copy.sourceEmail = vpOwnEmail
                    }
                    return copy
                }
                combinedContributions.append(contentsOf: taggedContribs)

                if let existingSources = vp.mergedSources, !existingSources.isEmpty {
                    for src in existingSources {
                        let key = src.personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard !key.isEmpty else { continue }
                        if let srcContribs = src.contributions, !srcContribs.isEmpty {
                            let taggedSrcContribs = srcContribs.map { item in
                                var copy = item
                                if copy.sourcePersonKey == nil {
                                    copy.sourcePersonKey = src.personKey
                                    copy.sourceDisplayName = src.displayName
                                    copy.sourceEmail = src.email
                                }
                                return copy
                            }
                            appendLiveContributions(taggedSrcContribs, src.personKey, src.displayName, src.email)
                        } else if legacySnapshotsByKey[key] == nil {
                            var legacy = src
                            legacy.contributions = nil
                            legacySnapshotsByKey[key] = legacy
                        }
                    }
                } else if taggedContribs.isEmpty {
                    let key = vp.personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !key.isEmpty && legacySnapshotsByKey[key] == nil {
                        legacySnapshotsByKey[key] = MergedVoiceprintSnapshot(
                            personKey: vp.personKey,
                            displayName: vp.displayName,
                            email: vpOwnEmail,
                            centroid: vp.centroid,
                            exemplars: vp.exemplars,
                            totalSpeechSeconds: vp.totalSpeechSeconds,
                            sampleCount: vp.sampleCount,
                            lastUpdatedAt: vp.lastUpdatedAt,
                            contributions: nil
                        )
                    }
                }

                if !taggedContribs.isEmpty {
                    appendLiveContributions(taggedContribs, vp.personKey, vp.displayName, vpOwnEmail)
                }
            }

            for key in allLookupKeys where !key.isEmpty {
                allParticipatingKeys.insert(key)
                if key.contains("@") && !key.hasPrefix("name:") {
                    allParticipatingEmails.insert(key)
                }
            }
            for alias in attachUnenrolledAliases {
                let normKey = alias.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normKey.isEmpty {
                    allParticipatingKeys.insert(normKey)
                }
                if let email = alias.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !email.isEmpty {
                    allParticipatingKeys.insert(email)
                    allParticipatingEmails.insert(email)
                }
            }

            allParticipatingKeys.remove(effectivePrimaryKey)
            if let effectivePrimaryEmail {
                allParticipatingKeys.remove(effectivePrimaryEmail)
                allParticipatingEmails.remove(effectivePrimaryEmail)
            }

            var allSources = Array(legacySnapshotsByKey.values)
            for bucket in liveBucketsByKey.values {
                let deduped = Self.deduplicateMeetingContributions(bucket.contributions)
                guard !deduped.isEmpty else { continue }
                let bucketSeed = SpeakerVoiceprint(
                    personKey: bucket.personKey,
                    displayName: bucket.displayName,
                    email: bucket.email,
                    centroid: deduped[0].embedding,
                    exemplars: [deduped[0].embedding],
                    totalSpeechSeconds: 0,
                    sampleCount: 0,
                    lastUpdatedAt: now,
                    contributions: deduped
                )
                let rebuiltBucket = Self.rebuiltVoiceprint(
                    from: bucketSeed,
                    contributions: deduped,
                    fallbackDisplayName: bucket.displayName,
                    fallbackEmail: bucket.email,
                    now: now
                )
                allSources.append(MergedVoiceprintSnapshot(
                    personKey: rebuiltBucket.personKey,
                    displayName: rebuiltBucket.displayName,
                    email: rebuiltBucket.email,
                    centroid: rebuiltBucket.centroid,
                    exemplars: rebuiltBucket.exemplars,
                    totalSpeechSeconds: rebuiltBucket.totalSpeechSeconds,
                    sampleCount: rebuiltBucket.sampleCount,
                    lastUpdatedAt: rebuiltBucket.lastUpdatedAt,
                    contributions: rebuiltBucket.contributions
                ))
            }
            allSources.sort { lhs, rhs in
                if lhs.personKey != rhs.personKey { return lhs.personKey < rhs.personKey }
                return (lhs.contributions == nil ? 0 : 1) < (rhs.contributions == nil ? 0 : 1)
            }

            let dedupedContributions = Self.deduplicateMeetingContributions(combinedContributions)
            let mergedVoiceprint: SpeakerVoiceprint
            if !dedupedContributions.isEmpty {
                let seed = SpeakerVoiceprint(
                    personKey: effectivePrimaryKey,
                    displayName: effectiveDisplayName,
                    email: effectivePrimaryEmail,
                    centroid: chosenEntry.vp.centroid,
                    exemplars: chosenEntry.vp.exemplars,
                    totalSpeechSeconds: chosenEntry.vp.totalSpeechSeconds,
                    sampleCount: chosenEntry.vp.sampleCount,
                    lastUpdatedAt: now,
                    contributions: dedupedContributions,
                    aliasKeys: allParticipatingKeys.isEmpty ? nil : Array(allParticipatingKeys).sorted(),
                    aliasEmails: allParticipatingEmails.isEmpty ? nil : Array(allParticipatingEmails).sorted(),
                    mergedSources: allSources
                )
                var rebuilt = Self.rebuiltVoiceprintWithLegacySources(
                    from: seed,
                    contributions: dedupedContributions,
                    mergedSources: allSources,
                    fallbackDisplayName: effectiveDisplayName,
                    fallbackEmail: effectivePrimaryEmail,
                    now: now
                )
                rebuilt.email = effectivePrimaryEmail
                rebuilt.aliasKeys = allParticipatingKeys.isEmpty ? nil : Array(allParticipatingKeys).sorted()
                rebuilt.aliasEmails = allParticipatingEmails.isEmpty ? nil : Array(allParticipatingEmails).sorted()
                mergedVoiceprint = rebuilt
            } else {
                let seed = SpeakerVoiceprint(
                    personKey: effectivePrimaryKey,
                    displayName: effectiveDisplayName,
                    email: effectivePrimaryEmail,
                    centroid: chosenEntry.vp.centroid,
                    exemplars: chosenEntry.vp.exemplars,
                    totalSpeechSeconds: chosenEntry.vp.totalSpeechSeconds,
                    sampleCount: chosenEntry.vp.sampleCount,
                    lastUpdatedAt: now,
                    contributions: nil,
                    aliasKeys: allParticipatingKeys.isEmpty ? nil : Array(allParticipatingKeys).sorted(),
                    aliasEmails: allParticipatingEmails.isEmpty ? nil : Array(allParticipatingEmails).sorted(),
                    mergedSources: allSources
                )
                mergedVoiceprint = Self.rebuiltVoiceprintFromMergedSources(
                    base: seed,
                    sources: seed.mergedSources ?? [],
                    now: now
                )
            }

            let undoSnapshot = VaultMergeUndoSnapshot(
                mergedPrimaryKey: effectivePrimaryKey,
                mergedSourceKeys: matchedEntriesByDictKey.keys.sorted(),
                previousEntriesByKey: matchedEntriesByDictKey,
                postMergeEntry: canonicalDiskVoiceprint(mergedVoiceprint),
                clearGeneration: clearGen,
                rootPath: rootURL.standardizedFileURL.path
            )

            for oldDictKey in matchedEntriesByDictKey.keys {
                payload.voiceprints.removeValue(forKey: oldDictKey)
            }
            payload.voiceprints[effectivePrimaryKey] = mergedVoiceprint
            try writeVaultPayload(payload)
            return (mergedVoiceprint, undoSnapshot)
        }
        return executed ? (result ?? (nil, nil)) : (nil, nil)
    }

    /// Removes `aliasKey` from `primaryKey`'s merged aliases and restores any separated
    /// acoustic profile when contributions or pre-merge snapshot data exist for `aliasKey`.
    @discardableResult
    func unmergeVoiceprintAlias(
        primaryKey rawPrimaryKey: String,
        aliasKey rawAliasKey: String,
        now: Date = Date()
    ) throws -> Bool {
        try unmergeVoiceprintAliasWithUndo(primaryKey: rawPrimaryKey, aliasKey: rawAliasKey, now: now).changed
    }

    func unmergeVoiceprintAliasWithUndo(
        primaryKey rawPrimaryKey: String,
        aliasKey rawAliasKey: String,
        now: Date = Date()
    ) throws -> (changed: Bool, undo: VaultMergeUndoSnapshot?) {
        let primaryLookup = rawPrimaryKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aliasLookup = rawAliasKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !primaryLookup.isEmpty, !aliasLookup.isEmpty else { return (false, nil) }

        let aliasVariants = Set(Self.personKeyVariants(for: aliasLookup))
        let (_, outcome) = try coordinator.withLock { clearGen -> (Bool, VaultMergeUndoSnapshot?) in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                return (false, nil)
            case .valid(let existing):
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }

            var targetEntry: (dictKey: String, vp: SpeakerVoiceprint)?
            if let direct = Self.sanitizedVoiceprint(payload.voiceprints[primaryLookup]) {
                targetEntry = (primaryLookup, direct)
            } else {
                for (dictKey, rawVP) in payload.voiceprints.sorted(by: { $0.key < $1.key }) {
                    if let vp = Self.sanitizedVoiceprint(rawVP), vp.matches(keyOrEmail: primaryLookup) {
                        targetEntry = (dictKey, vp)
                        break
                    }
                }
            }
            guard let (dictKey, primaryVP) = targetEntry else { return (false, nil) }

            let aliasMatchesKey = { (candidateKey: String?, candidateEmail: String?) -> Bool in
                if let candidateKey {
                    let variants = Self.personKeyVariants(for: candidateKey)
                    if variants.contains(where: { aliasVariants.contains($0) }) { return true }
                }
                if let e = candidateEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !e.isEmpty,
                   aliasVariants.contains(e) {
                    return true
                }
                return false
            }

            let isKeyRemainingAlias = { (raw: String) -> Bool in
                !Self.personKeyVariants(for: raw).contains(where: { aliasVariants.contains($0) })
            }

            var remainingAliases = (primaryVP.aliasKeys ?? []).filter(isKeyRemainingAlias)
            var remainingAliasEmails = (primaryVP.aliasEmails ?? []).filter(isKeyRemainingAlias)

            let matchingSnapshots = primaryVP.mergedSources?.filter {
                aliasMatchesKey($0.personKey, $0.email)
            } ?? []
            let matchingSnapshot = matchingSnapshots.first
            let remainingSources = primaryVP.mergedSources?.filter {
                !aliasMatchesKey($0.personKey, $0.email)
            }

            let allContribs = primaryVP.contributions ?? []
            let splitContribs = allContribs.filter { aliasMatchesKey($0.sourcePersonKey, $0.sourceEmail) }
            let keptContribs = allContribs.filter { !aliasMatchesKey($0.sourcePersonKey, $0.sourceEmail) }

            let primaryKeyVariants = Set(Self.personKeyVariants(for: primaryVP.personKey))
            let borrowedPrimaryEmailMatchesAlias: Bool = {
                guard let primaryEmail = primaryVP.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !primaryEmail.isEmpty,
                      !primaryKeyVariants.contains(primaryEmail) else {
                    return false
                }
                return aliasVariants.contains(primaryEmail)
            }()

            let hadAlias = remainingAliases.count != (primaryVP.aliasKeys ?? []).count
                || remainingAliasEmails.count != (primaryVP.aliasEmails ?? []).count
                || !matchingSnapshots.isEmpty
                || !splitContribs.isEmpty
                || borrowedPrimaryEmailMatchesAlias
            guard hadAlias else { return (false, nil) }

            for snap in matchingSnapshots {
                if let email = snap.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !email.isEmpty {
                    let snapEmailVariants = Set(Self.personKeyVariants(for: email))
                    remainingAliases.removeAll { snapEmailVariants.contains($0.lowercased()) }
                    remainingAliasEmails.removeAll { snapEmailVariants.contains($0.lowercased()) }
                }
                let snapVariants = Set(Self.personKeyVariants(for: snap.personKey))
                remainingAliases.removeAll { snapVariants.contains($0.lowercased()) }
            }

            var createdSplitKey: String?
            // Recreate split standalone profile combining retained snapshot samples + live contributions + legacy history.
            let snapshotContribs = matchingSnapshots.flatMap { $0.contributions ?? [] }
            let combinedSplitContribs = Self.deduplicateMeetingContributions(snapshotContribs + splitContribs)
            let splitLegacySources = matchingSnapshots.filter { $0.contributions?.isEmpty != false }
            if !combinedSplitContribs.isEmpty {
                let splitKey = matchingSnapshot?.personKey ?? aliasLookup
                let splitEmail: String? = {
                    if let email = matchingSnapshots.compactMap(\.email).first { return email }
                    if let sourceEmail = combinedSplitContribs.first?.sourceEmail { return sourceEmail }
                    return (aliasLookup.contains("@") && !aliasLookup.hasPrefix("name:")) ? aliasLookup : nil
                }()
                let splitName: String = {
                    if let displayName = matchingSnapshot?.displayName { return displayName }
                    if let sourceName = combinedSplitContribs.first?.sourceDisplayName { return sourceName }
                    if let splitEmail { return splitEmail }
                    return splitKey
                }()
                let splitSeed = SpeakerVoiceprint(
                    personKey: splitKey,
                    displayName: splitName,
                    email: splitEmail,
                    centroid: combinedSplitContribs[0].embedding,
                    exemplars: [combinedSplitContribs[0].embedding],
                    totalSpeechSeconds: 0,
                    sampleCount: 0,
                    lastUpdatedAt: now,
                    contributions: combinedSplitContribs
                )
                let rebuiltSplit = Self.rebuiltVoiceprintWithLegacySources(
                    from: splitSeed,
                    contributions: combinedSplitContribs,
                    mergedSources: splitLegacySources.isEmpty ? nil : splitLegacySources,
                    fallbackDisplayName: splitName,
                    fallbackEmail: splitEmail,
                    now: now
                )
                payload.voiceprints[splitKey] = rebuiltSplit
                createdSplitKey = splitKey
            } else if let matchingSnapshot {
                if matchingSnapshots.count == 1 {
                    if let sanitizedSnap = Self.sanitizedVoiceprint(SpeakerVoiceprint(
                        personKey: matchingSnapshot.personKey,
                        displayName: matchingSnapshot.displayName,
                        email: matchingSnapshot.email,
                        centroid: matchingSnapshot.centroid,
                        exemplars: matchingSnapshot.exemplars,
                        totalSpeechSeconds: matchingSnapshot.totalSpeechSeconds,
                        sampleCount: matchingSnapshot.sampleCount,
                        lastUpdatedAt: matchingSnapshot.lastUpdatedAt,
                        contributions: matchingSnapshot.contributions
                    )) {
                        payload.voiceprints[matchingSnapshot.personKey] = sanitizedSnap
                        createdSplitKey = matchingSnapshot.personKey
                    }
                } else {
                    let splitEmail = matchingSnapshots.compactMap(\.email).first
                        ?? ((aliasLookup.contains("@") && !aliasLookup.hasPrefix("name:")) ? aliasLookup : nil)
                    let splitSeed = SpeakerVoiceprint(
                        personKey: matchingSnapshot.personKey,
                        displayName: matchingSnapshot.displayName,
                        email: splitEmail,
                        centroid: matchingSnapshot.centroid,
                        exemplars: matchingSnapshot.exemplars,
                        totalSpeechSeconds: matchingSnapshot.totalSpeechSeconds,
                        sampleCount: matchingSnapshot.sampleCount,
                        lastUpdatedAt: now,
                        contributions: nil,
                        mergedSources: matchingSnapshots
                    )
                    let combined = Self.rebuiltVoiceprintFromMergedSources(
                        base: splitSeed,
                        sources: matchingSnapshots,
                        now: now
                    )
                    if let sanitizedSnap = Self.sanitizedVoiceprint(combined) {
                        payload.voiceprints[matchingSnapshot.personKey] = sanitizedSnap
                        createdSplitKey = matchingSnapshot.personKey
                    }
                }
            }

            let nextAliases: [String]? = remainingAliases.isEmpty ? nil : remainingAliases
            let nextAliasEmails: [String]? = remainingAliasEmails.isEmpty ? nil : remainingAliasEmails
            let nextSources: [MergedVoiceprintSnapshot]? = (remainingSources?.isEmpty == false) ? remainingSources : nil
            var retainedSourceContribs: [MeetingContribution] = []
            if let nextSources {
                for src in nextSources {
                    if let srcContribs = src.contributions {
                        retainedSourceContribs.append(contentsOf: srcContribs)
                    }
                }
            }
            let combinedKeptContribs = Self.deduplicateMeetingContributions(retainedSourceContribs + keptContribs)

            let nextPrimaryEmail: String? = borrowedPrimaryEmailMatchesAlias ? nil : primaryVP.email
            if !combinedKeptContribs.isEmpty {
                var basePrimary = primaryVP
                basePrimary.email = nextPrimaryEmail
                basePrimary.aliasKeys = nextAliases
                basePrimary.aliasEmails = nextAliasEmails
                if createdSplitKey != dictKey {
                    payload.voiceprints[dictKey] = Self.rebuiltVoiceprintWithLegacySources(
                        from: basePrimary,
                        contributions: combinedKeptContribs,
                        mergedSources: nextSources,
                        fallbackDisplayName: primaryVP.displayName,
                        fallbackEmail: nextPrimaryEmail,
                        now: now
                    )
                }
            } else if let nextSources, !nextSources.isEmpty {
                var updatedPrimary = primaryVP
                updatedPrimary.email = nextPrimaryEmail
                updatedPrimary.contributions = nil
                updatedPrimary.aliasKeys = nextAliases
                updatedPrimary.aliasEmails = nextAliasEmails
                updatedPrimary.mergedSources = nextSources
                if createdSplitKey != dictKey {
                    payload.voiceprints[dictKey] = Self.rebuiltVoiceprintFromMergedSources(
                        base: updatedPrimary,
                        sources: nextSources,
                        now: now
                    )
                }
            } else if createdSplitKey != dictKey {
                // Primary had no independent contributions or legacy sources left once this alias was unmerged.
                payload.voiceprints.removeValue(forKey: dictKey)
            }

            let postPrimary = canonicalDiskVoiceprint(payload.voiceprints[dictKey])
            var postSecondary: [String: SpeakerVoiceprint] = [:]
            if let createdSplitKey, createdSplitKey != dictKey, let splitEntry = payload.voiceprints[createdSplitKey] {
                postSecondary[createdSplitKey] = canonicalDiskVoiceprint(splitEntry) ?? splitEntry
            }
            var rollbackKeys = [dictKey]
            if let createdSplitKey { rollbackKeys.append(createdSplitKey) }
            let undo = VaultMergeUndoSnapshot(
                mergedPrimaryKey: dictKey,
                mergedSourceKeys: rollbackKeys,
                previousEntriesByKey: [dictKey: primaryVP],
                postMergeEntry: postPrimary,
                postMergeSecondaryEntries: postSecondary.isEmpty ? nil : postSecondary,
                clearGeneration: clearGen,
                rootPath: rootURL.standardizedFileURL.path
            )
            try writeVaultPayload(payload)
            return (true, undo)
        }
        return outcome ?? (false, nil)
    }

    private func matchesExpectedPostStateUnlocked(
        _ undo: VaultMergeUndoSnapshot,
        in existing: VaultPayload
    ) -> Bool {
        if undo.rootPath != nil,
           existing.voiceprints[undo.mergedPrimaryKey] != canonicalDiskVoiceprint(undo.postMergeEntry) {
            return false
        }
        if let secondary = undo.postMergeSecondaryEntries {
            for (secKey, expectedSec) in secondary {
                if existing.voiceprints[secKey] != canonicalDiskVoiceprint(expectedSec) {
                    return false
                }
            }
        }
        for prevKey in undo.previousEntriesByKey.keys where prevKey != undo.mergedPrimaryKey {
            if undo.postMergeSecondaryEntries?[prevKey] != nil {
                continue
            }
            if existing.voiceprints[prevKey] != nil {
                return false
            }
        }
        return true
    }

    func canRestoreMergeSnapshot(_ undo: VaultMergeUndoSnapshot) -> Bool {
        if let expectedRoot = undo.rootPath, expectedRoot != rootURL.standardizedFileURL.path {
            return false
        }
        let (executed, valid) = coordinator.withLock(expectedClearGeneration: undo.clearGeneration) { _ -> Bool in
            switch readVaultPayloadState() {
            case .valid(let existing):
                return matchesExpectedPostStateUnlocked(undo, in: existing)
            case .missing, .corrupt:
                return false
            }
        }
        return executed ? (valid ?? false) : false
    }

    /// Atomically restores an exact pre-merge vault state from `undo`.
    /// Never bypasses clear-generation fencing and never resurrects a deleted/missing vault.
    @discardableResult
    func restoreMergeSnapshot(_ undo: VaultMergeUndoSnapshot, enforceUnmodified: Bool = true) throws -> Bool {
        if let expectedRoot = undo.rootPath, expectedRoot != rootURL.standardizedFileURL.path {
            return false
        }
        let (executed, restored) = try coordinator.withLock(expectedClearGeneration: undo.clearGeneration) { _ -> Bool in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                return false
            case .valid(let existing):
                if enforceUnmodified && !matchesExpectedPostStateUnlocked(undo, in: existing) {
                    return false
                }
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }
            payload.voiceprints.removeValue(forKey: undo.mergedPrimaryKey)
            for key in undo.mergedSourceKeys {
                payload.voiceprints.removeValue(forKey: key)
            }
            for (key, vp) in undo.previousEntriesByKey {
                payload.voiceprints[key] = vp
            }
            try writeVaultPayload(payload)
            return true
        }
        return executed ? (restored ?? false) : false
    }

    /// Computes similarity scores `[clusterKey: [candidate.personKey: score]]`
    /// for all candidates with a stored voiceprint.
    func similarityMatrix(
        clusterEmbeddings: [String: [Float]],
        candidates: [CandidatePerson]
    ) -> [String: [String: Float]] {
        guard !clusterEmbeddings.isEmpty, !candidates.isEmpty else {
            return [:]
        }
        return loadVoiceprintSnapshot().similarityMatrix(
            clusterEmbeddings: clusterEmbeddings,
            candidates: candidates
        )
    }

    /// Matches acoustic clusters to candidate people 1:1 via the Hungarian solver.
    func matchClusters(
        clusterEmbeddings: [String: [Float]],
        calendarCandidates: [CandidatePerson],
        allowGlobalFallback: Bool = false
    ) -> [String: VoiceprintMatch] {
        guard !clusterEmbeddings.isEmpty else { return [:] }
        return loadVoiceprintSnapshot().matchClusters(
            clusterEmbeddings: clusterEmbeddings,
            calendarCandidates: calendarCandidates,
            allowGlobalFallback: allowGlobalFallback
        )
    }

    // MARK: - Meeting Cluster Cache (for retroactive manual-rename enrollment)

    func saveMeetingClusterEmbeddings(
        _ clusters: [MeetingClusterEmbedding],
        meetingID: UUID,
        expectedClearGeneration: UInt64? = nil,
        now: Date = Date()
    ) throws {
        let valid = clusters.compactMap { cluster -> MeetingClusterEmbedding? in
            guard let normalized = Self.l2Normalize(cluster.embedding) else { return nil }
            return MeetingClusterEmbedding(
                storageKey: cluster.storageKey,
                embedding: normalized,
                cleanSpeechSeconds: cluster.cleanSpeechSeconds
            )
        }
        guard !valid.isEmpty else { return }

        try coordinator.withLock(expectedClearGeneration: expectedClearGeneration) { _ in
            try ensureSecureDirectory(rootURL)
            try ensureSecureDirectory(meetingClustersDirectoryURL)
            let url = meetingClustersDirectoryURL.appendingPathComponent("\(meetingID.uuidString.lowercased()).json")
            let payload = MeetingClustersPayload(savedAt: now, clusters: valid)
            let data = try makeEncoder().encode(payload)
            try writeSecure(data, to: url)
            pruneOldMeetingClusterFiles(now: now)
        }
    }

    func loadMeetingClusterEmbeddings(meetingID: UUID) -> [MeetingClusterEmbedding]? {
        let (_, clusters) = coordinator.withLock { _ -> [MeetingClusterEmbedding]? in
            let url = meetingClustersDirectoryURL.appendingPathComponent("\(meetingID.uuidString.lowercased()).json")
            guard let data = try? Data(contentsOf: url),
                  let payload = try? makeDecoder().decode(MeetingClustersPayload.self, from: data) else {
                return nil
            }
            return payload.clusters
        }
        return clusters ?? nil
    }

    func deleteMeetingClusterEmbeddings(meetingID: UUID) {
        _ = coordinator.withLock { _ in
            let url = meetingClustersDirectoryURL.appendingPathComponent("\(meetingID.uuidString.lowercased()).json")
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    @discardableResult
    func deleteVoiceprint(personKey: String) throws -> Bool {
        let normalizedKey = personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedKey.isEmpty else { return false }
        let (_, removed) = try coordinator.withLock { _ -> Bool in
            var payload: VaultPayload
            switch readVaultPayloadState() {
            case .missing:
                return false
            case .valid(let existing):
                payload = existing
            case .corrupt:
                throw MeetingVoiceprintVaultError.corruptVault
            }
            var didRemove = payload.voiceprints.removeValue(forKey: normalizedKey) != nil
            if !didRemove {
                let matchingKeys = payload.voiceprints.compactMap { key, vp -> String? in
                    if vp.personKey.lowercased() == normalizedKey || vp.email?.lowercased() == normalizedKey {
                        return key
                    }
                    return nil
                }
                for key in matchingKeys {
                    payload.voiceprints.removeValue(forKey: key)
                    didRemove = true
                }
            }
            guard didRemove else { return false }
            coordinator.bumpClearGeneration()
            try writeVaultPayload(payload)
            return true
        }
        return removed ?? false
    }

    func deleteAll() throws {
        _ = try coordinator.withLock { _ in
            coordinator.bumpClearGeneration()
            var firstError: Error?
            for target in [vaultURL, meetingClustersDirectoryURL] {
                do {
                    try removeItemAllowingConfirmedAbsence(at: target)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            do {
                try sweepTemporaryFilesUnlockedStrict()
            } catch {
                if firstError == nil { firstError = error }
            }
            if let firstError {
                throw firstError
            }
        }
    }

    /// Removes orphaned `.tmp-*` crash-residue files inside `VoiceProfile/` and
    /// `meeting-clusters/` under the per-root lock.
    func sweepTemporaryFiles() {
        _ = coordinator.withLock { _ in
            try? sweepTemporaryFilesUnlockedStrict()
        }
    }

    private func removeItemAllowingConfirmedAbsence(at url: URL) throws {
        do {
            try fileManager.removeItem(at: url)
        } catch where Self.isExplicitNoSuchFileError(error) {
            return
        }
    }

    private static func isExplicitNoSuchFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && (
            nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError
        ) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isExplicitNoSuchFileError(underlying)
        }
        return false
    }

    private func sweepTemporaryFilesUnlockedStrict() throws {
        var firstError: Error?
        for directory in [rootURL, meetingClustersDirectoryURL] {
            do {
                let items = try fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                for item in items {
                    let name = item.lastPathComponent
                    if name.hasPrefix(".") && name.contains(".tmp-") {
                        do {
                            try removeItemAllowingConfirmedAbsence(at: item)
                        } catch {
                            if firstError == nil { firstError = error }
                        }
                    }
                }
            } catch where Self.isExplicitNoSuchFileError(error) {
                continue
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    // MARK: - Math

    static func similarity(embedding: [Float], to voiceprint: SpeakerVoiceprint) -> Float {
        guard let normalized = l2Normalize(embedding) else { return 0 }
        let centroidSim = cosineSimilarity(normalized, voiceprint.centroid)
        let bestExemplar = voiceprint.exemplars
            .filter { $0.count == embeddingDimension }
            .map { cosineSimilarity(normalized, $0) }
            .max() ?? 0
        return max(centroidSim, bestExemplar * 0.98)
    }

    static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard !lhs.isEmpty, lhs.count == rhs.count else { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        vDSP_dotpr(lhs, 1, rhs, 1, &dot, vDSP_Length(lhs.count))
        vDSP_dotpr(lhs, 1, lhs, 1, &normA, vDSP_Length(lhs.count))
        vDSP_dotpr(rhs, 1, rhs, 1, &normB, vDSP_Length(rhs.count))
        let denom = sqrtf(normA * normB)
        guard denom.isFinite, denom > 1e-12, dot.isFinite else { return 0 }
        return min(1, max(-1, dot / denom))
    }

    static func l2Normalize(_ vector: [Float]) -> [Float]? {
        guard vector.count == embeddingDimension,
              vector.allSatisfy(\.isFinite) else {
            return nil
        }
        var normSq: Float = 0
        vDSP_dotpr(vector, 1, vector, 1, &normSq, vDSP_Length(vector.count))
        guard normSq.isFinite, normSq > 1e-12 else { return nil }
        var scale = 1.0 / sqrtf(normSq)
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsmul(vector, 1, &scale, &out, 1, vDSP_Length(vector.count))
        return out
    }

    // MARK: - Private

    private static func enrollIntoPayload(
        _ payload: inout VaultPayload,
        candidate: CandidatePerson,
        normalizedEmbedding: [Float],
        speechSeconds: Double,
        sourceMeetingID: UUID?,
        allowOutlierOverride: Bool,
        canonicalTarget: CanonicalEnrollmentTarget? = nil,
        now: Date
    ) -> Bool {
        let storageCandidate: CandidatePerson = {
            guard let canonicalTarget else { return candidate }
            let canonicalEmail: String? = {
                if let explicit = canonicalTarget.email { return explicit }
                if !Set(Self.personKeyVariants(for: canonicalTarget.personKey))
                    .isDisjoint(with: Self.personKeyVariants(for: candidate.personKey)) {
                    return candidate.email
                }
                return nil
            }()
            return CandidatePerson(
                personKey: canonicalTarget.personKey,
                displayName: canonicalTarget.displayName ?? candidate.displayName,
                email: canonicalEmail
            )
        }()

        var existingKey = storageCandidate.personKey
        var existingRecord: SpeakerVoiceprint? = sanitizedVoiceprint(payload.voiceprints[storageCandidate.personKey])
        if existingRecord == nil, storageCandidate.personKey != candidate.personKey {
            existingRecord = sanitizedVoiceprint(payload.voiceprints[candidate.personKey])
            if existingRecord != nil { existingKey = candidate.personKey }
        }
        // If `storageCandidate` or raw `candidate` is an alias email/key of an existing merged voiceprint,
        // update that canonical profile directly instead of spawning a duplicate entry.
        if existingRecord == nil {
            for (dictKey, rawVP) in payload.voiceprints.sorted(by: { $0.key < $1.key }) {
                if let vp = sanitizedVoiceprint(rawVP),
                   vp.matches(candidate: storageCandidate) || vp.matches(candidate: candidate) {
                    existingKey = dictKey
                    existingRecord = vp
                    break
                }
            }
        }
        // If this person was previously enrolled under a name-only key and we now
        // have their email key, promote the record cleanly to avoid duplicates.
        var migratedOldNameKey: String?
        if existingRecord == nil, storageCandidate.email != nil {
            let bareNameKey = storageCandidate.displayName
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let nameKeyCandidates = (!bareNameKey.isEmpty && !bareNameKey.contains("@"))
                ? ["name:\(bareNameKey)", bareNameKey]
                : []
            if let matchedNameKey = nameKeyCandidates.first(where: { sanitizedVoiceprint(payload.voiceprints[$0]) != nil }),
               let oldNameRecord = sanitizedVoiceprint(payload.voiceprints[matchedNameKey]) {
                let promotedEmail = storageCandidate.email ?? oldNameRecord.email
                let oldPrimaryVariants = Set(personKeyVariants(for: oldNameRecord.personKey))
                    .union(personKeyVariants(for: matchedNameKey))
                let rekeyContribution = { (contrib: MeetingContribution) -> MeetingContribution in
                    let hasSourceEmail = contrib.sourceEmail?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty == false
                    guard !hasSourceEmail else { return contrib }
                    let cleanSourceKey = contrib.sourcePersonKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let isOldPrimaryOwned = cleanSourceKey.isEmpty
                        || !Set(Self.personKeyVariants(for: cleanSourceKey)).isDisjoint(with: oldPrimaryVariants)
                    guard isOldPrimaryOwned else { return contrib }
                    var updated = contrib
                    updated.sourcePersonKey = storageCandidate.personKey
                    updated.sourceDisplayName = storageCandidate.displayName
                    updated.sourceEmail = promotedEmail
                    return updated
                }
                let promotedContribs = oldNameRecord.contributions?.map(rekeyContribution)
                let promotedSources = oldNameRecord.mergedSources?.map { src in
                    let hasSrcEmail = src.email?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty == false
                    let isOldPrimarySnapshot = !hasSrcEmail
                        && !Set(Self.personKeyVariants(for: src.personKey)).isDisjoint(with: oldPrimaryVariants)
                    guard isOldPrimarySnapshot else { return src }
                    return MergedVoiceprintSnapshot(
                        personKey: storageCandidate.personKey,
                        displayName: storageCandidate.displayName,
                        email: promotedEmail,
                        centroid: src.centroid,
                        exemplars: src.exemplars,
                        totalSpeechSeconds: src.totalSpeechSeconds,
                        sampleCount: src.sampleCount,
                        lastUpdatedAt: src.lastUpdatedAt,
                        contributions: src.contributions?.map(rekeyContribution)
                    )
                }
                existingRecord = SpeakerVoiceprint(
                    personKey: storageCandidate.personKey,
                    displayName: storageCandidate.displayName,
                    email: promotedEmail,
                    centroid: oldNameRecord.centroid,
                    exemplars: oldNameRecord.exemplars,
                    totalSpeechSeconds: oldNameRecord.totalSpeechSeconds,
                    sampleCount: oldNameRecord.sampleCount,
                    lastUpdatedAt: oldNameRecord.lastUpdatedAt,
                    contributions: promotedContribs,
                    aliasKeys: oldNameRecord.aliasKeys,
                    aliasEmails: oldNameRecord.aliasEmails,
                    mergedSources: promotedSources
                )
                migratedOldNameKey = matchedNameKey
            }
        }

        let extraAliasKeys: [String] = {
            var keys = Set<String>()
            if let canonicalTarget {
                keys.formUnion(canonicalTarget.aliasKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
                if candidate.personKey != storageCandidate.personKey {
                    keys.insert(candidate.personKey)
                }
            }
            return keys.filter { !$0.isEmpty && $0 != existingKey }.sorted()
        }()
        let extraAliasEmails: [String] = {
            var emails = Set<String>()
            if let canonicalTarget {
                emails.formUnion(canonicalTarget.aliasEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
                if let candEmail = candidate.email, candEmail != storageCandidate.email {
                    emails.insert(candEmail)
                }
            }
            return emails.filter { !$0.isEmpty }.sorted()
        }()

        if var existing = existingRecord {
            // Reject outlier updates unless explicitly overridden so a misattribution
            // or rogue speaker sample cannot poison an established voiceprint.
            if !allowOutlierOverride, existing.sampleCount >= 1 {
                let similarity = cosineSimilarity(normalizedEmbedding, existing.centroid)
                if similarity < minimumUpdateCentroidSimilarity {
                    return false
                }
            }

            if !extraAliasKeys.isEmpty {
                let combinedKeys = Set((existing.aliasKeys ?? []) + extraAliasKeys).filter { $0 != existing.personKey }.sorted()
                existing.aliasKeys = combinedKeys.isEmpty ? nil : combinedKeys
            }
            if !extraAliasEmails.isEmpty {
                let primaryEmailLower = (existing.email ?? storageCandidate.email)?.lowercased()
                let combinedEmails = Set((existing.aliasEmails ?? []) + extraAliasEmails)
                    .filter { !$0.isEmpty && $0 != primaryEmailLower }
                    .sorted()
                existing.aliasEmails = combinedEmails.isEmpty ? nil : combinedEmails
            }

            if let sourceMeetingID {
                var contribs = existing.contributions ?? []
                var mergedSourcesToKeep = existing.mergedSources
                if contribs.isEmpty && (mergedSourcesToKeep?.isEmpty != false) && existing.sampleCount > 0 {
                    mergedSourcesToKeep = [
                        MergedVoiceprintSnapshot(
                            personKey: existing.personKey,
                            displayName: existing.displayName,
                            email: existing.email,
                            centroid: existing.centroid,
                            exemplars: existing.exemplars,
                            totalSpeechSeconds: existing.totalSpeechSeconds,
                            sampleCount: existing.sampleCount,
                            lastUpdatedAt: existing.lastUpdatedAt,
                            contributions: nil
                        )
                    ]
                }
                let isMerged = Self.isMergedVoiceprint(existing)
                var enrollVars = Self.candidateVariants(for: candidate)
                if let migratedOldNameKey {
                    enrollVars.formUnion(Self.personKeyVariants(for: migratedOldNameKey))
                }
                contribs.removeAll { item in
                    guard item.meetingID == sourceMeetingID else { return false }
                    guard isMerged else { return true }
                    return Self.contributionMatchesCandidate(
                        item,
                        fallbackSourceKey: existing.personKey,
                        fallbackSourceEmail: existing.email,
                        candidateVariants: enrollVars
                    )
                }
                if let currentSources = mergedSourcesToKeep {
                    let scrubbed = Self.removingContributions(
                        forMeetingID: sourceMeetingID,
                        matchingCandidateVariants: isMerged ? enrollVars : nil,
                        from: currentSources,
                        now: now
                    )
                    mergedSourcesToKeep = scrubbed.isEmpty ? nil : scrubbed
                }
                let newContribution = MeetingContribution(
                    meetingID: sourceMeetingID,
                    embedding: normalizedEmbedding,
                    speechSeconds: speechSeconds,
                    recordedAt: now,
                    sourcePersonKey: candidate.personKey,
                    sourceDisplayName: candidate.displayName,
                    sourceEmail: candidate.email
                )
                contribs.append(newContribution)
                if isMerged {
                    mergedSourcesToKeep = Self.upsertingLiveSourceSnapshot(
                        newContribution,
                        candidate: candidate,
                        into: mergedSourcesToKeep,
                        enrollVariants: enrollVars,
                        now: now
                    )
                }
                existing = rebuiltVoiceprintWithLegacySources(
                    from: existing,
                    contributions: contribs,
                    mergedSources: mergedSourcesToKeep,
                    fallbackDisplayName: storageCandidate.displayName,
                    fallbackEmail: storageCandidate.email,
                    now: now
                )
            } else {
                let alpha: Float
                if existing.sampleCount < 2 {
                    alpha = 0.45
                } else {
                    let proportional = Float(speechSeconds / max(existing.totalSpeechSeconds + speechSeconds, 1))
                    alpha = min(0.35, max(0.10, proportional))
                }

                var blended = [Float](repeating: 0, count: embeddingDimension)
                let keep = 1.0 - alpha
                for i in 0..<embeddingDimension {
                    blended[i] = existing.centroid[i] * keep + normalizedEmbedding[i] * alpha
                }
                existing.centroid = l2Normalize(blended) ?? existing.centroid

                let maxExemplarSim = existing.exemplars
                    .map { cosineSimilarity(normalizedEmbedding, $0) }
                    .max() ?? 0
                if existing.exemplars.count < maxExemplarsPerSpeaker {
                    if maxExemplarSim < 0.985 {
                        existing.exemplars.append(normalizedEmbedding)
                    }
                } else if maxExemplarSim < 0.92 {
                    // Evict the exemplar FARTHEST from the centroid (least representative /
                    // most likely noisy outlier) when the new sample is at least as close.
                    if let farthestIndex = existing.exemplars.indices.min(by: { lhs, rhs in
                        cosineSimilarity(existing.exemplars[lhs], existing.centroid)
                            < cosineSimilarity(existing.exemplars[rhs], existing.centroid)
                    }) {
                        let newSim = cosineSimilarity(normalizedEmbedding, existing.centroid)
                        let farthestSim = cosineSimilarity(existing.exemplars[farthestIndex], existing.centroid)
                        if newSim >= farthestSim {
                            existing.exemplars[farthestIndex] = normalizedEmbedding
                        }
                    }
                }

                if !storageCandidate.displayName.contains("@") || existing.displayName.contains("@") {
                    existing.displayName = storageCandidate.displayName
                }
                if existing.email == nil, let email = storageCandidate.email {
                    existing.email = email
                }
                existing.totalSpeechSeconds += speechSeconds
                existing.sampleCount += 1
                existing.lastUpdatedAt = now
            }

            if let migratedOldNameKey {
                payload.voiceprints.removeValue(forKey: migratedOldNameKey)
            }
            payload.voiceprints[existingKey] = existing
        } else {
            let contributions: [MeetingContribution]? = sourceMeetingID.map {
                [MeetingContribution(
                    meetingID: $0,
                    embedding: normalizedEmbedding,
                    speechSeconds: speechSeconds,
                    recordedAt: now,
                    sourcePersonKey: candidate.personKey,
                    sourceDisplayName: candidate.displayName,
                    sourceEmail: candidate.email
                )]
            }
            let primaryEmailLower = storageCandidate.email?.lowercased()
            let initialAliasKeys = extraAliasKeys.filter { $0 != storageCandidate.personKey }
            let initialAliasEmails = extraAliasEmails.filter { $0 != primaryEmailLower }
            payload.voiceprints[storageCandidate.personKey] = SpeakerVoiceprint(
                personKey: storageCandidate.personKey,
                displayName: storageCandidate.displayName,
                email: storageCandidate.email,
                centroid: normalizedEmbedding,
                exemplars: [normalizedEmbedding],
                totalSpeechSeconds: speechSeconds,
                sampleCount: 1,
                lastUpdatedAt: now,
                contributions: contributions,
                aliasKeys: initialAliasKeys.isEmpty ? nil : initialAliasKeys,
                aliasEmails: initialAliasEmails.isEmpty ? nil : initialAliasEmails,
                mergedSources: (contributions != nil && (!initialAliasKeys.isEmpty || !initialAliasEmails.isEmpty))
                    ? [
                        MergedVoiceprintSnapshot(
                            personKey: candidate.personKey,
                            displayName: candidate.displayName,
                            email: candidate.email,
                            centroid: normalizedEmbedding,
                            exemplars: [normalizedEmbedding],
                            totalSpeechSeconds: speechSeconds,
                            sampleCount: 1,
                            lastUpdatedAt: now,
                            contributions: contributions
                        )
                    ]
                    : nil
            )
        }
        return true
    }

    private static func sanitizedVoiceprint(_ vp: SpeakerVoiceprint?) -> SpeakerVoiceprint? {
        guard var vp else { return nil }
        let validExemplars = vp.exemplars.compactMap(l2Normalize)
        if let validCentroid = l2Normalize(vp.centroid) {
            vp.centroid = validCentroid
            vp.exemplars = validExemplars.isEmpty ? [validCentroid] : validExemplars
            return vp
        }
        if let firstValid = validExemplars.first {
            vp.centroid = firstValid
            vp.exemplars = validExemplars
            return vp
        }
        return nil
    }

    private static func rebuiltVoiceprintWithLegacySources(
        from existing: SpeakerVoiceprint,
        contributions: [MeetingContribution],
        mergedSources: [MergedVoiceprintSnapshot]?,
        fallbackDisplayName: String,
        fallbackEmail: String?,
        now: Date
    ) -> SpeakerVoiceprint {
        var rebuilt = rebuiltVoiceprint(
            from: existing,
            contributions: contributions,
            fallbackDisplayName: fallbackDisplayName,
            fallbackEmail: fallbackEmail,
            now: now
        )
        rebuilt.mergedSources = mergedSources
        if let mergedSources {
            let legacySources = mergedSources.filter { $0.contributions?.isEmpty != false }
            if !legacySources.isEmpty {
                rebuilt = rebuiltVoiceprintBlendingLegacySources(
                    base: rebuilt,
                    legacySources: legacySources,
                    now: now
                )
            }
        }
        return rebuilt
    }

    private static func rebuiltVoiceprint(
        from existing: SpeakerVoiceprint,
        contributions: [MeetingContribution],
        fallbackDisplayName: String,
        fallbackEmail: String?,
        now: Date
    ) -> SpeakerVoiceprint {
        let sorted = Array(
            contributions
                .sorted { $0.recordedAt < $1.recordedAt }
                .suffix(maxContributionsPerSpeaker)
        )
        var accum = [Float](repeating: 0, count: embeddingDimension)
        var totalSpeech: Double = 0
        for item in sorted where item.embedding.count == embeddingDimension {
            let weight = Float(max(1.0, item.speechSeconds))
            for i in 0..<embeddingDimension {
                accum[i] += item.embedding[i] * weight
            }
            totalSpeech += item.speechSeconds
        }
        let centroid = l2Normalize(accum) ?? sorted.last?.embedding ?? existing.centroid

        // Retain up to `maxExemplarsPerSpeaker` distinct exemplars closest to centroid
        // while keeping diverse recent recordings.
        var exemplars: [[Float]] = []
        for item in sorted.sorted(by: {
            cosineSimilarity($0.embedding, centroid) > cosineSimilarity($1.embedding, centroid)
        }) {
            guard let norm = l2Normalize(item.embedding) else { continue }
            let dup = exemplars.contains { cosineSimilarity($0, norm) >= 0.985 }
            if !dup {
                exemplars.append(norm)
                if exemplars.count >= maxExemplarsPerSpeaker { break }
            }
        }
        if exemplars.isEmpty {
            exemplars = [centroid]
        }

        let resolvedName = (!fallbackDisplayName.contains("@") || existing.displayName.contains("@"))
            ? fallbackDisplayName
            : existing.displayName
        return SpeakerVoiceprint(
            personKey: existing.personKey,
            displayName: resolvedName,
            email: existing.email ?? fallbackEmail,
            centroid: centroid,
            exemplars: exemplars,
            totalSpeechSeconds: totalSpeech,
            sampleCount: sorted.count,
            lastUpdatedAt: now,
            contributions: sorted,
            aliasKeys: existing.aliasKeys,
            aliasEmails: existing.aliasEmails,
            mergedSources: existing.mergedSources
        )
    }

    private static func deduplicateMeetingContributions(_ items: [MeetingContribution]) -> [MeetingContribution] {
        var bestByKey: [String: MeetingContribution] = [:]
        for item in items where item.embedding.count == embeddingDimension {
            let sourcePart = item.sourcePersonKey ?? ""
            let dedupKey = "\(item.meetingID.uuidString.lowercased())|\(sourcePart)"
            if let existing = bestByKey[dedupKey] {
                if item.speechSeconds > existing.speechSeconds || (item.speechSeconds == existing.speechSeconds && item.recordedAt > existing.recordedAt) {
                    bestByKey[dedupKey] = item
                }
            } else {
                bestByKey[dedupKey] = item
            }
        }
        return bestByKey.values.sorted { lhs, rhs in
            if lhs.recordedAt != rhs.recordedAt { return lhs.recordedAt < rhs.recordedAt }
            return lhs.meetingID.uuidString < rhs.meetingID.uuidString
        }
    }

    private static func upsertingLiveSourceSnapshot(
        _ contrib: MeetingContribution,
        candidate: CandidatePerson,
        into sources: [MergedVoiceprintSnapshot]?,
        enrollVariants: Set<String>,
        now: Date
    ) -> [MergedVoiceprintSnapshot] {
        var nextSources = sources ?? []
        if let idx = nextSources.firstIndex(where: { src in
            guard src.contributions != nil else { return false }
            return !Set(personKeyVariants(for: src.personKey)).isDisjoint(with: enrollVariants)
        }) {
            var updatedContribs = nextSources[idx].contributions ?? []
            updatedContribs.append(contrib)
            let deduped = deduplicateMeetingContributions(updatedContribs)
            let existing = nextSources[idx]
            let seed = SpeakerVoiceprint(
                personKey: existing.personKey,
                displayName: existing.displayName,
                email: existing.email,
                centroid: existing.centroid,
                exemplars: existing.exemplars,
                totalSpeechSeconds: existing.totalSpeechSeconds,
                sampleCount: existing.sampleCount,
                lastUpdatedAt: now,
                contributions: deduped
            )
            let rebuilt = rebuiltVoiceprint(
                from: seed,
                contributions: deduped,
                fallbackDisplayName: existing.displayName,
                fallbackEmail: existing.email,
                now: now
            )
            nextSources[idx] = MergedVoiceprintSnapshot(
                personKey: rebuilt.personKey,
                displayName: rebuilt.displayName,
                email: rebuilt.email,
                centroid: rebuilt.centroid,
                exemplars: rebuilt.exemplars,
                totalSpeechSeconds: rebuilt.totalSpeechSeconds,
                sampleCount: rebuilt.sampleCount,
                lastUpdatedAt: rebuilt.lastUpdatedAt,
                contributions: rebuilt.contributions
            )
        } else {
            nextSources.append(MergedVoiceprintSnapshot(
                personKey: candidate.personKey,
                displayName: candidate.displayName,
                email: candidate.email,
                centroid: contrib.embedding,
                exemplars: [contrib.embedding],
                totalSpeechSeconds: contrib.speechSeconds,
                sampleCount: 1,
                lastUpdatedAt: now,
                contributions: [contrib]
            ))
        }
        return nextSources
    }

    private static func isMergedVoiceprint(_ vp: SpeakerVoiceprint) -> Bool {
        if let aliasKeys = vp.aliasKeys, !aliasKeys.isEmpty {
            return true
        }
        if let aliasEmails = vp.aliasEmails, !aliasEmails.isEmpty {
            return true
        }
        guard let sources = vp.mergedSources, !sources.isEmpty else {
            return false
        }
        let primaryVariants = Set(personKeyVariants(for: vp.personKey))
        return sources.contains { src in
            Set(personKeyVariants(for: src.personKey)).isDisjoint(with: primaryVariants)
        }
    }

    private static func candidateVariants(for candidate: CandidatePerson) -> Set<String> {
        var variants = Set(personKeyVariants(for: candidate.personKey))
        if let email = candidate.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !email.isEmpty {
            variants.insert(email)
        }
        return variants
    }

    private static func identityMatchesCandidate(
        sourceKey: String?,
        sourceEmail: String?,
        candidateVariants: Set<String>
    ) -> Bool {
        guard !candidateVariants.isEmpty else { return false }
        if let sourceKey,
           !Set(personKeyVariants(for: sourceKey)).isDisjoint(with: candidateVariants) {
            return true
        }
        if let email = sourceEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !email.isEmpty,
           candidateVariants.contains(email) {
            return true
        }
        return false
    }

    private static func contributionMatchesCandidate(
        _ contrib: MeetingContribution,
        fallbackSourceKey: String?,
        fallbackSourceEmail: String?,
        candidateVariants: Set<String>
    ) -> Bool {
        let hasSourceKey = contrib.sourcePersonKey?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
        let hasSourceEmail = contrib.sourceEmail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false
        if hasSourceKey || hasSourceEmail {
            return identityMatchesCandidate(
                sourceKey: contrib.sourcePersonKey,
                sourceEmail: contrib.sourceEmail,
                candidateVariants: candidateVariants
            )
        }
        return identityMatchesCandidate(
            sourceKey: fallbackSourceKey,
            sourceEmail: fallbackSourceEmail,
            candidateVariants: candidateVariants
        )
    }

    private static func rebuiltAfterContributionRemoval(
        base: SpeakerVoiceprint,
        remainingContribs: [MeetingContribution],
        updatedSources: [MergedVoiceprintSnapshot]?,
        now: Date
    ) -> SpeakerVoiceprint? {
        if remainingContribs.isEmpty && updatedSources == nil {
            return nil
        }
        if !remainingContribs.isEmpty {
            return rebuiltVoiceprintWithLegacySources(
                from: base,
                contributions: remainingContribs,
                mergedSources: updatedSources,
                fallbackDisplayName: base.displayName,
                fallbackEmail: base.email,
                now: now
            )
        }
        let retainedSourceContribs = deduplicateMeetingContributions(
            (updatedSources ?? []).flatMap { $0.contributions ?? [] }
        )
        if !retainedSourceContribs.isEmpty {
            return rebuiltVoiceprintWithLegacySources(
                from: base,
                contributions: retainedSourceContribs,
                mergedSources: updatedSources,
                fallbackDisplayName: base.displayName,
                fallbackEmail: base.email,
                now: now
            )
        }
        var remaining = base
        remaining.contributions = nil
        remaining.mergedSources = updatedSources
        return rebuiltVoiceprintFromMergedSources(
            base: remaining,
            sources: updatedSources ?? [],
            now: now
        )
    }

    private static func removingContributions(
        forMeetingID meetingID: UUID,
        matchingCandidateVariants: Set<String>? = nil,
        from sources: [MergedVoiceprintSnapshot],
        now: Date
    ) -> [MergedVoiceprintSnapshot] {
        var out: [MergedVoiceprintSnapshot] = []
        for var src in sources {
            guard var srcContribs = src.contributions else {
                out.append(src)
                continue
            }
            let shouldRemove = { (item: MeetingContribution) -> Bool in
                guard item.meetingID == meetingID else { return false }
                guard let matchingCandidateVariants else { return true }
                return contributionMatchesCandidate(
                    item,
                    fallbackSourceKey: src.personKey,
                    fallbackSourceEmail: src.email,
                    candidateVariants: matchingCandidateVariants
                )
            }
            if srcContribs.contains(where: shouldRemove) {
                srcContribs.removeAll(where: shouldRemove)
                guard !srcContribs.isEmpty else { continue }
                let seed = SpeakerVoiceprint(
                    personKey: src.personKey,
                    displayName: src.displayName,
                    email: src.email,
                    centroid: src.centroid,
                    exemplars: src.exemplars,
                    totalSpeechSeconds: src.totalSpeechSeconds,
                    sampleCount: src.sampleCount,
                    lastUpdatedAt: now,
                    contributions: srcContribs
                )
                let rebuilt = rebuiltVoiceprint(
                    from: seed,
                    contributions: srcContribs,
                    fallbackDisplayName: src.displayName,
                    fallbackEmail: src.email,
                    now: now
                )
                src.centroid = rebuilt.centroid
                src.exemplars = rebuilt.exemplars
                src.totalSpeechSeconds = rebuilt.totalSpeechSeconds
                src.sampleCount = rebuilt.sampleCount
                src.lastUpdatedAt = rebuilt.lastUpdatedAt
                src.contributions = rebuilt.contributions
            }
            out.append(src)
        }
        return out
    }

    private static func rebuiltVoiceprintFromMergedSources(
        base: SpeakerVoiceprint,
        sources: [MergedVoiceprintSnapshot],
        now: Date
    ) -> SpeakerVoiceprint {
        guard !sources.isEmpty else { return base }
        var accum = [Float](repeating: 0, count: embeddingDimension)
        var totalSpeech: Double = 0
        var totalSamples = 0
        var candidateExemplars: [[Float]] = []
        for src in sources {
            let speech = max(1.0, src.totalSpeechSeconds)
            if let norm = l2Normalize(src.centroid) {
                let w = Float(speech)
                for i in 0..<embeddingDimension {
                    accum[i] += norm[i] * w
                }
                candidateExemplars.append(norm)
            }
            for ex in src.exemplars {
                if let norm = l2Normalize(ex) {
                    candidateExemplars.append(norm)
                }
            }
            totalSpeech += src.totalSpeechSeconds
            totalSamples += max(1, src.sampleCount)
        }
        let centroid = l2Normalize(accum) ?? base.centroid
        var exemplars: [[Float]] = []
        for vec in candidateExemplars.sorted(by: {
            cosineSimilarity($0, centroid) > cosineSimilarity($1, centroid)
        }) {
            let dup = exemplars.contains { cosineSimilarity($0, vec) >= 0.985 }
            if !dup {
                exemplars.append(vec)
                if exemplars.count >= maxExemplarsPerSpeaker { break }
            }
        }
        if exemplars.isEmpty { exemplars = [centroid] }
        var updated = base
        updated.centroid = centroid
        updated.exemplars = exemplars
        updated.totalSpeechSeconds = totalSpeech
        updated.sampleCount = max(1, totalSamples)
        updated.lastUpdatedAt = now
        return updated
    }

    private static func rebuiltVoiceprintBlendingLegacySources(
        base: SpeakerVoiceprint,
        legacySources: [MergedVoiceprintSnapshot],
        now: Date
    ) -> SpeakerVoiceprint {
        guard !legacySources.isEmpty else { return base }
        var combinedSources: [MergedVoiceprintSnapshot] = [
            MergedVoiceprintSnapshot(
                personKey: base.personKey,
                displayName: base.displayName,
                email: base.email,
                centroid: base.centroid,
                exemplars: base.exemplars,
                totalSpeechSeconds: base.totalSpeechSeconds,
                sampleCount: base.sampleCount,
                lastUpdatedAt: base.lastUpdatedAt,
                contributions: base.contributions
            )
        ]
        combinedSources.append(contentsOf: legacySources)
        return rebuiltVoiceprintFromMergedSources(base: base, sources: combinedSources, now: now)
    }

    private func resolveVoiceprint(
        for candidate: CandidatePerson,
        in voiceprints: [String: SpeakerVoiceprint]
    ) -> SpeakerVoiceprint? {
        if let direct = Self.sanitizedVoiceprint(voiceprints[candidate.personKey]) {
            return direct
        }
        for (_, rawVP) in voiceprints.sorted(by: { $0.key < $1.key }) {
            if let vp = Self.sanitizedVoiceprint(rawVP), vp.matches(candidate: candidate) {
                return vp
            }
        }
        // Fallback: if candidate has email key but was enrolled earlier by name only, match uniquely.
        let lowerName = candidate.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerName.isEmpty && !lowerName.contains("@") {
            for nameKey in ["name:\(lowerName)", lowerName] {
                if let byNameKey = Self.sanitizedVoiceprint(voiceprints[nameKey]) {
                    return byNameKey
                }
            }
        }
        let targetFoldedName = Self.foldedDisplayName(candidate.displayName)
        let matchingByName = voiceprints.values.compactMap { vp -> SpeakerVoiceprint? in
            guard Self.foldedDisplayName(vp.displayName) == targetFoldedName else {
                return nil
            }
            return Self.sanitizedVoiceprint(vp)
        }
        return matchingByName.count == 1 ? matchingByName.first : nil
    }

    private static func foldedDisplayName(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nil)
    }

    private func readValidPayloadOrNil() -> VaultPayload? {
        if case .valid(let payload) = readVaultPayloadState() {
            return payload
        }
        return nil
    }

    private func readVaultPayloadState() -> VaultReadState {
        guard fileManager.fileExists(atPath: vaultURL.path) else {
            return .missing
        }
        do {
            let data = try Data(contentsOf: vaultURL)
            let decoded = try makeDecoder().decode(VaultPayload.self, from: data)
            return .valid(decoded)
        } catch {
            return .corrupt
        }
    }

    private func writeVaultPayload(_ payload: VaultPayload) throws {
        try ensureSecureDirectory(rootURL)
        let data = try makeEncoder().encode(payload)
        try writeSecure(data, to: vaultURL)
        coordinator.bumpMutationRevision()
    }

    private func ensureSecureDirectory(_ url: URL) throws {
        try fileManager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        ModelCacheBackupExclusion.excludeDirectory(rootURL, fileManager: fileManager)
    }

    /// Creates an owner-only (`0o600`) temporary file via `open(..., O_EXCL, 0o600)`
    /// before writing a single byte, then atomically renames it into place.
    private func writeSecure(_ data: Data, to url: URL) throws {
        let dirURL = url.deletingLastPathComponent()
        let tempURL = dirURL.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = tempURL.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw MeetingVoiceprintVaultError.secureFileWriteFailed(errno)
        }

        var moved = false
        var fdOpen = true
        defer {
            if fdOpen {
                _ = Darwin.close(fd)
            }
            if !moved {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        var remaining = data.count
        var offset = 0
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw MeetingVoiceprintVaultError.secureFileWriteFailed(errno)
                }
                offset += written
                remaining -= written
            }
        }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0,
              Darwin.fsync(fd) == 0 else {
            throw MeetingVoiceprintVaultError.secureFileWriteFailed(errno)
        }
        guard Darwin.close(fd) == 0 else {
            fdOpen = false
            throw MeetingVoiceprintVaultError.secureFileWriteFailed(errno)
        }
        fdOpen = false

        let renameResult = tempURL.withUnsafeFileSystemRepresentation { src in
            url.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return Int32(-1) }
                return Darwin.rename(src, dst)
            }
        }
        guard renameResult == 0 else {
            throw MeetingVoiceprintVaultError.secureFileWriteFailed(errno)
        }
        moved = true
    }

    private func pruneOldMeetingClusterFiles(now: Date) {
        guard let files = try? fileManager.contentsOfDirectory(
            at: meetingClustersDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, modified: Date)] = []
        for file in files where file.pathExtension == "json" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            if now.timeIntervalSince(modified) > Self.maxMeetingClusterAgeSeconds {
                try? fileManager.removeItem(at: file)
            } else {
                entries.append((file, modified))
            }
        }
        if entries.count > Self.maxRetainedMeetingClusterFiles {
            let sorted = entries.sorted { $0.modified > $1.modified }
            for stale in sorted.dropFirst(Self.maxRetainedMeetingClusterFiles) {
                try? fileManager.removeItem(at: stale.url)
            }
        }
    }

    private func canonicalDiskVoiceprint(_ vp: SpeakerVoiceprint?) -> SpeakerVoiceprint? {
        guard let vp else { return nil }
        do {
            let data = try makeEncoder().encode(vp)
            return try makeDecoder().decode(SpeakerVoiceprint.self, from: data)
        } catch {
            return vp
        }
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func defaultRootURL() -> URL {
        AppSupportPaths.resonantRoot()
            .appendingPathComponent("VoiceProfile", isDirectory: true)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
