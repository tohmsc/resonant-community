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
    func testFolderStoreBuiltInsAssignmentAndDeleteProtection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeURL = root.appendingPathComponent("folders.json")
        let store = MeetingFolderStore(storageURL: storeURL)

        XCTAssertEqual(MeetingFolder.builtInFolders.count, 4)
        XCTAssertEqual(store.folders.count, 4)

        let custom = store.addFolder(name: "Design Crits", iconName: "paintbrush", colorHex: "#FF6600")
        XCTAssertEqual(store.folders.count, 5)
        XCTAssertEqual(store.folder(for: custom.id)?.name, "Design Crits")

        store.updateFolder(id: custom.id, name: "UX Crits")
        let reloaded = MeetingFolderStore(storageURL: storeURL)
        XCTAssertEqual(reloaded.folder(for: custom.id)?.name, "UX Crits")

        let entry = MeetingEntry(id: UUID(), startedAt: Date())
        reloaded.assign(folderID: custom.id, to: entry)
        XCTAssertEqual(entry.folderID, custom.id)

        // Built-in folders remain protected
        reloaded.deleteFolder(id: "engineering")
        XCTAssertNotNil(reloaded.folder(for: "engineering"))

        reloaded.deleteFolder(id: custom.id)
        XCTAssertNil(reloaded.folder(for: custom.id))
    }
}
