import Foundation
import SQLite3
import XCTest
@testable import Resonant

@MainActor
final class LibraryAndMeetingDetailPerfTests: XCTestCase {

    // MARK: - Fixture Builders

    private static func makeLargeWorkspaceFixture() throws -> (
        snapshot: WebUIBridge.HomeSnapshot,
        folders: [MeetingFolder],
        tags: TagStore,
        orgStore: OrganizationStore,
        sidebarOrder: SidebarOrderSnapshot
    ) {
        let folders: [MeetingFolder] = (0..<20).map { idx in
            MeetingFolder(
                id: "folder-\(idx)",
                name: idx == 0 ? "Customers" : "Project \(idx)",
                isBuiltIn: false,
                origin: idx == 0 ? "template:customers" : nil
            )
        }
        let orgStore = OrganizationStore(fileURL: nil)
        for idx in 0..<15 {
            let kind: OrganizationStore.FilingRule.Kind
            let value: String
            switch idx % 4 {
            case 0:
                kind = .company
                value = "co_dom_acme\(idx).com"
            case 1:
                kind = .person
                value = "lead\(idx)@acme\(idx).com"
            case 2:
                kind = .series
                value = "series-\(idx)"
            default:
                kind = .titleContains
                value = "roadmap \(idx)"
            }
            _ = try orgStore.addRule(folderId: "folder-\(idx)", kind: kind, value: value)
        }

        let tags = TagStore(fileURL: nil)
        var items: [WebUIBridge.Item] = []
        items.reserveCapacity(3_000)

        // 1,000 meetings: 600 filed across 20 folders, 400 unfiled
        for m in 0..<1_000 {
            let companyIdx = m % 40
            let domain = "acme\(companyIdx).com"
            let people: [MeetingPerson] = [
                MeetingPerson(name: "Me", email: "me@resonant.com"),
                MeetingPerson(name: "Lead \(companyIdx)", email: "lead\(companyIdx)@\(domain)"),
                MeetingPerson(name: "Member \(m % 120)", email: "member\(m % 120)@\(domain)"),
                MeetingPerson(name: "Partner \((m * 7) % 80)", email: "partner\((m * 7) % 80)@partner\((m * 3) % 25).io"),
            ]
            let isFiled = m < 600
            let folderIDs = isFiled ? ["folder-\(m % 20)"] : []
            let day = (m % 28) + 1
            let hour = m % 24
            let minute = m % 60
            let dateStr = String(format: "2026-11-%02dT%02d:%02d:00Z", day, hour, minute)
            let title = m % 9 == 0
                ? "Customer onboarding & roadmap \(m % 15) sync #\(m)"
                : "Weekly sync #\(m)"
            items.append(WebUIBridge.Item(
                id: "m-\(m)",
                kind: "meeting",
                title: title,
                text: "Summary \(m)",
                date: dateStr,
                appName: "Zoom",
                bundleId: "us.zoom.xos",
                url: nil,
                durationSeconds: 1_800,
                wordCount: 450,
                people: people,
                folderIds: folderIDs,
                calendarEventID: m % 5 == 0 ? "series-\(m % 15)" : nil
            ))
            if m % 10 == 0 {
                tags.setTags(["q4", "client-\(companyIdx % 5)"], for: "m-\(m)")
            }
        }

        // 2,000 non-meeting feed items (dictations, commands, memos)
        for d in 0..<2_000 {
            let kind = d % 5 == 0 ? "memo" : (d % 4 == 0 ? "command" : "dictation")
            let day = (d % 28) + 1
            let dateStr = String(format: "2026-11-%02dT10:00:00Z", day)
            items.append(WebUIBridge.Item(
                id: "\(kind)-\(d)",
                kind: kind,
                title: "\(kind) \(d)",
                text: "Dictated content \(d)",
                date: dateStr,
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                url: nil,
                durationSeconds: 12,
                wordCount: 25
            ))
        }

        let hiddenPeople = (0..<25).map { "member\($0)@acme\($0 % 40).com" }
        let hiddenCompanies = (0..<10).map { "co_dom_acme\($0).com" }
        let sidebarOrder = SidebarOrderSnapshot(
            sort: .default,
            customOrder: .empty,
            hidden: .init(companies: hiddenCompanies, people: hiddenPeople)
        )

        let snapshot = WebUIBridge.HomeSnapshot(
            firstName: "Thomas",
            wordsToday: 1_200,
            counts: .init(dictation: 1_200, meeting: 1_000, memo: 400, command: 400),
            items: items,
            isRecording: false,
            recordingStartedAt: nil
        )
        return (snapshot, folders, tags, orgStore, sidebarOrder)
    }

