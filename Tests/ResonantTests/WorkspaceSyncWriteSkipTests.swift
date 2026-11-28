import XCTest
@testable import Resonant

final class WorkspaceSyncWriteSkipTests: XCTestCase {
    private var root: URL!
    private let untouchedDate = Date(timeIntervalSince1970: 1_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSyncWriteSkipTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        root = nil
    }

    func testSettingsMirrorIsNotRewrittenWhenItsBytesAreUnchanged() throws {
        let fileURL = root.appendingPathComponent("settings.json")
        let fence = WorkspaceExportFence()
        let settings: [String: Any] = [
            "autoPaste": true,
            "dictationHistory": [
                ["id": "a1", "text": "hello", "timestamp": "2026-10-27T09:00:00.000Z"],
            ],
        ]
        let dailyWordCounts = ["2026-10-27": 1]

        let first = try XCTUnwrap(WorkspaceSyncEngine.writeWorkspaceSettingsOffMain(
            settings,
            dailyWordCounts: dailyWordCounts,
            to: fileURL,
            exportFence: fence,
            exportGeneration: fence.beginExport()
        ))
        XCTAssertTrue(first.succeeded)
        XCTAssertTrue(first.didWrite)

        try markUntouched(fileURL)
        let repeated = try XCTUnwrap(WorkspaceSyncEngine.writeWorkspaceSettingsOffMain(
            settings,
            dailyWordCounts: dailyWordCounts,
            to: fileURL,
            exportFence: fence,
            exportGeneration: fence.beginExport()
        ))
        XCTAssertTrue(repeated.succeeded)
        XCTAssertFalse(repeated.didWrite)
        XCTAssertEqual(repeated.modificationDate, untouchedDate)
        XCTAssertEqual(try modificationDate(of: fileURL), untouchedDate)

        var changed = settings
        changed["autoPaste"] = false
        let rewritten = try XCTUnwrap(WorkspaceSyncEngine.writeWorkspaceSettingsOffMain(
            changed,
            dailyWordCounts: dailyWordCounts,
            to: fileURL,
            exportFence: fence,
            exportGeneration: fence.beginExport()
        ))
        XCTAssertTrue(rewritten.didWrite)
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any]
        XCTAssertEqual(written?["autoPaste"] as? Bool, false)
        XCTAssertEqual((written?["dictationHistory"] as? [[String: Any]])?.first?["id"] as? String, "a1")
    }

    func testRetiredExportLeavesTheMirrorAlone() throws {
        let fileURL = root.appendingPathComponent("settings.json")
        let original = Data("{\n  \"autoPaste\" : true\n}".utf8)
        try original.write(to: fileURL)
        let fence = WorkspaceExportFence()
        let generation = fence.beginExport()
        fence.invalidate()

        let result = WorkspaceSyncEngine.writeWorkspaceSettingsOffMain(
            ["autoPaste": false],
            dailyWordCounts: [:],
            to: fileURL,
            exportFence: fence,
            exportGeneration: generation
        )

        XCTAssertNil(result)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(leftovers, ["settings.json"])
    }

    func testSyncStateIsNotRewrittenWhenUnchanged() throws {
        let fileURL = root.appendingPathComponent("workspace-sync-state.json")
        let state = WorkspaceSyncEngine.SyncState(
            importedDictationIDs: ["workspace-dictation:a", "workspace-dictation:b"],
            importedMemoIDs: ["workspace-memo:c"],
            deletedMemoIDs: []
        )

        WorkspaceSyncEngine.saveSyncStateOffMain(state, to: fileURL)
        XCTAssertEqual(WorkspaceSyncEngine.loadSyncStateOffMain(at: fileURL), state)

        try markUntouched(fileURL)
        WorkspaceSyncEngine.saveSyncStateOffMain(state, to: fileURL)
        XCTAssertEqual(try modificationDate(of: fileURL), untouchedDate)

        var changed = state
        changed.importedDictationIDs.append("workspace-dictation:c")
        WorkspaceSyncEngine.saveSyncStateOffMain(changed, to: fileURL)
        XCTAssertNotEqual(try modificationDate(of: fileURL), untouchedDate)
        XCTAssertEqual(WorkspaceSyncEngine.loadSyncStateOffMain(at: fileURL), changed)
    }

    func testUnreadableSyncStateIsReplacedEvenWhenTheNewStateIsEmpty() throws {
        let fileURL = root.appendingPathComponent("workspace-sync-state.json")
        try Data("not json".utf8).write(to: fileURL)

        WorkspaceSyncEngine.saveSyncStateOffMain(WorkspaceSyncEngine.SyncState(), to: fileURL)

        let data = try Data(contentsOf: fileURL)
        XCTAssertEqual(
            try JSONDecoder().decode(WorkspaceSyncEngine.SyncState.self, from: data),
            WorkspaceSyncEngine.SyncState()
        )
    }

    private func markUntouched(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: untouchedDate], ofItemAtPath: url.path)
    }

    private func modificationDate(of url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }
}
