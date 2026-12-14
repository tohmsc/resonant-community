import Foundation

/// Snapshot of a completed or interrupted meeting used to seamlessly resume
/// recording into the exact same `MeetingEntry` and archive files.
struct MeetingContinuationSeed: Sendable {
    let meetingID: UUID
    let originalStartedAt: Date
    let priorEndedAt: Date?
    let priorRecordedSeconds: TimeInterval
    let priorAudioDurationSeconds: TimeInterval?
    let priorUtterances: [MeetingUtterance]
    let priorSpeakerAliases: MeetingSpeakerAliasMap
    let priorAudioPath: String?
    let priorAudioURL: URL?
    let priorUserNotes: String
    let priorPostMeetingNotes: String
    let priorBookmarks: [MeetingBookmark]
    let priorScreenScenes: [MeetingScreenScene]
    let priorTitle: String?
    let priorDetectedApp: String?
    let priorCaptureContext: MeetingCaptureContext?
    let priorTemplateID: String?
    let priorFolderID: String?
    let priorIsPinned: Bool?
    let priorRefinedTranscriptPath: String?
    let priorOriginalTranscriptPath: String?
    let isOfflineSyncOnly: Bool
    let priorDeletionEpoch: UInt64?
    let priorSyncUpdatedAt: Date?
    let priorSourceDeviceID: String?
    let requiresInterruptedMarker: Bool

    init(
        meetingID: UUID,
        originalStartedAt: Date,
        priorEndedAt: Date?,
        priorRecordedSeconds: TimeInterval,
        priorAudioDurationSeconds: TimeInterval? = nil,
        priorUtterances: [MeetingUtterance],
        priorSpeakerAliases: MeetingSpeakerAliasMap,
        priorAudioPath: String?,
        priorAudioURL: URL?,
        priorUserNotes: String,
        priorPostMeetingNotes: String,
        priorBookmarks: [MeetingBookmark],
        priorScreenScenes: [MeetingScreenScene] = [],
        priorTitle: String?,
        priorDetectedApp: String?,
        priorCaptureContext: MeetingCaptureContext?,
        priorTemplateID: String?,
        priorFolderID: String?,
        priorIsPinned: Bool?,
        priorRefinedTranscriptPath: String?,
        priorOriginalTranscriptPath: String?,
        isOfflineSyncOnly: Bool = false,
        priorDeletionEpoch: UInt64? = nil,
        priorSyncUpdatedAt: Date? = nil,
        priorSourceDeviceID: String? = nil,
        requiresInterruptedMarker: Bool = false
    ) {
        self.meetingID = meetingID
        self.originalStartedAt = originalStartedAt
        self.priorEndedAt = priorEndedAt
        self.priorRecordedSeconds = priorRecordedSeconds
        self.priorAudioDurationSeconds = priorAudioDurationSeconds
        self.priorUtterances = priorUtterances
        self.priorSpeakerAliases = priorSpeakerAliases
        self.priorAudioPath = priorAudioPath
        self.priorAudioURL = priorAudioURL
        self.priorUserNotes = priorUserNotes
        self.priorPostMeetingNotes = priorPostMeetingNotes
        self.priorBookmarks = priorBookmarks
        self.priorScreenScenes = priorScreenScenes
        self.priorTitle = priorTitle
        self.priorDetectedApp = priorDetectedApp
        self.priorCaptureContext = priorCaptureContext
        self.priorTemplateID = priorTemplateID
        self.priorFolderID = priorFolderID
        self.priorIsPinned = priorIsPinned
        self.priorRefinedTranscriptPath = priorRefinedTranscriptPath
        self.priorOriginalTranscriptPath = priorOriginalTranscriptPath
        self.isOfflineSyncOnly = isOfflineSyncOnly
        self.priorDeletionEpoch = priorDeletionEpoch
        self.priorSyncUpdatedAt = priorSyncUpdatedAt
        self.priorSourceDeviceID = priorSourceDeviceID
        self.requiresInterruptedMarker = requiresInterruptedMarker
    }

