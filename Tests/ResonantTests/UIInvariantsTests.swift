import Foundation
import XCTest
@testable import Resonant

final class UIInvariantsTests: XCTestCase {

    @MainActor
    func testRetiredFolderIconsRejectSparkleAndStarSymbols() {
        for symbol in ["sparkles", "sparkle", "star", "star.fill", "star.circle", "wand.and.stars", "wand.and.stars.inverse"] {
            XCTAssertTrue(
                MeetingFolderStore.isRetiredIcon(symbol),
                "Expected \(symbol) to be retired"
            )
        }
        for allowed in ["folder", "checkmark", "target", "waveform"] {
            XCTAssertFalse(
                MeetingFolderStore.isRetiredIcon(allowed),
                "Expected \(allowed) to be allowed"
            )
        }
    }

    @MainActor
    func testLoadingFoldersReplacesRetiredSparkleAndStarIcons() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UIInvariantsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storageURL = dir.appendingPathComponent("meeting-folders.json")
        let input = [
            MeetingFolder(id: "f1", name: "Starred", iconName: "star.fill"),
            MeetingFolder(id: "f2", name: "AI", iconName: "sparkles"),
            MeetingFolder(id: "f3", name: "Work", iconName: "folder"),
        ]
        try JSONEncoder().encode(input).write(to: storageURL)

        let store = MeetingFolderStore(storageURL: storageURL)
        XCTAssertEqual(store.folders.count, 3)
        XCTAssertFalse(MeetingFolderStore.isRetiredIcon(store.folders[0].iconName))
        XCTAssertFalse(MeetingFolderStore.isRetiredIcon(store.folders[1].iconName))
        XCTAssertEqual(store.folders[2].iconName, "folder")
    }

    func testNativeFloatingTooltipPresenterShowHasNoOpenDelay() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Resonant/Notch/OriginalNotchVisuals.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        guard let presenterRange = source.range(of: "final class FloatingTooltipPresenter"),
              let showRange = source.range(of: "func show(", range: presenterRange.lowerBound..<source.endIndex),
              let hideRange = source.range(of: "func visibleCardFrame(", range: showRange.lowerBound..<source.endIndex)
        else {
            XCTFail("Could not locate FloatingTooltipPresenter.show in OriginalNotchVisuals.swift")
            return
        }
        let showSlice = String(source[showRange.lowerBound..<hideRange.lowerBound])
        XCTAssertFalse(showSlice.contains("Task.sleep"))
        XCTAssertFalse(showSlice.contains("asyncAfter"))
        XCTAssertFalse(showSlice.contains(".delay("))
    }
}
