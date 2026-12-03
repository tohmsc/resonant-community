import Darwin
import os
import XCTest
@testable import Resonant

@MainActor
final class ActivityStreamWriterTests: XCTestCase {

    private var rootURL: URL!
    private var writer: ActivityStreamWriter!

    override func setUp() {
        super.setUp()
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        writer = ActivityStreamWriter(fileManager: .default, supportRoot: rootURL)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: rootURL)
        writer = nil
        rootURL = nil
        super.tearDown()
    }

    func testDictationDeliveryMetadataRespectsContextSetting() async throws {
        try await assertDeliveryContextExport(recovered: false)
    }

    func testRecoveredDictationDeliveryMetadataRespectsContextSetting() async throws {
        try await assertDeliveryContextExport(recovered: true)
    }

    private func assertDeliveryContextExport(recovered: Bool) async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let result = TranscriptionResult(
            text: "Saved words", rawTranscript: "Saved words", duration: 1,
            captureDiagnostics: nil, recordingURL: nil, selectedText: nil, selectedRange: nil,
            targetApp: "Source App", targetBundleId: "com.example.source",
            windowTitle: "Private window", browserURL: "https://example.com/private",
            codeFileName: nil, slackRecipient: nil, focusedFieldContent: nil, visibleTextSnippets: nil
        )
        for includeContextMetadata in [false, true] {
            // Existing rows can carry metadata from before context was disabled.
            // Both export paths must honor the current boundary independently.
            let entry = DictationEntry.make(
                id: UUID(), text: result.text, context: result.capturedContext,
                wordCount: 2, duration: 1, mode: .dictation, date: timestamp
            )
            entry.deliveryVerification = "unverified"
            entry.deliveryTargetBundleId = "com.example.destination"
            let committed: Bool
            if recovered {
                committed = await writer.writeRecoveredDictationEvent(
                    entry: entry, includeContextMetadata: includeContextMetadata
                )
            } else {
                committed = await writer.writeDictationEvent(
                    result: result, resolvedText: result.text, entry: entry,
                    autoPasted: false, autoSent: false, copiedToClipboard: true,
                    saveAudioEnabled: false, includeContextMetadata: includeContextMetadata
                )
            }
            XCTAssertTrue(committed)
            let lines = try Data(contentsOf: eventsFileURL(for: timestamp)).split(separator: 0x0A)
            let line = try XCTUnwrap(lines.last)
            let event = try JSONDecoder().decode(ActivityStreamEvent.self, from: Data(line))
            XCTAssertEqual(event.id, entry.id.uuidString)
            XCTAssertEqual(event.text, result.text)
            XCTAssertEqual(event.delivery?.verification, "unverified")
            XCTAssertEqual(event.bundleId, includeContextMetadata ? "com.example.source" : nil)
            XCTAssertEqual(event.windowTitle, includeContextMetadata ? "Private window" : nil)
            XCTAssertEqual(event.browserURL, includeContextMetadata ? "https://example.com/private" : nil)
            XCTAssertEqual(event.delivery?.targetBundleId, includeContextMetadata ? "com.example.destination" : nil)
        }
        await writer.quiesceForWorkspaceClear()
    }

    func testWriteAmbientSnapshotCreatesDailyJSONL() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600) // 2024-03-30T00:00:00Z
        let snapshot = AmbientContextSnapshot(
            timestamp: timestamp,
            appName: "Brave Browser",
            bundleId: "com.brave.Browser",
            windowTitle: "Threads - Brave",
            browserURL: "https://www.threads.com/",
            focusedFieldContent: "reply draft",
            visibleTextSnippetsJSON: encodeJSONStringArray(["Threads", "Home feed"]),
            dwellDurationSeconds: 42,
            clipboardText: "copied text",
            browserTabsJSON: encodeJSONStringArray(["Threads", "GitHub"])
        )

        await writer.writeAmbientSnapshot(snapshot)

        let fileURL = ambientFileURL(for: timestamp)
        let data = try Data(contentsOf: fileURL)
        let lines = data.split(separator: 0x0A)
        XCTAssertEqual(lines.count, 1)

        let event = try JSONDecoder().decode(AmbientStreamEvent.self, from: Data(lines[0]))
        XCTAssertEqual(event.appName, "Brave Browser")
        XCTAssertEqual(event.browserURL, "https://www.threads.com/")
        XCTAssertEqual(event.windowTitle, "Threads - Brave")
        XCTAssertEqual(event.visibleTextSnippets ?? [], ["Threads", "Home feed"])
        XCTAssertEqual(event.browserTabs ?? [], ["Threads", "GitHub"])
        XCTAssertEqual(event.dwellDurationSeconds, 42)
    }

    func testPurgeOldFilesRemovesAmbientJSONL() async {
        let oldTimestamp = Calendar.current.date(byAdding: .day, value: -40, to: Date())!
        let newTimestamp = Date()

        await writer.writeAmbientSnapshot(AmbientContextSnapshot(
            timestamp: oldTimestamp,
            appName: "Old App",
            bundleId: "com.test.old"
        ))
        await writer.writeAmbientSnapshot(AmbientContextSnapshot(
            timestamp: newTimestamp,
            appName: "New App",
            bundleId: "com.test.new"
        ))

        await writer.purgeOldFiles(olderThan: 30)

        XCTAssertFalse(FileManager.default.fileExists(atPath: ambientFileURL(for: oldTimestamp).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: ambientFileURL(for: newTimestamp).path))
    }

    func testWriteCurrentAmbientSnapshotCreatesCurrentJSON() async throws {
        let snapshot = AmbientContextSnapshot(
            timestamp: Date(),
            appName: "Brave Browser",
            bundleId: "com.brave.Browser",
            browserURL: "https://www.threads.com/"
        )

        await writer.writeCurrentAmbientSnapshot(snapshot)

        let data = try Data(contentsOf: currentAmbientFileURL())
        let event = try JSONDecoder().decode(AmbientStreamEvent.self, from: data)

        XCTAssertEqual(event.appName, "Brave Browser")
        XCTAssertEqual(event.browserURL, "https://www.threads.com/")
    }

    func testBootstrapAmbientFilesBackfillsHistoryAndCurrent() async throws {
        let earlier = Date(timeIntervalSince1970: 1_711_793_600)
        let later = earlier.addingTimeInterval(5)
        let snapshots = [
            AmbientContextSnapshot(
                timestamp: earlier,
                appName: "Finder",
                bundleId: "com.apple.finder",
                dwellDurationSeconds: 5
            ),
            AmbientContextSnapshot(
                timestamp: later,
                appName: "Code",
                bundleId: "com.microsoft.VSCode",
                windowTitle: "AppState.swift"
            )
        ]

        let store = DataStore(storeURLOverride: rootURL.appendingPathComponent("test.store"))
        await store.setup()
        for snapshot in snapshots {
            let saved = await store.save(snapshot)
            XCTAssertTrue(saved)
        }
        await writer.bootstrapAmbientFiles(using: store)

        let historyData = try Data(contentsOf: ambientFileURL(for: earlier))
        let historyLines = historyData.split(separator: 0x0A)
        XCTAssertEqual(historyLines.count, 2)

        let currentData = try Data(contentsOf: currentAmbientFileURL())
        let current = try JSONDecoder().decode(AmbientStreamEvent.self, from: currentData)
        XCTAssertEqual(current.appName, "Code")
        XCTAssertEqual(current.windowTitle, "AppState.swift")
    }

    func testClearWorkspaceDataRemovesAmbientStreamFiles() async {
        await writer.writeAmbientSnapshot(AmbientContextSnapshot(
            timestamp: Date(),
            appName: "Finder",
            bundleId: "com.apple.finder"
        ))

        await writer.clearWorkspaceData()

        let ambientDirectory = rootURL
            .appendingPathComponent("stream", isDirectory: true)
            .appendingPathComponent("ambient", isDirectory: true)
        let contents = try? FileManager.default.contentsOfDirectory(
            at: ambientDirectory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: ambientDirectory.path))
        XCTAssertEqual(contents?.count, 0)
    }

    func testWriteMeetingEventCreatesDailyJSONL() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let meeting = MeetingEntry(
            id: UUID(uuidString: "5F7E3D4B-4D18-4C95-AAC1-BE0712E977CC")!,
            startedAt: timestamp,
            endedAt: timestamp.addingTimeInterval(900),
            detectedApp: "Zoom",
            customTitle: "Weekly Staff",
            durationSeconds: 900,
            wordCount: 1200
        )

        await writer.writeMeetingEvent(entry: meeting, transcript: "Speaker 1: Status update")

        let fileURL = eventsFileURL(for: timestamp)
        let data = try Data(contentsOf: fileURL)
        let lines = data.split(separator: 0x0A)
        XCTAssertEqual(lines.count, 1)

        let event = try JSONDecoder().decode(ActivityStreamEvent.self, from: Data(lines[0]))
        XCTAssertEqual(event.type, .meeting)
        XCTAssertEqual(event.meetingTitle, "Weekly Staff")
        XCTAssertEqual(event.appName, "Zoom")
        XCTAssertEqual(event.text, "Speaker 1: Status update")
    }

    func testRepeatedStableEventIDIsAppendedOnlyOnce() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memo = MemoEntry(
            id: UUID(),
            text: "retry-safe memo",
            title: "Retry safe",
            duration: 2,
            date: timestamp
        )

        await writer.writeMemoEvent(memo: memo)
        await writer.writeMemoEvent(memo: memo)

        let data = try Data(contentsOf: eventsFileURL(for: timestamp))
        XCTAssertEqual(data.split(separator: 0x0A).count, 1)
    }

    func testUnreadableEventTargetFailsClosed() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let fileURL = eventsFileURL(for: timestamp)
        try FileManager.default.createDirectory(
            at: fileURL,
            withIntermediateDirectories: true
        )
        let memo = MemoEntry(
            id: UUID(),
            text: "must not append blindly",
            title: "Fail closed",
            duration: 1,
            date: timestamp
        )

        let committed = await writer.writeMemoEvent(memo: memo)

        XCTAssertFalse(committed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testRetryRepairsPartialJSONLTailBeforeDeduplication() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let first = MemoEntry(
            id: UUID(),
            text: "first",
            title: "First",
            duration: 1,
            date: timestamp
        )
        let retried = MemoEntry(
            id: UUID(),
            text: "retry",
            title: "Retry",
            duration: 1,
            date: timestamp
        )
        let firstCommitted = await writer.writeMemoEvent(memo: first)
        XCTAssertTrue(firstCommitted)

        let fileURL = eventsFileURL(for: timestamp)
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"id\":\"\(retried.id.uuidString)\"".utf8))
        try handle.close()

        let retryCommitted = await writer.writeMemoEvent(memo: retried)
        XCTAssertTrue(retryCommitted)
        let lines = try Data(contentsOf: fileURL).split(separator: 0x0A)
        XCTAssertEqual(lines.count, 2)
        let decoded = try lines.map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)) }
        XCTAssertEqual(Set(decoded.map(\.id)), Set([first.id.uuidString, retried.id.uuidString]))
    }

    func testWorkspaceQuiescenceRejectsWritesUntilResumed() async {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memo = MemoEntry(
            id: UUID(),
            text: "must respect clear barrier",
            title: "Barrier",
            duration: 1,
            date: timestamp
        )

        await writer.quiesceForWorkspaceClear()
        let blocked = await writer.writeMemoEvent(memo: memo)
        XCTAssertFalse(blocked)
        XCTAssertFalse(FileManager.default.fileExists(atPath: eventsFileURL(for: timestamp).path))

        writer.resumeAfterWorkspaceClear()
        let committed = await writer.writeMemoEvent(memo: memo)
        XCTAssertTrue(committed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: eventsFileURL(for: timestamp).path))
    }

    func testRepeatedAppendsUseO1IndexWithZeroRereadsAndDeduplicate() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memos = (0..<5).map { idx in
            MemoEntry(
                id: UUID(),
                text: "memo \(idx)",
                title: "Memo \(idx)",
                duration: 1,
                date: timestamp
            )
        }

        for memo in memos {
            let committed = await writer.writeMemoEvent(memo: memo)
            XCTAssertTrue(committed)
        }

        let initialMetrics = metricsLock.withLock { state in
            let copy = state
            state.removeAll()
            return copy
        }
        XCTAssertEqual(initialMetrics.count, 5)
        for metric in initialMetrics {
            XCTAssertEqual(metric.bytesRead, 0)
            XCTAssertEqual(metric.parsedLines, 0)
            XCTAssertFalse(metric.alreadyCommitted)
        }

        let duplicateCommitted = await writer.writeMemoEvent(memo: memos[2])
        XCTAssertTrue(duplicateCommitted)
        let dupMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(dupMetrics.count, 1)
        XCTAssertEqual(dupMetrics[0].bytesRead, 0)
        XCTAssertEqual(dupMetrics[0].bytesWritten, 0)
        XCTAssertEqual(dupMetrics[0].parsedLines, 0)
        XCTAssertTrue(dupMetrics[0].alreadyCommitted)

        let lines = try Data(contentsOf: eventsFileURL(for: timestamp)).split(separator: 0x0A)
        XCTAssertEqual(lines.count, 5)
    }

    func testExternalModificationInvalidatesDedupIndexAndDetectsExternalEventID() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memo1 = MemoEntry(id: UUID(), text: "first", title: "First", duration: 1, date: timestamp)
        let committed1 = await writer.writeMemoEvent(memo: memo1)
        XCTAssertTrue(committed1)

        let fileURL = eventsFileURL(for: timestamp)
        let externalID = UUID()
        let externalLine = Data(#"{"id":"\#(externalID.uuidString)","type":"memo","text":"external"}"#.utf8 + [0x0A])
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: externalLine)
        }

        metricsLock.withLock { $0.removeAll() }
        let externalMemo = MemoEntry(id: externalID, text: "external", title: "External", duration: 1, date: timestamp)
        let dupCommitted = await writer.writeMemoEvent(memo: externalMemo)
        XCTAssertTrue(dupCommitted)
        let externalCheckMetrics = metricsLock.withLock { state in
            let copy = state
            state.removeAll()
            return copy
        }
        XCTAssertEqual(externalCheckMetrics.count, 1)
        XCTAssertGreaterThan(externalCheckMetrics[0].bytesRead, 0)
        XCTAssertEqual(externalCheckMetrics[0].bytesWritten, 0)
        XCTAssertTrue(externalCheckMetrics[0].alreadyCommitted)
        XCTAssertEqual(try Data(contentsOf: fileURL).split(separator: 0x0A).count, 2)

        let memo3 = MemoEntry(id: UUID(), text: "third", title: "Third", duration: 1, date: timestamp)
        let committed3 = await writer.writeMemoEvent(memo: memo3)
        XCTAssertTrue(committed3)
        let thirdMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(thirdMetrics.count, 1)
        XCTAssertEqual(thirdMetrics[0].bytesRead, 0)
        XCTAssertEqual(thirdMetrics[0].parsedLines, 0)
        XCTAssertFalse(thirdMetrics[0].alreadyCommitted)
        XCTAssertEqual(try Data(contentsOf: fileURL).split(separator: 0x0A).count, 3)
    }

    func testPartialTailRepairRewarmsDedupIndex() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memo1 = MemoEntry(id: UUID(), text: "first", title: "First", duration: 1, date: timestamp)
        let committed1 = await writer.writeMemoEvent(memo: memo1)
        XCTAssertTrue(committed1)

        let fileURL = eventsFileURL(for: timestamp)
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("{\"id\":\"corrupt".utf8))
        }

        metricsLock.withLock { $0.removeAll() }
        let memo2 = MemoEntry(id: UUID(), text: "second", title: "Second", duration: 1, date: timestamp)
        let committed2 = await writer.writeMemoEvent(memo: memo2)
        XCTAssertTrue(committed2)
        let repairMetrics = metricsLock.withLock { state in
            let copy = state
            state.removeAll()
            return copy
        }
        XCTAssertEqual(repairMetrics.count, 1)
        let repairMetric = try XCTUnwrap(repairMetrics.first)
        XCTAssertTrue(repairMetric.didRepair)
        XCTAssertGreaterThan(repairMetric.bytesRead, 0)
        XCTAssertFalse(repairMetric.alreadyCommitted)

        let memo3 = MemoEntry(id: UUID(), text: "third", title: "Third", duration: 1, date: timestamp)
        let committed3 = await writer.writeMemoEvent(memo: memo3)
        XCTAssertTrue(committed3)
        let postRepairMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(postRepairMetrics.count, 1)
        let postRepairMetric = try XCTUnwrap(postRepairMetrics.first)
        XCTAssertEqual(postRepairMetric.bytesRead, 0)
        XCTAssertEqual(postRepairMetric.parsedLines, 0)
        XCTAssertFalse(postRepairMetric.didRepair)
        XCTAssertFalse(postRepairMetric.alreadyCommitted)

        let lines = try Data(contentsOf: fileURL).split(separator: 0x0A)
        XCTAssertEqual(lines.count, 3)
        let decoded = try lines.map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)) }
        XCTAssertEqual(
            Set(decoded.map(\.id)),
            Set([memo1.id.uuidString, memo2.id.uuidString, memo3.id.uuidString])
        )
    }

    func testWriteDictationEventCopiesAudioOffMain() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let sourceCAF = rootURL.appendingPathComponent("source-recording.caf")
        let sourceData = Data("synthetic-caf-payload-\(UUID().uuidString)".utf8)
        try sourceData.write(to: sourceCAF)

        let result = TranscriptionResult(
            text: "Hello world",
            rawTranscript: "Hello world",
            duration: 1.5,
            captureDiagnostics: nil,
            recordingURL: sourceCAF,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: nil,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil
        )
        let entry = DictationEntry.make(
            id: UUID(),
            text: result.text,
            context: result.capturedContext,
            wordCount: 2,
            duration: 1.5,
            mode: .dictation,
            date: timestamp
        )

        let committed = await writer.writeDictationEvent(
            result: result,
            resolvedText: result.text,
            entry: entry,
            autoPasted: true,
            autoSent: false,
            copiedToClipboard: false,
            saveAudioEnabled: true,
            includeContextMetadata: true
        )
        XCTAssertTrue(committed)

        let expectedRelativePath = "stream/audio/\(entry.id.uuidString).caf"
        let copiedURL = rootURL.appendingPathComponent(expectedRelativePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedURL.path))
        XCTAssertEqual(try Data(contentsOf: copiedURL), sourceData)

        let lines = try Data(contentsOf: eventsFileURL(for: timestamp)).split(separator: 0x0A)
        let line = try XCTUnwrap(lines.last)
        let event = try JSONDecoder().decode(ActivityStreamEvent.self, from: Data(line))
        XCTAssertEqual(event.audioPath, expectedRelativePath)
        await writer.quiesceForWorkspaceClear()
    }

    func testExternalReplacementBetweenAppendAndIndexPublishDoesNotPoisonDedupIndex() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer {
            ActivityStreamWriter.onAppendMetricsForTesting = nil
            ActivityStreamWriter.onBeforePublishDedupIndexForTesting = nil
        }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memoA = MemoEntry(id: UUID(), text: "event A", title: "A", duration: 1, date: timestamp)
        let memoB = MemoEntry(id: UUID(), text: "event B", title: "B", duration: 1, date: timestamp)
        let memoC = MemoEntry(id: UUID(), text: "event C", title: "C", duration: 1, date: timestamp)

        let committedA = await writer.writeMemoEvent(memo: memoA)
        XCTAssertTrue(committedA)

        let fileURL = eventsFileURL(for: timestamp)
        let injectedReplacement = OSAllocatedUnfairLock(initialState: false)
        ActivityStreamWriter.onBeforePublishDedupIndexForTesting = { targetURL in
            guard targetURL.standardizedFileURL == fileURL.standardizedFileURL else { return }
            let shouldInject = injectedReplacement.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard shouldInject else { return }

            let replacementURL = targetURL.deletingLastPathComponent()
                .appendingPathComponent("external-replacement-\(UUID().uuidString).jsonl")
            let lineC = Data(#"{"id":"\#(memoC.id.uuidString)","type":"memo","text":"event C"}"#.utf8 + [0x0A])
            try? lineC.write(to: replacementURL, options: .atomic)
            _ = Darwin.rename(replacementURL.path, targetURL.path)
        }

        let committedB = await writer.writeMemoEvent(memo: memoB)
        XCTAssertFalse(committedB, "Writer must not acknowledge event B after external file replacement dropped it")

        ActivityStreamWriter.onBeforePublishDedupIndexForTesting = nil
        metricsLock.withLock { $0.removeAll() }

        let retryB = await writer.writeMemoEvent(memo: memoB)
        XCTAssertTrue(retryB)
        let retryMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(retryMetrics.count, 1)
        let retryMetric = try XCTUnwrap(retryMetrics.first)
        XCTAssertGreaterThan(retryMetric.bytesRead, 0, "Retry must cold-scan replacement file instead of trusting poisoned cache")
        XCTAssertFalse(retryMetric.alreadyCommitted)

        let lines = try Data(contentsOf: fileURL).split(separator: 0x0A)
        let decodedIDs = try lines.map {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }
        XCTAssertEqual(decodedIDs, [memoC.id.uuidString, memoB.id.uuidString])

        // Also cover cold-scan replacement between `alreadyCommitted` verification and index publish:
        // create a distinct day file containing memoE and memoD, evict/miss cache (fresh file), replace with [memoF],
        // and verify retry does not trust the replacement or lose memoD.
        let coldDate = timestamp.addingTimeInterval(86_400)
        let memoD = MemoEntry(id: UUID(), text: "event D", title: "D", duration: 1, date: coldDate)
        let memoE = MemoEntry(id: UUID(), text: "event E", title: "E", duration: 1, date: coldDate)
        let memoF = MemoEntry(id: UUID(), text: "event F", title: "F", duration: 1, date: coldDate)
        let coldURL = eventsFileURL(for: coldDate)
        let preColdData = Data(
            #"{"id":"\#(memoE.id.uuidString)","type":"memo","text":"E"}"#.utf8 + [0x0A]
            + #"{"id":"\#(memoD.id.uuidString)","type":"memo","text":"D"}"#.utf8 + [0x0A]
        )
        try preColdData.write(to: coldURL, options: .atomic)

        let injectedColdReplacement = OSAllocatedUnfairLock(initialState: false)
        ActivityStreamWriter.onBeforePublishDedupIndexForTesting = { targetURL in
            guard targetURL.standardizedFileURL == coldURL.standardizedFileURL else { return }
            let shouldInject = injectedColdReplacement.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            guard shouldInject else { return }
            let replacementURL = targetURL.deletingLastPathComponent()
                .appendingPathComponent("external-cold-replacement-\(UUID().uuidString).jsonl")
            let lineF = Data(#"{"id":"\#(memoF.id.uuidString)","type":"memo","text":"F"}"#.utf8 + [0x0A])
            try? lineF.write(to: replacementURL, options: .atomic)
            _ = Darwin.rename(replacementURL.path, targetURL.path)
        }

        let coldCheckD = await writer.writeMemoEvent(memo: memoD)
        XCTAssertFalse(coldCheckD)
        ActivityStreamWriter.onBeforePublishDedupIndexForTesting = nil
        let coldRetryD = await writer.writeMemoEvent(memo: memoD)
        XCTAssertTrue(coldRetryD)

        let coldLines = try Data(contentsOf: coldURL).split(separator: 0x0A)
        let coldIDs = try coldLines.map {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }
        XCTAssertEqual(coldIDs, [memoF.id.uuidString, memoD.id.uuidString])
    }

    func testFailedDictationRetryPreservesPreviouslySavedAudioAndConcurrentRetriesSerialize() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let sourceCAF = rootURL.appendingPathComponent("original.caf")
        let originalBytes = Data("original-dictation-audio-bytes".utf8)
        try originalBytes.write(to: sourceCAF)

        let sharedID = UUID()
        let entry = DictationEntry.make(
            id: sharedID,
            text: "First attempt",
            context: .empty,
            wordCount: 2,
            duration: 1.5,
            mode: .dictation,
            date: timestamp
        )
        let resultWithAudio = TranscriptionResult(
            text: "First attempt", rawTranscript: "First attempt", duration: 1.5,
            captureDiagnostics: nil, recordingURL: sourceCAF, selectedText: nil, selectedRange: nil,
            targetApp: "Notes", targetBundleId: "com.apple.Notes",
            windowTitle: nil, browserURL: nil, codeFileName: nil, slackRecipient: nil,
            focusedFieldContent: nil, visibleTextSnippets: nil
        )

        let initialOK = await writer.writeDictationEvent(
            result: resultWithAudio,
            resolvedText: "First attempt",
            entry: entry,
            autoPasted: true,
            autoSent: false,
            copiedToClipboard: false,
            saveAudioEnabled: true,
            includeContextMetadata: false
        )
        XCTAssertTrue(initialOK)

        let expectedRelativePath = "stream/audio/\(sharedID.uuidString).caf"
        let destURL = rootURL.appendingPathComponent(expectedRelativePath)
        XCTAssertEqual(try Data(contentsOf: destURL), originalBytes)

        // Retry with unreadable/missing source URL must NEVER delete the saved audio.
        let missingSource = rootURL.appendingPathComponent("missing-source.caf")
        let retryResultMissing = TranscriptionResult(
            text: "Retry missing source", rawTranscript: "Retry missing source", duration: 1.5,
            captureDiagnostics: nil, recordingURL: missingSource, selectedText: nil, selectedRange: nil,
            targetApp: "Notes", targetBundleId: "com.apple.Notes",
            windowTitle: nil, browserURL: nil, codeFileName: nil, slackRecipient: nil,
            focusedFieldContent: nil, visibleTextSnippets: nil
        )
        let retryMissingOK = await writer.writeDictationEvent(
            result: retryResultMissing,
            resolvedText: "Retry missing source",
            entry: entry,
            autoPasted: false,
            autoSent: false,
            copiedToClipboard: true,
            saveAudioEnabled: true,
            includeContextMetadata: false
        )
        XCTAssertTrue(retryMissingOK)
        XCTAssertEqual(try Data(contentsOf: destURL), originalBytes)

        // Overlapping same-ID live write and recovered write serialize cleanly and keep valid audio & single JSONL entry.
        let concurrentID = UUID()
        let concurrentEntry = DictationEntry.make(
            id: concurrentID,
            text: "Concurrent words",
            context: .empty,
            wordCount: 2,
            duration: 1.0,
            mode: .dictation,
            date: timestamp
        )
        let concurrentResult = TranscriptionResult(
            text: "Concurrent words", rawTranscript: "Concurrent words", duration: 1.0,
            captureDiagnostics: nil, recordingURL: sourceCAF, selectedText: nil, selectedRange: nil,
            targetApp: "Notes", targetBundleId: "com.apple.Notes",
            windowTitle: nil, browserURL: nil, codeFileName: nil, slackRecipient: nil,
            focusedFieldContent: nil, visibleTextSnippets: nil
        )
        let liveTask = Task { @MainActor in
            await writer.writeDictationEvent(
                result: concurrentResult,
                resolvedText: "Concurrent words",
                entry: concurrentEntry,
                autoPasted: true,
                autoSent: false,
                copiedToClipboard: false,
                saveAudioEnabled: true,
                includeContextMetadata: false
            )
        }
        let recoveredTask = Task { @MainActor in
            await writer.writeRecoveredDictationEvent(
                entry: concurrentEntry,
                includeContextMetadata: false
            )
        }
        let r1 = await liveTask.value
        let r2 = await recoveredTask.value
        XCTAssertTrue(r1)
        XCTAssertTrue(r2)

        let concurrentDest = rootURL.appendingPathComponent("stream/audio/\(concurrentID.uuidString).caf")
        XCTAssertEqual(try Data(contentsOf: concurrentDest), originalBytes)

        let lines = try Data(contentsOf: eventsFileURL(for: timestamp)).split(separator: 0x0A)
        let events = try lines.map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)) }
        let matchingConcurrent = events.filter { $0.id == concurrentID.uuidString }
        XCTAssertEqual(matchingConcurrent.count, 1)
        XCTAssertEqual(matchingConcurrent.first?.audioPath, "stream/audio/\(concurrentID.uuidString).caf")

        await writer.quiesceForWorkspaceClear()
    }

    func testCachedFDDetectsExternalReplacementBeforeAppendAndRewarms() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memoA = MemoEntry(id: UUID(), text: "event A", title: "A", duration: 1, date: timestamp)
        let memoB = MemoEntry(id: UUID(), text: "event B", title: "B", duration: 1, date: timestamp)
        let memoC = MemoEntry(id: UUID(), text: "event C", title: "C", duration: 1, date: timestamp)
        let memoD = MemoEntry(id: UUID(), text: "event D", title: "D", duration: 1, date: timestamp)

        let committedA = await writer.writeMemoEvent(memo: memoA)
        XCTAssertTrue(committedA)
        let fileURL = eventsFileURL(for: timestamp)
        let replacementURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("external-cached-fd-replacement-\(UUID().uuidString).jsonl")
        let lineC = Data(#"{"id":"\#(memoC.id.uuidString)","type":"memo","text":"event C"}"#.utf8 + [0x0A])
        try lineC.write(to: replacementURL, options: .atomic)
        XCTAssertEqual(Darwin.rename(replacementURL.path, fileURL.path), 0)

        metricsLock.withLock { $0.removeAll() }
        let committedB = await writer.writeMemoEvent(memo: memoB)
        XCTAssertTrue(committedB)
        let replaceMetrics = metricsLock.withLock { state in
            let copy = state
            state.removeAll()
            return copy
        }
        XCTAssertEqual(replaceMetrics.count, 1)
        let replaceMetric = try XCTUnwrap(replaceMetrics.first)
        XCTAssertGreaterThan(replaceMetric.bytesRead, 0)
        XCTAssertFalse(replaceMetric.alreadyCommitted)

        let afterReplaceIDs = try Data(contentsOf: fileURL).split(separator: 0x0A).map {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }
        XCTAssertEqual(afterReplaceIDs, [memoC.id.uuidString, memoB.id.uuidString])

        let committedD = await writer.writeMemoEvent(memo: memoD)
        XCTAssertTrue(committedD)
        let rewarmedMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(rewarmedMetrics.count, 1)
        let rewarmedMetric = try XCTUnwrap(rewarmedMetrics.first)
        XCTAssertEqual(rewarmedMetric.bytesRead, 0)
        XCTAssertEqual(rewarmedMetric.parsedLines, 0)
        XCTAssertFalse(rewarmedMetric.alreadyCommitted)

        let finalIDs = try Data(contentsOf: fileURL).split(separator: 0x0A).map {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }
        XCTAssertEqual(finalIDs, [memoC.id.uuidString, memoB.id.uuidString, memoD.id.uuidString])
        await writer.quiesceForWorkspaceClear()
    }

    func testCachedFDDetectsExternalUnlinkBeforeAppendAndRecreatesFile() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memoA = MemoEntry(id: UUID(), text: "event A", title: "A", duration: 1, date: timestamp)
        let memoB = MemoEntry(id: UUID(), text: "event B", title: "B", duration: 1, date: timestamp)
        let memoC = MemoEntry(id: UUID(), text: "event C", title: "C", duration: 1, date: timestamp)

        let committedA = await writer.writeMemoEvent(memo: memoA)
        XCTAssertTrue(committedA)
        let fileURL = eventsFileURL(for: timestamp)
        XCTAssertEqual(Darwin.unlink(fileURL.path), 0)

        metricsLock.withLock { $0.removeAll() }
        let committedB = await writer.writeMemoEvent(memo: memoB)
        XCTAssertTrue(committedB)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let recreatedIDs = try Data(contentsOf: fileURL).split(separator: 0x0A).map {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }
        XCTAssertEqual(recreatedIDs, [memoB.id.uuidString])

        metricsLock.withLock { $0.removeAll() }
        let committedC = await writer.writeMemoEvent(memo: memoC)
        XCTAssertTrue(committedC)
        let followUpMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(followUpMetrics.count, 1)
        XCTAssertEqual(try XCTUnwrap(followUpMetrics.first).bytesRead, 0)

        let finalIDs = try Data(contentsOf: fileURL).split(separator: 0x0A).map {
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }
        XCTAssertEqual(finalIDs, [memoB.id.uuidString, memoC.id.uuidString])
        await writer.quiesceForWorkspaceClear()
    }

    func testCachedFDReleasesAdvisoryLockBetweenAppends() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memoA = MemoEntry(id: UUID(), text: "first", title: "First", duration: 1, date: timestamp)
        let memoB = MemoEntry(id: UUID(), text: "second", title: "Second", duration: 1, date: timestamp)

        let committedA = await writer.writeMemoEvent(memo: memoA)
        XCTAssertTrue(committedA)
        XCTAssertEqual(ActivityStreamWriter.cachedOpenFDCountForTesting(under: rootURL), 1)

        let fileURL = eventsFileURL(for: timestamp)
        let probeFD = Darwin.open(fileURL.path, O_RDONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(probeFD, 0)
        XCTAssertEqual(flock(probeFD, LOCK_EX | LOCK_NB), 0)
        _ = flock(probeFD, LOCK_UN)
        _ = Darwin.close(probeFD)

        metricsLock.withLock { $0.removeAll() }
        let committedB = await writer.writeMemoEvent(memo: memoB)
        XCTAssertTrue(committedB)
        let secondMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(secondMetrics.count, 1)
        let secondMetric = try XCTUnwrap(secondMetrics.first)
        XCTAssertEqual(secondMetric.bytesRead, 0)
        XCTAssertEqual(secondMetric.parsedLines, 0)

        let lines = try Data(contentsOf: fileURL).split(separator: 0x0A)
        XCTAssertEqual(lines.count, 2)
        await writer.quiesceForWorkspaceClear()
    }

    func testCachedFDRespectsOpenCapAndClosesOnQuiesceAndClear() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let baseDate = Date(timeIntervalSince1970: 1_711_793_600)
        let totalDays = ActivityStreamWriter.maxCachedOpenFDs + 4
        for dayOffset in 0..<totalDays {
            let date = baseDate.addingTimeInterval(Double(dayOffset) * 86_400)
            let memo = MemoEntry(id: UUID(), text: "day \(dayOffset)", title: "Day \(dayOffset)", duration: 1, date: date)
            let dayCommitted = await writer.writeMemoEvent(memo: memo)
            XCTAssertTrue(dayCommitted)
        }
        XCTAssertEqual(
            ActivityStreamWriter.cachedOpenFDCountForTesting(under: rootURL),
            ActivityStreamWriter.maxCachedOpenFDs
        )

        metricsLock.withLock { $0.removeAll() }
        let dayZeroSecond = MemoEntry(id: UUID(), text: "day 0 second", title: "Day 0 Second", duration: 1, date: baseDate)
        let dayZeroSecondCommitted = await writer.writeMemoEvent(memo: dayZeroSecond)
        XCTAssertTrue(dayZeroSecondCommitted)
        let dayZeroMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(dayZeroMetrics.count, 1)
        let dayZeroMetric = try XCTUnwrap(dayZeroMetrics.first)
        XCTAssertEqual(dayZeroMetric.bytesRead, 0)
        XCTAssertEqual(dayZeroMetric.parsedLines, 0)
        XCTAssertEqual(
            ActivityStreamWriter.cachedOpenFDCountForTesting(under: rootURL),
            ActivityStreamWriter.maxCachedOpenFDs
        )

        await writer.quiesceForWorkspaceClear()
        XCTAssertEqual(ActivityStreamWriter.cachedOpenFDCountForTesting(under: rootURL), 0)

        writer.resumeAfterWorkspaceClear()
        metricsLock.withLock { $0.removeAll() }
        let dayZeroThird = MemoEntry(id: UUID(), text: "day 0 third", title: "Day 0 Third", duration: 1, date: baseDate)
        let dayZeroThirdCommitted = await writer.writeMemoEvent(memo: dayZeroThird)
        XCTAssertTrue(dayZeroThirdCommitted)
        let resumeMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(resumeMetrics.count, 1)
        let resumeMetric = try XCTUnwrap(resumeMetrics.first)
        XCTAssertEqual(resumeMetric.bytesRead, 0)
        XCTAssertEqual(resumeMetric.parsedLines, 0)
        XCTAssertEqual(ActivityStreamWriter.cachedOpenFDCountForTesting(under: rootURL), 1)

        await writer.clearWorkspaceData()
        XCTAssertEqual(ActivityStreamWriter.cachedOpenFDCountForTesting(under: rootURL), 0)
    }

    func testDayBucketRolloverSplitsMidnightEventsAcrossDailyFiles() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let dayOneLate = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: .current, year: 2024, month: 6, day: 15, hour: 23, minute: 59, second: 59
        )))
        let dayTwoMidnight = dayOneLate.addingTimeInterval(1)
        let dayTwoFollowUp = dayOneLate.addingTimeInterval(31)

        let memo1 = MemoEntry(id: UUID(), text: "before midnight", title: "Day1", duration: 1, date: dayOneLate)
        let memo2 = MemoEntry(id: UUID(), text: "at midnight", title: "Day2A", duration: 1, date: dayTwoMidnight)
        let memo3 = MemoEntry(id: UUID(), text: "after midnight", title: "Day2B", duration: 1, date: dayTwoFollowUp)

        let committed1 = await writer.writeMemoEvent(memo: memo1)
        XCTAssertTrue(committed1)
        let committed2 = await writer.writeMemoEvent(memo: memo2)
        XCTAssertTrue(committed2)

        metricsLock.withLock { $0.removeAll() }
        let committed3 = await writer.writeMemoEvent(memo: memo3)
        XCTAssertTrue(committed3)

        let dayTwoFollowUpMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(dayTwoFollowUpMetrics.count, 1)
        let metric3 = try XCTUnwrap(dayTwoFollowUpMetrics.first)
        XCTAssertEqual(metric3.bytesRead, 0)
        XCTAssertEqual(metric3.parsedLines, 0)
        XCTAssertFalse(metric3.alreadyCommitted)

        let dayOneLines = try Data(contentsOf: eventsFileURL(for: dayOneLate)).split(separator: 0x0A)
        let dayTwoLines = try Data(contentsOf: eventsFileURL(for: dayTwoMidnight)).split(separator: 0x0A)
        XCTAssertEqual(dayOneLines.count, 1)
        XCTAssertEqual(dayTwoLines.count, 2)
        let dayOneIDs = try dayOneLines.map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        let dayTwoIDs = try dayTwoLines.map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        XCTAssertEqual(dayOneIDs, [memo1.id.uuidString])
        XCTAssertEqual(dayTwoIDs, [memo2.id.uuidString, memo3.id.uuidString])
        await writer.quiesceForWorkspaceClear()
    }

    func testCachedFDDetectsParentDirectoryReplacementWithoutWritingToArchive() async throws {
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        let timestamp = Date(timeIntervalSince1970: 1_711_793_600)
        let memoA = MemoEntry(id: UUID(), text: "archived entry", title: "A", duration: 1, date: timestamp)
        let memoB = MemoEntry(id: UUID(), text: "active entry 1", title: "B", duration: 1, date: timestamp)
        let memoC = MemoEntry(id: UUID(), text: "active entry 2", title: "C", duration: 1, date: timestamp)

        let committedA = await writer.writeMemoEvent(memo: memoA)
        XCTAssertTrue(committedA)

        let activeDir = rootURL.appendingPathComponent("stream/events", isDirectory: true)
        let archiveDir = rootURL.appendingPathComponent("stream/events-archive", isDirectory: true)
        let fileName = "\(dateStem(for: timestamp)).jsonl"
        let archivedFile = archiveDir.appendingPathComponent(fileName)
        let activeFile = activeDir.appendingPathComponent(fileName)

        try FileManager.default.moveItem(at: activeDir, to: archiveDir)
        try FileManager.default.createDirectory(at: activeDir, withIntermediateDirectories: true)

        metricsLock.withLock { $0.removeAll() }
        let committedB = await writer.writeMemoEvent(memo: memoB)
        XCTAssertTrue(committedB)

        let archivedIDsAfterB = try Data(contentsOf: archivedFile).split(separator: 0x0A).map {
            try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id
        }
        XCTAssertEqual(archivedIDsAfterB, [memoA.id.uuidString])

        let activeIDsAfterB = try Data(contentsOf: activeFile).split(separator: 0x0A).map {
            try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id
        }
        XCTAssertEqual(activeIDsAfterB, [memoB.id.uuidString])

        metricsLock.withLock { $0.removeAll() }
        let committedC = await writer.writeMemoEvent(memo: memoC)
        XCTAssertTrue(committedC)
        let warmMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(warmMetrics.count, 1)
        let warmMetric = try XCTUnwrap(warmMetrics.first)
        XCTAssertEqual(warmMetric.bytesRead, 0)
        XCTAssertEqual(warmMetric.parsedLines, 0)

        let activeIDsAfterC = try Data(contentsOf: activeFile).split(separator: 0x0A).map {
            try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id
        }
        XCTAssertEqual(activeIDsAfterC, [memoB.id.uuidString, memoC.id.uuidString])
        let archivedIDsAfterC = try Data(contentsOf: archivedFile).split(separator: 0x0A).map {
            try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id
        }
        XCTAssertEqual(archivedIDsAfterC, [memoA.id.uuidString])
        await writer.quiesceForWorkspaceClear()
    }

    func testDayBucketRolloverAcrossMidnightDSTTransition() async throws {
        let santiago = try XCTUnwrap(TimeZone(identifier: "America/Santiago"))
        let dstRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantDSTTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dstRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dstRoot) }

        let dstWriter = ActivityStreamWriter(fileManager: .default, supportRoot: dstRoot, timeZone: santiago)
        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = santiago

        // Spring-forward at midnight in America/Santiago: 2024-09-08 begins at 01:00.
        let sep8Noon = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: santiago, year: 2024, month: 9, day: 8, hour: 12, minute: 0
        )))
        let sep9Early = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: santiago, year: 2024, month: 9, day: 9, hour: 0, minute: 30
        )))
        let sep9FollowUp = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: santiago, year: 2024, month: 9, day: 9, hour: 0, minute: 45
        )))

        let memoSep8 = MemoEntry(id: UUID(), text: "spring forward day", title: "Sep8", duration: 1, date: sep8Noon)
        let memoSep9Early = MemoEntry(id: UUID(), text: "next day 00:30", title: "Sep9A", duration: 1, date: sep9Early)
        let memoSep9FollowUp = MemoEntry(id: UUID(), text: "next day 00:45", title: "Sep9B", duration: 1, date: sep9FollowUp)

        let okSep8 = await dstWriter.writeMemoEvent(memo: memoSep8)
        XCTAssertTrue(okSep8)
        let okSep9A = await dstWriter.writeMemoEvent(memo: memoSep9Early)
        XCTAssertTrue(okSep9A)

        metricsLock.withLock { $0.removeAll() }
        let okSep9B = await dstWriter.writeMemoEvent(memo: memoSep9FollowUp)
        XCTAssertTrue(okSep9B)
        let sep9FollowUpMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(sep9FollowUpMetrics.count, 1)
        let sep9Metric = try XCTUnwrap(sep9FollowUpMetrics.first)
        XCTAssertEqual(sep9Metric.bytesRead, 0)
        XCTAssertEqual(sep9Metric.parsedLines, 0)

        let eventsDir = dstRoot.appendingPathComponent("stream/events", isDirectory: true)
        let sep8IDs = try Data(contentsOf: eventsDir.appendingPathComponent("2024-09-08.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        let sep9IDs = try Data(contentsOf: eventsDir.appendingPathComponent("2024-09-09.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        XCTAssertEqual(sep8IDs, [memoSep8.id.uuidString])
        XCTAssertEqual(sep9IDs, [memoSep9Early.id.uuidString, memoSep9FollowUp.id.uuidString])

        // Fall-back at midnight in America/Santiago: 2024-04-06 -> 2024-04-07.
        let apr6Noon = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: santiago, year: 2024, month: 4, day: 6, hour: 12, minute: 0
        )))
        let apr7Early = try XCTUnwrap(calendar.date(from: DateComponents(
            timeZone: santiago, year: 2024, month: 4, day: 7, hour: 0, minute: 30
        )))
        let memoApr6 = MemoEntry(id: UUID(), text: "fall back day", title: "Apr6", duration: 1, date: apr6Noon)
        let memoApr7 = MemoEntry(id: UUID(), text: "after fall back", title: "Apr7", duration: 1, date: apr7Early)

        let okApr6 = await dstWriter.writeMemoEvent(memo: memoApr6)
        XCTAssertTrue(okApr6)
        let okApr7 = await dstWriter.writeMemoEvent(memo: memoApr7)
        XCTAssertTrue(okApr7)

        let apr6IDs = try Data(contentsOf: eventsDir.appendingPathComponent("2024-04-06.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        let apr7IDs = try Data(contentsOf: eventsDir.appendingPathComponent("2024-04-07.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        XCTAssertEqual(apr6IDs, [memoApr6.id.uuidString])
        XCTAssertEqual(apr7IDs, [memoApr7.id.uuidString])

        await dstWriter.quiesceForWorkspaceClear()
    }

    func testDayBucketInvalidatesWhenLiveTimeZoneChanges() async throws {
        let tzRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantLiveTZTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tzRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tzRoot) }

        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let activeTimeZone = OSAllocatedUnfairLock(initialState: losAngeles)

        let liveWriter = ActivityStreamWriter(
            fileManager: .default,
            supportRoot: tzRoot,
            timeZoneProvider: { activeTimeZone.withLock { $0 } }
        )

        let metricsLock = OSAllocatedUnfairLock(initialState: [ActivityStreamWriter.AppendMetrics]())
        ActivityStreamWriter.onAppendMetricsForTesting = { metric in
            metricsLock.withLock { $0.append(metric) }
        }
        defer { ActivityStreamWriter.onAppendMetricsForTesting = nil }

        var laCalendar = Calendar(identifier: .gregorian)
        laCalendar.timeZone = losAngeles
        let instant = try XCTUnwrap(laCalendar.date(from: DateComponents(
            timeZone: losAngeles, year: 2024, month: 6, day: 15, hour: 22, minute: 0
        )))

        let memoLA = MemoEntry(id: UUID(), text: "la late night", title: "LA", duration: 1, date: instant)
        let committedLA = await liveWriter.writeMemoEvent(memo: memoLA)
        XCTAssertTrue(committedLA)

        activeTimeZone.withLock { $0 = tokyo }

        let memoTokyo = MemoEntry(id: UUID(), text: "tokyo afternoon", title: "Tokyo1", duration: 1, date: instant)
        let committedTokyo = await liveWriter.writeMemoEvent(memo: memoTokyo)
        XCTAssertTrue(committedTokyo)

        metricsLock.withLock { $0.removeAll() }
        let memoTokyoFollowUp = MemoEntry(
            id: UUID(), text: "tokyo follow up", title: "Tokyo2", duration: 1, date: instant.addingTimeInterval(60)
        )
        let committedTokyoFollowUp = await liveWriter.writeMemoEvent(memo: memoTokyoFollowUp)
        XCTAssertTrue(committedTokyoFollowUp)

        let followUpMetrics = metricsLock.withLock { $0 }
        XCTAssertEqual(followUpMetrics.count, 1)
        let followUpMetric = try XCTUnwrap(followUpMetrics.first)
        XCTAssertEqual(followUpMetric.bytesRead, 0)
        XCTAssertEqual(followUpMetric.parsedLines, 0)

        let eventsDir = tzRoot.appendingPathComponent("stream/events", isDirectory: true)
        let june15IDs = try Data(contentsOf: eventsDir.appendingPathComponent("2024-06-15.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        let june16IDs = try Data(contentsOf: eventsDir.appendingPathComponent("2024-06-16.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(ActivityStreamEvent.self, from: Data($0)).id }
        XCTAssertEqual(june15IDs, [memoLA.id.uuidString])
        XCTAssertEqual(june16IDs, [memoTokyo.id.uuidString, memoTokyoFollowUp.id.uuidString])

        let defaultDate = Date(timeIntervalSince1970: 1_711_793_600)
        let defaultMemo1 = MemoEntry(id: UUID(), text: "before tz note", title: "TZ1", duration: 1, date: defaultDate)
        let defaultCommitted1 = await writer.writeMemoEvent(memo: defaultMemo1)
        XCTAssertTrue(defaultCommitted1)

        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        await Task.yield()

        let defaultMemo2 = MemoEntry(id: UUID(), text: "after tz note", title: "TZ2", duration: 1, date: defaultDate)
        let defaultCommitted2 = await writer.writeMemoEvent(memo: defaultMemo2)
        XCTAssertTrue(defaultCommitted2)

        await liveWriter.quiesceForWorkspaceClear()
        await writer.quiesceForWorkspaceClear()
    }

    @MainActor
    func testTimeZoneForTestingAppliesConsistentlyAcrossWriteGenerateAndRemoveOnNonMatchingHost() async throws {
        let tzRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantTZConsistency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tzRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tzRoot) }

        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let writer = ActivityStreamWriter(
            fileManager: .default,
            supportRoot: tzRoot,
            timeZoneProvider: { utc }
        )
        writer.timeZoneForTesting = losAngeles
        defer { writer.timeZoneForTesting = nil }

        var laCalendar = Calendar(identifier: .gregorian)
        laCalendar.timeZone = losAngeles
        let may12LateLA = try XCTUnwrap(laCalendar.date(from: DateComponents(
            timeZone: losAngeles, year: 2026, month: 5, day: 12, hour: 23, minute: 30
        )))

        let memo = MemoEntry(
            id: UUID(),
            text: "Late twelfth dictation note",
            title: "Late Twelfth",
            duration: 1,
            date: may12LateLA
        )
        let wrote = await writer.writeMemoEvent(memo: memo)
        XCTAssertTrue(wrote)

        await writer.generateDailyMarkdown(for: may12LateLA)

        let eventsDir = tzRoot.appendingPathComponent("stream/events", isDirectory: true)
        let journalDir = tzRoot.appendingPathComponent("stream/journal", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: eventsDir.appendingPathComponent("2026-05-12.jsonl").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalDir.appendingPathComponent("2026-05-12.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: eventsDir.appendingPathComponent("2026-05-13.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalDir.appendingPathComponent("2026-05-13.md").path))

        let removed = await writer.removeEvent(id: memo.id, date: may12LateLA)
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalDir.appendingPathComponent("2026-05-12.md").path))

        await writer.quiesceForWorkspaceClear()
    }

    private func ambientFileURL(for date: Date) -> URL {
        rootURL
            .appendingPathComponent("stream", isDirectory: true)
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("\(dateStem(for: date)).jsonl")
    }

    private func eventsFileURL(for date: Date) -> URL {
        rootURL
            .appendingPathComponent("stream", isDirectory: true)
            .appendingPathComponent("events", isDirectory: true)
            .appendingPathComponent("\(dateStem(for: date)).jsonl")
    }

    private func currentAmbientFileURL() -> URL {
        rootURL
            .appendingPathComponent("stream", isDirectory: true)
            .appendingPathComponent("ambient", isDirectory: true)
            .appendingPathComponent("current.json")
    }

    private func dateStem(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        return formatter.string(from: date)
    }
}