    private static func makeUnitEmbedding(seed: Int, dim: Int = 256) -> [Float] {
        var raw = [Float](repeating: 0, count: dim)
        for i in 0..<dim {
            raw[i] = sinf(Float((seed + 1) * (i + 3)) * 0.37)
        }
        return MeetingVoiceprintVault.l2Normalize(raw) ?? raw
    }

    private static func makeVoiceprintFixture(tempDir: URL) throws -> (
        vault: MeetingVoiceprintVault,
        meetingID: UUID,
        speakerAliases: [String: String],
        attendeeNames: [String],
        attendeeEmails: [String],
        clusters: [MeetingVoiceprintVault.MeetingClusterEmbedding]
    ) {
        let vault = MeetingVoiceprintVault(rootURL: tempDir)
        let meetingID = UUID()
        for i in 0..<60 {
            _ = try vault.enrollOrUpdate(
                displayName: "Speaker \(i)",
                email: "speaker\(i)@company\(i % 10).com",
                embedding: makeUnitEmbedding(seed: i),
                speechSeconds: 18,
                sourceMeetingID: i < 6 ? meetingID : UUID()
            )
        }

        var aliases: [String: String] = [:]
        var names: [String] = []
        var emails: [String] = []
        var clusters: [MeetingVoiceprintVault.MeetingClusterEmbedding] = []
        for i in 0..<12 {
            let key = "participant:S\(i + 1)"
            if i < 6 {
                aliases[key] = "Speaker \(i)"
            }
            names.append("Speaker \(i)")
            emails.append("speaker\(i)@company\(i % 10).com")
            clusters.append(MeetingVoiceprintVault.MeetingClusterEmbedding(
                storageKey: key,
                embedding: makeUnitEmbedding(seed: i),
                cleanSpeechSeconds: 15
            ))
        }
        try vault.saveMeetingClusterEmbeddings(clusters, meetingID: meetingID)
        return (vault, meetingID, aliases, names, emails, clusters)
    }

    // MARK: - Benchmarks

    func testBenchmarkOrganizeLargeWorkspace() throws {
        let fixture = try Self.makeLargeWorkspaceFixture()
        let clock = ContinuousClock()

        // Warmup
        var warm = fixture.snapshot
        WebUIBridge.organize(
            &warm,
            folders: fixture.folders,
            tags: fixture.tags,
            userEmail: "me@resonant.com",
            orgStore: fixture.orgStore,
            sidebarOrder: fixture.sidebarOrder
        )

        var timesMs: [Double] = []
        var lastSnap = warm
        for _ in 0..<5 {
            var snap = fixture.snapshot
            let start = clock.now
            WebUIBridge.organize(
                &snap,
                folders: fixture.folders,
                tags: fixture.tags,
                userEmail: "me@resonant.com",
                orgStore: fixture.orgStore,
                sidebarOrder: fixture.sidebarOrder
            )
            let elapsed = start.duration(to: clock.now)
            timesMs.append(Self.ms(elapsed))
            lastSnap = snap
        }
        let sorted = timesMs.sorted()
        let median = sorted[sorted.count / 2]
        let suggestedMeetings = lastSnap.items.filter { !$0.suggestions.isEmpty }.count
        let totalFolderCount = lastSnap.folders.reduce(0) { $0 + $1.count }
        print(String(
            format: "[PERF] organize_1000m_2000other median=%.2fms min=%.2fms folders=%d folderCountSum=%d suggested=%d people=%d hiddenPeople=%d companies=%d hiddenCompanies=%d",
            median, sorted.first ?? 0, lastSnap.folders.count, totalFolderCount,
            suggestedMeetings, lastSnap.people.count, lastSnap.hiddenPeople.count,
            lastSnap.companies.count, lastSnap.hiddenCompanies.count
        ))
        XCTAssertEqual(lastSnap.folders.count, 20)
        XCTAssertGreaterThan(suggestedMeetings, 0)
        XCTAssertGreaterThan(lastSnap.hiddenPeople.count, 0)
        XCTAssertGreaterThan(lastSnap.hiddenCompanies.count, 0)
    }

