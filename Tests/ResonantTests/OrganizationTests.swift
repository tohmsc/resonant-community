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

    /// Unfiled meetings go to the folder named after their company; filed,
    /// already-handled, personal-domain and own-domain meetings are left alone.
    func testAutoFilePlanUsesFolderNamedAfterCompany() {
        func m(_ id: String, _ emails: [String], folder: String? = nil) -> MeetingAutoFiler.Candidate {
            .init(itemID: id, people: emails.map { MeetingPerson(name: nil, email: $0) }, folderID: folder)
        }
        let folders: [MeetingAutoFiler.Folder] = [.init(id: "f-acme", name: "Acme"), .init(id: "f-globex", name: " globex "), .init(id: "f-other", name: "Hiring")]
        let plan = MeetingAutoFiler.plan(
            meetings: [
                m("1", ["ana@acme.com"]),
                m("2", ["ana@acme.com"], folder: "f-other"),         // already filed
                m("3", ["ana@acme.com"]),                            // handled before (you took it out)
                m("4", ["dee@gmail.com"]),                           // personal domain
                m("5", ["me@resonant.com"]),                         // own company
                m("6", ["cy@globex.io", "di@globex.io", "ana@acme.com"]), // most people wins
                m("7", ["zed@initech.com"]),                         // no folder for this company
            ],
            folders: folders,
            ownDomains: ["resonant.com"],
            handled: ["3"]
        )
        XCTAssertEqual(plan.map(\.itemID), ["1", "6"])
        XCTAssertEqual(plan.map(\.folderID), ["f-acme", "f-globex"])
    }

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
        let people = [p("A", "a@gmail.com"), p("B", "b@resonant.com"), p("C", "c@globex.com"), p("D", "d@globex.com")]
        let s = OrganizationSuggester.suggestions(forItem: "m", people: people, folders: [], peopleByItem: ["m": people], ownDomains: ["resonant.com"])
        XCTAssertEqual(s, [.init(kind: "newFolder", folderID: nil, name: "Globex", reason: "People from globex.com are in this meeting")])

        let onlyPersonal = [p("A", "a@gmail.com"), p("B", "b@resonant.com")]
        XCTAssertTrue(OrganizationSuggester.suggestions(forItem: "m", people: onlyPersonal, folders: [], peopleByItem: [:], ownDomains: ["resonant.com"]).isEmpty)

        let existing = OrganizationSuggester.FolderMembers(id: "g", name: "globex", order: 0, itemIDs: [])
        XCTAssertTrue(OrganizationSuggester.suggestions(forItem: "m", people: people, folders: [existing], peopleByItem: ["m": people], ownDomains: ["resonant.com"]).isEmpty,
                      "no duplicate new-folder suggestion when a folder by that name exists")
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
    var meetings: Set<String>
    init(meetings: Set<String>) { self.meetings = meetings }
    func assign(folderID: String?, toMeeting meetingID: String) throws {
        guard meetings.contains(meetingID) else { throw OrganizationError.notAMeeting }
        folderByMeeting[meetingID] = folderID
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

    /// The whole loop on main's folders: suggest a new folder, accept it (the
    /// meeting's folderID is set), and the next meeting with that company
    /// suggests the folder. Built-ins come along; tags and people too.
    func testSuggestAcceptAndLearnLoopOnMeetingFolders() throws {
        let folders = folderStore()
        let tags = TagStore(fileURL: nil)
        let assigner = FakeFolderAssigner(meetings: ["m1", "m2"])
        let items = [
            meeting("m1", ["ana@globex.com", "thomas@supercenter.app"], date: "2026-11-25T10:00:00Z"),
            meeting("m2", ["ben@globex.com", "thomas@supercenter.app"], date: "2026-11-26T10:00:00Z"),
            WebUIBridge.Item(id: "memo1", kind: "memo", title: "Walk", text: "", date: "2026-11-26T09:00:00Z",
                             appName: nil, bundleId: nil, url: nil, durationSeconds: 30, wordCount: 5),
        ]

        var snap = snapshot(items, assigner: assigner)
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: "thomas@supercenter.app")
        XCTAssertEqual(snap.folders.filter(\.builtIn).map(\.name), ["1:1s", "Product & Eng", "Customers", "Team & Strategy"])
        XCTAssertEqual(snap.items[0].suggestions.first?.kind, "newFolder")
        XCTAssertEqual(snap.items[0].suggestions.first?.name, "Globex")
        XCTAssertEqual(snap.people.map(\.name), ["Ben", "Ana"])

        let created = try WebUIBridge.applyOrganization(method: "org.createFolder", params: ["name": "Globex", "itemId": "m1"], folders: folders, assigner: assigner, tags: tags)
        let globex = try XCTUnwrap(created.folderId)
        XCTAssertEqual(assigner.folderByMeeting["m1"], globex)
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(method: "org.addToFolder", params: ["itemId": "memo1", "folderId": globex], folders: folders, assigner: assigner, tags: tags)) {
            XCTAssertEqual($0 as? OrganizationError, .notAMeeting, "only meetings go in folders")
        }
        _ = try WebUIBridge.applyOrganization(method: "org.setTags", params: ["itemId": "memo1", "tags": ["#walk"]], folders: folders, assigner: assigner, tags: tags)

        snap = snapshot(items, assigner: assigner)
        WebUIBridge.organize(&snap, folders: folders.folders, tags: tags, userEmail: "thomas@supercenter.app")
        XCTAssertEqual(snap.folders.first { $0.id == globex }?.count, 1)
        XCTAssertTrue(snap.items[0].suggestions.isEmpty, "filed meetings get no suggestion")
        XCTAssertEqual(snap.items[1].suggestions, [.init(kind: "folder", folderID: globex, name: "Globex", reason: "1 meeting with globex.com is here")])
        XCTAssertEqual(snap.items[2].tags, ["walk"])

        // Names are unique against built-ins too; built-ins can be renamed but not deleted.
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(method: "org.createFolder", params: ["name": "customers"], folders: folders, assigner: assigner, tags: tags))
        _ = try WebUIBridge.applyOrganization(method: "org.renameFolder", params: ["folderId": "customers", "name": "Clients"], folders: folders, assigner: assigner, tags: tags)
        XCTAssertEqual(folders.folder(for: "customers")?.name, "Clients")
        XCTAssertThrowsError(try WebUIBridge.applyOrganization(method: "org.deleteFolder", params: ["folderId": "customers"], folders: folders, assigner: assigner, tags: tags)) {
            XCTAssertEqual($0 as? OrganizationError, .builtInFolder)
        }

        // Removing and deleting.
        _ = try WebUIBridge.applyOrganization(method: "org.removeFromFolder", params: ["itemId": "m1"], folders: folders, assigner: assigner, tags: tags)
        XCTAssertNil(assigner.folderByMeeting["m1"] ?? nil)
        _ = try WebUIBridge.applyOrganization(method: "org.deleteFolder", params: ["folderId": globex], folders: folders, assigner: assigner, tags: tags)
        XCTAssertNil(folders.folder(for: globex))
    }

    func testDeletedFolderAssignmentsAreDropped() {
        let folders = folderStore()
        var snap = WebUIBridge.HomeSnapshot(firstName: nil, wordsToday: 0, counts: .init(dictation: 0, meeting: 1, memo: 0),
                                            items: [meeting("m1", ["a@acme.com"])], isRecording: false, recordingStartedAt: nil)
        snap.items[0].folderIds = ["gone"]
        WebUIBridge.organize(&snap, folders: folders.folders, tags: TagStore(fileURL: nil), userEmail: nil)
        XCTAssertEqual(snap.items[0].folderIds, [])
    }

    func testFeedItemMetadataCarriesPeopleAndFolder() {
        let item = FeedItem(id: UUID(), kind: .meeting, text: "Weekly", date: Date(), appName: "Zoom", bundleId: nil,
                            contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil,
                            metadata: ["attendeeNames": "Ana\nBen", "attendeeEmails": "ana@acme.com\nben@acme.com", "folderID": "customers"])
        XCTAssertEqual(WebUIBridge.people(of: item).map(\.email), ["ana@acme.com", "ben@acme.com"])
        XCTAssertEqual(WebUIBridge.items(from: [item]).first?.folderIds, ["customers"])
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