    func withRequiresInterruptedMarker(_ value: Bool) -> MeetingContinuationSeed {
        MeetingContinuationSeed(
            meetingID: meetingID,
            originalStartedAt: originalStartedAt,
            priorEndedAt: priorEndedAt,
            priorRecordedSeconds: priorRecordedSeconds,
            priorAudioDurationSeconds: priorAudioDurationSeconds,
            priorUtterances: priorUtterances,
            priorSpeakerAliases: priorSpeakerAliases,
            priorAudioPath: priorAudioPath,
            priorAudioURL: priorAudioURL,
            priorUserNotes: priorUserNotes,
            priorPostMeetingNotes: priorPostMeetingNotes,
            priorBookmarks: priorBookmarks,
            priorScreenScenes: priorScreenScenes,
            priorTitle: priorTitle,
            priorDetectedApp: priorDetectedApp,
            priorCaptureContext: priorCaptureContext,
            priorTemplateID: priorTemplateID,
            priorFolderID: priorFolderID,
            priorIsPinned: priorIsPinned,
            priorRefinedTranscriptPath: priorRefinedTranscriptPath,
            priorOriginalTranscriptPath: priorOriginalTranscriptPath,
            isOfflineSyncOnly: isOfflineSyncOnly,
            priorDeletionEpoch: priorDeletionEpoch,
            priorSyncUpdatedAt: priorSyncUpdatedAt,
            priorSourceDeviceID: priorSourceDeviceID,
            requiresInterruptedMarker: value
        )
    }

    var effectiveBaseMediaOffsetSeconds: TimeInterval {
        if let priorAudioDurationSeconds, priorAudioDurationSeconds > 0 {
            return priorAudioDurationSeconds
        }
        return priorRecordedSeconds
    }
}

/// Persists the most recently interrupted meeting ID across app restarts or
/// crashes so Resonant can offer 1-click / automatic continuation on launch.
enum InterruptedMeetingMarkerStore {
    private static let idKey = "meetingLastInterruptedID"
    private static let endedAtKey = "meetingLastInterruptedEndedAt"
    private static let sourceDeviceIDKey = "meetingLastInterruptedSourceDeviceID"
    private static let syncUpdatedAtKey = "meetingLastInterruptedSyncUpdatedAt"
    private static let hasRevisionBindingKey = "meetingLastInterruptedHasRevisionBinding"
    static let maxAgeSeconds: TimeInterval = 30 * 60

    struct Marker: Equatable, Sendable {
        let meetingID: UUID
        let endedAt: Date
        let expectedSyncUpdatedAt: Date?
        let expectedSourceDeviceID: String?
        let hasRevisionBinding: Bool

        init(
            meetingID: UUID,
            endedAt: Date,
            expectedSyncUpdatedAt: Date? = nil,
            expectedSourceDeviceID: String? = nil,
            hasRevisionBinding: Bool = false
        ) {
            self.meetingID = meetingID
            self.endedAt = endedAt
            self.expectedSyncUpdatedAt = expectedSyncUpdatedAt
            self.expectedSourceDeviceID = expectedSourceDeviceID
            self.hasRevisionBinding = hasRevisionBinding
        }

        func matches(
            syncUpdatedAt: Date?,
            sourceDeviceID: String?,
            endedAt candidateEndedAt: Date?
        ) -> Bool {
            guard hasRevisionBinding else { return true }
            guard sourceDeviceID == expectedSourceDeviceID else { return false }
            switch (syncUpdatedAt, expectedSyncUpdatedAt) {
            case (nil, nil):
                break
            case let (lhs?, rhs?):
                guard abs(lhs.timeIntervalSince(rhs)) < 0.001 else { return false }
            default:
                return false
            }
            if let candidateEndedAt, abs(candidateEndedAt.timeIntervalSince(endedAt)) >= 1.0 {
                return false
            }
            return true
        }
    }

    static func save(
        meetingID: UUID,
        endedAt: Date = Date(),
        expectedSyncUpdatedAt: Date? = nil,
        expectedSourceDeviceID: String? = nil,
        bindRevision: Bool = false,
        defaults: UserDefaults = AppDefaults.suite
    ) {
        defaults.set(meetingID.uuidString, forKey: idKey)
        defaults.set(endedAt.timeIntervalSince1970, forKey: endedAtKey)
        defaults.set(bindRevision, forKey: hasRevisionBindingKey)
        if bindRevision {
            if let expectedSyncUpdatedAt {
                defaults.set(expectedSyncUpdatedAt.timeIntervalSince1970, forKey: syncUpdatedAtKey)
            } else {
                defaults.removeObject(forKey: syncUpdatedAtKey)
            }
            if let expectedSourceDeviceID {
                defaults.set(expectedSourceDeviceID, forKey: sourceDeviceIDKey)
            } else {
                defaults.removeObject(forKey: sourceDeviceIDKey)
            }
        } else {
            defaults.removeObject(forKey: syncUpdatedAtKey)
            defaults.removeObject(forKey: sourceDeviceIDKey)
        }
    }

