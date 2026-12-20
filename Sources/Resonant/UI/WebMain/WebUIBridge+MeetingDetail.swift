import AppKit
import Foundation
import os
import SwiftData

/// The meeting page in the web UI: notes, transcript, people, when and where,
/// and a way back to the event in your calendar.
extension WebUIBridge {

    struct MeetingDetail: Encodable, Equatable {
        let id: String
        let title: String
        let startedAt: String
        let endedAt: String?
        let scheduledStart: String?
        let scheduledEnd: String?
        let durationSeconds: Int
        let wordCount: Int
        /// The app it was recorded from (Zoom, Google Meet, …).
        let appName: String?
        let conferencingURL: String?
        let organizer: String?
        let people: [MeetingPerson]
        let calendarName: String?
        /// Where the event says it was: a room or an address.
        var location: String? = nil
        /// The calendar account (Google, iCloud, Exchange).
        var calendarAccount: String? = nil
        var isRecurring: Bool = false
        /// The event can be opened in macOS Calendar / Google Calendar.
        var canOpenInCalendar: Bool = false
        var canOpenInGoogle: Bool = false
        let summary: String?
        let enhancedNotes: String?
        let userNotes: String?
        let postMeetingNotes: String?
        let actionItems: [ActionItem]
        let bookmarks: [Bookmark]
        /// The transcript markdown ("**Speaker** (m:ss)\ntext" blocks).
        let transcript: String?
        let hasRefinedTranscript: Bool
        let hasAudio: Bool
        let folderId: String?
        var filedReason: String? = nil
        var pinned: Bool = false
        var templateId: String? = nil
        var speakerAliases: [String: String] = [:]
        var speakerStatuses: [SpeakerVoiceStatus] = []
        var voiceIdEnabled: Bool = true
        var meetingTagsEnabled: Bool = false
        var appleNotesSynced: Bool = false
        var enhancedNotesEngine: String? = nil
        var isEnhancingNotes: Bool = false
        var canContinue: Bool = false
        var screenScenes: [MeetingScreenScene] = []
    }

    struct SpeakerVoiceStatus: Encodable, Equatable, Sendable {
        let speakerKey: String
        let state: String
        let displayName: String?
        let email: String?
        let confidence: Double?
        let voiceKnown: Bool
        let reason: String?
    }

    struct ActionItem: Encodable, Equatable {
        var id: String = ""
        let text: String
        let owner: String?
        let due: String?
        let done: Bool
        let seconds: Double?
    }

    struct Bookmark: Encodable, Equatable {
        let label: String
        let seconds: Double
    }

    struct MeetingTemplateSectionDTO: Codable, Equatable {
        let id: String
        let title: String
        let guidance: String
        let kind: String
    }

    struct MeetingTemplateDTO: Encodable, Equatable {
        let id: String
        let name: String
        let summary: String
        let iconName: String
        let isBuiltIn: Bool
        let sections: [MeetingTemplateSectionDTO]
    }

    struct WebhookDeliveryDTO: Encodable, Equatable {
        let id: String
        let event: String
        let webhookURL: String
        let state: String
        let attempts: Int
        let lastError: String?
        let lastStatusCode: Int?
        let createdAt: String
        let lastAttemptAt: String?
        let nextAttemptAt: String?
    }

    /// Everything the page needs from one saved meeting, read off the main thread.
    private struct MeetingRow: Sendable {
        let id: UUID
        let title: String
        let startedAt: Date
        let endedAt: Date?
        let scheduledStartAt: Date?
        let scheduledEndAt: Date?
        let durationSeconds: Double
        let wordCount: Int
        let detectedApp: String?
        let conferencingURL: String?
        let organizerName: String?
        let attendeeNames: [String]
        let attendeeEmails: [String]
        let calendarName: String?
        let calendarEventID: String?
        let summary: String?
        let enhancedNotes: String?
        let userNotes: String?
        let postMeetingNotes: String?
        let actionItems: [MeetingActionItem]
        let bookmarks: [MeetingBookmark]
        let markdownPath: String?
        let refinedTranscriptPath: String?
        let audioPath: String?
        let folderID: String?
        let pinned: Bool
        let templateID: String?
        let speakerAliases: MeetingSpeakerAliasMap
        let enhancedNotesEngine: String?
        let isActive: Bool
        let needsRemoteTranscription: Bool
        let isPrepEligible: Bool
        let screenScenes: [MeetingScreenScene]
    }

    private struct MeetingParams: Decodable {
        var id: String?
        var target: String?
    }

    private struct MeetingToggleActionParams: Decodable {
        var id: String?
        var actionItemId: String?
        var text: String
        var owner: String?
        var due: String?
        var done: Bool?
        var seconds: Double?
    }

    private struct MeetingRenameSpeakerParams: Decodable {
        var id: String?
        var speakerKey: String
        var label: String
        var confirmVoice: Bool?
        var rememberVoice: Bool?
    }

    private struct MeetingRegenerateParams: Decodable {
        var id: String?
        var templateId: String?
    }

    private struct TemplateSaveParams: Decodable {
        var id: String?
        var name: String
        var summary: String?
        var iconName: String?
        var sections: [MeetingTemplateSectionDTO]
    }

    /// The meeting a request names, as a UUID; nil when missing or malformed.
    private func meetingID(in params: [String: Any]) throws -> UUID? {
        let p = try BridgeParams.decode(MeetingParams.self, from: params)
        return p.id.flatMap(UUID.init(uuidString:))
    }

