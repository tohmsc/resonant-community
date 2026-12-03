import Foundation
import XCTest
@testable import Resonant

final class MeetingTemplateAndFolderStoreTests: XCTestCase {

    @MainActor
    func testTemplateStoreBuiltInsAutoSuggestionAndCustomPersistence() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("templates.json")
        let store = MeetingTemplateStore(storageURL: storeURL)

        XCTAssertEqual(MeetingTemplate.builtInTemplates.count, 9)
        XCTAssertEqual(store.allTemplates.count, 9)

        XCTAssertEqual(
            store.suggestedTemplate(forTitle: "Weekly Engineering Standup", attendeeCount: 5, defaultTemplateID: "default").id,
            "standup"
        )
        XCTAssertEqual(
            store.suggestedTemplate(forTitle: "Customer Discovery Call", attendeeCount: 3, defaultTemplateID: "default").id,
            "customer_discovery"
        )
        XCTAssertEqual(
            store.suggestedTemplate(forTitle: "Coffee Chat", attendeeCount: 2, defaultTemplateID: "default").id,
            "one_on_one"
        )

        var custom = store.addTemplate(
            name: "Board Prep",
            summary: "Executive metrics and board risks.",
            iconName: "chart.bar",
            sections: [
                MeetingTemplate.SectionSpec(title: "Metrics", guidance: "ARR and retention", kind: .keyPoints),
                MeetingTemplate.SectionSpec(title: "Asks", guidance: "Decisions from board", kind: .decisions),
            ]
        )
        XCTAssertFalse(custom.isBuiltIn)
        XCTAssertEqual(store.allTemplates.count, 10)

        custom.name = "Board Meeting Prep"
        store.updateCustomTemplate(custom)

