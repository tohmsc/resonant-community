import AppKit
import Carbon
import Foundation
import os

/// Automation consent state for talking to Apple Notes (`com.apple.Notes`).
enum AppleNotesPermissionStatus: String, Codable, Sendable, Equatable {
    case authorized
    case notDetermined
    case denied
    case notesNotRunning
}

/// Outcome of creating or updating a single note in Apple Notes.
struct AppleNotesUpsertResult: Sendable, Equatable {
    enum Action: String, Sendable, Equatable {
        case created
        case updated
        case relinked
    }

    let noteID: String
    let action: Action
}

/// Actionable errors from Apple Notes automation.
enum AppleNotesError: LocalizedError, Sendable, Equatable {
    case permissionDenied
    case notesUnavailable(String)
    case noteNotFound
    case scriptFailed(code: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Resonant doesn’t have permission to control Apple Notes. Allow it in System Settings › Privacy & Security › Automation › Resonant."
        case .notesUnavailable(let detail):
            return detail
        case .noteNotFound:
            return "Couldn’t find that note in Apple Notes."
        case .scriptFailed(_, let message):
            return message.isEmpty ? "Apple Notes sync failed." : message
        }
    }

    var isPermissionError: Bool {
        if case .permissionDenied = self { return true }
        return false
    }
}

/// Transport abstraction so sync orchestration can be unit-tested without launching Apple Notes.
protocol AppleNotesTransport: Sendable {
    func checkPermission() -> AppleNotesPermissionStatus
    func checkPermissionAsync() async -> AppleNotesPermissionStatus
    func listAccounts() async throws -> [String]
    func upsertNote(
        meetingID: UUID,
        folderName: String,
        accountName: String?,
        existingNoteID: String?,
        htmlBody: String
    ) async throws -> AppleNotesUpsertResult
    func openNote(
        noteID: String?,
        meetingID: UUID,
        folderName: String,
        accountName: String?
    ) async throws
    func openFolder(folderName: String, accountName: String?) async throws
}

extension AppleNotesTransport {
    func checkPermissionAsync() async -> AppleNotesPermissionStatus {
        checkPermission()
    }
}

/// Live AppleScript bridge to macOS Apple Notes (`com.apple.Notes`).
///
/// Uses `NSAppleScript` on a dedicated serial queue so TCC Automation consent is
/// attributed directly to Resonant.app, never blocks the main thread, and never
/// steals focus during background syncs.
final class LiveAppleNotesAutomationClient: AppleNotesTransport, @unchecked Sendable {

