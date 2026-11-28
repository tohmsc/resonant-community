import AppKit
import Foundation
import SwiftData

/// Bridge handlers for full Settings, MCP server controls, Dictionary CRUD,
/// Vault info/reveal, and plain-text clipboard writes.
extension WebUIBridge {

    // MARK: - Payloads

    struct MCPStatus: Encodable, Equatable {
        let enabled: Bool
        let active: Bool
        let scriptPath: String?
        let registeredClients: [String]
        /// Every client Resonant can register with, in display order.
        let knownClients: [String]
        /// The known clients found on this Mac.
        let installedClients: [String]
        /// Every known client with what the page needs to draw it.
        let clients: [ClientInfo]
        /// off | unknown | ok | warn | error (the light on the title-bar icon)
        let health: String
        /// The latest connection check (daily, or from Refresh), if any.
        let lastCheck: MCPCheck?
        let configJson: String
        let codexToml: String
        let claudeCliCommand: String
    }

    struct ClientInfo: Encodable, Equatable {
        let id: String
        let name: String
        let bundleIds: [String]
        let installed: Bool
        /// Resonant writes this app's config itself (otherwise: manual setup).
        let auto: Bool
        let configPath: String?
        let manualHint: String?
    }

    struct MCPCheck: Encodable, Equatable {
        struct Client: Encodable, Equatable {
            let id: String
            let name: String
            /// ok | notInstalled | notRegistered | wrongPath | serverFailed
            let state: String
            let detail: String
        }
        let serverOK: Bool
        let toolCount: Int
        let serverDetail: String
        let clients: [Client]
        let checkedAt: String
    }

    struct TemplateOption: Encodable, Equatable {
        let id: String
        let name: String
    }

    struct TriggerOption: Encodable, Equatable {
        let id: String
        let label: String
    }

    struct FullSettings: Encodable, Equatable {
        let showInDock: Bool
        let launchAtLogin: Bool
        let betaUpdates: Bool
        let dictationAtBottom: Bool
        let hasHardwareNotch: Bool
        let hotkeyTrigger: String
        let hotkeyTriggerLabel: String
        let hotkeyTriggerOptions: [TriggerOption]
        let hotkeyMode: String
        let hotkeyHoldLockEnabled: Bool
        let hotkeyDoubleTapLockEnabled: Bool
        let commandShortcutEnabled: Bool
        let liveTranscriptPreviewEnabled: Bool
        let transcriptionLanguage: String
        let inputDeviceUID: String?
        let followSystemMicrophone: Bool
        let availableMics: [Mic]
        let memoLiveTranscriptPreviewEnabled: Bool
        let saveAudioEnabled: Bool
        let meetingJoinPromptEnabled: Bool
        let meetingAutoStartEnabled: Bool
        let meetingAutoStopEnabled: Bool
        let meetingUseCalendarHints: Bool
        let meetingUseSelectedMicrophone: Bool
        let meetingSaveAudio: Bool
        let meetingDefaultTemplateID: String
        let templates: [TemplateOption]
        let calendarAuthorized: Bool
        let isLoggedIn: Bool
        let userEmail: String?
        let userDisplayName: String?
    }

    struct DictionaryEntryDTO: Encodable, Equatable {
        let id: String
        let spoken: String
        let written: String
        let autoLearned: Bool
    }

    struct VaultInfo: Encodable, Equatable {
        let workspacePath: String
        let dictationCount: Int
        let meetingCount: Int
        let memoCount: Int
        let historyRetentionDays: Int
        let mcpEnabled: Bool
        let mcpActive: Bool
    }

    // MARK: - Dispatch

    private struct TextParams: Decodable {
        var text: String?
    }

    private struct EnabledParams: Decodable {
        let enabled: Bool
    }

    private struct IDParams: Decodable {
        var id: String?
    }

    private struct DictionaryAddParams: Decodable {
        var spoken: String?
        var written: String?
    }

