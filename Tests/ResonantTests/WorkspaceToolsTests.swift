import Foundation
import XCTest
@testable import Resonant

@MainActor
final class WorkspaceToolsTests: XCTestCase {
    private var originalIsHIPAAModeEnabled: (() -> Bool)?

    override func setUp() async throws {
        originalIsHIPAAModeEnabled = WorkspaceTools.isHIPAAModeEnabled
        WorkspaceTools.isHIPAAModeEnabled = { false }
    }

    override func tearDown() async throws {
        if let originalIsHIPAAModeEnabled {
            WorkspaceTools.isHIPAAModeEnabled = originalIsHIPAAModeEnabled
        }
        originalIsHIPAAModeEnabled = nil
    }
    func testWorkspaceDateParserParsesStableDateFormats() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parser = WorkspaceDateParser(now: date("2026-05-02T12:34:56Z"), calendar: calendar)

        XCTAssertEqual(parser.parse("2026-03-25"), date("2026-03-25T00:00:00Z"))
        XCTAssertEqual(parser.parse("2026-03-25 14:30"), date("2026-03-25T14:30:00Z"))
        XCTAssertEqual(parser.parse("2026-03-25T14:30:00Z"), date("2026-03-25T14:30:00Z"))
        XCTAssertEqual(parser.parse("2026-03-25T14:30:00.123Z"), date("2026-03-25T14:30:00.123Z"))
    }

    func testWorkspaceDateParserParsesRelativeDatesFromInjectedNow() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = date("2026-05-02T12:34:56Z")
        let parser = WorkspaceDateParser(now: now, calendar: calendar)

        XCTAssertEqual(parser.parse("today"), date("2026-05-02T00:00:00Z"))
        XCTAssertEqual(parser.parse("yesterday"), date("2026-05-01T00:00:00Z"))
        XCTAssertEqual(parser.parse("now"), now)
        XCTAssertEqual(parser.parse("3d"), date("2026-04-29T12:34:56Z"))
        XCTAssertEqual(parser.parse("2w"), date("2026-04-18T12:34:56Z"))
        XCTAssertNil(parser.parse("0d"))
    }

    func testMCPToolsAreBackedByWorkspaceToolsRegistry() {
        XCTAssertEqual(MCPTools.allTools.map(\.name), WorkspaceTools.allTools.map(\.name))

        for (mcpTool, workspaceTool) in zip(MCPTools.allTools, WorkspaceTools.allTools) {
            XCTAssertEqual(mcpTool.name, workspaceTool.name)
            XCTAssertEqual(mcpTool.description, workspaceTool.description)
            XCTAssertEqual(mcpTool.inputSchema, workspaceTool.inputSchema)
        }
    }

    func testWorkspaceToolRegistryExposesExpectedStableNames() {
        XCTAssertEqual(
            WorkspaceTools.allTools.map(\.name),
            [
                "search",
                "recent_activity",
                "get_meeting",
                "save_meeting_refinement",
                "get_journal",
                "list_meetings",
                "list_dictations",
                "get_dictation",
                "list_memos",
                "get_memo",
                "ambient_timeline",
                "ambient_app_usage",
                "ambient_search",
                "list_apps",
                "list_journals",
                "get_ambient_snapshot",
                "get_personalization_memory",
                "memory_search",
                "list_commitments",
                "memory_status",
                "get_person_brief",
                "get_topic_context",
                "type_text",
                "open_url",
                "open_app",
                "notify_user",
                "record_notification_hint",
                "run_command",
                "dispatch_capabilities",
                "dispatch_test_run",
                "dispatch_trial_next",
                "dispatch_trial_outcome",
                "dispatch_trials",
                "dispatch_traces",
                "dispatch_log",
                "dispatch_bindings",
                "dispatch_replay_fixtures"
            ]
        )
        XCTAssertFalse(WorkspaceTools.writeToolNames.contains("get_personalization_memory"))
    }

    @MainActor
    func testDispatchCapabilitiesToolExposesLocalCapabilityMatrix() async {
        let result = await WorkspaceTools.handle(
            tool: "dispatch_capabilities",
            arguments: ["app": .string("linear")],
            dataStore: DataStore()
        )

        XCTAssertFalse(result.isError)
        let object = result.payload.objectValue ?? [:]
        XCTAssertEqual(object["count"], JSONValue.int(1))
        let entry = object["entries"]?.arrayValue?.first?.objectValue ?? [:]
        XCTAssertEqual(entry["app"], JSONValue.string("linear"))
        XCTAssertEqual(entry["operation"], JSONValue.string("create_ticket"))
        XCTAssertEqual(entry["local_capability"], JSONValue.string("degraded"))
        XCTAssertEqual(entry["requires_api"], JSONValue.bool(true))
        XCTAssertEqual(entry["fallback"], JSONValue.string("clipboard ticket draft"))
    }

    @MainActor
    func testSaveMeetingRefinementRejectsInvalidOrMissingArguments() async {
        let missingID = await WorkspaceTools.handle(
            tool: "save_meeting_refinement",
            arguments: ["refined_transcript": .string("**You** (00:00:01)\nHello")],
            dataStore: DataStore()
        )
        XCTAssertTrue(missingID.isError)

        let missingTranscript = await WorkspaceTools.handle(
            tool: "save_meeting_refinement",
            arguments: ["id": .string(UUID().uuidString)],
            dataStore: DataStore()
        )
        XCTAssertTrue(missingTranscript.isError)
    }

    @MainActor
    func testGetPersonalizationMemoryReturnsAgentShapedOutputAndHonorsFiltersAndSuppression() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceToolsTests-\(UUID().uuidString).store")
        defer {
            for url in DataStore.storeFamilyURLs(for: storeURL) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        var saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.customTerm.rawValue,
            value: "Resonant",
            normalizedValue: "resonant",
            aliasesJSON: #"["Resonance"]"#,
            spokenFormsJSON: #"["resonant"]"#,
            appScope: nil,
            siteScope: nil,
            surfaceKind: nil,
            projectScope: nil,
            confidence: 0.92,
            positiveCount: 4,
            negativeCount: 0,
            source: EvidenceSource.correctionMemory.rawValue,
            isUserPinned: true,
            isSuppressed: false
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.personName.rawValue,
            value: "DeployBot",
            normalizedValue: "deploybot",
            appScope: "com.tinyspeck.slackmacgap",
            surfaceKind: SurfaceKind.chat.rawValue,
            confidence: 0.85,
            positiveCount: 2,
            source: EvidenceSource.correctionMemory.rawValue
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.customTerm.rawValue,
            value: "BoardDeck",
            normalizedValue: "boarddeck",
            appScope: "com.apple.mail",
            surfaceKind: SurfaceKind.email.rawValue,
            confidence: 0.85,
            positiveCount: 2,
            source: EvidenceSource.correctionMemory.rawValue
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.personName.rawValue,
            value: "WrongSpelling",
            normalizedValue: "wrongspelling",
            confidence: 0.8,
            positiveCount: 2,
            source: EvidenceSource.correctionMemory.rawValue,
            isSuppressed: true
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.customTerm.rawValue,
            value: "TooEarly",
            normalizedValue: "tooearly",
            confidence: 0.4,
            positiveCount: 1,
            source: EvidenceSource.correctionMemory.rawValue
        ))
        XCTAssertTrue(saved)

        saved = await dataStore.save(LearnedStyleProfile(
            scopeKey: "chat|com.tinyspeck.slackmacgap||",
            surfaceKind: SurfaceKind.chat.rawValue,
            appScope: "com.tinyspeck.slackmacgap",
            directLowercaseOpeningCount: 4,
            authoredHabitSampleCount: 4,
            authoredShortMessageCount: 4
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedStyleProfile(
            scopeKey: "email|com.apple.mail||",
            surfaceKind: SurfaceKind.email.rawValue,
            appScope: "com.apple.mail",
            directSentenceCaseOpeningCount: 4
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedStyleProfile(
            scopeKey: "docs|||",
            surfaceKind: SurfaceKind.docs.rawValue,
            authoredHabitSampleCount: 1
        ))
        XCTAssertTrue(saved)

        saved = await dataStore.save(LearnedFormatPreference(
            categoryRaw: FormatCorrectionCategory.emailCasing.rawValue,
            scopeKey: "global",
            preferredValue: "lowercase",
            positiveCount: 3,
            confidence: 0.88
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedFormatPreference(
            categoryRaw: FormatCorrectionCategory.phoneStyle.rawValue,
            scopeKey: "global",
            preferredValue: "dashes",
            positiveCount: 3,
            confidence: 0.88,
            isSuppressed: true
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(DictationCorrectionEvent(
            pastedTextPreview: "SECRET_RAW_PASTE",
            editedTextPreview: "SECRET_RAW_EDIT",
            hadCorrection: true
        ))
        XCTAssertTrue(saved)

        let defaultResult = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: nil,
            dataStore: dataStore
        )
        XCTAssertFalse(defaultResult.isError)
        let defaultObj = try XCTUnwrap(defaultResult.payload.objectValue)
        let defaultTerms = try XCTUnwrap(defaultObj["terms"]?.arrayValue)
        let termValues = Set(defaultTerms.compactMap { $0.objectValue?["value"]?.stringValue })
        XCTAssertEqual(termValues, ["Resonant", "DeployBot", "BoardDeck"])

        for termJSON in defaultTerms {
            let obj = try XCTUnwrap(termJSON.objectValue)
            XCTAssertEqual(
                Set(obj.keys),
                ["value", "type", "aliases", "spoken_forms", "app_scope", "site_scope", "surface_kind", "pinned"]
            )
            XCTAssertNil(obj["suppressed"])
            XCTAssertNil(obj["confidence"])
            XCTAssertNil(obj["positive_count"])
            XCTAssertNil(obj["negative_count"])
        }

        let resonantTerm = try XCTUnwrap(defaultTerms.first { $0.objectValue?["value"] == .string("Resonant") }?.objectValue)
        XCTAssertEqual(resonantTerm["type"], .string("customTerm"))
        XCTAssertEqual(resonantTerm["aliases"], .array([.string("Resonance")]))
        XCTAssertEqual(resonantTerm["spoken_forms"], .array([.string("resonant")]))
        XCTAssertEqual(resonantTerm["app_scope"], .null)
        XCTAssertEqual(resonantTerm["site_scope"], .null)
        XCTAssertEqual(resonantTerm["surface_kind"], .null)
        XCTAssertEqual(resonantTerm["pinned"], .bool(true))

        let defaultHabits = try XCTUnwrap(defaultObj["writing_habits"]?.arrayValue)
        XCTAssertEqual(defaultHabits.count, 2)
        let slackHabit = try XCTUnwrap(defaultHabits.first { $0.objectValue?["surface_kind"] == .string("chat") }?.objectValue)
        XCTAssertEqual(slackHabit["app_scope"], .string("com.tinyspeck.slackmacgap"))
        XCTAssertTrue(slackHabit["hint"]?.stringValue?.contains("lowercase opening") == true)

        let defaultRules = try XCTUnwrap(defaultObj["formatting_rules"]?.arrayValue)
        XCTAssertEqual(defaultRules.count, 1)
        let activeRule = try XCTUnwrap(defaultRules.first?.objectValue)
        XCTAssertEqual(Set(activeRule.keys), ["category", "preferred_value", "scope"])
        XCTAssertEqual(activeRule["category"], .string("emailCasing"))
        XCTAssertEqual(activeRule["preferred_value"], .string("lowercase"))
        XCTAssertEqual(activeRule["scope"], .string("global"))

        let encodedPayload = String(data: try JSONEncoder().encode(defaultResult.payload), encoding: .utf8) ?? ""
        XCTAssertFalse(encodedPayload.contains("SECRET_RAW_PASTE"))
        XCTAssertFalse(encodedPayload.contains("SECRET_RAW_EDIT"))
        XCTAssertFalse(encodedPayload.contains("confidence"))
        XCTAssertFalse(encodedPayload.contains("positiveCount"))
        XCTAssertFalse(encodedPayload.contains("positive_count"))

        let withSuppressed = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: ["include_suppressed": .bool(true)],
            dataStore: dataStore
        )
        XCTAssertFalse(withSuppressed.isError)
        let suppressedObj = try XCTUnwrap(withSuppressed.payload.objectValue)
        let allTerms = try XCTUnwrap(suppressedObj["terms"]?.arrayValue)
        let wrongTerm = try XCTUnwrap(allTerms.first { $0.objectValue?["value"] == .string("WrongSpelling") }?.objectValue)
        XCTAssertEqual(wrongTerm["suppressed"], .bool(true))
        let resonantWithFlag = try XCTUnwrap(allTerms.first { $0.objectValue?["value"] == .string("Resonant") }?.objectValue)
        XCTAssertEqual(resonantWithFlag["suppressed"], .bool(false))
        let allRules = try XCTUnwrap(suppressedObj["formatting_rules"]?.arrayValue)
        XCTAssertEqual(allRules.count, 2)
        let suppressedRule = try XCTUnwrap(allRules.first { $0.objectValue?["category"] == .string("phoneStyle") }?.objectValue)
        XCTAssertEqual(suppressedRule["suppressed"], .bool(true))

        let filtered = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: [
                "app": .string("com.tinyspeck.slackmacgap"),
                "surface": .string("chat")
            ],
            dataStore: dataStore
        )
        XCTAssertFalse(filtered.isError)
        let filteredObj = try XCTUnwrap(filtered.payload.objectValue)
        let filteredTermValues = Set((filteredObj["terms"]?.arrayValue ?? []).compactMap { $0.objectValue?["value"]?.stringValue })
        XCTAssertEqual(filteredTermValues, ["Resonant", "DeployBot"])
        let filteredHabits = try XCTUnwrap(filteredObj["writing_habits"]?.arrayValue)
        XCTAssertEqual(filteredHabits.count, 1)
        XCTAssertEqual(filteredHabits.first?.objectValue?["surface_kind"], .string("chat"))

        let invalidSurface = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: ["surface": .string("not_a_surface")],
            dataStore: dataStore
        )
        XCTAssertTrue(invalidSurface.isError)
    }

    @MainActor
    func testGetPersonalizationMemoryIsBlockedInHIPAAMode() async throws {
        WorkspaceTools.isHIPAAModeEnabled = { true }

        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceToolsTests-hipaa-\(UUID().uuidString).store")
        defer {
            for url in DataStore.storeFamilyURLs(for: storeURL) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        let saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.personName.rawValue,
            value: "Ada Lovelace",
            normalizedValue: "ada lovelace",
            confidence: 0.9,
            positiveCount: 2,
            source: EvidenceSource.correctionMemory.rawValue
        ))
        XCTAssertTrue(saved)

        let result = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: nil,
            dataStore: dataStore
        )
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.errorMessage?.localizedCaseInsensitiveContains("HIPAA") == true)

        let mcpResult = await MCPTools.handle(
            tool: "get_personalization_memory",
            arguments: nil,
            dataStore: dataStore
        )
        XCTAssertEqual(mcpResult.isError, true)
    }

    @MainActor
    func testGetPersonalizationMemoryReconcilesDuplicatesAndDropsRetiredPunctuation() async throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceToolsTests-reconcile-\(UUID().uuidString).store")
        defer {
            for url in DataStore.storeFamilyURLs(for: storeURL) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let dataStore = DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        XCTAssertTrue(dataStore.isReady)

        var saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.personName.rawValue,
            value: "Duplicate Person",
            normalizedValue: "duplicate person",
            appScope: "com.tinyspeck.slackmacgap",
            surfaceKind: SurfaceKind.chat.rawValue,
            confidence: 0.92,
            positiveCount: 4,
            source: EvidenceSource.correctionMemory.rawValue,
            isSuppressed: true
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.personName.rawValue,
            value: "Duplicate Person",
            normalizedValue: "duplicate person",
            appScope: "com.tinyspeck.slackmacgap",
            surfaceKind: SurfaceKind.chat.rawValue,
            confidence: 0.80,
            positiveCount: 3,
            source: EvidenceSource.correctionMemory.rawValue,
            isSuppressed: false
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedContextEntity(
            type: ContextEntityType.customTerm.rawValue,
            value: "KeptTerm",
            normalizedValue: "keptterm",
            confidence: 0.88,
            positiveCount: 3,
            source: EvidenceSource.correctionMemory.rawValue
        ))
        XCTAssertTrue(saved)

        saved = await dataStore.save(LearnedFormatPreference(
            categoryRaw: FormatCorrectionCategory.punctuation.rawValue,
            scopeKey: "global",
            preferredValue: "omit",
            positiveCount: 4,
            confidence: 0.92
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedFormatPreference(
            categoryRaw: FormatCorrectionCategory.wordCasing.rawValue,
            scopeKey: "global",
            preferredValue: "Resonant",
            positiveCount: 4,
            confidence: 0.95,
            isSuppressed: true
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedFormatPreference(
            categoryRaw: FormatCorrectionCategory.wordCasing.rawValue,
            scopeKey: "global",
            preferredValue: "Resonant",
            positiveCount: 3,
            confidence: 0.78,
            isSuppressed: false
        ))
        XCTAssertTrue(saved)
        saved = await dataStore.save(LearnedFormatPreference(
            categoryRaw: FormatCorrectionCategory.emailCasing.rawValue,
            scopeKey: "global",
            preferredValue: "lowercase",
            positiveCount: 3,
            confidence: 0.86
        ))
        XCTAssertTrue(saved)

        let defaultResult = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: nil,
            dataStore: dataStore
        )
        XCTAssertFalse(defaultResult.isError)
        let defaultObj = try XCTUnwrap(defaultResult.payload.objectValue)
        let defaultTerms = try XCTUnwrap(defaultObj["terms"]?.arrayValue)
        XCTAssertEqual(
            defaultTerms.compactMap { $0.objectValue?["value"]?.stringValue },
            ["KeptTerm"]
        )
        let defaultRules = try XCTUnwrap(defaultObj["formatting_rules"]?.arrayValue)
        XCTAssertEqual(defaultRules.count, 1)
        XCTAssertEqual(defaultRules.first?.objectValue?["category"], .string("emailCasing"))

        let withSuppressed = await WorkspaceTools.handle(
            tool: "get_personalization_memory",
            arguments: ["include_suppressed": .bool(true)],
            dataStore: dataStore
        )
        XCTAssertFalse(withSuppressed.isError)
        let suppressedObj = try XCTUnwrap(withSuppressed.payload.objectValue)
        let allTerms = try XCTUnwrap(suppressedObj["terms"]?.arrayValue)
        XCTAssertEqual(allTerms.count, 2)
        let duplicateTerms = allTerms.filter { $0.objectValue?["value"] == .string("Duplicate Person") }
        XCTAssertEqual(duplicateTerms.count, 1)
        XCTAssertEqual(duplicateTerms.first?.objectValue?["suppressed"], .bool(true))

        let allRules = try XCTUnwrap(suppressedObj["formatting_rules"]?.arrayValue)
        XCTAssertEqual(allRules.count, 2)
        let ruleCategories = Set(allRules.compactMap { $0.objectValue?["category"]?.stringValue })
        XCTAssertEqual(ruleCategories, ["emailCasing", "wordCasing"])
        let wordCasingRule = try XCTUnwrap(
            allRules.first { $0.objectValue?["category"] == .string("wordCasing") }?.objectValue
        )
        XCTAssertEqual(wordCasingRule["suppressed"], .bool(true))
    }

    @MainActor
    func testGetPersonalizationMemoryIsExcludedFromCloudChatTools() {
        XCTAssertTrue(AnthropicWorkspaceChatClient.excludedChatToolNames.contains("get_personalization_memory"))
        let exposedNames = Set(AnthropicWorkspaceChatClient.toolDefinitions.compactMap { $0["name"] as? String })
        XCTAssertFalse(exposedNames.contains("get_personalization_memory"))
        XCTAssertTrue(exposedNames.contains("search"))
    }

    private func date(_ string: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)!
    }
}