    func testBenchmarkBuildSpeakerStatusesAndFusion() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp-perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fixture = try Self.makeVoiceprintFixture(tempDir: tempDir)
        let clock = ContinuousClock()

        // Warmup
        let warmStatuses = WebUIBridge.buildSpeakerStatuses(
            meetingID: fixture.meetingID,
            speakerAliases: fixture.speakerAliases,
            attendeeNames: fixture.attendeeNames,
            attendeeEmails: fixture.attendeeEmails,
            organizerName: "Me",
            userDisplayName: "Me",
            userEmail: "me@resonant.com",
            transcript: nil,
            vault: fixture.vault,
            voiceIdEnabled: true
        )
        XCTAssertEqual(warmStatuses.count, 12)

        var statusTimes: [Double] = []
        for _ in 0..<10 {
            let start = clock.now
            let statuses = WebUIBridge.buildSpeakerStatuses(
                meetingID: fixture.meetingID,
                speakerAliases: fixture.speakerAliases,
                attendeeNames: fixture.attendeeNames,
                attendeeEmails: fixture.attendeeEmails,
                organizerName: "Me",
                userDisplayName: "Me",
                userEmail: "me@resonant.com",
                transcript: nil,
                vault: fixture.vault,
                voiceIdEnabled: true
            )
            statusTimes.append(Self.ms(start.duration(to: clock.now)))
            XCTAssertEqual(statuses, warmStatuses)
        }