    static func loadValid(
        now: Date = Date(),
        defaults: UserDefaults = AppDefaults.suite
    ) -> Marker? {
        guard let rawID = defaults.string(forKey: idKey),
              let meetingID = UUID(uuidString: rawID) else {
            return nil
        }
        let timestamp = defaults.double(forKey: endedAtKey)
        guard timestamp > 0 else { return nil }
        let endedAt = Date(timeIntervalSince1970: timestamp)
        let age = now.timeIntervalSince(endedAt)
        guard age >= -60, age <= maxAgeSeconds else {
            clear(defaults: defaults)
            return nil
        }
        let hasRevisionBinding = defaults.bool(forKey: hasRevisionBindingKey)
        let expectedSyncUpdatedAt: Date?
        if hasRevisionBinding, defaults.object(forKey: syncUpdatedAtKey) != nil {
            expectedSyncUpdatedAt = Date(timeIntervalSince1970: defaults.double(forKey: syncUpdatedAtKey))
        } else {
            expectedSyncUpdatedAt = nil
        }
        let expectedSourceDeviceID = hasRevisionBinding ? defaults.string(forKey: sourceDeviceIDKey) : nil
        return Marker(
            meetingID: meetingID,
            endedAt: endedAt,
            expectedSyncUpdatedAt: expectedSyncUpdatedAt,
            expectedSourceDeviceID: expectedSourceDeviceID,
            hasRevisionBinding: hasRevisionBinding
        )
    }

    static func clear(defaults: UserDefaults = AppDefaults.suite) {
        defaults.removeObject(forKey: idKey)
        defaults.removeObject(forKey: endedAtKey)
        defaults.removeObject(forKey: sourceDeviceIDKey)
        defaults.removeObject(forKey: syncUpdatedAtKey)
        defaults.removeObject(forKey: hasRevisionBindingKey)
    }

    static func clearIfMatching(
        meetingID: UUID,
        defaults: UserDefaults = AppDefaults.suite
    ) {
        guard let rawID = defaults.string(forKey: idKey),
              UUID(uuidString: rawID) == meetingID else {
            return
        }
        clear(defaults: defaults)
    }
}

/// Matches a newly started or detected call against an earlier saved meeting
/// so closing/rejoining a call or restarting the app keeps one continuous note.
enum MeetingContinuationMatcher {
    enum MatchStrength: Equatable, Sendable {
        case strong
        case rejoin
    }

    struct Match: Equatable, Sendable {
        let entryID: UUID
        let title: String
        let strength: MatchStrength
        let endedAt: Date
        let isInterrupted: Bool
    }

    struct Candidate: Sendable {
        let id: UUID
        let title: String
        let startedAt: Date
        let endedAt: Date?
        let scheduledStartAt: Date?
        let scheduledEndAt: Date?
        let calendarEventID: String?
        let conferencingURL: String?
        let detectedApp: String?
        let activeJSONLPath: String?
        let syncDeletedAt: Date?
        let isPrepEligible: Bool
        let needsRemoteTranscription: Bool?
        let wordCount: Int
        let durationSeconds: Double

        init(
            id: UUID,
            title: String,
            startedAt: Date,
            endedAt: Date? = nil,
            scheduledStartAt: Date? = nil,
            scheduledEndAt: Date? = nil,
            calendarEventID: String? = nil,
            conferencingURL: String? = nil,
            detectedApp: String? = nil,
            activeJSONLPath: String? = nil,
            syncDeletedAt: Date? = nil,
            isPrepEligible: Bool = false,
            needsRemoteTranscription: Bool? = nil,
            wordCount: Int = 0,
            durationSeconds: Double = 0
        ) {
            self.id = id
            self.title = title
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.scheduledStartAt = scheduledStartAt
            self.scheduledEndAt = scheduledEndAt
            self.calendarEventID = calendarEventID
            self.conferencingURL = conferencingURL
            self.detectedApp = detectedApp
            self.activeJSONLPath = activeJSONLPath
            self.syncDeletedAt = syncDeletedAt
            self.isPrepEligible = isPrepEligible
            self.needsRemoteTranscription = needsRemoteTranscription
            self.wordCount = wordCount
            self.durationSeconds = durationSeconds
        }

