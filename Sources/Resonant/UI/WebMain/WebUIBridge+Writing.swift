import Foundation

/// Bridge handlers for Smart Links CRUD and Personalization memory/controls.
extension WebUIBridge {

    struct SmartLinkDTO: Encodable, Equatable {
        let id: String
        let trigger: String
        let url: String
        let label: String
        let isEnabled: Bool
    }

    struct PersonalizationEntityDTO: Encodable, Equatable {
        let id: String
        let value: String
        let type: String
        let scope: String
        let confidence: Double
        let positiveCount: Int
        let negativeCount: Int
        let isUserPinned: Bool
        let isSuppressed: Bool
        let eligibility: String
    }

    struct PersonalizationFormatPreferenceDTO: Encodable, Equatable {
        let id: String
        let category: String
        let scope: String
        let preferredValue: String
        let confidence: Double
        let positiveCount: Int
        let negativeCount: Int
        let isSuppressed: Bool
        let eligibility: String
    }

    struct PersonalizationStyleDTO: Encodable, Equatable {
        let id: String
        let scope: String
        let evidenceCount: Int
        let summary: String
    }

    struct PersonalizationStatusDTO: Encodable, Equatable {
        let disclosureLocalMemory: String
        let disclosureCloudExamples: String
        let disclosureDeviceConsent: String
        let disclosureHipaaDisabled: String
        let debugDiagnosticsAvailable: Bool
        let hipaaMode: Bool
        let cloudExamplesEnabled: Bool
        let effectiveCloudExamplesEnabled: Bool
        let eligibleTermsCount: Int
        let eligibleHabitsCount: Int
        let eligibleFormattingCount: Int
        let correctionEventsCount: Int
        let outcomeStatusText: String
        let outcomesCoverageText: String
        let outcomesNoEditText: String
        let entities: [PersonalizationEntityDTO]
        let formatPreferences: [PersonalizationFormatPreferenceDTO]
        let styles: [PersonalizationStyleDTO]
    }

    private struct SmartLinkAddParams: Decodable {
        let trigger: String
        let url: String
        var label: String?
        var isEnabled: Bool?
    }

    private struct SmartLinkUpdateParams: Decodable {
        let id: String
        var trigger: String?
        var url: String?
        var label: String?
        var isEnabled: Bool?
    }

    private struct IDOnlyParams: Decodable {
        let id: String
    }

    private struct CloudExamplesParams: Decodable {
        let enabled: Bool
    }

    private struct ToggleEntityParams: Decodable {
        let id: String
        let action: String
        var isSuppressed: Bool? = nil
    }

    private struct TogglePreferenceParams: Decodable {
        let id: String
        let isSuppressed: Bool
    }

    func handleWritingAndPersonalization(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()

        switch method {
        case "smartLinks.list":
            return Self.makeSmartLinkDTOs(appState.smartLinkStore.links)

        case "smartLinks.add":
            let p = try BridgeParams.decode(SmartLinkAddParams.self, from: params, errorDescription: "smartLinks.add needs trigger and url")
            let trigger = p.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = p.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trigger.isEmpty, !url.isEmpty else {
                throw BridgeError(errorDescription: "Enter both a spoken phrase and a URL.")
            }
            let label = p.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            appState.smartLinkStore.add(
                trigger: trigger,
                url: url,
                label: (label?.isEmpty == false) ? label : nil,
                isEnabled: p.isEnabled ?? true
            )
            return Self.makeSmartLinkDTOs(appState.smartLinkStore.links)

        case "smartLinks.update":
            let p = try BridgeParams.decode(SmartLinkUpdateParams.self, from: params, errorDescription: "smartLinks.update needs id")
            guard let id = UUID(uuidString: p.id),
                  var link = appState.smartLinkStore.links.first(where: { $0.id == id }) else {
                throw BridgeError(errorDescription: "Smart link not found.")
            }
            if let trigger = p.trigger?.trimmingCharacters(in: .whitespacesAndNewlines), !trigger.isEmpty {
                link.trigger = trigger
            }
            if let url = p.url?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty {
                link.url = url
            }
            if let label = p.label?.trimmingCharacters(in: .whitespacesAndNewlines) {
                link.label = label.isEmpty ? nil : label
            }
            if let isEnabled = p.isEnabled {
                link.isEnabled = isEnabled
            }
            appState.smartLinkStore.update(link)
            return Self.makeSmartLinkDTOs(appState.smartLinkStore.links)

        case "smartLinks.delete":
            let rawID = try BridgeParams.decode(IDOnlyParams.self, from: params, errorDescription: "smartLinks.delete needs id").id
            guard let id = UUID(uuidString: rawID) else {
                throw BridgeError(errorDescription: "Invalid smart link id")
            }
            appState.smartLinkStore.remove(id: id)
            return Self.makeSmartLinkDTOs(appState.smartLinkStore.links)

        case "personalization.status":
            return await personalizationStatus(appState: appState)

        case "personalization.setCloudExamples":
            let enabled = try BridgeParams.decode(CloudExamplesParams.self, from: params, errorDescription: "personalization.setCloudExamples needs enabled").enabled
            appState.settingsManager.cloudPersonalizationExamplesEnabled = enabled
            return await personalizationStatus(appState: appState)

        case "personalization.toggleEntity":
            let p = try BridgeParams.decode(ToggleEntityParams.self, from: params, errorDescription: "personalization.toggleEntity needs id and action")
            guard let uuid = UUID(uuidString: p.id) else {
                throw BridgeError(errorDescription: "Invalid entity id")
            }
            let snap = await appState.personalizationMemoryStore.controlsSnapshot()
            guard let entity = snap.entities.first(where: { $0.id == uuid }) else {
                throw BridgeError(errorDescription: "Learned term not found.")
            }
            switch p.action {
            case "pin":
                await appState.personalizationMemoryStore.setEntityPinned(id: uuid, isPinned: !entity.isUserPinned)
            case "suppress":
                let nextSuppressed = p.isSuppressed ?? !entity.isSuppressed
                await appState.personalizationMemoryStore.setEntitySuppressed(id: uuid, isSuppressed: nextSuppressed)
            default:
                throw BridgeError(errorDescription: "Unknown entity action \(p.action)")
            }
            return await personalizationStatus(appState: appState)

        case "personalization.togglePreference":
            let p = try BridgeParams.decode(TogglePreferenceParams.self, from: params, errorDescription: "personalization.togglePreference needs id and isSuppressed")
            guard let uuid = UUID(uuidString: p.id) else {
                throw BridgeError(errorDescription: "Invalid preference id")
            }
            await appState.personalizationMemoryStore.setFormatPreferenceSuppressed(id: uuid, isSuppressed: p.isSuppressed)
            return await personalizationStatus(appState: appState)

        case "personalization.reset":
            await appState.personalizationMemoryStore.clearPersonalizationMemory()
            return await personalizationStatus(appState: appState)

        default:
            throw BridgeError(errorDescription: "Unknown writing method \(method)")
        }
    }