    private func meetingRow(id: UUID) async throws -> MeetingRow? {
        let appState = try requireAppState()
        let descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == id })
        let rows = await appState.dataStore.fetchMappedInBackground(descriptor) { e in
            MeetingRow(
                id: e.id, title: e.displayTitle, startedAt: e.startedAt, endedAt: e.endedAt,
                scheduledStartAt: e.scheduledStartAt, scheduledEndAt: e.scheduledEndAt,
                durationSeconds: e.durationSeconds, wordCount: e.wordCount,
                detectedApp: e.detectedApp, conferencingURL: e.conferencingURL,
                organizerName: e.organizerName, attendeeNames: e.attendeeNames, attendeeEmails: e.attendeeEmails,
                calendarName: e.calendarName, calendarEventID: e.calendarEventID,
                summary: e.summary, enhancedNotes: e.enhancedNotes, userNotes: e.userNotes,
                postMeetingNotes: e.postMeetingNotes, actionItems: e.actionItems, bookmarks: e.bookmarks,
                markdownPath: e.markdownPath, refinedTranscriptPath: e.refinedTranscriptPath,
                audioPath: e.audioPath, folderID: e.folderID, pinned: e.pinned,
                templateID: e.templateID, speakerAliases: e.speakerAliases,
                enhancedNotesEngine: e.enhancedNotesEngine,
                isActive: e.activeJSONLPath != nil,
                needsRemoteTranscription: e.needsRemoteTranscription == true,
                isPrepEligible: e.isPrepEligible,
                screenScenes: e.screenScenes
            )
        }
        return rows.first { !$0.isActive } ?? rows.first
    }

    static func resolvedDetailScreenScenes(
        rowID: UUID,
        rowScenes: [MeetingScreenScene],
        activeSessionID: UUID?,
        liveScenes: [MeetingScreenScene]
    ) -> [MeetingScreenScene] {
        guard activeSessionID == rowID, !liveScenes.isEmpty else {
            return rowScenes
        }
        return MeetingScreenContextAnalyzer.mergeScenes(prior: rowScenes, incoming: liveScenes)
    }

    func meetingDetail(params: [String: Any]) async throws -> MeetingDetail {
        guard let id = try meetingID(in: params) else {
            throw BridgeError(errorDescription: "meetings.detail needs an id")
        }
        return try await loadMeetingDetail(id: id)
    }

    private func loadMeetingDetail(id: UUID) async throws -> MeetingDetail {
        let appState = try requireAppState()
        guard let row = try await meetingRow(id: id) else {
            throw BridgeError(errorDescription: "This meeting isn't in your library anymore.")
        }
        let transcriptPath = row.refinedTranscriptPath ?? row.markdownPath
        let markdownPath = row.markdownPath
        let needsActionItemsFromMarkdown = row.actionItems.isEmpty
        let userDisplayName = appState.settingsManager.userDisplayName ?? appState.settingsManager.resolvedEmailSignoffName
        let userEmail = appState.settingsManager.userEmail
        let voiceIdEnabled = appState.settingsManager.meetingVoiceprintLearningEnabled
        let calendarEventID = Self.nonEmpty(row.calendarEventID)
        let calendarLookupDate = row.scheduledStartAt ?? row.startedAt
        let appleNotesSyncManager = appState.appleNotesSyncManager

        async let loadedContent: (String?, String?, [SpeakerVoiceStatus]) = Task.detached(priority: .userInitiated) {
            let (loadedTranscript, loadedMarkdown) = Self.loadMeetingTranscriptAndMarkdown(
                transcriptPath: transcriptPath,
                markdownPath: markdownPath,
                needsActionItemsFromMarkdown: needsActionItemsFromMarkdown
            )
            let statuses = Self.buildSpeakerStatuses(
                meetingID: row.id,
                speakerAliases: row.speakerAliases,
                attendeeNames: row.attendeeNames,
                attendeeEmails: row.attendeeEmails,
                organizerName: row.organizerName,
                userDisplayName: userDisplayName,
                userEmail: userEmail,
                transcript: loadedTranscript,
                vault: MeetingVoiceprintVault(),
                voiceIdEnabled: voiceIdEnabled
            )
            return (loadedTranscript, loadedMarkdown, statuses)
        }.value
        async let appleNotesSynced = appleNotesSyncManager.isMeetingSyncedAsync(row.id)
        async let calendarEvent: MeetingCalendarEventDetails? = {
            guard let calendarEventID else { return nil }
            return await MeetingCalendarEventDetails.lookup(
                eventIdentifier: calendarEventID,
                near: calendarLookupDate
            )
        }()

        let (transcript, markdown, speakerStatuses) = await loadedContent
        let isAppleNotesSynced = await appleNotesSynced
        let resolvedCalendarEvent = await calendarEvent
        // Imported meetings (Fireflies) keep their action items only in the
        // file's "Action Items" section.
        let actionItems = row.actionItems.isEmpty
            ? markdown.map(Self.actionItems(fromMarkdown:)) ?? []
            : row.actionItems.map {
                ActionItem(id: $0.id.uuidString, text: $0.text, owner: Self.nonEmpty($0.owner), due: Self.nonEmpty($0.dueDate), done: $0.isCompleted, seconds: $0.sourceTimestamp)
            }
        let iso = Self.iso
        try? OrganizationStore.shared.reloadIfLoadFailed()
        let detailScreenScenes = Self.resolvedDetailScreenScenes(
            rowID: row.id,
            rowScenes: row.screenScenes,
            activeSessionID: appState.meetingRecorderManager?.activeSession?.id,
            liveScenes: appState.meetingRecorderManager?.liveScreenScenes ?? []
        )
        var detail = MeetingDetail(
            id: row.id.uuidString,
            title: row.title,
            startedAt: iso.string(from: row.startedAt),
            endedAt: row.endedAt.map { iso.string(from: $0) },
            scheduledStart: row.scheduledStartAt.map { iso.string(from: $0) },
            scheduledEnd: row.scheduledEndAt.map { iso.string(from: $0) },
            durationSeconds: max(0, Int(row.durationSeconds.rounded())),
            wordCount: row.wordCount,
            appName: Self.nonEmpty(row.detectedApp),
            conferencingURL: Self.validatedMeetingURL(row.conferencingURL)?.absoluteString,
            organizer: Self.nonEmpty(row.organizerName),
            people: MeetingPerson.pair(names: row.attendeeNames, emails: row.attendeeEmails),
            calendarName: Self.nonEmpty(row.calendarName),
            summary: Self.nonEmpty(row.summary),
            enhancedNotes: Self.nonEmpty(row.enhancedNotes),
            userNotes: Self.nonBlankPreservingWhitespace(row.userNotes),
            postMeetingNotes: Self.nonBlankPreservingWhitespace(row.postMeetingNotes),
            actionItems: actionItems,
            bookmarks: row.bookmarks.map { Bookmark(label: $0.label, seconds: $0.timestampSeconds) },
            transcript: transcript,
            hasRefinedTranscript: Self.nonEmpty(row.refinedTranscriptPath) != nil,
            hasAudio: Self.nonEmpty(row.audioPath) != nil,
            folderId: Self.nonEmpty(row.folderID),
            filedReason: Self.nonEmpty(row.folderID) != nil ? OrganizationStore.shared.state.filedByRuleMeetings[row.id.uuidString] : nil,
            pinned: row.pinned,
            templateId: Self.nonEmpty(row.templateID),
            speakerAliases: row.speakerAliases,
            speakerStatuses: speakerStatuses,
            voiceIdEnabled: voiceIdEnabled,
            meetingTagsEnabled: appState.settingsManager.labsMeetingTagsEnabled,
            appleNotesSynced: isAppleNotesSynced,
            enhancedNotesEngine: Self.nonEmpty(row.enhancedNotesEngine),
            isEnhancingNotes: appState.isGeneratingMeetingSummary(for: row.id)
                || appState.isRefiningMeeting(for: row.id)
                || appState.activeProcessingMeetingID == row.id,
            canContinue: !row.isActive && !row.needsRemoteTranscription && !row.isPrepEligible,
            screenScenes: detailScreenScenes
        )
        if let event = resolvedCalendarEvent {
            detail.location = Self.nonEmpty(event.location)
            detail.calendarAccount = Self.nonEmpty(event.accountTitle)
            detail.isRecurring = event.isRecurring
            detail.canOpenInCalendar = event.calendarAppURL != nil
            detail.canOpenInGoogle = event.googleCalendarURL != nil
        }
        return detail
    }

    nonisolated static func loadMeetingTranscriptAndMarkdown(
        transcriptPath: String?,
        markdownPath: String?,
        needsActionItemsFromMarkdown: Bool
    ) -> (transcript: String?, markdown: String?) {
        if transcriptPath == markdownPath {
            let rawMarkdown = readMeetingFile(transcriptPath)
            let transcript = rawMarkdown.flatMap(MeetingMarkdownExporter.extractTranscript(from:))
            return (transcript, needsActionItemsFromMarkdown ? rawMarkdown : nil)
        }
        let transcript = WorkspaceQueryEngine.loadMeetingTranscript(markdownPath: transcriptPath)
        let markdown = needsActionItemsFromMarkdown ? readMeetingFile(markdownPath) : nil
        return (transcript, markdown)
    }

    nonisolated static func readMeetingFile(_ path: String?) -> String? {
        guard let path = nonEmpty(path) else { return nil }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : AppSupportPaths.resonantRoot().appendingPathComponent(path)
        return try? String(contentsOf: url, encoding: .utf8)
    }

    nonisolated static func buildSpeakerStatuses(
        meetingID: UUID,
        speakerAliases: [String: String],
        attendeeNames: [String],
        attendeeEmails: [String],
        organizerName: String?,
        userDisplayName: String?,
        userEmail: String?,
        transcript: String?,
        vault: MeetingVoiceprintVault,
        voiceIdEnabled: Bool = true
    ) -> [SpeakerVoiceStatus] {
        var speakerKeySet = Set(speakerAliases.keys.filter { $0.hasPrefix("participant:") })
        if let transcript {
            let ns = transcript as NSString
            if let regex = try? NSRegularExpression(pattern: #"<!--\s*speaker:([^\s>]+)"#) {
                let matches = regex.matches(in: transcript, range: NSRange(location: 0, length: ns.length))
                for match in matches where match.numberOfRanges >= 2 {
                    let key = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if key.hasPrefix("participant:") {
                        speakerKeySet.insert(key)
                    }
                }
            }
        }
        let clusters = vault.loadMeetingClusterEmbeddings(meetingID: meetingID) ?? []
        for cluster in clusters where cluster.storageKey.hasPrefix("participant:") {
            speakerKeySet.insert(cluster.storageKey)
        }
        let orderedKeys = speakerKeySet.sorted()
        guard !orderedKeys.isEmpty else { return [] }

        let clusterByKey = Dictionary(uniqueKeysWithValues: clusters.map { ($0.storageKey, $0) })
        let voiceprintSnapshot = vault.loadVoiceprintSnapshot()
        let storedVoiceprints = voiceprintSnapshot.allVoiceprints

        let captureContext = MeetingCaptureContext(
            calendarEventID: nil,
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: organizerName,
            attendeeNames: attendeeNames,
            attendeeEmails: attendeeEmails,
            conferencingURL: nil,
            calendarName: nil,
            title: nil,
            recordingOrigin: .manual
        )
        let calendarCandidates = MeetingSpeakerIdentityFusion.calendarCandidates(
            from: captureContext,
            userDisplayName: userDisplayName,
            userEmail: userEmail
        )

        func resolvedCandidate(for alias: String) -> (candidate: MeetingVoiceprintVault.CandidatePerson, fromCalendar: Bool) {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = calendarCandidates.first(where: {
                $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame
                    || $0.email?.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return (exact, true)
            }
            let firstToken = trimmed.split(separator: " ").first.map(String.init)
            if let firstToken, firstToken.count >= 2 {
                let firstMatches = calendarCandidates.filter {
                    $0.displayName.split(separator: " ").first.map(String.init)?.caseInsensitiveCompare(firstToken) == .orderedSame
                }
                if firstMatches.count == 1, let only = firstMatches.first {
                    return (only, true)
                }
            }
            if trimmed.contains("@") {
                return (MeetingVoiceprintVault.CandidatePerson(displayName: trimmed, email: trimmed), false)
            }
            return (MeetingVoiceprintVault.CandidatePerson(displayName: trimmed, email: nil), false)
        }

        func matchingVoiceprint(for candidate: MeetingVoiceprintVault.CandidatePerson) -> MeetingVoiceprintVault.SpeakerVoiceprint? {
            if let direct = voiceprintSnapshot.voiceprint(for: candidate) {
                return direct
            }
            return storedVoiceprints.first { vp in
                vp.matches(candidate: candidate)
                    || vp.displayName.caseInsensitiveCompare(candidate.displayName) == .orderedSame
            }
        }

        var unaliasedClusterEmbeddings: [String: [Float]] = [:]
        var claimedNames = Set<String>()
        var claimedEmails = Set<String>()
        var claimedVoiceprintKeys = Set<String>()

        for key in orderedKeys {
            if let alias = nonEmpty(speakerAliases[key]) {
                let cand = resolvedCandidate(for: alias).candidate
                claimedNames.insert(alias.lowercased())
                claimedNames.insert(cand.displayName.lowercased())
                if let email = cand.email?.lowercased() {
                    claimedEmails.insert(email)
                }
                if let vp = matchingVoiceprint(for: cand) {
                    claimedVoiceprintKeys.insert(vp.personKey)
                    claimedEmails.formUnion(vp.allEmails)
                }
            } else if let cluster = clusterByKey[key] {
                unaliasedClusterEmbeddings[key] = cluster.embedding
            }
        }

        let unclaimedCalendarCandidates = calendarCandidates.filter { cand in
            if let email = cand.email?.lowercased(), claimedEmails.contains(email) {
                return false
            }
            if claimedNames.contains(cand.displayName.lowercased()) {
                return false
            }
            if let vp = matchingVoiceprint(for: cand), claimedVoiceprintKeys.contains(vp.personKey) {
                return false
            }
            return true
        }

        let rawClusterMatches = voiceprintSnapshot.matchClusters(
            clusterEmbeddings: unaliasedClusterEmbeddings,
            calendarCandidates: unclaimedCalendarCandidates,
            allowGlobalFallback: true
        )
        let clusterMatches = rawClusterMatches.filter { _, match in
            guard let vp = matchingVoiceprint(for: match.candidate) else { return true }
            return !claimedVoiceprintKeys.contains(vp.personKey)
        }

        let unaliasedKeys = orderedKeys.filter { nonEmpty(speakerAliases[$0]) == nil }

        return orderedKeys.map { key in
            if let alias = nonEmpty(speakerAliases[key]) {
                let (candidate, fromCalendar) = resolvedCandidate(for: alias)
                let vp = matchingVoiceprint(for: candidate)
                let cluster = clusterByKey[key]
                let similarity = vp.flatMap { stored -> Float? in
                    guard let emb = cluster?.embedding else { return nil }
                    return MeetingVoiceprintVault.similarity(embedding: emb, to: stored)
                }
                let hasMeetingContribution = vp?.contributions?.contains(where: { $0.meetingID == meetingID }) == true
                let hasAcousticBacking = similarity.map { $0 >= MeetingVoiceprintVault.minimumUpdateCentroidSimilarity } == true
                let voiceprintBacked = hasMeetingContribution || hasAcousticBacking
                let canEnrollFromCluster = (cluster?.cleanSpeechSeconds ?? 0) >= MeetingVoiceprintVault.defaultMinimumEnrollmentSpeechSeconds

                if voiceIdEnabled && fromCalendar && !voiceprintBacked && canEnrollFromCluster {
                    return SpeakerVoiceStatus(
                        speakerKey: key,
                        state: "suggested",
                        displayName: alias,
                        email: candidate.email ?? vp?.email,
                        confidence: nil,
                        voiceKnown: vp != nil,
                        reason: "Calendar invite"
                    )
                }
                return SpeakerVoiceStatus(
                    speakerKey: key,
                    state: "confirmed",
                    displayName: alias,
                    email: candidate.email ?? vp?.email,
                    confidence: similarity.map { Double($0) },
                    voiceKnown: vp != nil,
                    reason: vp != nil ? "Voice remembered" : nil
                )
            }

            if let match = clusterMatches[key] {
                return SpeakerVoiceStatus(
                    speakerKey: key,
                    state: "suggested",
                    displayName: match.candidate.displayName,
                    email: match.candidate.email,
                    confidence: Double(match.similarity),
                    voiceKnown: true,
                    reason: "Voice match"
                )
            }

            if unaliasedKeys.count == 1,
               unclaimedCalendarCandidates.count == 1,
               let onlyCandidate = unclaimedCalendarCandidates.first {
                let contradictsStored = matchingVoiceprint(for: onlyCandidate).flatMap { vp -> Bool? in
                    guard let emb = clusterByKey[key]?.embedding else { return nil }
                    return MeetingVoiceprintVault.similarity(embedding: emb, to: vp) < MeetingVoiceprintVault.minimumUpdateCentroidSimilarity
                } ?? false
                if !contradictsStored {
                    return SpeakerVoiceStatus(
                        speakerKey: key,
                        state: "suggested",
                        displayName: onlyCandidate.displayName,
                        email: onlyCandidate.email,
                        confidence: nil,
                        voiceKnown: false,
                        reason: "Calendar invite"
                    )
                }
            }

            return SpeakerVoiceStatus(
                speakerKey: key,
                state: "unknown",
                displayName: nil,
                email: nil,
                confidence: nil,
                voiceKnown: false,
                reason: nil
            )
        }
    }

    /// Items under a markdown "Action Items" heading. A line that is only
    /// "**Name**" sets the owner for the lines after it (Fireflies' format);
    /// a trailing "(m:ss)" becomes the item's time.
    nonisolated static func actionItems(fromMarkdown markdown: String) -> [ActionItem] {
        let lines = markdown.components(separatedBy: "\n")
        var inEnhancedNotes = false
        var startIndex: Int?
        for (idx, raw) in lines.enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed == MeetingMarkdownExporter.enhancedNotesStartMarker {
                inEnhancedNotes = true
                continue
            }
            if trimmed == MeetingMarkdownExporter.enhancedNotesEndMarker {
                inEnhancedNotes = false
                continue
            }
            guard !inEnhancedNotes else { continue }
            let t = trimmed.lowercased()
            if t.hasPrefix("#") && t.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) == "action items" {
                startIndex = idx
                break
            }
        }
        guard let start = startIndex else { return [] }
        var items: [ActionItem] = []
        var owner: String?
        for raw in lines[(start + 1)...] {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#")
                || line == MeetingMarkdownExporter.enhancedNotesStartMarker
                || line == MeetingMarkdownExporter.enhancedNotesEndMarker {
                break
            }
            if line.isEmpty { continue }
            if line.hasPrefix("**"), line.hasSuffix("**"), line.count > 4 {
                owner = String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                continue
            }
            var done = false
            if let m = line.range(of: #"^[-*+]\s+\[([ xX])\]\s+"#, options: .regularExpression) {
                done = !line[m].contains("[ ]")
                line = String(line[m.upperBound...])
            } else if let m = line.range(of: #"^(?:[-*+•]|\d+[.)])\s+"#, options: .regularExpression) {
                line = String(line[m.upperBound...])
            }
            var seconds: Double?
            if let m = line.range(of: #"\s*\((\d+):(\d{2})\)\s*$"#, options: .regularExpression) {
                let parts = line[m].trimmingCharacters(in: CharacterSet(charactersIn: " ()")).split(separator: ":")
                if parts.count == 2, let mm = Double(parts[0]), let ss = Double(parts[1]) { seconds = mm * 60 + ss }
                line = String(line[..<m.lowerBound])
            }
            guard let text = nonEmpty(line),
                  !MeetingActionItemExtractor.isPlaceholderActionText(text) else { continue }
            items.append(ActionItem(id: "md-\(items.count)", text: text, owner: owner, due: nil, done: done, seconds: seconds))
        }
        return items
    }

    /// Opens the meeting's event in macOS Calendar (`target: "calendar"`) or
    /// Google Calendar (`"google"`). Without an event, Calendar opens on the day.
    func openMeetingInCalendar(params: [String: Any]) async throws -> OK {
        guard let id = try meetingID(in: params),
              let row = try await meetingRow(id: id) else {
            throw BridgeError(errorDescription: "This meeting isn't in your library anymore.")
        }
        let target = try BridgeParams.decode(MeetingParams.self, from: params).target ?? "calendar"
        let when = row.scheduledStartAt ?? row.startedAt
        var url: URL?
        if let eventID = Self.nonEmpty(row.calendarEventID),
           let event = await MeetingCalendarEventDetails.lookup(eventIdentifier: eventID, near: when) {
            url = target == "google" ? event.googleCalendarURL : event.calendarAppURL
        }
        if url == nil, target == "calendar" {
            // No event (recorded ad hoc, or deleted from the calendar): open Calendar.
            return OK(ok: NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app")))
        }
        guard let url else { throw BridgeError(errorDescription: "This meeting isn't in your calendar.") }
        return OK(ok: NSWorkspace.shared.open(url))
    }

    /// Opens the meeting's markdown file (transcript, notes) in Finder.
    func revealMeetingFile(params: [String: Any]) async throws -> OK {
        guard let id = try meetingID(in: params),
              let row = try await meetingRow(id: id),
              let path = Self.nonEmpty(row.refinedTranscriptPath ?? row.markdownPath) else {
            throw BridgeError(errorDescription: "This meeting has no transcript file.")
        }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : AppSupportPaths.resonantRoot().appendingPathComponent(path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return OK(ok: true)
    }

    /// Plays the meeting's saved audio in the default player.
    func openMeetingAudio(params: [String: Any]) async throws -> OK {
        guard let id = try meetingID(in: params),
              let row = try await meetingRow(id: id),
              let path = Self.nonEmpty(row.audioPath) else {
            throw BridgeError(errorDescription: "No audio was saved for this meeting.")
        }
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path)
            : AppSupportPaths.resonantRoot().appendingPathComponent("audio").appendingPathComponent(path)
        let exists = FileManager.default.fileExists(atPath: url.path)
        let fallback = AppSupportPaths.resonantRoot().appendingPathComponent(path)
        return OK(ok: NSWorkspace.shared.open(exists ? url : fallback))
    }

    // MARK: - Extended Detail, Templates & Webhooks

    private struct MeetingNotesConflictError: Error {}

    private struct MeetingNotesConflictDTO: Encodable {
        let notesConflict: Bool
        let latest: MeetingDetail
    }

    nonisolated static func nonBlankPreservingWhitespace(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return s
    }

    private enum OptionalStringFieldUpdate: Sendable {
        case unchanged
        case set(String?)
    }

    private enum BoolFieldUpdate: Sendable {
        case unchanged
        case set(Bool)
    }

    private struct ParsedMeetingUpdate: Sendable {
        let customTitleUpdate: OptionalStringFieldUpdate
        let userNotesUpdate: OptionalStringFieldUpdate
        let postMeetingNotesUpdate: OptionalStringFieldUpdate
        let expectedUserNotes: String?
        let expectedPostMeetingNotes: String?
        let pinnedUpdate: BoolFieldUpdate
        let folderUpdate: OptionalStringFieldUpdate
    }

    private enum ActiveMeetingUpdateOutcome: Sendable {
        case conflict
        case updated(didChangeFolder: Bool, previousAliases: MeetingSpeakerAliasMap)
    }

    static func applyMeetingUpdate(
        entry: MeetingEntry,
        params: [String: Any],
        meetingFolderStore: MeetingFolderStore,
        dataStore: DataStore,
        ledger: MeetingAutoFileLedger,
        orgStore: OrganizationStore,
        sourceDeviceID: String? = nil,
        save: (() -> Bool)? = nil
    ) throws -> Bool {
        let parsed = ParsedMeetingUpdate(
            customTitleUpdate: parseCustomTitleUpdate(
                present: params.keys.contains("customTitle"),
                raw: params["customTitle"] as? String
            ),
            userNotesUpdate: parseNotesFieldUpdate(
                present: params.keys.contains("userNotes"),
                raw: params["userNotes"] as? String
            ),
            postMeetingNotesUpdate: parseNotesFieldUpdate(
                present: params.keys.contains("postMeetingNotes"),
                raw: params["postMeetingNotes"] as? String
            ),
            expectedUserNotes: params.keys.contains("expectedUserNotes")
                ? (Self.nonBlankPreservingWhitespace(params["expectedUserNotes"] as? String) ?? "")
                : nil,
            expectedPostMeetingNotes: params.keys.contains("expectedPostMeetingNotes")
                ? (Self.nonBlankPreservingWhitespace(params["expectedPostMeetingNotes"] as? String) ?? "")
                : nil,
            pinnedUpdate: (params["pinned"] as? Bool).map(BoolFieldUpdate.set) ?? .unchanged,
            folderUpdate: parseFolderUpdate(
                present: params.keys.contains("folderId"),
                raw: params["folderId"] as? String
            )
        )
        return try applyParsedMeetingUpdate(
            entry: entry,
            update: parsed,
            meetingFolderStore: meetingFolderStore,
            dataStore: dataStore,
            ledger: ledger,
            orgStore: orgStore,
            sourceDeviceID: sourceDeviceID,
            save: save
        )
    }

    private static func parseCustomTitleUpdate(
        present: Bool,
        raw: String?
    ) -> OptionalStringFieldUpdate {
        guard present else { return .unchanged }
        let sanitized = MeetingTranscriptSupport.sanitizedSingleLineTitle(raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return .set(sanitized.isEmpty ? nil : sanitized)
    }

    private static func parseNotesFieldUpdate(
        present: Bool,
        raw: String?
    ) -> OptionalStringFieldUpdate {
        guard present else { return .unchanged }
        let rawText = raw ?? ""
        let normalized = rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : rawText
        return .set(normalized)
    }

    private static func parseFolderUpdate(
        present: Bool,
        raw: String?
    ) -> OptionalStringFieldUpdate {
        guard present else { return .unchanged }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        return .set(normalized)
    }

    private static func applyParsedMeetingUpdate(
        entry: MeetingEntry,
        update: ParsedMeetingUpdate,
        meetingFolderStore: MeetingFolderStore,
        dataStore: DataStore,
        ledger: MeetingAutoFileLedger,
        orgStore: OrganizationStore,
        sourceDeviceID: String? = nil,
        save: (() -> Bool)? = nil
    ) throws -> Bool {
        guard save != nil || dataStore.context != nil else {
            throw OrganizationError.saveFailed
        }

        let previousCustomTitle = entry.customTitle
        let previousUserNotes = entry.userNotes
        let previousPostMeetingNotes = entry.postMeetingNotes
        let previousIsPinned = entry.isPinned
        let previousFolderID = entry.folderID
        let previousSyncUpdatedAt = entry.syncUpdatedAt
        let previousSourceDeviceID = entry.sourceDeviceID

        if let expected = update.expectedUserNotes {
            let current = Self.nonBlankPreservingWhitespace(entry.userNotes) ?? ""
            if current != expected {
                throw MeetingNotesConflictError()
            }
        }
        if let expected = update.expectedPostMeetingNotes {
            let current = Self.nonBlankPreservingWhitespace(entry.postMeetingNotes) ?? ""
            if current != expected {
                throw MeetingNotesConflictError()
            }
        }

        let didChangeFolder: Bool
        let nextFolderID: String?
        switch update.folderUpdate {
        case .unchanged:
            didChangeFolder = false
            nextFolderID = nil
        case .set(let folderID):
            didChangeFolder = true
            nextFolderID = folderID
        }

        if didChangeFolder {
            try ledger.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
        }
        let previousLedger = didChangeFolder ? ledger.handled : nil
        let previousOrgState = didChangeFolder ? orgStore.state : nil
        if didChangeFolder {
            try ledger.markHandledOrThrow([entry.id.uuidString])
            do {
                try orgStore.clearAutoFiledOrThrow(meetingId: entry.id.uuidString)
            } catch {
                var steps: [(String, () throws -> Void)] = []
                if let previousLedger {
                    steps.append(("auto-file ledger", { try ledger.restoreHandled(previousLedger) }))
                }
                try rollbackOrThrow(steps, originalError: error)
            }
        }

        if case .set(let nextCustomTitle) = update.customTitleUpdate {
            entry.customTitle = nextCustomTitle
        }
        if case .set(let nextUserNotes) = update.userNotesUpdate {
            entry.userNotes = nextUserNotes
        }
        if case .set(let nextPostMeetingNotes) = update.postMeetingNotesUpdate {
            entry.postMeetingNotes = nextPostMeetingNotes
        }
        if case .set(let nextPinned) = update.pinnedUpdate {
            entry.pinned = nextPinned
        }
        if didChangeFolder {
            meetingFolderStore.assign(folderID: nextFolderID, to: entry)
        }
        // Stamp syncUpdatedAt unconditionally so local/processing edits win against stale recorder snapshots.
        entry.syncUpdatedAt = Date()
        if let sourceDeviceID {
            entry.sourceDeviceID = sourceDeviceID
        }

        let didSave = save?() ?? dataStore.saveChanges()
        guard didSave else {
            entry.syncUpdatedAt = previousSyncUpdatedAt
            entry.sourceDeviceID = previousSourceDeviceID
            entry.customTitle = previousCustomTitle
            entry.userNotes = previousUserNotes
            entry.postMeetingNotes = previousPostMeetingNotes
            entry.isPinned = previousIsPinned
            entry.folderID = previousFolderID
            if didChangeFolder {
                var steps: [(String, () throws -> Void)] = []
                if let previousOrgState {
                    steps.append(("organization state", { try orgStore.restoreState(previousOrgState) }))
                }
                if let previousLedger {
                    steps.append(("auto-file ledger", { try ledger.restoreHandled(previousLedger) }))
                }
                try rollbackOrThrow(steps, originalError: OrganizationError.saveFailed)
            }
            throw OrganizationError.saveFailed
        }

        return didChangeFolder
    }

    func handleMeetingDetailExtended(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "meetings.update":
            guard let rawID = params["id"] as? String, let id = UUID(uuidString: rawID) else {
                throw BridgeError(errorDescription: "meetings.update needs a valid id")
            }
            let parsedUpdate = ParsedMeetingUpdate(
                customTitleUpdate: Self.parseCustomTitleUpdate(
                    present: params.keys.contains("customTitle"),
                    raw: params["customTitle"] as? String
                ),
                userNotesUpdate: Self.parseNotesFieldUpdate(
                    present: params.keys.contains("userNotes"),
                    raw: params["userNotes"] as? String
                ),
                postMeetingNotesUpdate: Self.parseNotesFieldUpdate(
                    present: params.keys.contains("postMeetingNotes"),
                    raw: params["postMeetingNotes"] as? String
                ),
                expectedUserNotes: params.keys.contains("expectedUserNotes")
                    ? (Self.nonBlankPreservingWhitespace(params["expectedUserNotes"] as? String) ?? "")
                    : nil,
                expectedPostMeetingNotes: params.keys.contains("expectedPostMeetingNotes")
                    ? (Self.nonBlankPreservingWhitespace(params["expectedPostMeetingNotes"] as? String) ?? "")
                    : nil,
                pinnedUpdate: (params["pinned"] as? Bool).map(BoolFieldUpdate.set) ?? .unchanged,
                folderUpdate: Self.parseFolderUpdate(
                    present: params.keys.contains("folderId"),
                    raw: params["folderId"] as? String
                )
            )
            let updatedTitleKey: Bool
            if case .set = parsedUpdate.customTitleUpdate { updatedTitleKey = true } else { updatedTitleKey = false }
            let updatedNotesKey: Bool
            if case .set = parsedUpdate.userNotesUpdate { updatedNotesKey = true } else { updatedNotesKey = false }
            let updatedPostKey: Bool
            if case .set = parsedUpdate.postMeetingNotesUpdate { updatedPostKey = true } else { updatedPostKey = false }

            let sourceDeviceID = await appState.localMeetingSyncManager.resolvedLocalDeviceID()
            let updatedEntry: MeetingEntry
            let previousAliases: MeetingSpeakerAliasMap
            let didChangeFolder: Bool

            if let manager = appState.meetingRecorderManager,
               let activeSession = manager.activeSession,
               activeSession.id == id {
                let outcome = try await appState.localMeetingSyncManager.serializeMeetingMutation(
                    for: id
                ) { @MainActor [weak self] () async throws -> ActiveMeetingUpdateOutcome in
                    guard let self, let appState = self.appState else {
                        throw BridgeError(errorDescription: "App state unavailable")
                    }
                    guard await appState.canPersistActiveSessionRow(for: activeSession) else {
                        throw BridgeError(
                            errorDescription: "This recording no longer owns the meeting because it was deleted or replaced on another device."
                        )
                    }
                    guard let entry = self.fetchMeetingEntry(id: id, appState: appState),
                          entry.syncDeletedAt == nil,
                          entry.activeJSONLPath == activeSession.jsonlRelativePath else {
                        throw BridgeError(
                            errorDescription: "This recording no longer owns the meeting because it was deleted or replaced on another device."
                        )
                    }
                    let priorAliases = entry.speakerAliases
                    let folderChanged: Bool
                    do {
                        folderChanged = try Self.applyParsedMeetingUpdate(
                            entry: entry,
                            update: parsedUpdate,
                            meetingFolderStore: appState.meetingFolderStore,
                            dataStore: appState.dataStore,
                            ledger: .shared,
                            orgStore: .shared,
                            sourceDeviceID: sourceDeviceID
                        )
                    } catch is MeetingNotesConflictError {
                        return .conflict
                    }
                    if updatedTitleKey {
                        manager.updateActiveTitle(entry.customTitle)
                        appState.meetingCompanionState.title = entry.customTitle
                    }
                    if updatedNotesKey {
                        manager.notepad.liveNotes = entry.userNotes ?? ""
                    }
                    if updatedPostKey {
                        manager.notepad.postMeetingNotes = entry.postMeetingNotes ?? ""
                    }
                    appState.recordProcessingFieldUpdates(
                        meetingID: entry.id,
                        updatedCustomTitle: updatedTitleKey,
                        customTitleCleared: updatedTitleKey && entry.customTitle == nil,
                        updatedUserNotes: updatedNotesKey,
                        userNotesCleared: updatedNotesKey && entry.userNotes == nil,
                        updatedPostMeetingNotes: updatedPostKey,
                        postMeetingNotesCleared: updatedPostKey && entry.postMeetingNotes == nil
                    )
                    return .updated(didChangeFolder: folderChanged, previousAliases: priorAliases)
                }
                switch outcome {
                case .conflict:
                    return MeetingNotesConflictDTO(
                        notesConflict: true,
                        latest: try await loadMeetingDetail(id: id)
                    )
                case .updated(let folderChanged, let priorAliases):
                    guard let entry = fetchMeetingEntry(id: id, appState: appState) else {
                        throw BridgeError(errorDescription: "Meeting not found.")
                    }
                    updatedEntry = entry
                    previousAliases = priorAliases
                    didChangeFolder = folderChanged
                }
            } else {
                guard let entry = fetchMeetingEntry(id: id, appState: appState) else {
                    throw BridgeError(errorDescription: "Meeting not found.")
                }
                previousAliases = entry.speakerAliases
                do {
                    didChangeFolder = try Self.applyParsedMeetingUpdate(
                        entry: entry,
                        update: parsedUpdate,
                        meetingFolderStore: appState.meetingFolderStore,
                        dataStore: appState.dataStore,
                        ledger: .shared,
                        orgStore: .shared,
                        sourceDeviceID: sourceDeviceID
                    )
                } catch is MeetingNotesConflictError {
                    return MeetingNotesConflictDTO(
                        notesConflict: true,
                        latest: try await loadMeetingDetail(id: id)
                    )
                }
                updatedEntry = entry
                let isActiveOrFinalizing = entry.activeJSONLPath != nil
                    || appState.meetingRecorderManager?.isFinalizing == true
                if isActiveOrFinalizing {
                    appState.recordProcessingFieldUpdates(
                        meetingID: entry.id,
                        updatedCustomTitle: updatedTitleKey,
                        customTitleCleared: updatedTitleKey && entry.customTitle == nil,
                        updatedUserNotes: updatedNotesKey,
                        userNotesCleared: updatedNotesKey && entry.userNotes == nil,
                        updatedPostMeetingNotes: updatedPostKey,
                        postMeetingNotesCleared: updatedPostKey && entry.postMeetingNotes == nil
                    )
                }
            }
            appState.notifyMemorySourceUpdated(type: .meeting, id: updatedEntry.id)
            appState.feedManager.refreshMeeting(updatedEntry)
            if let path = Self.nonEmpty(updatedEntry.markdownPath) {
                _ = await appState.archiveWriter.patchMeetingArchive(
                    markdownPath: path,
                    effectiveTitle: updatedEntry.displayTitle,
                    headingTitle: MeetingTranscriptSupport.sanitizedSingleLineTitle(updatedEntry.displayTitle),
                    userNotes: updatedEntry.userNotes ?? "",
                    postMeetingNotes: updatedEntry.postMeetingNotes ?? "",
                    oldSpeakerAliases: previousAliases,
                    newSpeakerAliases: updatedEntry.speakerAliases
                )
            }
            appState.appleNotesSyncManager.scheduleAutoSync(for: updatedEntry.id)
            if didChangeFolder {
                NotificationCenter.default.post(name: .organizationChanged, object: nil)
            }
            push("feed.changed", payload: nil)
            return try await loadMeetingDetail(id: id)

        case "meetings.toggleActionItem":
            let p = try BridgeParams.decode(MeetingToggleActionParams.self, from: params, errorDescription: "meetings.toggleActionItem needs id and text")
            guard let id = p.id.flatMap(UUID.init(uuidString:)),
                  let entry = fetchMeetingEntry(id: id, appState: appState) else {
                throw BridgeError(errorDescription: "Meeting not found.")
            }
            let targetItem: MeetingActionItem
            if let aid = p.actionItemId,
               let uuid = UUID(uuidString: aid),
               let exact = entry.actionItems.first(where: { $0.id == uuid }) {
                targetItem = exact
            } else {
                targetItem = MeetingActionItem(
                    text: p.text,
                    owner: p.owner,
                    dueDate: p.due,
                    isCompleted: p.done ?? false,
                    sourceTimestamp: p.seconds
                )
            }
            var items = entry.actionItems
            var md = entry.enhancedNotes
            let updatedEnhancedInPlace = MeetingTranscriptSupport.applyActionItemToggle(
                targetItem,
                items: &items,
                enhancedNotes: &md
            )
            entry.actionItems = items
            entry.enhancedNotes = md
            entry.syncUpdatedAt = Date()
            entry.sourceDeviceID = await appState.localMeetingSyncManager.resolvedLocalDeviceID()
            _ = appState.dataStore.saveChanges()
            appState.notifyMemorySourceUpdated(type: .meeting, id: entry.id)
            appState.feedManager.refreshMeeting(entry)
            appState.appleNotesSyncManager.scheduleAutoSync(for: entry.id)

            if let markdownPath = Self.nonEmpty(entry.markdownPath) {
                let updatedEnhanced = updatedEnhancedInPlace ? entry.enhancedNotes : nil
                let actionBody = items.map { item -> String in
                    let box = item.isCompleted ? "[x]" : "[ ]"
                    var tags: [String] = []
                    if let owner = item.owner { tags.append(owner) }
                    if let due = item.dueDate { tags.append(due) }
                    let meta = tags.isEmpty ? "" : " *(\(tags.joined(separator: " · ")))*"
                    return "- \(box) \(item.text)\(meta)"
                }.joined(separator: "\n")
                _ = await appState.archiveWriter.rewriteMeetingSection(
                    markdownPath: markdownPath,
                    heading: "Action Items",
                    body: actionBody,
                    standaloneActionItems: items,
                    standaloneBookmarks: entry.bookmarks
                )
                if let updatedEnhanced, !updatedEnhanced.isEmpty {
                    _ = await appState.archiveWriter.rewriteMeetingSection(
                        markdownPath: markdownPath,
                        heading: "AI Summary",
                        body: updatedEnhanced
                    )
                }
            }
            return try await loadMeetingDetail(id: id)

        case "meetings.renameSpeaker":
            let p = try BridgeParams.decode(MeetingRenameSpeakerParams.self, from: params, errorDescription: "meetings.renameSpeaker needs id, speakerKey, label")
            guard let id = p.id.flatMap(UUID.init(uuidString:)),
                  let entry = fetchMeetingEntry(id: id, appState: appState) else {
                throw BridgeError(errorDescription: "Meeting not found.")
            }
            let previousAliases = entry.speakerAliases
            var nextAliases = previousAliases
            let trimmedLabel = p.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLabel.isEmpty {
                nextAliases.removeValue(forKey: p.speakerKey)
            } else {
                nextAliases[p.speakerKey] = trimmedLabel
            }
            entry.speakerAliases = nextAliases
            entry.syncUpdatedAt = Date()
            entry.sourceDeviceID = await appState.localMeetingSyncManager.resolvedLocalDeviceID()
            _ = appState.dataStore.saveChanges()
            appState.recordProcessingSpeakerAliasUpdate(
                meetingID: entry.id,
                speakerKey: p.speakerKey,
                cleared: trimmedLabel.isEmpty
            )

            if let path = Self.nonEmpty(entry.markdownPath) {
                _ = await appState.archiveWriter.patchMeetingArchive(
                    markdownPath: path,
                    effectiveTitle: entry.displayTitle,
                    headingTitle: MeetingTranscriptSupport.sanitizedSingleLineTitle(entry.displayTitle),
                    userNotes: entry.userNotes ?? "",
                    postMeetingNotes: entry.postMeetingNotes ?? "",
                    oldSpeakerAliases: previousAliases,
                    newSpeakerAliases: nextAliases
                )
            }
            let meetingID = entry.id
            let confirmKeys: Set<String> = if !trimmedLabel.isEmpty,
                (p.confirmVoice == true || previousAliases[p.speakerKey]?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedLabel) {
                [p.speakerKey]
            } else {
                []
            }
            let didStartEnrollmentTask: Bool = await withCheckedContinuation { continuation in
                let resumedLock = OSAllocatedUnfairLock(initialState: false)
                let resumeOnce: @Sendable (Bool) -> Void = { value in
                    let shouldResume = resumedLock.withLock { resumed -> Bool in
                        guard !resumed else { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: value)
                    }
                }
                let task = MeetingVoiceprintEnrollmentHelper.enrollVoiceprintsFromRenamedAliases(
                    meetingID: meetingID,
                    previousAliases: previousAliases,
                    newAliases: nextAliases,
                    attendeeNames: entry.attendeeNames,
                    attendeeEmails: entry.attendeeEmails,
                    learningEnabled: p.rememberVoice,
                    confirmSpeakerKeys: confirmKeys,
                    onVaultWriteFinished: { _ in
                        resumeOnce(true)
                    },
                    onVaultMutationFinished: { [weak appState] _ in
                        guard let appState else { return }
                        await appState.handleMeetingSpeakerAliasesMutated(meetingID: meetingID)
                    }
                )
                if task == nil {
                    resumeOnce(false)
                }
            }
            if !didStartEnrollmentTask {
                appState.notifyMemorySourceUpdated(type: .meeting, id: meetingID)
            }
            appState.appleNotesSyncManager.scheduleAutoSync(for: entry.id)
            push("meeting.changed", payload: nil)
            return try await loadMeetingDetail(id: id)

        case "meetings.regenerateNotes":
            let p = try BridgeParams.decode(MeetingRegenerateParams.self, from: params, errorDescription: "meetings.regenerateNotes needs id")
            guard let id = p.id.flatMap(UUID.init(uuidString:)),
                  let entry = fetchMeetingEntry(id: id, appState: appState) else {
                throw BridgeError(errorDescription: "Meeting not found.")
            }
            _ = await appState.regenerateEnhancedNotes(for: entry, templateID: Self.nonEmpty(p.templateId))
            appState.feedManager.refreshMeeting(entry)
            push("feed.changed", payload: nil)
            appState.appleNotesSyncManager.scheduleAutoSync(for: entry.id)
            push("meeting.changed", payload: nil)
            return try await loadMeetingDetail(id: id)

        case "meetings.importAudio":
            let panel = NSOpenPanel()
            panel.title = "Import Meeting Recording"
            panel.allowedContentTypes = [.audio, .mpeg4Audio, .mp3, .wav, .aiff]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            guard let url = try await presentFilePanel(panel) else {
                return OK(ok: false)
            }
            guard let manager = appState.meetingRecorderManager else {
                throw BridgeError(errorDescription: "Meeting recorder unavailable.")
            }
            let imported = await manager.importAudioFile(url: url)
            if imported {
                push("meeting.changed", payload: nil)
                push("feed.changed", payload: nil)
            }
            return OK(ok: imported)

        case "templates.list":
            return Self.makeTemplateDTOs(from: appState.meetingTemplateStore.allTemplates)

        case "templates.save":
            let p = try BridgeParams.decode(TemplateSaveParams.self, from: params, errorDescription: "templates.save needs name and sections")
            let specs = p.sections.map { sec in
                MeetingTemplate.SectionSpec(
                    id: sec.id.isEmpty ? UUID().uuidString.lowercased() : sec.id,
                    title: sec.title,
                    guidance: sec.guidance,
                    kind: MeetingTemplate.SectionKind(rawValue: sec.kind) ?? .custom
                )
            }
            let store = appState.meetingTemplateStore
            if let id = Self.nonEmpty(p.id),
               let existing = store.customTemplates.first(where: { $0.id == id }) {
                var updated = existing
                updated.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? existing.name : p.name.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.summary = (p.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                updated.iconName = Self.nonEmpty(p.iconName) ?? existing.iconName
                updated.sections = specs.isEmpty ? existing.sections : specs
                store.updateCustomTemplate(updated)
            } else {
                store.addTemplate(
                    name: p.name,
                    summary: p.summary ?? "",
                    iconName: Self.nonEmpty(p.iconName) ?? "doc.text",
                    sections: specs
                )
            }
            return Self.makeTemplateDTOs(from: store.allTemplates)

        case "templates.delete":
            let id = try BridgeParams.decode(MeetingParams.self, from: params, errorDescription: "templates.delete needs id").id ?? ""
            appState.meetingTemplateStore.deleteCustomTemplate(id: id)
            return Self.makeTemplateDTOs(from: appState.meetingTemplateStore.allTemplates)

        case "webhooks.deliveries":
            return await loadWebhookDeliveries()

        case "webhooks.retry":
            let id = try BridgeParams.decode(MeetingParams.self, from: params, errorDescription: "webhooks.retry needs id").id ?? ""
            guard let uuid = UUID(uuidString: id) else {
                throw BridgeError(errorDescription: "Invalid webhook delivery id")
            }
            await appState.meetingWebhookSender.retryFromLog(id: uuid, currentURL: appState.settingsManager.meetingWebhookURL)
            return await loadWebhookDeliveries()

        default:
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
    }

    private func fetchMeetingEntry(id: UUID, appState: AppState) -> MeetingEntry? {
        var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return appState.dataStore.fetch(descriptor).first
    }

    static func makeTemplateDTOs(from templates: [MeetingTemplate]) -> [MeetingTemplateDTO] {
        templates.map { tmpl in
            MeetingTemplateDTO(
                id: tmpl.id,
                name: tmpl.name,
                summary: tmpl.summary,
                iconName: tmpl.iconName,
                isBuiltIn: tmpl.isBuiltIn,
                sections: tmpl.sections.map {
                    MeetingTemplateSectionDTO(
                        id: $0.id,
                        title: $0.title,
                        guidance: $0.guidance,
                        kind: $0.kind.rawValue
                    )
                }
            )
        }
    }

    private func loadWebhookDeliveries() async -> [WebhookDeliveryDTO] {
        let envelopes = await MeetingWebhookOutbox.shared.recent(limit: 20)
        return envelopes.map { env in
            WebhookDeliveryDTO(
                id: env.id.uuidString,
                event: env.event,
                webhookURL: env.webhookURL,
                state: env.state.rawValue,
                attempts: env.attempts,
                lastError: env.lastError,
                lastStatusCode: env.lastStatusCode,
                createdAt: Self.iso.string(from: env.createdAt),
                lastAttemptAt: env.lastAttemptAt.map { Self.iso.string(from: $0) },
                nextAttemptAt: env.nextAttemptAt.map { Self.iso.string(from: $0) }
            )
        }
    }
}
