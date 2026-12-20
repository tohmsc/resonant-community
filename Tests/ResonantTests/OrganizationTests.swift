import XCTest
@testable import Resonant

@MainActor
final class TagStoreTests: XCTestCase {

    func testTagsNormalizePersistAndCount() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tags-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = TagStore(fileURL: url)
        store.setTags(["#Hiring", "hiring", " Q4 "], for: "m1")
        store.setTags(["hiring", "design"], for: "d1")
        let reloaded = TagStore(fileURL: url)
        XCTAssertEqual(reloaded.tags(for: "m1"), ["Hiring", "Q4"], "leading # dropped, duplicates merged")
        XCTAssertEqual(reloaded.tags(for: "d1"), ["Hiring", "design"], "keeps the spelling the tag already has")
        XCTAssertEqual(reloaded.allTags().first?.name, "Hiring")
        XCTAssertEqual(reloaded.allTags().first?.count, 2)
        reloaded.setTags([], for: "m1")
        XCTAssertNil(TagStore(fileURL: url).tagsByItem["m1"])
    }

    func testCorruptFileStartsEmpty() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tags-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{ not json".utf8).write(to: url)
        XCTAssertTrue(TagStore(fileURL: url).tagsByItem.isEmpty)
    }
}

final class OrganizationSuggesterTests: XCTestCase {

    private func p(_ name: String?, _ email: String?) -> MeetingPerson { MeetingPerson(name: name, email: email) }

    func testPairingNamesAndEmails() {
        XCTAssertEqual(MeetingPerson.pair(names: ["Ana", "Ben"], emails: ["ana@acme.com", "ben@acme.com"]),
                       [p("Ana", "ana@acme.com"), p("Ben", "ben@acme.com")])
        XCTAssertEqual(MeetingPerson.pair(names: ["Ana"], emails: ["ana@acme.com"]), [p("Ana", "ana@acme.com")],
                       "a lone attendee pairs")
        XCTAssertEqual(p(nil, "sam.lee@acme.com").displayName, "sam.lee")
        XCTAssertEqual(p("Ana", "ANA@Acme.com").domain, "acme.com")
    }

    /// Saved invites store names and emails as two separately sorted lists, so
    /// position is meaningless: sorted names [Alice Zane, Bob Adams] sit next to
    /// sorted emails [adams@…, zane@…]. Zipping would swap their addresses.
    func testPairingNeverZipsSortedListsByPosition() {
        let people = MeetingPerson.pair(names: ["Alice Zane", "Bob Adams"], emails: ["adams@acme.com", "zane@acme.com"])
        XCTAssertTrue(people.contains(p("Alice Zane", "zane@acme.com")))
        XCTAssertTrue(people.contains(p("Bob Adams", "adams@acme.com")))
        XCTAssertFalse(people.contains(p("Alice Zane", "adams@acme.com")))

        // Nothing to match on: keep them unpaired rather than guess.
        let unknown = MeetingPerson.pair(names: ["Ana", "Ben"], emails: ["x1@acme.com", "x2@acme.com"])
        XCTAssertEqual(Set(unknown), [p("Ana", nil), p("Ben", nil), p(nil, "x1@acme.com"), p(nil, "x2@acme.com")])

        // A "name" that is the address is folded into the emails.
        XCTAssertEqual(MeetingPerson.pair(names: ["cy@acme.com"], emails: ["cy@acme.com"]), [p(nil, "cy@acme.com")])
        // First initial + last name.
        XCTAssertTrue(MeetingPerson.pair(names: ["Dana Ruiz", "Eve Ng"], emails: ["druiz@acme.com", "eve@acme.com"])
            .contains(p("Dana Ruiz", "druiz@acme.com")))
    }

    /// Strict auto-filing: unfiled meetings only auto-file when an explicit rule
    /// matches (`person > company > series > titleContains`) or via recurring
    /// calendar series inheritance. Mere folder-name / company affinity never auto-files.
    func testStrictAutoFilePlanRespectsRulePriorityAndSeriesInheritance() {
        func m(
            _ id: String,
            title: String = "",
            calendarEventID: String? = nil,
            _ emails: [String],
            folder: String? = nil
        ) -> MeetingAutoFiler.Candidate {
            .init(
                itemID: id,
                title: title,
                calendarEventID: calendarEventID,
                people: emails.map { MeetingPerson(name: nil, email: $0) },
                folderID: folder
            )
        }
        let folders: [MeetingAutoFiler.Folder] = [
            .init(id: "f-acme", name: "Acme"),
            .init(id: "f-vip", name: "VIP"),
            .init(id: "f-standup", name: "Standup"),
            .init(id: "f-hiring", name: "Hiring"),
        ]
        let rules: [MeetingAutoFiler.Rule] = [
            .init(id: "r-person", folderID: "f-vip", kind: .person, value: "ceo@acme.com"),
            .init(id: "r-company", folderID: "f-acme", kind: .company, value: "co_dom_acme.com"),
            .init(id: "r-series", folderID: "f-standup", kind: .series, value: "cal-standup"),
            .init(id: "r-title", folderID: "f-hiring", kind: .titleContains, value: "interview"),
        ]
        let plan = MeetingAutoFiler.plan(
            meetings: [
                m("1", ["ana@acme.com"]),                                             // company rule
                m("2", ["ceo@acme.com"]),                                             // person rule beats company rule
                m("3", ["ana@acme.com"], folder: "f-vip"),                            // already filed -> skipped
                m("4", ["ana@acme.com"]),                                             // handled before -> skipped
                m("5", calendarEventID: "cal-standup", ["dee@gmail.com"]),            // series rule
                m("6", title: "Frontend Interview Loop", ["sam@gmail.com"]),          // title rule
                m("7", calendarEventID: "cal-board", ["chair@board.io"], folder: "f-vip"), // existing series source
                m("8", calendarEventID: "cal-board", ["chair@board.io"]),             // inherits series
                m("9", ["zed@initech.com"]),                                          // no matching rule -> unfiled
                m("10", ["me@resonant.com"]),                                         // own domain -> unfiled
            ],
            folders: folders,
            rules: rules,
            ownDomains: ["resonant.com"],
            handled: ["4"]
        )
        XCTAssertEqual(plan, [
            .init(itemID: "1", folderID: "f-acme", reason: "rule"),
            .init(itemID: "2", folderID: "f-vip", reason: "rule"),
            .init(itemID: "5", folderID: "f-standup", reason: "rule"),
            .init(itemID: "6", folderID: "f-hiring", reason: "rule"),
            .init(itemID: "8", folderID: "f-vip", reason: "series"),
        ])

        // Without any rules or prior series meetings, a matching company folder name still does NOT auto-file.
        let strictEmpty = MeetingAutoFiler.plan(
            meetings: [m("1", ["ana@acme.com"])],
            folders: folders,
            rules: [],
            ownDomains: ["resonant.com"],
            handled: []
        )
        XCTAssertTrue(strictEmpty.isEmpty)
    }

    @MainActor
    func testAutoFileLedgerPersists() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("autofile-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        MeetingAutoFileLedger(storageURL: url).markHandled(["a", "b"])
        XCTAssertEqual(MeetingAutoFileLedger(storageURL: url).handled, ["a", "b"])
    }

    func testCompanyNames() {
        XCTAssertEqual(OrganizationSuggester.companyName(forDomain: "acme.com"), "Acme")
        XCTAssertEqual(OrganizationSuggester.companyName(forDomain: "eng.acme.co.uk"), "Acme")
        XCTAssertEqual(OrganizationSuggester.companyName(forDomain: "northwind-traders.io"), "Northwind Traders")
    }

    func testSuggestsFolderThatHoldsSameCompany() {
        let folder = OrganizationSuggester.FolderMembers(id: "f1", name: "Acme", order: 0, itemIDs: ["old1", "old2"])
        let peopleByItem = [
            "old1": [p("Ana", "ana@acme.com")],
            "old2": [p("Ben", "ben@acme.com")],
            "new": [p("Cy", "cy@acme.com"), p("Me", "me@resonant.com")],
        ]
        let s = OrganizationSuggester.suggestions(forItem: "new", people: peopleByItem["new"]!, folders: [folder],
                                                  peopleByItem: peopleByItem, ownDomains: ["resonant.com"])
        XCTAssertEqual(s, [.init(kind: "folder", folderID: "f1", name: "Acme", reason: "2 meetings with acme.com are here")])
    }

    func testSamePersonOutranksSameDomainAndAlreadyFiledIsSkipped() {
        let byDomain = OrganizationSuggester.FolderMembers(id: "d", name: "Acme", order: 0, itemIDs: ["x"])
        let byPerson = OrganizationSuggester.FolderMembers(id: "p", name: "Ana 1:1s", order: 1, itemIDs: ["y"])
        let filed = OrganizationSuggester.FolderMembers(id: "f", name: "Done", order: 2, itemIDs: ["new", "y"])
        let peopleByItem = [
            "x": [p("Ben", "ben@acme.com")],
            "y": [p("Ana", "ana@acme.com")],
            "new": [p("Ana", "ana@acme.com")],
        ]
        let s = OrganizationSuggester.suggestions(forItem: "new", people: peopleByItem["new"]!, folders: [byDomain, byPerson, filed],
                                                  peopleByItem: peopleByItem, ownDomains: [])
        XCTAssertEqual(s.map(\.folderID), ["p", "d"])
    }

    func testNewFolderSuggestionIgnoresPersonalAndOwnDomains() {
        // No "New folder <Company>" suggestion: Companies in the sidebar already
        // groups a company's meetings, so an unfiled meeting with no matching
        // folder gets no suggestion at all.
        let people = [p("A", "a@gmail.com"), p("B", "b@resonant.com"), p("C", "c@globex.com"), p("D", "d@globex.com")]
        XCTAssertTrue(OrganizationSuggester.suggestions(forItem: "m", people: people, folders: [], peopleByItem: ["m": people], ownDomains: ["resonant.com"]).isEmpty)

        let onlyPersonal = [p("A", "a@gmail.com"), p("B", "b@resonant.com")]
        XCTAssertTrue(OrganizationSuggester.suggestions(forItem: "m", people: onlyPersonal, folders: [], peopleByItem: [:], ownDomains: ["resonant.com"]).isEmpty)

        let empty = OrganizationSuggester.FolderMembers(id: "g", name: "globex", order: 0, itemIDs: [])
        XCTAssertTrue(OrganizationSuggester.suggestions(forItem: "m", people: people, folders: [empty], peopleByItem: ["m": people], ownDomains: ["resonant.com"]).isEmpty,
                      "an empty folder holds no meetings to match against")

        // Personal and own domains never make an existing folder match.
        let personalFolder = OrganizationSuggester.FolderMembers(id: "x", name: "Friends", order: 0, itemIDs: ["old"])
        let byItem = ["old": [p("E", "e@gmail.com"), p("F", "f@resonant.com")], "m": people]
        XCTAssertTrue(OrganizationSuggester.suggestions(forItem: "m", people: people, folders: [personalFolder], peopleByItem: byItem, ownDomains: ["resonant.com"]).isEmpty)
    }

    func testOwnDomainsFromEmailAndMajority() {
        let me = [MeetingPerson(name: nil, email: "x@resonant.com")]
        let meetings = Array(repeating: me + [MeetingPerson(name: nil, email: "y@acme.com")], count: 2)
            + Array(repeating: me, count: 4)
        let own = OrganizationSuggester.ownDomains(userEmail: "thomas@supercenter.app", meetings: meetings)
        XCTAssertEqual(own, ["supercenter.app", "resonant.com"], "a domain in ≥70% of 6 meetings is your own; acme.com (2/6) is not")
        XCTAssertEqual(OrganizationSuggester.ownDomains(userEmail: nil, meetings: Array(meetings.prefix(3))), [],
                       "too few meetings to infer")
    }

    func testAutoTagsAppDomainAndTopicKeywords() {
        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Fix the crash regression before we ship the beta.",
                appName: "Cursor",
                bundleId: "com.todesktop.230313mzl4w4u92",
                url: nil,
                kind: "dictation"
            ),
            ["code", "bug", "release"]
        )

        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Can you review the NDA contract?",
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                url: nil,
                kind: "dictation"
            ),
            ["chat", "legal"]
        )

        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Sending over the Q4 pricing invoice.",
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                url: "https://mail.google.com/mail/u/0/#inbox",
                kind: "dictation"
            ),
            ["email", "pricing", "roadmap"]
        )

        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "Candidate interview debrief",
                text: "Strong candidate for the design role.",
                appName: "Google Meet",
                bundleId: nil,
                url: nil,
                kind: "meeting"
            ),
            ["hiring", "design"]
        )

        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Update the mockup in Figma.",
                appName: "Dia",
                bundleId: "company.thebrowser.dia",
                url: "https://www.figma.com/file/abc",
                kind: "dictation"
            ),
            ["design"]
        )

        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Move RES-412 to next sprint standup.",
                appName: "Dia",
                bundleId: "company.thebrowser.dia",
                url: "https://linear.app/resonant/issue/RES-412",
                kind: "dictation"
            ),
            ["tasks", "standup"]
        )

        // A Teams meeting was a call, not a chat (like Zoom or Meet for meetings).
        XCTAssertFalse(
            OrganizationSuggester.autoTags(
                title: "Weekly sync",
                text: "Quick catch-up.",
                appName: "Teams",
                bundleId: nil,
                url: "https://teams.microsoft.com/l/meetup-join/1",
                kind: "meeting"
            ).contains("chat")
        )
        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "Roadmap review",
                text: "",
                appName: "Microsoft Teams",
                bundleId: "com.microsoft.teams2",
                url: nil,
                kind: "meeting"
            ),
            ["roadmap"]
        )
        // A dictation into Teams is still chat.
        XCTAssertEqual(
            OrganizationSuggester.autoTags(
                title: "",
                text: "On my way",
                appName: "Microsoft Teams",
                bundleId: "com.microsoft.teams2",
                url: nil,
                kind: "dictation"
            ),
            ["chat"]
        )

        XCTAssertTrue(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Hello there",
                appName: nil,
                bundleId: nil,
                url: nil,
                kind: "dictation"
            ).isEmpty
        )

        XCTAssertFalse(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Opened a tab",
                appName: "Google Chrome Canary",
                bundleId: "com.google.Chrome.canary",
                url: nil,
                kind: "dictation"
            ).contains("email")
        )

        XCTAssertFalse(
            OrganizationSuggester.autoTags(
                title: "",
                text: "Checking docs",
                appName: "Safari",
                bundleId: "com.apple.Safari",
                url: "https://they.com/about",
                kind: "dictation"
            ).contains("email")
        )
    }
}

/// In-memory stand-in for `MeetingEntry.folderID` writes.
@MainActor
final class FakeFolderAssigner: MeetingFolderAssigning {
    var folderByMeeting: [String: String] = [:]
    var peopleByMeeting: [String: [MeetingPerson]] = [:]
    var meetings: Set<String>
    var failFetch = false
    var failAssign = false
    var failBatchAssign = false
    var failClearFolderAssignments = false
    var onBeforeClearFailure: (() -> Void)?
    init(meetings: Set<String>) { self.meetings = meetings }
    func folderID(forMeeting meetingID: String) throws -> String? {
        if failFetch { throw OrganizationError.saveFailed }
        guard meetings.contains(meetingID) else { throw OrganizationError.notAMeeting }
        return folderByMeeting[meetingID]
    }
    func allMeetingSnapshots() throws -> [MeetingFolderSnapshot] {
        if failFetch { throw OrganizationError.saveFailed }
        return meetings.sorted().map { id in
            MeetingFolderSnapshot(id: id, folderID: folderByMeeting[id], people: peopleByMeeting[id] ?? [])
        }
    }
    func assign(folderID: String?, toMeeting meetingID: String) throws {
        if failFetch { throw OrganizationError.saveFailed }
        guard meetings.contains(meetingID) else { throw OrganizationError.notAMeeting }
        if failAssign { throw OrganizationError.saveFailed }
        folderByMeeting[meetingID] = folderID
    }
    func batchAssign(_ assignments: [(meetingID: String, folderID: String?)]) throws {
        if failFetch { throw OrganizationError.saveFailed }
        guard !assignments.isEmpty else { return }
        var next = folderByMeeting
        for (meetingID, folderID) in assignments {
            guard meetings.contains(meetingID) else { throw OrganizationError.notAMeeting }
            if let folderID {
                next[meetingID] = folderID
            } else {
                next.removeValue(forKey: meetingID)
            }
        }
        if failAssign || failBatchAssign { throw OrganizationError.saveFailed }
        folderByMeeting = next
    }
    func clearFolderAssignments(
        folderID: String,
        beforeClear: (_ meetingIDs: [String]) throws -> Void
    ) throws -> [String] {
        if failFetch { throw OrganizationError.saveFailed }
        let cleared = folderByMeeting.filter { $0.value == folderID }.map(\.key)
        try beforeClear(cleared)
        onBeforeClearFailure?()
        if failClearFolderAssignments { throw OrganizationError.saveFailed }
        for id in cleared {
            folderByMeeting.removeValue(forKey: id)
        }
        return cleared
    }
}

@MainActor
final class OrganizationBridgeFlowTests: XCTestCase {

    private func meeting(_ id: String, _ emails: [String], date: String = "2026-11-26T10:00:00Z") -> WebUIBridge.Item {
        WebUIBridge.Item(id: id, kind: "meeting", title: id, text: "", date: date, appName: "Zoom", bundleId: nil, url: nil,
                         durationSeconds: 60, wordCount: 10,
                         people: emails.map { MeetingPerson(name: $0.components(separatedBy: "@")[0].capitalized, email: $0) })
    }

    private func folderStore() -> MeetingFolderStore {
        MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
    }