    func handleSettingsAndMCP(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        switch method {
        case "clipboard.write":
            guard let text = try BridgeParams.decode(TextParams.self, from: params).text else { return OK(ok: false) }
            NSPasteboard.general.clearContents()
            let wrote = NSPasteboard.general.setString(text, forType: .string)
            return OK(ok: wrote)

        case "mcp.status":
            return mcpStatus(appState: appState)

        case "mcp.setEnabled":
            let enabled = try BridgeParams.decode(EnabledParams.self, from: params, errorDescription: "mcp.setEnabled needs enabled").enabled
            appState.settingsManager.mcpServerEnabled = enabled
            return mcpStatus(appState: appState)

        case "mcp.refresh":
            await appState.mcpManager.refresh()
            return mcpStatus(appState: appState)

        case "mcp.register":
            let id = try BridgeParams.decode(IDParams.self, from: params, errorDescription: "mcp.register needs MCP on and an id").id
            guard appState.settingsManager.mcpServerEnabled, let id else {
                throw BridgeError(errorDescription: "mcp.register needs MCP on and an id")
            }
            await appState.mcpManager.register(clientID: id)
            return Self.makeMCPCheck(await appState.mcpManager.check())

        case "mcp.check":
            if appState.settingsManager.mcpServerEnabled { await appState.mcpManager.refresh() }
            let report = await appState.mcpManager.check()
            return Self.makeMCPCheck(report)

        case "settings.full":
            return fullSettings(appState: appState)

        case "settings.update":
            let patch = (params["patch"] as? [String: Any]) ?? params
            Self.applySettingsPatch(patch, to: appState.settingsManager)
            let needsFullHotkeyReconfigure = patch.keys.contains("hotkeyTrigger")
                || patch.keys.contains("hotkeyMode")
                || patch.keys.contains("hotkeyHoldLockEnabled")
            if needsFullHotkeyReconfigure {
                let settings = appState.settingsManager
                appState.hotkeyManager.reconfigure(
                    triggers: settings.hotkeyTriggers,
                    mode: settings.hotkeyMode,
                    holdToTalkLockEnabled: settings.hotkeyHoldLockEnabled,
                    doubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled
                )
            } else if patch.keys.contains("hotkeyDoubleTapLockEnabled") {
                appState.hotkeyManager.setDoubleTapLockEnabled(appState.settingsManager.hotkeyDoubleTapLockEnabled)
            }
            if patch.keys.contains("microphoneSelection")
                || patch.keys.contains("inputDeviceUID")
                || patch.keys.contains("followSystemMicrophone")
                || patch.keys.contains("meetingUseSelectedMicrophone") {
                appState.didChangeInputSelection()
            }
            return fullSettings(appState: appState)

        case "dictionary.list":
            return dictionaryEntries(appState: appState)

        case "dictionary.add":
            let p = try BridgeParams.decode(DictionaryAddParams.self, from: params)
            let pair = try Self.validatedDictionaryAddPair(
                spoken: p.spoken,
                written: p.written
            )
            appState.dictionaryStore.add(spoken: pair.spoken, written: pair.written)
            return dictionaryEntries(appState: appState)

        case "dictionary.delete":
            let id = (try BridgeParams.decode(IDParams.self, from: params).id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty,
               let word = appState.dictionaryStore.allWords.first(where: {
                   $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
                       || $0.spoken.caseInsensitiveCompare(id) == .orderedSame
               }) {
                appState.dictionaryStore.remove(spoken: word.spoken)
            }
            return dictionaryEntries(appState: appState)

        case "vault.info":
            return await vaultInfo(appState: appState)

        case "vault.reveal":
            let path = AppSupportPaths.resonantRoot().path
            let ok = NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
            return OK(ok: ok)

        default:
            throw BridgeError(errorDescription: "Unknown method \(method)")
        }
    }

    // MARK: - Builders

    static func validatedDictionaryAddPair(spoken: String?, written: String?) throws -> (spoken: String, written: String) {
        let trimmedWritten = (written ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWritten.isEmpty else {
            throw BridgeError(errorDescription: "Enter a word or phrase.")
        }
        let rawSpoken = (spoken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSpoken = rawSpoken.isEmpty ? trimmedWritten.lowercased() : rawSpoken
        guard resolvedSpoken != trimmedWritten else {
            throw BridgeError(errorDescription: "Enter a different “When I say” form when the written form is already lowercase.")
        }
        return (resolvedSpoken, trimmedWritten)
    }

    static func claudeCliCommand(scriptPath: String? = nil) -> String {
        let resolved = scriptPath ?? MCPManager.scriptURL.path
        let pathArg = resolved.contains(" ") ? "\"\(resolved)\"" : resolved
        return "claude mcp add -s user \(MCPManager.serverKey) -- \(pathArg)"
    }

    static func makeMCPStatus(
        enabled: Bool,
        active: Bool,
        scriptPath: String?,
        registeredClients: [String],
        installedClients: [String] = [],
        clients: [ClientInfo] = [],
        health: String = "unknown",
        lastCheck: MCPCheck? = nil,
        configJson: String? = nil,
        codexToml: String? = nil,
        scriptURLPath: String? = nil
    ) -> MCPStatus {
        let resolvedScriptURLPath = scriptURLPath ?? MCPManager.scriptURL.path
        return MCPStatus(
            enabled: enabled,
            active: active,
            scriptPath: scriptPath,
            registeredClients: registeredClients,
            knownClients: MCPManager.MCPClient.allCases.map(\.rawValue),
            installedClients: installedClients,
            clients: clients,
            health: health,
            lastCheck: lastCheck,
            configJson: configJson ?? MCPManager.configSnippet,
            codexToml: codexToml ?? MCPManager.codexConfigSnippet,
            claudeCliCommand: claudeCliCommand(scriptPath: resolvedScriptURLPath)
        )
    }

    func mcpStatus(appState: AppState) -> MCPStatus {
        let manager = appState.mcpManager
        let infos = MCPManager.MCPClient.allCases.map { client in
            ClientInfo(
                id: client.id, name: client.rawValue, bundleIds: client.bundleIds, installed: client.isInstalled,
                auto: client.canAutoRegister,
                configPath: client.configURL.map { ($0.path as NSString).abbreviatingWithTildeInPath },
                manualHint: client.manualHint
            )
        }
        return Self.makeMCPStatus(
            enabled: appState.settingsManager.mcpServerEnabled,
            active: manager.isActive,
            scriptPath: manager.installedScriptPath ?? (manager.isActive ? MCPManager.scriptURL.path : nil),
            registeredClients: manager.registeredClients.map(\.rawValue),
            installedClients: infos.filter(\.installed).map(\.name),
            clients: infos,
            health: manager.health.rawValue,
            lastCheck: manager.lastReport.map { Self.makeMCPCheck($0, now: manager.lastCheckedAt ?? Date()) }
        )
    }

    static func makeMCPCheck(_ report: MCPManager.CheckReport, now: Date = Date()) -> MCPCheck {
        MCPCheck(
            serverOK: report.serverOK,
            toolCount: report.toolCount,
            serverDetail: report.serverDetail,
            clients: report.clients.map { .init(id: $0.client.id, name: $0.client.rawValue, state: $0.state.rawValue, detail: $0.detail) },
            checkedAt: ISO8601DateFormatter().string(from: now)
        )
    }

    static func hotkeyTriggerOptions(current: HotkeyTrigger) -> [TriggerOption] {
        let presets: [HotkeyTrigger] = [
            .fn,
            .rightOption,
            .custom(keyCode: 54),  // Right Command
            .custom(keyCode: 60),  // Right Shift
            .custom(keyCode: 62),  // Right Control
            .custom(keyCode: 58),  // Left Option
            .custom(keyCode: 59),  // Left Control
            .custom(keyCode: 105), // F13
            .custom(keyCode: 107), // F14
            .custom(keyCode: 113), // F15
        ]
        var ordered = presets
        if current.isAllowedAsGlobalTrigger, !ordered.contains(current) {
            ordered.insert(current, at: 0)
        }
        return ordered.map { TriggerOption(id: $0.rawValue, label: $0.displayName) }
    }

    static func makeFullSettings(
        settings: SettingsManager,
        mics: [Mic],
        templates: [TemplateOption],
        calendarAuthorized: Bool,
        isLoggedIn: Bool,
        hasHardwareNotch: Bool = false,
        commandShortcutEnabled: Bool? = nil
    ) -> FullSettings {
        FullSettings(
            showInDock: settings.showInDock,
            launchAtLogin: settings.launchAtLogin,
            betaUpdates: settings.betaTesterEnabled,
            dictationAtBottom: settings.dictationIndicatorAtBottom,
            hasHardwareNotch: hasHardwareNotch,
            hotkeyTrigger: settings.hotkeyTrigger.rawValue,
            hotkeyTriggerLabel: settings.hotkeyTrigger.displayName,
            hotkeyTriggerOptions: hotkeyTriggerOptions(current: settings.hotkeyTrigger),
            hotkeyMode: settings.hotkeyMode.rawValue,
            hotkeyHoldLockEnabled: settings.hotkeyHoldLockEnabled,
            hotkeyDoubleTapLockEnabled: settings.hotkeyDoubleTapLockEnabled,
            commandShortcutEnabled: commandShortcutEnabled ?? settings.isCommandShortcutAvailable,
            liveTranscriptPreviewEnabled: settings.liveTranscriptPreviewEnabled,
            transcriptionLanguage: settings.transcriptionLanguage,
            inputDeviceUID: settings.inputDeviceUID,
            followSystemMicrophone: settings.followSystemMicrophone,
            availableMics: mics,
            memoLiveTranscriptPreviewEnabled: settings.memoLiveTranscriptPreviewEnabled,
            saveAudioEnabled: settings.saveAudioEnabled,
            meetingJoinPromptEnabled: settings.meetingJoinPromptEnabled,
            meetingAutoStartEnabled: settings.meetingAutoStartEnabled,
            meetingAutoStopEnabled: settings.meetingAutoStopEnabled,
            meetingUseCalendarHints: settings.meetingUseCalendarHints,
            meetingUseSelectedMicrophone: settings.meetingUseSelectedMicrophone,
            meetingSaveAudio: settings.meetingSaveAudio,
            meetingDefaultTemplateID: settings.meetingDefaultTemplateID,
            templates: templates,
            calendarAuthorized: calendarAuthorized,
            isLoggedIn: isLoggedIn,
            userEmail: settings.userEmail,
            userDisplayName: settings.userDisplayName
        )
    }

    func fullSettings(appState: AppState) -> FullSettings {
        let mics = appState.audioInputDeviceManager.devices.map { Mic(uid: $0.id, name: $0.name) }
        let templates = appState.meetingTemplateStore.allTemplates.map { TemplateOption(id: $0.id, name: $0.name) }
        let hasHardwareNotch = appState.notchWindowManager?.currentTargetScreenHasHardwareNotch
            ?? NotchWindowManager.targetScreenHasHardwareNotch(pinnedDisplayId: appState.settingsManager.pinnedDisplayId)
        return Self.makeFullSettings(
            settings: appState.settingsManager,
            mics: mics,
            templates: templates,
            calendarAuthorized: appState.calendarHintSource.authorizationStatus == .authorized,
            isLoggedIn: appState.authManager.isLoggedIn,
            hasHardwareNotch: hasHardwareNotch
        )
    }

    static func applySettingsPatch(_ patch: [String: Any], to settings: SettingsManager) {
        if let v = patch["showInDock"] as? Bool { settings.showInDock = v }
        if let v = patch["launchAtLogin"] as? Bool { settings.launchAtLogin = v }
        if let v = patch["betaUpdates"] as? Bool { settings.betaTesterEnabled = v }
        if let v = patch["dictationAtBottom"] as? Bool { settings.dictationIndicatorAtBottom = v }
        if let raw = patch["hotkeyTrigger"] as? String,
           let trigger = HotkeyTrigger(rawValue: raw),
           trigger.isAllowedAsGlobalTrigger {
            settings.hotkeyTrigger = trigger
        }
        if let raw = patch["hotkeyMode"] as? String,
           let mode = HotkeyMode(rawValue: raw) {
            settings.hotkeyMode = mode
        }
        if let v = patch["hotkeyHoldLockEnabled"] as? Bool { settings.hotkeyHoldLockEnabled = v }
        if let v = patch["hotkeyDoubleTapLockEnabled"] as? Bool { settings.hotkeyDoubleTapLockEnabled = v }
        if let v = patch["liveTranscriptPreviewEnabled"] as? Bool { settings.liveTranscriptPreviewEnabled = v }
        if let raw = patch["transcriptionLanguage"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { settings.transcriptionLanguage = trimmed }
        }
        if let selectionRaw = patch["microphoneSelection"] as? String {
            let trimmed = selectionRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            switch trimmed {
            case "automatic":
                settings.microphoneSelection = .automatic
            case "systemDefault":
                settings.microphoneSelection = .systemDefault
            default:
                if !trimmed.isEmpty {
                    settings.microphoneSelection = .device(trimmed)
                }
            }
        } else if patch.keys.contains("inputDeviceUID") {
            if patch["inputDeviceUID"] is NSNull {
                let explicitFollow = patch["followSystemMicrophone"] as? Bool
                settings.microphoneSelection = explicitFollow == false ? .automatic : .systemDefault
            } else if let raw = patch["inputDeviceUID"] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    let explicitFollow = patch["followSystemMicrophone"] as? Bool
                    settings.microphoneSelection = explicitFollow == false ? .automatic : .systemDefault
                } else {
                    settings.microphoneSelection = .device(trimmed)
                }
            }
        } else if let follow = patch["followSystemMicrophone"] as? Bool {
            settings.followSystemMicrophone = follow
        }
        if let v = patch["memoLiveTranscriptPreviewEnabled"] as? Bool { settings.memoLiveTranscriptPreviewEnabled = v }
        if let v = patch["saveAudioEnabled"] as? Bool { settings.saveAudioEnabled = v }
        if let v = patch["meetingJoinPromptEnabled"] as? Bool { settings.meetingJoinPromptEnabled = v }
        if let v = patch["meetingAutoStartEnabled"] as? Bool { settings.meetingAutoStartEnabled = v }
        if let v = patch["meetingAutoStopEnabled"] as? Bool { settings.meetingAutoStopEnabled = v }
        if let v = patch["meetingUseCalendarHints"] as? Bool { settings.meetingUseCalendarHints = v }
        if let v = patch["meetingUseSelectedMicrophone"] as? Bool { settings.meetingUseSelectedMicrophone = v }
        if let v = patch["meetingSaveAudio"] as? Bool { settings.meetingSaveAudio = v }
        if let raw = patch["meetingDefaultTemplateID"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { settings.meetingDefaultTemplateID = trimmed }
        }
        if let days = patch["historyRetentionDays"] as? Int, days > 0 {
            settings.historyRetentionDays = days
        }
    }

    static func makeDictionaryEntries(from words: [DictionaryWord]) -> [DictionaryEntryDTO] {
        words
            .filter { !$0.isSuppressed }
            .map {
                DictionaryEntryDTO(
                    id: $0.id.uuidString,
                    spoken: $0.spoken,
                    written: $0.written,
                    autoLearned: $0.isAutoLearned
                )
            }
    }

    func dictionaryEntries(appState: AppState) -> [DictionaryEntryDTO] {
        Self.makeDictionaryEntries(from: appState.dictionaryStore.allWords)
    }

    static func makeVaultInfo(
        workspacePath: String,
        dictationCount: Int,
        meetingCount: Int,
        memoCount: Int,
        historyRetentionDays: Int,
        mcpEnabled: Bool,
        mcpActive: Bool
    ) -> VaultInfo {
        VaultInfo(
            workspacePath: workspacePath,
            dictationCount: dictationCount,
            meetingCount: meetingCount,
            memoCount: memoCount,
            historyRetentionDays: historyRetentionDays,
            mcpEnabled: mcpEnabled,
            mcpActive: mcpActive
        )
    }

    private func vaultInfo(appState: AppState) async -> VaultInfo {
        let store = appState.dataStore
        async let dictations = store.countInBackground(FetchDescriptor<DictationEntry>())
        async let meetings = store.fetchMappedInBackground(FetchDescriptor<MeetingEntry>()) { $0.activeJSONLPath == nil }
            .lazy.filter { $0 }.count
        async let memos = store.countInBackground(FetchDescriptor<MemoEntry>())
        return Self.makeVaultInfo(
            workspacePath: AppSupportPaths.resonantRoot().path(percentEncoded: false),
            dictationCount: await dictations,
            meetingCount: await meetings,
            memoCount: await memos,
            historyRetentionDays: appState.settingsManager.historyRetentionDays,
            mcpEnabled: appState.settingsManager.mcpServerEnabled,
            mcpActive: appState.mcpManager.isActive
        )
    }
}
