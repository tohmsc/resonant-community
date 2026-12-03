import Foundation

/// Bridge handlers for Apple Notes meeting backup sync in the Web UI.
extension WebUIBridge {

    struct AppleNotesStatusDTO: Encodable, Equatable {
        let enabled: Bool
        let folderName: String
        let accountName: String
        let includeTranscript: Bool
        let availableAccounts: [String]
        /// authorized | notDetermined | denied | notesNotRunning
        let permissionStatus: String
        let isSyncing: Bool
        let progressCompleted: Int
        let progressTotal: Int
        let syncedCount: Int
        let totalCount: Int
        let lastSyncedAt: String?
        let lastSummary: String?
        let lastError: String?
    }

    struct AppleNotesMeetingSyncDTO: Encodable, Equatable {
        let ok: Bool
        let synced: Bool
        let skipped: Bool
        let action: String?
        let error: String?
    }

    private struct AppleNotesConfigureParams: Decodable {
        var enabled: Bool?
        var folderName: String?
        var accountName: String?
        var includeTranscript: Bool?
    }

    private struct AppleNotesSyncAllParams: Decodable {
        var force: Bool?
    }

    private struct AppleNotesMeetingParams: Decodable {
        var id: String?
        var force: Bool?
    }

    func appleNotesStatus(appState: AppState) -> AppleNotesStatusDTO {
        let settings = appState.settingsManager
        let manager = appState.appleNotesSyncManager
        let iso = ISO8601DateFormatter()
        return AppleNotesStatusDTO(
            enabled: settings.appleNotesSyncEnabled,
            folderName: settings.resolvedAppleNotesFolderName,
            accountName: settings.appleNotesAccountName.trimmingCharacters(in: .whitespacesAndNewlines),
            includeTranscript: settings.appleNotesIncludeTranscript,
            availableAccounts: manager.availableAccounts,
            permissionStatus: manager.permissionStatus.rawValue,
            isSyncing: manager.isSyncing,
            progressCompleted: manager.progressCompleted,
            progressTotal: manager.progressTotal,
            syncedCount: manager.syncedMeetingCount,
            totalCount: manager.totalEligibleMeetingCount,
            lastSyncedAt: manager.lastSyncedAt.map { iso.string(from: $0) },
            lastSummary: manager.lastSyncSummary,
            lastError: manager.lastError
        )
    }

    func handleAppleNotes(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        let settings = appState.settingsManager
        let manager = appState.appleNotesSyncManager

        switch method {
        case "appleNotes.status":
            await manager.refreshStatus()
            return appleNotesStatus(appState: appState)

        case "appleNotes.configure":
            let decoded = try BridgeParams.decode(AppleNotesConfigureParams.self, from: params)
            var shouldTriggerSync = false
            let wasEnabled = settings.appleNotesSyncEnabled

            if let enabled = decoded.enabled {
                settings.appleNotesSyncEnabled = enabled
                if enabled && !wasEnabled {
                    shouldTriggerSync = true
                }
            }
            if let rawFolder = decoded.folderName {
                let sanitized = MeetingAppleNotesFormatter.Options.sanitizedFolderName(rawFolder)
                if settings.appleNotesFolderName != sanitized {
                    settings.appleNotesFolderName = sanitized
                    if settings.appleNotesSyncEnabled {
                        shouldTriggerSync = true
                    }
                }
            }
            if let rawAccount = decoded.accountName {
                let trimmed = rawAccount.trimmingCharacters(in: .whitespacesAndNewlines)
                if settings.appleNotesAccountName != trimmed {
                    settings.appleNotesAccountName = trimmed
                    if settings.appleNotesSyncEnabled {
                        shouldTriggerSync = true
                    }
                }
            }
            if let includeTranscript = decoded.includeTranscript {
                if settings.appleNotesIncludeTranscript != includeTranscript {
                    settings.appleNotesIncludeTranscript = includeTranscript
                    if settings.appleNotesSyncEnabled {
                        shouldTriggerSync = true
                    }
                }
            }

            if shouldTriggerSync {
                Task { @MainActor in
                    _ = await manager.syncAllMeetings(force: false)
                }
            }
            return appleNotesStatus(appState: appState)

        case "appleNotes.syncAll":
            let decoded = try BridgeParams.decode(AppleNotesSyncAllParams.self, from: params)
            _ = await manager.syncAllMeetings(force: decoded.force ?? false)
            return appleNotesStatus(appState: appState)

        case "appleNotes.syncMeeting":
            let decoded = try BridgeParams.decode(
                AppleNotesMeetingParams.self,
                from: params,
                errorDescription: "appleNotes.syncMeeting needs a valid meeting id"
            )
            guard let rawID = decoded.id, let meetingID = UUID(uuidString: rawID) else {
                throw BridgeError(errorDescription: "appleNotes.syncMeeting needs a valid meeting id")
            }
            let result = await manager.syncMeeting(id: meetingID, force: decoded.force ?? false)
            return AppleNotesMeetingSyncDTO(
                ok: result.synced,
                synced: result.synced,
                skipped: result.skipped,
                action: result.action?.rawValue,
                error: result.errorMessage
            )

        case "appleNotes.openNote":
            let decoded = try BridgeParams.decode(
                AppleNotesMeetingParams.self,
                from: params,
                errorDescription: "appleNotes.openNote needs a valid meeting id"
            )
            guard let rawID = decoded.id, let meetingID = UUID(uuidString: rawID) else {
                throw BridgeError(errorDescription: "appleNotes.openNote needs a valid meeting id")
            }
            try await manager.openMeetingInAppleNotes(id: meetingID)
            return OK(ok: true)

        case "appleNotes.openFolder":
            try await manager.openBackupFolderInAppleNotes()
            return OK(ok: true)

        case "appleNotes.openPrivacy":
            manager.openAutomationPrivacySettings()
            return OK(ok: true)

        default:
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
    }
}