    private static func makeSmartLinkDTOs(_ links: [SmartLink]) -> [SmartLinkDTO] {
        links.map { link in
            SmartLinkDTO(
                id: link.id.uuidString,
                trigger: link.trigger,
                url: link.url,
                label: link.label ?? link.trigger,
                isEnabled: link.isEnabled
            )
        }
    }

    private func personalizationStatus(appState: AppState) async -> PersonalizationStatusDTO {
        let snap = await appState.personalizationMemoryStore.controlsSnapshot()
        let setupState = appState.personalizationOutcomeSetupCoordinator.state
        let summary = snap.evaluation.outcomes.summary
        let coverageText = summary.map { PersonalizationOutcomePresentation.rate($0.global.coverage) } ?? "—"
        let noEditText = summary.map { PersonalizationOutcomePresentation.rate($0.global.observedNoEditRate) } ?? "—"

        let outcomeText: String
        if let summary, summary.global.attemptCount > 0 {
            outcomeText = "\(summary.global.attemptCount) tracked deliveries"
        } else if setupState == .available {
            outcomeText = PersonalizationSettingsCopy.outcomesEmpty
        } else {
            outcomeText = PersonalizationSettingsCopy.outcomesUnavailable(for: setupState)
        }

        return PersonalizationStatusDTO(
            disclosureLocalMemory: PersonalizationDisclosureCopy.localMemory,
            disclosureCloudExamples: PersonalizationDisclosureCopy.cloudExamples,
            disclosureDeviceConsent: PersonalizationDisclosureCopy.deviceLocalConsent,
            disclosureHipaaDisabled: PersonalizationDisclosureCopy.hipaaDisabled,
            debugDiagnosticsAvailable: SettingsTab.personalization.isAvailable,
            hipaaMode: appState.settingsManager.hipaaMode,
            cloudExamplesEnabled: appState.settingsManager.cloudPersonalizationExamplesEnabled,
            effectiveCloudExamplesEnabled: appState.settingsManager.effectiveCloudPersonalizationExamplesEnabled,
            eligibleTermsCount: snap.entityConsumers.eligible,
            eligibleHabitsCount: snap.styleConsumers.eligibleWritingHabits,
            eligibleFormattingCount: snap.formatConsumers.formatterEligible,
            correctionEventsCount: snap.evaluation.correctionLogEventCount,
            outcomeStatusText: outcomeText,
            outcomesCoverageText: coverageText,
            outcomesNoEditText: noEditText,
            entities: snap.entities.map {
                PersonalizationEntityDTO(
                    id: $0.id.uuidString,
                    value: $0.value,
                    type: $0.type,
                    scope: $0.scope,
                    confidence: $0.confidence,
                    positiveCount: $0.positiveCount,
                    negativeCount: $0.negativeCount,
                    isUserPinned: $0.isUserPinned,
                    isSuppressed: $0.isSuppressed,
                    eligibility: $0.eligibility.rawValue
                )
            },
            formatPreferences: snap.formatPreferences.map {
                PersonalizationFormatPreferenceDTO(
                    id: $0.id.uuidString,
                    category: $0.category,
                    scope: $0.scope,
                    preferredValue: $0.preferredValue,
                    confidence: $0.confidence,
                    positiveCount: $0.positiveCount,
                    negativeCount: $0.negativeCount,
                    isSuppressed: $0.isSuppressed,
                    eligibility: $0.eligibility.rawValue
                )
            },
            styles: snap.styles.map {
                PersonalizationStyleDTO(
                    id: $0.id.uuidString,
                    scope: $0.scope,
                    evidenceCount: $0.evidenceCount,
                    summary: $0.summary
                )
            }
        )
    }
}
