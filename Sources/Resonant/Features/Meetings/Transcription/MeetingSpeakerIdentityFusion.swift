import Foundation

/// Combines acoustic WeSpeaker voiceprint similarity, Accessibility active-speaker
/// observations, and calendar invite attendee metadata via optimal 1:1 Hungarian
/// assignment to resolve remote speaker identities locally.
enum MeetingSpeakerIdentityFusion {

    struct AutoEnrollment: Sendable, Equatable {
        let candidate: MeetingVoiceprintVault.CandidatePerson
        let embedding: [Float]
        let speechSeconds: Double
        let confidence: Float
    }

    struct FusionResult: Sendable, Equatable {
        let resolvedAliases: MeetingSpeakerAliasMap
        let autoEnrollments: [AutoEnrollment]
    }

    /// Lag window accounting for UI active-speaker indicator latency relative to
    /// acoustic speech onset/offset.
    private static let uiLagEarlySeconds: TimeInterval = 0.3
    private static let uiLagLateSeconds: TimeInterval = 0.9

    static func calendarCandidates(
        from captureContext: MeetingCaptureContext?,
        userDisplayName: String?,
        userEmail: String?,
        additionalLocalNames: [String] = []
    ) -> [MeetingVoiceprintVault.CandidatePerson] {
        guard let captureContext else { return [] }

        var localNames = Set<String>()
        for candidate in ([userDisplayName] + additionalLocalNames) {
            if let cleaned = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !cleaned.isEmpty {
                localNames.insert(cleaned)
            }
        }
        let localEmail = userEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func isLocal(name: String?, email: String?) -> Bool {
            if let localEmail, !localEmail.isEmpty,
               let email = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               email == localEmail {
                return true
            }
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !name.isEmpty,
               localNames.contains(name) {
                return true
            }
            return false
        }

        let paired: [MeetingPerson]
        if captureContext.attendeeNames.count + captureContext.attendeeEmails.count > 80 {
            paired = fastPairAttendees(
                names: captureContext.attendeeNames,
                emails: captureContext.attendeeEmails
            )
        } else {
            paired = MeetingPerson.pair(
                names: captureContext.attendeeNames,
                emails: captureContext.attendeeEmails
            )
        }
        var result: [MeetingVoiceprintVault.CandidatePerson] = []
        var seenKeys = Set<String>()

        func appendIfValid(name: String?, email: String?) {
            let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let trimmedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let cleanEmail = (trimmedEmail?.isEmpty == false) ? trimmedEmail : nil
            guard !isLocal(name: trimmedName, email: cleanEmail) else { return }

            let effectiveName = trimmedName.isEmpty ? (cleanEmail ?? "") : trimmedName
            guard !effectiveName.isEmpty else { return }
            let candidate = MeetingVoiceprintVault.CandidatePerson(
                displayName: effectiveName,
                email: cleanEmail
            )
            if seenKeys.insert(candidate.personKey).inserted {
                result.append(candidate)
            }
        }

        for person in paired {
            appendIfValid(name: person.name, email: person.email)
        }
        if let organizer = captureContext.organizerName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !organizer.isEmpty {
            let alreadyRepresented = organizer.contains("@")
                ? result.contains(where: { $0.email?.caseInsensitiveCompare(organizer) == .orderedSame })
                : result.contains(where: { $0.displayName.caseInsensitiveCompare(organizer) == .orderedSame })
            if !alreadyRepresented {
                if organizer.contains("@") {
                    appendIfValid(name: nil, email: organizer)
                } else {
                    appendIfValid(name: organizer, email: nil)
                }
            }
        }

        return result
    }

