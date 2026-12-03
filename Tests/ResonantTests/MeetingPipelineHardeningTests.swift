@preconcurrency import AVFoundation
import Defaults
import Foundation
import os
import Security
import SwiftData
import XCTest
@testable import Resonant

final class MeetingPipelineHardeningTests: XCTestCase {

    private final class DelayedTestBackend: MeetingTranscriptionBackend, @unchecked Sendable {
        let displayName = "DelayedTestBackend"
        private let delay: Duration
        private let responses: OSAllocatedUnfairLock<[String]>
        private let recordedCallCount = OSAllocatedUnfairLock(initialState: 0)

        init(delay: Duration, responses: [String]) {
            self.delay = delay
            self.responses = OSAllocatedUnfairLock(initialState: responses)
        }

        var callCount: Int { recordedCallCount.withLock { $0 } }

        func prepare(onStatus: @Sendable (String) -> Void) async throws {}

        func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
            let index = recordedCallCount.withLock { value -> Int in
                let current = value
                value += 1
                return current
            }
            try await Task.sleep(for: delay)
            try Task.checkCancellation()
            return responses.withLock { list in
                if index < list.count { return list[index] }
                return "Segment \(index + 1)"
            }
        }
    }

    private final class RecordedSegmentsBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: [MeetingTranscribedSegment]())
        func append(_ segment: MeetingTranscribedSegment) {
            lock.withLock { $0.append(segment) }
        }
        var items: [MeetingTranscribedSegment] { lock.withLock { $0 } }
    }

    private final class RecordedAmplitudesBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: [Float]())
        func append(_ samples: [Float]) {
            guard let first = samples.first else { return }
            lock.withLock { $0.append(first) }
        }
        var firstSamples: [Float] { lock.withLock { $0 } }
    }

    private static func makePCMBuffer(sampleRate: Double = 16_000, amplitude: Float, count: Int) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        let data = buffer.floatChannelData![0]
        for idx in 0..<count {
            data[idx] = amplitude
        }
        return buffer
    }

    private static func makeScriptedVAD(_ script: [Int: MeetingStreamingVADEvent]) -> MeetingStreamingVADAdapter {
        actor ChunkCounter {
            var count = 0
            func next(script: [Int: MeetingStreamingVADEvent]) -> MeetingStreamingVADEvent? {
                let idx = count
                count += 1
                return script[idx]
            }
            func reset() {
                count = 0
            }
        }
        return MeetingStreamingVADAdapter {
            let counter = ChunkCounter()
            return MeetingStreamingVADAdapter.Session(
                processChunk: { _ in
                    await counter.next(script: script)
                },
                reset: {
                    await counter.reset()
                }
            )
        }
    }

    func testNormalStopDrainsDelayedASRAndFlushesTrailingUnterminatedSpeech() async throws {
        let backend = DelayedTestBackend(
            delay: .milliseconds(90),
            responses: ["First utterance completed", "Trailing unterminated utterance"]
        )
        // Chunk size is 4096 samples (~0.256s).
        // Chunk 0 -> speechStart, chunk 4 -> speechEnd (~1.28s > 0.5s minimum),
        // Chunk 6 -> speechStart, stream ends at chunk 10 BEFORE speechEnd (~1.02s trailing).
        let vad = Self.makeScriptedVAD([
            0: .speechStart,
            4: .speechEnd,
            6: .speechStart,
        ])

        let sessionID = UUID()
        let writer = try MeetingSessionWriter(sessionID: sessionID)
        let jsonlRelativePath = await writer.relativePath
        let jsonlURL = AppSupportPaths.resonantRoot().appendingPathComponent(jsonlRelativePath)
        defer { try? FileManager.default.removeItem(at: jsonlURL) }

        let sessionStart = Date(timeIntervalSince1970: 1_700_000_000)
        let (stream, continuation) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        let transcriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en_US"),
            vadAdapter: vad,
            speaker: .you,
            channelLabel: "test-drain",
            onFinal: { segment in
                await writer.append(MeetingUtterance(
                    text: segment.text,
                    speaker: segment.speaker,
                    timestamp: sessionStart.addingTimeInterval(segment.start),
                    mediaOffsetSeconds: segment.start
                ))
            }
        )

        let runner = Task {
            await transcriber.run(eventStream: stream)
        }

        for _ in 0..<10 {
            _ = continuation.yield(.buffer(
                Self.makePCMBuffer(amplitude: 0.2, count: 4096),
                generation: 0,
                captureUptime: ProcessInfo.processInfo.systemUptime
            ))
        }
        // Finish stream WITHOUT cancelling `runner` — mirrors graceful Stop drain.
        continuation.finish()
        await runner.value

        let closedUtterances = await writer.close()
        XCTAssertEqual(backend.callCount, 2)
        XCTAssertEqual(closedUtterances.map(\.text), [
            "First utterance completed",
            "Trailing unterminated utterance",
        ])

        let reconstructed = MeetingSessionWriter.reconstruct(from: jsonlURL)
        XCTAssertEqual(reconstructed.map(\.text), [
            "First utterance completed",
            "Trailing unterminated utterance",
        ])
    }

    func testCaptureTimePauseGateDropsPausedBuffersAndRespectsGenerationBoundary() async {
        let amplitudes = RecordedAmplitudesBox()
        let backend = DelayedTestBackend(delay: .milliseconds(20), responses: ["Pre pause", "Post resume"])
        let vad = Self.makeScriptedVAD([:])

        let (stream, continuation) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        let gate = MeetingAudioPauseGate(initiallyPaused: false, continuation: continuation)

        let transcriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en_US"),
            vadAdapter: vad,
            speaker: .you,
            onAudioSamples: { samples, _ in
                amplitudes.append(samples)
            },
            onFinal: { _ in }
        )

        let runner = Task {
            await transcriber.run(eventStream: stream)
        }

        // Pre-pause valid buffer (0.25)
        if case .droppedWhilePaused = gate.yieldBuffer(Self.makePCMBuffer(amplitude: 0.25, count: 4096)) {
            XCTFail("Pre-pause buffer should be accepted")
        }

        // Enter pause and attempt paused captures (0.99)
        gate.setPaused(true)
        let pausedOutcome = gate.yieldBuffer(Self.makePCMBuffer(amplitude: 0.99, count: 4096))
        if case .droppedWhilePaused = pausedOutcome {
            // expected
        } else {
            XCTFail("Paused buffer must be dropped at capture time")
        }

        // Resume and emit post-resume buffer (0.45)
        gate.setPaused(false)
        if case .droppedWhilePaused = gate.yieldBuffer(Self.makePCMBuffer(amplitude: 0.45, count: 4096)) {
            XCTFail("Post-resume buffer should be accepted")
        }

        gate.finish()
        await runner.value

        let seen = amplitudes.firstSamples
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(seen[0], 0.25, accuracy: 0.001)
        XCTAssertEqual(seen[1], 0.45, accuracy: 0.001)
    }

    func testPartialVadBufferAcrossPauseAdvancesMediaSampleClock() async {
        let backend = DelayedTestBackend(delay: .milliseconds(5), responses: ["After pause"])
        // Post-pause resets chunk index to 0 in our scripted VAD.
        let vad = Self.makeScriptedVAD([
            0: .speechStart,
            3: .speechEnd,
        ])
        let emitted = RecordedSegmentsBox()

        let (stream, continuation) = AsyncStream<MeetingAudioStreamEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        let gate = MeetingAudioPauseGate(initiallyPaused: false, continuation: continuation)
        let transcriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en_US"),
            vadAdapter: vad,
            speaker: .you,
            onFinal: { segment in
                emitted.append(segment)
            }
        )

        let runner = Task {
            await transcriber.run(eventStream: stream)
        }

        // Non-multiple of 4096 (2000 samples = 0.125s) before pause
        _ = gate.yieldBuffer(Self.makePCMBuffer(amplitude: 0.05, count: 2000))
        gate.setPaused(true)
        gate.setPaused(false)

        // Post-resume full chunks (4 chunks * 4096 samples)
        for _ in 0..<4 {
            _ = gate.yieldBuffer(Self.makePCMBuffer(amplitude: 0.25, count: 4096))
        }
        gate.finish()
        await runner.value

        XCTAssertEqual(emitted.items.count, 1)
        if let segment = emitted.items.first {
            // Segment must start at or after 2000 / 16000 = 0.125s so it matches WAV length.
            XCTAssertEqual(segment.start, 2000.0 / 16000.0, accuracy: 0.001)
        }
    }

    func testRealWavPauseExcludesPauseTimeFromAudioAndMediaCitations() async throws {
        let sessionID = UUID()
        let startUptime: TimeInterval = 1_000
        let recorder = try MeetingAudioRecorder(sessionID: sessionID, startedUptime: startUptime)

        let oneSecondSamples = [Float](repeating: 0.2, count: 16_000)
        recorder.append(oneSecondSamples, channel: .mic, uptime: startUptime)
        recorder.setPaused(true, uptime: startUptime + 1.0)
        recorder.setPaused(false, uptime: startUptime + 61.0) // 60s pause
        recorder.append(oneSecondSamples, channel: .mic, uptime: startUptime + 61.0)

        let mixURL = await recorder.finish()
        let url = try XCTUnwrap(mixURL)
        defer { try? FileManager.default.removeItem(at: url) }

        let audioFile = try AVAudioFile(forReading: url)
        let wavDuration = Double(audioFile.length) / audioFile.processingFormat.sampleRate
        // Saved WAV must only contain the 2 active seconds, NOT 62 seconds!
        XCTAssertEqual(wavDuration, 2.0, accuracy: 0.05)

        let leadingSilence = recorder.leadingSilenceSeconds(for: .mic)
        let postPauseSegmentStart: TimeInterval = 1.0 // second active second
        let mediaOffset = leadingSilence + postPauseSegmentStart
        let wallStart = Date(timeIntervalSince1970: 1_700_000_000)
        let utterance = MeetingUtterance(
            text: "Confirming shipping milestone after the pause",
            speaker: .you,
            timestamp: wallStart.addingTimeInterval(mediaOffset + 60.0),
            mediaOffsetSeconds: mediaOffset
        )

        let session = CompletedMeetingSession(
            id: sessionID,
            startedAt: wallStart,
            endedAt: wallStart.addingTimeInterval(62.0),
            detectedApp: nil,
            suggestedTitle: "Pause Seek Alignment",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [utterance],
            liveNotes: "shipping milestone",
            postMeetingNotes: "",
            recordingURL: url,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: [MeetingBookmark(timestampSeconds: mediaOffset, label: "Milestone")],
            selectedTemplateID: "default",
            pausedDurationSeconds: 60.0
        )

        let markdown = MeetingMarkdownExporter.markdown(for: session)
        XCTAssertTrue(markdown.contains("**You** (0:01) <!-- speaker:you -->"))
        XCTAssertFalse(markdown.contains("(1:01)"))

        let lines = MeetingTranscriptLine.parseLines(from: [utterance], startedAt: wallStart)
        let enhanced = LocalMeetingNoteSynthesizer.synthesize(
            LocalMeetingNoteSynthesizer.Input(
                title: "Pause Seek Alignment",
                startedAt: wallStart,
                durationSeconds: session.durationSeconds,
                humanNotes: "shipping milestone",
                transcriptLines: lines,
                template: MeetingTemplate.builtInTemplates[0]
            )
        )
        XCTAssertTrue(enhanced.markdown.contains("[0:01]"))
        XCTAssertFalse(enhanced.markdown.contains("[1:01]"))
    }

    func testLifecycleBeginEndingSessionRejectsReentrantCalls() {
        var lifecycle = MeetingSessionLifecycle()
        let session = MeetingSessionInfo(
            id: UUID(),
            startedAt: Date(),
            detectedApp: nil,
            suggestedTitle: "Daily",
            captureContext: nil,
            captureMode: .onlineCall,
            transcriptionBackendAtStart: "parakeet",
            jsonlRelativePath: "meetings-active/test.jsonl",
            jsonlURL: URL(fileURLWithPath: "/tmp/test.jsonl")
        )
        lifecycle.markRecordingStarted(session)

        let first = lifecycle.beginEndingSession()
        XCTAssertEqual(first?.id, session.id)
        XCTAssertFalse(lifecycle.isRecording)
        XCTAssertTrue(lifecycle.isFinalizing)
        XCTAssertNotNil(lifecycle.activeSession)

        // Second overlapping endSession call must be rejected cleanly.
        let second = lifecycle.beginEndingSession()
        XCTAssertNil(second)
        XCTAssertTrue(lifecycle.isFinalizing)
        XCTAssertNotNil(lifecycle.activeSession)

        lifecycle.detachFinalizedSession()
        lifecycle.finishFinalizingSession()
        XCTAssertTrue(lifecycle.canStartSession)
    }

    @MainActor
    func testSerializedArchiveMutationsBoundedEnhancedRegenAndChecklistWriteback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let writer = ArchiveWriter(appSupportRoot: root)
        let start = Date(timeIntervalSince1970: 1_700_020_000)
        let id = UUID()
        let utterances = [
            MeetingUtterance(text: "Ship v3 next month", speaker: .you, timestamp: start.addingTimeInterval(5), mediaOffsetSeconds: 5),
        ]
        let session = CompletedMeetingSession(
            id: id,
            startedAt: start,
            endedAt: start.addingTimeInterval(60),
            detectedApp: nil,
            suggestedTitle: "Archive Concurrency",
            captureContext: nil,
            speakerAliases: [:],
            utterances: utterances,
            liveNotes: "Initial note",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let entry = MeetingEntry(
            id: id,
            startedAt: start,
            customTitle: "Archive Concurrency",
            enhancedNotes: "## Old Heading A\n- Initial bullet\n\n## Old Heading B\n- Obsolete detail"
        )
        await writer.writeMeeting(session: session, entry: entry)
        let relPath = try XCTUnwrap(entry.markdownPath)
        let fileURL = root.appendingPathComponent(relPath)

        // Concurrent overlapping notes patch + enhanced regeneration
        async let patchResult = writer.patchMeetingArchive(
            markdownPath: relPath,
            effectiveTitle: "Archive Concurrency Renamed",
            headingTitle: "Archive Concurrency Renamed",
            userNotes: "Updated note after save",
            postMeetingNotes: "Post follow-up",
            oldSpeakerAliases: [:],
            newSpeakerAliases: ["you": "Taylor"]
        )
        async let regen1 = writer.rewriteMeetingSection(
            markdownPath: relPath,
            heading: "Enhanced Notes",
            body: "## Revised Subheading\n- First regeneration\n- [ ] Confirm timeline"
        )

        let didPatch = await patchResult
        let didRegen1 = await regen1
        XCTAssertTrue(didPatch)
        XCTAssertTrue(didRegen1)

        // Toggle action item via production helper and verify archive sync
        let item = MeetingActionItem(text: "Confirm timeline")
        var actionItems = [item]
        var updatedBody: String? = "## Final Decisions\n- Second regeneration\n- [ ] Confirm timeline"
        let inPlace = MeetingTranscriptSupport.applyActionItemToggle(item, items: &actionItems, enhancedNotes: &updatedBody)
        XCTAssertTrue(inPlace)
        XCTAssertTrue(actionItems[0].isCompleted)
        let didRegen2 = await writer.rewriteMeetingSection(
            markdownPath: relPath,
            heading: "Enhanced Notes",
            body: updatedBody ?? ""
        )
        XCTAssertTrue(didRegen2)

        let finalMarkdown = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(finalMarkdown.contains("Archive Concurrency Renamed"))
        XCTAssertTrue(finalMarkdown.contains("Updated note after save"))
        XCTAssertTrue(finalMarkdown.contains("**Taylor** (0:05) <!-- speaker:you -->"))
        XCTAssertTrue(finalMarkdown.contains("### Final Decisions"))
        XCTAssertTrue(finalMarkdown.contains("- [x] Confirm timeline"))
        XCTAssertFalse(finalMarkdown.contains("Old Heading A"))
        XCTAssertFalse(finalMarkdown.contains("Old Heading B"))
        XCTAssertFalse(finalMarkdown.contains("Revised Subheading"))
        XCTAssertFalse(finalMarkdown.contains("First regeneration"))

        // Also verify legacy unmarked files with internal ## headings replace cleanly
        let legacyUnmarked = """
        ---
        type: meeting
        ---

        # Legacy

        ## Enhanced Notes

        ## Legacy Subsection One
        - Stale 1

        ## Legacy Subsection Two
        - Stale 2

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hi
        """
        let replacedLegacy = ArchiveWriter.updatedMeetingSection(
            markdown: legacyUnmarked,
            heading: "Enhanced Notes",
            body: "## Clean New Section\n- Replaced"
        )
        XCTAssertFalse(replacedLegacy.contains("Legacy Subsection One"))
        XCTAssertFalse(replacedLegacy.contains("Legacy Subsection Two"))
        XCTAssertTrue(replacedLegacy.contains("### Clean New Section"))
        XCTAssertTrue(replacedLegacy.contains("## Transcript"))
    }

    @MainActor
    func testLiveBookmarksPersistSyncBeforeCrashRecovery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = DataStore(storeURLOverride: root.appendingPathComponent("Bookmarks.store"))
        await store.setup()
        XCTAssertTrue(store.isReady)

        let entryID = UUID()
        let active = MeetingEntry(
            id: entryID,
            startedAt: Date(),
            activeJSONLPath: "meetings-active/\(entryID.uuidString).jsonl"
        )
        let saved = await store.save(active)
        XCTAssertTrue(saved)

        let notepad = MeetingNotepad()
        let autosaver = MeetingNoteAutosaver(dataStore: store)
        autosaver.configure(sessionID: entryID, notepad: notepad)

        let bookmark = MeetingBookmark(timestampSeconds: 42, label: "Pricing hinge")
        notepad.bookmarks.append(bookmark)
        autosaver.persistSync(sessionID: entryID, snapshot: notepad.snapshot)

        let fetched = await store.fetchInBackground(FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == entryID }))
        XCTAssertEqual(fetched.first?.bookmarks.map(\.label), ["Pricing hinge"])
        XCTAssertEqual(fetched.first?.bookmarks.first?.timestampSeconds, 42)
    }

    func testGenerationGuardedExternalModelRegistrationRejectsStaleDelivery() async {
        let slot = MeetingSharedResourceSlot<String> { "disk" }
        await slot.registerExternalValue(nil, generation: 2)
        // Stale delayed registration from generation 1 must not resurrect unloaded weights.
        await slot.registerExternalValue("stale-v1", generation: 1)
        let afterStale = await slot.hasCachedValue
        XCTAssertFalse(afterStale)

        // Newer generation 3 succeeds cleanly.
        await slot.registerExternalValue("fresh-v3", generation: 3)
        let afterFresh = await slot.hasCachedValue
        XCTAssertTrue(afterFresh)
    }

    @MainActor
    func testCompletedAndZeroWordArchivedMeetingsAreNeverReopenedAsPrep() {
        let completedPrepID = UUID()
        let zeroWordArchivedID = UUID()

        let completedPrep = MeetingEntry(
            id: completedPrepID,
            startedAt: Date(),
            customTitle: "Completed Prep-Backed Call",
            durationSeconds: 120,
            wordCount: 85,
            markdownPath: "archive/call.md",
            audioPath: "archive/call.wav",
            userNotes: "- prep agenda",
            calendarEventID: "cal-done",
            recordingOriginRaw: MeetingRecordingOrigin.manual.rawValue
        )
        // Simulate even a stale zero-word recording that has archive paths on disk
        let zeroWordWithArtifacts = MeetingEntry(
            id: zeroWordArchivedID,
            startedAt: Date(),
            customTitle: "Silent Call",
            durationSeconds: 30,
            wordCount: 0,
            markdownPath: "archive/silent.md",
            audioPath: "archive/silent.wav",
            calendarEventID: "cal-silent",
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
        )

        XCTAssertFalse(completedPrep.isPrepEligible)
        XCTAssertFalse(zeroWordWithArtifacts.isPrepEligible)

        XCTAssertNil(AppState.matchingPrepEntry(
            in: [completedPrep, zeroWordWithArtifacts],
            calendarEventID: "cal-done",
            explicitEntryID: completedPrepID
        ))
        XCTAssertNil(AppState.matchingPrepEntry(
            in: [completedPrep, zeroWordWithArtifacts],
            calendarEventID: "cal-silent",
            explicitEntryID: zeroWordArchivedID
        ))
    }

    @MainActor
    func testAdversarialYAMLFrontmatterEscapingAndTranscriptSeekTargetResolution() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let ctx = MeetingCaptureContext(
            calendarEventID: "evt: \"99\"",
            scheduledStartAt: nil,
            scheduledEndAt: nil,
            organizerName: "Ada: \"Lead\"",
            attendeeNames: ["Bob\\Ops", "Eve \"QA\"\nLine2", "- dash"],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: nil,
            title: "Plan \"Q4\"\n# injected: true",
            recordingOrigin: .automatic
        )
        let utterances = [
            MeetingUtterance(text: "Hello", speaker: .you, timestamp: start, mediaOffsetSeconds: 0),
        ]
        let session = CompletedMeetingSession(
            id: UUID(),
            startedAt: start,
            endedAt: start.addingTimeInterval(60),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom: Pro"),
            suggestedTitle: "- Leading \"Title\" \\ \nSecondLine",
            captureContext: ctx,
            speakerAliases: ["you": "Dr. \"X\" \\ Y\nZ"],
            utterances: utterances,
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )

        let md = MeetingMarkdownExporter.markdown(for: session)
        let parts = md.components(separatedBy: "\n---\n")
        XCTAssertGreaterThanOrEqual(parts.count, 2)
        let frontmatterBlock = parts[0]
        XCTAssertFalse(frontmatterBlock.contains("# injected: true\n"))
        XCTAssertTrue(frontmatterBlock.contains("\\\\"))
        XCTAssertTrue(frontmatterBlock.contains("\\\""))
        XCTAssertTrue(frontmatterBlock.contains("\\n"))

        XCTAssertFalse(MeetingTranscriptSupport.allowsPublicRecapShare(decision: .blocked(.signInRequired)))
        XCTAssertFalse(MeetingTranscriptSupport.allowsPublicRecapShare(decision: .blocked(.dailyLimitReached(limit: 1))))
        XCTAssertFalse(MeetingTranscriptSupport.allowsPublicRecapShare(decision: .freeUseAvailable(remaining: 2)))
        XCTAssertTrue(MeetingTranscriptSupport.allowsPublicRecapShare(decision: .unlimited))

        let lines = [
            MeetingTranscriptSupport.UtteranceLine(id: 0, speakerKey: "you", fallbackSpeakerLabel: "You", timestamp: "0:05", offsetSeconds: 5, text: "Intro"),
            MeetingTranscriptSupport.UtteranceLine(id: 1, speakerKey: "them", fallbackSpeakerLabel: "Alex", timestamp: "1:05", offsetSeconds: 65, text: "Pricing"),
            MeetingTranscriptSupport.UtteranceLine(id: 2, speakerKey: "you", fallbackSpeakerLabel: "You", timestamp: "2:10", offsetSeconds: 130, text: "Wrap"),
        ]
        XCTAssertEqual(MeetingTranscriptSupport.resolveTargetLineID(for: 65, in: lines), 1)
        XCTAssertEqual(MeetingTranscriptSupport.resolveTargetLineID(for: 200, in: lines), 2)
    }

    func testCleanupAndSpeakerRelabelerPreserveMediaOffsetSeconds() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let original = MeetingUtterance(
            text: "um confirm budget next week",
            speaker: .them,
            timestamp: start.addingTimeInterval(120),
            mediaOffsetSeconds: 15.0
        )

        let cleaned = try XCTUnwrap(AppState.finalizeCleanedUtterance(original, cleanedText: "Confirm budget next week"))
        XCTAssertEqual(cleaned.mediaOffsetSeconds, 15.0)
        XCTAssertEqual(cleaned.timestamp, start.addingTimeInterval(120))
        XCTAssertNil(AppState.finalizeCleanedUtterance(original, cleanedText: "   \n "))

        let span = MeetingUtteranceSpan(
            channel: .system,
            text: "Confirm budget next week",
            timestamp: start.addingTimeInterval(120),
            start: 15.0,
            end: 18.0
        )
        let relabeled = MeetingSpeakerRelabeler.relabel(
            utterances: [cleaned],
            spans: [span],
            channel: .system,
            keepsYou: false
        ) { _, _ in 2 }

        XCTAssertEqual(relabeled.count, 1)
        XCTAssertEqual(relabeled[0].speaker, .participant(id: "SPEAKER_0"))
        XCTAssertEqual(relabeled[0].mediaOffsetSeconds, 15.0)
        XCTAssertEqual(relabeled[0].timestamp, start.addingTimeInterval(120))
    }

    func testStaggeredChannelsPauseGenerationAndCaptureUptime() async {
        let sessionStartUptime: TimeInterval = 100.0
        let wallStart = Date(timeIntervalSince1970: 1_700_000_000)
        let tracker = MeetingChannelTimelineTracker(startedUptime: sessionStartUptime)

        let micBackend = DelayedTestBackend(delay: .milliseconds(5), responses: ["Pre pause flushed at pause"])
        let micVad = Self.makeScriptedVAD([0: .speechStart])
        let micSegments = RecordedSegmentsBox()
        let (micStream, micCont) = AsyncStream<MeetingAudioStreamEvent>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let micGate = MeetingAudioPauseGate(initiallyPaused: false, initialGeneration: 0, continuation: micCont)
        let micTranscriber = MeetingStreamingTranscriber(
            backend: micBackend,
            locale: Locale(identifier: "en_US"),
            vadAdapter: micVad,
            speaker: .you,
            initialPauseGeneration: 0,
            onAudioSamples: { _, uptime in
                tracker.recordFirstAudioIfNeeded(channel: .mic, captureUptime: uptime)
            },
            onFinal: { segment in
                micSegments.append(segment)
            }
        )
        let micTask = Task { await micTranscriber.run(eventStream: micStream) }

        // Pre-pause mic speech (t = 100s..104s, 3 chunks * 4096 samples) then paused at t = 105s (gen 1)
        for idx in 0..<3 {
            _ = micGate.yieldBuffer(
                Self.makePCMBuffer(amplitude: 0.3, count: 4096),
                captureUptime: sessionStartUptime + TimeInterval(idx) * 0.256
            )
        }
        let pauseGen = tracker.setPaused(true, uptime: 105.0)
        XCTAssertEqual(pauseGen, 1)
        micGate.setPaused(true, generation: pauseGen)

        // Resume after a 60s pause at t = 165s; system channel begins delivering at t = 170s (5s after resume -> 10s active silence).
        let resumeGen = tracker.setPaused(false, uptime: 165.0)
        XCTAssertEqual(resumeGen, 1)
        micGate.setPaused(false, generation: resumeGen)
        micGate.finish()
        await micTask.value

        XCTAssertEqual(micSegments.items.count, 1)
        if let prePauseMic = micSegments.items.first {
            XCTAssertEqual(prePauseMic.pauseGeneration, 0)
            let preMediaOffset = tracker.leadingSilenceSeconds(for: .mic) + prePauseMic.start
            let prePauseAdjust = tracker.wallClockPauseOffset(forPauseGeneration: prePauseMic.pauseGeneration)
            XCTAssertEqual(preMediaOffset, 0.0, accuracy: 0.001)
            XCTAssertEqual(prePauseAdjust, 0.0, accuracy: 0.001)
        }

        let sysBackend = DelayedTestBackend(delay: .milliseconds(5), responses: ["Late remote speaker post pause"])
        let sysVad = Self.makeScriptedVAD([0: .speechStart, 3: .speechEnd])
        let sysSegments = RecordedSegmentsBox()
        let (sysStream, sysCont) = AsyncStream<MeetingAudioStreamEvent>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let sysGate = MeetingAudioPauseGate(initiallyPaused: false, initialGeneration: resumeGen, continuation: sysCont)
        let sysTranscriber = MeetingStreamingTranscriber(
            backend: sysBackend,
            locale: Locale(identifier: "en_US"),
            vadAdapter: sysVad,
            speaker: .them,
            initialPauseGeneration: resumeGen,
            onAudioSamples: { _, uptime in
                tracker.recordFirstAudioIfNeeded(channel: .system, captureUptime: uptime)
            },
            onFinal: { segment in
                sysSegments.append(segment)
            }
        )
        let sysTask = Task { await sysTranscriber.run(eventStream: sysStream) }
        for idx in 0..<4 {
            _ = sysGate.yieldBuffer(
                Self.makePCMBuffer(amplitude: 0.4, count: 4096),
                captureUptime: 170.0 + TimeInterval(idx) * 0.256
            )
        }
        sysGate.finish()
        await sysTask.value

        XCTAssertEqual(sysSegments.items.count, 1)
        if let postPauseSys = sysSegments.items.first {
            XCTAssertEqual(postPauseSys.pauseGeneration, 1)
            let sysLeadingSilence = tracker.leadingSilenceSeconds(for: .system)
            XCTAssertEqual(sysLeadingSilence, 10.0, accuracy: 0.001)
            let mediaOffset = sysLeadingSilence + postPauseSys.start
            let pauseAdjust = tracker.wallClockPauseOffset(forPauseGeneration: postPauseSys.pauseGeneration)
            XCTAssertEqual(mediaOffset, 10.0, accuracy: 0.001)
            XCTAssertEqual(pauseAdjust, 60.0, accuracy: 0.001)
            let wallTimestamp = wallStart.addingTimeInterval(mediaOffset + pauseAdjust)
            XCTAssertEqual(wallTimestamp.timeIntervalSince(wallStart), 70.0, accuracy: 0.001)
        }
    }

    func testActionItemToggleMatchesExactLineAndPreservesMetadata() {
        let longerItem = MeetingActionItem(text: "Send report to Finance", owner: "Bob", dueDate: "Monday")
        let shorterItem = MeetingActionItem(text: "Send report", owner: "Maya", dueDate: "Friday")
        var items = [longerItem, shorterItem]
        var enhanced: String? = """
        ### Action Items
        - [ ] Send report to Finance *(Bob · Monday)* [0:45]
        - [ ] Send report *(Maya · Friday)* [1:10]
        """

        let toggledFirst = MeetingTranscriptSupport.applyActionItemToggle(shorterItem, items: &items, enhancedNotes: &enhanced)
        XCTAssertTrue(toggledFirst)
        XCTAssertFalse(items[0].isCompleted)
        XCTAssertTrue(items[1].isCompleted)
        XCTAssertTrue(enhanced?.contains("- [ ] Send report to Finance *(Bob · Monday)* [0:45]") == true)
        XCTAssertTrue(enhanced?.contains("- [x] Send report *(Maya · Friday)* [1:10]") == true)

        let toggledBack = MeetingTranscriptSupport.applyActionItemToggle(items[1], items: &items, enhancedNotes: &enhanced)
        XCTAssertTrue(toggledBack)
        XCTAssertFalse(items[1].isCompleted)
        XCTAssertTrue(enhanced?.contains("- [ ] Send report *(Maya · Friday)* [1:10]") == true)
    }

    func testLegacyUnmarkedEnhancedNotesWithSynthesizerSubheadingsReplacesCleanly() {
        let legacyWithSynthesizerSections = """
        ---
        type: meeting
        ---

        # Weekly Sync

        ## Enhanced Notes

        ## Overview
        Old overview copy.

        ## Action Items
        - [ ] Old extracted task

        ## Bookmarked Moments
        - **Old Moment** [0:15] — Stale quote

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Let's begin.
        """

        let updatedLegacy = ArchiveWriter.updatedMeetingSection(
            markdown: legacyWithSynthesizerSections,
            heading: "Enhanced Notes",
            body: "## Overview\nFresh overview copy.\n\n## Action Items\n- [ ] New task\n\n## Bookmarked Moments\n- **New Moment** [0:20]"
        )
        XCTAssertFalse(updatedLegacy.contains("Old overview copy."))
        XCTAssertFalse(updatedLegacy.contains("Old extracted task"))
        XCTAssertFalse(updatedLegacy.contains("Old Moment"))
        XCTAssertTrue(updatedLegacy.contains("### Overview\nFresh overview copy."))
        XCTAssertTrue(updatedLegacy.contains("### New Moment") == false)
        XCTAssertTrue(updatedLegacy.contains("- **New Moment** [0:20]"))
        XCTAssertTrue(updatedLegacy.contains(MeetingMarkdownExporter.enhancedNotesStartMarker))
        XCTAssertTrue(updatedLegacy.contains(MeetingMarkdownExporter.enhancedNotesEndMarker))
        XCTAssertTrue(updatedLegacy.contains("\n## Transcript\n"))

        // Marked archives must keep separate top-level ## Action Items outside the marker intact.
        let updatedAgain = ArchiveWriter.updatedMeetingSection(
            markdown: updatedLegacy + "\n## Action Items\n- [x] Separate checklist section\n",
            heading: "Enhanced Notes",
            body: "## Overview\nSecond regen"
        )
        XCTAssertTrue(updatedAgain.contains("### Overview\nSecond regen"))
        XCTAssertTrue(updatedAgain.contains("## Action Items\n- [x] Separate checklist section"))
        XCTAssertFalse(updatedAgain.contains("Fresh overview copy."))
    }

    @MainActor
    func testYAMLQuotingCoversNumbersDatesControlCharsAndDictationFrontmatter() async throws {
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("Zoom"), "Zoom")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("evt_42"), "evt_42")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("123"), "\"123\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("0042"), "\"0042\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("-5"), "\"-5\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("3.14"), "\"3.14\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("0x10"), "\"0x10\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("2025-01-01"), "\"2025-01-01\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("true"), "\"true\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("null"), "\"null\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("Hello\u{0085}World"), "\"Hello\\u0085World\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("Line\u{2028}Sep"), "\"Line\\u2028Sep\"")
        XCTAssertEqual(MeetingMarkdownExporter.yamlScalar("Para\u{2029}Sep"), "\"Para\\u2029Sep\"")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let entry = DictationEntry(
            id: UUID(),
            text: "Test note",
            appName: "2025-01-01",
            bundleId: "com.example.app",
            windowTitle: "Spec\n# injected: true\u{2028}end",
            wordCount: 2,
            duration: 1.5,
            mode: .dictation,
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let writeResult = await ArchiveWriter(appSupportRoot: root).writeDictation(
            entry: entry,
            rawTranscript: nil,
            deliveredText: "Test note",
            recordingURL: nil
        )
        XCTAssertTrue(writeResult.didWriteMarkdown)
        let mdFiles = try XCTUnwrap(
            FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "md" && !$0.lastPathComponent.hasPrefix("_") }
        )
        let mdURL = try XCTUnwrap(mdFiles.first)
        let md = try String(contentsOf: mdURL, encoding: .utf8)
        XCTAssertTrue(md.contains("app: \"2025-01-01\""))
        XCTAssertTrue(md.contains("window_title: \"Spec\\n# injected: true\\u2028end\""))
        XCTAssertTrue(md.contains("word_count: 2"))
        XCTAssertTrue(md.contains("duration_seconds: 1.5"))
    }

    func testDelayedFirstBufferIgnoresPausesCompletedAfterCaptureUptime() async throws {
        let startUptime: TimeInterval = 100.0
        let captureTimeAtFiveSeconds: TimeInterval = 105.0

        // Tracker independent of WAV recording: buffer captured at t=5s, paused [106s, 116s], ingested at t=117s.
        let tracker = MeetingChannelTimelineTracker(startedUptime: startUptime)
        tracker.setPaused(true, uptime: 106.0)
        tracker.setPaused(false, uptime: 116.0)
        tracker.recordFirstAudioIfNeeded(channel: .system, captureUptime: captureTimeAtFiveSeconds)
        XCTAssertEqual(tracker.leadingSilenceSeconds(for: .system), 5.0, accuracy: 0.001)

        // WAV recorder: same timeline -> 5s leading silence + 1s audio = 6s total WAV, NOT 1s.
        let sessionID = UUID()
        let recorder = try MeetingAudioRecorder(sessionID: sessionID, startedUptime: startUptime)
        recorder.setPaused(true, uptime: 106.0)
        recorder.setPaused(false, uptime: 116.0)
        recorder.append([Float](repeating: 0.25, count: 16_000), channel: .system, uptime: captureTimeAtFiveSeconds)

        let mixURL = await recorder.finish()
        let url = try XCTUnwrap(mixURL)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertEqual(recorder.leadingSilenceSeconds(for: .system), 5.0, accuracy: 0.001)
        let audioFile = try AVAudioFile(forReading: url)
        let wavDuration = Double(audioFile.length) / audioFile.processingFormat.sampleRate
        XCTAssertEqual(wavDuration, 6.0, accuracy: 0.05)
    }

    @MainActor
    func testActionItemCompletionMergePreservesUserTogglesAcrossEnhancement() {
        let idMatchItem = MeetingActionItem(id: UUID(), text: "Prepare deck", isCompleted: true)
        let textMatchUserChecked = MeetingActionItem(text: "Send budget", owner: "Maya", dueDate: "Friday", isCompleted: true)
        let userLeftUnchecked = MeetingActionItem(text: "Legal review", owner: "Sam", dueDate: "Tuesday", isCompleted: false)
        let incomingReplaced = [
            MeetingActionItem(id: idMatchItem.id, text: "Prepare deck", isCompleted: false),
            MeetingActionItem(text: "Send budget", owner: "Maya", dueDate: "Friday", isCompleted: false),
            MeetingActionItem(id: userLeftUnchecked.id, text: "Legal review", owner: "Sam", dueDate: "Tuesday", isCompleted: true),
            MeetingActionItem(text: "Book room", isCompleted: false),
        ]
        let enhanced = """
        ### Action Items
        - [ ] Prepare deck
        - [ ] Send budget *(Maya · Friday)* [1:10]
        - [x] Legal review *(Sam · Tuesday)* [2:05]
        - [ ] Book room
        """

        let merged = AppState.mergeActionItemsPreservingCompletion(
            existing: [idMatchItem, textMatchUserChecked, userLeftUnchecked],
            incoming: incomingReplaced,
            enhancedNotes: enhanced
        )
        XCTAssertEqual(merged.items?.map(\.isCompleted), [true, true, false, false])
        XCTAssertTrue(merged.enhancedNotes.contains("- [x] Prepare deck"))
        XCTAssertTrue(merged.enhancedNotes.contains("- [x] Send budget *(Maya · Friday)* [1:10]"))
        XCTAssertTrue(merged.enhancedNotes.contains("- [ ] Legal review *(Sam · Tuesday)* [2:05]"))
        XCTAssertTrue(merged.enhancedNotes.contains("- [ ] Book room"))
    }

    func testLegacyUnmarkedStandaloneSectionsPreservedWhenRegeneratedBodyOmitsThem() {
        let legacyWithStandaloneSections = """
        ---
        type: meeting
        ---

        # Sync With Customer

        ## Enhanced Notes

        ## Overview
        Old prose summary.

        ## Bookmarked Moments

        - [0:12] **Pricing hinge**

        ## Action Items

        - [ ] Send follow-up contract

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hi there.
        """

        let rewritten = ArchiveWriter.updatedMeetingSection(
            markdown: legacyWithStandaloneSections,
            heading: "Enhanced Notes",
            body: "## Overview\nUpdated prose summary only."
        )
        XCTAssertFalse(rewritten.contains("Old prose summary."))
        XCTAssertTrue(rewritten.contains("### Overview\nUpdated prose summary only."))
        XCTAssertTrue(rewritten.contains("## Bookmarked Moments\n\n- [0:12] **Pricing hinge**"))
        XCTAssertTrue(rewritten.contains("## Action Items\n\n- [ ] Send follow-up contract"))
        XCTAssertTrue(rewritten.contains("\n## Transcript\n"))
    }

    func testCompletedChecklistNotDuplicatedAndExactTranscriptCitationPreferred() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let session = CompletedMeetingSession(
            id: UUID(),
            startedAt: start,
            endedAt: start.addingTimeInterval(120),
            detectedApp: nil,
            suggestedTitle: "Checklist Export",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(text: "Done item confirmed", speaker: .you, timestamp: start, mediaOffsetSeconds: 0),
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let completedItem = MeetingActionItem(text: "Ship build", isCompleted: true)
        let md = MeetingMarkdownExporter.markdown(
            for: session,
            enhancedNotes: "### Action Items\n- [x] Ship build",
            actionItems: [completedItem]
        )
        XCTAssertTrue(md.contains("- [x] Ship build"))
        XCTAssertFalse(md.contains("\n## Action Items\n"))

        let lines = [
            MeetingTranscriptSupport.UtteranceLine(id: 0, speakerKey: "you", fallbackSpeakerLabel: "You", timestamp: "0:10", offsetSeconds: 10, text: "First line"),
            MeetingTranscriptSupport.UtteranceLine(id: 1, speakerKey: "them", fallbackSpeakerLabel: "Alex", timestamp: "0:11", offsetSeconds: 11, text: "Immediate reply"),
            MeetingTranscriptSupport.UtteranceLine(id: 2, speakerKey: "you", fallbackSpeakerLabel: "You", timestamp: "0:25", offsetSeconds: 25, text: "Later"),
        ]
        XCTAssertEqual(MeetingTranscriptSupport.resolveTargetLineID(for: 10, in: lines), 0)
        XCTAssertEqual(MeetingTranscriptSupport.resolveTargetLineID(for: 14, in: lines), 1)
    }

    func testLegacyArchiveReconcilesActionItemsAndBookmarksIndependently() {
        let unmarkedActionThenBookmark = """
        ---
        type: meeting
        ---

        # Customer Sync

        ## Enhanced Notes

        ## Overview
        Old prose

        ## Action Items

        - [ ] Standalone task

        ## Bookmarked Moments

        - [0:10] **Old bookmark**

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hello
        """

        let updatedWithBookmarksOnly = ArchiveWriter.updatedMeetingSection(
            markdown: unmarkedActionThenBookmark,
            heading: "Enhanced Notes",
            body: "## Overview\nNew prose\n\n## Bookmarked Moments\n- **New bookmark** [0:10]"
        )
        XCTAssertFalse(updatedWithBookmarksOnly.contains("Old prose"))
        XCTAssertFalse(updatedWithBookmarksOnly.contains("Old bookmark"))
        XCTAssertTrue(updatedWithBookmarksOnly.contains("### Bookmarked Moments\n- **New bookmark** [0:10]"))
        XCTAssertTrue(updatedWithBookmarksOnly.contains("## Action Items\n\n- [ ] Standalone task"))
        XCTAssertEqual(updatedWithBookmarksOnly.components(separatedBy: "Bookmarked Moments").count - 1, 1)
        XCTAssertTrue(updatedWithBookmarksOnly.contains("\n## Transcript\n"))

        let unmarkedBookmarkThenAction = """
        ---
        type: meeting
        ---

        # Customer Sync

        ## Enhanced Notes

        ## Overview
        Old prose

        ## Bookmarked Moments

        - [0:10] **Kept standalone bookmark**

        ## Action Items

        - [ ] Old standalone task

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hello
        """

        let updatedWithActionItemsOnly = ArchiveWriter.updatedMeetingSection(
            markdown: unmarkedBookmarkThenAction,
            heading: "Enhanced Notes",
            body: "## Overview\nUpdated prose\n\n## Action Items\n- [ ] New inline task"
        )
        XCTAssertFalse(updatedWithActionItemsOnly.contains("Old standalone task"))
        XCTAssertTrue(updatedWithActionItemsOnly.contains("- [ ] New inline task"))
        XCTAssertTrue(updatedWithActionItemsOnly.contains("## Bookmarked Moments\n\n- [0:10] **Kept standalone bookmark**"))
        XCTAssertEqual(updatedWithActionItemsOnly.components(separatedBy: "Action Items").count - 1, 1)
        XCTAssertTrue(updatedWithActionItemsOnly.contains("\n## Transcript\n"))
    }

    func testRichExportDoesNotDuplicateCompletedActionItemsOrNormalizedBookmarks() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = MeetingRichExportBuilder.Payload(
            title: "Launch Readiness",
            startedAt: start,
            durationSeconds: 300,
            attendees: ["Ada"],
            organizerName: "Ada",
            enhancedNotes: """
            ### Action Items
            - [x] Ship release candidate

            ### Bookmarked Moments
            - **Go decision** [1:20]
            """,
            humanNotes: nil,
            postMeetingNotes: nil,
            actionItems: [MeetingActionItem(text: "Ship release candidate", isCompleted: true)],
            bookmarks: [MeetingBookmark(timestampSeconds: 80, label: "Go decision")],
            transcript: nil,
            speakerAliases: [:]
        )

        let clean = MeetingRichExportBuilder.cleanNotesMarkdown(payload)
        XCTAssertFalse(clean.contains("\n## Action Items\n"))
        XCTAssertFalse(clean.contains("\n## Key Moments\n"))
        XCTAssertEqual(clean.components(separatedBy: "Ship release candidate").count - 1, 1)
        XCTAssertEqual(clean.components(separatedBy: "Go decision").count - 1, 1)

        let slack = MeetingRichExportBuilder.slackFormatted(payload)
        XCTAssertEqual(slack.components(separatedBy: "Ship release candidate").count - 1, 1)

        let plain = MeetingRichExportBuilder.plainText(payload)
        XCTAssertEqual(plain.components(separatedBy: "Ship release candidate").count - 1, 1)
    }

    func testFirstTimeEnhancedNotesInsertionReconcilesStandaloneBookmarksAndActionItems() {
        let initialWithoutEnhanced = """
        ---
        type: meeting
        ---

        # Sync

        ## Action Items

        - [ ] Send summary *(Ada · Monday)*

        ## Bookmarked Moments

        - [0:42] **Pricing hinge**

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hi
        """

        // 1. First-time Enhanced Notes containing BOTH inline bookmarks and checklist removes both standalone sections.
        let bothReconciled = ArchiveWriter.updatedMeetingSection(
            markdown: initialWithoutEnhanced,
            heading: "Enhanced Notes",
            body: "## Action Items\n- [ ] Send summary\n\n## Bookmarked Moments\n- **Pricing hinge** [0:42]"
        )
        XCTAssertEqual(bothReconciled.components(separatedBy: "Bookmarked Moments").count - 1, 1)
        XCTAssertEqual(bothReconciled.components(separatedBy: "Action Items").count - 1, 1)
        XCTAssertTrue(bothReconciled.contains("\n## Transcript\n"))

        // 2. First-time Enhanced Notes containing ONLY bookmarks preserves standalone Action Items while deduplicating bookmarks.
        let bookmarksOnlyReconciled = ArchiveWriter.updatedMeetingSection(
            markdown: initialWithoutEnhanced,
            heading: "Enhanced Notes",
            body: "## Overview\nProse\n\n## Bookmarked Moments\n- **Pricing hinge** [0:42]"
        )
        XCTAssertEqual(bookmarksOnlyReconciled.components(separatedBy: "Bookmarked Moments").count - 1, 1)
        XCTAssertTrue(bookmarksOnlyReconciled.contains("## Action Items\n\n- [ ] Send summary *(Ada · Monday)*"))
        XCTAssertTrue(bookmarksOnlyReconciled.contains("\n## Transcript\n"))
    }

    func testTemplateSwitchOmittingChecklistPreservesStandaloneActionItemsInArchive() {
        let initialWithInlineChecklist = """
        ---
        type: meeting
        ---

        # Roadmap Sync

        ## Enhanced Notes

        \(MeetingMarkdownExporter.enhancedNotesStartMarker)
        ### Action Items
        - [x] Ship release *(Maya · Friday)* [1:10]
        \(MeetingMarkdownExporter.enhancedNotesEndMarker)

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Let's ship it.
        """

        let storedItems = [
            MeetingActionItem(text: "Ship release", owner: "Maya", dueDate: "Friday", isCompleted: true),
        ]
        let switchedToProseOnly = ArchiveWriter.updatedMeetingSection(
            markdown: initialWithInlineChecklist,
            heading: "Enhanced Notes",
            body: "## Overview\nAgreed to ship release on Friday.",
            standaloneActionItems: storedItems
        )
        XCTAssertFalse(switchedToProseOnly.contains("### Action Items"))
        XCTAssertTrue(switchedToProseOnly.contains("### Overview\nAgreed to ship release on Friday."))
        XCTAssertTrue(switchedToProseOnly.contains("## Action Items\n\n- [x] Ship release *(Maya · Friday)*"))
        XCTAssertTrue(switchedToProseOnly.contains("\n## Transcript\n"))
    }

    @MainActor
    func testEnhancedNotesChecklistLookupPrefersExactMatchOverShorterPrefix() {
        let shorter = MeetingActionItem(text: "Send budget", owner: "Bob")
        let longer = MeetingActionItem(text: "Send budget forecast", owner: "Maya")
        let stored = [shorter, longer]

        let resolvedLonger = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "Send budget forecast *(Maya)* [1:10]",
            fallbackCompleted: false,
            in: stored
        )
        XCTAssertEqual(resolvedLonger.id, longer.id)
        XCTAssertEqual(resolvedLonger.text, "Send budget forecast")

        let resolvedShorter = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "**Send budget** *(Bob)* [0:45]",
            fallbackCompleted: false,
            in: stored
        )
        XCTAssertEqual(resolvedShorter.id, shorter.id)
        XCTAssertEqual(resolvedShorter.text, "Send budget")

        // Ambiguous substring matching multiple items must not silently pick the first item.
        let ambiguous = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "budget",
            fallbackCompleted: false,
            in: stored
        )
        XCTAssertNotEqual(ambiguous.id, shorter.id)
        XCTAssertNotEqual(ambiguous.id, longer.id)
        XCTAssertEqual(ambiguous.text, "budget")

        // Toggling the emphasized row via the resolved stored item must update the bold line in place.
        var itemsCopy = stored
        var enhancedMd: String? = """
        ### Action Items
        - [ ] **Send budget** *(Bob)* [0:45]
        - [ ] Send budget forecast *(Maya)* [1:10]
        """
        let didUpdateInline = MeetingTranscriptSupport.applyActionItemToggle(resolvedShorter, items: &itemsCopy, enhancedNotes: &enhancedMd)
        XCTAssertTrue(didUpdateInline)
        XCTAssertTrue(itemsCopy[0].isCompleted)
        XCTAssertFalse(itemsCopy[1].isCompleted)
        XCTAssertTrue(enhancedMd?.contains("- [x] **Send budget** *(Bob)* [0:45]") == true)
        XCTAssertTrue(enhancedMd?.contains("- [ ] Send budget forecast *(Maya)* [1:10]") == true)

        // Nested parenthesized owner metadata (e.g. "Maya (Finance)") must also clean, resolve, and toggle both states.
        XCTAssertEqual(
            MeetingTranscriptSupport.cleanedChecklistItemText("Send (Q4) budget *(Maya (Finance) · Friday (EOD))* [0:45]"),
            "Send (Q4) budget"
        )
        let nestedOwnerLineBody = "**Send budget** *(Maya (Finance))* [0:45]"
        let nestedStoredItem = MeetingActionItem(text: "Send budget", owner: "Maya (Finance)", isCompleted: false)
        let resolvedNested = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: nestedOwnerLineBody,
            fallbackCompleted: false,
            in: [nestedStoredItem]
        )
        XCTAssertEqual(resolvedNested.id, nestedStoredItem.id)
        var nestedItems = [nestedStoredItem]
        var nestedEnhancedMd: String? = """
        ### Action Items
        - [ ] **Send budget** *(Maya (Finance))* [0:45]
        """
        let didToggleNested = MeetingTranscriptSupport.applyActionItemToggle(resolvedNested, items: &nestedItems, enhancedNotes: &nestedEnhancedMd)
        XCTAssertTrue(didToggleNested)
        XCTAssertTrue(nestedItems[0].isCompleted)
        XCTAssertTrue(nestedEnhancedMd?.contains("- [x] **Send budget** *(Maya (Finance))* [0:45]") == true)

        // Two items with the same task title but distinct owners must disambiguate both stored lookup and Markdown line toggle.
        let bobBudget = MeetingActionItem(text: "Send budget", owner: "Bob", isCompleted: false, sourceTimestamp: 45)
        let mayaBudget = MeetingActionItem(text: "Send budget", owner: "Maya (Finance)", isCompleted: false, sourceTimestamp: 80)
        var duplicateOwnerItems = [bobBudget, mayaBudget]
        var duplicateOwnerEnhanced: String? = """
        ### Action Items
        - [ ] **Send budget** *(Bob)* [0:45]
        - [ ] **Send budget** *(Maya (Finance))* [1:20]
        """
        let resolvedSecondRow = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "**Send budget** *(Maya (Finance))* [1:20]",
            fallbackCompleted: false,
            in: duplicateOwnerItems
        )
        XCTAssertEqual(resolvedSecondRow.id, mayaBudget.id)
        let didToggleSecondOwner = MeetingTranscriptSupport.applyActionItemToggle(
            resolvedSecondRow,
            items: &duplicateOwnerItems,
            enhancedNotes: &duplicateOwnerEnhanced
        )
        XCTAssertTrue(didToggleSecondOwner)
        XCTAssertFalse(duplicateOwnerItems[0].isCompleted)
        XCTAssertTrue(duplicateOwnerItems[1].isCompleted)
        XCTAssertTrue(duplicateOwnerEnhanced?.contains("- [ ] **Send budget** *(Bob)* [0:45]") == true)
        XCTAssertTrue(duplicateOwnerEnhanced?.contains("- [x] **Send budget** *(Maya (Finance))* [1:20]") == true)

        // Ownerless duplicate task titles disambiguated by timestamp citation must also toggle the second row independently.
        let firstCited = MeetingActionItem(text: "Follow up", isCompleted: false, sourceTimestamp: 45)
        let secondCited = MeetingActionItem(text: "Follow up", isCompleted: false, sourceTimestamp: 80)
        var citedItems = [firstCited, secondCited]
        var citedEnhanced: String? = """
        ### Action Items
        - [ ] Follow up [0:45]
        - [ ] Follow up [1:20]
        """
        let resolvedSecondCited = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "Follow up [1:20]",
            fallbackCompleted: false,
            in: citedItems
        )
        XCTAssertEqual(resolvedSecondCited.id, secondCited.id)
        XCTAssertTrue(MeetingTranscriptSupport.applyActionItemToggle(resolvedSecondCited, items: &citedItems, enhancedNotes: &citedEnhanced))
        XCTAssertFalse(citedItems[0].isCompleted)
        XCTAssertTrue(citedItems[1].isCompleted)
        XCTAssertTrue(citedEnhanced?.contains("- [ ] Follow up [0:45]") == true)
        XCTAssertTrue(citedEnhanced?.contains("- [x] Follow up [1:20]") == true)

        // Preserving completion across regeneration keeps independent state per (title, owner) pair.
        let bobUnchecked = MeetingActionItem(text: "Send budget", owner: "Bob", isCompleted: false, sourceTimestamp: 45)
        let mayaChecked = MeetingActionItem(text: "Send budget", owner: "Maya (Finance)", isCompleted: true, sourceTimestamp: 80)
        let regeneratedItems = [
            MeetingActionItem(text: "Send budget", owner: "Bob", isCompleted: false, sourceTimestamp: 45),
            MeetingActionItem(text: "Send budget", owner: "Maya (Finance)", isCompleted: false, sourceTimestamp: 80),
        ]
        let regenNotes = """
        ### Action Items
        - [ ] **Send budget** *(Bob)* [0:45]
        - [ ] **Send budget** *(Maya (Finance))* [1:20]
        """
        let duplicateOwnerMerge = AppState.mergeActionItemsPreservingCompletion(
            existing: [bobUnchecked, mayaChecked],
            incoming: regeneratedItems,
            enhancedNotes: regenNotes
        )
        XCTAssertEqual(duplicateOwnerMerge.items?.map(\.isCompleted), [false, true])
        XCTAssertTrue(duplicateOwnerMerge.enhancedNotes.contains("- [ ] **Send budget** *(Bob)* [0:45]"))
        XCTAssertTrue(duplicateOwnerMerge.enhancedNotes.contains("- [x] **Send budget** *(Maya (Finance))* [1:20]"))

        // Adjacent 1-second-apart ownerless duplicate rows (`[0:45]` vs `[0:46]`) must prefer exact citation across both inline resolution and ID toggle.
        let at45 = MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45)
        let at46 = MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 46)
        var adjacentItems = [at45, at46]
        var adjacentNotes: String? = """
        ### Action Items
        - [ ] Send budget [0:45]
        - [ ] Send budget [0:46]
        """
        let resolved46 = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "Send budget [0:46]",
            fallbackCompleted: false,
            in: adjacentItems
        )
        XCTAssertEqual(resolved46.id, at46.id)
        // Toggle the second item directly by ID (simulating Action Items card tap) and verify only `[0:46]` flips.
        XCTAssertTrue(MeetingTranscriptSupport.applyActionItemToggle(at46, items: &adjacentItems, enhancedNotes: &adjacentNotes))
        XCTAssertFalse(adjacentItems[0].isCompleted)
        XCTAssertTrue(adjacentItems[1].isCompleted)
        XCTAssertTrue(adjacentNotes?.contains("- [ ] Send budget [0:45]") == true)
        XCTAssertTrue(adjacentNotes?.contains("- [x] Send budget [0:46]") == true)

        // Regeneration with fresh UUIDs must preserve independent completion for timestamp-only duplicates (`[0:45]` vs `[1:20]` and `[0:45]` vs `[0:46]`).
        let tsWideExisting = [
            MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45),
            MeetingActionItem(text: "Send budget", isCompleted: true, sourceTimestamp: 80),
        ]
        let tsWideIncoming = [
            MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45),
            MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 80),
        ]
        let tsWideNotes = """
        ### Action Items
        - [ ] Send budget [0:45]
        - [ ] Send budget [1:20]
        """
        let tsWideMerge = AppState.mergeActionItemsPreservingCompletion(
            existing: tsWideExisting,
            incoming: tsWideIncoming,
            enhancedNotes: tsWideNotes
        )
        XCTAssertEqual(tsWideMerge.items?.map(\.isCompleted), [false, true])
        XCTAssertTrue(tsWideMerge.enhancedNotes.contains("- [ ] Send budget [0:45]"))
        XCTAssertTrue(tsWideMerge.enhancedNotes.contains("- [x] Send budget [1:20]"))

        let tsAdjacentMerge = AppState.mergeActionItemsPreservingCompletion(
            existing: [
                MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45),
                MeetingActionItem(text: "Send budget", isCompleted: true, sourceTimestamp: 46),
            ],
            incoming: [
                MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45),
                MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 46),
            ],
            enhancedNotes: """
            ### Action Items
            - [ ] Send budget [0:45]
            - [ ] Send budget [0:46]
            """
        )
        XCTAssertEqual(tsAdjacentMerge.items?.map(\.isCompleted), [false, true])
        XCTAssertTrue(tsAdjacentMerge.enhancedNotes.contains("- [ ] Send budget [0:45]"))
        XCTAssertTrue(tsAdjacentMerge.enhancedNotes.contains("- [x] Send budget [0:46]"))

        // Fractional boundary: 45.98 (renders as [0:45]) vs 46.40 (renders as [0:46]) must disambiguate
        // by rendered second ahead of raw sub-50ms proximity across inline resolution, ID toggle, and merge.
        let frac4598 = MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45.98)
        let frac4640 = MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 46.40)
        var fractionalItems = [frac4598, frac4640]
        var fractionalNotes: String? = """
        ### Action Items
        - [ ] Send budget [0:45]
        - [ ] Send budget [0:46]
        """
        let resolvedFrac46 = MeetingTranscriptSupport.resolveMatchingStoredActionItem(
            forLineBody: "Send budget [0:46]",
            fallbackCompleted: false,
            in: fractionalItems
        )
        XCTAssertEqual(resolvedFrac46.id, frac4640.id)
        XCTAssertTrue(MeetingTranscriptSupport.applyActionItemToggle(frac4598, items: &fractionalItems, enhancedNotes: &fractionalNotes))
        XCTAssertTrue(fractionalItems[0].isCompleted)
        XCTAssertFalse(fractionalItems[1].isCompleted)
        XCTAssertTrue(fractionalNotes?.contains("- [x] Send budget [0:45]") == true)
        XCTAssertTrue(fractionalNotes?.contains("- [ ] Send budget [0:46]") == true)

        let fractionalMerge = AppState.mergeActionItemsPreservingCompletion(
            existing: [
                MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45.98),
                MeetingActionItem(text: "Send budget", isCompleted: true, sourceTimestamp: 46.40),
            ],
            incoming: [
                MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 45.98),
                MeetingActionItem(text: "Send budget", isCompleted: false, sourceTimestamp: 46.02),
            ],
            enhancedNotes: """
            ### Action Items
            - [ ] Send budget [0:45]
            - [ ] Send budget [0:46]
            """
        )
        XCTAssertEqual(fractionalMerge.items?.map(\.isCompleted), [false, true])
        XCTAssertTrue(fractionalMerge.enhancedNotes.contains("- [ ] Send budget [0:45]"))
        XCTAssertTrue(fractionalMerge.enhancedNotes.contains("- [x] Send budget [0:46]"))
    }

    func testProsePrefixHeadingsExplicitEmptyClearAndStandaloneBookmarksUpsert() {
        let existingArchive = """
        ---
        type: meeting
        ---

        # Planning

        ## Enhanced Notes

        \(MeetingMarkdownExporter.enhancedNotesStartMarker)
        ### Bookmarked Moments
        - **Old anchor** [0:15]
        \(MeetingMarkdownExporter.enhancedNotesEndMarker)

        ## Action Items

        - [ ] Stale action

        ## Bookmarked Moments

        - [0:15] **Old anchor**

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hello
        """

        // 1. Prose headings with "Action Items ..." / "Bookmarked Moments ..." without checkboxes/exact headings must NOT suppress standalone sections.
        let storedItems = [MeetingActionItem(text: "Follow up on pricing")]
        let storedBookmarks = [MeetingBookmark(timestampSeconds: 15, label: "Pricing decision")]
        let withProseHeadings = ArchiveWriter.updatedMeetingSection(
            markdown: existingArchive,
            heading: "Enhanced Notes",
            body: "## Action Items Discussion\nReviewed open blockers.\n\n## Bookmarked Moments Review\nAligned on timeline.",
            standaloneActionItems: storedItems,
            standaloneBookmarks: storedBookmarks
        )
        XCTAssertTrue(withProseHeadings.contains("### Action Items Discussion"))
        XCTAssertTrue(withProseHeadings.contains("### Bookmarked Moments Review"))
        XCTAssertTrue(withProseHeadings.contains("## Action Items\n\n- [ ] Follow up on pricing"))
        XCTAssertTrue(withProseHeadings.contains("## Bookmarked Moments\n\n- [0:15] **Pricing decision**"))

        // 2. Explicit empty arrays ([]) remove stale standalone sections, while nil leaves them untouched.
        let clearedExplicitly = ArchiveWriter.updatedMeetingSection(
            markdown: withProseHeadings,
            heading: "Enhanced Notes",
            body: "## Overview\nProse summary only.",
            standaloneActionItems: [],
            standaloneBookmarks: []
        )
        XCTAssertFalse(clearedExplicitly.contains("\n## Action Items\n"))
        XCTAssertFalse(clearedExplicitly.contains("\n## Bookmarked Moments\n"))
        XCTAssertFalse(clearedExplicitly.contains("Follow up on pricing"))
        XCTAssertFalse(clearedExplicitly.contains("Pricing decision"))
        XCTAssertTrue(clearedExplicitly.contains("\n## Transcript\n"))

        // 2b. Standalone sections with no blank line between heading and content must also be stripped by explicit [].
        let noBlankLineArchive = """
        ---
        type: meeting
        ---

        # Planning

        ## Enhanced Notes

        \(MeetingMarkdownExporter.enhancedNotesStartMarker)
        ### Overview
        Old prose
        \(MeetingMarkdownExporter.enhancedNotesEndMarker)

        ## Action Items
        - [ ] Stale single-newline task

        ## Bookmarked Moments
        - [0:15] **Stale single-newline bookmark**

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hello
        """
        let clearedSingleNewline = ArchiveWriter.updatedMeetingSection(
            markdown: noBlankLineArchive,
            heading: "Enhanced Notes",
            body: "## Overview\nFresh prose only.",
            standaloneActionItems: [],
            standaloneBookmarks: []
        )
        XCTAssertFalse(clearedSingleNewline.contains("Action Items"))
        XCTAssertFalse(clearedSingleNewline.contains("Stale single-newline task"))
        XCTAssertFalse(clearedSingleNewline.contains("Bookmarked Moments"))
        XCTAssertFalse(clearedSingleNewline.contains("Stale single-newline bookmark"))
        XCTAssertTrue(clearedSingleNewline.contains("### Overview\nFresh prose only."))
        XCTAssertTrue(clearedSingleNewline.contains("\n## Transcript\n"))

        // 2c. Adjacent empty headings (`## Action Items\n## Transcript\n` / `## Bookmarked Moments\n## Transcript\n`)
        // must preserve the full Transcript body on both explicit removal and upsert.
        let adjacentEmptyArchive = """
        ---
        type: meeting
        ---

        # Planning

        ## Enhanced Notes

        \(MeetingMarkdownExporter.enhancedNotesStartMarker)
        ### Overview
        Old prose
        \(MeetingMarkdownExporter.enhancedNotesEndMarker)

        ## Action Items
        ## Bookmarked Moments
        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hello transcript must survive.
        """
        let clearedAdjacentEmpty = ArchiveWriter.updatedMeetingSection(
            markdown: adjacentEmptyArchive,
            heading: "Enhanced Notes",
            body: "## Overview\nProse after clearing empty sections.",
            standaloneActionItems: [],
            standaloneBookmarks: []
        )
        XCTAssertFalse(clearedAdjacentEmpty.contains("Action Items"))
        XCTAssertFalse(clearedAdjacentEmpty.contains("Bookmarked Moments"))
        XCTAssertTrue(clearedAdjacentEmpty.contains("\n## Transcript\n\n**You** (0:00) <!-- speaker:you -->\nHello transcript must survive."))

        let upsertedAdjacentEmpty = ArchiveWriter.updatedMeetingSection(
            markdown: adjacentEmptyArchive,
            heading: "Enhanced Notes",
            body: "## Overview\nProse before upserts.",
            standaloneActionItems: [MeetingActionItem(text: "Confirm contract")],
            standaloneBookmarks: [MeetingBookmark(timestampSeconds: 12, label: "Contract milestone")]
        )
        XCTAssertTrue(upsertedAdjacentEmpty.contains("## Action Items\n\n- [ ] Confirm contract"))
        XCTAssertTrue(upsertedAdjacentEmpty.contains("## Bookmarked Moments\n\n- [0:12] **Contract milestone**"))
        XCTAssertEqual(upsertedAdjacentEmpty.components(separatedBy: "Action Items").count - 1, 1)
        XCTAssertEqual(upsertedAdjacentEmpty.components(separatedBy: "Bookmarked Moments").count - 1, 1)
        XCTAssertTrue(upsertedAdjacentEmpty.contains("\n## Transcript\n\n**You** (0:00) <!-- speaker:you -->\nHello transcript must survive."))

        // 2d. Empty `## Summary` and `## Enhanced Notes` immediately before `## Transcript` must also preserve the transcript body.
        let adjacentEmptySummaryAndEnhanced = """
        ---
        type: meeting
        ---

        # Planning

        ## Summary
        ## Enhanced Notes
        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hello transcript must survive.
        """
        let rewrittenSummary = ArchiveWriter.updatedMeetingMarkdown(
            markdown: adjacentEmptySummaryAndEnhanced,
            newSummary: "Updated concise summary."
        )
        XCTAssertTrue(rewrittenSummary.contains("## Summary\n\nUpdated concise summary."))
        XCTAssertTrue(rewrittenSummary.contains("\n## Transcript\n\n**You** (0:00) <!-- speaker:you -->\nHello transcript must survive."))

        let rewrittenEnhanced = ArchiveWriter.updatedMeetingSection(
            markdown: rewrittenSummary,
            heading: "Enhanced Notes",
            body: "## Overview\nUpdated enhanced body."
        )
        XCTAssertTrue(rewrittenEnhanced.contains("## Summary\n\nUpdated concise summary."))
        XCTAssertTrue(rewrittenEnhanced.contains("### Overview\nUpdated enhanced body."))
        XCTAssertTrue(rewrittenEnhanced.contains("\n## Transcript\n\n**You** (0:00) <!-- speaker:you -->\nHello transcript must survive."))

        // 3. nil preserves existing standalone sections when caller supplies no replacement data.
        let preservedWithNil = ArchiveWriter.updatedMeetingSection(
            markdown: withProseHeadings,
            heading: "Enhanced Notes",
            body: "## Overview\nProse summary only."
        )
        XCTAssertTrue(preservedWithNil.contains("## Action Items\n\n- [ ] Follow up on pricing"))
        XCTAssertTrue(preservedWithNil.contains("## Bookmarked Moments\n\n- [0:15] **Pricing decision**"))
    }

    @MainActor
    func testSummaryArchiveRefreshPayloadDetectsBookmarkOnlyAndCombinedDrift() {
        let initialItems = [MeetingActionItem(text: "Share notes", isCompleted: false)]
        let initialBookmarks = [MeetingBookmark(timestampSeconds: 20, label: "Initial anchor")]
        let enhanced = "### Overview\nSummary body."

        // 1. Identical state triggers no redundant disk rewrite.
        XCTAssertNil(
            AppState.summaryArchiveRefreshPayload(
                preWriteEnhancedNotes: enhanced,
                initialStandaloneActionItems: initialItems,
                initialBookmarks: initialBookmarks,
                finalEnhancedNotes: enhanced,
                finalStandaloneActionItems: initialItems,
                finalBookmarks: initialBookmarks
            )
        )

        // 2. Bookmark-only addition triggers a refresh with updated bookmarks and propagates through archive rewrite.
        let updatedBookmarks = [
            MeetingBookmark(timestampSeconds: 20, label: "Initial anchor"),
            MeetingBookmark(timestampSeconds: 95, label: "New pricing commitment"),
        ]
        let bookmarkAddedRefresh = AppState.summaryArchiveRefreshPayload(
            preWriteEnhancedNotes: enhanced,
            initialStandaloneActionItems: initialItems,
            initialBookmarks: initialBookmarks,
            finalEnhancedNotes: enhanced,
            finalStandaloneActionItems: initialItems,
            finalBookmarks: updatedBookmarks
        )
        XCTAssertNotNil(bookmarkAddedRefresh)
        XCTAssertEqual(bookmarkAddedRefresh?.standaloneBookmarks, updatedBookmarks)

        let baseArchive = """
        ---
        type: meeting
        ---

        # Sync

        ## Enhanced Notes

        \(MeetingMarkdownExporter.enhancedNotesStartMarker)
        \(enhanced)
        \(MeetingMarkdownExporter.enhancedNotesEndMarker)

        ## Action Items

        - [ ] Share notes

        ## Bookmarked Moments

        - [0:20] **Initial anchor**

        ## Transcript

        **You** (0:00) <!-- speaker:you -->
        Hi
        """
        if let refresh = bookmarkAddedRefresh {
            let rewrittenAdded = ArchiveWriter.updatedMeetingSection(
                markdown: baseArchive,
                heading: "Enhanced Notes",
                body: refresh.enhancedNotes,
                standaloneActionItems: refresh.standaloneActionItems,
                standaloneBookmarks: refresh.standaloneBookmarks
            )
            XCTAssertTrue(rewrittenAdded.contains("- [1:35] **New pricing commitment**"))

            // 2b. Bookmark-only deletion to [] also triggers refresh and strips stale bookmarks.
            let bookmarkClearedRefresh = AppState.summaryArchiveRefreshPayload(
                preWriteEnhancedNotes: enhanced,
                initialStandaloneActionItems: initialItems,
                initialBookmarks: updatedBookmarks,
                finalEnhancedNotes: enhanced,
                finalStandaloneActionItems: initialItems,
                finalBookmarks: []
            )
            XCTAssertNotNil(bookmarkClearedRefresh)
            if let cleared = bookmarkClearedRefresh {
                let rewrittenCleared = ArchiveWriter.updatedMeetingSection(
                    markdown: rewrittenAdded,
                    heading: "Enhanced Notes",
                    body: cleared.enhancedNotes,
                    standaloneActionItems: cleared.standaloneActionItems,
                    standaloneBookmarks: cleared.standaloneBookmarks
                )
                XCTAssertFalse(rewrittenCleared.contains("Bookmarked Moments"))
                XCTAssertFalse(rewrittenCleared.contains("New pricing commitment"))
            }
        }

        // 3. Action-item change accompanied by bookmark change preserves both fresh arrays (never initialBookmarks).
        var completedItem = initialItems[0]
        completedItem.isCompleted = true
        let combinedRefresh = AppState.summaryArchiveRefreshPayload(
            preWriteEnhancedNotes: enhanced,
            initialStandaloneActionItems: initialItems,
            initialBookmarks: initialBookmarks,
            finalEnhancedNotes: enhanced,
            finalStandaloneActionItems: [completedItem],
            finalBookmarks: updatedBookmarks
        )
        XCTAssertEqual(combinedRefresh?.standaloneActionItems, [completedItem])
        XCTAssertEqual(combinedRefresh?.standaloneBookmarks, updatedBookmarks)
    }

    func testPersistedAuthStateLoaderAvoidsRedundantLegacyKeychainReads() {
        let jwtToken = "header.payload.signature"

        // 1. Complete unified Keychain session performs 0 legacy Keychain probes.
        var probedKeys: [String] = []
        let unifiedState = SettingsManager.loadPersistedAuthState(
            legacyDefaultsAuthToken: nil,
            shouldProbeLegacyKeychainKeysWhenUnifiedMissing: true,
            readUnifiedSession: {
                KeychainAuthSession(
                    authToken: jwtToken,
                    cloudAuthToken: jwtToken,
                    refreshToken: "refresh-token"
                )
            },
            readLegacyKey: { key in
                probedKeys.append(key)
                return nil
            }
        )
        XCTAssertTrue(probedKeys.isEmpty)
        XCTAssertEqual(unifiedState.authToken, jwtToken)
        XCTAssertEqual(unifiedState.cloudAuthToken, jwtToken)
        XCTAssertEqual(unifiedState.refreshToken, "refresh-token")
        XCTAssertFalse(unifiedState.shouldPersistUnifiedSessionImmediately)

        // 2. Incomplete unified session probes only the missing fields (cloudAuthToken/refreshToken, not authToken).
        probedKeys.removeAll()
        let partialUnified = SettingsManager.loadPersistedAuthState(
            legacyDefaultsAuthToken: nil,
            shouldProbeLegacyKeychainKeysWhenUnifiedMissing: true,
            readUnifiedSession: {
                KeychainAuthSession(
                    authToken: "opaque-session-token",
                    cloudAuthToken: nil,
                    refreshToken: nil
                )
            },
            readLegacyKey: { key in
                probedKeys.append(key)
                switch key {
                case "cloudAuthToken": return jwtToken
                case "refreshToken": return "legacy-refresh"
                default: return "unexpected-legacy-auth"
                }
            }
        )
        XCTAssertEqual(probedKeys, ["cloudAuthToken", "refreshToken"])
        XCTAssertEqual(partialUnified.authToken, "opaque-session-token")
        XCTAssertEqual(partialUnified.cloudAuthToken, jwtToken)
        XCTAssertEqual(partialUnified.refreshToken, "legacy-refresh")
        XCTAssertTrue(partialUnified.shouldPersistUnifiedSessionImmediately)

        // 3. Missing unified session with no stored identity hint performs 0 legacy probes.
        probedKeys.removeAll()
        let freshState = SettingsManager.loadPersistedAuthState(
            legacyDefaultsAuthToken: nil,
            shouldProbeLegacyKeychainKeysWhenUnifiedMissing: false,
            readUnifiedSession: { nil },
            readLegacyKey: { key in
                probedKeys.append(key)
                return nil
            }
        )
        XCTAssertTrue(probedKeys.isEmpty)
        XCTAssertNil(freshState.authToken)
        XCTAssertNil(freshState.cloudAuthToken)
        XCTAssertNil(freshState.refreshToken)

        // 4. Missing unified session with stored identity hint recovers legacy Keychain credentials cleanly.
        probedKeys.removeAll()
        let recoveredLegacy = SettingsManager.loadPersistedAuthState(
            legacyDefaultsAuthToken: nil,
            shouldProbeLegacyKeychainKeysWhenUnifiedMissing: true,
            readUnifiedSession: { nil },
            readLegacyKey: { key in
                probedKeys.append(key)
                switch key {
                case "authToken": return jwtToken
                case "refreshToken": return "legacy-refresh"
                default: return nil
                }
            }
        )
        XCTAssertEqual(probedKeys, ["authToken", "cloudAuthToken", "refreshToken"])
        XCTAssertEqual(recoveredLegacy.authToken, jwtToken)
        XCTAssertEqual(recoveredLegacy.cloudAuthToken, jwtToken)
        XCTAssertEqual(recoveredLegacy.refreshToken, "legacy-refresh")
        XCTAssertTrue(recoveredLegacy.shouldPersistUnifiedSessionImmediately)
    }

    private final class KeychainSpyBox: @unchecked Sendable {
        struct State {
            var saveAuthSessionCalls: [KeychainAuthSession?] = []
            var readAuthSessionCalls = 0
            var saveValueCalls: [(key: String, value: String)] = []
            var deleteValueCalls: [String] = []
            var readValueCalls: [String] = []
            var storedSession: KeychainAuthSession?
            var legacyValues: [String: String] = [:]
            var saveAuthSessionShouldSucceed = true
            var saveValueShouldSucceed = true
            var authSessionReadError: OSStatus? = nil
            var valueReadError: OSStatus? = nil
        }

        private let lock: OSAllocatedUnfairLock<State>

        init(
            storedSession: KeychainAuthSession? = nil,
            legacyValues: [String: String] = [:],
            saveAuthSessionShouldSucceed: Bool = true,
            saveValueShouldSucceed: Bool = true,
            authSessionReadError: OSStatus? = nil,
            valueReadError: OSStatus? = nil
        ) {
            self.lock = OSAllocatedUnfairLock(
                initialState: State(
                    storedSession: storedSession,
                    legacyValues: legacyValues,
                    saveAuthSessionShouldSucceed: saveAuthSessionShouldSucceed,
                    saveValueShouldSucceed: saveValueShouldSucceed,
                    authSessionReadError: authSessionReadError,
                    valueReadError: valueReadError
                )
            )
        }

        func setReadErrors(authSession: OSStatus?, value: OSStatus?) {
            lock.withLock { state in
                state.authSessionReadError = authSession
                state.valueReadError = value
            }
        }

        func setSaveAuthSessionShouldSucceed(_ shouldSucceed: Bool) {
            lock.withLock { state in
                state.saveAuthSessionShouldSucceed = shouldSucceed
            }
        }

        var snapshot: State { lock.withLock { $0 } }

        func makeAccess(
            onReadAuthSession: (@Sendable () -> Void)? = nil,
            onSaveAuthSession: (@Sendable (KeychainAuthSession?) -> Void)? = nil,
            onReadValue: (@Sendable (String) -> Void)? = nil
        ) -> SettingsManager.KeychainAccess {
            SettingsManager.KeychainAccess(
                readAuthSessionOutcome: { [self] in
                    onReadAuthSession?()
                    return lock.withLock { state in
                        state.readAuthSessionCalls += 1
                        if let status = state.authSessionReadError {
                            return .unreadable(status)
                        }
                        if let session = state.storedSession {
                            return .found(session)
                        }
                        return .notFound
                    }
                },
                saveAuthSession: { [self] session in
                    onSaveAuthSession?(session)
                    return lock.withLock { state in
                        state.saveAuthSessionCalls.append(session)
                        guard state.saveAuthSessionShouldSucceed else { return false }
                        state.storedSession = session
                        return true
                    }
                },
                readValueOutcome: { [self] key in
                    onReadValue?(key)
                    return lock.withLock { state in
                        state.readValueCalls.append(key)
                        if let status = state.valueReadError {
                            return .unreadable(status)
                        }
                        if let val = state.legacyValues[key] {
                            return .found(val)
                        }
                        return .notFound
                    }
                },
                saveValue: { [self] key, value in
                    lock.withLock { state in
                        state.saveValueCalls.append((key, value))
                        guard state.saveValueShouldSucceed else { return false }
                        state.legacyValues[key] = value
                        return true
                    }
                },
                deleteValue: { [self] key in
                    lock.withLock { state in
                        state.deleteValueCalls.append(key)
                        state.legacyValues.removeValue(forKey: key)
                        return true
                    }
                }
            )
        }
    }

    @MainActor
    func testUnhydratedSettingsPersistAllNeverDeletesKeychainOrOverwritesWebhookSecret() {
        let origAuthToken = Defaults[.authToken]
        let origWebhookSecret = Defaults[.meetingWebhookSecret]
        defer {
            Defaults[.authToken] = origAuthToken
            Defaults[.meetingWebhookSecret] = origWebhookSecret
        }

        Defaults[.authToken] = nil
        Defaults[.meetingWebhookSecret] = "legacy-secret-value"

        let spy = KeychainSpyBox(
            storedSession: KeychainAuthSession(
                authToken: "header.payload.sig",
                cloudAuthToken: "header.payload.sig",
                refreshToken: "refresh-abc"
            ),
            legacyValues: [SettingsManager.meetingWebhookSecretKey: "keychain-authoritative-secret"]
        )
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: spy.makeAccess()
        )

        // Calling persistAll() before auth or webhook hydration must NOT touch Keychain or clear legacy secret.
        settings.persistAll()

        let state = spy.snapshot
        XCTAssertTrue(state.saveAuthSessionCalls.isEmpty)
        XCTAssertTrue(state.saveValueCalls.isEmpty)
        XCTAssertTrue(state.deleteValueCalls.isEmpty)
        XCTAssertEqual(Defaults[.meetingWebhookSecret], "legacy-secret-value")
        XCTAssertEqual(state.storedSession?.refreshToken, "refresh-abc")
    }

    @MainActor
    func testAuthAndWebhookHydrationMigrationRespectsRevisionAndWriteDurability() async {
        let origAuthToken = Defaults[.authToken]
        let origWebhookSecret = Defaults[.meetingWebhookSecret]
        let origWebhookEnabled = Defaults[.meetingWebhookEnabled]
        defer {
            Defaults[.authToken] = origAuthToken
            Defaults[.meetingWebhookSecret] = origWebhookSecret
            Defaults[.meetingWebhookEnabled] = origWebhookEnabled
        }

        // 1. Failed Keychain auth migration preserves Defaults[.authToken]; successful migration clears it.
        Defaults[.authToken] = "legacy-defaults-auth"
        let failingAuthSpy = KeychainSpyBox(saveAuthSessionShouldSucceed: false)
        let failingAuthSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: failingAuthSpy.makeAccess()
        )
        await failingAuthSettings.hydratePersistedAuthStateIfNeeded()
        XCTAssertEqual(Defaults[.authToken], "legacy-defaults-auth")

        let succeedingAuthSpy = KeychainSpyBox(saveAuthSessionShouldSucceed: true)
        let succeedingAuthSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: succeedingAuthSpy.makeAccess()
        )
        await succeedingAuthSettings.hydratePersistedAuthStateIfNeeded()
        XCTAssertNil(Defaults[.authToken])
        XCTAssertEqual(succeedingAuthSpy.snapshot.storedSession?.authToken, "legacy-defaults-auth")

        // 2. Concurrent auth mutation during suspended read prevents stale migration overwrite.
        Defaults[.authToken] = "stale-defaults-token"
        let (authReadEnteredStream, authReadEnteredContinuation) = AsyncStream.makeStream(of: Void.self)
        let authReadRelease = DispatchSemaphore(value: 0)
        let raceAuthSpy = KeychainSpyBox(
            storedSession: nil,
            legacyValues: ["authToken": "stale-keychain-token"]
        )
        let raceAuthSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: raceAuthSpy.makeAccess(onReadAuthSession: {
                authReadEnteredContinuation.yield()
                authReadEnteredContinuation.finish()
                _ = authReadRelease.wait(timeout: .now() + 2)
            })
        )
        let authHydrationTask = Task { @MainActor in
            await raceAuthSettings.hydratePersistedAuthStateIfNeeded()
        }
        for await _ in authReadEnteredStream { break }
        raceAuthSettings.authToken = "fresh-interactive-signin"
        authReadRelease.signal()
        await authHydrationTask.value

        XCTAssertEqual(raceAuthSettings.authToken, "fresh-interactive-signin")
        XCTAssertEqual(raceAuthSpy.snapshot.storedSession?.authToken, "fresh-interactive-signin")

        // 3. Pure webhook inspection performs 0 writes; failed migration keeps Defaults[.meetingWebhookSecret]; race skips stale write.
        Defaults[.meetingWebhookSecret] = " legacy-whsec "
        let inspected = SettingsManager.inspectMeetingWebhookSecret(
            legacyDefaultsValue: Defaults[.meetingWebhookSecret],
            readKeychain: { nil }
        )
        XCTAssertEqual(inspected.secret, "legacy-whsec")
        XCTAssertTrue(inspected.shouldMigrateLegacyToKeychain)
        XCTAssertEqual(Defaults[.meetingWebhookSecret], " legacy-whsec ")

        Defaults[.meetingWebhookEnabled] = true
        let failingWebhookSpy = KeychainSpyBox(saveValueShouldSucceed: false)
        let failingWebhookSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: failingWebhookSpy.makeAccess()
        )
        await failingWebhookSettings.hydrateMeetingWebhookSecretIfNeeded()
        XCTAssertEqual(Defaults[.meetingWebhookSecret], " legacy-whsec ")

        let (webhookReadEnteredStream, webhookReadEnteredContinuation) = AsyncStream.makeStream(of: Void.self)
        let webhookReadRelease = DispatchSemaphore(value: 0)
        let raceWebhookSpy = KeychainSpyBox()
        let raceWebhookSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: raceWebhookSpy.makeAccess(onReadValue: { _ in
                webhookReadEnteredContinuation.yield()
                webhookReadEnteredContinuation.finish()
                _ = webhookReadRelease.wait(timeout: .now() + 2)
            })
        )
        let webhookHydrationTask = Task { @MainActor in
            await raceWebhookSettings.hydrateMeetingWebhookSecretIfNeeded()
        }
        for await _ in webhookReadEnteredStream { break }
        raceWebhookSettings.meetingWebhookSecret = "user-entered-secret"
        webhookReadRelease.signal()
        await webhookHydrationTask.value

        XCTAssertEqual(raceWebhookSettings.meetingWebhookSecret, "user-entered-secret")
        XCTAssertEqual(
            raceWebhookSpy.snapshot.legacyValues[SettingsManager.meetingWebhookSecretKey],
            "user-entered-secret"
        )
    }

    @MainActor
    func testEnhancedPrepNoteRemainsPrepEligible() {
        let enhancedPrep = MeetingEntry(
            id: UUID(),
            startedAt: Date(),
            customTitle: "Standup Prep",
            wordCount: 0,
            userNotes: "- Decision: Ship v1 on Monday",
            summary: "Standing prep notes",
            calendarEventID: "cal-prep-enhanced",
            recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue,
            enhancedNotes: "## Status & Updates\n- **Decision: Ship v1 on Monday**"
        )
        XCTAssertTrue(enhancedPrep.isPrepEligible)

        let matched = AppState.matchingPrepEntry(
            in: [enhancedPrep],
            calendarEventID: "cal-prep-enhanced",
            explicitEntryID: enhancedPrep.id
        )
        XCTAssertEqual(matched?.id, enhancedPrep.id)
    }

    @MainActor
    func testResolvedSelectedTimelineItemDoesNotFallbackOutsideFilter() {
        let meeting = MeetingEntry(id: UUID(), startedAt: Date(), customTitle: "Engineering Sync", folderID: "engineering")
        let item = MeetingTimelineItem(
            id: "meeting:\(meeting.id.uuidString)",
            section: .recorded,
            status: .recorded,
            sortDate: meeting.startedAt,
            meeting: meeting,
            calendarEvent: nil,
            hasActiveRecording: false,
            isBoundToActiveRecording: false
        )

        XCTAssertEqual(
            MeetingListSupport.resolvedSelectedTimelineItem(selectedItemID: item.id, filteredItems: [item])?.id,
            item.id
        )
        XCTAssertNil(
            MeetingListSupport.resolvedSelectedTimelineItem(selectedItemID: item.id, filteredItems: [])
        )
    }

    func testValidatedRefinedNotesRejectsDanglingCrossReferencesAndEmptyPlaceholders() {
        let standupTemplate = MeetingTemplate.builtInTemplates.first { $0.id == "standup" }!
        let sampleTranscript = [
            MeetingTranscriptLine(speakerLabel: "You", text: "We shipped the billing fix.", offsetSeconds: 12)
        ]

        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n*Covered under your anchored notes above.*",
                humanNotes: "- Decision: Ship v1",
                transcriptLines: []
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n*No discussion points captured.*",
                humanNotes: "- Decision: Ship v1",
                transcriptLines: []
            )
        )
        // Transcript-backed meetings with no human notes must still reject placeholder-only refinements.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Decisions\n- No decisions recorded.",
                humanNotes: "",
                transcriptLines: sampleTranscript
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Unrelated update**",
                humanNotes: "- Decision: Ship v1",
                transcriptLines: []
            )
        )
        // Rejects changed deadline ("Ship Friday" != "Ship Monday") and pooled cross-line tokens.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Decision: Ship Friday**",
                humanNotes: "- Decision: Ship Monday",
                transcriptLines: []
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- Ship product\n- Monday sync",
                humanNotes: "- Decision: Ship Monday",
                transcriptLines: []
            )
        )
        // Rejects changed owner ("Alex" != "Maya").
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Immediate Actions\n- [ ] Alex will send Q4 plan by Friday",
                humanNotes: "- Action: Maya will send Q4 plan by Friday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects unauthorized ## Additional Notes when not in the active template (isolated from duplicate bullets).
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*

                ## Additional Notes
                - Customer tier alignment remains on track.
                """,
                humanNotes: """
                - Decision: Prioritize customer escalations this week.
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects unauthorized ### Unplanned Work subheading as well.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**

                ### Unplanned Work
                - Extra work item

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
                """,
                humanNotes: """
                - Decision: Prioritize customer escalations this week.
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Allows "## Additional Notes" when explicitly declared by the template.
        let customAdditionalNotesTemplate = MeetingTemplate(
            id: "custom_additional",
            name: "Custom Additional Notes",
            summary: "Custom template",
            iconName: "doc.text",
            isBuiltIn: false,
            autoMatchKeywords: [],
            sections: [
                .init(id: "additional", title: "Additional Notes", guidance: "Notes", kind: .custom),
            ]
        )
        XCTAssertNotNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Additional Notes\n- **Ship v1 on Monday**",
                humanNotes: "- Decision: Ship v1 on Monday",
                transcriptLines: [],
                template: customAdditionalNotesTemplate
            )
        )
        // Rejects duplicate checklist items across allowed headings and within the same heading (no forbidden heading).
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
                """,
                humanNotes: """
                - Decision: Prioritize customer escalations this week.
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
                - [ ] Maya will send the Q4 plan by Friday.
                """,
                humanNotes: """
                - Decision: Prioritize customer escalations this week.
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects duplicate checklist vs ordinary bullet or duplicate ordinary bullets across allowed headings.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**
                - Maya will send the Q4 plan by Friday.

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
                """,
                humanNotes: """
                - Decision: Prioritize customer escalations this week.
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**
                - Prioritize customer escalations this week.
                """,
                humanNotes: "- Decision: Prioritize customer escalations this week.",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects CommonMark `+` unordered bullets when duplicated across sections or within a section.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Prioritize customer escalations this week.**
                + Maya will send the Q4 plan by Friday.

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
                """,
                humanNotes: """
                - Decision: Prioritize customer escalations this week.
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                + **Decision: Prioritize customer escalations this week.**
                + Prioritize customer escalations this week.
                """,
                humanNotes: "- Decision: Prioritize customer escalations this week.",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects tab-delimited `+` list duplicates as well.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Decision: Prioritize customer escalations this week.**\n+\tMaya will send the Q4 plan by Friday.\n\n## Immediate Actions\n- [ ] Maya will send the Q4 plan by Friday.",
                humanNotes: "- Decision: Prioritize customer escalations this week.\n- Action: Maya will send the Q4 plan by Friday.",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects conflicting time meridiem ("9 am" != "9 pm") while accepting "9am" / "9 a.m.".
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Decision: I am shipping the patch at 9 pm.**",
                humanNotes: "- Decision: Ship the patch at 9 am.",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNotNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Decision: Ship the patch at 9am.**",
                humanNotes: "- Decision: Ship the patch at 9 am.",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects conversational LLM preambles and closing follow-up questions.
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                Sure, here are the refined meeting notes in markdown format:

                ## Status & Updates
                - **Decision: Ship v1 on Monday**
                """,
                humanNotes: "- Decision: Ship v1 on Monday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Decision: Ship v1 on Monday**

                Is there anything else you'd like to adjust or add to these notes?
                """,
                humanNotes: "- Decision: Ship v1 on Monday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects curly-apostrophe conversational outro and wrong opening heading level (`# ` instead of `## `).
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Decision: Ship v1 on Monday**\n\nLet me know if you\u{2019}d like a shorter version.",
                humanNotes: "- Decision: Ship v1 on Monday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "# Status & Updates\n- **Decision: Ship v1 on Monday**",
                humanNotes: "- Decision: Ship v1 on Monday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Accepts short time-only anchor across equivalent spelling (`9 am` -> `- 9am`) while rejecting `9 pm`.
        XCTAssertEqual(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- 9am",
                humanNotes: "9 am",
                transcriptLines: [],
                template: standupTemplate
            ),
            "## Status & Updates\n- 9am"
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- 9pm",
                humanNotes: "9 am",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Rejects deadline reversal ("before 9 am" -> "after 9am" and "ship before 9 am" -> "ship after 9 am") while allowing "ship before 9am".
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- after 9am",
                humanNotes: "before 9 am",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- ship after 9 am",
                humanNotes: "ship before 9 am",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertNotNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- ship before 9am",
                humanNotes: "ship before 9 am",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Also accepts compact-to-spaced human notes (`9am` -> `- 9 am`, `ship before 9am` -> `- ship before 9 am`).
        XCTAssertEqual(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- 9 am",
                humanNotes: "9am",
                transcriptLines: [],
                template: standupTemplate
            ),
            "## Status & Updates\n- 9 am"
        )
        XCTAssertNotNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- ship before 9 am",
                humanNotes: "ship before 9am",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        // Verbatim hyphenated proper nouns tokenize identically across anchor and passage.
        XCTAssertEqual(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Ship Alpha-Beta Friday**",
                humanNotes: "- Decision: Ship Alpha-Beta Friday",
                transcriptLines: [],
                template: standupTemplate
            ),
            "## Status & Updates\n- **Ship Alpha-Beta Friday**"
        )
        XCTAssertNil(
            MeetingIntelligenceService.validatedRefinedNotes(
                "## Status & Updates\n- **Ship Gamma-Delta Friday**",
                humanNotes: "- Decision: Ship Alpha-Beta Friday",
                transcriptLines: [],
                template: standupTemplate
            )
        )
        XCTAssertEqual(
            MeetingIntelligenceService.validatedRefinedNotes(
                """
                ## Status & Updates
                - **Agreed to ship v1 on Monday**

                ## Immediate Actions
                - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
                """,
                humanNotes: """
                - Decision: Ship v1 on Monday
                - Action: Maya will send the Q4 plan by Friday.
                """,
                transcriptLines: [],
                template: standupTemplate
            ),
            """
            ## Status & Updates
            - **Agreed to ship v1 on Monday**

            ## Immediate Actions
            - [ ] Maya will send the Q4 plan by Friday. *(By Friday)*
            """
        )
    }

    @MainActor
    func testUnreadableKeychainReadPreservesIdentityDefersEnforcementAndAllowsRetry() async {
        let origAuthToken = Defaults[.authToken]
        let origWebhookSecret = Defaults[.meetingWebhookSecret]
        let origWebhookEnabled = Defaults[.meetingWebhookEnabled]
        defer {
            Defaults[.authToken] = origAuthToken
            Defaults[.meetingWebhookSecret] = origWebhookSecret
            Defaults[.meetingWebhookEnabled] = origWebhookEnabled
        }

        Defaults[.authToken] = "legacy-token"
        Defaults[.meetingWebhookSecret] = "legacy-whsec"
        Defaults[.meetingWebhookEnabled] = true

        let spy = KeychainSpyBox(
            storedSession: KeychainAuthSession(
                authToken: "stored-jwt",
                cloudAuthToken: "stored-jwt",
                refreshToken: "stored-refresh"
            ),
            legacyValues: [SettingsManager.meetingWebhookSecretKey: "stored-whsec"],
            authSessionReadError: errSecUserCanceled,
            valueReadError: errSecInteractionNotAllowed
        )
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: spy.makeAccess()
        )

        await settings.hydratePersistedAuthStateIfNeeded()
        await settings.hydrateMeetingWebhookSecretIfNeeded()

        XCTAssertEqual(settings.authHydrationStatus, .unreadable)
        XCTAssertFalse(settings.hasAuthoritativeAuthHydration)
        XCTAssertEqual(Defaults[.authToken], "legacy-token")
        XCTAssertEqual(settings.meetingWebhookSecretHydrationStatus, .unreadable)
        XCTAssertEqual(Defaults[.meetingWebhookSecret], "legacy-whsec")
        XCTAssertFalse(
            AppState.shouldEnforceLaunchEntitlementSideEffects(
                hasSyncedInitialAuthState: true,
                authHydrationStatus: settings.authHydrationStatus
            )
        )
        XCTAssertEqual(
            WorkspaceSyncEngine.legacyAuthImportDecision(
                authHydrationAuthoritative: settings.hasAuthoritativeAuthHydration,
                existingAuthToken: nil,
                existingCloudAuthToken: nil,
                existingRefreshToken: nil,
                existingUserId: "user-pro",
                workspaceAuthToken: "jwt-b",
                workspaceUserId: "user-b"
            ),
            .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false)
        )

        settings.persistAll()
        XCTAssertTrue(spy.snapshot.saveAuthSessionCalls.isEmpty)
        XCTAssertTrue(spy.snapshot.deleteValueCalls.isEmpty)

        // Once Keychain becomes readable, a retry succeeds and upgrades status to authoritative.
        spy.setReadErrors(authSession: nil, value: nil)
        await settings.hydratePersistedAuthStateIfNeeded()
        await settings.hydrateMeetingWebhookSecretIfNeeded()

        XCTAssertEqual(settings.authHydrationStatus, .authoritative)
        XCTAssertTrue(settings.hasAuthoritativeAuthHydration)
        XCTAssertEqual(settings.authToken, "stored-jwt")
        XCTAssertEqual(settings.refreshToken, "stored-refresh")
        XCTAssertEqual(settings.meetingWebhookSecretHydrationStatus, .authoritative)
        XCTAssertEqual(settings.meetingWebhookSecret, "stored-whsec")
        XCTAssertTrue(
            AppState.shouldEnforceLaunchEntitlementSideEffects(
                hasSyncedInitialAuthState: true,
                authHydrationStatus: settings.authHydrationStatus
            )
        )
    }

    @MainActor
    func testWorkspaceLegacyAuthImportAtomicityAndIdentityConsistency() {
        let origAuthToken = Defaults[.authToken]
        defer { Defaults[.authToken] = origAuthToken }
        Defaults[.authToken] = nil

        let workspaceJWT = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1c2VyLWIifQ.sig"
        let spy = KeychainSpyBox()
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: spy.makeAccess()
        )
        settings.applyAuthSession(
            authToken: workspaceJWT,
            cloudAuthToken: ConvexClient.convexBearerToken(from: workspaceJWT),
            refreshToken: "refresh-1"
        )
        let saved = spy.snapshot.saveAuthSessionCalls
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first??.authToken, workspaceJWT)
        XCTAssertEqual(saved.first??.cloudAuthToken, ConvexClient.convexBearerToken(from: workspaceJWT))
        XCTAssertEqual(saved.first??.refreshToken, "refresh-1")

        // Mismatched or unknown workspace account identity never imports over persisted user A.
        XCTAssertEqual(
            WorkspaceSyncEngine.legacyAuthImportDecision(
                authHydrationAuthoritative: true,
                existingAuthToken: nil,
                existingCloudAuthToken: nil,
                existingRefreshToken: nil,
                existingUserId: "user-a",
                workspaceAuthToken: workspaceJWT,
                workspaceUserId: "user-b"
            ),
            .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false)
        )
        XCTAssertEqual(
            WorkspaceSyncEngine.legacyAuthImportDecision(
                authHydrationAuthoritative: true,
                existingAuthToken: nil,
                existingCloudAuthToken: nil,
                existingRefreshToken: nil,
                existingUserId: "user-a",
                workspaceAuthToken: workspaceJWT,
                workspaceUserId: nil
            ),
            .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false)
        )

        // Matching userId is allowed and imports credentials atomically.
        let matchingAccount = WorkspaceSyncEngine.legacyAuthImportDecision(
            authHydrationAuthoritative: true,
            existingAuthToken: nil,
            existingCloudAuthToken: nil,
            existingRefreshToken: nil,
            existingUserId: "user-a",
            workspaceAuthToken: workspaceJWT,
            workspaceUserId: "user-a"
        )
        XCTAssertEqual(matchingAccount.authTokenToImport, workspaceJWT)
        XCTAssertTrue(matchingAccount.shouldImportIdentity)
    }

    @MainActor
    func testColdLaunchCachedStatusFallbackAndDeferredEntitlementEnforcement() {
        let suite = AppDefaults.suite
        let origUserID = suite.object(forKey: "cachedSubscriptionUserID")
        let origTier = suite.object(forKey: "cachedSubscriptionTier")
        let origCloudAccess = suite.object(forKey: "cachedSubscriptionHasCloudAccess")
        defer {
            if let origUserID { suite.set(origUserID, forKey: "cachedSubscriptionUserID") } else { suite.removeObject(forKey: "cachedSubscriptionUserID") }
            if let origTier { suite.set(origTier, forKey: "cachedSubscriptionTier") } else { suite.removeObject(forKey: "cachedSubscriptionTier") }
            if let origCloudAccess { suite.set(origCloudAccess, forKey: "cachedSubscriptionHasCloudAccess") } else { suite.removeObject(forKey: "cachedSubscriptionHasCloudAccess") }
        }

        suite.set("user-pro-cached", forKey: "cachedSubscriptionUserID")
        suite.set("pro", forKey: "cachedSubscriptionTier")
        suite.set(true, forKey: "cachedSubscriptionHasCloudAccess")

        let convexClient = ConvexClient(authManager: AuthManager())
        XCTAssertFalse(AppState.shouldEnforceLaunchEntitlementSideEffects(hasSyncedInitialAuthState: false))
        XCTAssertTrue(AppState.shouldEnforceLaunchEntitlementSideEffects(hasSyncedInitialAuthState: true))

        // Before Keychain hydration finishes, fallbackUserID restores cached Pro tier instead of resetting to free.
        convexClient.restoreCachedStatusForLaunch(fallbackUserID: "user-pro-cached")
        XCTAssertEqual(convexClient.subscriptionTier, "pro")
        XCTAssertTrue(convexClient.hasCloudAccess)

        // When no user ID is available at all, cached status is cleared cleanly.
        convexClient.restoreCachedStatusForLaunch(fallbackUserID: nil)
        XCTAssertEqual(convexClient.subscriptionTier, "free")
        XCTAssertFalse(convexClient.hasCloudAccess)
    }

    func testWorkspaceLegacyAuthImportNeverMixesAccountsOrOverwritesHydratedIdentity() {
        let workspaceJWT = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1c2VyLWIifQ.sig"

        // 1. Existing opaque auth token + refresh token without cloudAuthToken must never adopt a workspace cloud token or identity.
        let mixedOpaque = WorkspaceSyncEngine.legacyAuthImportDecision(
            existingAuthToken: "opaque-account-a",
            existingCloudAuthToken: nil,
            existingRefreshToken: "refresh-account-a",
            existingUserId: "user-a",
            workspaceAuthToken: workspaceJWT
        )
        XCTAssertEqual(
            mixedOpaque,
            .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false)
        )

        // 2. Refresh-token-only hydrated session blocks cross-account workspace import too.
        let refreshOnly = WorkspaceSyncEngine.legacyAuthImportDecision(
            existingAuthToken: nil,
            existingCloudAuthToken: nil,
            existingRefreshToken: "refresh-account-a",
            existingUserId: nil,
            workspaceAuthToken: workspaceJWT
        )
        XCTAssertEqual(
            refreshOnly,
            .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false)
        )

        // 3. Clean empty Keychain session imports matching token pair and identity as one atomic unit.
        let cleanImport = WorkspaceSyncEngine.legacyAuthImportDecision(
            existingAuthToken: nil,
            existingCloudAuthToken: nil,
            existingRefreshToken: nil,
            existingUserId: nil,
            workspaceAuthToken: workspaceJWT
        )
        XCTAssertEqual(cleanImport.authTokenToImport, workspaceJWT)
        XCTAssertEqual(cleanImport.cloudAuthTokenToImport, ConvexClient.convexBearerToken(from: workspaceJWT))
        XCTAssertTrue(cleanImport.shouldImportIdentity)

        // 4. Absent workspace token never overwrites an existing userId.
        let keepExistingUser = WorkspaceSyncEngine.legacyAuthImportDecision(
            existingAuthToken: nil,
            existingCloudAuthToken: nil,
            existingRefreshToken: nil,
            existingUserId: "user-a",
            workspaceAuthToken: nil
        )
        XCTAssertEqual(
            keepExistingUser,
            .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false)
        )
    }

    @MainActor
    func testFailedKeychainReadNeverAuthorizesShutdownDeletionWhileExplicitClearDeletes() async {
        let origAuthToken = Defaults[.authToken]
        let origWebhookSecret = Defaults[.meetingWebhookSecret]
        let origWebhookEnabled = Defaults[.meetingWebhookEnabled]
        defer {
            Defaults[.authToken] = origAuthToken
            Defaults[.meetingWebhookSecret] = origWebhookSecret
            Defaults[.meetingWebhookEnabled] = origWebhookEnabled
        }

        Defaults[.authToken] = nil
        Defaults[.meetingWebhookSecret] = ""
        Defaults[.meetingWebhookEnabled] = true

        // Simulate Keychain returning nil because access was denied or unavailable at launch.
        let spy = KeychainSpyBox(storedSession: nil, legacyValues: [:])
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: spy.makeAccess()
        )
        await settings.hydratePersistedAuthStateIfNeeded()
        await settings.hydrateMeetingWebhookSecretIfNeeded()

        // Quitting after a failed/empty read must NOT delete Keychain items without an explicit clear mutation.
        settings.persistAll()
        XCTAssertTrue(spy.snapshot.saveAuthSessionCalls.isEmpty)
        XCTAssertTrue(spy.snapshot.deleteValueCalls.isEmpty)

        // Explicit user sign-out / webhook secret clear DOES delete Keychain items.
        settings.authToken = "signed-in-token"
        settings.authToken = nil
        XCTAssertEqual(spy.snapshot.saveAuthSessionCalls.count, 2)
        XCTAssertNil(
            spy.snapshot.saveAuthSessionCalls.last
                ?? KeychainAuthSession(authToken: "unexpected", cloudAuthToken: nil, refreshToken: nil)
        )

        settings.meetingWebhookSecret = "whsec_temporary"
        settings.meetingWebhookSecret = ""
        XCTAssertEqual(spy.snapshot.deleteValueCalls, [SettingsManager.meetingWebhookSecretKey])
    }

    @MainActor
    func testCalendarPrepPromotionReconciliationKeepsPromotedMeetingSelected() {
        let filteredIDs = ["event:first-upcoming", "meeting:promoted-123", "meeting:older"]
        let resolved = MeetingListSupport.reconciledSelectionID(
            currentSelectedItemID: "event:second-upcoming",
            filteredItemIDs: filteredIDs,
            promotedItemIDByOriginatingID: ["event:second-upcoming": "meeting:promoted-123"]
        )
        XCTAssertEqual(resolved, "meeting:promoted-123")

        // When unrelated selection vanishes, fall back to the first visible item or nil when empty.
        XCTAssertEqual(
            MeetingListSupport.reconciledSelectionID(
                currentSelectedItemID: "meeting:deleted",
                filteredItemIDs: filteredIDs
            ),
            "event:first-upcoming"
        )
        XCTAssertNil(
            MeetingListSupport.reconciledSelectionID(
                currentSelectedItemID: "event:second-upcoming",
                filteredItemIDs: [],
                promotedItemIDByOriginatingID: ["event:second-upcoming": "meeting:promoted-123"]
            )
        )
    }

    @MainActor
    func testDocumentTitleSanitizationStripsNewlinesForWrappedTitleField() {
        XCTAssertEqual(
            MeetingTranscriptSupport.sanitizedSingleLineTitle("Q4 Product Strategy\n & Customer\r\nEscalations Sync"),
            "Q4 Product Strategy & Customer Escalations Sync"
        )
        XCTAssertEqual(
            MeetingTranscriptSupport.sanitizedSingleLineTitle("Regular Meeting Title"),
            "Regular Meeting Title"
        )
    }

    @MainActor
    func testWorkspaceLegacyAuthProductionImportOrdersWriteBeforeRedactRollsBackAndBlocksPartialIdentityMix() async {
        let origAuthToken = Defaults[.authToken]
        let origUserId = Defaults[.userId]
        let origUserEmail = Defaults[.userEmail]
        let origUserDisplayName = Defaults[.userDisplayName]
        defer {
            Defaults[.authToken] = origAuthToken
            Defaults[.userId] = origUserId
            Defaults[.userEmail] = origUserEmail
            Defaults[.userDisplayName] = origUserDisplayName
        }

        Defaults[.authToken] = nil
        Defaults[.userId] = nil
        Defaults[.userEmail] = nil
        Defaults[.userDisplayName] = nil

        let workspaceJWT = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1c2VyLWIifQ.sig"
        let events = OSAllocatedUnfairLock(initialState: [String]())

        // 1. Failed Keychain write rolls back in-memory session, skips identity, and never redacts workspace files.
        let failingSpy = KeychainSpyBox(saveAuthSessionShouldSucceed: false)
        let failingSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: failingSpy.makeAccess(onSaveAuthSession: { _ in
                events.withLock { $0.append("save_attempt") }
            })
        )
        let failedDecision = await WorkspaceSyncEngine.importLegacyAuthTokenIfPresent(
            from: .init(
                authToken: workspaceJWT,
                userId: "user-b",
                userEmail: "b@example.com",
                userDisplayName: "User B"
            ),
            settingsManager: failingSettings,
            redactWorkspaceFiles: {
                events.withLock { $0.append("redact") }
            }
        )
        XCTAssertEqual(failedDecision, .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false))
        XCTAssertNil(failingSettings.authToken)
        XCTAssertNil(failingSettings.cloudAuthToken)
        XCTAssertNil(failingSettings.userId)
        XCTAssertNil(failingSettings.userEmail)
        XCTAssertEqual(events.withLock { $0 }, ["save_attempt"])

        // 2. Successful Keychain write persists BEFORE redacting disk copy.
        events.withLock { $0.removeAll() }
        let succeedingSpy = KeychainSpyBox(saveAuthSessionShouldSucceed: true)
        let cleanSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: succeedingSpy.makeAccess(onSaveAuthSession: { _ in
                events.withLock { $0.append("save_success") }
            })
        )
        let okDecision = await WorkspaceSyncEngine.importLegacyAuthTokenIfPresent(
            from: .init(
                authToken: workspaceJWT,
                userId: "user-b",
                userEmail: "b@example.com",
                userDisplayName: "User B"
            ),
            settingsManager: cleanSettings,
            redactWorkspaceFiles: {
                events.withLock { $0.append("redact") }
            }
        )
        XCTAssertEqual(okDecision.authTokenToImport, workspaceJWT)
        XCTAssertTrue(okDecision.shouldImportIdentity)
        XCTAssertEqual(cleanSettings.authToken, workspaceJWT)
        XCTAssertEqual(cleanSettings.userId, "user-b")
        XCTAssertEqual(cleanSettings.userEmail, "b@example.com")
        XCTAssertEqual(events.withLock { $0 }, ["save_success", "redact"])

        // 3. Partial local email/display-name identity without userId must refuse conflicting workspace account.
        events.withLock { $0.removeAll() }
        let partialMixSpy = KeychainSpyBox()
        let partialMixSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: partialMixSpy.makeAccess()
        )
        partialMixSettings.userId = nil
        partialMixSettings.userEmail = "a@example.com"
        partialMixSettings.userDisplayName = "Alice"

        let mixDecision = await WorkspaceSyncEngine.importLegacyAuthTokenIfPresent(
            from: .init(
                authToken: workspaceJWT,
                userId: "user-b",
                userEmail: nil,
                userDisplayName: nil
            ),
            settingsManager: partialMixSettings,
            redactWorkspaceFiles: {
                events.withLock { $0.append("redact") }
            }
        )
        XCTAssertEqual(mixDecision, .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false))
        XCTAssertNil(partialMixSettings.authToken)
        XCTAssertEqual(partialMixSettings.userEmail, "a@example.com")
        XCTAssertTrue(partialMixSpy.snapshot.saveAuthSessionCalls.isEmpty)
        XCTAssertTrue(events.withLock { $0 }.isEmpty)

        // Matching email corroborates partial local identity safely.
        XCTAssertTrue(
            WorkspaceSyncEngine.legacyAuthImportDecision(
                authHydrationAuthoritative: true,
                existingAuthToken: nil,
                existingCloudAuthToken: nil,
                existingRefreshToken: nil,
                existingUserId: nil,
                existingUserEmail: "a@example.com",
                existingUserDisplayName: "Alice",
                workspaceAuthToken: workspaceJWT,
                workspaceUserId: "user-a",
                workspaceUserEmail: "A@Example.com",
                workspaceUserDisplayName: "Alice"
            ).shouldImportIdentity
        )

        // Display-name-only local identity without matching ID or email cannot corroborate import.
        XCTAssertFalse(
            WorkspaceSyncEngine.legacyAuthImportDecision(
                authHydrationAuthoritative: true,
                existingAuthToken: nil,
                existingCloudAuthToken: nil,
                existingRefreshToken: nil,
                existingUserId: nil,
                existingUserEmail: nil,
                existingUserDisplayName: "Alice",
                workspaceAuthToken: workspaceJWT,
                workspaceUserId: "user-b",
                workspaceUserEmail: nil,
                workspaceUserDisplayName: "Alice"
            ).shouldImportIdentity
        )

        // 4. Unreadable Keychain refuses both import and disk redaction.
        events.withLock { $0.removeAll() }
        let unreadableSpy = KeychainSpyBox(authSessionReadError: errSecInteractionNotAllowed)
        let unreadableSettings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: unreadableSpy.makeAccess()
        )
        let unreadableDecision = await WorkspaceSyncEngine.importLegacyAuthTokenIfPresent(
            from: .init(
                authToken: workspaceJWT,
                userId: "user-b",
                userEmail: "b@example.com",
                userDisplayName: "User B"
            ),
            settingsManager: unreadableSettings,
            redactWorkspaceFiles: {
                events.withLock { $0.append("redact") }
            }
        )
        XCTAssertEqual(unreadableDecision, .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false))
        XCTAssertEqual(unreadableSettings.authHydrationStatus, .unreadable)
        XCTAssertTrue(events.withLock { $0 }.isEmpty)
    }

    @MainActor
    func testUnreadableWebhookSecretDefersDeliveryWithoutUnsignedHTTPAttemptAndRecoversOnRetry() async {
        let origWebhookSecret = Defaults[.meetingWebhookSecret]
        let origWebhookEnabled = Defaults[.meetingWebhookEnabled]
        defer {
            Defaults[.meetingWebhookSecret] = origWebhookSecret
            Defaults[.meetingWebhookEnabled] = origWebhookEnabled
        }

        Defaults[.meetingWebhookSecret] = ""
        Defaults[.meetingWebhookEnabled] = true

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("webhook-outbox-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let spy = KeychainSpyBox(
            legacyValues: [SettingsManager.meetingWebhookSecretKey: "whsec_keychain_only"],
            valueReadError: errSecInteractionNotAllowed
        )
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: spy.makeAccess()
        )

        StubWebhookURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubWebhookURLProtocol.self]
        let session = URLSession(configuration: config)
        let outbox = MeetingWebhookOutbox(fileURL: tempFile)
        let sender = MeetingWebhookSender(outbox: outbox, urlSession: session)
        sender.configure(secretProvider: {
            await settings.resolveMeetingWebhookSecret()
        })

        let payload = MeetingWebhookSender.MeetingPayload(
            event: "meeting.completed",
            deliveryId: UUID().uuidString,
            generatedAt: "2026-11-26T00:00:00Z",
            meeting: .init(
                meetingId: UUID().uuidString,
                title: "Webhook Deferral Check",
                startedAt: "2026-11-26T00:00:00Z",
                endedAt: "2026-11-26T00:05:00Z",
                scheduledStartAt: nil,
                scheduledEndAt: nil,
                durationSeconds: 300,
                wordCount: 42,
                detectedApp: nil,
                calendarEventId: nil,
                organizer: nil,
                attendees: [],
                conferencingURL: nil,
                calendarName: nil,
                recordingOrigin: "manual",
                notes: nil,
                postMeetingNotes: nil,
                summary: nil,
                markdownPath: nil,
                audioPath: nil
            ),
            transcript: nil,
            fullTranscript: nil
        )
        let envelope = MeetingWebhookOutbox.Envelope(
            id: UUID(),
            event: payload.event,
            webhookURL: "https://example.com/hook",
            payload: payload,
            createdAt: Date(),
            state: .pending,
            attempts: 0,
            lastError: nil,
            lastStatusCode: nil,
            lastAttemptAt: nil,
            nextAttemptAt: Date()
        )
        _ = await outbox.enqueue(envelope)

        // With Keychain unreadable, zero HTTP requests issue and envelope stays pending at attempt 0.
        await sender.deliver(envelope)
        XCTAssertTrue(StubWebhookURLProtocol.requests.isEmpty)
        let deferred = await outbox.recent().first
        XCTAssertEqual(deferred?.state, .pending)
        XCTAssertEqual(deferred?.attempts, 0)
        XCTAssertNotNil(deferred?.lastError)
        XCTAssertNotNil(deferred?.nextAttemptAt)

        // Once Keychain becomes readable, retry signs the payload with HMAC and delivers cleanly.
        spy.setReadErrors(authSession: nil, value: nil)
        if let deferred {
            await sender.deliver(deferred)
        }
        let sentRequests = StubWebhookURLProtocol.requests
        XCTAssertEqual(sentRequests.count, 1)
        XCTAssertEqual(sentRequests.first?.signatureHeader?.hasPrefix("sha256="), true)
        XCTAssertNotNil(sentRequests.first?.timestampHeader)
        let delivered = await outbox.recent().first
        XCTAssertEqual(delivered?.state, .delivered)
        XCTAssertEqual(delivered?.attempts, 1)
    }

    @MainActor
    func testRejectedWorkspaceTokenPreservesWorkspaceIdentityAcrossForcedExportAndNextLaunchImport() async throws {
        let origAuthToken = Defaults[.authToken]
        let origUserId = Defaults[.userId]
        let origUserEmail = Defaults[.userEmail]
        let origUserDisplayName = Defaults[.userDisplayName]
        defer {
            Defaults[.authToken] = origAuthToken
            Defaults[.userId] = origUserId
            Defaults[.userEmail] = origUserEmail
            Defaults[.userDisplayName] = origUserDisplayName
        }

        Defaults[.authToken] = nil
        Defaults[.userId] = nil
        Defaults[.userEmail] = nil
        Defaults[.userDisplayName] = nil

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-identity-preserve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settingsFile = tempDir.appendingPathComponent("settings.json")

        let workspaceJWT = "eyJhbGciOiJub25lIn0.eyJzdWIiOiJ1c2VyLWIifQ.sig"
        let initialJSON: [String: Any] = [
            "authToken": workspaceJWT,
            "userId": "user-b",
            "userEmail": "b@example.com",
            "userDisplayName": "Bob",
        ]
        let initialData = try JSONSerialization.data(withJSONObject: initialJSON, options: [.prettyPrinted, .sortedKeys])
        try initialData.write(to: settingsFile, options: [.atomic])

        let spy = KeychainSpyBox()
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: spy.makeAccess()
        )
        settings.userId = "user-a"
        settings.userEmail = "a@example.com"
        settings.userDisplayName = "Alice"

        func readPayload(from url: URL) throws -> WorkspaceSyncEngine.LegacyWorkspaceAuthPayload {
            let data = try Data(contentsOf: url)
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return .init(
                authToken: obj["authToken"] as? String,
                userId: obj["userId"] as? String,
                userEmail: obj["userEmail"] as? String,
                userDisplayName: obj["userDisplayName"] as? String
            )
        }

        // Launch 1: local user A vs workspace user B -> refused, token not redacted.
        let launch1Payload = try readPayload(from: settingsFile)
        var redactionCalled = false
        let launch1Decision = await WorkspaceSyncEngine.importLegacyAuthTokenIfPresent(
            from: launch1Payload,
            settingsManager: settings,
            redactWorkspaceFiles: { redactionCalled = true }
        )
        XCTAssertEqual(launch1Decision, .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false))
        XCTAssertFalse(redactionCalled)

        // Forced export of local settings A must NOT replace user-b/b@example.com/Bob while authToken remains on disk.
        let fence = WorkspaceExportFence()
        let gen1 = fence.beginExport()
        let writeResult1 = WorkspaceSyncEngine.writeWorkspaceSettingsOffMain(
            [
                "userId": "user-a",
                "userEmail": "a@example.com",
                "userDisplayName": "Alice",
                "analyticsEnabled": false,
            ],
            dailyWordCounts: [:],
            to: settingsFile,
            exportFence: fence,
            exportGeneration: gen1
        )
        XCTAssertEqual(writeResult1?.succeeded, true)

        let rawAfterExport = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: settingsFile)) as? [String: Any]
        )
        XCTAssertEqual(rawAfterExport["analyticsEnabled"] as? Bool, false)
        XCTAssertEqual(rawAfterExport["authToken"] as? String, workspaceJWT)
        XCTAssertEqual(rawAfterExport["userId"] as? String, "user-b")
        XCTAssertEqual(rawAfterExport["userEmail"] as? String, "b@example.com")
        XCTAssertEqual(rawAfterExport["userDisplayName"] as? String, "Bob")

        // Launch 2: re-import still sees user B alongside token B and refuses cleanly.
        let launch2Payload = try readPayload(from: settingsFile)
        let launch2Decision = await WorkspaceSyncEngine.importLegacyAuthTokenIfPresent(
            from: launch2Payload,
            settingsManager: settings,
            redactWorkspaceFiles: { redactionCalled = true }
        )
        XCTAssertEqual(launch2Decision, .init(authTokenToImport: nil, cloudAuthTokenToImport: nil, shouldImportIdentity: false))
        XCTAssertNil(settings.authToken)
        XCTAssertEqual(settings.userId, "user-a")
        XCTAssertFalse(redactionCalled)

        // Once the legacy token is gone from disk, export updates workspace identity to User A normally.
        var redactedJSON = rawAfterExport
        redactedJSON.removeValue(forKey: "authToken")
        try JSONSerialization.data(withJSONObject: redactedJSON, options: [.prettyPrinted, .sortedKeys])
            .write(to: settingsFile, options: [.atomic])
        let gen2 = fence.beginExport()
        _ = WorkspaceSyncEngine.writeWorkspaceSettingsOffMain(
            [
                "userId": "user-a",
                "userEmail": "a@example.com",
                "userDisplayName": "Alice",
            ],
            dailyWordCounts: [:],
            to: settingsFile,
            exportFence: fence,
            exportGeneration: gen2
        )
        let rawAfterCleanup = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: settingsFile)) as? [String: Any]
        )
        XCTAssertEqual(rawAfterCleanup["userId"] as? String, "user-a")
        XCTAssertEqual(rawAfterCleanup["userEmail"] as? String, "a@example.com")
        XCTAssertEqual(rawAfterCleanup["userDisplayName"] as? String, "Alice")
    }

    @MainActor
    func testCalendarRefreshResultStalenessAndAuthorizationGuard() {
        XCTAssertEqual(
            MeetingListSupport.calendarRefreshDisposition(
                requestGeneration: 4,
                latestGeneration: 4,
                hintsEnabled: true,
                authorizationStatus: .authorized
            ),
            .apply
        )
        XCTAssertEqual(
            MeetingListSupport.calendarRefreshDisposition(
                requestGeneration: 3,
                latestGeneration: 4,
                hintsEnabled: true,
                authorizationStatus: .authorized
            ),
            .ignoreStale
        )
        // Older generation still clears cached events if authorization was revoked or hints disabled.
        XCTAssertEqual(
            MeetingListSupport.calendarRefreshDisposition(
                requestGeneration: 3,
                latestGeneration: 4,
                hintsEnabled: true,
                authorizationStatus: .denied
            ),
            .clear
        )
        XCTAssertEqual(
            MeetingListSupport.calendarRefreshDisposition(
                requestGeneration: 3,
                latestGeneration: 4,
                hintsEnabled: false,
                authorizationStatus: .authorized
            ),
            .clear
        )
        XCTAssertTrue(
            MeetingListSupport.shouldApplyCalendarRefreshResult(
                requestGeneration: 4,
                latestGeneration: 4,
                hintsEnabled: true,
                authorizationStatus: .authorized
            )
        )
        XCTAssertFalse(
            MeetingListSupport.shouldApplyCalendarRefreshResult(
                requestGeneration: 3,
                latestGeneration: 4,
                hintsEnabled: true,
                authorizationStatus: .authorized
            )
        )
        XCTAssertFalse(
            MeetingListSupport.shouldApplyCalendarRefreshResult(
                requestGeneration: 4,
                latestGeneration: 4,
                hintsEnabled: false,
                authorizationStatus: .authorized
            )
        )
        XCTAssertFalse(
            MeetingListSupport.shouldApplyCalendarRefreshResult(
                requestGeneration: 4,
                latestGeneration: 4,
                hintsEnabled: true,
                authorizationStatus: .denied
            )
        )
    }
}

private final class StubWebhookURLProtocol: URLProtocol, @unchecked Sendable {
    struct CapturedRequest: Sendable {
        let url: String
        let signatureHeader: String?
        let timestampHeader: String?
    }

    private static let lock = OSAllocatedUnfairLock(initialState: [CapturedRequest]())

    static func reset() {
        lock.withLock { $0.removeAll() }
    }

    static var requests: [CapturedRequest] {
        lock.withLock { $0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { list in
            list.append(
                CapturedRequest(
                    url: request.url?.absoluteString ?? "",
                    signatureHeader: request.value(forHTTPHeaderField: "X-Resonant-Signature"),
                    timestampHeader: request.value(forHTTPHeaderField: "X-Resonant-Timestamp")
                )
            )
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com/hook")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