        init(entry: MeetingEntry) {
            self.init(
                id: entry.id,
                title: entry.displayTitle,
                startedAt: entry.startedAt,
                endedAt: entry.endedAt,
                scheduledStartAt: entry.scheduledStartAt,
                scheduledEndAt: entry.scheduledEndAt,
                calendarEventID: entry.calendarEventID,
                conferencingURL: entry.conferencingURL,
                detectedApp: entry.detectedApp,
                activeJSONLPath: entry.activeJSONLPath,
                syncDeletedAt: entry.syncDeletedAt,
                isPrepEligible: entry.isPrepEligible,
                needsRemoteTranscription: entry.needsRemoteTranscription,
                wordCount: entry.wordCount,
                durationSeconds: entry.durationSeconds
            )
        }

        var referenceEnd: Date {
            endedAt ?? startedAt
        }

        var isEligible: Bool {
            activeJSONLPath == nil
                && syncDeletedAt == nil
                && !isPrepEligible
                && needsRemoteTranscription != true
        }
    }

    struct Target: Sendable {
        let calendarEventID: String?
        let scheduledStartAt: Date?
        let conferencingURL: String?
        let detectedAppName: String?
        let interruptedMeetingID: UUID?
        let lastAutoStoppedMeetingID: UUID?
        let lastAutoStopWasCleanExit: Bool
        let now: Date

        init(
            calendarEventID: String? = nil,
            scheduledStartAt: Date? = nil,
            conferencingURL: String? = nil,
            detectedAppName: String? = nil,
            interruptedMeetingID: UUID? = nil,
            lastAutoStoppedMeetingID: UUID? = nil,
            lastAutoStopWasCleanExit: Bool = false,
            now: Date = Date()
        ) {
            self.calendarEventID = calendarEventID
            self.scheduledStartAt = scheduledStartAt
            self.conferencingURL = conferencingURL
            self.detectedAppName = detectedAppName
            self.interruptedMeetingID = interruptedMeetingID
            self.lastAutoStoppedMeetingID = lastAutoStoppedMeetingID
            self.lastAutoStopWasCleanExit = lastAutoStopWasCleanExit
            self.now = now
        }
    }

    static let calendarOrURLWindowSeconds: TimeInterval = 4 * 3600
    static let adHocURLWindowSeconds: TimeInterval = 60 * 60
    static let interruptedWindowSeconds: TimeInterval = InterruptedMeetingMarkerStore.maxAgeSeconds
    static let sameAppRejoinWindowSeconds: TimeInterval = 15 * 60
    static let autoStopStrongRejoinWindowSeconds: TimeInterval = 5 * 60