    static let notesBundleID = "com.apple.Notes"
    static let automationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    )!

    private static let logger = Logger(
        subsystem: "com.resonance.resonant",
        category: "AppleNotesAutomation"
    )

    private static let scriptQueue = DispatchQueue(
        label: "com.resonance.resonant.apple-notes-automation",
        qos: .utility
    )

    func checkPermission() -> AppleNotesPermissionStatus {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: Self.notesBundleID).isEmpty else {
            return .notesNotRunning
        }

        var addressDesc = AEAddressDesc()
        let bundleIDData = Data(Self.notesBundleID.utf8)
        let createStatus: OSStatus = bundleIDData.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return OSStatus(paramErr) }
            return OSStatus(
                AECreateDesc(
                    DescType(typeApplicationBundleID),
                    baseAddress,
                    bundleIDData.count,
                    &addressDesc
                )
            )
        }
        guard createStatus == noErr else {
            return .notDetermined
        }
        defer { AEDisposeDesc(&addressDesc) }

        let status = AEDeterminePermissionToAutomateTarget(
            &addressDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            false
        )
        switch Int(status) {
        case Int(noErr):
            return .authorized
        case -1743: // errAEEventNotPermitted
            return .denied
        case -1744: // errAEEventWouldRequireUserConsent
            return .notDetermined
        case -600:  // procNotFound
            return .notesNotRunning
        default:
            return .notDetermined
        }
    }

    /// Runs `AEDeterminePermissionToAutomateTarget` off the main thread because
    /// Apple Events TCC queries can stall main-actor responsiveness (APPLE-IOS-ZZ).
    func checkPermissionAsync() async -> AppleNotesPermissionStatus {
        await withCheckedContinuation { continuation in
            Self.scriptQueue.async {
                continuation.resume(returning: self.checkPermission())
            }
        }
    }

    func listAccounts() async throws -> [String] {
        let source = Self.listAccountsScript()
        let raw = try await executeScript(source)
        return raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    func upsertNote(
        meetingID: UUID,
        folderName: String,
        accountName: String?,
        existingNoteID: String?,
        htmlBody: String
    ) async throws -> AppleNotesUpsertResult {
        let tempURL = try writeTemporaryHTMLFile(htmlBody)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let source = Self.upsertNoteScript(
            bodyFilePath: tempURL.path,
            folderName: folderName,
            accountName: accountName,
            existingNoteID: existingNoteID,
            markerToken: MeetingAppleNotesFormatter.backupMarker(for: meetingID)
        )
        let raw = try await executeScript(source)
        return try Self.parseUpsertOutput(raw)
    }

    func openNote(
        noteID: String?,
        meetingID: UUID,
        folderName: String,
        accountName: String?
    ) async throws {
        let source = Self.openNoteScript(
            folderName: folderName,
            accountName: accountName,
            existingNoteID: noteID,
            markerToken: MeetingAppleNotesFormatter.backupMarker(for: meetingID)
        )
        _ = try await executeScript(source)
    }

    func openFolder(folderName: String, accountName: String?) async throws {
        let source = Self.openFolderScript(
            folderName: folderName,
            accountName: accountName
        )
        _ = try await executeScript(source)
    }

    // MARK: - Script Builders (Internal for Testing)

    static func appleScriptQuoted(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    static func listAccountsScript() -> String {
        """
        tell application id "\(notesBundleID)"
            set accountNames to name of every account
            set AppleScript's text item delimiters to linefeed
            set joinedNames to accountNames as text
            set AppleScript's text item delimiters to ""
            return joinedNames
        end tell
        """
    }

    static func upsertNoteScript(
        bodyFilePath: String,
        folderName: String,
        accountName: String?,
        existingNoteID: String?,
        markerToken: String
    ) -> String {
        let escapedPath = appleScriptQuoted(bodyFilePath)
        let escapedFolder = appleScriptQuoted(folderName)
        let escapedAccount = appleScriptQuoted(accountName ?? "")
        let escapedExistingID = appleScriptQuoted(existingNoteID ?? "")
        let escapedMarker = appleScriptQuoted(markerToken)

        // IMPORTANT: `read (POSIX file ...)` is a StandardAdditions call and must run
        // outside `tell application id "com.apple.Notes"` to avoid macOS scripting
        // addition coercion errors. Also never call `activate` here so sync stays quiet.
        return """
        set noteBody to read (POSIX file "\(escapedPath)") as «class utf8»
        set desiredAccountName to "\(escapedAccount)"
        set desiredFolderName to "\(escapedFolder)"
        set existingNoteID to "\(escapedExistingID)"
        set markerToken to "\(escapedMarker)"

        tell application id "\(notesBundleID)"
            set targetAccount to missing value
            if desiredAccountName is not "" then
                try
                    set targetAccount to first account whose name is desiredAccountName
                end try
            end if
            if targetAccount is missing value then
                try
                    set targetAccount to default account
                on error
                    set targetAccount to first account
                end try
            end if

            set targetFolder to missing value
            try
                set targetFolder to first folder of targetAccount whose name is desiredFolderName
            on error
                set targetFolder to make new folder at targetAccount with properties {name:desiredFolderName}
            end try

            set matchedNote to missing value
            set actionTaken to "created"
            if existingNoteID is not "" then
                try
                    set matchedNote to first note of targetFolder whose id is existingNoteID
                    set actionTaken to "updated"
                end try
            end if

            if matchedNote is missing value and markerToken is not "" then
                try
                    set folderNotes to notes of targetFolder
                    repeat with candidateNote in folderNotes
                        try
                            if (body of candidateNote) contains markerToken then
                                set matchedNote to candidateNote
                                set actionTaken to "relinked"
                                exit repeat
                            end if
                        end try
                    end repeat
                end try
            end if

            if matchedNote is not missing value then
                set body of matchedNote to noteBody
                return actionTaken & tab & (id of matchedNote)
            else
                set createdNote to make new note at targetFolder with properties {body:noteBody}
                return "created" & tab & (id of createdNote)
            end if
        end tell
        """
    }

    static func openNoteScript(
        folderName: String,
        accountName: String?,
        existingNoteID: String?,
        markerToken: String
    ) -> String {
        let escapedFolder = appleScriptQuoted(folderName)
        let escapedAccount = appleScriptQuoted(accountName ?? "")
        let escapedExistingID = appleScriptQuoted(existingNoteID ?? "")
        let escapedMarker = appleScriptQuoted(markerToken)

        return """
        set desiredAccountName to "\(escapedAccount)"
        set desiredFolderName to "\(escapedFolder)"
        set existingNoteID to "\(escapedExistingID)"
        set markerToken to "\(escapedMarker)"

        tell application id "\(notesBundleID)"
            set targetAccount to missing value
            if desiredAccountName is not "" then
                try
                    set targetAccount to first account whose name is desiredAccountName
                end try
            end if
            if targetAccount is missing value then
                try
                    set targetAccount to default account
                on error
                    set targetAccount to first account
                end try
            end if

            set targetFolder to first folder of targetAccount whose name is desiredFolderName
            set matchedNote to missing value
            if existingNoteID is not "" then
                try
                    set matchedNote to first note of targetFolder whose id is existingNoteID
                end try
            end if
            if matchedNote is missing value and markerToken is not "" then
                try
                    set folderNotes to notes of targetFolder
                    repeat with candidateNote in folderNotes
                        try
                            if (body of candidateNote) contains markerToken then
                                set matchedNote to candidateNote
                                exit repeat
                            end if
                        end try
                    end repeat
                end try
            end if
            if matchedNote is missing value then
                error "NOTE_NOT_FOUND" number 404
            end if
            show matchedNote
            activate
            return id of matchedNote
        end tell
        """
    }

    static func openFolderScript(
        folderName: String,
        accountName: String?
    ) -> String {
        let escapedFolder = appleScriptQuoted(folderName)
        let escapedAccount = appleScriptQuoted(accountName ?? "")

        return """
        set desiredAccountName to "\(escapedAccount)"
        set desiredFolderName to "\(escapedFolder)"

        tell application id "\(notesBundleID)"
            set targetAccount to missing value
            if desiredAccountName is not "" then
                try
                    set targetAccount to first account whose name is desiredAccountName
                end try
            end if
            if targetAccount is missing value then
                try
                    set targetAccount to default account
                on error
                    set targetAccount to first account
                end try
            end if

            set targetFolder to missing value
            try
                set targetFolder to first folder of targetAccount whose name is desiredFolderName
            on error
                set targetFolder to make new folder at targetAccount with properties {name:desiredFolderName}
            end try
            show targetFolder
            activate
            return name of targetFolder
        end tell
        """
    }

    static func parseUpsertOutput(_ raw: String) throws -> AppleNotesUpsertResult {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "\t", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              let action = AppleNotesUpsertResult.Action(rawValue: parts[0]),
              !parts[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppleNotesError.scriptFailed(
                code: -1,
                message: "Unexpected response from Apple Notes."
            )
        }
        return AppleNotesUpsertResult(
            noteID: parts[1].trimmingCharacters(in: .whitespacesAndNewlines),
            action: action
        )
    }

    static func mapScriptError(_ errorInfo: NSDictionary?) -> AppleNotesError {
        let code = (errorInfo?[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
        let message = (errorInfo?[NSAppleScript.errorMessage] as? String)
            ?? (errorInfo?[NSAppleScript.errorBriefMessage] as? String)
            ?? "Apple Notes returned an error."

        if code == -1743 {
            return .permissionDenied
        }
        if code == 404 || message.contains("NOTE_NOT_FOUND") {
            return .noteNotFound
        }
        if code == -600 || code == -10814 {
            return .notesUnavailable("Apple Notes isn’t available on this Mac.")
        }
        return .scriptFailed(code: code, message: message)
    }

    // MARK: - Private Execution

    private func writeTemporaryHTMLFile(_ htmlBody: String) throws -> URL {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-apple-note-\(UUID().uuidString).html")
        let data = Data(htmlBody.utf8)
        let created = FileManager.default.createFile(
            atPath: fileURL.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        )
        guard created else {
            throw AppleNotesError.scriptFailed(
                code: -1,
                message: "Could not prepare temporary note payload."
            )
        }
        return fileURL
    }

    private func executeScript(_ source: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            Self.scriptQueue.async {
                guard let script = NSAppleScript(source: source) else {
                    continuation.resume(
                        throwing: AppleNotesError.scriptFailed(
                            code: -1,
                            message: "Could not compile Apple Notes script."
                        )
                    )
                    return
                }

                var errorInfo: NSDictionary?
                let descriptor = script.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let mapped = Self.mapScriptError(errorInfo)
                    Self.logger.warning("Apple Notes script error: \(mapped.localizedDescription)")
                    continuation.resume(throwing: mapped)
                    return
                }
                continuation.resume(returning: descriptor.stringValue ?? "")
            }
        }
    }
}