        let clusterMap = Dictionary(uniqueKeysWithValues: fixture.clusters.map { ($0.storageKey, $0.embedding) })
        let durations = Dictionary(uniqueKeysWithValues: fixture.clusters.map { ($0.storageKey, $0.cleanSpeechSeconds) })
        let captureContext = MeetingCaptureContext(
            calendarEventID: nil,
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: "Me",
            attendeeNames: fixture.attendeeNames,
            attendeeEmails: fixture.attendeeEmails,
            conferencingURL: nil,
            calendarName: nil,
            title: "Team Sync",
            recordingOrigin: .manual
        )
        var fusionTimes: [Double] = []
        var firstFusion: MeetingSpeakerIdentityFusion.FusionResult?
        for _ in 0..<10 {
            let start = clock.now
            let result = MeetingSpeakerIdentityFusion.fuse(
                remoteClusterKeys: fixture.clusters.map(\.storageKey),
                clusterEmbeddings: clusterMap,
                cleanSpeechDurations: durations,
                mediaSpansByCluster: [:],
                uiObservations: [],
                captureContext: captureContext,
                userDisplayName: "Me",
                userEmail: "me@resonant.com",
                vault: fixture.vault
            )
            fusionTimes.append(Self.ms(start.duration(to: clock.now)))
            if let expected = firstFusion {
                XCTAssertEqual(result, expected)
            } else {
                firstFusion = result
            }
        }
        let sortedStatus = statusTimes.sorted()
        let sortedFusion = fusionTimes.sorted()
        print(String(
            format: "[PERF] buildSpeakerStatuses_60vp_12spk median=%.2fms min=%.2fms | fusion median=%.2fms min=%.2fms resolved=%d",
            sortedStatus[sortedStatus.count / 2], sortedStatus.first ?? 0,
            sortedFusion[sortedFusion.count / 2], sortedFusion.first ?? 0,
            firstFusion?.resolvedAliases.count ?? 0
        ))
        XCTAssertEqual(firstFusion?.resolvedAliases.count, 12)
    }

    // MARK: - Equivalence & Cache Invalidation Tests

    func testSuggestionIndexMatchesMultiPersonSingleMeetingScoringAndOrdering() {
        let peopleByItem: [String: [MeetingPerson]] = [
            "filed-1": [
                MeetingPerson(name: "Me", email: "me@own.com"),
                MeetingPerson(name: "Alice First", email: "alice@acme.com"),
                MeetingPerson(name: "Bob Second", email: "bob@acme.com"),
            ],
            "filed-2": [
                MeetingPerson(name: "Carol", email: "carol@globex.io"),
            ],
        ]
        let folders: [OrganizationSuggester.FolderMembers] = [
            .init(id: "f-1", name: "Customers", order: 0, itemIDs: ["filed-1"], origin: "template:customers"),
            .init(id: "f-2", name: "Globex", order: 1, itemIDs: ["filed-2"], origin: ""),
        ]
        let index = OrganizationSuggester.SuggestionIndex(
            folders: folders,
            peopleByItem: peopleByItem,
            ownDomains: ["own.com"],
            companyByEmail: [:],
            excludedCompanyEmails: ["alice@acme.com", "bob@acme.com"],
            selfEmails: ["me@own.com"],
            templates: MeetingFolder.projectTemplates,
            dismissedItemIDs: ["dismissed-item"]
        )

        // Two shared people in the same filed meeting should still pick the earliest person in filed-1 ("Alice First").
        let twoShared = index.suggestions(
            forItem: "unfiled-1",
            title: "Sync",
            people: [
                MeetingPerson(name: "Bob", email: "bob@acme.com"),
                MeetingPerson(name: "Alice", email: "alice@acme.com"),
            ]
        )
        XCTAssertEqual(twoShared.count, 1)
        XCTAssertEqual(twoShared[0].folderID, "f-1")
        XCTAssertEqual(twoShared[0].reason, "Alice First is in meetings here")

        // Already-filed items and dismissed items get no suggestions for their folder / at all.
        XCTAssertTrue(index.suggestions(forItem: "filed-1", title: "Sync", people: peopleByItem["filed-1"]!).isEmpty)
        XCTAssertTrue(index.suggestions(forItem: "dismissed-item", title: "Sync", people: peopleByItem["filed-1"]!).isEmpty)
    }

    func testOrganizationStoreLookupIndexInvalidatesOnMutations() throws {
        let store = OrganizationStore(fileURL: nil)
        XCTAssertFalse(store.isHiddenPerson(key: "alice@acme.com"))
        XCTAssertNil(store.companyRecord(forIDOrDomain: "acme.com"))

        try store.setPersonHidden(key: "alice@acme.com", hidden: true)
        XCTAssertTrue(store.isHiddenPerson(key: "alice@acme.com"))
        try store.setPersonHidden(key: "alice@acme.com", hidden: false)
        XCTAssertFalse(store.isHiddenPerson(key: "alice@acme.com"))

        let createdID = try store.setPersonCompany(email: "alice@gmail.com", companyId: "co_dom_acme.com", companyName: "Acme Corp")
        XCTAssertNotNil(createdID)
        XCTAssertEqual(store.companyRecord(forIDOrDomain: "acme.com")?.id, createdID)
        XCTAssertEqual(store.companyRecord(forIDOrDomain: "co_dom_acme.com")?.id, createdID)

        _ = try store.setPersonCompany(email: "contractor@acme.com", companyId: nil)
        XCTAssertTrue(store.excludedEmails().contains("contractor@acme.com"))
    }

    func testVoiceprintSnapshotInvalidatesOnInProcessAndExternalDiskChanges() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let vault = MeetingVoiceprintVault(rootURL: tempDir)

        XCTAssertTrue(vault.loadVoiceprintSnapshot().isEmpty)

        _ = try vault.enrollOrUpdate(
            displayName: "Dana",
            email: "dana@acme.com",
            embedding: Self.makeUnitEmbedding(seed: 1),
            speechSeconds: 12
        )
        let afterEnroll = vault.loadVoiceprintSnapshot()
        XCTAssertEqual(afterEnroll.allVoiceprints.count, 1)
        XCTAssertEqual(
            afterEnroll.voiceprint(for: .init(displayName: "Dana", email: "dana@acme.com"))?.displayName,
            "Dana"
        )

        // In-process delete invalidates cache immediately.
        _ = try vault.deleteVoiceprint(personKey: "dana@acme.com")
        XCTAssertTrue(vault.loadVoiceprintSnapshot().isEmpty)

        // Re-enroll, then remove the file externally to verify stat-based invalidation.
        _ = try vault.enrollOrUpdate(
            displayName: "Eli",
            email: "eli@acme.com",
            embedding: Self.makeUnitEmbedding(seed: 2),
            speechSeconds: 12
        )
        XCTAssertEqual(vault.loadVoiceprintSnapshot().allVoiceprints.count, 1)
        let vaultFile = tempDir.appendingPathComponent("speaker-voiceprints.json")
        try FileManager.default.removeItem(at: vaultFile)
        XCTAssertTrue(vault.loadVoiceprintSnapshot().isEmpty)
    }

    func testVoiceprintSnapshotMatchesUnicodeCaseFoldedNamesAndRejectsAmbiguousMatches() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp-unicode-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let vault = MeetingVoiceprintVault(rootURL: tempDir)

        // Unique match: enrolled as "Anna Groß", queried with unmatched email as "Anna Gross".
        _ = try vault.enrollOrUpdate(
            displayName: "Anna Groß",
            email: "anna.old@example.com",
            embedding: Self.makeUnitEmbedding(seed: 10),
            speechSeconds: 12
        )
        let uniqueSnapshot = vault.loadVoiceprintSnapshot()
        let query = MeetingVoiceprintVault.CandidatePerson(
            displayName: "Anna Gross",
            email: "anna.new@other.com"
        )
        XCTAssertEqual(uniqueSnapshot.voiceprint(for: query)?.displayName, "Anna Groß")

        // Ambiguous match: enrolling a second "Anna Gross" under a distinct email must reject unique-name fallback.
        _ = try vault.enrollOrUpdate(
            displayName: "Anna Gross",
            email: "anna.second@another.com",
            embedding: Self.makeUnitEmbedding(seed: 11),
            speechSeconds: 12
        )
        let ambiguousSnapshot = vault.loadVoiceprintSnapshot()
        XCTAssertNil(ambiguousSnapshot.voiceprint(for: query))
    }

    func testDataStoreCreatesHotPathSQLiteIndexes() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ds-idx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("resonant.store")
        let dataStore = Resonant.DataStore(storeURLOverride: storeURL)
        await dataStore.setup()
        Resonant.DataStore.ensureSQLiteIndexes(at: storeURL)

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(storeURL.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        var indexNames: Set<String> = []
        var stmt: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'index';", -1, &stmt, nil),
            SQLITE_OK
        )
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                indexNames.insert(String(cString: cStr))
            }
        }
        sqlite3_finalize(stmt)

        XCTAssertTrue(indexNames.contains("idx_resonant_dictation_mode_date"), "missing dictation mode+date index: \(indexNames)")
        XCTAssertTrue(indexNames.contains("idx_resonant_meeting_folder"), "missing meeting folder index: \(indexNames)")
        XCTAssertTrue(indexNames.contains("idx_resonant_meeting_active_jsonl_started"), "missing meeting activeJSONLPath+startedAt index: \(indexNames)")

        func explainPlan(_ sql: String) -> String {
            var planStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN \(sql)", -1, &planStmt, nil) == SQLITE_OK else {
                return ""
            }
            defer { sqlite3_finalize(planStmt) }
            var details: [String] = []
            while sqlite3_step(planStmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(planStmt, 3) {
                    details.append(String(cString: cStr))
                }
            }
            return details.joined(separator: " | ")
        }

        XCTAssertTrue(
            explainPlan("SELECT ZID FROM ZDICTATIONENTRY WHERE ZMODE = 'command' ORDER BY ZDATE DESC")
                .contains("idx_resonant_dictation_mode_date")
        )
        XCTAssertTrue(
            explainPlan("SELECT ZID FROM ZMEETINGENTRY WHERE ZFOLDERID = 'f1'")
                .contains("idx_resonant_meeting_folder")
        )
        let continuationPlan = explainPlan(
            "SELECT ZID FROM ZMEETINGENTRY WHERE ZACTIVEJSONLPATH IS NULL ORDER BY ZSTARTEDAT DESC LIMIT 50"
        )
        XCTAssertTrue(
            continuationPlan.contains("idx_resonant_meeting_active_jsonl_started"),
            "expected compound active+started index, got: \(continuationPlan)"
        )
        XCTAssertFalse(
            continuationPlan.contains("TEMP B-TREE"),
            "continuation query must not require a temporary sort: \(continuationPlan)"
        )
        XCTAssertTrue(
            explainPlan("SELECT ZID FROM ZMEETINGENTRY WHERE ZACTIVEJSONLPATH = 'a.jsonl'")
                .contains("idx_resonant_meeting_active_jsonl_started")
        )
    }

    private static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15
    }
}