    static func match(target: Target, in candidates: [Candidate]) -> Match? {
        let eligible = sortedEligibleCandidates(from: candidates)
        guard !eligible.isEmpty else { return nil }

        let targetEventID = trimmedNonEmpty(target.calendarEventID)
        let targetNormalizedURL = MeetingContextDetector.normalizedLifecycleURL(target.conferencingURL)
        let targetAppName = trimmedNonEmpty(target.detectedAppName)

        // Tier 1: Calendar event + occurrence match
        if let targetEventID {
            for candidate in eligible {
                guard !hasConflictingURL(candidate: candidate, targetNormalizedURL: targetNormalizedURL),
                      let candEventID = trimmedNonEmpty(candidate.calendarEventID),
                      candEventID.caseInsensitiveCompare(targetEventID) == .orderedSame else {
                    continue
                }
                guard AppState.matchesScheduledOccurrence(
                    candidateScheduledStartAt: candidate.scheduledStartAt,
                    candidateStartedAt: candidate.startedAt,
                    targetScheduledStartAt: target.scheduledStartAt
                ) else {
                    continue
                }
                let age = target.now.timeIntervalSince(candidate.referenceEnd)
                let scheduledGraceEnd = (candidate.scheduledEndAt ?? candidate.startedAt).addingTimeInterval(3600)
                if age <= calendarOrURLWindowSeconds || target.now <= scheduledGraceEnd {
                    return Match(
                        entryID: candidate.id,
                        title: candidate.title,
                        strength: .strong,
                        endedAt: candidate.referenceEnd,
                        isInterrupted: candidate.id == target.interruptedMeetingID
                    )
                }
            }
        }

        // Tier 2: Normalized conferencing URL match
        if let targetNormalizedURL {
            for candidate in eligible {
                guard !hasConflictingCalendar(candidate: candidate, target: target),
                      let candURL = MeetingContextDetector.normalizedLifecycleURL(candidate.conferencingURL),
                      candURL == targetNormalizedURL else {
                    continue
                }
                let isCalendarBacked = targetEventID != nil || trimmedNonEmpty(candidate.calendarEventID) != nil
                let urlWindow = isCalendarBacked ? calendarOrURLWindowSeconds : adHocURLWindowSeconds
                if target.now.timeIntervalSince(candidate.referenceEnd) <= urlWindow {
                    return Match(
                        entryID: candidate.id,
                        title: candidate.title,
                        strength: .strong,
                        endedAt: candidate.referenceEnd,
                        isInterrupted: candidate.id == target.interruptedMeetingID
                    )
                }
            }
        }

        // Tier 3: Recently interrupted meeting (quit / crash recovery)
        if let interruptedID = target.interruptedMeetingID {
            for candidate in eligible where candidate.id == interruptedID {
                guard !hasConflictingCalendar(candidate: candidate, target: target),
                      !hasConflictingURL(candidate: candidate, targetNormalizedURL: targetNormalizedURL),
                      !hasConflictingApp(candidate: candidate, targetAppName: targetAppName) else {
                    continue
                }
                if target.now.timeIntervalSince(candidate.referenceEnd) <= interruptedWindowSeconds {
                    return Match(
                        entryID: candidate.id,
                        title: candidate.title,
                        strength: .strong,
                        endedAt: candidate.referenceEnd,
                        isInterrupted: true
                    )
                }
            }
        }

        // Tier 4: Recent same-app rejoin
        if let targetAppName {
            for candidate in eligible {
                guard let candAppName = trimmedNonEmpty(candidate.detectedApp),
                      candAppName.caseInsensitiveCompare(targetAppName) == .orderedSame,
                      !hasConflictingCalendar(candidate: candidate, target: target),
                      !hasConflictingURL(candidate: candidate, targetNormalizedURL: targetNormalizedURL) else {
                    continue
                }
                let age = target.now.timeIntervalSince(candidate.referenceEnd)
                if age <= sameAppRejoinWindowSeconds {
                    let isStrongAutoStopRejoin = !target.lastAutoStopWasCleanExit
                        && targetNormalizedURL == nil
                        && candidate.id == target.lastAutoStoppedMeetingID
                        && age <= autoStopStrongRejoinWindowSeconds
                    return Match(
                        entryID: candidate.id,
                        title: candidate.title,
                        strength: isStrongAutoStopRejoin ? .strong : .rejoin,
                        endedAt: candidate.referenceEnd,
                        isInterrupted: candidate.id == target.interruptedMeetingID
                    )
                }
            }
        }

        return nil
    }

    static func mostRecentContinuable(
        in candidates: [Candidate],
        interruptedMeetingID: UUID?,
        now: Date = Date(),
        maxAge: TimeInterval = 2 * 3600
    ) -> Match? {
        let eligible = sortedEligibleCandidates(from: candidates)
        if let interruptedMeetingID,
           let interrupted = eligible.first(where: { $0.id == interruptedMeetingID }),
           now.timeIntervalSince(interrupted.referenceEnd) <= interruptedWindowSeconds {
            return Match(
                entryID: interrupted.id,
                title: interrupted.title,
                strength: .strong,
                endedAt: interrupted.referenceEnd,
                isInterrupted: true
            )
        }
        guard let recent = eligible.first(where: {
            now.timeIntervalSince($0.referenceEnd) <= maxAge
        }) else {
            return nil
        }
        return Match(
            entryID: recent.id,
            title: recent.title,
            strength: .rejoin,
            endedAt: recent.referenceEnd,
            isInterrupted: false
        )
    }