    private func snapshot(_ items: [WebUIBridge.Item], assigner: FakeFolderAssigner) -> WebUIBridge.HomeSnapshot {
        var items = items
        for i in items.indices { items[i].folderIds = assigner.folderByMeeting[items[i].id].map { [$0] } ?? [] }
        return WebUIBridge.HomeSnapshot(firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: items.count, memo: 0),
                                        items: items, isRecording: false, recordingStartedAt: nil)
    }

    /// Companies group meetings by attendee domain: most meetings first, people
    /// counted once, personal and own domains left out.
    func testCompaniesFromAttendeeDomains() {
        let items = [
            meeting("m1", ["ana@acme.com", "bo@acme.com", "me@resonant.com"], date: "2026-11-20T10:00:00Z"),
            meeting("m2", ["ana@acme.com", "cy@globex.io"], date: "2026-11-21T10:00:00Z"),
            meeting("m3", ["dee@gmail.com", "ana@acme.com"], date: "2026-11-22T10:00:00Z"),
        ]
        let companies = WebUIBridge.companies(in: items, ownDomains: ["resonant.com"], limit: 8)
        XCTAssertEqual(companies.map(\.domain), ["acme.com", "globex.io"])
        XCTAssertEqual(companies.first?.name, "Acme")
        XCTAssertEqual(companies.first?.count, 3)
        XCTAssertEqual(companies.first?.people, 2)
        XCTAssertEqual(companies.first?.lastAt, "2026-11-22T10:00:00Z")
    }

    func testOrganizeExposesCompaniesBeyondSidebarCap() {
        let folders = folderStore()
        let tags = TagStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: [])
        let items = (1...10).map { i in
            meeting("m\(i)", ["person\(i)@company\(i).com", "me@resonant.com"], date: String(format: "2026-11-%02dT10:00:00Z", i))
        }
        var snap = snapshot(items, assigner: assigner)
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: "me@resonant.com")
        XCTAssertEqual(snap.companies.count, 10, "snapshot carries every external company so meetings outside the sidebar's top 8 still show their automatic folder")
        XCTAssertTrue(snap.companies.contains(where: { $0.domain == "company1.com" }))
        XCTAssertTrue(snap.companies.contains(where: { $0.domain == "company10.com" }))
    }

    /// Full loop: clean-start folders, strict no-synthetic-newFolder suggestions, accept a project,
    /// verify strict auto-filing waits for an explicit rule, then auto-files and cleans up on deletion.
    func testSuggestAcceptAndLearnLoopOnMeetingFolders() throws {
        let folders = folderStore()
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("autofile-\(UUID().uuidString).json"))
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2"])
        let items = [
            meeting("m1", ["ana@globex.com", "thomas@supercenter.app"], date: "2026-11-25T10:00:00Z"),
            meeting("m2", ["ben@globex.com", "thomas@supercenter.app"], date: "2026-11-26T10:00:00Z"),
            WebUIBridge.Item(id: "memo1", kind: "memo", title: "Walk", text: "", date: "2026-11-26T09:00:00Z",
                             appName: nil, bundleId: nil, url: nil, durationSeconds: 30, wordCount: 5),
        ]

        var snap = snapshot(items, assigner: assigner)
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: "thomas@supercenter.app", orgStore: orgStore)
        XCTAssertTrue(snap.folders.isEmpty, "clean start starts with zero folders")
        XCTAssertEqual(snap.templates.count, 6)
        XCTAssertTrue(snap.items[0].suggestions.isEmpty, "no folder holds Globex yet, and Companies already groups it: nothing to suggest")
        XCTAssertTrue(snap.items[1].suggestions.isEmpty)
        XCTAssertEqual(snap.people.map(\.name), ["Ben", "Ana"])
        XCTAssertEqual(snap.companies.map(\.id), ["co_dom_globex.com"])
        XCTAssertEqual(snap.companies.first?.domains, ["globex.com"])

        let created = try WebUIBridge.applyOrganization(method: "org.createFolder", params: ["name": "Globex", "itemId": "m1"], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)
        let globex = try XCTUnwrap(created.folderId)
        XCTAssertEqual(assigner.folderByMeeting["m1"], globex)
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(method: "org.addToFolder", params: ["itemId": "memo1", "folderId": globex], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)) {
            XCTAssertEqual($0 as? OrganizationError, .notAMeeting, "only meetings go in projects")
        }
        _ = try WebUIBridge.applyOrganization(method: "org.setTags", params: ["itemId": "memo1", "tags": ["#walk"]], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)

        // Without an explicit rule, m2 is NOT silently auto-filed; it suggests "Add to Globex".
        snap = snapshot(items, assigner: assigner)
        let preRuleFiled = WebUIBridge.autoFile(&snap, folders: folders.folders, userEmail: "thomas@supercenter.app", orgStore: orgStore, ledger: ledger) { itemID, folderID in
            (try? assigner.assign(folderID: folderID, toMeeting: itemID)) != nil
        }
        XCTAssertEqual(preRuleFiled, 0)
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: "thomas@supercenter.app", orgStore: orgStore)
        XCTAssertEqual(snap.folders.first { $0.id == globex }?.count, 1)
        XCTAssertTrue(snap.items[0].suggestions.isEmpty, "filed meetings get no suggestion")
        XCTAssertEqual(snap.items[1].suggestions, [.init(kind: "folder", folderID: globex, name: "Globex", reason: "1 meeting with globex.com is here")])
        XCTAssertEqual(snap.items[2].tags, ["walk"])

        // Adding a company filing rule auto-files m2 and populates filedReason.
        _ = try WebUIBridge.applyOrganization(
            method: "org.addRule",
            params: ["folderId": globex, "kind": "company", "value": "co_dom_globex.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        snap = snapshot(items, assigner: assigner)
        let postRuleFiled = WebUIBridge.autoFile(&snap, folders: folders.folders, userEmail: "thomas@supercenter.app", orgStore: orgStore, ledger: ledger) { itemID, folderID in
            (try? assigner.assign(folderID: folderID, toMeeting: itemID)) != nil
        }
        XCTAssertEqual(postRuleFiled, 1)
        XCTAssertEqual(assigner.folderByMeeting["m2"], globex)
        XCTAssertEqual(snap.items[1].filedReason, "rule")

        // Projects created from templates can be renamed AND deleted; deleting cleans up rules.
        let customersRes = try WebUIBridge.applyOrganization(method: "org.createFolder", params: ["name": "Customers", "templateId": "customers"], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)
        let customersId = try XCTUnwrap(customersRes.folderId)
        _ = try WebUIBridge.applyOrganization(method: "org.renameFolder", params: ["folderId": customersId, "name": "Clients"], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)
        XCTAssertEqual(folders.folder(for: customersId)?.name, "Clients")
        _ = try WebUIBridge.applyOrganization(method: "org.deleteFolder", params: ["folderId": customersId], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)
        XCTAssertNil(folders.folder(for: customersId))

        // Removing and deleting Globex removes its rules too.
        _ = try WebUIBridge.applyOrganization(method: "org.removeFromFolder", params: ["itemId": "m1"], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)
        XCTAssertNil(assigner.folderByMeeting["m1"] ?? nil)
        _ = try WebUIBridge.applyOrganization(method: "org.deleteFolder", params: ["folderId": globex], folders: folders, assigner: assigner, tags: tags, orgStore: orgStore)
        XCTAssertNil(folders.folder(for: globex))
        XCTAssertTrue(orgStore.state.rules.filter { $0.folderId == globex }.isEmpty)
    }

    func testDeletedFolderAssignmentsAreDropped() {
        let folders = folderStore()
        var snap = WebUIBridge.HomeSnapshot(firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 1, memo: 0),
                                            items: [meeting("m1", ["a@acme.com"])], isRecording: false, recordingStartedAt: nil)
        snap.items[0].folderIds = ["gone"]
        WebUIBridge.organize(&snap, folders: folders.folders, tags: TagStore(fileURL: nil), userEmail: nil, orgStore: OrganizationStore(fileURL: nil))
        XCTAssertEqual(snap.items[0].folderIds, [])
    }

    func testFeedItemMetadataCarriesPeopleAndFolder() {
        let item = FeedItem(id: UUID(), kind: .meeting, text: "Weekly", date: Date(), appName: "Zoom", bundleId: nil,
                            contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil,
                            metadata: ["attendeeNames": "Ana\nBen", "attendeeEmails": "ana@acme.com\nben@acme.com", "folderID": "customers"])
        XCTAssertEqual(WebUIBridge.people(of: item).map(\.email), ["ana@acme.com", "ben@acme.com"])
        XCTAssertEqual(WebUIBridge.items(from: [item]).first?.folderIds, ["customers"])
    }

    func testProjectFolderSummaryAggregatesMeetingsAndRules() throws {
        let folders = folderStore()
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2", "m3", "m4", "m5", "m6"])
        let created = try WebUIBridge.applyOrganization(
            method: "org.createFolder",
            params: ["name": "VC"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let vcID = try XCTUnwrap(created.folderId)
        _ = try WebUIBridge.applyOrganization(
            method: "org.addRule",
            params: ["folderId": vcID, "kind": "company", "value": "co_dom_sequoia.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        _ = try WebUIBridge.applyOrganization(
            method: "org.addRule",
            params: ["folderId": vcID, "kind": "person", "value": "vip@other.org"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        _ = try WebUIBridge.applyOrganization(
            method: "org.addRule",
            params: ["folderId": vcID, "kind": "series", "value": "recurring-1"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        _ = try WebUIBridge.applyOrganization(
            method: "org.addRule",
            params: ["folderId": vcID, "kind": "titleContains", "value": "Demo Day"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )

        var dict = WebUIBridge.Item(
            id: "d1",
            kind: "dictation",
            title: "Demo Day voice note",
            text: "Should not count toward project meetings",
            date: "2026-12-02T10:00:00Z",
            appName: nil,
            bundleId: nil,
            url: nil,
            durationSeconds: nil,
            wordCount: 6
        )
        dict.folderIds = [vcID]

        assigner.folderByMeeting["m1"] = vcID
        let m1 = meeting("m1", ["founder@startup.com"], date: "2026-11-10T10:00:00Z")
        let m2 = meeting("m2", ["partner@sequoia.com"], date: "2026-12-01T10:00:00Z")
        let m3 = meeting("m3", ["vip@other.org"], date: "2026-11-20T10:00:00Z")
        var m4 = meeting("m4", [], date: "2026-11-21T10:00:00Z")
        m4.calendarEventID = "RECURRING-1"
        let m5 = WebUIBridge.Item(
            id: "m5",
            kind: "meeting",
            title: "Q4 Demo Day Dry Run",
            text: "",
            date: "2026-11-22T10:00:00Z",
            appName: "Zoom",
            bundleId: nil,
            url: nil,
            durationSeconds: 60,
            wordCount: 10
        )
        let m6 = meeting("m6", ["someone@unrelated.com"], date: "2026-12-03T10:00:00Z")

        var snap = snapshot([dict, m1, m2, m3, m4, m5, m6], assigner: assigner)
        snap.items[0].folderIds = [vcID]
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: "me@resonant.com", orgStore: orgStore)

        let vcSummary = try XCTUnwrap(snap.folders.first(where: { $0.id == vcID }))
        XCTAssertEqual(vcSummary.count, 5, "aggregates directly filed and rule-matched meetings, excluding dictations")
        XCTAssertEqual(vcSummary.lastAt, "2026-12-01T10:00:00Z")
    }

    func testSetEntityRuleTreatsDeletedFolderAsUnfiled() throws {
        let folders = folderStore()
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("autofile-stale-\(UUID().uuidString).json")
        )
        let assigner = FakeFolderAssigner(meetings: ["m-stale", "m-stale-fut"])
        assigner.folderByMeeting["m-stale"] = "deleted-folder"
        assigner.peopleByMeeting["m-stale"] = [MeetingPerson(name: "Ana", email: "ana@acme.com")]
        assigner.folderByMeeting["m-stale-fut"] = "deleted-folder"
        assigner.peopleByMeeting["m-stale-fut"] = [MeetingPerson(name: "Ben", email: "ben@beta.com")]

        let created = try WebUIBridge.applyOrganization(
            method: "org.createFolder",
            params: ["name": "Target"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let targetID = try XCTUnwrap(created.folderId)

        let applyRes = try WebUIBridge.applyOrganization(
            method: "org.setEntityRule",
            params: ["kind": "company", "value": "co_dom_acme.com", "folderId": targetID, "applyToExisting": true],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertEqual(applyRes.filedCount, 1)
        XCTAssertEqual(assigner.folderByMeeting["m-stale"], targetID)
        XCTAssertNil(applyRes.ruleUndo?.movedMeetings.first?.previousFolderId)

        let futRes = try WebUIBridge.applyOrganization(
            method: "org.setEntityRule",
            params: ["kind": "company", "value": "co_dom_beta.com", "folderId": targetID, "applyToExisting": false],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertEqual(futRes.filedCount, 0)
        XCTAssertEqual(assigner.folderByMeeting["m-stale-fut"], "deleted-folder")
        XCTAssertTrue(ledger.handled.contains("m-stale-fut"))
    }

    @MainActor
    func testCustomFolderEmojiNormalizationStorePersistenceAndBridge() throws {
        // Normalization: valid single grapheme clusters (including ZWJ, flags, keycaps, variation selectors),
        // multi-emoji truncation to first cluster, and rejection of plain ASCII/whitespace/lone selectors.
        XCTAssertEqual(MeetingFolder.normalizedEmoji(" 🚀 "), "🚀")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("👨‍💻"), "👨‍💻")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("👩🏻‍❤️‍💋‍👨🏾"), "👩🏻‍❤️‍💋‍👨🏾")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("🇺🇸"), "🇺🇸")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("1️⃣"), "1️⃣")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("#️⃣"), "#️⃣")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("⚙️"), "⚙️")
        XCTAssertEqual(MeetingFolder.normalizedEmoji("🚀💼"), "🚀")
        XCTAssertNil(MeetingFolder.normalizedEmoji(nil))
        XCTAssertNil(MeetingFolder.normalizedEmoji(""))
        XCTAssertNil(MeetingFolder.normalizedEmoji("   \n "))
        XCTAssertNil(MeetingFolder.normalizedEmoji("abc"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("123"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("a\u{FE0F}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("\u{FE0F}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("a\u{20E3}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("♡"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("♞"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("✎"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("1\u{FE0F}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("🚀\u{20E3}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("a\u{1F3FB}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("\u{1F3FB}"))
        XCTAssertNil(MeetingFolder.normalizedEmoji("🇺"))

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder-emoji-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let foldersURL = dir.appendingPathComponent("meeting-folders.json")
        // Legacy JSON without `emoji` decodes cleanly as nil.
        let legacyJSON = ##"[{"id":"legacy_1","name":"Legacy Project","iconName":"folder.fill","colorHex":"#5E6AD2","isBuiltIn":false,"origin":"user"}]"##
        try legacyJSON.data(using: .utf8)!.write(to: foldersURL)

        let folders = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertEqual(folders.folder(for: "legacy_1")?.emoji, nil)

        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1"])

        let created = try WebUIBridge.applyOrganization(
            method: "org.createFolder",
            params: ["name": "Launch", "emoji": "🚀"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let launchID = try XCTUnwrap(created.folderId)
        XCTAssertEqual(folders.folder(for: launchID)?.emoji, "🚀")

        // Name-only rename omits `emoji` and preserves the existing emoji.
        _ = try WebUIBridge.applyOrganization(
            method: "org.renameFolder",
            params: ["folderId": launchID, "name": "Product Launch"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(folders.folder(for: launchID)?.name, "Product Launch")
        XCTAssertEqual(folders.folder(for: launchID)?.emoji, "🚀")

        // Verify persisted JSON & HomeSnapshot FolderSummary include the emoji.
        let reopened = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertEqual(reopened.folder(for: launchID)?.emoji, "🚀")

        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 1, memo: 0),
            items: [meeting("m1", ["a@acme.com"])],
            isRecording: false,
            recordingStartedAt: nil
        )
        WebUIBridge.organize(&snap, folders: reopened.folders, tags: tags, userEmail: nil, orgStore: orgStore)
        XCTAssertEqual(snap.folders.first(where: { $0.id == launchID })?.emoji, "🚀")
        XCTAssertNil(snap.folders.first(where: { $0.id == "legacy_1" })?.emoji)

        // Update to custom ZWJ emoji, then clear with NSNull().
        _ = try WebUIBridge.applyOrganization(
            method: "org.renameFolder",
            params: ["folderId": launchID, "name": "Product Launch", "emoji": "👨‍💻"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(folders.folder(for: launchID)?.emoji, "👨‍💻")

        // Invalid non-empty emoji on rename preserves existing emoji rather than clearing it.
        _ = try WebUIBridge.applyOrganization(
            method: "org.renameFolder",
            params: ["folderId": launchID, "name": "Product Launch", "emoji": "not-an-emoji"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(folders.folder(for: launchID)?.emoji, "👨‍💻")

        _ = try WebUIBridge.applyOrganization(
            method: "org.renameFolder",
            params: ["folderId": launchID, "name": "Product Launch", "emoji": NSNull()],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertNil(folders.folder(for: launchID)?.emoji)
    }
}

@MainActor
final class OrganizationAtomicityTests: XCTestCase {
    /// Creating a folder for a meeting that can't be filed leaves nothing behind,
    /// so retrying with the same name isn't blocked as a duplicate.
    func testCreateFolderForUnfileableMeetingRollsBack() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let before = folders.folders.map(\.id)
        let assigner = FakeFolderAssigner(meetings: ["m1"])
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(method: "org.createFolder", params: ["name": "Globex", "itemId": "gone"],
                                                               folders: folders, assigner: assigner, tags: TagStore(fileURL: nil))) {
            XCTAssertEqual($0 as? OrganizationError, .notAMeeting)
        }
        XCTAssertEqual(folders.folders.map(\.id), before)
        XCTAssertNoThrow(try WebUIBridge.applyOrganization(method: "org.createFolder", params: ["name": "Globex", "itemId": "m1"],
                                                           folders: folders, assigner: assigner, tags: TagStore(fileURL: nil)))
    }

    func testAutoTagMergesDeduplicatesAndPersistsTags() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("autotags-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let tags = TagStore(fileURL: url)
        tags.setTags(["Bug", "urgent"], for: "item-1")

        let result = WebUIBridge.applyAutoTag(
            itemId: "item-1",
            title: "",
            text: "Fix this bug before the release.",
            appName: "Xcode",
            bundleId: "com.apple.dt.Xcode",
            url: nil,
            kind: "dictation",
            tags: tags
        )
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.tags, ["Bug", "urgent", "code", "release"],
                       "keeps existing tags and spelling, appends de-duplicated suggestions")
        XCTAssertEqual(TagStore(fileURL: url).tags(for: "item-1"), ["Bug", "urgent", "code", "release"])
    }

    func testAutoTagPrefersStoredMeetingNotesAndDictationWindowTitle() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("autotag-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = DataStore(storeURLOverride: dir.appendingPathComponent("Resonant.store"))
        await store.setup()
        XCTAssertTrue(store.isReady)

        let tags = TagStore(fileURL: dir.appendingPathComponent("tags.json"))

        let meetingID = UUID()
        let meetingSaved = await store.save(MeetingEntry(
            id: meetingID,
            startedAt: Date(),
            customTitle: "Weekly sync",
            wordCount: 2,
            userNotes: "Review hiring pipeline"
        ))
        XCTAssertTrue(meetingSaved)
        let staleMeetingFeedItem = FeedItem(
            id: meetingID,
            kind: .meeting,
            text: "Transcript only",
            date: Date(),
            appName: "Zoom",
            bundleId: nil,
            contextLabel: nil,
            windowTitle: nil,
            browserURL: nil,
            audioPath: nil,
            metadata: ["title": "Weekly sync"]
        )

        let meetingResult = WebUIBridge.applyAutoTag(
            itemId: meetingID.uuidString,
            dataStore: store,
            feedItems: [staleMeetingFeedItem],
            tags: tags
        )
        XCTAssertTrue(meetingResult.ok)
        XCTAssertEqual(meetingResult.tags, ["hiring"])

        let dictationID = UUID()
        let dictationSaved = await store.save(DictationEntry(
            id: dictationID,
            text: "Sounds good to me",
            appName: "TextEdit",
            bundleId: "com.apple.TextEdit",
            windowTitle: "Engineering Hiring Plan",
            wordCount: 5,
            duration: 2,
            mode: .dictation,
            date: Date()
        ))
        XCTAssertTrue(dictationSaved)

        let dictationResult = WebUIBridge.applyAutoTag(
            itemId: dictationID.uuidString,
            dataStore: store,
            feedItems: [],
            tags: tags
        )
        XCTAssertTrue(dictationResult.ok)
        XCTAssertEqual(dictationResult.tags, ["hiring"])

        let fallbackFeedID = UUID()
        let fallbackFeedItem = FeedItem(
            id: fallbackFeedID,
            kind: .dictation,
            text: "Let us get started",
            date: Date(),
            appName: "TextEdit",
            bundleId: "com.apple.TextEdit",
            contextLabel: nil,
            windowTitle: "Sprint Standup",
            browserURL: nil,
            audioPath: nil,
            metadata: [:]
        )

        let fallbackResult = WebUIBridge.applyAutoTag(
            itemId: fallbackFeedID.uuidString,
            dataStore: store,
            feedItems: [fallbackFeedItem],
            tags: tags
        )
        XCTAssertTrue(fallbackResult.ok)
        XCTAssertEqual(fallbackResult.tags, ["standup"])
    }
}

@MainActor
final class OrganizationStoreTests: XCTestCase {

    func testCompanyPrecedenceLinksDomainlessFallbackAndExclusions() throws {
        let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("org-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = OrganizationStore(fileURL: storeURL)

        let ana = MeetingPerson(name: "Ana", email: "ana@gmail.com")
        let bob = MeetingPerson(name: "Bob", email: "bob@othercorp.com")
        let cara = MeetingPerson(name: "Cara", email: "cara@acme.com")

        // Personal domain yields nil before explicit linking.
        XCTAssertNil(store.company(for: ana, selfEmails: [], ownDomains: []))

        // Link Gmail contact into a new domainless company -> primaryDomain stays empty (not gmail.com).
        let acmeNoDom = try XCTUnwrap(try store.setPersonCompany(email: "ana@gmail.com", companyId: "co_custom_beta", companyName: "Beta"))
        XCTAssertTrue(acmeNoDom.hasPrefix("co_"))
        let resolvedBeta = try XCTUnwrap(store.company(for: ana, selfEmails: [], ownDomains: []))
        XCTAssertEqual(resolvedBeta.id, acmeNoDom)
        XCTAssertEqual(resolvedBeta.name, "Beta")
        XCTAssertEqual(resolvedBeta.primaryDomain, "")
        XCTAssertTrue(resolvedBeta.domains.isEmpty)
        XCTAssertTrue(resolvedBeta.viaLink)

        // Explicit member overrides a corporate person's raw domain with viaLink == true.
        _ = try store.setPersonCompany(email: "bob@othercorp.com", companyId: "co_dom_acme.com", companyName: "Acme")
        let linkedBob = try XCTUnwrap(store.company(for: bob, selfEmails: [], ownDomains: []))
        XCTAssertEqual(linkedBob.id, "co_dom_acme.com")
        XCTAssertEqual(linkedBob.primaryDomain, "acme.com")
        XCTAssertTrue(linkedBob.viaLink)

        // Setting nil company on corporate person excludes them from their domain company.
        _ = try store.setPersonCompany(email: "cara@acme.com", companyId: nil)
        XCTAssertNil(store.company(for: cara, selfEmails: [], ownDomains: []))

        // Persisted across reload.
        let reloaded = OrganizationStore(fileURL: storeURL)
        XCTAssertEqual(reloaded.company(for: bob, selfEmails: [], ownDomains: [])?.id, "co_dom_acme.com")
        XCTAssertNil(reloaded.company(for: cara, selfEmails: [], ownDomains: []))
    }

    func testDomainValidationRemovalAndCompanyMerge() throws {
        let store = OrganizationStore(fileURL: nil)

        XCTAssertThrowsError(try store.addCompanyDomain(companyId: "co_dom_acme.com", rawDomain: "bad@email.com")) {
            XCTAssertEqual($0 as? OrganizationStore.DomainAddError, .invalidDomain)
        }
        XCTAssertThrowsError(try store.addCompanyDomain(companyId: "co_dom_acme.com", rawDomain: "gmail.com")) {
            XCTAssertEqual($0 as? OrganizationStore.DomainAddError, .genericDomain)
        }

        try store.addCompanyDomain(companyId: "co_dom_acme.com", rawDomain: "https://www.acme.io/team")
        try store.addCompanyDomain(companyId: "co_dom_globex.com", rawDomain: "globex.io")

        XCTAssertThrowsError(try store.addCompanyDomain(companyId: "co_dom_acme.com", rawDomain: "globex.io")) {
            XCTAssertEqual($0 as? OrganizationStore.DomainAddError, .ownedByOtherCompany(companyId: "co_dom_globex.com", companyName: "Globex"))
        }

        // Remove alias keeps primary domain intact when single domain + no explicit members.
        try store.removeCompanyDomain(companyId: "co_dom_acme.com", domain: "acme.io")
        let acmeMember = MeetingPerson(name: nil, email: "x@acme.io")
        XCTAssertEqual(store.company(for: acmeMember, selfEmails: [], ownDomains: [])?.id, "co_dom_acme.io")

        // Merge moves domains, members, and filing rules.
        _ = try store.setPersonCompany(email: "vip@partner.com", companyId: "co_dom_globex.com")
        let rule = try store.addRule(folderId: "f-clients", kind: .company, value: "co_dom_globex.com")
        XCTAssertNotNil(rule)

        try store.mergeCompanies(fromId: "co_dom_globex.com", intoId: "co_dom_acme.com")
        let vipResolved = try XCTUnwrap(store.company(for: MeetingPerson(name: nil, email: "vip@partner.com"), selfEmails: [], ownDomains: []))
        XCTAssertEqual(vipResolved.id, "co_dom_acme.com")
        let globexDomainResolved = try XCTUnwrap(store.company(for: MeetingPerson(name: nil, email: "z@globex.io"), selfEmails: [], ownDomains: []))
        XCTAssertEqual(globexDomainResolved.id, "co_dom_acme.com")
        XCTAssertEqual(store.state.rules.first?.value, "co_dom_acme.com")
    }

    func testSelfIdentityDismissalsAndTagRenameDelete() throws {
        let storeURL = FileManager.default.temporaryDirectory.appendingPathComponent("org-self-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let org = OrganizationStore(fileURL: storeURL)

        try org.setSelf(email: "personal.me@gmail.com", isSelf: true)
        var effective = org.effectiveSelfEmails(userEmail: "t@resonant.app", detectedEmails: ["cal@resonant.app"])
        XCTAssertEqual(effective, ["t@resonant.app", "cal@resonant.app", "personal.me@gmail.com"])

        // Marking a detected alias as Not Me suppresses it.
        try org.replaceSelfEmails(["t@resonant.app"], userEmail: "t@resonant.app", detectedEmails: ["cal@resonant.app"])
        effective = org.effectiveSelfEmails(userEmail: "t@resonant.app", detectedEmails: ["cal@resonant.app"])
        XCTAssertEqual(effective, ["t@resonant.app"])

        // Entity rules & dismissals persist.
        try org.setEntityRule(kind: .person, value: "ana@acme.com", folderId: "f1")
        try org.dismissFilingSuggestion(meetingId: "m1")
        try org.dismissRuleOffer(companyId: "co_dom_acme.com")
        try org.dismissPersonLink(companyId: "co_dom_acme.com", email: "ana@gmail.com")

        let reloadedOrg = OrganizationStore(fileURL: storeURL)
        XCTAssertEqual(reloadedOrg.state.rules.count, 1)
        XCTAssertEqual(reloadedOrg.state.rules.first?.folderId, "f1")
        XCTAssertTrue(reloadedOrg.state.dismissedFilingSuggestions.contains("m1"))
        XCTAssertTrue(reloadedOrg.state.dismissedRuleOffers.contains("co_dom_acme.com"))
        XCTAssertTrue(reloadedOrg.isPersonLinkDismissed(companyId: "co_dom_acme.com", email: "ANA@GMAIL.COM"))

        // Tag rename merges duplicates; tag delete removes all occurrences.
        let tagsURL = FileManager.default.temporaryDirectory.appendingPathComponent("tags-mut-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tagsURL) }
        let tags = TagStore(fileURL: tagsURL)
        tags.setTags(["deal", "q4"], for: "m1")
        tags.setTags(["q4"], for: "m2")
        tags.renameTag(from: "q4", to: "Deal")
        XCTAssertEqual(tags.tags(for: "m1"), ["deal"])
        XCTAssertEqual(tags.tags(for: "m2"), ["deal"])
        tags.deleteTag(name: "deal")
        XCTAssertTrue(tags.allTags().isEmpty)
        XCTAssertTrue(TagStore(fileURL: tagsURL).tags(for: "m1").isEmpty)
    }

    func testTemplateDeleteClearsAssignmentsAndReAddUsesDistinctID() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1"])

        let first = try WebUIBridge.applyOrganization(
            method: "org.createFolder",
            params: ["name": "Engineering", "templateId": "engineering", "itemId": "m1"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let firstID = try XCTUnwrap(first.folderId)
        XCTAssertNotEqual(firstID, "engineering", "template instances should not hardcode the bare template id")
        XCTAssertEqual(folders.folder(for: firstID)?.origin, "template:engineering")
        XCTAssertEqual(assigner.folderByMeeting["m1"], firstID)

        _ = try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": firstID],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertNil(assigner.folderByMeeting["m1"], "deleting project clears assignments so old meetings never resurrect")

        let readded = try WebUIBridge.applyOrganization(
            method: "org.createFolder",
            params: ["name": "Engineering", "templateId": "engineering"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let secondID = try XCTUnwrap(readded.folderId)
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertNil(assigner.folderByMeeting["m1"])
    }

    func testExcludedPersonDoesNotLeakIntoCompanyIDsSuggestionsOrAutoFile() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("autofile-\(UUID().uuidString).json")
        )
        let acmeProject = folders.addFolder(name: "Acme")
        _ = try orgStore.addRule(folderId: acmeProject.id, kind: .company, value: "co_dom_acme.com")

        // Exclude cara@acme.com ("No Company").
        _ = try orgStore.setPersonCompany(email: "cara@acme.com", companyId: nil)

        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 1, memo: 0),
            items: [
                WebUIBridge.Item(
                    id: "m1",
                    kind: "meeting",
                    title: "Coffee with Cara",
                    text: "",
                    date: "2026-11-26T10:00:00Z",
                    appName: "Zoom",
                    bundleId: nil,
                    url: nil,
                    durationSeconds: 600,
                    wordCount: 50,
                    people: [MeetingPerson(name: "Cara", email: "cara@acme.com")]
                )
            ],
            isRecording: false,
            recordingStartedAt: nil
        )

        let autoFiled = WebUIBridge.autoFile(&snap, folders: folders.folders, userEmail: nil, orgStore: orgStore, ledger: ledger) { _, _ in true }
        XCTAssertEqual(autoFiled, 0, "excluded attendee must not trigger Acme company rule")

        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore)
        XCTAssertTrue(snap.items[0].companyIds.isEmpty, "excluded attendee must not put Acme in item.companyIds")
        XCTAssertTrue(snap.companies.isEmpty, "excluded attendee must not materialize Acme company")
        XCTAssertTrue(snap.items[0].suggestions.isEmpty, "excluded attendee must not suggest Acme")
    }

    func testPrimaryDomainRemovalMigratesIDAndRulesWithoutCollision() throws {
        let store = OrganizationStore(fileURL: nil)
        try store.addCompanyDomain(companyId: "co_dom_a.com", rawDomain: "b.com")
        _ = try store.addRule(folderId: "f-clients", kind: .company, value: "co_dom_a.com")
        try store.dismissRuleOffer(companyId: "co_dom_a.com")
        try store.dismissPersonLink(companyId: "co_dom_a.com", email: "helper@gmail.com")

        let removal = try XCTUnwrap(try store.removeCompanyDomain(companyId: "co_dom_a.com", domain: "a.com"))
        XCTAssertEqual(removal.previousCompanyID, "co_dom_a.com")
        XCTAssertEqual(removal.companyID, "co_dom_b.com")

        // New a.com attendee no longer collides with the old b.com record.
        let newA = try XCTUnwrap(store.company(for: MeetingPerson(name: nil, email: "alex@a.com"), selfEmails: [], ownDomains: []))
        let oldB = try XCTUnwrap(store.company(for: MeetingPerson(name: nil, email: "bea@b.com"), selfEmails: [], ownDomains: []))
        XCTAssertNotEqual(newA.id, oldB.id)
        XCTAssertEqual(oldB.id, "co_dom_b.com")
        XCTAssertEqual(store.state.rules.first?.value, "co_dom_b.com")
        XCTAssertTrue(store.state.dismissedRuleOffers.contains("co_dom_b.com"))
        XCTAssertTrue(store.isPersonLinkDismissed(companyId: "co_dom_b.com", email: "helper@gmail.com"))

        // Malformed domains are rejected cleanly.
        XCTAssertNil(OrganizationStore.normalizeDomain("a..b.com"))
        XCTAssertNil(OrganizationStore.normalizeDomain("-bad.com"))
        XCTAssertNil(OrganizationStore.normalizeDomain("bad-.com"))
        XCTAssertEqual(OrganizationStore.normalizeDomain("https://www.Good-Domain.io/path"), "good-domain.io")
    }

    func testSelfTogglePreservesMembershipVerifiedDomainInternalAndNotSelfRetained() throws {
        let store = OrganizationStore(fileURL: nil)
        _ = try store.setPersonCompany(email: "sam@gmail.com", companyId: "co_dom_acme.com", companyName: "Acme")
        try store.setSelf(email: "sam@gmail.com", isSelf: true)
        XCTAssertNil(store.company(for: MeetingPerson(name: "Sam", email: "sam@gmail.com"), selfEmails: ["sam@gmail.com"], ownDomains: []))

        // Marking "Not Me" restores prior explicit link.
        try store.setSelf(email: "sam@gmail.com", isSelf: false)
        let restored = try XCTUnwrap(store.company(for: MeetingPerson(name: "Sam", email: "sam@gmail.com"), selfEmails: [], ownDomains: []))
        XCTAssertEqual(restored.id, "co_dom_acme.com")

        // Verified self email domain stays in ownDomains even if a visible company record claims it.
        try store.addCompanyDomain(companyId: "co_custom_work", rawDomain: "mywork.com")
        let own = store.effectiveOwnDomains(selfEmails: ["me@mywork.com"], meetings: [])
        XCTAssertTrue(own.contains("mywork.com"))

        // replaceSelfEmails keeps earlier Not-Me exclusions even when calendar returns empty set.
        try store.setSelf(email: "alias@resonant.app", isSelf: false)
        try store.replaceSelfEmails(["me@mywork.com"], userEmail: "me@mywork.com", detectedEmails: [])
        XCTAssertTrue(store.state.notSelfEmails.contains("alias@resonant.app"))
        XCTAssertFalse(store.effectiveSelfEmails(userEmail: "me@mywork.com", detectedEmails: ["alias@resonant.app"]).contains("alias@resonant.app"))
    }

    func testRecurringSeriesInheritanceOnlyInheritsFromEarlierOccurrence() {
        let folders: [MeetingAutoFiler.Folder] = [.init(id: "f1", name: "Weekly Sync")]
        let earlierUnfiled = MeetingAutoFiler.Candidate(
            itemID: "old-1",
            title: "Sync",
            date: "2026-11-01T10:00:00Z",
            calendarEventID: "series-1",
            people: [],
            folderID: nil
        )
        let middleFiled = MeetingAutoFiler.Candidate(
            itemID: "mid-2",
            title: "Sync",
            date: "2026-11-08T10:00:00Z",
            calendarEventID: "series-1",
            people: [],
            folderID: "f1"
        )
        let laterUnfiled = MeetingAutoFiler.Candidate(
            itemID: "new-3",
            title: "Sync",
            date: "2026-11-15T10:00:00Z",
            calendarEventID: "series-1",
            people: [],
            folderID: nil
        )
        let plan = MeetingAutoFiler.plan(
            meetings: [laterUnfiled, middleFiled, earlierUnfiled],
            folders: folders,
            rules: [],
            ownDomains: [],
            handled: []
        )
        XCTAssertEqual(plan, [.init(itemID: "new-3", folderID: "f1", reason: "series")])
    }

    func testRemovingManuallyFiledMeetingMatchingRuleStaysUnfiledAcrossSnapshotRefreshes() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let ledgerURL = FileManager.default.temporaryDirectory.appendingPathComponent("autofile-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: ledgerURL) }
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)

        let acmeProject = folders.addFolder(name: "Acme")
        _ = try orgStore.addRule(folderId: acmeProject.id, kind: .company, value: "co_dom_acme.com")

        let assigner = FakeFolderAssigner(meetings: ["M1"])
        // Simulate a meeting that was filed by hand (not yet in the auto-file ledger).
        try assigner.assign(folderID: acmeProject.id, toMeeting: "M1")

        _ = try WebUIBridge.applyOrganization(
            method: "org.removeFromFolder",
            params: ["itemId": "M1", "folderId": acmeProject.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertNil(assigner.folderByMeeting["M1"])

        let baseItem = WebUIBridge.Item(
            id: "M1",
            kind: "meeting",
            title: "Acme Weekly",
            text: "",
            date: "2026-11-26T10:00:00Z",
            appName: "Zoom",
            bundleId: nil,
            url: nil,
            durationSeconds: 600,
            wordCount: 50,
            people: [MeetingPerson(name: "Ana", email: "ana@acme.com")]
        )

        // Refreshing the snapshot twice must not re-file the manually unfiled meeting.
        for pass in 1...2 {
            var item = baseItem
            item.folderIds = assigner.folderByMeeting["M1"].map { [$0] } ?? []
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil,
                wordsToday: 0,
                counts: .init(dictation: 0, meeting: 1, memo: 0),
                items: [item],
                isRecording: false,
                recordingStartedAt: nil
            )
            let autoFiled = WebUIBridge.autoFile(&snap, folders: folders.folders, userEmail: nil, orgStore: orgStore, ledger: ledger) { itemID, folderID in
                (try? assigner.assign(folderID: folderID, toMeeting: itemID)) != nil
            }
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore)
            XCTAssertEqual(autoFiled, 0, "pass \(pass): manual unfiling must remain durable")
            XCTAssertNil(assigner.folderByMeeting["M1"])
            XCTAssertTrue(snap.items[0].folderIds.isEmpty)
            XCTAssertNil(snap.items[0].filedReason)
        }

        // Case-insensitive UUID handling in MeetingAutoFiler.plan.
        let casePlan = MeetingAutoFiler.plan(
            meetings: [.init(itemID: "m1", people: [MeetingPerson(name: "Ana", email: "ana@acme.com")], folderID: nil)],
            folders: [.init(id: acmeProject.id, name: acmeProject.name)],
            rules: [.init(id: "r1", folderID: acmeProject.id, kind: .company, value: "co_dom_acme.com")],
            ownDomains: [],
            handled: ledger.handled
        )
        XCTAssertTrue(casePlan.isEmpty)
    }

    func testOrganizationStoreWriteFailureLeavesStateAndSidebarOrderIntact() throws {
        let blockerFile = FileManager.default.temporaryDirectory.appendingPathComponent("org-blocker-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }

        let orgStore = OrganizationStore(fileURL: blockerFile.appendingPathComponent("organization.json"))
        var notified = false
        orgStore.onChange = { notified = true }

        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let folder = folders.addFolder(name: "Clients")
        let tags = TagStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: [])
        let sidebarOrder = SidebarOrderStore(fileURL: nil)
        try sidebarOrder.update(section: .companies, sort: .custom, order: ["co_dom_globex.com", "co_dom_acme.com"])

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.mergeCompanies",
            params: ["fromId": "co_dom_globex.com", "intoId": "co_dom_acme.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(orgStore.state, OrganizationStore.State(), "failed merge write must not mutate in-memory state")
        XCTAssertFalse(notified, "failed write must not notify observers")
        XCTAssertEqual(
            sidebarOrder.snapshot.customOrder.companies,
            ["co_dom_globex.com", "co_dom_acme.com"],
            "failed org write must not prune sidebar custom order"
        )

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "ana@gmail.com", "companyId": "co_dom_acme.com", "companyName": "Acme"],
            folders: folders, assigner: assigner, tags: tags, orgStore: orgStore, sidebarOrder: sidebarOrder
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.addRule",
            params: ["folderId": folder.id, "kind": "company", "value": "co_dom_acme.com"],
            folders: folders, assigner: assigner, tags: tags, orgStore: orgStore, sidebarOrder: sidebarOrder
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(orgStore.state, OrganizationStore.State())
        XCTAssertFalse(notified)
    }

    func testResolveRevealPathUsesExplicitDirectoryAndRejectsMissingPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reveal-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fallbackRoot = FileManager.default.temporaryDirectory.appendingPathComponent("reveal-root-\(UUID().uuidString)")
        let explicit = WebUIBridge.resolveRevealPath(params: ["path": dir.path], defaultRoot: fallbackRoot)
        XCTAssertEqual(explicit?.path, dir.standardizedFileURL.path)
        XCTAssertEqual(explicit?.isDirectory, true)

        let omitted = WebUIBridge.resolveRevealPath(params: [:], defaultRoot: fallbackRoot)
        XCTAssertEqual(omitted?.path, fallbackRoot.path)
        XCTAssertEqual(omitted?.isDirectory, true)

        let missing = WebUIBridge.resolveRevealPath(
            params: ["path": dir.appendingPathComponent("does-not-exist").path],
            defaultRoot: fallbackRoot
        )
        XCTAssertNil(missing)
    }

    func testDeleteFolderFailureInOrgStoreOrAssignerPreservesMeetingsAndRules() throws {
        // Case A: orgStore write fails before clearing meeting assignments -> meetings, rules, & folders stay intact.
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("del-org-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirA) }
        let orgURLA = dirA.appendingPathComponent("organization.json")
        let foldersURLA = FileManager.default.temporaryDirectory.appendingPathComponent("folders-a-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: foldersURLA) }
        let foldersA = MeetingFolderStore(storageURL: foldersURLA)
        let folderA = foldersA.addFolder(name: "Clients")
        let orgStoreA = OrganizationStore(fileURL: orgURLA)
        _ = try orgStoreA.addRule(folderId: folderA.id, kind: .company, value: "co_dom_acme.com")
        // Lock the backing directory by replacing it with a regular file after seeding state.
        try FileManager.default.removeItem(at: dirA)
        try Data("blocker".utf8).write(to: dirA)

        let tags = TagStore(fileURL: nil)
        let assignerA = FakeFolderAssigner(meetings: ["m1"])
        try assignerA.assign(folderID: folderA.id, toMeeting: "m1")

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": folderA.id],
            folders: foldersA,
            assigner: assignerA,
            tags: tags,
            orgStore: orgStoreA
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(assignerA.folderByMeeting["m1"], folderA.id, "failed rule removal must not empty folder assignments")
        XCTAssertNotNil(foldersA.folder(for: folderA.id))
        XCTAssertNotNil(MeetingFolderStore(storageURL: foldersURLA).folder(for: folderA.id))
        XCTAssertEqual(orgStoreA.state.rules.count, 1)

        // Case B: assigner.clearFolderAssignments fails after folders & orgStore updated -> both roll back cleanly.
        let orgURLB = FileManager.default.temporaryDirectory.appendingPathComponent("org-b-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: orgURLB) }
        let foldersURLB = FileManager.default.temporaryDirectory.appendingPathComponent("folders-b-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: foldersURLB) }
        let foldersB = MeetingFolderStore(storageURL: foldersURLB)
        let folderB = foldersB.addFolder(name: "Acme")
        let orgStoreB = OrganizationStore(fileURL: orgURLB)
        _ = try orgStoreB.addRule(folderId: folderB.id, kind: .company, value: "co_dom_acme.com")
        orgStoreB.recordAutoFiled([(itemID: "m1", reason: "rule")])

        let assignerB = FakeFolderAssigner(meetings: ["m1"])
        try assignerB.assign(folderID: folderB.id, toMeeting: "m1")
        assignerB.failClearFolderAssignments = true

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": folderB.id],
            folders: foldersB,
            assigner: assignerB,
            tags: tags,
            orgStore: orgStoreB
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(assignerB.folderByMeeting["m1"], folderB.id)
        XCTAssertNotNil(foldersB.folder(for: folderB.id))
        XCTAssertNotNil(MeetingFolderStore(storageURL: foldersURLB).folder(for: folderB.id))
        XCTAssertEqual(orgStoreB.state.rules.count, 1, "orgStore rules must roll back when folder clear fails")
        XCTAssertEqual(orgStoreB.state.filedByRuleMeetings["m1"], "rule")
        XCTAssertEqual(OrganizationStore(fileURL: orgURLB).state.rules.count, 1)
    }

    func testManualRemovalPropagatesLedgerAndAutoFiledWriteFailuresAndRetriesCleanly() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let acme = folders.addFolder(name: "Acme")
        let tags = TagStore(fileURL: nil)

        // Case A: unwritable ledger -> org.removeFromFolder throws, handled set stays clean, and retries also fail.
        let blockerFile = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-blocker-\(UUID().uuidString)")
        try Data("blocker".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }
        let unwritableLedger = MeetingAutoFileLedger(storageURL: blockerFile.appendingPathComponent("autofile.json"))
        let assignerA = FakeFolderAssigner(meetings: ["M1"])
        try assignerA.assign(folderID: acme.id, toMeeting: "M1")
        let orgStoreA = OrganizationStore(fileURL: nil)

        for attempt in 1...2 {
            XCTAssertThrowsError(try WebUIBridge.applyOrganization(
                method: "org.removeFromFolder",
                params: ["itemId": "M1", "folderId": acme.id],
                folders: folders,
                assigner: assignerA,
                tags: tags,
                orgStore: orgStoreA,
                ledger: unwritableLedger
            ), "attempt \(attempt) must throw saveFailed when ledger cannot persist") {
                XCTAssertEqual($0 as? OrganizationError, .saveFailed)
            }
            XCTAssertFalse(unwritableLedger.handled.contains("M1"))
            XCTAssertEqual(assignerA.folderByMeeting["M1"], acme.id)
        }

        // Case B: writable ledger succeeds, then unwritable orgStore fails clearAutoFiled -> ledger rolls back cleanly.
        let ledgerURLB = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-b-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: ledgerURLB) }
        let ledgerB = MeetingAutoFileLedger(storageURL: ledgerURLB)

        let orgDirB = FileManager.default.temporaryDirectory.appendingPathComponent("org-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: orgDirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: orgDirB) }
        let orgURLB = orgDirB.appendingPathComponent("organization.json")
        let orgStoreB = OrganizationStore(fileURL: orgURLB)
        orgStoreB.recordAutoFiled([(itemID: "M1", reason: "rule")])
        try FileManager.default.removeItem(at: orgDirB)
        try Data("blocker".utf8).write(to: orgDirB)

        let assignerB = FakeFolderAssigner(meetings: ["M1"])
        try assignerB.assign(folderID: acme.id, toMeeting: "M1")

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.removeFromFolder",
            params: ["itemId": "M1", "folderId": acme.id],
            folders: folders,
            assigner: assignerB,
            tags: tags,
            orgStore: orgStoreB,
            ledger: ledgerB
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertFalse(ledgerB.handled.contains("M1"), "ledger must roll back in memory when orgStore fails")
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURLB).handled.contains("M1"), "ledger must roll back on disk")
        XCTAssertEqual(assignerB.folderByMeeting["M1"], acme.id)
    }

    func testRemovingPrimaryDomainKeepsZeroMeetingCompanyVisibleInSnapshot() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: [])

        try orgStore.addCompanyDomain(companyId: "co_dom_a.com", rawDomain: "b.com")
        let removal = try WebUIBridge.applyOrganization(
            method: "org.removeCompanyDomain",
            params: ["companyId": "co_dom_a.com", "domain": "a.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(removal.companyId, "co_dom_b.com")

        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 1, memo: 0),
            items: [
                WebUIBridge.Item(
                    id: "m1",
                    kind: "meeting",
                    title: "A Meeting",
                    text: "",
                    date: "2026-11-26T10:00:00Z",
                    appName: "Zoom",
                    bundleId: nil,
                    url: nil,
                    durationSeconds: 600,
                    wordCount: 50,
                    people: [MeetingPerson(name: "Alex", email: "alex@a.com")]
                )
            ],
            isRecording: false,
            recordingStartedAt: nil
        )

        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore)
        let keptB = snap.companies.first { $0.id == "co_dom_b.com" }
        XCTAssertNotNil(keptB, "surviving explicit company with zero meetings must remain in snapshot")
        XCTAssertEqual(keptB?.domain, "b.com")
        XCTAssertEqual(keptB?.domains, ["b.com"])
        XCTAssertEqual(keptB?.count, 0)
        XCTAssertNotNil(snap.companies.first { $0.id == "co_dom_a.com" })
    }

    func testDeleteFolderAbortsOnUnavailableDataStoreReadAndSucceedsForEmptyFolder() async throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-uninit-\(UUID().uuidString).json")
        )
        let lockedFolder = folders.addFolder(name: "Clients")
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        _ = try orgStore.addRule(folderId: lockedFolder.id, kind: .company, value: "co_dom_acme.com")

        // Uninitialized DataStore has context == nil -> fetchThrowing fails and folder deletion aborts.
        let uninitializedStore = DataStore()
        let unavailableAssigner = DataStoreMeetingFolderAssigner(dataStore: uninitializedStore, meetingFolderStore: folders)
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": lockedFolder.id],
            folders: folders,
            assigner: unavailableAssigner,
            tags: tags,
            orgStore: orgStore
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertNotNil(folders.folder(for: lockedFolder.id))
        XCTAssertEqual(orgStore.state.rules.count, 1)

        // Backed by a real ready DataStore: genuinely empty and populated folders both delete cleanly.
        let storeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("delete-folder-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let store = DataStore(storeURLOverride: storeDir.appendingPathComponent("Resonant.store"))
        await store.setup()
        XCTAssertTrue(store.isReady)

        let assigner = DataStoreMeetingFolderAssigner(dataStore: store, meetingFolderStore: folders)
        let emptyFolder = folders.addFolder(name: "Empty")
        _ = try orgStore.addRule(folderId: emptyFolder.id, kind: .company, value: "co_dom_empty.com")
        _ = try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": emptyFolder.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertNil(folders.folder(for: emptyFolder.id))
        XCTAssertTrue(orgStore.state.rules.filter { $0.folderId == emptyFolder.id }.isEmpty)

        let populatedFolder = folders.addFolder(name: "Populated")
        let meetingID = UUID()
        let entry = MeetingEntry(id: meetingID, startedAt: Date(), customTitle: "Acme Call", folderID: populatedFolder.id)
        let saved = await store.save(entry)
        XCTAssertTrue(saved)
        _ = try orgStore.addRule(folderId: populatedFolder.id, kind: .company, value: "co_dom_pop.com")
        orgStore.recordAutoFiled([(itemID: meetingID.uuidString, reason: "rule")])

        _ = try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": populatedFolder.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertNil(folders.folder(for: populatedFolder.id))
        XCTAssertNil(store.meetingEntry(id: meetingID)?.folderID)
        XCTAssertNil(orgStore.state.filedByRuleMeetings[meetingID.uuidString])
        XCTAssertTrue(orgStore.state.rules.filter { $0.folderId == populatedFolder.id }.isEmpty)
    }

    func testMeetingsUpdateStagesEditsUntilLedgerSucceedsAndRollsBackAllFieldsOnSaveFailure() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-upd-\(UUID().uuidString).json")
        )
        let meetingID = UUID()
        let entry = MeetingEntry(
            id: meetingID,
            startedAt: Date(),
            customTitle: "Original",
            userNotes: "Keep",
            postMeetingNotes: "Post",
            folderID: "f1",
            isPinned: false
        )

        let blockerFile = FileManager.default.temporaryDirectory.appendingPathComponent("upd-blocker-\(UUID().uuidString)")
        try Data("blocker".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }

        let unwritableLedger = MeetingAutoFileLedger(storageURL: blockerFile.appendingPathComponent("autofile.json"))
        let uninitializedStore = DataStore()
        let orgStore = OrganizationStore(fileURL: nil)
        let updateParams: [String: Any] = [
            "customTitle": "Changed",
            "userNotes": "New notes",
            "postMeetingNotes": "New post",
            "pinned": true,
            "folderId": "f2",
        ]

        // Case A: rejected ledger write must not stage title, notes, pinned, or folder onto entry.
        XCTAssertThrowsError(try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: updateParams,
            meetingFolderStore: folders,
            dataStore: uninitializedStore,
            ledger: unwritableLedger,
            orgStore: orgStore,
            save: { true }
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(entry.customTitle, "Original")
        XCTAssertEqual(entry.userNotes, "Keep")
        XCTAssertEqual(entry.postMeetingNotes, "Post")
        XCTAssertEqual(entry.isPinned, false)
        XCTAssertEqual(entry.folderID, "f1")

        // Case B: failed DataStore save rolls back every field plus ledger and auto-file reason.
        let ledgerURL = FileManager.default.temporaryDirectory.appendingPathComponent("upd-ledger-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: ledgerURL) }
        let writableLedger = MeetingAutoFileLedger(storageURL: ledgerURL)
        orgStore.recordAutoFiled([(itemID: meetingID.uuidString, reason: "rule")])

        XCTAssertThrowsError(try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: updateParams,
            meetingFolderStore: folders,
            dataStore: uninitializedStore,
            ledger: writableLedger,
            orgStore: orgStore,
            save: { false }
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(entry.customTitle, "Original")
        XCTAssertEqual(entry.userNotes, "Keep")
        XCTAssertEqual(entry.postMeetingNotes, "Post")
        XCTAssertEqual(entry.isPinned, false)
        XCTAssertEqual(entry.folderID, "f1")
        XCTAssertFalse(writableLedger.handled.contains(meetingID.uuidString))
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(meetingID.uuidString))
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[meetingID.uuidString], "rule")

        // Case C: unavailable DataStore context fails fast before mutating entry, ledger, or orgStore.
        let ledgerURLC = FileManager.default.temporaryDirectory.appendingPathComponent("upd-ledger-c-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: ledgerURLC) }
        let untouchedLedger = MeetingAutoFileLedger(storageURL: ledgerURLC)
        XCTAssertThrowsError(try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: updateParams,
            meetingFolderStore: folders,
            dataStore: uninitializedStore,
            ledger: untouchedLedger,
            orgStore: orgStore
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(entry.customTitle, "Original")
        XCTAssertEqual(entry.userNotes, "Keep")
        XCTAssertEqual(entry.postMeetingNotes, "Post")
        XCTAssertEqual(entry.isPinned, false)
        XCTAssertEqual(entry.folderID, "f1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledgerURLC.path))
        XCTAssertFalse(untouchedLedger.handled.contains(meetingID.uuidString))
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[meetingID.uuidString], "rule")
    }

    func testMeetingNoteWhitespacePreservationAndExpectedConflictCheck() throws {
        let baseTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-ws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseTemp, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: baseTemp)
            } catch {}
        }

        let folders = MeetingFolderStore(storageURL: baseTemp.appendingPathComponent("folders.json"))
        let ledger = MeetingAutoFileLedger(storageURL: baseTemp.appendingPathComponent("autofile.json"))
        let orgStore = OrganizationStore(fileURL: nil)
        let dataStore = DataStore(storeURLOverride: baseTemp.appendingPathComponent("notes.store"))

        let indentedNotes = "  Indented line\nSecond line\n"
        XCTAssertEqual(WebUIBridge.nonBlankPreservingWhitespace(indentedNotes), indentedNotes)
        XCTAssertNil(WebUIBridge.nonBlankPreservingWhitespace("  \n\t "))

        let entry = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            customTitle: "Whitespace Test",
            userNotes: indentedNotes,
            postMeetingNotes: "\n  Follow up\n"
        )

        // Mismatching expectedUserNotes throws before mutating entry.
        XCTAssertThrowsError(try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: [
                "userNotes": "Updated body",
                "expectedUserNotes": "Indented line\nSecond line",
                "expectedPostMeetingNotes": "\n  Follow up\n",
            ],
            meetingFolderStore: folders,
            dataStore: dataStore,
            ledger: ledger,
            orgStore: orgStore,
            save: { true }
        ))
        XCTAssertEqual(entry.userNotes, indentedNotes)

        // Exact verbatim whitespace match commits cleanly.
        _ = try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: [
                "userNotes": "  Indented line\nSecond line\nThird line\n",
                "postMeetingNotes": "\n  Follow up\n",
                "expectedUserNotes": indentedNotes,
                "expectedPostMeetingNotes": "\n  Follow up\n",
            ],
            meetingFolderStore: folders,
            dataStore: dataStore,
            ledger: ledger,
            orgStore: orgStore,
            save: { true }
        )
        XCTAssertEqual(entry.userNotes, "  Indented line\nSecond line\nThird line\n")
    }

    func testDeleteFolderFailureInFolderStoreLeavesAllThreeStoresIntactAfterReopen() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let storeDir = baseTemp.appendingPathComponent("del-3store-data-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("del-3store-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir = baseTemp.appendingPathComponent("del-3store-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir.path)
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: orgDir)
            try? FileManager.default.removeItem(at: storeDir)
        }

        let storeURL = storeDir.appendingPathComponent("Resonant.store")
        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let orgURL = orgDir.appendingPathComponent("organization.json")

        var store: DataStore? = DataStore(storeURLOverride: storeURL)
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let folders = MeetingFolderStore(storageURL: foldersURL)
        let folder = try folders.addFolderOrThrow(name: "Clients")
        let meetingID = UUID()
        let saved = await store?.save(
            MeetingEntry(id: meetingID, startedAt: Date(), customTitle: "Acme Call", folderID: folder.id)
        )
        XCTAssertEqual(saved, true)

        let orgStore = OrganizationStore(fileURL: orgURL)
        _ = try orgStore.addRule(folderId: folder.id, kind: .company, value: "co_dom_acme.com")
        orgStore.recordAutoFiled([(itemID: meetingID.uuidString, reason: "rule")])

        let tags = TagStore(fileURL: nil)
        let sidebarOrder = SidebarOrderStore(fileURL: nil)
        var assigner: DataStoreMeetingFolderAssigner? = DataStoreMeetingFolderAssigner(dataStore: store!, meetingFolderStore: folders)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: foldersDir.path)

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": folder.id],
            folders: folders,
            assigner: assigner!,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.renameFolder",
            params: ["folderId": folder.id, "name": "Renamed Clients"],
            folders: folders,
            assigner: assigner!,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        XCTAssertEqual(folders.folder(for: folder.id)?.name, "Clients")
        XCTAssertEqual(orgStore.state.rules.count, 1)
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[meetingID.uuidString], "rule")
        XCTAssertEqual(store?.meetingEntry(id: meetingID)?.folderID, folder.id)

        assigner = nil
        store = nil

        let reopenedFolders = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertEqual(reopenedFolders.folder(for: folder.id)?.name, "Clients")
        let reopenedOrg = OrganizationStore(fileURL: orgURL)
        XCTAssertEqual(reopenedOrg.state.rules.count, 1)
        XCTAssertEqual(reopenedOrg.state.rules.first?.folderId, folder.id)
        XCTAssertEqual(reopenedOrg.state.filedByRuleMeetings[meetingID.uuidString], "rule")
        let reopenedStore = DataStore(storeURLOverride: storeURL)
        await reopenedStore.setup()
        XCTAssertTrue(reopenedStore.isReady)
        XCTAssertEqual(reopenedStore.meetingEntry(id: meetingID)?.folderID, folder.id)
    }

    func testFailedRollbackSurfacesRollbackFailedErrorInsteadOfSilentlyAbandoning() throws {
        // Subtest A: meetings.update fails both SwiftData save and orgStore rollback -> surfaces rollbackFailed while still rolling back entry & ledger.
        let baseTemp = FileManager.default.temporaryDirectory
        let foldersURL = baseTemp.appendingPathComponent("folders-rb-upd-\(UUID().uuidString).json")
        let ledgerURL = baseTemp.appendingPathComponent("ledger-rb-upd-\(UUID().uuidString).json")
        let orgDir = baseTemp.appendingPathComponent("org-rb-upd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: foldersURL)
            try? FileManager.default.removeItem(at: ledgerURL)
            try? FileManager.default.removeItem(at: orgDir)
        }

        let orgStore = OrganizationStore(fileURL: orgDir.appendingPathComponent("organization.json"))
        let folders = MeetingFolderStore(storageURL: foldersURL)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        let meetingID = UUID()
        orgStore.recordAutoFiled([(itemID: meetingID.uuidString, reason: "rule")])

        let entry = MeetingEntry(
            id: meetingID,
            startedAt: Date(),
            customTitle: "Original",
            userNotes: "Keep",
            postMeetingNotes: "Post",
            folderID: "f1",
            isPinned: false
        )

        var orgChangedCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: .organizationChanged,
            object: nil,
            queue: nil
        ) { _ in
            orgChangedCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        XCTAssertThrowsError(try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: [
                "customTitle": "Changed",
                "userNotes": "New notes",
                "postMeetingNotes": "New post",
                "pinned": true,
                "folderId": "f2",
            ],
            meetingFolderStore: folders,
            dataStore: DataStore(),
            ledger: ledger,
            orgStore: orgStore,
            save: {
                try? FileManager.default.removeItem(at: orgDir)
                try? Data("blocker".utf8).write(to: orgDir)
                return false
            }
        )) {
            XCTAssertEqual($0 as? OrganizationError, .rollbackFailed("organization state"))
        }
        XCTAssertEqual(entry.customTitle, "Original")
        XCTAssertEqual(entry.userNotes, "Keep")
        XCTAssertEqual(entry.postMeetingNotes, "Post")
        XCTAssertEqual(entry.isPinned, false)
        XCTAssertEqual(entry.folderID, "f1")
        XCTAssertFalse(ledger.handled.contains(meetingID.uuidString), "ledger rollback must still execute when orgStore rollback fails")
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(meetingID.uuidString))
        XCTAssertGreaterThanOrEqual(orgChangedCount, 1)

        // Subtest B: org.deleteFolder fails both clearFolderAssignments and orgStore rollback -> surfaces rollbackFailed while still rolling back folders.
        let foldersURLB = baseTemp.appendingPathComponent("folders-rb-del-\(UUID().uuidString).json")
        let orgDirB = baseTemp.appendingPathComponent("org-rb-del-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: foldersURLB)
            try? FileManager.default.removeItem(at: orgDirB)
        }

        let foldersB = MeetingFolderStore(storageURL: foldersURLB)
        let folder = try foldersB.addFolderOrThrow(name: "Acme")
        let orgStoreB = OrganizationStore(fileURL: orgDirB.appendingPathComponent("organization.json"))
        _ = try orgStoreB.addRule(folderId: folder.id, kind: .company, value: "co_dom_acme.com")
        orgStoreB.recordAutoFiled([(itemID: "m1", reason: "rule")])

        let assignerB = FakeFolderAssigner(meetings: ["m1"])
        try assignerB.assign(folderID: folder.id, toMeeting: "m1")
        assignerB.failClearFolderAssignments = true
        assignerB.onBeforeClearFailure = {
            try? FileManager.default.removeItem(at: orgDirB)
            try? Data("blocker".utf8).write(to: orgDirB)
        }

        var orgChangedCountB = 0
        let tokenB = NotificationCenter.default.addObserver(
            forName: .organizationChanged,
            object: nil,
            queue: nil
        ) { _ in
            orgChangedCountB += 1
        }
        defer { NotificationCenter.default.removeObserver(tokenB) }

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": folder.id],
            folders: foldersB,
            assigner: assignerB,
            tags: TagStore(fileURL: nil),
            orgStore: orgStoreB,
            sidebarOrder: SidebarOrderStore(fileURL: nil)
        )) {
            XCTAssertEqual($0 as? OrganizationError, .rollbackFailed("organization rules"))
        }
        XCTAssertNotNil(foldersB.folder(for: folder.id), "folder rollback must still execute when orgStore rollback fails")
        XCTAssertNotNil(MeetingFolderStore(storageURL: foldersURLB).folder(for: folder.id))
        XCTAssertEqual(assignerB.folderByMeeting["m1"], folder.id)
        XCTAssertGreaterThanOrEqual(orgChangedCountB, 1)
    }

    func testExplicitCompanyRemainsVisibleAfterUnlinkingLastMember() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-empty-co-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)

        let betaID = try XCTUnwrap(try orgStore.setPersonCompany(
            email: "ana@gmail.com",
            companyId: "co_custom_beta",
            companyName: "Beta"
        ))
        _ = try orgStore.setPersonCompany(email: "ana@gmail.com", companyId: nil)

        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 0, memo: 0),
            items: [],
            isRecording: false,
            recordingStartedAt: nil
        )
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore)

        let surviving = snap.companies.first { $0.id == betaID }
        XCTAssertNotNil(surviving, "explicitly created named company must remain visible after unlinking its last member")
        XCTAssertEqual(surviving?.name, "Beta")
        XCTAssertTrue(surviving?.domains.isEmpty == true)
        XCTAssertEqual(surviving?.count, 0)
        XCTAssertEqual(surviving?.people, 0)
    }

    func testCompanionFileSavedIsAtomicAcrossDismissalRuleAndAssignAndAllowsRetry() throws {
        let baseTemp = FileManager.default.temporaryDirectory

        // Subtest A: unwritable organization.json fails before assignment and rolls back new folder & ledger so exact retry succeeds.
        let foldersDir = baseTemp.appendingPathComponent("fs-folders-\(UUID().uuidString)", isDirectory: true)
        let ledgerURL = baseTemp.appendingPathComponent("fs-ledger-\(UUID().uuidString).json")
        let orgDir = baseTemp.appendingPathComponent("fs-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orgDir.path)
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: ledgerURL)
            try? FileManager.default.removeItem(at: orgDir)
        }

        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let orgURL = orgDir.appendingPathComponent("organization.json")
        let folders = MeetingFolderStore(storageURL: foldersURL)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        let orgStore = OrganizationStore(fileURL: orgURL)
        let assigner = FakeFolderAssigner(meetings: ["m1"])

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: orgDir.path)

        XCTAssertThrowsError(try WebUIBridge.applyFileSaved(
            meetingID: "m1",
            folderID: nil,
            newFolderName: "Acme",
            dismiss: false,
            createRuleCompanyId: "co_dom_acme.com",
            folders: folders,
            assigner: assigner,
            orgStore: orgStore,
            ledger: ledger
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        XCTAssertTrue(folders.folders.isEmpty)
        XCTAssertTrue(MeetingFolderStore(storageURL: foldersURL).folders.isEmpty)
        XCTAssertNil(assigner.folderByMeeting["m1"])
        XCTAssertTrue(ledger.handled.isEmpty)
        XCTAssertTrue(MeetingAutoFileLedger(storageURL: ledgerURL).handled.isEmpty)
        XCTAssertTrue(orgStore.state.dismissedFilingSuggestions.isEmpty)
        XCTAssertTrue(orgStore.state.rules.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orgDir.path)
        XCTAssertNoThrow(try WebUIBridge.applyFileSaved(
            meetingID: "m1",
            folderID: nil,
            newFolderName: "Acme",
            dismiss: false,
            createRuleCompanyId: "co_dom_acme.com",
            folders: folders,
            assigner: assigner,
            orgStore: orgStore,
            ledger: ledger
        ))

        let acme = try XCTUnwrap(folders.folders.first { $0.name == "Acme" })
        XCTAssertEqual(assigner.folderByMeeting["m1"], acme.id)
        XCTAssertEqual(orgStore.state.dismissedFilingSuggestions, ["m1"])
        XCTAssertEqual(orgStore.state.rules.count, 1)
        XCTAssertEqual(orgStore.state.rules.first?.folderId, acme.id)
        XCTAssertEqual(orgStore.state.rules.first?.value, "co_dom_acme.com")
        XCTAssertTrue(ledger.handled.contains("m1"))

        // Subtest B: assignment failure after ledger & orgStore writes rolls back folder, dismissal, rule, and ledger so exact retry succeeds.
        let foldersURL2 = baseTemp.appendingPathComponent("fs-folders2-\(UUID().uuidString).json")
        let ledgerURL2 = baseTemp.appendingPathComponent("fs-ledger2-\(UUID().uuidString).json")
        let orgURL2 = baseTemp.appendingPathComponent("fs-org2-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: foldersURL2)
            try? FileManager.default.removeItem(at: ledgerURL2)
            try? FileManager.default.removeItem(at: orgURL2)
        }

        let folders2 = MeetingFolderStore(storageURL: foldersURL2)
        let ledger2 = MeetingAutoFileLedger(storageURL: ledgerURL2)
        let orgStore2 = OrganizationStore(fileURL: orgURL2)
        let assigner2 = FakeFolderAssigner(meetings: ["m2"])
        assigner2.failAssign = true

        XCTAssertThrowsError(try WebUIBridge.applyFileSaved(
            meetingID: "m2",
            folderID: nil,
            newFolderName: "Globex",
            dismiss: false,
            createRuleCompanyId: "co_dom_globex.com",
            folders: folders2,
            assigner: assigner2,
            orgStore: orgStore2,
            ledger: ledger2
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        XCTAssertTrue(folders2.folders.isEmpty)
        XCTAssertTrue(MeetingFolderStore(storageURL: foldersURL2).folders.isEmpty)
        XCTAssertTrue(orgStore2.state.dismissedFilingSuggestions.isEmpty)
        XCTAssertTrue(orgStore2.state.rules.isEmpty)
        let reloadedOrg2 = OrganizationStore(fileURL: orgURL2)
        XCTAssertTrue(reloadedOrg2.state.dismissedFilingSuggestions.isEmpty)
        XCTAssertTrue(reloadedOrg2.state.rules.isEmpty)
        XCTAssertTrue(ledger2.handled.isEmpty)
        XCTAssertTrue(MeetingAutoFileLedger(storageURL: ledgerURL2).handled.isEmpty)
        XCTAssertNil(assigner2.folderByMeeting["m2"])

        assigner2.failAssign = false
        XCTAssertNoThrow(try WebUIBridge.applyFileSaved(
            meetingID: "m2",
            folderID: nil,
            newFolderName: "Globex",
            dismiss: false,
            createRuleCompanyId: "co_dom_globex.com",
            folders: folders2,
            assigner: assigner2,
            orgStore: orgStore2,
            ledger: ledger2
        ))

        let globex = try XCTUnwrap(folders2.folders.first { $0.name == "Globex" })
        XCTAssertEqual(assigner2.folderByMeeting["m2"], globex.id)
        XCTAssertEqual(orgStore2.state.dismissedFilingSuggestions, ["m2"])
        XCTAssertEqual(orgStore2.state.rules.first?.folderId, globex.id)
        XCTAssertTrue(ledger2.handled.contains("m2"))
    }

    func testTagStoreWriteFailurePropagatesThroughRPCWithoutMutatingMemoryOrNotifying() throws {
        let tagsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tags-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tagsDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tagsDir.path)
            try? FileManager.default.removeItem(at: tagsDir)
        }

        let tagsURL = tagsDir.appendingPathComponent("item-tags.json")
        let tags = TagStore(fileURL: tagsURL)
        tags.setTags(["deal", "q4"], for: "m1")
        tags.setTags(["q4"], for: "m2")

        var notified = false
        tags.onChange = { notified = true }

        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-tag-\(UUID().uuidString).json")
        )
        let assigner = FakeFolderAssigner(meetings: [])

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tagsDir.path)

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.renameTag",
            params: ["oldName": "q4", "newName": "enterprise"],
            folders: folders,
            assigner: assigner,
            tags: tags
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteTag",
            params: ["name": "deal"],
            folders: folders,
            assigner: assigner,
            tags: tags
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.setTags",
            params: ["itemId": "m1", "tags": ["urgent"]],
            folders: folders,
            assigner: assigner,
            tags: tags
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        let autoTag = WebUIBridge.applyAutoTag(
            itemId: "m1",
            title: "Hiring",
            text: "interview",
            appName: nil,
            bundleId: nil,
            url: nil,
            kind: "meeting",
            tags: tags
        )
        XCTAssertFalse(autoTag.ok)
        XCTAssertEqual(autoTag.tags, ["deal", "q4"])

        XCTAssertFalse(notified)
        XCTAssertEqual(tags.tags(for: "m1"), ["deal", "q4"])
        XCTAssertEqual(tags.tags(for: "m2"), ["q4"])
        XCTAssertEqual(TagStore(fileURL: tagsURL).tags(for: "m1"), ["deal", "q4"])
        XCTAssertEqual(TagStore(fileURL: tagsURL).tags(for: "m2"), ["q4"])
    }

    func testUnreadableOrganizationFileIsPreservedByHomeMigrationAndRecoversWhenReadable() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let storeDir = baseTemp.appendingPathComponent("org-unreadable-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("org-unreadable-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir = baseTemp.appendingPathComponent("org-unreadable-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        let orgURL = orgDir.appendingPathComponent("organization.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: orgDir)
            try? FileManager.default.removeItem(at: storeDir)
        }

        let seedOrg = OrganizationStore(fileURL: orgURL)
        try seedOrg.addCompanyDomain(companyId: "co_dom_acme.com", rawDomain: "acme.io")
        _ = try seedOrg.addRule(folderId: "f1", kind: .company, value: "co_dom_acme.com")
        try seedOrg.setSelf(email: "me@resonant.app", isSelf: true)
        XCTAssertFalse(seedOrg.state.hasMigratedBuiltInFolders)
        let expectedState = seedOrg.state

        let storeURL = storeDir.appendingPathComponent("Resonant.store")
        var store: DataStore? = DataStore(storeURLOverride: storeURL)
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)
        let saved = await store?.save(
            MeetingEntry(id: UUID(), startedAt: Date(), customTitle: "Customer Sync", folderID: "customers")
        )
        XCTAssertEqual(saved, true)

        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let folders = MeetingFolderStore(storageURL: foldersURL)

        // Lock ONLY organization.json while its directory remains writable.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: orgURL.path)

        let orgStore = OrganizationStore(fileURL: orgURL)
        XCTAssertEqual(orgStore.state, OrganizationStore.State())

        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(dataStore: store!, folders: folders, orgStore: orgStore)
        XCTAssertThrowsError(try orgStore.addRule(folderId: "f1", kind: .company, value: "co_dom_globex.com")) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertNil(folders.folder(for: "customers"), "migration must abort before mutating folders when organization.json is unreadable")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)
        XCTAssertEqual(OrganizationStore(fileURL: orgURL).state, expectedState, "original organization.json must remain intact")

        // Re-running Home migration on the SAME orgStore instance reloads state and marks migration complete.
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(dataStore: store!, folders: folders, orgStore: orgStore)
        XCTAssertTrue(orgStore.state.hasMigratedBuiltInFolders)
        XCTAssertEqual(orgStore.state.companies, expectedState.companies)
        XCTAssertEqual(orgStore.state.rules, expectedState.rules)
        XCTAssertEqual(orgStore.state.selfEmails, expectedState.selfEmails)
        XCTAssertEqual(folders.folder(for: "customers")?.name, "Customers")

        let reopened = OrganizationStore(fileURL: orgURL)
        XCTAssertTrue(reopened.state.hasMigratedBuiltInFolders)
        XCTAssertEqual(reopened.state.companies, expectedState.companies)
        XCTAssertEqual(reopened.state.rules, expectedState.rules)
        XCTAssertEqual(reopened.state.selfEmails, expectedState.selfEmails)

        store = nil
    }

    func testRepairFollowedByDownstreamSaveFailurePreservesRepairedStateOnRollback() throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let tempDir = baseTemp.appendingPathComponent("repair-rb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let orgURL = tempDir.appendingPathComponent("organization.json")
        let ledgerURL = tempDir.appendingPathComponent("meeting-autofile.json")
        let foldersURL = tempDir.appendingPathComponent("meeting-folders.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let meetingID = UUID()
        let seedOrg = OrganizationStore(fileURL: orgURL)
        try seedOrg.addCompanyDomain(companyId: "co_dom_acme.com", rawDomain: "acme.io")
        _ = try seedOrg.addRule(folderId: "f1", kind: .company, value: "co_dom_acme.com")
        seedOrg.recordAutoFiled([(itemID: meetingID.uuidString, reason: "rule")])
        let expectedOrgState = seedOrg.state

        let seedLedger = MeetingAutoFileLedger(storageURL: ledgerURL)
        try seedLedger.markHandledOrThrow(["earlier-meeting"])

        let seedFolders = MeetingFolderStore(storageURL: foldersURL)
        _ = try seedFolders.addFolderOrThrow(name: "My Custom")

        // Subtest A: files unreadable at init -> repaired before applyMeetingUpdate -> save failure preserves repaired disk state.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: orgURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ledgerURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: foldersURL.path)

        let orgStore = OrganizationStore(fileURL: orgURL)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        let folders = MeetingFolderStore(storageURL: foldersURL)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)

        let entry = MeetingEntry(id: meetingID, startedAt: Date(), customTitle: "Call", folderID: "f1")
        XCTAssertThrowsError(try WebUIBridge.applyMeetingUpdate(
            entry: entry,
            params: ["folderId": "f2"],
            meetingFolderStore: folders,
            dataStore: DataStore(),
            ledger: ledger,
            orgStore: orgStore,
            save: { false }
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(entry.folderID, "f1")
        XCTAssertEqual(orgStore.state, expectedOrgState)
        XCTAssertEqual(OrganizationStore(fileURL: orgURL).state, expectedOrgState)
        XCTAssertEqual(ledger.handled, Set(["earlier-meeting"]))
        XCTAssertEqual(MeetingAutoFileLedger(storageURL: ledgerURL).handled, Set(["earlier-meeting"]))

        // Subtest B: files unreadable at init -> repaired before applyFileSaved -> assign failure preserves repaired state.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: orgURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ledgerURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: foldersURL.path)

        let orgStoreB = OrganizationStore(fileURL: orgURL)
        let ledgerB = MeetingAutoFileLedger(storageURL: ledgerURL)
        let foldersB = MeetingFolderStore(storageURL: foldersURL)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)

        let assigner = FakeFolderAssigner(meetings: ["m1"])
        assigner.failAssign = true
        XCTAssertThrowsError(try WebUIBridge.applyFileSaved(
            meetingID: "m1",
            folderID: nil,
            newFolderName: "NewProject",
            dismiss: false,
            createRuleCompanyId: "co_dom_globex.com",
            folders: foldersB,
            assigner: assigner,
            orgStore: orgStoreB,
            ledger: ledgerB
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(foldersB.folders.map(\.name), ["My Custom"])
        XCTAssertEqual(MeetingFolderStore(storageURL: foldersURL).folders.map(\.name), ["My Custom"])
        XCTAssertEqual(orgStoreB.state, expectedOrgState)
        XCTAssertEqual(OrganizationStore(fileURL: orgURL).state, expectedOrgState)
        XCTAssertEqual(ledgerB.handled, Set(["earlier-meeting"]))
        XCTAssertEqual(MeetingAutoFileLedger(storageURL: ledgerURL).handled, Set(["earlier-meeting"]))
    }

    func testAutoFileRefusesToRefileWhenLedgerIsUnreadableAndHonorsHandledAfterRepair() throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let ledgerURL = baseTemp.appendingPathComponent("autofile-guard-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURL.path)
            try? FileManager.default.removeItem(at: ledgerURL)
        }

        let seedLedger = MeetingAutoFileLedger(storageURL: ledgerURL)
        try seedLedger.markHandledOrThrow(["M1"])

        let folders = MeetingFolderStore(
            storageURL: baseTemp.appendingPathComponent("folders-af-guard-\(UUID().uuidString).json")
        )
        let acme = try folders.addFolderOrThrow(name: "Acme")
        let orgStore = OrganizationStore(fileURL: nil)
        _ = try orgStore.addRule(folderId: acme.id, kind: .company, value: "co_dom_acme.com")

        func makeMeeting(_ id: String) -> WebUIBridge.Item {
            WebUIBridge.Item(
                id: id,
                kind: "meeting",
                title: "Acme Sync \(id)",
                text: "",
                date: "2026-11-26T10:00:00Z",
                appName: "Zoom",
                bundleId: nil,
                url: nil,
                durationSeconds: 600,
                wordCount: 50,
                people: [MeetingPerson(name: "Ana", email: "ana@acme.com")]
            )
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ledgerURL.path)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        XCTAssertTrue(ledger.handled.isEmpty)

        var snapLocked = WebUIBridge.HomeSnapshot(
            firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 1, memo: 0),
            items: [makeMeeting("M1")], isRecording: false, recordingStartedAt: nil
        )
        var lockedAssignCalls = 0
        let filedLocked = WebUIBridge.autoFile(&snapLocked, folders: folders.folders, userEmail: nil, orgStore: orgStore, ledger: ledger) { _, _ in
            lockedAssignCalls += 1
            return true
        }
        XCTAssertEqual(filedLocked, 0)
        XCTAssertEqual(lockedAssignCalls, 0)
        XCTAssertTrue(snapLocked.items[0].folderIds.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURL.path)
        var snapRepaired = WebUIBridge.HomeSnapshot(
            firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 2, memo: 0),
            items: [makeMeeting("M1"), makeMeeting("M2")], isRecording: false, recordingStartedAt: nil
        )
        var assignedIDs: [String] = []
        let filedRepaired = WebUIBridge.autoFile(&snapRepaired, folders: folders.folders, userEmail: nil, orgStore: orgStore, ledger: ledger) { itemID, _ in
            assignedIDs.append(itemID)
            return true
        }
        XCTAssertEqual(filedRepaired, 1)
        XCTAssertEqual(assignedIDs, ["M2"])
        XCTAssertTrue(snapRepaired.items[0].folderIds.isEmpty, "previously unfiled M1 must remain unfiled after ledger recovers")
        XCTAssertEqual(snapRepaired.items[1].folderIds, [acme.id])
        XCTAssertTrue(ledger.handled.contains("M1"))
        XCTAssertTrue(ledger.handled.contains("M2"))
    }

    func testApplyFileSavedWithUnreadableOrgOrLedgerDoesNotCreateOrphanFolderOnDisk() throws {
        let baseTemp = FileManager.default.temporaryDirectory

        // Case A: unreadable organization.json (0o000) fails before creating new folder on disk, and retry succeeds once readable.
        let dirA = baseTemp.appendingPathComponent("fs-unreadable-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        let foldersURLA = dirA.appendingPathComponent("meeting-folders.json")
        let orgURLA = dirA.appendingPathComponent("organization.json")
        let ledgerURLA = dirA.appendingPathComponent("meeting-autofile.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURLA.path)
            try? FileManager.default.removeItem(at: dirA)
        }

        let seedOrgA = OrganizationStore(fileURL: orgURLA)
        try seedOrgA.dismissFilingSuggestion(meetingId: "earlier-id")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: orgURLA.path)

        let orgStoreA = OrganizationStore(fileURL: orgURLA)
        let foldersA = MeetingFolderStore(storageURL: foldersURLA)
        let ledgerA = MeetingAutoFileLedger(storageURL: ledgerURLA)
        let assignerA = FakeFolderAssigner(meetings: ["m1"])

        XCTAssertThrowsError(try WebUIBridge.applyFileSaved(
            meetingID: "m1",
            folderID: nil,
            newFolderName: "Acme",
            dismiss: false,
            createRuleCompanyId: "co_dom_acme.com",
            folders: foldersA,
            assigner: assignerA,
            orgStore: orgStoreA,
            ledger: ledgerA
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertTrue(foldersA.folders.isEmpty)
        XCTAssertTrue(MeetingFolderStore(storageURL: foldersURLA).folders.isEmpty)
        XCTAssertNil(assignerA.folderByMeeting["m1"])

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURLA.path)
        XCTAssertNoThrow(try WebUIBridge.applyFileSaved(
            meetingID: "m1",
            folderID: nil,
            newFolderName: "Acme",
            dismiss: false,
            createRuleCompanyId: "co_dom_acme.com",
            folders: foldersA,
            assigner: assignerA,
            orgStore: orgStoreA,
            ledger: ledgerA
        ))
        let acme = try XCTUnwrap(foldersA.folders.first { $0.name == "Acme" })
        XCTAssertEqual(assignerA.folderByMeeting["m1"], acme.id)

        // Case B: unreadable meeting-autofile.json (0o000) fails before creating new folder on disk, and retry succeeds once readable.
        let dirB = baseTemp.appendingPathComponent("fs-unreadable-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let foldersURLB = dirB.appendingPathComponent("meeting-folders.json")
        let orgURLB = dirB.appendingPathComponent("organization.json")
        let ledgerURLB = dirB.appendingPathComponent("meeting-autofile.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURLB.path)
            try? FileManager.default.removeItem(at: dirB)
        }

        let seedLedgerB = MeetingAutoFileLedger(storageURL: ledgerURLB)
        try seedLedgerB.markHandledOrThrow(["earlier-id"])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: ledgerURLB.path)

        let ledgerB = MeetingAutoFileLedger(storageURL: ledgerURLB)
        let foldersB = MeetingFolderStore(storageURL: foldersURLB)
        let orgStoreB = OrganizationStore(fileURL: orgURLB)
        let assignerB = FakeFolderAssigner(meetings: ["m2"])

        XCTAssertThrowsError(try WebUIBridge.applyFileSaved(
            meetingID: "m2",
            folderID: nil,
            newFolderName: "Globex",
            dismiss: false,
            createRuleCompanyId: nil,
            folders: foldersB,
            assigner: assignerB,
            orgStore: orgStoreB,
            ledger: ledgerB
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertTrue(foldersB.folders.isEmpty)
        XCTAssertTrue(MeetingFolderStore(storageURL: foldersURLB).folders.isEmpty)
        XCTAssertNil(assignerB.folderByMeeting["m2"])

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: ledgerURLB.path)
        XCTAssertNoThrow(try WebUIBridge.applyFileSaved(
            meetingID: "m2",
            folderID: nil,
            newFolderName: "Globex",
            dismiss: false,
            createRuleCompanyId: nil,
            folders: foldersB,
            assigner: assignerB,
            orgStore: orgStoreB,
            ledger: ledgerB
        ))
        let globex = try XCTUnwrap(foldersB.folders.first { $0.name == "Globex" })
        XCTAssertEqual(assignerB.folderByMeeting["m2"], globex.id)
    }

    func testSavedMeetingAutoFileReloadsRepairedExclusionsBeforePlanning() throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let tempDir = baseTemp.appendingPathComponent("saved-af-excl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let foldersURL = tempDir.appendingPathComponent("meeting-folders.json")
        let orgURL = tempDir.appendingPathComponent("organization.json")
        let ledgerURL = tempDir.appendingPathComponent("meeting-autofile.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let folders = MeetingFolderStore(storageURL: foldersURL)
        let acme = try folders.addFolderOrThrow(name: "Acme")
        let seedOrg = OrganizationStore(fileURL: orgURL)
        _ = try seedOrg.addRule(folderId: acme.id, kind: .company, value: "co_dom_acme.com")
        _ = try seedOrg.setPersonCompany(email: "cara@acme.com", companyId: nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: orgURL.path)
        let orgStore = OrganizationStore(fileURL: orgURL)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        XCTAssertTrue(orgStore.excludedEmails().isEmpty)

        // Repair file before planning a saved meeting.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orgURL.path)

        let excludedPlan = WebUIBridge.planSavedMeetingAutoFile(
            entryID: "m-excluded",
            title: "Chat with Cara",
            date: "2026-11-26T10:00:00Z",
            calendarEventID: nil,
            people: [MeetingPerson(name: "Cara", email: "cara@acme.com")],
            feedMeetings: [],
            userEmail: nil,
            detectedSelfEmails: [],
            folderStore: folders,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertNil(excludedPlan, "repaired exclusion must prevent company rule from filing Cara's meeting")

        let matchingPlan = WebUIBridge.planSavedMeetingAutoFile(
            entryID: "m-match",
            title: "Chat with Ana",
            date: "2026-11-26T11:00:00Z",
            calendarEventID: nil,
            people: [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            feedMeetings: [],
            userEmail: nil,
            detectedSelfEmails: [],
            folderStore: folders,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertEqual(matchingPlan?.folderID, acme.id)
    }

    func testFeedManagerReloadThenRecordMeetingDeduplicatesAndSavedFilingDoesNotCrash() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let tempDir = baseTemp.appendingPathComponent("feed-dedupe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let foldersURL = tempDir.appendingPathComponent("meeting-folders.json")
        let orgURL = tempDir.appendingPathComponent("organization.json")

        var store: DataStore? = DataStore(storeURLOverride: storeURL)
        defer { store = nil }
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let folders = MeetingFolderStore(storageURL: foldersURL)
        let acme = try folders.addFolderOrThrow(name: "Acme")
        let orgStore = OrganizationStore(fileURL: orgURL)

        let siblingEntry = MeetingEntry(
            id: UUID(),
            startedAt: Date().addingTimeInterval(-3600),
            customTitle: "Prior Acme Sync",
            attendeeNamesJSON: encodeJSONStringArray(["Ana"]),
            attendeeEmailsJSON: encodeJSONStringArray(["ana@acme.com"]),
            folderID: acme.id
        )
        let savedID = UUID()
        let savedEntry = MeetingEntry(
            id: savedID,
            startedAt: Date(),
            customTitle: "Acme Sync",
            attendeeNamesJSON: encodeJSONStringArray(["Ana"]),
            attendeeEmailsJSON: encodeJSONStringArray(["ana@acme.com"])
        )
        let savedSibling = await store?.save(siblingEntry)
        let savedMain = await store?.save(savedEntry)
        XCTAssertEqual(savedSibling, true)
        XCTAssertEqual(savedMain, true)

        // Simulate a feed reload picking up the committed meeting before AppState calls feedManager.record(entry).
        let feedManager = FeedManager()
        await feedManager.load(from: store!)
        XCTAssertEqual(feedManager.items.filter { $0.id == savedID }.count, 1)

        savedEntry.customTitle = "Acme Sync Final"
        feedManager.record(savedEntry)

        let matchingItems = feedManager.items.filter { $0.id == savedID }
        XCTAssertEqual(matchingItems.count, 1, "record(_:) must replace an already-reloaded meeting instead of duplicating its ID")
        XCTAssertEqual(matchingItems.first?.text, "Acme Sync Final")

        let feedMeetings = WebUIBridge.items(from: feedManager.items).filter { $0.kind == "meeting" }
        XCTAssertEqual(feedMeetings.filter { $0.id == savedID.uuidString }.count, 1)

        let hasSuggestion = WebUIBridge.hasSavedMeetingFilingSuggestion(
            entryID: savedEntry.id.uuidString,
            folderID: savedEntry.folderID,
            title: savedEntry.displayTitle,
            people: MeetingPerson.pair(names: savedEntry.attendeeNames, emails: savedEntry.attendeeEmails),
            feedMeetings: feedMeetings,
            userEmail: "me@resonant.app",
            folderStore: folders,
            orgStore: orgStore
        )
        XCTAssertTrue(hasSuggestion)

        store = nil
    }

    func testHomeRefreshAfterRepairingFolderFileWithMigrationCompleteRestoresProjectsAndBatchAutoFiles() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let tempDir = baseTemp.appendingPathComponent("home-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let foldersURL = tempDir.appendingPathComponent("meeting-folders.json")
        let orgURL = tempDir.appendingPathComponent("organization.json")
        let tagsURL = tempDir.appendingPathComponent("item-tags.json")
        let sidebarURL = tempDir.appendingPathComponent("sidebar-order.json")
        let ledgerURL = tempDir.appendingPathComponent("meeting-autofile.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tagsURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sidebarURL.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        var store: DataStore? = DataStore(storeURLOverride: storeURL)
        defer { store = nil }
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let meetingID = UUID()
        let seedFolders = MeetingFolderStore(storageURL: foldersURL)
        let acme = try seedFolders.addFolderOrThrow(name: "Acme")

        let seedOrg = OrganizationStore(fileURL: orgURL)
        _ = try seedOrg.addRule(folderId: acme.id, kind: .company, value: "co_dom_acme.com")
        try seedOrg.markMigratedBuiltInFoldersOrThrow()

        let seedTags = TagStore(fileURL: tagsURL)
        try seedTags.setTagsOrThrow(["q4"], for: meetingID.uuidString)

        let seedSidebar = SidebarOrderStore(fileURL: sidebarURL)
        try seedSidebar.update(section: .folders, sort: .recent, order: nil)

        let meetingEntry = MeetingEntry(
            id: meetingID,
            startedAt: Date(),
            customTitle: "Acme Call",
            attendeeNamesJSON: encodeJSONStringArray(["Ana"]),
            attendeeEmailsJSON: encodeJSONStringArray(["ana@acme.com"])
        )
        let saved = await store?.save(meetingEntry)
        XCTAssertEqual(saved, true)

        let feedManager = FeedManager()
        await feedManager.load(from: store!)

        // Simulate startup failure reading folders, tags, and sidebar order after built-in migration is already complete.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: foldersURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: tagsURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sidebarURL.path)

        let folders = MeetingFolderStore(storageURL: foldersURL)
        let orgStore = OrganizationStore(fileURL: orgURL)
        let tags = TagStore(fileURL: tagsURL)
        let sidebarOrder = SidebarOrderStore(fileURL: sidebarURL)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)

        XCTAssertTrue(orgStore.state.hasMigratedBuiltInFolders)
        XCTAssertTrue(folders.folders.isEmpty)
        XCTAssertTrue(tags.allTags().isEmpty)
        XCTAssertEqual(sidebarOrder.snapshot.sort.folders, .az)

        func makeSnapshot() -> WebUIBridge.HomeSnapshot {
            WebUIBridge.HomeSnapshot(
                firstName: nil,
                wordsToday: 0,
                counts: .init(dictation: 0, meeting: 1, memo: 0),
                items: WebUIBridge.items(from: feedManager.items),
                isRecording: false,
                recordingStartedAt: nil
            )
        }

        func runRefresh(_ snapshot: inout WebUIBridge.HomeSnapshot) async -> Int {
            var pending: [MeetingEntry] = []
            return await WebUIBridge.finalizeHomeSnapshot(
                &snapshot,
                dataStore: store!,
                folders: folders,
                tags: tags,
                userEmail: "me@resonant.app",
                orgStore: orgStore,
                sidebarOrder: sidebarOrder,
                ledger: ledger,
                allItemDates: WebUIBridge.itemDatesByID(from: feedManager.items)
            ) { itemID, folderID in
                guard let uuid = UUID(uuidString: itemID),
                      let entry = store?.meetingEntry(id: uuid),
                      entry.folderID == nil else {
                    return false
                }
                folders.assign(folderID: folderID, to: entry)
                pending.append(entry)
                return true
            } commit: {
                if store?.saveChanges() == true { return true }
                pending.forEach { $0.folderID = nil }
                pending.removeAll()
                return false
            } rollback: {
                pending.forEach { $0.folderID = nil }
                pending.removeAll()
            }
        }

        var firstSnapshot = makeSnapshot()
        let firstFiled = await runRefresh(&firstSnapshot)
        XCTAssertEqual(firstFiled, 0)
        XCTAssertTrue(firstSnapshot.folders.isEmpty)
        XCTAssertTrue(firstSnapshot.tags.isEmpty)
        XCTAssertEqual(firstSnapshot.sidebarOrder?.sort.folders, .az)
        XCTAssertTrue(firstSnapshot.items.first?.folderIds.isEmpty == true)
        XCTAssertTrue(ledger.handled.isEmpty)
        XCTAssertNil(store?.meetingEntry(id: meetingID)?.folderID)

        // Repair the files on disk and run a second Home refresh with built-in migration already complete.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tagsURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sidebarURL.path)

        var secondSnapshot = makeSnapshot()
        let secondFiled = await runRefresh(&secondSnapshot)
        XCTAssertEqual(secondFiled, 1)
        XCTAssertEqual(secondSnapshot.folders.map(\.id), [acme.id])
        XCTAssertEqual(secondSnapshot.folders.first?.count, 1)
        XCTAssertEqual(secondSnapshot.items.first?.folderIds, [acme.id])
        XCTAssertEqual(secondSnapshot.items.first?.filedReason, "rule")
        XCTAssertEqual(secondSnapshot.tags.map(\.name), ["q4"])
        XCTAssertEqual(secondSnapshot.items.first?.tags, ["q4"])
        XCTAssertEqual(secondSnapshot.sidebarOrder?.sort.folders, .recent)
        XCTAssertTrue(ledger.handled.contains(meetingID.uuidString))
        XCTAssertEqual(store?.meetingEntry(id: meetingID)?.folderID, acme.id)

        store = nil
    }

    func testApplyAutoTagReloadsRepairedTagFileBeforeMergingAndPreservesManualTags() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("autotag-repair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tagsURL = tempDir.appendingPathComponent("item-tags.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tagsURL.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let seedTags = TagStore(fileURL: tagsURL)
        try seedTags.setTagsOrThrow(["ClientVIP"], for: "m1")

        // Lock item-tags.json before TagStore loads so initial read fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: tagsURL.path)
        let tags = TagStore(fileURL: tagsURL)
        XCTAssertTrue(tags.tags(for: "m1").isEmpty)

        let lockedResult = WebUIBridge.applyAutoTag(
            itemId: "m1",
            title: "Hiring Sync",
            text: "interview candidate",
            appName: nil,
            bundleId: nil,
            url: nil,
            kind: "meeting",
            tags: tags
        )
        XCTAssertFalse(lockedResult.ok)
        XCTAssertTrue(lockedResult.tags.isEmpty)

        // Repair the file and invoke auto-tag immediately without an intervening Home refresh.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tagsURL.path)
        let repairedResult = WebUIBridge.applyAutoTag(
            itemId: "m1",
            title: "Hiring Sync",
            text: "interview candidate",
            appName: nil,
            bundleId: nil,
            url: nil,
            kind: "meeting",
            tags: tags
        )
        XCTAssertTrue(repairedResult.ok)
        XCTAssertTrue(repairedResult.tags.contains("ClientVIP"), "repaired manual tag must be preserved during auto-tagging")
        XCTAssertTrue(repairedResult.tags.contains("hiring"), "topic auto-tag must also be added")
        XCTAssertEqual(TagStore(fileURL: tagsURL).tags(for: "m1"), repairedResult.tags)
    }

    func testDuplicateFolderIDsInStoredFileAreDeduplicatedWithoutCrashingHomeOrCompanion() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dup-folders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let foldersURL = tempDir.appendingPathComponent("meeting-folders.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let rawFolders = [
            MeetingFolder(id: "dup-acme", name: "Acme Primary"),
            MeetingFolder(id: "dup-acme", name: "Acme Duplicate"),
            MeetingFolder(id: "beta", name: "Beta"),
        ]
        try JSONEncoder().encode(rawFolders).write(to: foldersURL, options: [.atomic])

        let store = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertEqual(store.folders.map(\.id), ["dup-acme", "beta"])
        XCTAssertEqual(store.folder(for: "dup-acme")?.name, "Acme Primary")

        // Also verify recovery path through reloadIfLoadFailed() deduplicates duplicate folder IDs.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: foldersURL.path)
        let lockedStore = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertTrue(lockedStore.folders.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL.path)
        try lockedStore.reloadIfLoadFailed()
        XCTAssertEqual(lockedStore.folders.map(\.id), ["dup-acme", "beta"])

        let filedMeeting = WebUIBridge.Item(
            id: "m1",
            kind: "meeting",
            title: "Acme Sync",
            text: "",
            date: "2026-11-26T10:00:00Z",
            appName: "Zoom",
            bundleId: nil,
            url: nil,
            durationSeconds: 60,
            wordCount: 10,
            people: [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            folderIds: ["dup-acme"]
        )
        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 1, memo: 0),
            items: [filedMeeting],
            isRecording: false,
            recordingStartedAt: nil
        )
        // Exercise both deduplicated store folders and synthetic duplicate folder input without crashing.
        WebUIBridge.organize(&snap, folders: store.folders, tags: TagStore(fileURL: nil), userEmail: "me@resonant.app")
        XCTAssertEqual(snap.folders.map(\.id), ["dup-acme", "beta"])
        XCTAssertEqual(snap.companies.first?.name, "Acme")

        var syntheticSnap = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 1, memo: 0),
            items: [filedMeeting],
            isRecording: false,
            recordingStartedAt: nil
        )
        WebUIBridge.organize(&syntheticSnap, folders: rawFolders, tags: TagStore(fileURL: nil), userEmail: "me@resonant.app")
        XCTAssertEqual(syntheticSnap.companies.first?.name, "Acme")
    }

    func testAutoFileMetadataWriteFailureIsRecoverableWithoutLosingFilingReason() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let tempDir = baseTemp.appendingPathComponent("af-meta-fail-\(UUID().uuidString)", isDirectory: true)
        let orgDir = tempDir.appendingPathComponent("org-dir", isDirectory: true)
        let ledgerDir = tempDir.appendingPathComponent("ledger-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ledgerDir, withIntermediateDirectories: true)
        let storeURL = tempDir.appendingPathComponent("Resonant.store")
        let foldersURL = tempDir.appendingPathComponent("meeting-folders.json")
        let orgURL = orgDir.appendingPathComponent("organization.json")
        let tagsURL = tempDir.appendingPathComponent("item-tags.json")
        let sidebarURL = tempDir.appendingPathComponent("sidebar-order.json")
        let ledgerURL = ledgerDir.appendingPathComponent("meeting-autofile.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orgDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ledgerDir.path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        var store: DataStore? = DataStore(storeURLOverride: storeURL)
        defer { store = nil }
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let folders = MeetingFolderStore(storageURL: foldersURL)
        let acme = try folders.addFolderOrThrow(name: "Acme")
        let orgStore = OrganizationStore(fileURL: orgURL)
        _ = try orgStore.addRule(folderId: acme.id, kind: .company, value: "co_dom_acme.com")
        try orgStore.markMigratedBuiltInFoldersOrThrow()
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        let tags = TagStore(fileURL: tagsURL)
        let sidebarOrder = SidebarOrderStore(fileURL: sidebarURL)

        // Subtest A: saved-meeting auto-filing rolls back cleanly if writing organization.json fails, allowing exact retry once writable.
        let idA = UUID()
        let entryA = MeetingEntry(
            id: idA,
            startedAt: Date(),
            customTitle: "Saved Acme Call",
            attendeeNamesJSON: encodeJSONStringArray(["Ana"]),
            attendeeEmailsJSON: encodeJSONStringArray(["ana@acme.com"])
        )
        let savedA = await store?.save(entryA)
        XCTAssertEqual(savedA, true)

        let matchA = try XCTUnwrap(WebUIBridge.planSavedMeetingAutoFile(
            entryID: idA.uuidString,
            title: entryA.displayTitle,
            date: "2026-11-26T10:00:00Z",
            calendarEventID: nil,
            people: [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            feedMeetings: [],
            userEmail: "me@resonant.app",
            detectedSelfEmails: [],
            folderStore: folders,
            orgStore: orgStore,
            ledger: ledger
        ))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: orgDir.path)
        let committedWhenLocked = WebUIBridge.commitSavedMeetingAutoFile(
            entry: entryA,
            match: matchA,
            folderStore: folders,
            dataStore: store!,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertFalse(committedWhenLocked)
        XCTAssertNil(entryA.folderID)
        XCTAssertNil(store?.meetingEntry(id: idA)?.folderID)
        XCTAssertFalse(ledger.handled.contains(idA.uuidString))
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idA.uuidString))
        XCTAssertNil(orgStore.state.filedByRuleMeetings[idA.uuidString])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orgDir.path)
        let committedAfterRepair = WebUIBridge.commitSavedMeetingAutoFile(
            entry: entryA,
            match: matchA,
            folderStore: folders,
            dataStore: store!,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertTrue(committedAfterRepair)
        XCTAssertEqual(entryA.folderID, acme.id)
        XCTAssertEqual(store?.meetingEntry(id: idA)?.folderID, acme.id)
        XCTAssertTrue(ledger.handled.contains(idA.uuidString))
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[idA.uuidString], "rule")
        XCTAssertEqual(OrganizationStore(fileURL: orgURL).state.filedByRuleMeetings[idA.uuidString], "rule")

        // Subtest B: Home batch auto-filing leaves meeting unfiled when organization.json write fails, and succeeds with reason once writable.
        let idB = UUID()
        let entryB = MeetingEntry(
            id: idB,
            startedAt: Date().addingTimeInterval(60),
            customTitle: "Batch Acme Call",
            attendeeNamesJSON: encodeJSONStringArray(["Ben"]),
            attendeeEmailsJSON: encodeJSONStringArray(["ben@acme.com"])
        )
        let savedB = await store?.save(entryB)
        XCTAssertEqual(savedB, true)

        let feedManager = FeedManager()
        await feedManager.load(from: store!)

        func makeBatchSnapshot() -> WebUIBridge.HomeSnapshot {
            WebUIBridge.HomeSnapshot(
                firstName: nil,
                wordsToday: 0,
                counts: .init(dictation: 0, meeting: 2, memo: 0),
                items: WebUIBridge.items(from: feedManager.items),
                isRecording: false,
                recordingStartedAt: nil
            )
        }

        func runBatch(_ snapshot: inout WebUIBridge.HomeSnapshot) async -> Int {
            var pending: [MeetingEntry] = []
            return await WebUIBridge.finalizeHomeSnapshot(
                &snapshot,
                dataStore: store!,
                folders: folders,
                tags: tags,
                userEmail: "me@resonant.app",
                orgStore: orgStore,
                sidebarOrder: sidebarOrder,
                ledger: ledger,
                allItemDates: WebUIBridge.itemDatesByID(from: feedManager.items)
            ) { itemID, folderID in
                guard let uuid = UUID(uuidString: itemID),
                      let entry = store?.meetingEntry(id: uuid),
                      entry.folderID == nil else {
                    return false
                }
                folders.assign(folderID: folderID, to: entry)
                pending.append(entry)
                return true
            } commit: {
                if store?.saveChanges() == true { return true }
                pending.forEach { $0.folderID = nil }
                pending.removeAll()
                return false
            } rollback: {
                pending.forEach { $0.folderID = nil }
                pending.removeAll()
            }
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: orgDir.path)
        var lockedSnapshot = makeBatchSnapshot()
        let filedWhenLocked = await runBatch(&lockedSnapshot)
        XCTAssertEqual(filedWhenLocked, 0)
        let lockedItemB = try XCTUnwrap(lockedSnapshot.items.first { $0.id == idB.uuidString })
        XCTAssertTrue(lockedItemB.folderIds.isEmpty)
        XCTAssertNil(lockedItemB.filedReason)
        XCTAssertNil(store?.meetingEntry(id: idB)?.folderID)
        XCTAssertFalse(ledger.handled.contains(idB.uuidString))
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idB.uuidString))
        XCTAssertNil(orgStore.state.filedByRuleMeetings[idB.uuidString])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orgDir.path)
        var repairedSnapshot = makeBatchSnapshot()
        let filedAfterRepair = await runBatch(&repairedSnapshot)
        XCTAssertEqual(filedAfterRepair, 1)
        let repairedItemB = try XCTUnwrap(repairedSnapshot.items.first { $0.id == idB.uuidString })
        XCTAssertEqual(repairedItemB.folderIds, [acme.id])
        XCTAssertEqual(repairedItemB.filedReason, "rule")
        XCTAssertEqual(store?.meetingEntry(id: idB)?.folderID, acme.id)
        XCTAssertTrue(ledger.handled.contains(idB.uuidString))
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[idB.uuidString], "rule")
        XCTAssertEqual(OrganizationStore(fileURL: orgURL).state.filedByRuleMeetings[idB.uuidString], "rule")

        // Subtest C: interrupted SwiftData save after writing orgStore metadata leaves ledger unmarked so Home retries and completes filing.
        let idC = UUID()
        let entryC = MeetingEntry(
            id: idC,
            startedAt: Date().addingTimeInterval(120),
            customTitle: "Interrupted Save Acme Call",
            attendeeNamesJSON: encodeJSONStringArray(["Cara"]),
            attendeeEmailsJSON: encodeJSONStringArray(["cara@acme.com"])
        )
        let savedC = await store?.save(entryC)
        XCTAssertEqual(savedC, true)

        let matchC = try XCTUnwrap(WebUIBridge.planSavedMeetingAutoFile(
            entryID: idC.uuidString,
            title: entryC.displayTitle,
            date: "2026-11-26T10:02:00Z",
            calendarEventID: nil,
            people: [MeetingPerson(name: "Cara", email: "cara@acme.com")],
            feedMeetings: [],
            userEmail: "me@resonant.app",
            detectedSelfEmails: [],
            folderStore: folders,
            orgStore: orgStore,
            ledger: ledger
        ))

        let interruptedCommit = WebUIBridge.commitSavedMeetingAutoFile(
            entry: entryC,
            match: matchC,
            folderStore: folders,
            dataStore: store!,
            orgStore: orgStore,
            ledger: ledger,
            save: {
                // Force restoreState to fail as well, simulating process exit before rollback completes.
                try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: orgDir.path)
                return false
            }
        )
        XCTAssertFalse(interruptedCommit)
        XCTAssertNil(entryC.folderID)
        XCTAssertNil(store?.meetingEntry(id: idC)?.folderID)
        XCTAssertFalse(ledger.handled.contains(idC.uuidString))
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idC.uuidString))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: orgDir.path)
        await feedManager.load(from: store!)
        var interruptedRetrySnapshot = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 3, memo: 0),
            items: WebUIBridge.items(from: feedManager.items),
            isRecording: false,
            recordingStartedAt: nil
        )
        let filedAfterInterruption = await runBatch(&interruptedRetrySnapshot)
        XCTAssertEqual(filedAfterInterruption, 1)
        let retriedItemC = try XCTUnwrap(interruptedRetrySnapshot.items.first { $0.id == idC.uuidString })
        XCTAssertEqual(retriedItemC.folderIds, [acme.id])
        XCTAssertEqual(retriedItemC.filedReason, "rule")
        XCTAssertEqual(store?.meetingEntry(id: idC)?.folderID, acme.id)
        XCTAssertTrue(ledger.handled.contains(idC.uuidString))

        // Subtest D: failed/interrupted ledger write after orgStore + SwiftData commit reconciles on next Home refresh.
        let idD = UUID()
        let entryD = MeetingEntry(
            id: idD,
            startedAt: Date().addingTimeInterval(180),
            customTitle: "Ledger Fail Acme Call",
            attendeeNamesJSON: encodeJSONStringArray(["Dan"]),
            attendeeEmailsJSON: encodeJSONStringArray(["dan@acme.com"])
        )
        let savedD = await store?.save(entryD)
        XCTAssertEqual(savedD, true)

        let matchD = try XCTUnwrap(WebUIBridge.planSavedMeetingAutoFile(
            entryID: idD.uuidString,
            title: entryD.displayTitle,
            date: "2026-11-26T10:03:00Z",
            calendarEventID: nil,
            people: [MeetingPerson(name: "Dan", email: "dan@acme.com")],
            feedMeetings: [],
            userEmail: "me@resonant.app",
            detectedSelfEmails: [],
            folderStore: folders,
            orgStore: orgStore,
            ledger: ledger
        ))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ledgerDir.path)
        let committedWithLockedLedger = WebUIBridge.commitSavedMeetingAutoFile(
            entry: entryD,
            match: matchD,
            folderStore: folders,
            dataStore: store!,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertTrue(committedWithLockedLedger)
        XCTAssertEqual(entryD.folderID, acme.id)
        XCTAssertEqual(store?.meetingEntry(id: idD)?.folderID, acme.id)
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[idD.uuidString], "rule")
        XCTAssertFalse(ledger.handled.contains(idD.uuidString))
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idD.uuidString))

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ledgerDir.path)
        await feedManager.load(from: store!)
        var reconcileSnapshot = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 4, memo: 0),
            items: WebUIBridge.items(from: feedManager.items),
            isRecording: false,
            recordingStartedAt: nil
        )
        let reconciledBatchFiled = await runBatch(&reconcileSnapshot)
        XCTAssertEqual(reconciledBatchFiled, 0)
        XCTAssertTrue(ledger.handled.contains(idD.uuidString))
        XCTAssertTrue(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idD.uuidString))

        // Subtest E: deleting a project before Home reconciles backfills missing ledger entries, rolls back cleanly on failure, and blocks re-filing under another active rule.
        let backup = try folders.addFolderOrThrow(name: "Backup")
        _ = try orgStore.addRule(folderId: backup.id, kind: .titleContains, value: "DeleteBeforeHome")

        let idE = UUID()
        let entryE = MeetingEntry(
            id: idE,
            startedAt: Date().addingTimeInterval(240),
            customTitle: "DeleteBeforeHome Acme",
            attendeeNamesJSON: encodeJSONStringArray(["Eve"]),
            attendeeEmailsJSON: encodeJSONStringArray(["eve@acme.com"])
        )
        let savedE = await store?.save(entryE)
        XCTAssertEqual(savedE, true)

        let matchE = try XCTUnwrap(WebUIBridge.planSavedMeetingAutoFile(
            entryID: idE.uuidString,
            title: entryE.displayTitle,
            date: "2026-11-26T10:04:00Z",
            calendarEventID: nil,
            people: [MeetingPerson(name: "Eve", email: "eve@acme.com")],
            feedMeetings: [],
            userEmail: "me@resonant.app",
            detectedSelfEmails: [],
            folderStore: folders,
            orgStore: orgStore,
            ledger: ledger
        ))
        XCTAssertEqual(matchE.folderID, acme.id)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ledgerDir.path)
        let committedE = WebUIBridge.commitSavedMeetingAutoFile(
            entry: entryE,
            match: matchE,
            folderStore: folders,
            dataStore: store!,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertTrue(committedE)
        XCTAssertEqual(entryE.folderID, acme.id)
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[idE.uuidString], "rule")
        XCTAssertFalse(ledger.handled.contains(idE.uuidString))

        let assignerE = DataStoreMeetingFolderAssigner(dataStore: store!, meetingFolderStore: folders)
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": acme.id],
            folders: folders,
            assigner: assignerE,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder,
            ledger: ledger
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertNotNil(folders.folder(for: acme.id))
        XCTAssertEqual(store?.meetingEntry(id: idE)?.folderID, acme.id)
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[idE.uuidString], "rule")

        // Also verify deletion failure rolls back the ledger backfill so entryE doesn't stay handled while still in acme.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ledgerDir.path)
        let failingAssigner = FakeFolderAssigner(meetings: [idE.uuidString])
        try failingAssigner.assign(folderID: acme.id, toMeeting: idE.uuidString)
        failingAssigner.failClearFolderAssignments = true
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": acme.id],
            folders: folders,
            assigner: failingAssigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder,
            ledger: ledger
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertNotNil(folders.folder(for: acme.id))
        XCTAssertEqual(orgStore.state.filedByRuleMeetings[idE.uuidString], "rule")
        XCTAssertFalse(ledger.handled.contains(idE.uuidString))
        XCTAssertFalse(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idE.uuidString))

        // Delete acme before Home refreshes: ledger backfill runs, and surviving Backup rule does not re-file entryE.
        _ = try WebUIBridge.applyOrganization(
            method: "org.deleteFolder",
            params: ["folderId": acme.id],
            folders: folders,
            assigner: assignerE,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder,
            ledger: ledger
        )
        XCTAssertNil(folders.folder(for: acme.id))
        XCTAssertNil(store?.meetingEntry(id: idE)?.folderID)
        XCTAssertNil(orgStore.state.filedByRuleMeetings[idE.uuidString])
        XCTAssertTrue(ledger.handled.contains(idE.uuidString))
        XCTAssertTrue(MeetingAutoFileLedger(storageURL: ledgerURL).handled.contains(idE.uuidString))

        await feedManager.load(from: store!)
        var afterDeleteSnapshot = WebUIBridge.HomeSnapshot(
            firstName: nil,
            wordsToday: 0,
            counts: .init(dictation: 0, meeting: 5, memo: 0),
            items: WebUIBridge.items(from: feedManager.items),
            isRecording: false,
            recordingStartedAt: nil
        )
        let filedAfterDelete = await runBatch(&afterDeleteSnapshot)
        XCTAssertEqual(filedAfterDelete, 0)
        let afterDeleteItemE = try XCTUnwrap(afterDeleteSnapshot.items.first { $0.id == idE.uuidString })
        XCTAssertTrue(afterDeleteItemE.folderIds.isEmpty)
        XCTAssertNil(store?.meetingEntry(id: idE)?.folderID)

        store = nil
    }

    func testStaleRemoveFromFolderDoesNotClearNewerAssignmentOrMutateLedger() throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let foldersURL = baseTemp.appendingPathComponent("stale-rm-folders-\(UUID().uuidString).json")
        let orgURL = baseTemp.appendingPathComponent("stale-rm-org-\(UUID().uuidString).json")
        let ledgerURL = baseTemp.appendingPathComponent("stale-rm-ledger-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: foldersURL)
            try? FileManager.default.removeItem(at: orgURL)
            try? FileManager.default.removeItem(at: ledgerURL)
        }

        let folders = MeetingFolderStore(storageURL: foldersURL)
        let folderA = try folders.addFolderOrThrow(name: "Alpha")
        let folderB = try folders.addFolderOrThrow(name: "Beta")
        let orgStore = OrganizationStore(fileURL: orgURL)
        let ledger = MeetingAutoFileLedger(storageURL: ledgerURL)
        let tags = TagStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1"])

        // Simulate m1 having already moved from Alpha to Beta before a stale "Remove from Alpha" arrives.
        try assigner.assign(folderID: folderB.id, toMeeting: "m1")
        try orgStore.recordAutoFiledOrThrow([(itemID: "m1", reason: "rule")])

        let staleResult = try WebUIBridge.applyOrganization(
            method: "org.removeFromFolder",
            params: ["itemId": "m1", "folderId": folderA.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertTrue(staleResult.ok)
        XCTAssertEqual(assigner.folderByMeeting["m1"], folderB.id)
        XCTAssertFalse(ledger.handled.contains("m1"))
        XCTAssertEqual(orgStore.state.filedByRuleMeetings["m1"], "rule")

        let matchingResult = try WebUIBridge.applyOrganization(
            method: "org.removeFromFolder",
            params: ["itemId": "m1", "folderId": folderB.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            ledger: ledger
        )
        XCTAssertTrue(matchingResult.ok)
        XCTAssertNil(assigner.folderByMeeting["m1"])
        XCTAssertTrue(ledger.handled.contains("m1"))
        XCTAssertNil(orgStore.state.filedByRuleMeetings["m1"])
    }

    func testStaleCompanyIDAfterMergeResolvesExistingOwnerWithoutDuplicateDomain() throws {
        let orgURL = FileManager.default.temporaryDirectory.appendingPathComponent("stale-merge-\(UUID().uuidString).json")
        let foldersURL = FileManager.default.temporaryDirectory.appendingPathComponent("stale-merge-folders-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: orgURL)
            try? FileManager.default.removeItem(at: foldersURL)
        }

        let orgStore = OrganizationStore(fileURL: orgURL)
        let folders = MeetingFolderStore(storageURL: foldersURL)
        let assigner = FakeFolderAssigner(meetings: [])
        let tags = TagStore(fileURL: nil)

        _ = try WebUIBridge.applyOrganization(
            method: "org.mergeCompanies",
            params: ["fromId": "co_dom_acme.com", "intoId": "co_dom_bigco.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(orgStore.state.companies.count, 1)

        // Stale setPersonCompany referencing the merged co_dom_acme.com ID must resolve to co_dom_bigco.com.
        let linkRes = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "bob@gmail.com", "companyId": "co_dom_acme.com", "companyName": "Acme"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(linkRes.companyId, "co_dom_bigco.com")

        // Stale addCompanyDomain referencing the merged co_dom_acme.com ID also attaches to co_dom_bigco.com.
        _ = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_acme.com", "domain": "acme.io"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )

        XCTAssertEqual(orgStore.state.companies.count, 1)
        XCTAssertEqual(orgStore.state.companies.filter { $0.domains.contains("acme.com") }.count, 1)
        XCTAssertEqual(
            orgStore.company(for: MeetingPerson(name: "Bob", email: "bob@gmail.com"), selfEmails: [], ownDomains: [])?.id,
            "co_dom_bigco.com"
        )
        XCTAssertEqual(
            orgStore.company(for: MeetingPerson(name: "Ana", email: "ana@acme.io"), selfEmails: [], ownDomains: [])?.id,
            "co_dom_bigco.com"
        )

        let reopened = OrganizationStore(fileURL: orgURL)
        XCTAssertEqual(reopened.state.companies.count, 1)
        XCTAssertEqual(
            reopened.company(for: MeetingPerson(name: "Bob", email: "bob@gmail.com"), selfEmails: [], ownDomains: [])?.id,
            "co_dom_bigco.com"
        )
    }

    func testAddCompanyDomainWithEmailAtomicallyMovesExplicitMemberAndUndoRestoresBoth() throws {
        let orgURL = FileManager.default.temporaryDirectory.appendingPathComponent("dom-email-undo-\(UUID().uuidString).json")
        let foldersURL = FileManager.default.temporaryDirectory.appendingPathComponent("dom-email-folders-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: orgURL)
            try? FileManager.default.removeItem(at: foldersURL)
        }

        let orgStore = OrganizationStore(fileURL: orgURL)
        let folders = MeetingFolderStore(storageURL: foldersURL)
        let assigner = FakeFolderAssigner(meetings: [])
        let tags = TagStore(fileURL: nil)

        func roundTripUndo(_ undo: OrganizationStore.CompanyLinkUndo?) throws -> [String: Any] {
            let payload = try XCTUnwrap(undo)
            let data = try JSONEncoder().encode(payload)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let alice = MeetingPerson(name: "Alice", email: "alice@vendor.com")
        _ = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "alice@vendor.com", "companyId": "co_dom_alpha.com", "companyName": "Alpha"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(orgStore.company(for: alice, selfEmails: [], ownDomains: [])?.id, "co_dom_alpha.com")

        // Moving Alice + @vendor.com onto Beta moves her out of Alpha in the same mutation.
        _ = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "vendor.com", "email": "alice@vendor.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let resolvedAfterMove = try XCTUnwrap(orgStore.company(for: alice, selfEmails: [], ownDomains: []))
        XCTAssertEqual(resolvedAfterMove.id, "co_dom_beta.com")
        XCTAssertFalse(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.members.contains("alice@vendor.com") ?? true)

        // Failed addCompanyDomain (domain already owned by Gamma) must leave Alice's Alpha membership intact.
        _ = try orgStore.setPersonCompany(email: "alice@vendor.com", companyId: "co_dom_alpha.com", companyName: "Alpha")
        try orgStore.addCompanyDomain(companyId: "co_dom_gamma.com", rawDomain: "owned.com")
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "owned.com", "email": "alice@vendor.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        ))
        XCTAssertEqual(orgStore.company(for: alice, selfEmails: [], ownDomains: [])?.id, "co_dom_alpha.com")

        // Remove vendor.com before re-testing fresh addition + atomic Undo back to Alpha via org.undoCompanyLink.
        _ = try orgStore.removeCompanyDomain(companyId: "co_dom_beta.com", domain: "vendor.com")
        let vendorAdd = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "vendor.com", "email": "alice@vendor.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(vendorAdd.changed, true)
        XCTAssertEqual(vendorAdd.undo?.addedDomain, "vendor.com")
        XCTAssertEqual(vendorAdd.undo?.previousExplicitCompanyId, "co_dom_alpha.com")

        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(vendorAdd.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let restoredAlice = try XCTUnwrap(orgStore.company(for: alice, selfEmails: [], ownDomains: []))
        XCTAssertEqual(restoredAlice.id, "co_dom_alpha.com")
        XCTAssertTrue(restoredAlice.viaLink)
        XCTAssertFalse(orgStore.companyRecord(forIDOrDomain: "co_dom_beta.com")?.domains.contains("vendor.com") ?? true)

        // Custom company (no prior domains) + previously excluded person ("No Company") also undoes atomically,
        // preserving any carried exclusions on solo.com.
        let customBetaID = try XCTUnwrap(try orgStore.setPersonCompany(
            email: "seed@gmail.com",
            companyId: "co_custom_beta",
            companyName: "Custom Beta"
        ))
        _ = try orgStore.setPersonCompany(email: "seed@gmail.com", companyId: nil)
        let zoe = MeetingPerson(name: "Zoe", email: "zoe@solo.com")
        let otherSolo = MeetingPerson(name: "OtherSolo", email: "other@solo.com")
        _ = try orgStore.setPersonCompany(email: "zoe@solo.com", companyId: nil)
        _ = try orgStore.setPersonCompany(email: "other@solo.com", companyId: nil)
        XCTAssertNil(orgStore.company(for: zoe, selfEmails: [], ownDomains: []))
        XCTAssertNil(orgStore.company(for: otherSolo, selfEmails: [], ownDomains: []))

        let soloAdd = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": customBetaID, "domain": "solo.com", "email": "zoe@solo.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(soloAdd.changed, true)
        XCTAssertEqual(soloAdd.undo?.addedDomain, "solo.com")
        XCTAssertEqual(soloAdd.undo?.wasExcluded, true)
        XCTAssertEqual(soloAdd.undo?.previousDomainOwnerId, "co_dom_solo.com")
        XCTAssertEqual(soloAdd.undo?.carriedExcludedEmails, ["other@solo.com"])
        XCTAssertEqual(orgStore.company(for: zoe, selfEmails: [], ownDomains: [])?.id, customBetaID)
        XCTAssertNil(orgStore.company(for: otherSolo, selfEmails: [], ownDomains: []))

        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(soloAdd.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: customBetaID)?.domains.isEmpty == true)
        XCTAssertFalse(orgStore.companyRecord(forIDOrDomain: customBetaID)?.excluded.contains("other@solo.com") ?? true)
        XCTAssertNil(orgStore.company(for: zoe, selfEmails: [], ownDomains: []))
        XCTAssertNil(orgStore.company(for: otherSolo, selfEmails: [], ownDomains: []))
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_solo.com")?.explicit, false)

        // Adding a domain previously owned by a hidden company records previousDomainOwnerId and Undo restores hidden ownership.
        try orgStore.setCompanyHidden(idOrDomain: "co_dom_secret.com", hidden: true)
        let otherSecret = MeetingPerson(name: "Other", email: "other@secret.com")
        XCTAssertNil(orgStore.company(for: otherSecret, selfEmails: [], ownDomains: []))

        let secretAdd = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "secret.com", "email": "alice@secret.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(secretAdd.changed, true)
        XCTAssertEqual(secretAdd.undo?.addedDomain, "secret.com")
        XCTAssertEqual(secretAdd.undo?.previousDomainOwnerId, "co_dom_secret.com")
        XCTAssertEqual(orgStore.company(for: otherSecret, selfEmails: [], ownDomains: [])?.id, "co_dom_beta.com")

        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(secretAdd.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertFalse(orgStore.companyRecord(forIDOrDomain: "co_dom_beta.com")?.domains.contains("secret.com") ?? true)
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_secret.com")?.hidden, true)
        XCTAssertNil(orgStore.company(for: otherSecret, selfEmails: [], ownDomains: []))

        // 1. Person-only Undo of an implicitly domain-linked corporate person restores implicit domain resolution without creating an exclusion.
        let implicitCorp = MeetingPerson(name: "Implicit", email: "implicit@corp.com")
        XCTAssertEqual(orgStore.company(for: implicitCorp, selfEmails: [], ownDomains: [])?.id, "co_dom_corp.com")
        let corpPersonLink = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "implicit@corp.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(corpPersonLink.changed, true)
        XCTAssertNil(corpPersonLink.undo?.previousExplicitCompanyId)
        XCTAssertEqual(corpPersonLink.undo?.wasExcluded, false)
        XCTAssertEqual(orgStore.company(for: implicitCorp, selfEmails: [], ownDomains: [])?.id, "co_dom_beta.com")

        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(corpPersonLink.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let restoredCorp = try XCTUnwrap(orgStore.company(for: implicitCorp, selfEmails: [], ownDomains: []))
        XCTAssertEqual(restoredCorp.id, "co_dom_corp.com")
        XCTAssertFalse(restoredCorp.viaLink)
        XCTAssertFalse(orgStore.excludedEmails().contains("implicit@corp.com"))

        // 2. Domain Undo when target already owned the domain only reverts the person's membership and keeps the domain alias on target.
        let preAlias = MeetingPerson(name: "Pre", email: "pre@alias.com")
        let coworkerAlias = MeetingPerson(name: "Coworker", email: "coworker@alias.com")
        _ = try orgStore.setPersonCompany(email: "pre@alias.com", companyId: "co_dom_alpha.com", companyName: "Alpha")
        try orgStore.addCompanyDomain(companyId: "co_dom_beta.com", rawDomain: "alias.com")
        let preAliasMove = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "alias.com", "email": "pre@alias.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(preAliasMove.changed, true)
        XCTAssertNil(preAliasMove.undo?.addedDomain)
        XCTAssertEqual(preAliasMove.undo?.email, "pre@alias.com")
        XCTAssertEqual(preAliasMove.undo?.previousExplicitCompanyId, "co_dom_alpha.com")
        XCTAssertEqual(orgStore.company(for: preAlias, selfEmails: [], ownDomains: [])?.id, "co_dom_beta.com")

        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(preAliasMove.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(orgStore.company(for: preAlias, selfEmails: [], ownDomains: [])?.id, "co_dom_alpha.com")
        XCTAssertEqual(orgStore.company(for: coworkerAlias, selfEmails: [], ownDomains: [])?.id, "co_dom_beta.com")
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_beta.com")?.domains.contains("alias.com") == true)

        // 2b. Restoring an explicit member whose prior owner also owns their email domain preserves explicit membership.
        let dualPerson = MeetingPerson(name: "Dual", email: "dual@dualco.com")
        _ = try orgStore.setPersonCompany(email: "dual@dualco.com", companyId: "co_dom_alpha.com", companyName: "Alpha")
        try orgStore.addCompanyDomain(companyId: "co_dom_alpha.com", rawDomain: "dualco.com")
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.members.contains("dual@dualco.com") == true)

        let dualMoveToBeta = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "dual@dualco.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(dualMoveToBeta.changed, true)
        XCTAssertEqual(dualMoveToBeta.undo?.previousExplicitCompanyId, "co_dom_alpha.com")

        let dualUndo = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(dualMoveToBeta.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(dualUndo.changed, true)
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.members.contains("dual@dualco.com") == true)

        _ = try orgStore.removeCompanyDomain(companyId: "co_dom_alpha.com", domain: "dualco.com")
        let dualAfterDomainRemoval = try XCTUnwrap(orgStore.company(for: dualPerson, selfEmails: [], ownDomains: []))
        XCTAssertEqual(dualAfterDomainRemoval.id, "co_dom_alpha.com")
        XCTAssertTrue(dualAfterDomainRemoval.viaLink)

        // 2c. Stale Undo payloads are rejected as no-ops once a later action reassigns the person.
        let staleGmail = MeetingPerson(name: "StaleGmail", email: "stale@gmail.com")
        let staleLinkBeta = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "stale@gmail.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(staleLinkBeta.changed, true)
        _ = try orgStore.setPersonCompany(email: "stale@gmail.com", companyId: "co_dom_gamma.com", companyName: "Gamma")
        let stalePersonUndo = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(staleLinkBeta.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(stalePersonUndo.changed, false)
        XCTAssertEqual(orgStore.company(for: staleGmail, selfEmails: [], ownDomains: [])?.id, "co_dom_gamma.com")

        let staleAliasPerson = MeetingPerson(name: "StaleAlias", email: "stale2@stalealias.com")
        let staleDomainAdd = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "stalealias.com", "email": "stale2@stalealias.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(staleDomainAdd.changed, true)
        _ = try orgStore.setPersonCompany(email: "stale2@stalealias.com", companyId: "co_dom_gamma.com", companyName: "Gamma")
        let staleDomainUndo = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(staleDomainAdd.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(staleDomainUndo.changed, false)
        XCTAssertEqual(orgStore.company(for: staleAliasPerson, selfEmails: [], ownDomains: [])?.id, "co_dom_gamma.com")
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_beta.com")?.domains.contains("stalealias.com") == true)

        let repeatCorpUndo = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(corpPersonLink.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(repeatCorpUndo.changed, false)

        // 4. Linking a different address onto its exclusion-only domain placeholder returns a no-op without promoting explicit = true.
        _ = try orgStore.setPersonCompany(email: "one@onlyex.com", companyId: nil)
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_onlyex.com")?.explicit, false)
        let twoPlaceholderRes = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "two@onlyex.com", "companyId": "co_dom_onlyex.com", "companyName": "Onlyex"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(twoPlaceholderRes.changed, false)
        XCTAssertNil(twoPlaceholderRes.undo)
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_onlyex.com")?.explicit, false)
        let claimPlaceholder = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "onlyex.com", "email": "two@onlyex.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(claimPlaceholder.changed, true)
        XCTAssertEqual(claimPlaceholder.undo?.carriedExcludedEmails, ["one@onlyex.com"])
        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(claimPlaceholder.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_onlyex.com")?.explicit, false)

        // 3. Repeated free-text linking reports changed == false and moving from a hidden company undoes without unhiding it.
        let ghost = MeetingPerson(name: "Ghost", email: "ghost@gmail.com")
        let otherGhost = MeetingPerson(name: "OtherGhost", email: "otherghost@gmail.com")
        let ghostLink1 = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "ghost@gmail.com", "companyId": "co_dom_alpha.com", "companyName": "Alpha"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(ghostLink1.changed, true)
        XCTAssertNil(ghostLink1.undo?.previousExplicitCompanyId)

        let ghostLinkRepeat = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "ghost@gmail.com", "companyId": "co_dom_alpha.com", "companyName": "Alpha"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(ghostLinkRepeat.changed, false)
        XCTAssertNil(ghostLinkRepeat.undo)

        _ = try orgStore.setPersonCompany(email: "otherghost@gmail.com", companyId: "co_dom_alpha.com", companyName: "Alpha")
        try orgStore.setCompanyHidden(idOrDomain: "co_dom_alpha.com", hidden: true)
        XCTAssertNil(orgStore.company(for: otherGhost, selfEmails: [], ownDomains: []))

        let ghostMove = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "ghost@gmail.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(ghostMove.changed, true)
        XCTAssertEqual(ghostMove.undo?.previousExplicitCompanyId, "co_dom_alpha.com")
        XCTAssertEqual(orgStore.company(for: ghost, selfEmails: [], ownDomains: [])?.id, "co_dom_beta.com")

        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(ghostMove.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.hidden, true)
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.members.contains("ghost@gmail.com") == true)
        XCTAssertNil(orgStore.company(for: ghost, selfEmails: [], ownDomains: []))
        XCTAssertNil(orgStore.company(for: otherGhost, selfEmails: [], ownDomains: []))

        let hiddenDomainMove = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "hiddenmove.com", "email": "ghost@gmail.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(hiddenDomainMove.changed, true)
        XCTAssertEqual(hiddenDomainMove.undo?.previousExplicitCompanyId, "co_dom_alpha.com")
        _ = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(hiddenDomainMove.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.hidden, true)
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_alpha.com")?.members.contains("ghost@gmail.com") == true)
        XCTAssertFalse(orgStore.companyRecord(forIDOrDomain: "co_dom_beta.com")?.domains.contains("hiddenmove.com") ?? true)
        XCTAssertNil(orgStore.company(for: otherGhost, selfEmails: [], ownDomains: []))

        // Round 17 Finding 1a: ABA person move (Alpha -> Beta -> Gamma -> Beta) invalidates the earlier Beta Undo via revision.
        let abaPerson = MeetingPerson(name: "Aba", email: "aba@gmail.com")
        _ = try orgStore.setPersonCompany(email: "aba@gmail.com", companyId: "co_dom_alpha.com", companyName: "Alpha")
        let abaToBeta1 = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "aba@gmail.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        _ = try orgStore.setPersonCompany(email: "aba@gmail.com", companyId: "co_dom_gamma.com", companyName: "Gamma")
        _ = try orgStore.setPersonCompany(email: "aba@gmail.com", companyId: "co_dom_beta.com", companyName: "Beta")
        let abaUndoRes = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(abaToBeta1.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(abaUndoRes.changed, false)
        XCTAssertEqual(orgStore.company(for: abaPerson, selfEmails: [], ownDomains: [])?.id, "co_dom_beta.com")

        // Round 17 Finding 1b: Remove & re-add same domain alias invalidates the earlier domain-add Undo.
        let abaDomAdd = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "aba-alias.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        _ = try orgStore.removeCompanyDomain(companyId: "co_dom_beta.com", domain: "aba-alias.com")
        try orgStore.addCompanyDomain(companyId: "co_dom_beta.com", rawDomain: "aba-alias.com")
        let abaDomUndoRes = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(abaDomAdd.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(abaDomUndoRes.changed, false)
        XCTAssertTrue(orgStore.companyRecord(forIDOrDomain: "co_dom_beta.com")?.domains.contains("aba-alias.com") == true)

        // Background auto-file ledger/state updates do NOT advance companyGraphRevision and leave Undo active.
        let bgPerson = MeetingPerson(name: "Bg", email: "bg@gmail.com")
        let bgLink = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "bg@gmail.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        try orgStore.recordAutoFiledOrThrow([(itemID: "m-bg", reason: "rule")])
        let bgUndoRes = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(bgLink.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(bgUndoRes.changed, true)
        XCTAssertNil(orgStore.company(for: bgPerson, selfEmails: [], ownDomains: []))

        // Round 17 Finding 2: Unlinking an explicit corporate member ("No Company") and pressing Undo
        // clears the newly added exclusion and placeholder record, restoring exact pre-unlink state.
        _ = try orgStore.setPersonCompany(email: "unlink@vendor2.com", companyId: "co_dom_alpha.com", companyName: "Alpha")
        let preUnlinkState = orgStore.state
        let unlinkRes = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "unlink@vendor2.com", "companyId": NSNull()],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(unlinkRes.changed, true)
        XCTAssertNotNil(orgStore.companyRecord(forIDOrDomain: "co_dom_vendor2.com"))
        let unlinkUndoRes = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(unlinkRes.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(unlinkUndoRes.changed, true)
        XCTAssertEqual(orgStore.state, preUnlinkState)

        // Round 17 Finding 3: Linking a second person onto an unhidden target blocks Undo from re-hiding it.
        let firstUnhidePerson = MeetingPerson(name: "First", email: "first@gmail.com")
        let secondUnhidePerson = MeetingPerson(name: "Second", email: "second@gmail.com")
        try orgStore.setCompanyHidden(idOrDomain: "co_dom_secret2.com", hidden: true)
        let firstUnhide = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "first@gmail.com", "companyId": "co_dom_secret2.com", "companyName": "Secret2"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        _ = try orgStore.setPersonCompany(email: "second@gmail.com", companyId: "co_dom_secret2.com", companyName: "Secret2")
        let staleUnhideUndo = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(firstUnhide.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(staleUnhideUndo.changed, false)
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_secret2.com")?.hidden, false)
        XCTAssertEqual(orgStore.company(for: firstUnhidePerson, selfEmails: [], ownDomains: [])?.id, "co_dom_secret2.com")
        XCTAssertEqual(orgStore.company(for: secondUnhidePerson, selfEmails: [], ownDomains: [])?.id, "co_dom_secret2.com")

        // Round 18 Finding 2: Moving primary domain off a hidden multi-domain company and pressing Undo
        // restores exact domain ordering and hidden state.
        try orgStore.addCompanyDomain(companyId: "co_dom_first-order.com", rawDomain: "second-order.com")
        try orgStore.setCompanyHidden(idOrDomain: "co_dom_first-order.com", hidden: true)
        let preDomainOrderState = orgStore.state
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_first-order.com")?.domains, ["first-order.com", "second-order.com"])

        let movePrimary = try WebUIBridge.applyOrganization(
            method: "org.addCompanyDomain",
            params: ["companyId": "co_dom_beta.com", "domain": "first-order.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(movePrimary.changed, true)
        XCTAssertEqual(movePrimary.undo?.previousDomainOwnerId, "co_dom_first-order.com")
        XCTAssertEqual(movePrimary.undo?.previousDomainOwnerIndex, 0)
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_first-order.com")?.domains, ["second-order.com"])

        let undoPrimary = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(movePrimary.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(undoPrimary.changed, true)
        XCTAssertEqual(orgStore.state, preDomainOrderState)
        try orgStore.setCompanyHidden(idOrDomain: "co_dom_first-order.com", hidden: false)
        XCTAssertEqual(orgStore.companyRecord(forIDOrDomain: "co_dom_first-order.com")?.domains, ["first-order.com", "second-order.com"])

        // Round 19: Reselecting the current entity filing folder preserves rule ID and companyGraphRevision
        // so a pending Undo still succeeds; changing to a different folder advances revision.
        let noopRuleFolder = folders.addFolder(name: "Noop Rule Folder")
        let otherRuleFolder = folders.addFolder(name: "Other Rule Folder")
        try orgStore.setEntityRule(kind: .company, value: "co_dom_beta.com", folderId: noopRuleFolder.id)
        let originalRuleID = try XCTUnwrap(
            orgStore.state.rules.first(where: { $0.kind == .company && $0.value == "co_dom_beta.com" })?.id
        )
        let ruleNoopPerson = MeetingPerson(name: "RuleNoop", email: "rulenoop@gmail.com")
        let ruleNoopLink = try WebUIBridge.applyOrganization(
            method: "org.setPersonCompany",
            params: ["email": "rulenoop@gmail.com", "companyId": "co_dom_beta.com", "companyName": "Beta"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(ruleNoopLink.changed, true)
        let revisionAfterLink = orgStore.companyGraphRevision

        _ = try WebUIBridge.applyOrganization(
            method: "org.setEntityRule",
            params: ["kind": "company", "value": "co_dom_beta.com", "folderId": noopRuleFolder.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let ruleAfterRepeat = try XCTUnwrap(
            orgStore.state.rules.first(where: { $0.kind == .company && $0.value == "co_dom_beta.com" })
        )
        XCTAssertEqual(ruleAfterRepeat.id, originalRuleID)
        XCTAssertEqual(ruleAfterRepeat.folderId, noopRuleFolder.id)
        XCTAssertEqual(orgStore.companyGraphRevision, revisionAfterLink)

        try orgStore.recordManualFiling(
            meetingId: "m-rule-noop",
            dismissSuggestion: false,
            ruleCompanyId: "co_dom_beta.com",
            ruleFolderId: noopRuleFolder.id
        )
        XCTAssertEqual(
            orgStore.state.rules.first(where: { $0.kind == .company && $0.value == "co_dom_beta.com" })?.id,
            originalRuleID
        )
        XCTAssertEqual(orgStore.companyGraphRevision, revisionAfterLink)

        let ruleNoopUndo = try WebUIBridge.applyOrganization(
            method: "org.undoCompanyLink",
            params: try roundTripUndo(ruleNoopLink.undo),
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        XCTAssertEqual(ruleNoopUndo.changed, true)
        XCTAssertNil(orgStore.company(for: ruleNoopPerson, selfEmails: [], ownDomains: []))

        let revisionBeforeFolderChange = orgStore.companyGraphRevision
        _ = try WebUIBridge.applyOrganization(
            method: "org.setEntityRule",
            params: ["kind": "company", "value": "co_dom_beta.com", "folderId": otherRuleFolder.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore
        )
        let updatedRule = try XCTUnwrap(
            orgStore.state.rules.first(where: { $0.kind == .company && $0.value == "co_dom_beta.com" })
        )
        XCTAssertEqual(updatedRule.id, originalRuleID)
        XCTAssertEqual(updatedRule.folderId, otherRuleFolder.id)
        XCTAssertGreaterThan(orgStore.companyGraphRevision, revisionBeforeFolderChange)

        // Round 20: Changing Alpha's filing folder updates the rule in place, preserving ID and precedence over Beta.
        let precedenceStore = OrganizationStore(fileURL: nil)
        let alphaFolder1 = folders.addFolder(name: "Alpha Folder 1")
        let alphaFolder2 = folders.addFolder(name: "Alpha Folder 2")
        let betaFolder = folders.addFolder(name: "Beta Folder")
        try precedenceStore.setEntityRule(kind: .company, value: "co_dom_alpha.com", folderId: alphaFolder1.id)
        try precedenceStore.setEntityRule(kind: .company, value: "co_dom_beta.com", folderId: betaFolder.id)
        let alphaRuleID = try XCTUnwrap(precedenceStore.state.rules.first?.id)

        let jointMeeting = MeetingAutoFiler.Candidate(
            itemID: "m-joint-precedence",
            title: "Alpha + Beta sync",
            date: "2026-12-01T10:00:00Z",
            people: [
                MeetingPerson(name: "Alice", email: "alice@alpha.com"),
                MeetingPerson(name: "Bob", email: "bob@beta.com"),
            ],
            folderID: nil
        )
        let filerFolders = [
            MeetingAutoFiler.Folder(id: alphaFolder1.id, name: alphaFolder1.name),
            MeetingAutoFiler.Folder(id: alphaFolder2.id, name: alphaFolder2.name),
            MeetingAutoFiler.Folder(id: betaFolder.id, name: betaFolder.name),
        ]
        let initialPlan = MeetingAutoFiler.plan(
            meetings: [jointMeeting],
            folders: filerFolders,
            rules: precedenceStore.state.rules.map {
                MeetingAutoFiler.Rule(id: $0.id, folderID: $0.folderId, kind: $0.kind, value: $0.value)
            },
            ownDomains: [],
            handled: []
        )
        XCTAssertEqual(initialPlan.first?.folderID, alphaFolder1.id)

        _ = try WebUIBridge.applyOrganization(
            method: "org.setEntityRule",
            params: ["kind": "company", "value": "co_dom_alpha.com", "folderId": alphaFolder2.id],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: precedenceStore
        )
        XCTAssertEqual(precedenceStore.state.rules.map(\.value), ["co_dom_alpha.com", "co_dom_beta.com"])
        XCTAssertEqual(precedenceStore.state.rules.first?.id, alphaRuleID)
        XCTAssertEqual(precedenceStore.state.rules.first?.folderId, alphaFolder2.id)

        let updatedPlan = MeetingAutoFiler.plan(
            meetings: [jointMeeting],
            folders: filerFolders,
            rules: precedenceStore.state.rules.map {
                MeetingAutoFiler.Rule(id: $0.id, folderID: $0.folderId, kind: $0.kind, value: $0.value)
            },
            ownDomains: [],
            handled: []
        )
        XCTAssertEqual(updatedPlan.first?.folderID, alphaFolder2.id)
    }

    func testCompanySummaryMembersExcludeHiddenReassignedAndSurvivePeopleLimit() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-members-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)

        try orgStore.setPersonHidden(key: "hidden@acme.com", hidden: true)
        _ = try orgStore.setPersonCompany(email: "moved@acme.com", companyId: "co_dom_beta.com", companyName: "Beta")
        _ = try orgStore.setPersonCompany(email: "excluded@acme.com", companyId: nil)

        func makeMeeting(_ id: String, emails: [String], date: String) -> WebUIBridge.Item {
            WebUIBridge.Item(
                id: id, kind: "meeting", title: id, text: "", date: date, appName: "Zoom",
                bundleId: nil, url: nil, durationSeconds: 60, wordCount: 10,
                people: emails.map { MeetingPerson(name: $0.components(separatedBy: "@")[0].capitalized, email: $0) }
            )
        }

        let items: [WebUIBridge.Item] = [
            makeMeeting("m1", emails: ["top1@other.com", "top2@other.com", "hidden@acme.com"], date: "2026-11-28T10:00:00Z"),
            makeMeeting("m2", emails: ["top1@other.com", "top2@other.com", "hidden@acme.com"], date: "2026-11-27T10:00:00Z"),
            makeMeeting("m3", emails: ["top1@other.com", "top2@other.com", "visible@acme.com"], date: "2026-11-26T10:00:00Z"),
            makeMeeting("m4", emails: ["top1@other.com", "top2@other.com", "moved@acme.com"], date: "2026-11-25T10:00:00Z"),
            makeMeeting("m5", emails: ["top1@other.com", "excluded@acme.com"], date: "2026-11-24T10:00:00Z"),
        ]

        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: items.count, memo: 0),
            items: items, isRecording: false, recordingStartedAt: nil
        )
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore, peopleLimit: 2)

        XCTAssertEqual(snap.people.map(\.key), ["top1@other.com", "top2@other.com"], "people summary cap excludes lower-count attendees")

        let acme = try XCTUnwrap(snap.companies.first(where: { $0.id == "co_dom_acme.com" }))
        XCTAssertEqual(acme.members.map(\.key), ["visible@acme.com"])
        XCTAssertEqual(acme.people, 1)

        let beta = try XCTUnwrap(snap.companies.first(where: { $0.id == "co_dom_beta.com" }))
        XCTAssertEqual(beta.members.map(\.key), ["moved@acme.com"])
        XCTAssertEqual(beta.members.first?.viaLink, true)
        XCTAssertEqual(beta.people, 1)
    }
}

@MainActor
final class SidebarOrderTests: XCTestCase {

    private func meeting(_ id: String, _ emails: [String], date: String) -> WebUIBridge.Item {
        WebUIBridge.Item(
            id: id, kind: "meeting", title: id, text: "", date: date, appName: "Zoom",
            bundleId: nil, url: nil, durationSeconds: 60, wordCount: 10,
            people: emails.map { MeetingPerson(name: $0.components(separatedBy: "@")[0].capitalized, email: $0) }
        )
    }

    func testSidebarOrderStorePersistsDefaultsCustomOrderAndPreservesCustomAcrossSortChanges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-order-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = SidebarOrderStore(fileURL: url)
        XCTAssertEqual(store.snapshot.sort.folders, .az)
        XCTAssertEqual(store.snapshot.sort.companies, .az)
        XCTAssertEqual(store.snapshot.sort.people, .count)
        XCTAssertEqual(store.snapshot.sort.tags, .count)

        try store.update(section: .folders, sort: nil, order: ["leadership", "customers", "leadership", "  "])
        XCTAssertEqual(store.snapshot.sort.folders, .custom)
        XCTAssertEqual(store.snapshot.customOrder.folders, ["leadership", "customers"])

        // Switching to recent keeps the saved custom order so switching back restores it.
        try store.update(section: .folders, sort: .recent, order: nil)
        XCTAssertEqual(store.snapshot.sort.folders, .recent)
        XCTAssertEqual(store.snapshot.customOrder.folders, ["leadership", "customers"])

        let reloaded = SidebarOrderStore(fileURL: url)
        XCTAssertEqual(reloaded.snapshot, store.snapshot)
    }

    func testSidebarOrderStoreFailedWritePropagatesErrorWithoutPublishingState() throws {
        let blockerFile = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-order-blocker-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: blockerFile)
        defer { try? FileManager.default.removeItem(at: blockerFile) }

        let unwritableURL = blockerFile.appendingPathComponent("sidebar-order.json")
        let store = SidebarOrderStore(fileURL: unwritableURL)
        var notified = false
        store.onChange = { notified = true }

        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let assigner = FakeFolderAssigner(meetings: [])
        let tags = TagStore(fileURL: nil)

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.setSidebarOrder",
            params: ["section": "folders", "sort": "recent"],
            folders: folders, assigner: assigner, tags: tags, sidebarOrder: store
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
        XCTAssertEqual(store.snapshot.sort.folders, .az, "failed write must not mutate in-memory state")
        XCTAssertFalse(notified, "failed write must not notify observers")

        // Retrying the identical change still attempts persistence instead of hitting an equality no-op.
        XCTAssertThrowsError(try store.update(section: .folders, sort: .recent, order: nil)) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }
    }

    func testTagRecencyUsesFullFeedBeforeDisplayLimitCutoff() throws {
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        var feed: [FeedItem] = []
        // 120 recent untagged dictations fill the home display limit.
        for i in 0..<120 {
            feed.append(FeedItem(
                id: UUID(), kind: .dictation, text: "d\(i)",
                date: baseDate.addingTimeInterval(TimeInterval(-i * 60)),
                appName: "Slack", bundleId: nil, contextLabel: nil, windowTitle: nil,
                browserURL: nil, audioPath: nil, metadata: [:]
            ))
        }
        // Item #121 is a dictation (trimmed from snapshot.items) that is NEWER than item #122 (a meeting kept in snapshot.items).
        let dictation121ID = UUID()
        let olderMeetingID = UUID()
        feed.append(FeedItem(
            id: dictation121ID, kind: .dictation, text: "trimmed dictation",
            date: baseDate.addingTimeInterval(-10_000),
            appName: "Slack", bundleId: nil, contextLabel: nil, windowTitle: nil,
            browserURL: nil, audioPath: nil, metadata: [:]
        ))
        feed.append(FeedItem(
            id: olderMeetingID, kind: .meeting, text: "older meeting",
            date: baseDate.addingTimeInterval(-20_000),
            appName: "Zoom", bundleId: nil, contextLabel: nil, windowTitle: nil,
            browserURL: nil, audioPath: nil, metadata: ["title": "Older meeting"]
        ))

        let tags = TagStore(fileURL: nil)
        tags.setTags(["newer-dictation-tag"], for: dictation121ID.uuidString)
        tags.setTags(["older-meeting-tag"], for: olderMeetingID.uuidString)

        let orderStore = SidebarOrderStore(fileURL: nil)
        try orderStore.update(section: .tags, sort: .recent, order: nil)

        var snap = WebUIBridge.HomeSnapshot(
            firstName: nil, wordsToday: 0, counts: .init(dictation: 121, meeting: 1, memo: 0),
            items: WebUIBridge.items(from: feed, limit: 120),
            isRecording: false, recordingStartedAt: nil
        )
        XCTAssertFalse(snap.items.contains(where: { $0.id == dictation121ID.uuidString }), "121st dictation is past display cutoff")
        XCTAssertTrue(snap.items.contains(where: { $0.id == olderMeetingID.uuidString }), "older meeting stays in snapshot")

        WebUIBridge.organize(
            &snap, folders: [], tags: tags, userEmail: nil,
            sidebarOrder: orderStore.snapshot,
            allItemDates: WebUIBridge.itemDatesByID(from: feed)
        )
        XCTAssertEqual(snap.tags.map(\.name), ["newer-dictation-tag", "older-meeting-tag"])
    }

    func testAZSortingHandlesCaseAndAccentsConsistently() {
        let items = ["Caffe", "Café", "alpha", "cafe"].enumerated().map { idx, name in
            WebUIBridge.FolderSummary(id: "f\(idx)", name: name, count: 0, builtIn: false, lastAt: nil)
        }
        let sorted = WebUIBridge.sortSidebarItems(
            items, mode: .az, customOrder: [],
            key: \.id, name: \.name, count: \.count, lastAt: \.lastAt
        )
        XCTAssertEqual(sorted.map(\.name), ["alpha", "cafe", "Café", "Caffe"])
    }

    func testOrganizeDefaultsFoldersAndCompaniesToAZAndSupportsRecentCustomAndCounts() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        _ = folders.addFolder(id: "leadership", name: "Team & Strategy", origin: "template")
        _ = folders.addFolder(id: "customers", name: "Customers", origin: "template")
        _ = folders.addFolder(id: "engineering", name: "Product & Eng", origin: "template")
        _ = folders.addFolder(id: "one_on_ones", name: "1:1s", origin: "template")
        let tags = TagStore(fileURL: nil)
        let orderStore = SidebarOrderStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2", "m3"])
        try assigner.assign(folderID: "leadership", toMeeting: "m1")
        try assigner.assign(folderID: "customers", toMeeting: "m2")
        try assigner.assign(folderID: "customers", toMeeting: "m3")
        tags.setTags(["zebra", "alpha"], for: "m1")
        tags.setTags(["alpha"], for: "m2")
        tags.setTags(["beta"], for: "d1")

        let items = [
            meeting("m1", ["zoe@zeta.io"], date: "2026-11-28T12:00:00Z"),
            meeting("m2", ["amy@acme.com"], date: "2026-11-25T10:00:00Z"),
            meeting("m3", ["amy@acme.com"], date: "2026-11-26T10:00:00Z"),
            WebUIBridge.Item(id: "d1", kind: "dictation", title: "", text: "Hi", date: "2026-11-29T10:00:00Z",
                             appName: "Slack", bundleId: nil, url: nil, durationSeconds: 5, wordCount: 2),
        ]

        func makeSnap() -> WebUIBridge.HomeSnapshot {
            var copy = items
            for i in copy.indices { copy[i].folderIds = assigner.folderByMeeting[copy[i].id].map { [$0] } ?? [] }
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil, wordsToday: 0, counts: .init(dictation: 1, meeting: 3, memo: 0),
                items: copy, isRecording: false, recordingStartedAt: nil
            )
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, sidebarOrder: orderStore.snapshot)
            return snap
        }

        // Defaults: folders & companies start A–Z; people & tags start by count.
        let initial = makeSnap()
        XCTAssertEqual(initial.folders.map(\.name), ["1:1s", "Customers", "Product & Eng", "Team & Strategy"])
        XCTAssertEqual(initial.companies.map(\.domain), ["acme.com", "zeta.io"])
        XCTAssertEqual(initial.people.map(\.name), ["Amy", "Zoe"])
        XCTAssertEqual(initial.tags.map(\.name), ["alpha", "beta", "zebra"])

        // Dragging folders & companies switches them to custom order.
        _ = try WebUIBridge.applyOrganization(
            method: "org.setSidebarOrder",
            params: ["section": "folders", "order": ["leadership", "engineering", "customers", "one_on_ones"]],
            folders: folders, assigner: assigner, tags: tags, sidebarOrder: orderStore
        )
        _ = try WebUIBridge.applyOrganization(
            method: "org.setSidebarOrder",
            params: ["section": "companies", "order": ["zeta.io", "acme.com"]],
            folders: folders, assigner: assigner, tags: tags, sidebarOrder: orderStore
        )
        let custom = makeSnap()
        XCTAssertEqual(custom.folders.map(\.id), ["leadership", "engineering", "customers", "one_on_ones"])
        XCTAssertEqual(custom.companies.map(\.domain), ["zeta.io", "acme.com"])

        // Most recent meeting / input ordering for all 4 sections.
        for section in ["folders", "companies", "people", "tags"] {
            _ = try WebUIBridge.applyOrganization(
                method: "org.setSidebarOrder",
                params: ["section": section, "sort": "recent"],
                folders: folders, assigner: assigner, tags: tags, sidebarOrder: orderStore
            )
        }
        let recent = makeSnap()
        XCTAssertEqual(recent.folders.map(\.id), ["leadership", "customers", "one_on_ones", "engineering"])
        XCTAssertEqual(recent.companies.map(\.domain), ["zeta.io", "acme.com"])
        XCTAssertEqual(recent.people.map(\.name), ["Zoe", "Amy"])
        XCTAssertEqual(recent.tags.map(\.name), ["beta", "alpha", "zebra"])

        // Invalid section or mode is rejected.
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.setSidebarOrder",
            params: ["section": "bogus", "sort": "az"],
            folders: folders, assigner: assigner, tags: tags, sidebarOrder: orderStore
        )) {
            XCTAssertEqual($0 as? OrganizationError, .invalidSidebarOrder)
        }
    }

    func testRemovePrimaryDomainReturnsNewIDAndMigratesSidebarCustomOrderRank() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: [])
        let orgStore = OrganizationStore(fileURL: nil)
        let sidebarOrder = SidebarOrderStore(fileURL: nil)

        try orgStore.addCompanyDomain(companyId: "co_dom_a.com", rawDomain: "b.com")
        try sidebarOrder.update(section: .companies, sort: .custom, order: ["co_dom_z.com", "co_dom_a.com", "co_dom_m.com"])

        let res = try WebUIBridge.applyOrganization(
            method: "org.removeCompanyDomain",
            params: ["companyId": "co_dom_a.com", "domain": "a.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder
        )

        XCTAssertTrue(res.ok)
        XCTAssertEqual(res.companyId, "co_dom_b.com")
        XCTAssertEqual(sidebarOrder.snapshot.customOrder.companies, ["co_dom_z.com", "co_dom_b.com", "co_dom_m.com"])

        // Legacy bare-domain custom order entries also migrate cleanly in rank.
        let bareStore = OrganizationStore(fileURL: nil)
        let bareSidebar = SidebarOrderStore(fileURL: nil)
        try bareStore.addCompanyDomain(companyId: "co_dom_alpha.com", rawDomain: "beta.com")
        try bareSidebar.update(section: .companies, sort: .custom, order: ["co_dom_first.com", "alpha.com", "co_dom_last.com"])

        let bareRes = try WebUIBridge.applyOrganization(
            method: "org.removeCompanyDomain",
            params: ["companyId": "co_dom_alpha.com", "domain": "alpha.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: bareStore,
            sidebarOrder: bareSidebar
        )
        XCTAssertEqual(bareRes.companyId, "co_dom_beta.com")
        XCTAssertEqual(bareSidebar.snapshot.customOrder.companies, ["co_dom_first.com", "co_dom_beta.com", "co_dom_last.com"])
    }

    func testRemovePrimaryDomainSidebarWriteFailureRollsBackOrganizationStore() throws {
        let folders = MeetingFolderStore(
            storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json")
        )
        let tags = TagStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: [])

        let orgURL = FileManager.default.temporaryDirectory.appendingPathComponent("org-rollback-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: orgURL) }
        let orgStore = OrganizationStore(fileURL: orgURL)
        try orgStore.addCompanyDomain(companyId: "co_dom_a.com", rawDomain: "b.com")

        let sidebarDir = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: sidebarDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sidebarDir) }
        let sidebarURL = sidebarDir.appendingPathComponent("sidebar-order.json")
        let sidebarOrder = SidebarOrderStore(fileURL: sidebarURL)
        try sidebarOrder.update(section: .companies, sort: .custom, order: ["co_dom_z.com", "co_dom_a.com", "co_dom_m.com"])
        // Replace directory with regular file so replaceCustomItemOrThrow throws .saveFailed.
        try FileManager.default.removeItem(at: sidebarDir)
        try Data("blocker".utf8).write(to: sidebarDir)

        XCTAssertThrowsError(try WebUIBridge.applyOrganization(
            method: "org.removeCompanyDomain",
            params: ["companyId": "co_dom_a.com", "domain": "a.com"],
            folders: folders,
            assigner: assigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: sidebarOrder
        )) {
            XCTAssertEqual($0 as? OrganizationError, .saveFailed)
        }

        let reverted = try XCTUnwrap(orgStore.companyRecord(forIDOrDomain: "co_dom_a.com"))
        XCTAssertEqual(reverted.id, "co_dom_a.com")
        XCTAssertEqual(reverted.domains, ["a.com", "b.com"])
        let reloaded = try XCTUnwrap(OrganizationStore(fileURL: orgURL).companyRecord(forIDOrDomain: "co_dom_a.com"))
        XCTAssertEqual(reloaded.id, "co_dom_a.com")
        XCTAssertEqual(reloaded.domains, ["a.com", "b.com"])
        XCTAssertEqual(sidebarOrder.snapshot.customOrder.companies, ["co_dom_z.com", "co_dom_a.com", "co_dom_m.com"])
    }

    func testHidingCompaniesAndPeopleAndDeletingTags() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orderStore = SidebarOrderStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2"])
        tags.setTags(["Hiring", "alpha"], for: "m1")
        tags.setTags(["hiring"], for: "m2")
        let items = [
            meeting("m1", ["zoe@zeta.io"], date: "2026-11-28T12:00:00Z"),
            meeting("m2", ["amy@acme.com"], date: "2026-11-25T10:00:00Z"),
        ]
        func makeSnap() -> WebUIBridge.HomeSnapshot {
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 2, memo: 0),
                items: items, isRecording: false, recordingStartedAt: nil
            )
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, sidebarOrder: orderStore.snapshot)
            return snap
        }
        func org(_ method: String, _ params: [String: Any]) throws {
            _ = try WebUIBridge.applyOrganization(method: method, params: params, folders: folders, assigner: assigner, tags: tags, sidebarOrder: orderStore)
        }

        let zoe = try XCTUnwrap(makeSnap().people.first { $0.name == "Zoe" })
        try org("org.setHidden", ["section": "companies", "keys": ["acme.com"], "hidden": true])
        try org("org.setHidden", ["section": "people", "keys": [zoe.key], "hidden": true])
        var snap = makeSnap()
        XCTAssertEqual(snap.companies.map(\.domain), ["zeta.io"])
        XCTAssertEqual(snap.hiddenCompanies.map(\.domain), ["acme.com"])
        XCTAssertEqual(snap.people.map(\.name), ["Amy"])
        XCTAssertEqual(snap.hiddenPeople.map(\.name), ["Zoe"])
        XCTAssertEqual(snap.sidebarOrder?.hidden.people, [zoe.key])

        // Showing by either bare domain or co_dom_ key unhides the legacy entry.
        try org("org.setHidden", ["section": "companies", "keys": ["co_dom_acme.com"], "hidden": false])
        try org("org.setHidden", ["section": "people", "keys": [zoe.key], "hidden": false])
        snap = makeSnap()
        XCTAssertEqual(Set(snap.companies.map(\.domain)), ["acme.com", "zeta.io"])
        XCTAssertEqual(snap.hiddenCompanies, [])
        XCTAssertEqual(snap.people.count, 2)

        // Dragging the visible rows keeps a hidden company's slot.
        XCTAssertEqual(SidebarOrderStore.keepingHidden(["c", "b"], previous: ["a", "b", "c"], hidden: ["a"]), ["a", "c", "b"])

        // Folders and tags can't be hidden.
        XCTAssertThrowsError(try org("org.setHidden", ["section": "tags", "keys": ["alpha"], "hidden": true]))

        // Deleting a tag takes it off every item, whatever its case.
        try org("org.deleteTag", ["name": "HIRING"])
        XCTAssertEqual(tags.tags(for: "m1"), ["alpha"])
        XCTAssertEqual(tags.tags(for: "m2"), [])
        XCTAssertEqual(makeSnap().tags.map(\.name), ["alpha"])
        XCTAssertThrowsError(try org("org.deleteTag", ["name": "hiring"])) {
            XCTAssertEqual($0 as? OrganizationError, .unknownTag)
        }
    }

    func testUnhideCustomCompanyAndMergeHiddenCompanyInteroperability() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let orderStore = SidebarOrderStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2"])
        let items = [
            meeting("m1", ["amy@acme.com"], date: "2026-11-28T10:00:00Z"),
            meeting("m2", ["zoe@beta.com"], date: "2026-11-27T10:00:00Z"),
        ]
        func makeSnap() -> WebUIBridge.HomeSnapshot {
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 2, memo: 0),
                items: items, isRecording: false, recordingStartedAt: nil
            )
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore, sidebarOrder: orderStore.snapshot)
            return snap
        }
        func org(_ method: String, _ params: [String: Any]) throws {
            _ = try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore
            )
        }

        // (a) Hide legacy bare domain, promote/create a custom company owning it, then unhide by custom ID.
        try org("org.setHidden", ["section": "companies", "keys": ["acme.com"], "hidden": true])
        let acmeRes = try orgStore.setPersonCompanyWithUndoInfo(email: "amy@acme.com", companyId: "co_custom_acme", companyName: "Acme Custom")
        let acmeCustomID = try XCTUnwrap(acmeRes.companyID)
        try orgStore.addCompanyDomain(companyId: acmeCustomID, rawDomain: "acme.com")

        var snap = makeSnap()
        XCTAssertEqual(snap.companies.map(\.domain), ["beta.com"])
        XCTAssertEqual(snap.hiddenCompanies.map(\.id), [acmeCustomID])

        try org("org.setHidden", ["section": "companies", "keys": [acmeCustomID], "hidden": false])
        XCTAssertEqual(orderStore.snapshot.hidden.companies, [])
        snap = makeSnap()
        XCTAssertTrue(snap.hiddenCompanies.isEmpty)
        XCTAssertEqual(Set(snap.companies.map(\.domain)), ["acme.com", "beta.com"])

        // (b) Merging a custom company whose domain is in sidebar hidden.companies prunes its domains so target stays visible.
        let betaRes = try orgStore.setPersonCompanyWithUndoInfo(email: "zoe@beta.com", companyId: "co_custom_beta", companyName: "Beta Custom")
        let betaCustomID = try XCTUnwrap(betaRes.companyID)
        try orgStore.addCompanyDomain(companyId: betaCustomID, rawDomain: "beta.com")
        try org("org.setHidden", ["section": "companies", "keys": ["beta.com"], "hidden": true])

        try org("org.mergeCompanies", ["fromId": betaCustomID, "intoId": acmeCustomID])
        XCTAssertEqual(orderStore.snapshot.hidden.companies, [])
        snap = makeSnap()
        XCTAssertTrue(snap.hiddenCompanies.isEmpty)
        XCTAssertEqual(snap.companies.map(\.id), [acmeCustomID])
    }

    func testMergeCompaniesRetryPreservesHiddenAndCustomOrderDestination() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let orderStore = SidebarOrderStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2", "m3", "m4"])
        let items = [
            meeting("m1", ["amy@a.com"], date: "2026-11-28T10:00:00Z"),
            meeting("m2", ["bob@b.com"], date: "2026-11-27T10:00:00Z"),
            meeting("m3", ["carol@c.com"], date: "2026-11-26T10:00:00Z"),
            meeting("m4", ["zoe@z.com"], date: "2026-11-25T10:00:00Z"),
        ]
        func makeSnap() -> WebUIBridge.HomeSnapshot {
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 4, memo: 0),
                items: items, isRecording: false, recordingStartedAt: nil
            )
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore, sidebarOrder: orderStore.snapshot)
            return snap
        }
        func org(_ method: String, _ params: [String: Any]) throws {
            _ = try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore
            )
        }

        try orderStore.update(section: .companies, sort: .custom, order: ["co_dom_z.com", "co_dom_b.com", "co_dom_c.com", "co_dom_a.com"])
        try org("org.setHidden", ["section": "companies", "keys": ["co_dom_b.com"], "hidden": true])

        try org("org.mergeCompanies", ["fromId": "co_dom_a.com", "intoId": "co_dom_b.com"])
        XCTAssertEqual(orderStore.snapshot.hidden.companies, ["co_dom_b.com"])
        XCTAssertEqual(orderStore.snapshot.customOrder.companies, ["co_dom_z.com", "co_dom_b.com", "co_dom_c.com"])

        // Repeat the exact merge request; now co_dom_a.com resolves to surviving B so it must be a strict no-op.
        try org("org.mergeCompanies", ["fromId": "co_dom_a.com", "intoId": "co_dom_b.com"])
        XCTAssertEqual(orderStore.snapshot.hidden.companies, ["co_dom_b.com"])
        XCTAssertEqual(orderStore.snapshot.customOrder.companies, ["co_dom_z.com", "co_dom_b.com", "co_dom_c.com"])

        var snap = makeSnap()
        XCTAssertEqual(snap.hiddenCompanies.map(\.domain), ["b.com"])
        XCTAssertEqual(snap.companies.map(\.domain), ["z.com", "c.com"])

        try org("org.setHidden", ["section": "companies", "keys": ["co_dom_b.com"], "hidden": false])
        snap = makeSnap()
        XCTAssertEqual(snap.companies.map(\.domain), ["z.com", "b.com", "c.com"])
    }

    func testDragVisibleCompaniesPreservesHiddenCustomCompanySlot() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let orderStore = SidebarOrderStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2", "m3"])
        let items = [
            meeting("m1", ["alice@alpha.com"], date: "2026-11-28T10:00:00Z"),
            meeting("m2", ["amy@acme.com"], date: "2026-11-27T10:00:00Z"),
            meeting("m3", ["zoe@zeta.com"], date: "2026-11-26T10:00:00Z"),
        ]
        func makeSnap() -> WebUIBridge.HomeSnapshot {
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 3, memo: 0),
                items: items, isRecording: false, recordingStartedAt: nil
            )
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore, sidebarOrder: orderStore.snapshot)
            return snap
        }
        func org(_ method: String, _ params: [String: Any]) throws {
            _ = try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore
            )
        }

        try orderStore.update(section: .companies, sort: .custom, order: ["alpha.com", "acme.com", "zeta.com"])
        let acmeRes = try orgStore.setPersonCompanyWithUndoInfo(email: "amy@acme.com", companyId: "co_custom_acme", companyName: "Acme Custom")
        let acmeCustomID = try XCTUnwrap(acmeRes.companyID)
        try orgStore.addCompanyDomain(companyId: acmeCustomID, rawDomain: "acme.com")

        try org("org.setHidden", ["section": "companies", "keys": [acmeCustomID], "hidden": true])
        try org("org.setSidebarOrder", ["section": "companies", "sort": "custom", "order": ["co_dom_zeta.com", "co_dom_alpha.com"]])

        XCTAssertEqual(orderStore.snapshot.customOrder.companies, ["co_dom_zeta.com", "acme.com", "co_dom_alpha.com"])

        try org("org.setHidden", ["section": "companies", "keys": [acmeCustomID], "hidden": false])
        let snap = makeSnap()
        XCTAssertEqual(snap.companies.map(\.domain), ["zeta.com", "acme.com", "alpha.com"])
    }

    func testMergeDomainlessHiddenSourceIntoSurvivorPreservesSurvivorDomainAlias() throws {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: nil)
        let orderStore = SidebarOrderStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2", "m3", "m4"])
        let items = [
            meeting("m1", ["sam@secret.com"], date: "2026-11-28T10:00:00Z"),
            meeting("m2", ["bob@beta.com"], date: "2026-11-27T10:00:00Z"),
            meeting("m3", ["carol@c.com"], date: "2026-11-26T10:00:00Z"),
            meeting("m4", ["zoe@z.com"], date: "2026-11-25T10:00:00Z"),
        ]
        func makeSnap() -> WebUIBridge.HomeSnapshot {
            var snap = WebUIBridge.HomeSnapshot(
                firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 4, memo: 0),
                items: items, isRecording: false, recordingStartedAt: nil
            )
            WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: nil, orgStore: orgStore, sidebarOrder: orderStore.snapshot)
            return snap
        }
        func org(_ method: String, _ params: [String: Any]) throws {
            _ = try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore
            )
        }

        try orgStore.setCompanyHidden(idOrDomain: "co_dom_secret.com", hidden: true)
        try orgStore.addCompanyDomain(companyId: "co_dom_beta.com", rawDomain: "secret.com")

        try orderStore.update(section: .companies, sort: .custom, order: ["co_dom_z.com", "co_dom_secret.com", "secret.com", "co_dom_c.com"])
        try orderStore.setHidden(["secret.com"], in: .companies, hidden: true)

        try org("org.mergeCompanies", ["fromId": "co_dom_secret.com", "intoId": "co_dom_beta.com"])
        XCTAssertEqual(orderStore.snapshot.customOrder.companies, ["co_dom_z.com", "secret.com", "co_dom_c.com"])
        XCTAssertEqual(orderStore.snapshot.hidden.companies, ["secret.com"])

        var snap = makeSnap()
        XCTAssertEqual(snap.hiddenCompanies.map(\.id), ["co_dom_beta.com"])
        XCTAssertEqual(snap.companies.map(\.domain), ["z.com", "c.com"])

        try org("org.setHidden", ["section": "companies", "keys": ["co_dom_beta.com"], "hidden": false])
        snap = makeSnap()
        XCTAssertEqual(snap.companies.map(\.domain), ["z.com", "beta.com", "c.com"])
    }

    func testSetEntityRuleApplyToExistingRespectsManualAndPersonPrecedenceAndRollsBack() throws {
        let dir = FileManager.default.temporaryDirectory
        let folders = MeetingFolderStore(storageURL: dir.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: dir.appendingPathComponent("org-\(UUID().uuidString).json"))
        let orderStore = SidebarOrderStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(storageURL: dir.appendingPathComponent("ledger-\(UUID().uuidString).json"))
        let assigner = FakeFolderAssigner(meetings: ["m-unfiled", "m-manual", "m-person"])
        assigner.peopleByMeeting = [
            "m-unfiled": [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            "m-manual": [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            "m-person": [MeetingPerson(name: "VIP", email: "vip@acme.com")],
        ]

        func org(_ method: String, _ params: [String: Any]) throws -> WebUIBridge.OrgResult {
            try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore,
                ledger: ledger
            )
        }

        let vcID = try folders.addFolderOrThrow(name: "VCs").id
        let otherID = try folders.addFolderOrThrow(name: "Other").id
        let vipID = try folders.addFolderOrThrow(name: "VIP").id
        _ = try org("org.setEntityRule", ["kind": "person", "value": "vip@acme.com", "folderId": vipID])
        _ = try org("org.addToFolder", ["itemId": "m-manual", "folderId": otherID])

        let res = try org("org.setEntityRule", [
            "kind": "company",
            "value": "co_dom_acme.com",
            "folderId": vcID,
            "applyToExisting": true,
        ])
        XCTAssertEqual(res.changed, true)
        XCTAssertEqual(res.filedCount, 1)
        XCTAssertEqual(res.ruleUndo?.movedMeetings.map(\.meetingId), ["m-unfiled"])
        XCTAssertNil(res.ruleUndo?.previousFolderId)
        XCTAssertEqual(res.ruleUndo?.targetFolderId, vcID)
        XCTAssertEqual(assigner.folderByMeeting["m-unfiled"], vcID)
        XCTAssertEqual(assigner.folderByMeeting["m-manual"], otherID)
        XCTAssertNil(assigner.folderByMeeting["m-person"])
        XCTAssertEqual(orgStore.state.filedByRuleMeetings["m-unfiled"], "rule")
        XCTAssertTrue(ledger.handled.contains("m-unfiled"))
        XCTAssertNil(orgStore.state.filedByRuleMeetings["m-manual"])

        let undoData = try JSONEncoder().encode(try XCTUnwrap(res.ruleUndo))
        let undoParams = try XCTUnwrap(try JSONSerialization.jsonObject(with: undoData) as? [String: Any])
        let revBeforeFail = orgStore.companyGraphRevision

        assigner.failBatchAssign = true
        XCTAssertThrowsError(try org("org.setEntityRule", [
            "kind": "company",
            "value": "co_dom_acme.com",
            "folderId": otherID,
            "applyToExisting": true,
        ]))
        XCTAssertEqual(orgStore.companyGraphRevision, revBeforeFail)
        XCTAssertEqual(orgStore.currentEntityRuleFolderID(kind: .company, value: "co_dom_acme.com"), vcID)
        XCTAssertEqual(assigner.folderByMeeting["m-unfiled"], vcID)

        // Prior undo token must still work after the failed write rolled back.
        assigner.failBatchAssign = false
        let undoRes = try org("org.undoEntityRule", undoParams)
        XCTAssertEqual(undoRes.changed, true)
        XCTAssertEqual(undoRes.restoredCount, 1)
        XCTAssertNil(assigner.folderByMeeting["m-unfiled"])
        XCTAssertNil(orgStore.currentEntityRuleFolderID(kind: .company, value: "co_dom_acme.com"))
    }

    func testSetEntityRuleFutureOnlyMarksSkippedHandledAndUndoRestoresBoth() throws {
        let dir = FileManager.default.temporaryDirectory
        let folders = MeetingFolderStore(storageURL: dir.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: dir.appendingPathComponent("org-\(UUID().uuidString).json"))
        let orderStore = SidebarOrderStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(storageURL: dir.appendingPathComponent("ledger-\(UUID().uuidString).json"))
        let assigner = FakeFolderAssigner(meetings: ["m1"])
        assigner.peopleByMeeting = ["m1": [MeetingPerson(name: "Ana", email: "ana@sequoia.com")]]

        func org(_ method: String, _ params: [String: Any]) throws -> WebUIBridge.OrgResult {
            try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore,
                ledger: ledger
            )
        }

        let vcID = try folders.addFolderOrThrow(name: "VCs").id
        let res = try org("org.setEntityRule", [
            "kind": "company",
            "value": "co_dom_sequoia.com",
            "folderId": vcID,
            "applyToExisting": false,
        ])
        XCTAssertEqual(res.changed, true)
        XCTAssertEqual(res.filedCount, 0)
        XCTAssertNil(assigner.folderByMeeting["m1"])
        XCTAssertTrue(ledger.handled.contains("m1"))
        let undo = try XCTUnwrap(res.ruleUndo)
        XCTAssertEqual(undo.skippedHandledIds, ["m1"])

        let undoData = try JSONEncoder().encode(undo)
        let undoParams = try XCTUnwrap(try JSONSerialization.jsonObject(with: undoData) as? [String: Any])
        let undoRes = try org("org.undoEntityRule", undoParams)
        XCTAssertEqual(undoRes.changed, true)
        XCTAssertEqual(undoRes.restoredCount, 0)
        XCTAssertNil(orgStore.currentEntityRuleFolderID(kind: .company, value: "co_dom_sequoia.com"))
        XCTAssertFalse(ledger.handled.contains("m1"))
    }

    func testSetEntityRuleMovesPriorRuleFiledAndUndoSkipsPostDropManualMovesAndStaleRevision() throws {
        let dir = FileManager.default.temporaryDirectory
        let folders = MeetingFolderStore(storageURL: dir.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: dir.appendingPathComponent("org-\(UUID().uuidString).json"))
        let orderStore = SidebarOrderStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(storageURL: dir.appendingPathComponent("ledger-\(UUID().uuidString).json"))
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2", "m3"])
        assigner.peopleByMeeting = [
            "m1": [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            "m2": [MeetingPerson(name: "Ben", email: "ben@acme.com")],
            "m3": [MeetingPerson(name: "Cal", email: "cal@acme.com")],
        ]

        func org(_ method: String, _ params: [String: Any]) throws -> WebUIBridge.OrgResult {
            try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore,
                ledger: ledger
            )
        }

        let folderA = try folders.addFolderOrThrow(name: "Folder A").id
        let folderB = try folders.addFolderOrThrow(name: "Folder B").id
        let manualID = try folders.addFolderOrThrow(name: "Manual").id
        _ = try org("org.addToFolder", ["itemId": "m3", "folderId": manualID])

        let first = try org("org.setEntityRule", [
            "kind": "company",
            "value": "co_dom_acme.com",
            "folderId": folderA,
            "applyToExisting": true,
        ])
        XCTAssertEqual(first.filedCount, 2)

        let moved = try org("org.setEntityRule", [
            "kind": "company",
            "value": "co_dom_acme.com",
            "folderId": folderB,
            "applyToExisting": true,
        ])
        XCTAssertEqual(moved.filedCount, 2)
        XCTAssertEqual(assigner.folderByMeeting["m1"], folderB)
        XCTAssertEqual(assigner.folderByMeeting["m2"], folderB)
        XCTAssertEqual(assigner.folderByMeeting["m3"], manualID)

        // Manually move m2 after the rule change; undo must leave m2 in Manual.
        _ = try org("org.addToFolder", ["itemId": "m2", "folderId": manualID])

        let moveUndo = try XCTUnwrap(moved.ruleUndo)
        let undoData = try JSONEncoder().encode(moveUndo)
        let undoParams = try XCTUnwrap(try JSONSerialization.jsonObject(with: undoData) as? [String: Any])
        let undoRes = try org("org.undoEntityRule", undoParams)
        XCTAssertEqual(undoRes.changed, true)
        XCTAssertEqual(undoRes.restoredCount, 1)
        XCTAssertEqual(orgStore.currentEntityRuleFolderID(kind: .company, value: "co_dom_acme.com"), folderA)
        XCTAssertEqual(assigner.folderByMeeting["m1"], folderA)
        XCTAssertEqual(orgStore.state.filedByRuleMeetings["m1"], "rule")
        XCTAssertEqual(assigner.folderByMeeting["m2"], manualID)
        XCTAssertEqual(assigner.folderByMeeting["m3"], manualID)

        // Replaying with stale expectedRevision must no-op.
        let staleRes = try org("org.undoEntityRule", undoParams)
        XCTAssertEqual(staleRes.changed, false)
        XCTAssertEqual(staleRes.restoredCount, 0)
    }

    func testCustomCompanyRuleUnificationOrderPreservationMaxAffectedAndFutureLedgerGuards() throws {
        let dir = FileManager.default.temporaryDirectory
        let folders = MeetingFolderStore(storageURL: dir.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let orgStore = OrganizationStore(fileURL: dir.appendingPathComponent("org-\(UUID().uuidString).json"))
        let orderStore = SidebarOrderStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(storageURL: dir.appendingPathComponent("ledger-\(UUID().uuidString).json"))
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2"])
        assigner.peopleByMeeting = [
            "m1": [MeetingPerson(name: "Ana", email: "ana@acme.com")],
            "m2": [MeetingPerson(name: "Bob", email: "bob@beta.com")],
        ]

        func org(_ method: String, _ params: [String: Any]) throws -> WebUIBridge.OrgResult {
            try WebUIBridge.applyOrganization(
                method: method,
                params: params,
                folders: folders,
                assigner: assigner,
                tags: tags,
                orgStore: orgStore,
                sidebarOrder: orderStore,
                ledger: ledger
            )
        }

        let folderA = try folders.addFolderOrThrow(name: "Alpha").id
        let folderB = try folders.addFolderOrThrow(name: "Beta").id
        let manual = try folders.addFolderOrThrow(name: "Manual").id

        // 1. Custom company owns acme.com alongside an existing bare acme.com -> folderA rule.
        _ = try orgStore.addRule(folderId: folderA, kind: .company, value: "acme.com")
        _ = try orgStore.addRule(folderId: folderB, kind: .company, value: "beta.com")
        let customID = try XCTUnwrap(
            try orgStore.setPersonCompany(email: "founder@stealth.io", companyId: "co_custom_acme", companyName: "Acme Holdings")
        )
        try orgStore.addCompanyDomain(companyId: customID, rawDomain: "acme.com")
        XCTAssertTrue(customID.hasPrefix("co_"))

        // Moving custom company via maxAffectedCount=0 blocks without writing.
        let blocked = try org("org.setEntityRule", [
            "kind": "company",
            "value": customID,
            "folderId": folderB,
            "applyToExisting": true,
            "maxAffectedCount": 0,
        ])
        XCTAssertEqual(blocked.confirmationRequired, true)
        XCTAssertEqual(blocked.affectedCount, 1)
        XCTAssertEqual(orgStore.currentEntityRuleFolderID(kind: .company, value: "acme.com"), folderA)

        // Dropping customID onto folderB replaces the acme.com rule instead of appending a duplicate, and unassign removes it completely.
        let moved = try org("org.setEntityRule", [
            "kind": "company",
            "value": customID,
            "folderId": folderB,
            "applyToExisting": true,
        ])
        XCTAssertEqual(moved.filedCount, 1)
        XCTAssertEqual(orgStore.state.rules.count, 2)
        XCTAssertEqual(orgStore.currentEntityRuleFolderID(kind: .company, value: "acme.com"), folderB)
        XCTAssertEqual(orgStore.currentEntityRuleFolderID(kind: .company, value: customID), folderB)

        let unassign = try org("org.setEntityRule", ["kind": "company", "value": customID, "folderId": NSNull()])
        XCTAssertEqual(unassign.changed, true)
        XCTAssertEqual(orgStore.state.rules.count, 1)

        // Undoing unassignment restores exact rule ID & order ahead of beta.com rule.
        let unassignData = try JSONEncoder().encode(try XCTUnwrap(unassign.ruleUndo))
        let unassignParams = try XCTUnwrap(try JSONSerialization.jsonObject(with: unassignData) as? [String: Any])
        let undoUnassign = try org("org.undoEntityRule", unassignParams)
        XCTAssertEqual(undoUnassign.changed, true)
        XCTAssertEqual(orgStore.state.rules.count, 2)
        XCTAssertEqual(orgStore.state.rules[0].folderId, folderB)
        XCTAssertEqual(orgStore.state.rules[0].value, customID)
        XCTAssertEqual(orgStore.state.rules[1].value, "beta.com")

        // 2. Future-only Undo does NOT unmark a meeting that was manually filed afterward, and consumes its revision on ledger-only Undo.
        _ = try orgStore.addRule(folderId: folderA, kind: .company, value: "gamma.com")
        let futureAssigner = FakeFolderAssigner(meetings: ["mg1", "mg2"])
        futureAssigner.peopleByMeeting = [
            "mg1": [MeetingPerson(name: "G1", email: "g1@gamma.com")],
            "mg2": [MeetingPerson(name: "G2", email: "g2@gamma.com")],
        ]
        let fut = try WebUIBridge.applyOrganization(
            method: "org.setEntityRule",
            params: ["kind": "company", "value": "gamma.com", "folderId": folderA, "applyToExisting": false],
            folders: folders,
            assigner: futureAssigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: orderStore,
            ledger: ledger
        )
        XCTAssertEqual(fut.changed, true)
        // Manually file mg1 after future-only setup.
        _ = try WebUIBridge.applyOrganization(
            method: "org.addToFolder",
            params: ["itemId": "mg1", "folderId": manual],
            folders: folders,
            assigner: futureAssigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: orderStore,
            ledger: ledger
        )
        let futUndoData = try JSONEncoder().encode(try XCTUnwrap(fut.ruleUndo))
        let futUndoParams = try XCTUnwrap(try JSONSerialization.jsonObject(with: futUndoData) as? [String: Any])
        let undoFut = try WebUIBridge.applyOrganization(
            method: "org.undoEntityRule",
            params: futUndoParams,
            folders: folders,
            assigner: futureAssigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: orderStore,
            ledger: ledger
        )
        XCTAssertEqual(undoFut.changed, true)
        XCTAssertTrue(ledger.handled.contains("mg1"), "manually filed meeting stays marked handled")
        XCTAssertFalse(ledger.handled.contains("mg2"), "untouched unfiled meeting is unmarked")
        // Replaying ledger-only undo must return changed == false.
        let replayFut = try WebUIBridge.applyOrganization(
            method: "org.undoEntityRule",
            params: futUndoParams,
            folders: folders,
            assigner: futureAssigner,
            tags: tags,
            orgStore: orgStore,
            sidebarOrder: orderStore,
            ledger: ledger
        )
        XCTAssertEqual(replayFut.changed, false)
    }

    func testPersonMergeUnmergeDismissAutoFilerAndBackwardsCompatibleStateDecode() throws {
        let orgDir = FileManager.default.temporaryDirectory.appendingPathComponent("org-person-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: orgDir) }
        let orgStore = OrganizationStore(fileURL: orgDir.appendingPathComponent("org.json"))
        let folderA = "folder-acme"

        _ = try orgStore.addRule(folderId: folderA, kind: .person, value: "alex@newco.com")
        try orgStore.setPersonHidden(key: "alex@newco.com", hidden: true)

        let mergeRes = try orgStore.mergePeople(
            primaryKey: "alex@acme.com",
            sourceKeys: ["alex@newco.com", "alex.chen@gmail.com"],
            displayName: "Alex Chen",
            rejectedKeys: ["alex@stranger.com"]
        )
        XCTAssertEqual(mergeRes.primaryKey, "alex@acme.com")
        XCTAssertEqual(Set(mergeRes.consumedKeys), ["alex@newco.com", "alex.chen@gmail.com"])
        XCTAssertEqual(Set(mergeRes.mergedKeys), ["alex@acme.com", "alex@newco.com", "alex.chen@gmail.com"])
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@newco.com"), "alex@acme.com")
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex.chen@gmail.com"), "alex@acme.com")
        XCTAssertTrue(orgStore.allPersonKeys(for: "alex@newco.com").contains("alex.chen@gmail.com"))
        XCTAssertEqual(orgStore.state.rules.first?.value, "alex@acme.com", "Merged source rules migrate to primary")
        XCTAssertFalse(orgStore.state.hiddenPeople.contains("alex@newco.com"), "Visible primary un-hides merged alias")
        XCTAssertTrue(orgStore.state.dismissedPersonMerges.contains("alex@acme.com|alex@stranger.com"))

        let candidates = [
            MeetingAutoFiler.Candidate(
                itemID: "m-alias",
                title: "Sync",
                people: [MeetingPerson(name: "Alex Chen", email: "alex.chen@gmail.com")],
                folderID: nil
            )
        ]
        let plan = MeetingAutoFiler.plan(
            meetings: candidates,
            folders: [MeetingAutoFiler.Folder(id: folderA, name: "Acme Rollout")],
            rules: orgStore.state.rules.map { MeetingAutoFiler.Rule(id: $0.id, folderID: $0.folderId, kind: $0.kind, value: $0.value) },
            ownDomains: [],
            handled: [],
            canonicalPersonKey: { orgStore.canonicalPersonKey(for: $0) }
        )
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan.first?.folderID, folderA)

        XCTAssertTrue(try orgStore.unmergePersonAlias(primaryKey: "alex@acme.com", aliasKey: "alex@newco.com"))
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@newco.com"), "alex@newco.com")
        XCTAssertTrue(orgStore.state.dismissedPersonMerges.contains("alex@acme.com|alex@newco.com"))

        try orgStore.dismissPersonMerge(keys: ["sam@a.com", "sam@b.com"])
        XCTAssertTrue(orgStore.state.dismissedPersonMerges.contains("sam@a.com|sam@b.com"))

        // Backwards compatibility: older org JSON without `people` or `dismissedPersonMerges` must decode cleanly.
        let legacyJSON = #"{"companies":[],"rules":[],"selfEmails":[],"notSelfEmails":[],"hiddenPeople":[],"dismissedFilingSuggestions":[],"dismissedRuleOffers":[],"dismissedPersonLinks":[]}"#
        let decodedLegacy = try JSONDecoder().decode(OrganizationStore.State.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.people.isEmpty)
        XCTAssertTrue(decodedLegacy.dismissedPersonMerges.isEmpty)
    }

    func testPersonMergeTargetedUndoPreservesNewRulesAndNormalizesNameOnlyKeys() throws {
        let orgDir = FileManager.default.temporaryDirectory.appendingPathComponent("org-person-undo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: orgDir) }
        let orgStore = OrganizationStore(fileURL: orgDir.appendingPathComponent("org.json"))

        _ = try orgStore.addRule(folderId: "folder-a", kind: .person, value: "alex@newco.com")
        let mergeRes = try orgStore.mergePeople(
            primaryKey: "alex@acme.com",
            sourceKeys: ["alex@newco.com"],
            displayName: "Alex Chen"
        )
        let delta = try XCTUnwrap(mergeRes.undoDelta)

        // Add unrelated rule after merge; Undo must restore alex@newco.com without deleting bob@other.com.
        _ = try orgStore.addRule(folderId: "folder-b", kind: .person, value: "bob@other.com")
        XCTAssertTrue(try orgStore.undoPersonMerge(delta))
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@newco.com"), "alex@newco.com")
        XCTAssertTrue(orgStore.state.rules.contains(where: { $0.value == "alex@newco.com" && $0.folderId == "folder-a" }))
        XCTAssertTrue(orgStore.state.rules.contains(where: { $0.value == "bob@other.com" && $0.folderId == "folder-b" }))

        // Re-applying delta restores merge cleanly while preserving bob@other.com.
        XCTAssertTrue(try orgStore.reapplyPersonMerge(delta))
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@newco.com"), "alex@acme.com")
        XCTAssertTrue(orgStore.state.rules.contains(where: { $0.value == "bob@other.com" && $0.folderId == "folder-b" }))

        // Unmerge delta + undoUnmergePersonAlias + dismiss undo + canonicalEnrollmentTarget.
        let unmergeRes = try orgStore.unmergePersonAliasWithDelta(primaryKey: "alex@acme.com", aliasKey: "alex@newco.com")
        XCTAssertTrue(unmergeRes.changed)
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@newco.com"), "alex@newco.com")
        let uDelta = try XCTUnwrap(unmergeRes.undoDelta)
        XCTAssertTrue(try orgStore.undoUnmergePersonAlias(uDelta))
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@newco.com"), "alex@acme.com")
        let target = OrganizationStore.canonicalEnrollmentTarget(
            forKey: "alex@newco.com",
            displayName: "Alex C.",
            email: "alex@newco.com",
            records: orgStore.state.people
        )
        XCTAssertEqual(target?.personKey, "alex@acme.com")

        let addedDismiss = try orgStore.dismissPersonMerge(keys: ["sam@a.com", "sam@b.com"])
        XCTAssertEqual(addedDismiss, ["sam@a.com|sam@b.com"])
        try orgStore.undoDismissPersonMerge(addedPairs: addedDismiss)
        XCTAssertFalse(orgStore.state.dismissedPersonMerges.contains("sam@a.com|sam@b.com"))

        // Name-only keys normalize equivalently across name:pat and pat.
        _ = try orgStore.mergePeople(primaryKey: "pat@acme.com", sourceKeys: ["name:pat"], displayName: "Pat")
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "pat"), "pat@acme.com")
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "name:pat"), "pat@acme.com")
        try orgStore.setPersonHidden(key: "bob", hidden: true)
        XCTAssertTrue(orgStore.isHiddenPerson(key: "name:bob"))
    }

    func testNameOnlyPrimaryMergeDeterministicSummaryAndCleanUnmerge() throws {
        let orgDir = FileManager.default.temporaryDirectory.appendingPathComponent("org-name-primary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: orgDir) }
        let orgStore = OrganizationStore(fileURL: orgDir.appendingPathComponent("org.json"))

        _ = try orgStore.mergePeople(
            primaryKey: "alex chen",
            sourceKeys: ["alex@acme.com"],
            displayName: "Alex Chen"
        )
        let recordAfterMerge = try XCTUnwrap(orgStore.personRecord(for: "alex chen"))
        XCTAssertNil(recordAfterMerge.primaryEmail, "Merging an email alias into a name-only primary must not store the alias in primaryEmail")
        XCTAssertEqual(recordAfterMerge.aliasKeys, ["alex@acme.com"])

        let aliasMeeting = WebUIBridge.Item(
            id: "m-alias-first",
            kind: "meeting",
            title: "Alias First",
            text: "",
            date: "2026-12-10T10:00:00Z",
            appName: "Zoom",
            bundleId: nil,
            url: nil,
            durationSeconds: 60,
            wordCount: 10,
            people: [MeetingPerson(name: "Alex", email: "alex@acme.com")]
        )
        let nameOnlyMeeting = WebUIBridge.Item(
            id: "m-name-second",
            kind: "meeting",
            title: "Name Only",
            text: "",
            date: "2026-12-09T10:00:00Z",
            appName: "Zoom",
            bundleId: nil,
            url: nil,
            durationSeconds: 60,
            wordCount: 10,
            people: [MeetingPerson(name: "Alex Chen", email: nil)]
        )

        let summaryAliasFirst = try XCTUnwrap(WebUIBridge.people(
            in: [aliasMeeting, nameOnlyMeeting],
            selfEmails: [],
            companyByEmail: [:],
            orgStore: orgStore,
            limit: 10
        ).first)
        let summaryNameFirst = try XCTUnwrap(WebUIBridge.people(
            in: [nameOnlyMeeting, aliasMeeting],
            selfEmails: [],
            companyByEmail: [:],
            orgStore: orgStore,
            limit: 10
        ).first)

        for summary in [summaryAliasFirst, summaryNameFirst] {
            XCTAssertEqual(summary.key, "alex chen")
            XCTAssertEqual(summary.email, "alex@acme.com")
            XCTAssertEqual(summary.emails, ["alex@acme.com"])
            XCTAssertEqual(summary.aliasKeys, ["alex@acme.com"])
        }

        XCTAssertTrue(try orgStore.unmergePersonAlias(primaryKey: "alex chen", aliasKey: "alex@acme.com"))
        XCTAssertNil(orgStore.personRecord(for: "alex chen"))
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "alex@acme.com"), "alex@acme.com")
    }

    func testVaultRollbackConcurrentModificationSurfacesRollbackFailed() throws {
        let vaultRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("org-vault-rollback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: vaultRoot) }
        let vault = MeetingVoiceprintVault(rootURL: vaultRoot)

        var vecA = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        vecA[0] = 1.0
        var vecB = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        vecB[1] = 1.0
        var vecC = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        vecC[0] = 1.0
        vecC[2] = 0.1
        let m1 = UUID(), m2 = UUID(), mConcurrent = UUID()

        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Alice", email: "a@acme.com", embedding: vecA, speechSeconds: 15, sourceMeetingID: m1))
        XCTAssertTrue(try vault.enrollOrUpdate(displayName: "Bob", email: "b@newco.com", embedding: vecB, speechSeconds: 20, sourceMeetingID: m2))
        let (_, undoOpt) = try vault.mergeVoiceprints(primaryKey: "a@acme.com", sourceKeys: ["b@newco.com"])
        let undo = try XCTUnwrap(undoOpt)

        // Concurrent enrollment modifies the merged profile after merge but before rollback.
        XCTAssertTrue(try vault.enrollOrUpdate(
            displayName: "Alice",
            email: "a@acme.com",
            embedding: vecC,
            speechSeconds: 18,
            sourceMeetingID: mConcurrent,
            allowOutlierOverride: true
        ))

        XCTAssertThrowsError(
            try AppState.executeRollbackSteps(
                [("voiceprint vault", {
                    try AppState.restoreVaultSnapshotOrThrow(vault, snapshot: undo)
                })],
                originalError: OrganizationError.saveFailed
            )
        ) { error in
            guard case OrganizationError.rollbackFailed(let details) = error else {
                return XCTFail("Expected OrganizationError.rollbackFailed, got \(error)")
            }
            XCTAssertTrue(details.contains("voiceprint vault"), "Expected failure details to name 'voiceprint vault', got: \(details)")
        }

        // Newer concurrent sample remains protected inside the merged voiceprint.
        let current = try XCTUnwrap(vault.voiceprint(forPersonKey: "a@acme.com"))
        XCTAssertTrue(current.contributions?.contains(where: { $0.meetingID == mConcurrent }) == true)
    }

    func testUnmergePromotedVaultKeyResolvesOwningOrganizationRecord() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("org-unmerge-promoted-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let orgStore = OrganizationStore(fileURL: dir.appendingPathComponent("org.json"))

        // Name-only Org record owns the merged alias while Vault later promotes primary to sam@acme.com.
        _ = try orgStore.mergePeople(
            primaryKey: "sam",
            sourceKeys: ["sam@old.com"],
            displayName: "Sam"
        )
        XCTAssertNil(orgStore.personRecord(for: "sam@acme.com"))

        let resolvedWithoutDirect = AppState.resolvedOrgUnmergePrimaryKey(
            primaryKey: "sam@acme.com",
            aliasKey: "sam@old.com",
            orgStore: orgStore
        )
        XCTAssertEqual(resolvedWithoutDirect, "sam")

        // Even if a separate sam@acme.com record exists without the alias, still resolve "sam" as owner.
        _ = try orgStore.mergePeople(
            primaryKey: "sam@acme.com",
            sourceKeys: ["sam@other.com"],
            displayName: "Sam Work"
        )
        XCTAssertNotNil(orgStore.personRecord(for: "sam@acme.com"))
        let resolvedWithSeparateDirect = AppState.resolvedOrgUnmergePrimaryKey(
            primaryKey: "sam@acme.com",
            aliasKey: "sam@old.com",
            orgStore: orgStore
        )
        XCTAssertEqual(resolvedWithSeparateDirect, "sam")

        let unmerged = try orgStore.unmergePersonAliasWithDelta(
            primaryKey: resolvedWithSeparateDirect,
            aliasKey: "sam@old.com",
            dismissPair: true,
            notify: false
        )
        XCTAssertTrue(unmerged.changed)
        XCTAssertNil(orgStore.personRecord(for: "sam"))
        XCTAssertEqual(orgStore.canonicalPersonKey(for: "sam@old.com"), "sam@old.com")

        // Once unmerged, resolution falls back to the requested primary key rather than returning aliasKey.
        let resolvedAfterUnmerge = AppState.resolvedOrgUnmergePrimaryKey(
            primaryKey: "sam@acme.com",
            aliasKey: "sam@old.com",
            orgStore: orgStore
        )
        XCTAssertEqual(resolvedAfterUnmerge, "sam@acme.com")
    }
}
