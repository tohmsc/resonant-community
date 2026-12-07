import AppKit
import XCTest
@testable import Resonant

@MainActor
final class AmbientClipboardWorkerTests: XCTestCase {
    func testWorkerReadsBaselineChangesAndFiltersWithoutChangingThePasteboard() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("text copied before polling", forType: .string)
        let reader = AmbientClipboardReader(worker: try worker(for: pasteboard))
        let initialCount = pasteboard.changeCount

        let baseline = await reader.read(since: nil)
        XCTAssertEqual(baseline, .baseline(changeCount: initialCount))
        let unchanged = await reader.read(since: initialCount)
        XCTAssertNil(unchanged)
        let unchangedResult = await reader.readResult(since: initialCount)
        XCTAssertEqual(unchangedResult, .unchanged)

        pasteboard.clearContents()
        pasteboard.setString("meeting notes for Friday", forType: .string)
        let changedCount = pasteboard.changeCount
        let changed = await reader.read(since: initialCount)
        XCTAssertEqual(changed, .changed(changeCount: changedCount, text: "meeting notes for Friday"))
        XCTAssertEqual(pasteboard.changeCount, changedCount, "the worker must never write")

        pasteboard.clearContents()
        pasteboard.setString(["sk", "live", "0123456789abcdefghijklmnop"].joined(separator: "_"), forType: .string)
        let filtered = await reader.read(since: changedCount)
        XCTAssertEqual(filtered, .changed(changeCount: pasteboard.changeCount, text: nil))
    }

    func testPollingCanOverlapPasteManagerAndAppKitSnapshots() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("initial clipboard text", forType: .string)
        let reader = AmbientClipboardReader(worker: try worker(for: pasteboard))
        let manager = PasteManager(pasteboard: pasteboard)

        // The former in-process reader crashed in _updateTypeCacheIfNeeded
        // when these snapshot/write operations overlapped its string read.
        let polling = Task {
            for _ in 0..<30 {
                let outcome = await reader.read(since: -1)
                XCTAssertNotNil(outcome, "a worker crash or timeout must not count as a successful poll")
            }
        }
        for index in 0..<2_000 {
            for item in pasteboard.pasteboardItems ?? [] {
                for type in item.types { _ = item.data(forType: type) }
            }
            XCTAssertTrue(manager.copyIfEnabled(
                text: "dictation \(index) [reference](https://example.com)",
                isEnabled: true
            ))
            await Task.yield()
        }
        await polling.value
        XCTAssertEqual(pasteboard.string(forType: .string), "dictation 1999 reference")
    }

    func testStuckWorkerTimesOutAndReleasesThePollingSlot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("worker")
        // No subprocesses: killing this worker closes its output pipe too.
        try "#!/bin/sh\ntrap '' TERM\nwhile :; do :; done\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        // The recovery read below shares this timeout. 0.1 s was shorter than
        // launching /bin/sh under a loaded full-suite run, which made it flaky.
        let reader = AmbientClipboardReader(worker: AmbientClipboardWorker(executableURL: executable, timeout: 1))

        let start = ContinuousClock.now
        let timedOut = await reader.read(since: nil)
        XCTAssertNil(timedOut)
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))

        // The same reader must recover, without retaining an in-flight slot or
        // leaving a hung child that blocks future polls.
        let response = String(decoding: try JSONEncoder().encode(AmbientClipboardReader.Outcome.baseline(changeCount: 17)), as: UTF8.self)
        try "#!/bin/sh\nprintf '%s' '\(response)'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let recovered = await reader.read(since: nil)
        XCTAssertEqual(recovered, .baseline(changeCount: 17))
    }

    func testMissingWorkerFailsWithoutReadingTheUsersClipboard() async {
        let reader = AmbientClipboardReader(worker: AmbientClipboardWorker(executableURL: nil))
        let outcome = await reader.read(since: nil)
        XCTAssertNil(outcome)
        let result = await reader.readResult(since: nil)
        XCTAssertEqual(result, .unavailable)
    }

    private func worker(for pasteboard: NSPasteboard) throws -> AmbientClipboardWorker {
        let executable = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("Resonant")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path), "swift test must build the Resonant worker executable")
        return AmbientClipboardWorker(executableURL: executable, pasteboardName: pasteboard.name.rawValue, timeout: 10)
    }
}