    private static func fastPairAttendees(names: [String], emails: [String]) -> [MeetingPerson] {
        func alphanumericKey(_ value: String) -> String {
            String(value.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        }

        var cleanEmails: [String] = []
        var emailSet = Set<String>()
        for rawEmail in emails {
            let trimmed = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard trimmed.contains("@"), emailSet.insert(trimmed).inserted else { continue }
            cleanEmails.append(trimmed)
        }

        var cleanNames: [String] = []
        for rawName in names {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.contains("@") {
                let lower = trimmed.lowercased()
                if emailSet.insert(lower).inserted {
                    cleanEmails.append(lower)
                }
            } else {
                cleanNames.append(trimmed)
            }
        }

        var emailIndicesByLocalKey: [String: [Int]] = [:]
        for (idx, email) in cleanEmails.enumerated() {
            let local = String(email.split(separator: "@").first ?? "")
            let key = alphanumericKey(local)
            guard !key.isEmpty else { continue }
            emailIndicesByLocalKey[key, default: []].append(idx)
        }

        var usedEmailIndices = Set<Int>()
        var people: [MeetingPerson] = []
        people.reserveCapacity(max(cleanEmails.count, cleanNames.count))

        for name in cleanNames {
            let key = alphanumericKey(name)
            if !key.isEmpty,
               let indices = emailIndicesByLocalKey[key],
               indices.count == 1,
               let emailIdx = indices.first,
               usedEmailIndices.insert(emailIdx).inserted {
                people.append(MeetingPerson(name: name, email: cleanEmails[emailIdx]))
            } else {
                people.append(MeetingPerson(name: name, email: nil))
            }
        }
        for (idx, email) in cleanEmails.enumerated() where !usedEmailIndices.contains(idx) {
            people.append(MeetingPerson(name: nil, email: email))
        }
        return people
    }

    static func fuse(
        remoteClusterKeys: [String],
        clusterEmbeddings: [String: [Float]],
        cleanSpeechDurations: [String: Double],
        mediaSpansByCluster: [String: [(start: TimeInterval, end: TimeInterval)]],
        uiObservations: [MeetingActiveSpeakerObserver.Observation],
        captureContext: MeetingCaptureContext?,
        userDisplayName: String?,
        userEmail: String?,
        additionalLocalNames: [String] = [],
        vault: MeetingVoiceprintVault,
        allowSingleSpeakerCalendarFallback: Bool = true,
        allowAutoEnrollment: Bool = true
    ) -> FusionResult {
        let uniqueClusters = Array(Set(remoteClusterKeys)).sorted()
        guard !uniqueClusters.isEmpty else {
            return FusionResult(resolvedAliases: [:], autoEnrollments: [])
        }

        let calendarPeople = calendarCandidates(
            from: captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail,
            additionalLocalNames: additionalLocalNames
        )

        let voiceprintSnapshot = vault.loadVoiceprintSnapshot()
        let storedVoiceprints = voiceprintSnapshot.allVoiceprints

        // 1:1 calendar alias shortcut (online calls only, never in Room Mode or when
        // contradicting an existing voiceprint in the local vault). Calendar invites
        // alone never trigger biometric auto-enrollment without UI corroboration.
        if allowSingleSpeakerCalendarFallback,
           uniqueClusters.count == 1,
           calendarPeople.count == 1,
           uiObservations.isEmpty,
           let onlyCluster = uniqueClusters.first,
           let onlyPerson = calendarPeople.first {
            let contradiction = hasVoiceprintContradiction(
                embedding: clusterEmbeddings[onlyCluster],
                for: onlyPerson,
                in: storedVoiceprints,
                voiceprintSnapshot: voiceprintSnapshot
            )
            if !contradiction {
                return FusionResult(
                    resolvedAliases: [onlyCluster: onlyPerson.displayName],
                    autoEnrollments: []
                )
            }
        }

        // Build candidate pool: calendar invitees + UI-observed names, or global
        // voiceprints if no calendar invite or UI evidence exists.
        var allCandidates = calendarPeople
        var uiNameToCandidateKey: [String: String] = [:]

        // Pre-calculate UI evidence per (cluster, normalizedUIName).
        let uiEvidence = correlateUI(
            clusterKeys: uniqueClusters,
            mediaSpansByCluster: mediaSpansByCluster,
            observations: uiObservations
        )

        let uniqueUINames = Set(uiObservations.map(\.speakerName))
        for rawName in uniqueUINames.sorted() {
            let lower = rawName.lowercased()
            if let matchedCalendar = matchUINameToCalendar(rawName, among: calendarPeople) {
                uiNameToCandidateKey[lower] = matchedCalendar.personKey
            } else {
                let uiCandidate = MeetingVoiceprintVault.CandidatePerson(displayName: rawName, email: nil)
                if !allCandidates.contains(where: { $0.personKey == uiCandidate.personKey }) {
                    allCandidates.append(uiCandidate)
                }
                uiNameToCandidateKey[lower] = uiCandidate.personKey
            }
        }

        let isGlobalFallback = calendarPeople.isEmpty && uiEvidence.isEmpty
        if isGlobalFallback {
            for vp in storedVoiceprints {
                let candidate = MeetingVoiceprintVault.CandidatePerson(
                    personKey: vp.personKey,
                    displayName: vp.displayName,
                    email: vp.email
                )
                if !allCandidates.contains(where: { $0.personKey == candidate.personKey }) {
                    allCandidates.append(candidate)
                }
            }
        }

        guard !allCandidates.isEmpty else {
            return FusionResult(resolvedAliases: [:], autoEnrollments: [])
        }

        // Merge calendar/UI aliases that resolve to the exact same enrolled voiceprint so an
        // unpaired name + email for one person never split probability and lose margin.
        var voiceprintByLowerName: [String: MeetingVoiceprintVault.SpeakerVoiceprint?] = [:]
        var voiceprintByKey: [String: MeetingVoiceprintVault.SpeakerVoiceprint] = [:]
        for vp in storedVoiceprints {
            voiceprintByKey[vp.personKey] = vp
            for aliasKey in vp.allPersonKeys {
                voiceprintByKey[aliasKey] = voiceprintByKey[aliasKey] ?? vp
            }
            let lowerName = vp.displayName.lowercased()
            if voiceprintByLowerName.index(forKey: lowerName) == nil {
                voiceprintByLowerName[lowerName] = vp
            } else {
                voiceprintByLowerName[lowerName] = .some(nil)
            }
        }

        func canonicalVoiceprint(for candidate: MeetingVoiceprintVault.CandidatePerson) -> MeetingVoiceprintVault.SpeakerVoiceprint? {
            if let direct = voiceprintByKey[candidate.personKey] { return direct }
            if let email = candidate.email?.lowercased(), let byEmail = voiceprintByKey[email] {
                return byEmail
            }
            let lowerName = candidate.displayName.lowercased()
            if let byName = voiceprintByKey["name:\(lowerName)"] { return byName }
            if let entry = voiceprintByLowerName[lowerName], let unique = entry { return unique }
            return nil
        }

        var mergedCandidates: [MeetingVoiceprintVault.CandidatePerson] = []
        var mergedIndexByVPKey: [String: Int] = [:]
        var mergedIndexByCandidateKey: [String: Int] = [:]
        var calendarKeys = Set(calendarPeople.map(\.personKey))

        for candidate in allCandidates {
            if let vp = canonicalVoiceprint(for: candidate),
               let existingIdx = mergedIndexByVPKey[vp.personKey] {
                let existing = mergedCandidates[existingIdx]
                let preferNewName = existing.displayName.contains("@") && !candidate.displayName.contains("@")
                let preferredName = preferNewName ? candidate.displayName : existing.displayName
                let preferredEmail = existing.email ?? candidate.email ?? vp.email
                mergedCandidates[existingIdx] = MeetingVoiceprintVault.CandidatePerson(
                    personKey: existing.personKey,
                    displayName: preferredName,
                    email: preferredEmail
                )
                mergedIndexByCandidateKey[candidate.personKey] = existingIdx
                if calendarKeys.contains(candidate.personKey) {
                    calendarKeys.insert(existing.personKey)
                }
            } else {
                let idx = mergedCandidates.count
                mergedCandidates.append(candidate)
                mergedIndexByCandidateKey[candidate.personKey] = idx
                if let vp = canonicalVoiceprint(for: candidate) {
                    mergedIndexByVPKey[vp.personKey] = idx
                }
            }
        }
        allCandidates = mergedCandidates
        for (lower, key) in uiNameToCandidateKey {
            if let idx = mergedIndexByCandidateKey[key] {
                uiNameToCandidateKey[lower] = allCandidates[idx].personKey
            }
        }

        let voiceprintScores = voiceprintSnapshot.similarityMatrix(
            clusterEmbeddings: clusterEmbeddings,
            candidates: allCandidates
        )

        var preScores: [[Double]] = Array(
            repeating: Array(repeating: 0, count: allCandidates.count),
            count: uniqueClusters.count
        )
        var preUIStrong: [[Bool]] = Array(
            repeating: Array(repeating: false, count: allCandidates.count),
            count: uniqueClusters.count
        )
        var candidateHasEvidence = [Bool](repeating: false, count: allCandidates.count)

        for (r, cluster) in uniqueClusters.enumerated() {
            let vpRow = voiceprintScores[cluster] ?? [:]
            for (c, candidate) in allCandidates.enumerated() {
                let vpScore = Double(vpRow[candidate.personKey] ?? 0)
                let uiScore = aggregateUIScore(
                    cluster: cluster,
                    candidateKey: candidate.personKey,
                    uiNameToCandidateKey: uiNameToCandidateKey,
                    uiEvidence: uiEvidence,
                    isCalendarAttendee: calendarKeys.contains(candidate.personKey),
                    hasCalendarContext: !calendarPeople.isEmpty
                )
                let bonus: Double = (vpScore >= 0.62 && uiScore.score >= 0.65) ? 0.06 : 0
                let combined = min(1.0, max(vpScore, uiScore.score) + bonus)
                preScores[r][c] = combined
                preUIStrong[r][c] = uiScore.strongForEnrollment
                if combined > 0 || uiScore.strongForEnrollment {
                    candidateHasEvidence[c] = true
                }
            }
        }

        // Drop unsupported invitees before building the Hungarian matrix so large
        // calendar events (e.g. 1,000-person all-hands) stay O(k^3) in active speakers.
        let supportedIndices = allCandidates.indices.filter { candidateHasEvidence[$0] }
        guard !supportedIndices.isEmpty else {
            return FusionResult(resolvedAliases: [:], autoEnrollments: [])
        }

        let candidates = supportedIndices.map { allCandidates[$0] }
        let scoreMatrix = preScores.map { row in supportedIndices.map { row[$0] } }
        let uiStrongMatrix = preUIStrong.map { row in supportedIndices.map { row[$0] } }

        let autoThreshold = isGlobalFallback
            ? MeetingVoiceprintVault.globalAutoAssignThreshold
            : MeetingVoiceprintVault.calendarAutoAssignThreshold
        let marginThreshold = isGlobalFallback
            ? MeetingVoiceprintVault.globalAutoAssignMargin
            : MeetingVoiceprintVault.calendarAutoAssignMargin

        let assignment = HungarianSolver.maxScoreAssignment(scores: scoreMatrix)
        var resolvedAliases: MeetingSpeakerAliasMap = [:]
        var autoEnrollments: [AutoEnrollment] = []

        for (rowIndex, colIndex) in assignment.enumerated() where colIndex >= 0 {
            let cluster = uniqueClusters[rowIndex]
            let candidate = candidates[colIndex]
            let score = Float(scoreMatrix[rowIndex][colIndex])
            let runnerUp = scoreMatrix[rowIndex].enumerated()
                .filter { $0.offset != colIndex }
                .map { Float($0.element) }
                .max() ?? 0
            let hasMargin = candidates.count < 2 || (score - runnerUp) >= marginThreshold
            let isStrongUI = uiStrongMatrix[rowIndex][colIndex]

            guard (score >= autoThreshold && hasMargin) || isStrongUI else {
                continue
            }

            let contradiction = hasVoiceprintContradiction(
                embedding: clusterEmbeddings[cluster],
                for: candidate,
                in: storedVoiceprints,
                voiceprintSnapshot: voiceprintSnapshot
            )
            // Block any alias assignment when acoustic evidence directly contradicts
            // a stored voiceprint for that candidate or strongly matches someone else.
            if contradiction {
                continue
            }

            resolvedAliases[cluster] = candidate.displayName

            // Auto-enroll only when explicitly enabled, corroborated by strong UI +
            // calendar invite, free of voiceprint contradiction, and long enough.
            if allowAutoEnrollment,
               !contradiction,
               isStrongUI,
               calendarKeys.contains(candidate.personKey),
               let embedding = clusterEmbeddings[cluster],
               let cleanSeconds = cleanSpeechDurations[cluster],
               cleanSeconds >= 5.0 {
                autoEnrollments.append(AutoEnrollment(
                    candidate: candidate,
                    embedding: embedding,
                    speechSeconds: cleanSeconds,
                    confidence: score
                ))
            }
        }

        return FusionResult(
            resolvedAliases: resolvedAliases,
            autoEnrollments: autoEnrollments
        )
    }

    private static func hasVoiceprintContradiction(
        embedding rawEmbedding: [Float]?,
        for candidate: MeetingVoiceprintVault.CandidatePerson,
        in storedVoiceprints: [MeetingVoiceprintVault.SpeakerVoiceprint],
        voiceprintSnapshot: MeetingVoiceprintVault.VoiceprintSnapshot
    ) -> Bool {
        guard let rawEmbedding,
              let normalized = MeetingVoiceprintVault.l2Normalize(rawEmbedding) else {
            return false
        }
        if let existingForCandidate = voiceprintSnapshot.voiceprint(for: candidate) {
            if MeetingVoiceprintVault.similarity(embedding: normalized, to: existingForCandidate)
                < MeetingVoiceprintVault.minimumUpdateCentroidSimilarity {
                return true
            }
        }
        let targetName = candidate.displayName.lowercased()
        for other in storedVoiceprints {
            let isSame = other.matches(candidate: candidate)
                || (candidate.email == nil && other.displayName.lowercased() == targetName)
            guard !isSame else { continue }
            if MeetingVoiceprintVault.similarity(embedding: normalized, to: other)
                >= MeetingVoiceprintVault.calendarAutoAssignThreshold {
                return true
            }
        }
        return false
    }

    // MARK: - UI Correlation Helpers

    private struct UIEvidenceMatrix {
        var isEmpty: Bool { totalHitsByCluster.isEmpty }
        var hitsByClusterAndName: [String: [String: Int]] = [:]
        var distinctSpansByClusterAndName: [String: [String: Int]] = [:]
        var totalHitsByCluster: [String: Int] = [:]
        var totalHitsByName: [String: Int] = [:]
    }

    private static func correlateUI(
        clusterKeys: [String],
        mediaSpansByCluster: [String: [(start: TimeInterval, end: TimeInterval)]],
        observations: [MeetingActiveSpeakerObserver.Observation]
    ) -> UIEvidenceMatrix {
        var matrix = UIEvidenceMatrix()
        guard !observations.isEmpty else { return matrix }

        for cluster in clusterKeys {
            guard let spans = mediaSpansByCluster[cluster], !spans.isEmpty else { continue }
            var matchedSpanIndicesByName: [String: Set<Int>] = [:]

            for obs in observations {
                let t = obs.mediaOffsetSeconds
                for (spanIdx, span) in spans.enumerated() {
                    let windowStart = span.start - uiLagEarlySeconds
                    let windowEnd = span.end + uiLagLateSeconds
                    if t >= windowStart && t <= windowEnd {
                        let lowerName = obs.speakerName.lowercased()
                        matrix.hitsByClusterAndName[cluster, default: [:]][lowerName, default: 0] += 1
                        matrix.totalHitsByCluster[cluster, default: 0] += 1
                        matrix.totalHitsByName[lowerName, default: 0] += 1
                        matchedSpanIndicesByName[lowerName, default: []].insert(spanIdx)
                        break
                    }
                }
            }

            for (lowerName, spanSet) in matchedSpanIndicesByName {
                matrix.distinctSpansByClusterAndName[cluster, default: [:]][lowerName] = spanSet.count
            }
        }

        return matrix
    }

    private static func aggregateUIScore(
        cluster: String,
        candidateKey: String,
        uiNameToCandidateKey: [String: String],
        uiEvidence: UIEvidenceMatrix,
        isCalendarAttendee: Bool,
        hasCalendarContext: Bool
    ) -> (score: Double, strongForEnrollment: Bool) {
        let clusterHits = uiEvidence.hitsByClusterAndName[cluster] ?? [:]
        var hits = 0
        var distinctSpans = 0
        var totalNameHits = 0

        for (lowerName, count) in clusterHits where uiNameToCandidateKey[lowerName] == candidateKey {
            hits += count
            distinctSpans = max(distinctSpans, uiEvidence.distinctSpansByClusterAndName[cluster]?[lowerName] ?? 0)
            totalNameHits += uiEvidence.totalHitsByName[lowerName] ?? 0
        }

        let totalClusterHits = uiEvidence.totalHitsByCluster[cluster] ?? 0
        guard hits > 0, totalClusterHits > 0, totalNameHits > 0 else {
            return (0, false)
        }

        let purity = Double(hits) / Double(totalClusterHits)
        let exclusivity = Double(hits) / Double(totalNameHits)

        let minHits = hasCalendarContext ? 3 : 4
        let minPurity = hasCalendarContext ? 0.65 : 0.75
        guard hits >= minHits, distinctSpans >= 2, purity >= minPurity else {
            return (purity * 0.45, false)
        }

        var score = 0.55 + 0.25 * purity + 0.12 * exclusivity
        if isCalendarAttendee {
            score += 0.08
        }
        let clamped = min(0.95, score)
        let strong = isCalendarAttendee
            && purity >= 0.80
            && exclusivity >= 0.75
            && hits >= 5
            && distinctSpans >= 3
        return (clamped, strong)
    }

    private static func matchUINameToCalendar(
        _ uiName: String,
        among candidates: [MeetingVoiceprintVault.CandidatePerson]
    ) -> MeetingVoiceprintVault.CandidatePerson? {
        let cleanUI = uiName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUI.isEmpty else { return nil }

        let exact = candidates.filter {
            $0.displayName.caseInsensitiveCompare(cleanUI) == .orderedSame
        }
        if exact.count == 1 { return exact.first }

        let uiTokens = normalizedTokens(cleanUI)
        guard !uiTokens.isEmpty else { return nil }

        // First + last token match
        if uiTokens.count >= 2 {
            let fullMatches = candidates.filter { candidate in
                let candTokens = normalizedTokens(candidate.displayName)
                return candTokens.first == uiTokens.first && candTokens.last == uiTokens.last
            }
            if fullMatches.count == 1 { return fullMatches.first }
        }

        // Unique first-name match among invitees (common when Zoom/Meet truncates last name).
        if let firstToken = uiTokens.first, firstToken.count >= 2 {
            let firstMatches = candidates.filter {
                normalizedTokens($0.displayName).first == firstToken
            }
            if firstMatches.count == 1 { return firstMatches.first }
        }

        return nil
    }

    private static func normalizedTokens(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: .alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