    static func recordedMeetingID(
        for event: MeetingCalendarEvent,
        in candidates: [Candidate]
    ) -> UUID? {
        guard let eventID = trimmedNonEmpty(event.id) else { return nil }
        let eligible = sortedEligibleCandidates(from: candidates)
        return eligible.first { candidate in
            guard let candEventID = trimmedNonEmpty(candidate.calendarEventID),
                  candEventID.caseInsensitiveCompare(eventID) == .orderedSame else {
                return false
            }
            return AppState.matchesScheduledOccurrence(
                candidateScheduledStartAt: candidate.scheduledStartAt,
                candidateStartedAt: candidate.startedAt,
                targetScheduledStartAt: event.startDate
            )
        }?.id
    }

    static func reconstructPriorUtterances(
        fromMarkdown markdown: String,
        startedAt: Date,
        speakerAliases: MeetingSpeakerAliasMap
    ) -> [MeetingUtterance] {
        let lines = MeetingTranscriptSupport.parseUtteranceLines(
            from: markdown,
            speakerAliases: speakerAliases
        )
        return lines.compactMap { line in
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "*No speech detected.*" else { return nil }
            let speaker = MeetingSpeaker(storageKey: line.speakerKey)
                ?? MeetingSpeaker.legacySpeaker(forTranscriptLabel: line.fallbackSpeakerLabel)
                ?? .them
            return MeetingUtterance(
                text: trimmed,
                speaker: speaker,
                timestamp: startedAt.addingTimeInterval(line.offsetSeconds),
                mediaOffsetSeconds: line.offsetSeconds
            )
        }
    }

