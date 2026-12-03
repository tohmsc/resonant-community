import AppKit
import Foundation

/// Bridge handlers for Privacy excluded ambient-context apps, Archive reveal, and Clear Workspace.
extension WebUIBridge {

    struct ExcludedAppDTO: Encodable, Equatable {
        let bundleId: String
        let name: String
    }

    struct PrivacyExcludedAppsDTO: Encodable, Equatable {
        let excluded: [ExcludedAppDTO]
        let runningApps: [ExcludedAppDTO]
    }

    private struct BundleIDParam: Decodable {
        let bundleId: String
    }

    func handlePrivacy(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "privacy.excludedApps":
            return excludedAppsSnapshot(appState: appState)

        case "privacy.addExcludedApp":
            let raw = try BridgeParams.decode(BundleIDParam.self, from: params, errorDescription: "privacy.addExcludedApp needs bundleId").bundleId
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw BridgeError(errorDescription: "Enter a bundle identifier such as com.example.app.")
            }
            if !appState.settingsManager.ambientExcludedBundleIds.contains(trimmed) {
                appState.settingsManager.ambientExcludedBundleIds.append(trimmed)
            }
            return excludedAppsSnapshot(appState: appState)

        case "privacy.removeExcludedApp":
            let raw = try BridgeParams.decode(BundleIDParam.self, from: params, errorDescription: "privacy.removeExcludedApp needs bundleId").bundleId
            appState.settingsManager.ambientExcludedBundleIds.removeAll { $0 == raw }
            return excludedAppsSnapshot(appState: appState)

        case "vault.revealArchive":
            let archiveURL = AppSupportPaths.resonantRoot().appendingPathComponent("archive", isDirectory: true)
            try? FileManager.default.createDirectory(at: archiveURL, withIntermediateDirectories: true)
            let ok = NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: archiveURL.path)
            return OK(ok: ok)

        case "workspace.clear":
            let cleared = await appState.clearWorkspace()
            push("feed.changed", payload: nil)
            push("meeting.changed", payload: nil)
            guard cleared else {
                throw BridgeError(errorDescription: "Workspace could not be fully cleared. Please try again.")
            }
            return OK(ok: true)

        case "memory.status":
            let snapshot = await appState.memoryStatusSnapshot()
            return MemoryStatusDTO(snapshot: snapshot)

        case "memory.rebuild":
            let snapshot = try await appState.rebuildMemoryIndex()
            return MemoryStatusDTO(snapshot: snapshot)

        case "memory.clearAndPause":
            let snapshot = try await appState.clearAndPauseMemoryIndex()
            return MemoryStatusDTO(snapshot: snapshot)

        case "memory.resume":
            let snapshot = try await appState.resumeMemoryIndex()
            return MemoryStatusDTO(snapshot: snapshot)

        default:
            throw BridgeError(errorDescription: "Unknown privacy method \(method)")
        }
    }

    struct MemoryStatusDTO: Encodable, Equatable {
        struct SourceCountsDTO: Encodable, Equatable {
            let meeting: Int
            let dictation: Int
            let memo: Int
            let total: Int
        }

        struct ClaimCountsDTO: Encodable, Equatable {
            let total: Int
            let open: Int
            let drifting: Int
            let completed: Int
        }

        let state: String
        let workspaceGeneration: UInt64
        let schemaVersion: Int
        let extractorVersion: Int
        let countsBySourceType: SourceCountsDTO
        let chunkCount: Int
        let mentionCount: Int
        let claimCounts: ClaimCountsDTO
        let lastReconciledAt: String?
        let coverageMode: String
        let dismissedCommitmentCount: Int
        let message: String?

        init(snapshot: MemoryStatusSnapshot) {
            let iso = ISO8601DateFormatter()
            self.state = snapshot.state.rawValue
            self.workspaceGeneration = snapshot.workspaceGeneration
            self.schemaVersion = snapshot.schemaVersion
            self.extractorVersion = snapshot.extractorVersion
            self.countsBySourceType = SourceCountsDTO(
                meeting: snapshot.countsBySourceType.meeting,
                dictation: snapshot.countsBySourceType.dictation,
                memo: snapshot.countsBySourceType.memo,
                total: snapshot.countsBySourceType.total
            )
            self.chunkCount = snapshot.chunkCount
            self.mentionCount = snapshot.mentionCount
            self.claimCounts = ClaimCountsDTO(
                total: snapshot.claimCounts.total,
                open: snapshot.claimCounts.open,
                drifting: snapshot.claimCounts.drifting,
                completed: snapshot.claimCounts.completed
            )
            self.lastReconciledAt = snapshot.lastReconciledAt.map { iso.string(from: $0) }
            self.coverageMode = snapshot.coverageMode
            self.dismissedCommitmentCount = snapshot.dismissedCommitmentCount
            self.message = snapshot.message
        }
    }

    private func excludedAppsSnapshot(appState: AppState) -> PrivacyExcludedAppsDTO {
        let excludedIDs = appState.settingsManager.ambientExcludedBundleIds
        let excluded = excludedIDs.map { id in
            ExcludedAppDTO(bundleId: id, name: Self.applicationDisplayName(for: id) ?? id)
        }
        let excludedSet = Set(excludedIDs)
        var seenRunning = Set<String>()
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> ExcludedAppDTO? in
            guard app.activationPolicy == .regular,
                  let bundleId = app.bundleIdentifier,
                  !bundleId.isEmpty,
                  bundleId != Bundle.main.bundleIdentifier,
                  !excludedSet.contains(bundleId),
                  seenRunning.insert(bundleId).inserted else {
                return nil
            }
            return ExcludedAppDTO(bundleId: bundleId, name: app.localizedName ?? bundleId)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        return PrivacyExcludedAppsDTO(excluded: excluded, runningApps: running)
    }

    private static func applicationDisplayName(for bundleId: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
            return nil
        }
        let bundle = Bundle(url: url)
        return (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }
}
