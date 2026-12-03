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

    /// Process-wide serializer + monotonic clear generation tracker keyed by standardized vault path.
    private final class CoordinatorRegistry: @unchecked Sendable {
        final class RootCoordinator: @unchecked Sendable {
            private let lock = NSRecursiveLock()
            private var clearGeneration: UInt64 = 0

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
                lock.unlock()
            }

            func currentGeneration() -> UInt64 {
                lock.lock()
                defer { lock.unlock() }
                return clearGeneration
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

    func loadAllVoiceprints() -> [SpeakerVoiceprint] {
        let (_, payload) = coordinator.withLock { _ in
            readValidPayloadOrNil()
        }
        guard let payload = payload ?? nil else { return [] }
        return payload.voiceprints.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    func voiceprint(forPersonKey personKey: String) -> SpeakerVoiceprint? {
        let key = personKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let (_, payload) = coordinator.withLock { _ in
            readValidPayloadOrNil()
        }
        return (payload ?? nil)?.voiceprints[key]
    }

    /// Resolves a stored voiceprint for `candidate` using personKey, email, or unique display-name match.
    func voiceprint(for candidate: CandidatePerson) -> SpeakerVoiceprint? {
        let (_, match) = coordinator.withLock { _ -> SpeakerVoiceprint? in
            guard let payload = readValidPayloadOrNil() else { return nil }
            return resolveVoiceprint(for: candidate, in: payload.voiceprints)
        }
        return match ?? nil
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
        meetingID: UUID,
        in payload: inout VaultPayload,
        now: Date
    ) -> Bool {
        guard let matched = resolveVoiceprint(for: candidate, in: payload.voiceprints),
              let sanitized = Self.sanitizedVoiceprint(matched),
              var contribs = sanitized.contributions,
              contribs.contains(where: { $0.meetingID == meetingID }) else {
            return false
        }

        contribs.removeAll { $0.meetingID == meetingID }
        if contribs.isEmpty {
            payload.voiceprints.removeValue(forKey: sanitized.personKey)
        } else {
            payload.voiceprints[sanitized.personKey] = Self.rebuiltVoiceprint(
                from: sanitized,
                contributions: contribs,
                fallbackDisplayName: sanitized.displayName,
                fallbackEmail: sanitized.email,
                now: now
            )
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
                guard let sanitized = Self.sanitizedVoiceprint(rawVP),
                      var contribs = sanitized.contributions,
                      contribs.contains(where: { $0.meetingID == meetingID }) else {
                    continue
                }
                changed = true
                contribs.removeAll { $0.meetingID == meetingID }
                if contribs.isEmpty {
                    payload.voiceprints.removeValue(forKey: key)
                } else {
                    payload.voiceprints[key] = Self.rebuiltVoiceprint(
                        from: sanitized,
                        contributions: contribs,
                        fallbackDisplayName: sanitized.displayName,
                        fallbackEmail: sanitized.email,
                        now: now
                    )
                }
            }
            if changed {
                try? writeVaultPayload(payload)
            }
        }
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
        let (_, payload) = coordinator.withLock { _ in
            readValidPayloadOrNil()
        }
        guard let payload = payload ?? nil, !payload.voiceprints.isEmpty else {
            return [:]
        }

        // Pre-index stored voiceprints by canonical key and unique lowercase displayName so
        // large calendar candidate lists resolve in O(N + M) rather than O(N * M).
        var sanitizedByKey: [String: SpeakerVoiceprint] = [:]
        var byLowerName: [String: SpeakerVoiceprint?] = [:]
        for (key, rawVP) in payload.voiceprints {
            guard let vp = Self.sanitizedVoiceprint(rawVP) else { continue }
            sanitizedByKey[key] = vp
            let lowerName = vp.displayName.lowercased()
            if byLowerName.index(forKey: lowerName) == nil {
                byLowerName[lowerName] = vp
            } else {
                byLowerName[lowerName] = .some(nil)
            }
        }

        var matchedVoiceprints: [(personKey: String, vp: SpeakerVoiceprint)] = []
        matchedVoiceprints.reserveCapacity(min(candidates.count, sanitizedByKey.count + 4))
        for candidate in candidates {
            if let direct = sanitizedByKey[candidate.personKey] {
                matchedVoiceprints.append((candidate.personKey, direct))
            } else {
                let lowerName = candidate.displayName.lowercased()
                if let byNameKey = sanitizedByKey["name:\(lowerName)"] {
                    matchedVoiceprints.append((candidate.personKey, byNameKey))
                } else if let entry = byLowerName[lowerName], let unique = entry {
                    matchedVoiceprints.append((candidate.personKey, unique))
                }
            }
        }
        guard !matchedVoiceprints.isEmpty else { return [:] }

        var scores: [String: [String: Float]] = [:]
        for (clusterKey, rawEmbedding) in clusterEmbeddings {
            guard let embedding = Self.l2Normalize(rawEmbedding) else { continue }
            var row: [String: Float] = [:]
            for item in matchedVoiceprints {
                row[item.personKey] = Self.similarity(embedding: embedding, to: item.vp)
            }
            if !row.isEmpty {
                scores[clusterKey] = row
            }
        }
        return scores
    }

    /// Matches acoustic clusters to candidate people 1:1 via the Hungarian solver.
    func matchClusters(
        clusterEmbeddings: [String: [Float]],
        calendarCandidates: [CandidatePerson],
        allowGlobalFallback: Bool = false
    ) -> [String: VoiceprintMatch] {
        guard !clusterEmbeddings.isEmpty else { return [:] }
        let (_, payload) = coordinator.withLock { _ in
            readValidPayloadOrNil()
        }
        guard let payload = payload ?? nil, !payload.voiceprints.isEmpty else { return [:] }

        let activeCandidates: [CandidatePerson]
        let isGlobalFallback: Bool
        if !calendarCandidates.isEmpty {
            activeCandidates = calendarCandidates
            isGlobalFallback = false
        } else if allowGlobalFallback {
            activeCandidates = payload.voiceprints.values.map {
                CandidatePerson(personKey: $0.personKey, displayName: $0.displayName, email: $0.email)
            }
            isGlobalFallback = true
        } else {
            return [:]
        }

        let enrolledCandidates = activeCandidates.filter {
            resolveVoiceprint(for: $0, in: payload.voiceprints) != nil
        }
        guard !enrolledCandidates.isEmpty else { return [:] }

        let clusterKeys = clusterEmbeddings.keys.sorted()
        let autoThreshold = isGlobalFallback ? Self.globalAutoAssignThreshold : Self.calendarAutoAssignThreshold
        let autoMargin = isGlobalFallback ? Self.globalAutoAssignMargin : Self.calendarAutoAssignMargin
        let suggestThreshold = isGlobalFallback ? Self.globalSuggestThreshold : Self.calendarSuggestThreshold

        var matrix: [[Double]] = []
        matrix.reserveCapacity(clusterKeys.count)
        for clusterKey in clusterKeys {
            guard let embedding = Self.l2Normalize(clusterEmbeddings[clusterKey] ?? []) else {
                matrix.append(Array(repeating: 0, count: enrolledCandidates.count))
                continue
            }
            let row = enrolledCandidates.map { candidate -> Double in
                guard let vp = resolveVoiceprint(for: candidate, in: payload.voiceprints) else { return 0 }
                return Double(Self.similarity(embedding: embedding, to: vp))
            }
            matrix.append(row)
        }

        let assignment = HungarianSolver.maxScoreAssignment(scores: matrix)
        var matches: [String: VoiceprintMatch] = [:]

        for (rowIndex, colIndex) in assignment.enumerated() where colIndex >= 0 {
            let similarity = Float(matrix[rowIndex][colIndex])
            guard similarity >= suggestThreshold else { continue }

            // Check margin against runner-up candidate in the row.
            let runnerUp = matrix[rowIndex].enumerated()
                .filter { $0.offset != colIndex }
                .map { Float($0.element) }
                .max() ?? 0
            let hasMargin = enrolledCandidates.count < 2 || (similarity - runnerUp) >= autoMargin
            let isAuto = similarity >= autoThreshold && hasMargin

            matches[clusterKeys[rowIndex]] = VoiceprintMatch(
                candidate: enrolledCandidates[colIndex],
                similarity: similarity,
                isAutoAssignable: isAuto
            )
        }

        return matches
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
        now: Date
    ) -> Bool {
        var existingRecord: SpeakerVoiceprint? = sanitizedVoiceprint(payload.voiceprints[candidate.personKey])
        // If this person was previously enrolled under a name-only key and we now
        // have their email key, promote the record cleanly to avoid duplicates.
        var migratedOldNameKey: String?
        if existingRecord == nil, candidate.email != nil {
            let nameKey = "name:\(candidate.displayName.lowercased())"
            if let oldNameRecord = sanitizedVoiceprint(payload.voiceprints[nameKey]) {
                existingRecord = SpeakerVoiceprint(
                    personKey: candidate.personKey,
                    displayName: candidate.displayName,
                    email: candidate.email ?? oldNameRecord.email,
                    centroid: oldNameRecord.centroid,
                    exemplars: oldNameRecord.exemplars,
                    totalSpeechSeconds: oldNameRecord.totalSpeechSeconds,
                    sampleCount: oldNameRecord.sampleCount,
                    lastUpdatedAt: oldNameRecord.lastUpdatedAt,
                    contributions: oldNameRecord.contributions
                )
                migratedOldNameKey = nameKey
            }
        }

        if var existing = existingRecord {
            // Reject outlier updates unless explicitly overridden so a misattribution
            // or rogue speaker sample cannot poison an established voiceprint.
            if !allowOutlierOverride, existing.sampleCount >= 1 {
                let similarity = cosineSimilarity(normalizedEmbedding, existing.centroid)
                if similarity < minimumUpdateCentroidSimilarity {
                    return false
                }
            }

            if let sourceMeetingID {
                var contribs = existing.contributions ?? []
                contribs.removeAll { $0.meetingID == sourceMeetingID }
                contribs.append(MeetingContribution(
                    meetingID: sourceMeetingID,
                    embedding: normalizedEmbedding,
                    speechSeconds: speechSeconds,
                    recordedAt: now
                ))
                existing = rebuiltVoiceprint(
                    from: existing,
                    contributions: contribs,
                    fallbackDisplayName: candidate.displayName,
                    fallbackEmail: candidate.email,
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

                if !candidate.displayName.contains("@") || existing.displayName.contains("@") {
                    existing.displayName = candidate.displayName
                }
                if existing.email == nil, let email = candidate.email {
                    existing.email = email
                }
                existing.totalSpeechSeconds += speechSeconds
                existing.sampleCount += 1
                existing.lastUpdatedAt = now
            }

            if let migratedOldNameKey {
                payload.voiceprints.removeValue(forKey: migratedOldNameKey)
            }
            payload.voiceprints[candidate.personKey] = existing
        } else {
            let contributions: [MeetingContribution]? = sourceMeetingID.map {
                [MeetingContribution(
                    meetingID: $0,
                    embedding: normalizedEmbedding,
                    speechSeconds: speechSeconds,
                    recordedAt: now
                )]
            }
            payload.voiceprints[candidate.personKey] = SpeakerVoiceprint(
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
            contributions: sorted
        )
    }

    private func resolveVoiceprint(
        for candidate: CandidatePerson,
        in voiceprints: [String: SpeakerVoiceprint]
    ) -> SpeakerVoiceprint? {
        if let direct = Self.sanitizedVoiceprint(voiceprints[candidate.personKey]) {
            return direct
        }
        // Fallback: if candidate has email key but was enrolled earlier by name only, match uniquely.
        let lowerName = candidate.displayName.lowercased()
        let nameKey = "name:\(lowerName)"
        if let byNameKey = Self.sanitizedVoiceprint(voiceprints[nameKey]) {
            return byNameKey
        }
        let matchingByName = voiceprints.values.compactMap { vp -> SpeakerVoiceprint? in
            guard vp.displayName.caseInsensitiveCompare(candidate.displayName) == .orderedSame else {
                return nil
            }
            return Self.sanitizedVoiceprint(vp)
        }
        return matchingByName.count == 1 ? matchingByName.first : nil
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