    private static func sortedEligibleCandidates(from candidates: [Candidate]) -> [Candidate] {
        candidates
            .filter(\.isEligible)
            .sorted { lhs, rhs in
                if lhs.referenceEnd != rhs.referenceEnd {
                    return lhs.referenceEnd > rhs.referenceEnd
                }
                if lhs.startedAt != rhs.startedAt {
                    return lhs.startedAt > rhs.startedAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
    }

    private static func hasConflictingCalendar(candidate: Candidate, target: Target) -> Bool {
        guard let targetEventID = trimmedNonEmpty(target.calendarEventID),
              let candEventID = trimmedNonEmpty(candidate.calendarEventID) else {
            return false
        }
        guard candEventID.caseInsensitiveCompare(targetEventID) == .orderedSame else {
            return true
        }
        return !AppState.matchesScheduledOccurrence(
            candidateScheduledStartAt: candidate.scheduledStartAt,
            candidateStartedAt: candidate.startedAt,
            targetScheduledStartAt: target.scheduledStartAt
        )
    }

    private static func hasConflictingURL(
        candidate: Candidate,
        targetNormalizedURL: String?
    ) -> Bool {
        guard let targetNormalizedURL,
              let candNormalizedURL = MeetingContextDetector.normalizedLifecycleURL(candidate.conferencingURL) else {
            return false
        }
        return targetNormalizedURL != candNormalizedURL
    }

    private static func hasConflictingApp(
        candidate: Candidate,
        targetAppName: String?
    ) -> Bool {
        guard let targetAppName,
              let candAppName = trimmedNonEmpty(candidate.detectedApp) else {
            return false
        }
        return targetAppName.caseInsensitiveCompare(candAppName) != .orderedSame
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Reconciles participant speaker IDs and aliases across a continued meeting's
/// Part 1 and Part 2 so diarized clusters never collide or lose user renames.
enum MeetingContinuationSpeakerMerger {
    static func merge(
        priorUtterances: [MeetingUtterance],
        priorAliases: MeetingSpeakerAliasMap,
        newUtterances: [MeetingUtterance],
        newAliases: MeetingSpeakerAliasMap,
        captureMode: MeetingCaptureMode
    ) -> (utterances: [MeetingUtterance], speakerAliases: MeetingSpeakerAliasMap) {
        var priorParticipantKeys = Set<String>()
        for utterance in priorUtterances {
            if case .participant = utterance.speaker {
                priorParticipantKeys.insert(utterance.speaker.storageKey)
            }
        }
        for key in priorAliases.keys where key.hasPrefix("participant:") {
            priorParticipantKeys.insert(key)
        }

        var orderedNewKeys: [String] = []
        var seenNewKeys = Set<String>()
        for utterance in newUtterances {
            if case .participant = utterance.speaker {
                let key = utterance.speaker.storageKey
                if seenNewKeys.insert(key).inserted {
                    orderedNewKeys.append(key)
                }
            }
        }
        for key in newAliases.keys.sorted() where key.hasPrefix("participant:") {
            if seenNewKeys.insert(key).inserted {
                orderedNewKeys.append(key)
            }
        }

        var priorKeyByNormalizedAlias: [String: String] = [:]
        for (key, value) in priorAliases.sorted(by: { $0.key < $1.key }) where key.hasPrefix("participant:") {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty, priorKeyByNormalizedAlias[normalized] == nil {
                priorKeyByNormalizedAlias[normalized] = key
            }
        }

        var remap: [String: MeetingSpeaker] = [:]

        // 1. Match by resolved alias name (case-insensitive)
        for newKey in orderedNewKeys {
            guard let rawAlias = newAliases[newKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                  !rawAlias.isEmpty,
                  let matchedPriorKey = priorKeyByNormalizedAlias[rawAlias],
                  let priorSpeaker = MeetingSpeaker(storageKey: matchedPriorKey) else {
                continue
            }
            remap[newKey] = priorSpeaker
        }

        // 2. Online call single-remote-speaker continuity when neither side conflicts
        if captureMode == .onlineCall,
           priorParticipantKeys.count == 1,
           orderedNewKeys.count == 1,
           let priorKey = priorParticipantKeys.first,
           let newKey = orderedNewKeys.first,
           remap[newKey] == nil,
           let priorSpeaker = MeetingSpeaker(storageKey: priorKey) {
            let priorAlias = priorAliases[priorKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newAlias = newAliases[newKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let aliasesConflict: Bool
            if let priorAlias, !priorAlias.isEmpty, let newAlias, !newAlias.isEmpty {
                aliasesConflict = priorAlias.caseInsensitiveCompare(newAlias) != .orderedSame
            } else {
                aliasesConflict = false
            }
            if !aliasesConflict {
                remap[newKey] = priorSpeaker
            }
        }

        // 3. Allocate fresh non-colliding participant indices for any remaining collisions
        var maxUsedIndex = -1
        for key in priorParticipantKeys {
            if key.hasPrefix("participant:") {
                let rawID = String(key.dropFirst("participant:".count))
                if let idx = MeetingSpeaker.participantIndex(for: rawID) {
                    maxUsedIndex = max(maxUsedIndex, idx)
                }
            }
        }
        var nextIndex = maxUsedIndex + 1
        var occupiedKeys = priorParticipantKeys
        for mapped in remap.values {
            occupiedKeys.insert(mapped.storageKey)
        }

        for newKey in orderedNewKeys where remap[newKey] == nil {
            if occupiedKeys.contains(newKey) {
                while occupiedKeys.contains("participant:SPEAKER_\(nextIndex)") {
                    nextIndex += 1
                }
                let allocated = MeetingSpeaker.participant(id: "SPEAKER_\(nextIndex)")
                nextIndex += 1
                remap[newKey] = allocated
                occupiedKeys.insert(allocated.storageKey)
            } else {
                occupiedKeys.insert(newKey)
            }
        }

        let remappedNewUtterances: [MeetingUtterance] = newUtterances.map { utterance in
            guard case .participant = utterance.speaker,
                  let mapped = remap[utterance.speaker.storageKey] else {
                return utterance
            }
            return MeetingUtterance(
                id: utterance.id,
                text: utterance.text,
                speaker: mapped,
                timestamp: utterance.timestamp,
                mediaOffsetSeconds: utterance.mediaOffsetSeconds
            )
        }

        var mergedAliases = priorAliases
        for (rawKey, aliasValue) in newAliases {
            let trimmedAlias = aliasValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedAlias.isEmpty else { continue }
            let targetKey = remap[rawKey]?.storageKey ?? rawKey
            let existing = mergedAliases[targetKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if existing.isEmpty {
                mergedAliases[targetKey] = trimmedAlias
            }
        }

        return (priorUtterances + remappedNewUtterances, mergedAliases)
    }
}