        let reloaded = MeetingTemplateStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.customTemplates.count, 1)
        XCTAssertEqual(reloaded.template(for: custom.id).name, "Board Meeting Prep")

        // Built-in templates cannot be deleted
        reloaded.deleteCustomTemplate(id: "default")
        XCTAssertEqual(reloaded.allTemplates.count, 10)

        reloaded.deleteCustomTemplate(id: custom.id)
        XCTAssertEqual(reloaded.customTemplates.count, 0)
    }

    @MainActor
    func testFolderStoreCleanStartTemplatesAssignmentAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("folders.json")
        let store = MeetingFolderStore(storageURL: storeURL)

        XCTAssertTrue(MeetingFolder.builtInFolders.isEmpty)
        XCTAssertTrue(store.folders.isEmpty)
        XCTAssertEqual(MeetingFolder.projectTemplates.count, 6)

        let template = try XCTUnwrap(MeetingFolder.projectTemplates.first { $0.id == "engineering" })
        let engineering = store.addFolder(
            id: template.id,
            name: template.name,
            origin: "template",
            iconName: template.iconName,
            colorHex: template.colorHex
        )
        let custom = store.addFolder(name: "Design Crits", iconName: "paintbrush", colorHex: "#FF6600")
        XCTAssertEqual(store.folders.count, 2)
        XCTAssertEqual(store.folder(for: custom.id)?.name, "Design Crits")

        store.updateFolder(id: custom.id, name: "UX Crits")
        let reloaded = MeetingFolderStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.folder(for: custom.id)?.name, "UX Crits")
        XCTAssertEqual(reloaded.folder(for: engineering.id)?.origin, "template")

        let entry = MeetingEntry(id: UUID(), startedAt: Date())
        reloaded.assign(folderID: custom.id, to: entry)
        XCTAssertEqual(entry.folderID, custom.id)

        // All projects, including template-created ones, can be deleted.
        reloaded.deleteFolder(id: engineering.id)
        XCTAssertNil(reloaded.folder(for: engineering.id))

        reloaded.deleteFolder(id: custom.id)
        XCTAssertNil(reloaded.folder(for: custom.id))
    }

    @MainActor
    func testPruneEmptyLegacyBuiltInsDropsUnusedAndKeepsUsed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("folders.json")
        let seed: [MeetingFolder] = [
            MeetingFolder(id: "one_on_ones", name: "1:1s", iconName: "person.2", colorHex: "#000000", isBuiltIn: true, origin: "template"),
            MeetingFolder(id: "engineering", name: "Product & Eng", iconName: "hammer", colorHex: "#000000", isBuiltIn: true, origin: "template"),
            MeetingFolder(id: "customers", name: "Enterprise", iconName: "building.2", colorHex: "#000000", isBuiltIn: true, origin: "template"),
            MeetingFolder(id: "leadership", name: "Team & Strategy", iconName: "flag", colorHex: "#000000", isBuiltIn: true, origin: "template"),
            MeetingFolder(id: "custom-1", name: "Custom", iconName: "folder", colorHex: "#000000", isBuiltIn: false, origin: "user"),
        ]
        try JSONEncoder().encode(seed).write(to: storeURL)

        let store = MeetingFolderStore(storageURL: storeURL)
        XCTAssertEqual(store.folders.count, 5)

        let pruned = store.pruneEmptyLegacyBuiltIns(usedFolderIDs: ["engineering"])
        XCTAssertTrue(pruned)
        XCTAssertEqual(store.folders.map(\.id), ["engineering", "customers", "custom-1"])
        XCTAssertEqual(store.folder(for: "engineering")?.isBuiltIn, false)
        XCTAssertEqual(store.folder(for: "engineering")?.origin, "template:engineering")
        XCTAssertEqual(store.folder(for: "customers")?.isBuiltIn, false)
        XCTAssertEqual(store.folder(for: "customers")?.origin, "template:customers")

        let reloaded = MeetingFolderStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.folders.map(\.id), ["engineering", "customers", "custom-1"])
        XCTAssertFalse(reloaded.pruneEmptyLegacyBuiltIns(usedFolderIDs: ["engineering"]))
    }

    @MainActor
    func testUpgradeMigrationReconstructsReferencedLegacyFolderHonorsDeletionMarkersAndRetriesAfterWriteFailure() async throws {
        let baseTemp = FileManager.default.temporaryDirectory

        // Part A: upgrading from origin/main with MeetingEntry(folderID: "customers"), no meeting-folders.json,
        // and a legacy deletion marker for "leadership" reconstructs only "customers" and keeps it across reopen.
        let storeDir = baseTemp.appendingPathComponent("upg-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("upg-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir = baseTemp.appendingPathComponent("upg-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: foldersDir)
            try? FileManager.default.removeItem(at: orgDir)
            try? FileManager.default.removeItem(at: storeDir)
        }

        let storeURL = storeDir.appendingPathComponent("Resonant.store")
        let foldersURL = foldersDir.appendingPathComponent("meeting-folders.json")
        let removedURL = foldersURL.deletingPathExtension().appendingPathExtension("removed-built-ins.json")
        let orgURL = orgDir.appendingPathComponent("organization.json")

        var store: DataStore? = DataStore(storeURLOverride: storeURL)
        await store?.setup()
        XCTAssertTrue(store?.isReady == true)

        let customerMeetingID = UUID()
        let deletedFolderMeetingID = UUID()
        let savedCustomer = await store?.save(
            MeetingEntry(id: customerMeetingID, startedAt: Date(), customTitle: "Customer Sync", folderID: "customers")
        )
        let savedDeleted = await store?.save(
            MeetingEntry(id: deletedFolderMeetingID, startedAt: Date(), customTitle: "Old Leadership", folderID: "leadership")
        )
        XCTAssertEqual(savedCustomer, true)
        XCTAssertEqual(savedDeleted, true)

        try JSONEncoder().encode(["leadership"]).write(to: removedURL, options: [.atomic])
        XCTAssertFalse(FileManager.default.fileExists(atPath: foldersURL.path))

        let folders = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertTrue(folders.folders.isEmpty)
        let orgStore = OrganizationStore(fileURL: orgURL)

        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store!,
            folders: folders,
            orgStore: orgStore
        )

        let customers = try XCTUnwrap(folders.folder(for: "customers"))
        XCTAssertEqual(customers.name, "Customers")
        XCTAssertFalse(customers.isBuiltIn)
        XCTAssertEqual(customers.origin, "template:customers")
        XCTAssertNil(folders.folder(for: "leadership"), "removed built-in marker must prevent resurrecting leadership")
        XCTAssertNil(folders.folder(for: "engineering"))
        XCTAssertNil(folders.folder(for: "one_on_ones"))
        XCTAssertTrue(orgStore.state.hasMigratedBuiltInFolders)

        store = nil

        let reopenedFolders = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertEqual(reopenedFolders.folder(for: "customers")?.name, "Customers")
        XCTAssertEqual(reopenedFolders.folder(for: "customers")?.origin, "template:customers")
        XCTAssertNil(reopenedFolders.folder(for: "leadership"))
        let reopenedOrg = OrganizationStore(fileURL: orgURL)
        XCTAssertTrue(reopenedOrg.state.hasMigratedBuiltInFolders)
        let reopenedStore = DataStore(storeURLOverride: storeURL)
        await reopenedStore.setup()
        XCTAssertTrue(reopenedStore.isReady)
        XCTAssertEqual(reopenedStore.meetingEntry(id: customerMeetingID)?.folderID, "customers")

        // Part B: unwritable folder dir keeps hasMigratedBuiltInFolders pending on disk and retries once writable.
        let storeDir2 = baseTemp.appendingPathComponent("upg-store2-\(UUID().uuidString)", isDirectory: true)
        let foldersDir2 = baseTemp.appendingPathComponent("upg-folders2-\(UUID().uuidString)", isDirectory: true)
        let orgDir2 = baseTemp.appendingPathComponent("upg-org2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir2.path)
            try? FileManager.default.removeItem(at: foldersDir2)
            try? FileManager.default.removeItem(at: orgDir2)
            try? FileManager.default.removeItem(at: storeDir2)
        }

        let storeURL2 = storeDir2.appendingPathComponent("Resonant.store")
        let foldersURL2 = foldersDir2.appendingPathComponent("meeting-folders.json")
        let orgURL2 = orgDir2.appendingPathComponent("organization.json")

        var store2: DataStore? = DataStore(storeURLOverride: storeURL2)
        await store2?.setup()
        XCTAssertTrue(store2?.isReady == true)

        let mid2 = UUID()
        let saved2 = await store2?.save(
            MeetingEntry(id: mid2, startedAt: Date(), customTitle: "Sync", folderID: "customers")
        )
        XCTAssertEqual(saved2, true)

        let folders2 = MeetingFolderStore(storageURL: foldersURL2)
        let orgStore2 = OrganizationStore(fileURL: orgURL2)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: foldersDir2.path)
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store2!,
            folders: folders2,
            orgStore: orgStore2
        )
        XCTAssertTrue(folders2.folders.isEmpty)
        XCTAssertFalse(orgStore2.state.hasMigratedBuiltInFolders)
        XCTAssertFalse(OrganizationStore(fileURL: orgURL2).state.hasMigratedBuiltInFolders)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foldersDir2.path)
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store2!,
            folders: folders2,
            orgStore: orgStore2
        )
        XCTAssertEqual(folders2.folder(for: "customers")?.name, "Customers")
        XCTAssertEqual(MeetingFolderStore(storageURL: foldersURL2).folder(for: "customers")?.name, "Customers")
        XCTAssertTrue(orgStore2.state.hasMigratedBuiltInFolders)
        XCTAssertTrue(OrganizationStore(fileURL: orgURL2).state.hasMigratedBuiltInFolders)

        store2 = nil
    }

    @MainActor
    func testUpgradeMigrationPreservesUnreadableOrCorruptFilesAndRecoversOnNextAttempt() async throws {
        let baseTemp = FileManager.default.temporaryDirectory

        // 1. Unreadable meeting-folders.json (0o000): preserves original custom folder bytes, keeps migration pending, and merges cleanly once readable.
        let storeDir1 = baseTemp.appendingPathComponent("upg-unreadable-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir1 = baseTemp.appendingPathComponent("upg-unreadable-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir1 = baseTemp.appendingPathComponent("upg-unreadable-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir1, withIntermediateDirectories: true)
        let foldersURL1 = foldersDir1.appendingPathComponent("meeting-folders.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL1.path)
            try? FileManager.default.removeItem(at: foldersDir1)
            try? FileManager.default.removeItem(at: orgDir1)
            try? FileManager.default.removeItem(at: storeDir1)
        }

        let storeURL1 = storeDir1.appendingPathComponent("Resonant.store")
        let orgURL1 = orgDir1.appendingPathComponent("organization.json")
        var store1: DataStore? = DataStore(storeURLOverride: storeURL1)
        await store1?.setup()
        XCTAssertTrue(store1?.isReady == true)
        let mid1 = UUID()
        let saved1 = await store1?.save(
            MeetingEntry(id: mid1, startedAt: Date(), customTitle: "Customer Sync", folderID: "customers")
        )
        XCTAssertEqual(saved1, true)

        let existingCustom = [MeetingFolder(id: "custom_keep", name: "My Custom")]
        try JSONEncoder().encode(existingCustom).write(to: foldersURL1, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: foldersURL1.path)

        let folders1 = MeetingFolderStore(storageURL: foldersURL1)
        XCTAssertTrue(folders1.folders.isEmpty)
        let orgStore1 = OrganizationStore(fileURL: orgURL1)

        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store1!,
            folders: folders1,
            orgStore: orgStore1
        )
        XCTAssertFalse(orgStore1.state.hasMigratedBuiltInFolders)
        XCTAssertFalse(OrganizationStore(fileURL: orgURL1).state.hasMigratedBuiltInFolders)
        XCTAssertTrue(folders1.folders.isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: foldersURL1.path)
        let survived = try JSONDecoder().decode([MeetingFolder].self, from: Data(contentsOf: foldersURL1))
        XCTAssertEqual(survived.map(\.id), ["custom_keep"])

        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store1!,
            folders: folders1,
            orgStore: orgStore1
        )
        XCTAssertEqual(folders1.folder(for: "custom_keep")?.name, "My Custom")
        XCTAssertEqual(folders1.folder(for: "customers")?.name, "Customers")
        let reopened1 = MeetingFolderStore(storageURL: foldersURL1)
        XCTAssertEqual(reopened1.folder(for: "custom_keep")?.name, "My Custom")
        XCTAssertEqual(reopened1.folder(for: "customers")?.name, "Customers")
        XCTAssertTrue(orgStore1.state.hasMigratedBuiltInFolders)
        store1 = nil

        // 2. Corrupt meeting-folders.json: preserves raw bytes untouched and keeps migration pending.
        let storeDir2 = baseTemp.appendingPathComponent("upg-corrupt-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir2 = baseTemp.appendingPathComponent("upg-corrupt-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir2 = baseTemp.appendingPathComponent("upg-corrupt-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir2, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: foldersDir2)
            try? FileManager.default.removeItem(at: orgDir2)
            try? FileManager.default.removeItem(at: storeDir2)
        }

        let storeURL2 = storeDir2.appendingPathComponent("Resonant.store")
        let foldersURL2 = foldersDir2.appendingPathComponent("meeting-folders.json")
        let orgURL2 = orgDir2.appendingPathComponent("organization.json")
        var store2: DataStore? = DataStore(storeURLOverride: storeURL2)
        await store2?.setup()
        XCTAssertTrue(store2?.isReady == true)
        let saved2 = await store2?.save(
            MeetingEntry(id: UUID(), startedAt: Date(), customTitle: "Sync", folderID: "customers")
        )
        XCTAssertEqual(saved2, true)

        let corruptData = Data("{not json".utf8)
        try corruptData.write(to: foldersURL2, options: [.atomic])
        let folders2 = MeetingFolderStore(storageURL: foldersURL2)
        let orgStore2 = OrganizationStore(fileURL: orgURL2)

        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store2!,
            folders: folders2,
            orgStore: orgStore2
        )
        XCTAssertFalse(orgStore2.state.hasMigratedBuiltInFolders)
        XCTAssertEqual(try Data(contentsOf: foldersURL2), corruptData)
        store2 = nil

        // 3. Unreadable removed-built-ins.json (0o000): does not resurrect deleted legacy folder or mark migration complete until readable.
        let storeDir3 = baseTemp.appendingPathComponent("upg-marker-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir3 = baseTemp.appendingPathComponent("upg-marker-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir3 = baseTemp.appendingPathComponent("upg-marker-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir3, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir3, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir3, withIntermediateDirectories: true)
        let foldersURL3 = foldersDir3.appendingPathComponent("meeting-folders.json")
        let removedURL3 = foldersURL3.deletingPathExtension().appendingPathExtension("removed-built-ins.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: removedURL3.path)
            try? FileManager.default.removeItem(at: foldersDir3)
            try? FileManager.default.removeItem(at: orgDir3)
            try? FileManager.default.removeItem(at: storeDir3)
        }

        let storeURL3 = storeDir3.appendingPathComponent("Resonant.store")
        let orgURL3 = orgDir3.appendingPathComponent("organization.json")
        var store3: DataStore? = DataStore(storeURLOverride: storeURL3)
        await store3?.setup()
        XCTAssertTrue(store3?.isReady == true)
        let saved3 = await store3?.save(
            MeetingEntry(id: UUID(), startedAt: Date(), customTitle: "Old Leadership", folderID: "leadership")
        )
        XCTAssertEqual(saved3, true)

        try JSONEncoder().encode(["leadership"]).write(to: removedURL3, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: removedURL3.path)

        let folders3 = MeetingFolderStore(storageURL: foldersURL3)
        let orgStore3 = OrganizationStore(fileURL: orgURL3)
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store3!,
            folders: folders3,
            orgStore: orgStore3
        )
        XCTAssertNil(folders3.folder(for: "leadership"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: foldersURL3.path))
        XCTAssertFalse(orgStore3.state.hasMigratedBuiltInFolders)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: removedURL3.path)
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(
            dataStore: store3!,
            folders: folders3,
            orgStore: orgStore3
        )
        XCTAssertNil(folders3.folder(for: "leadership"))
        XCTAssertTrue(orgStore3.state.hasMigratedBuiltInFolders)
        store3 = nil
    }

    @MainActor
    func testCorruptFolderFileSurvivesStartupImportCatchUpAndMigrationAndRecoversAfterRepair() async throws {
        let baseTemp = FileManager.default.temporaryDirectory
        let storeDir = baseTemp.appendingPathComponent("corrupt-seq-store-\(UUID().uuidString)", isDirectory: true)
        let foldersDir = baseTemp.appendingPathComponent("corrupt-seq-folders-\(UUID().uuidString)", isDirectory: true)
        let orgDir = baseTemp.appendingPathComponent("corrupt-seq-org-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: foldersDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        let suiteName = "corrupt-seq-defaults-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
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

        let archive = ArchiveWriter(appSupportRoot: storeDir)
        let imported = await ExternalImporter.importMeetings(
            [ImportedMeeting(key: "granola:corrupt", app: "Granola", startedAt: Date(timeIntervalSince1970: 1_700_000_000), seconds: 60, words: 2, markdown: "# C\n")],
            dataStore: store!,
            archiveWriter: archive
        )
        XCTAssertEqual(imported.imported, 1)
        let granolaMeeting = try XCTUnwrap(store?.meetingEntry(id: stableImportUUID("granola:corrupt")))

        let customerMeetingID = UUID()
        let savedCustomer = await store?.save(
            MeetingEntry(id: customerMeetingID, startedAt: Date(), customTitle: "Customer Call", folderID: "customers")
        )
        XCTAssertEqual(savedCustomer, true)

        let corruptData = Data("{corrupt folders".utf8)
        try corruptData.write(to: foldersURL, options: [.atomic])
        let folders = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertTrue(folders.folders.isEmpty)
        let orgStore = OrganizationStore(fileURL: orgURL)

        // Production startup sequence: import catch-up followed by Home migration.
        ExternalImporter.fileEarlierImportsOnce(dataStore: store!, folders: folders, defaults: defaults)
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(dataStore: store!, folders: folders, orgStore: orgStore)

        XCTAssertEqual(try Data(contentsOf: foldersURL), corruptData, "corrupt folder bytes must survive catch-up and migration")
        XCTAssertNil(granolaMeeting.folderID)
        XCTAssertFalse(defaults.bool(forKey: "importedMeetingsFiledIntoFolders.v1"))
        XCTAssertFalse(orgStore.state.hasMigratedBuiltInFolders)
        XCTAssertFalse(OrganizationStore(fileURL: orgURL).state.hasMigratedBuiltInFolders)

        // Repair the folder file with custom folder data, then re-run both steps on the SAME store instance.
        let repaired = [MeetingFolder(id: "custom_keep", name: "My Custom")]
        try JSONEncoder().encode(repaired).write(to: foldersURL, options: [.atomic])

        ExternalImporter.fileEarlierImportsOnce(dataStore: store!, folders: folders, defaults: defaults)
        await WebUIBridge.migrateLegacyBuiltInFoldersIfNeeded(dataStore: store!, folders: folders, orgStore: orgStore)

        XCTAssertEqual(granolaMeeting.folderID, "import_granola")
        XCTAssertTrue(defaults.bool(forKey: "importedMeetingsFiledIntoFolders.v1"))
        XCTAssertTrue(orgStore.state.hasMigratedBuiltInFolders)
        XCTAssertEqual(folders.folder(for: "custom_keep")?.name, "My Custom")
        XCTAssertEqual(folders.folder(for: "import_granola")?.name, "Granola")
        XCTAssertEqual(folders.folder(for: "customers")?.name, "Customers")

        let reopened = MeetingFolderStore(storageURL: foldersURL)
        XCTAssertEqual(reopened.folder(for: "custom_keep")?.name, "My Custom")
        XCTAssertEqual(reopened.folder(for: "import_granola")?.name, "Granola")
        XCTAssertEqual(reopened.folder(for: "customers")?.name, "Customers")

        store = nil
    }

    @MainActor
    func testAskTemplateStoreBuiltInsCustomPersistenceAndProtection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("ask-templates.json")
        let store = MeetingAskTemplateStore(storageURL: storeURL)

        XCTAssertEqual(MeetingAskTemplate.builtInTemplates.count, 4)
        XCTAssertEqual(store.allTemplates.map(\.id), ["whatDidIMiss", "summarizeKeyDecisions", "extractActionItems", "objectionsAndRisks"])

        var custom = store.addTemplate(
            title: "Executive Brief",
            prompt: "Summarize strategic outcomes in 3 concise bullets."
        )
        XCTAssertFalse(custom.isBuiltIn)
        XCTAssertEqual(store.allTemplates.count, 5)

        custom.title = "Exec Brief v2"
        store.updateCustomTemplate(custom)

        let reloaded = MeetingAskTemplateStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.customTemplates.count, 1)
        XCTAssertEqual(reloaded.template(for: custom.id)?.title, "Exec Brief v2")

        // Built-in Ask templates cannot be deleted.
        reloaded.deleteCustomTemplate(id: "whatDidIMiss")
        XCTAssertEqual(reloaded.allTemplates.count, 5)

        reloaded.deleteCustomTemplate(id: custom.id)
        XCTAssertEqual(reloaded.customTemplates.count, 0)
    }
}
