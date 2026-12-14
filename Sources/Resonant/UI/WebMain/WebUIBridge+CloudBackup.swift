import AppKit
import Defaults
import Foundation
import UniformTypeIdentifiers

/// Bridge handlers for 100% offline local backup export/import (.resonantbackup)
/// and zero-login in-app support requests.
extension WebUIBridge {
    struct LocalBackupExportResultDTO: Encodable, Equatable {
        let ok: Bool
        let cancelled: Bool
        let path: String?
        let entryCount: Int
        let byteSize: Int
        let message: String?
    }

    struct LocalBackupImportResultDTO: Encodable, Equatable {
        let ok: Bool
        let cancelled: Bool
        let path: String?
        let entryCount: Int
        let message: String?
    }

    struct SupportSubmitResultDTO: Encodable, Equatable {
        let ok: Bool
        let ticketId: String
        let state: String
        let t3Dispatched: Bool
        let diagnosticsAttached: Bool
    }

    private struct SupportSubmitParams: Decodable {
        var kind: String?
        var severity: String?
        var message: String?
        var email: String?
        var includeDiagnostics: Bool?
    }

    func handleCloudBackup(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "backup.exportLocal":
            let dictEntries = Self.fetchDictionaryBackupItems(appState: appState)
            let bundle = CloudBackupBundle(
                version: 1,
                exportedAt: ISO8601DateFormatter().string(from: Date()),
                hotkeyTrigger: appState.settingsManager.hotkeyTrigger.rawValue,
                hotkeyMode: appState.settingsManager.hotkeyMode.rawValue,
                transcriptionLanguage: appState.settingsManager.transcriptionLanguage,
                primedLanguages: appState.settingsManager.primedLanguages,
                mcpServerEnabled: appState.settingsManager.mcpServerEnabled,
                dictionaryEntries: dictEntries
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(bundle)

            let panel = NSSavePanel()
            panel.title = "Export Resonant Backup"
            panel.message = "Save your settings, hotkeys, and dictionary to a local .resonantbackup file."
            panel.nameFieldStringValue = "Resonant-Backup.resonantbackup"
            panel.canCreateDirectories = true
            panel.allowedContentTypes = [
                UTType(filenameExtension: "resonantbackup") ?? .json,
                .json,
            ]
            guard let url = try await presentFilePanel(panel) else {
                return LocalBackupExportResultDTO(
                    ok: false,
                    cancelled: true,
                    path: nil,
                    entryCount: 0,
                    byteSize: 0,
                    message: nil
                )
            }
            try data.write(to: url, options: .atomic)
            Defaults[.lastCloudBackupTimestamp] = Date().timeIntervalSince1970 * 1000.0
            Defaults[.lastCloudBackupByteSize] = data.count
            return LocalBackupExportResultDTO(
                ok: true,
                cancelled: false,
                path: url.path,
                entryCount: dictEntries.count,
                byteSize: data.count,
                message: "Exported \(dictEntries.count) dictionary entries to \(url.lastPathComponent)."
            )

        case "backup.importLocal":
            let panel = NSOpenPanel()
            panel.title = "Import Resonant Backup"
            panel.message = "Choose a .resonantbackup file to restore your settings, hotkeys, and dictionary."
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            panel.allowedContentTypes = [
                UTType(filenameExtension: "resonantbackup") ?? .json,
                .json,
            ]
            guard let url = try await presentFilePanel(panel) else {
                return LocalBackupImportResultDTO(
                    ok: false,
                    cancelled: true,
                    path: nil,
                    entryCount: 0,
                    message: nil
                )
            }
            let data = try Data(contentsOf: url)
            guard data.count <= 2 * 1024 * 1024 else {
                throw BridgeError(errorDescription: "Backup file is too large (maximum 2 MB).")
            }
            let bundle: CloudBackupBundle
            do {
                bundle = try JSONDecoder().decode(CloudBackupBundle.self, from: data)
            } catch {
                throw BridgeError(errorDescription: "That file is not a valid Resonant backup.")
            }
            Self.applyRestoredBundle(bundle, appState: appState)
            return LocalBackupImportResultDTO(
                ok: true,
                cancelled: false,
                path: url.path,
                entryCount: bundle.dictionaryEntries.count,
                message: "Restored settings and \(bundle.dictionaryEntries.count) dictionary entries from \(url.lastPathComponent)."
            )

        case "support.submit":
            let decoded = try BridgeParams.decode(SupportSubmitParams.self, from: params)
            let msg = decoded.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard msg.count >= 3 else {
                throw BridgeError(errorDescription: "Please describe your issue or request.")
            }
            let email = decoded.email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            guard let email, !email.isEmpty else {
                throw BridgeError(errorDescription: "Enter an email address so we can reply to your request.")
            }
            guard let supportBaseURL = Self.resolveSupportServerURL() else {
                throw BridgeError(
                    errorDescription: "Hosted support is not configured in this Community build. Export diagnostics locally below or open an issue on GitHub."
                )
            }
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            let macosVersion = ProcessInfo.processInfo.operatingSystemVersionString
            let shouldAttachDiagnostics = decoded.includeDiagnostics ?? true
            var diagnosticsFilename: String?
            var diagnosticsReport: String?
            if shouldAttachDiagnostics {
                let report = await SupportDiagnostics.collectReport(windowMinutes: 30, maxEntries: 1_500)
                diagnosticsFilename = SupportDiagnostics.defaultExportFilename(at: report.generatedAt)
                diagnosticsReport = report.attachmentText()
            }
            let client = CloudBackupClient()
            let receipt = try await client.submitSupportRequest(
                baseURL: supportBaseURL,
                authToken: nil,
                payload: SupportRequestPayload(
                    email: email,
                    name: nil,
                    kind: decoded.kind ?? "support",
                    severity: decoded.severity,
                    message: msg,
                    source: "mac_app",
                    appVersion: appVersion,
                    macosVersion: macosVersion,
                    diagnosticsFilename: diagnosticsFilename,
                    diagnosticsReport: diagnosticsReport
                )
            )
            return SupportSubmitResultDTO(
                ok: receipt.ok,
                ticketId: receipt.ticketId,
                state: receipt.state,
                t3Dispatched: receipt.t3Dispatched,
                diagnosticsAttached: receipt.diagnosticsAttached == true
            )

        default:
            throw BridgeError(errorDescription: "Unknown backup/support method \(method)")
        }
    }

    static func resolveSupportServerURL(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        customCloudServerURL: String? = Defaults[.customCloudServerURL]
    ) -> String? {
        if let envURL = processEnvironment[AppEnvironment.ProcessEnvironmentKey.authBaseURL]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty {
            return envURL
        }
        if let plistURL = (infoDictionary?[AppEnvironment.InfoDictionaryKey.authBaseURL] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty {
            return plistURL
        }
        if let customURL = customCloudServerURL?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty {
            return customURL
        }
        if AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary) {
            return nil
        }
        return SelfHostEndpointConfig.defaultServerURL
    }

    static func fetchDictionaryBackupItems(appState: AppState) -> [CloudBackupBundle.DictionaryBackupItem] {
        appState.dictionaryStore.allWords.map {
            CloudBackupBundle.DictionaryBackupItem(spoken: $0.spoken, written: $0.written)
        }
    }

    static func applyRestoredBundle(_ bundle: CloudBackupBundle, appState: AppState) {
        var patch: [String: Any] = [:]
        if let trigger = bundle.hotkeyTrigger, !trigger.isEmpty {
            patch["hotkeyTrigger"] = trigger
        }
        if let mode = bundle.hotkeyMode, !mode.isEmpty {
            patch["hotkeyMode"] = mode
        }
        if let lang = bundle.transcriptionLanguage, !lang.isEmpty {
            patch["transcriptionLanguage"] = lang
        }
        if let primed = bundle.primedLanguages {
            patch["primedLanguages"] = primed
        }
        if !patch.isEmpty {
            Self.applySettingsPatch(patch, to: appState.settingsManager)
            if patch["transcriptionLanguage"] != nil || patch["primedLanguages"] != nil {
                appState.handleLanguageSettingsChanged()
            }
            if patch["hotkeyTrigger"] != nil || patch["hotkeyMode"] != nil {
                let settings = appState.settingsManager
                appState.hotkeyManager.reconfigure(
                    triggers: settings.hotkeyTriggers,
                    mode: settings.hotkeyMode,
                    holdToTalkLockEnabled: settings.hotkeyHoldLockEnabled,
                    doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled
                )
            }
        }
        if let mcpEnabled = bundle.mcpServerEnabled {
            appState.settingsManager.mcpServerEnabled = mcpEnabled
        }
        let existingKeys = Set(
            appState.dictionaryStore.allWords.map {
                "\($0.spoken.lowercased())->\($0.written.lowercased())"
            }
        )
        for item in bundle.dictionaryEntries {
            let key = "\(item.spoken.lowercased())->\(item.written.lowercased())"
            if !existingKeys.contains(key) {
                appState.dictionaryStore.add(spoken: item.spoken, written: item.written)
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
