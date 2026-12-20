@preconcurrency import AVFoundation
import CryptoKit
import os
import XCTest
@testable import Resonant

final class MeetingTranscriptionEngineTests: XCTestCase {
    func testExplicitTranscriptionLanguageBuildsMeetingLocale() {
        let locale = MeetingTranscriptionEngine.locale(forTranscriptionLanguage: "sv")

        XCTAssertEqual(locale.identifier, "sv")
        XCTAssertEqual(locale.language.languageCode?.identifier, "sv")
    }

    func testAutomaticTranscriptionLanguageUsesCurrentLocale() {
        let locale = MeetingTranscriptionEngine.locale(forTranscriptionLanguage: "auto")

        XCTAssertEqual(locale.identifier, Locale.current.identifier)
    }

    func testMeetingImportLocaleUsesExplicitTranscriptionLanguageResolver() {
        let locale = MeetingTranscriptionEngine.locale(forTranscriptionLanguage: "de")

        XCTAssertEqual(locale.identifier, "de")
        XCTAssertEqual(locale.language.languageCode?.identifier, "de")
    }

    func testMeetingTranscriberRepairsFragmentedWords() {
        let result = MeetingStreamingTranscriber.normalizeTranscribedText(
            " please fix the t rans format i on bug "
        )

        XCTAssertEqual(result, "please fix the transformation bug")
    }

    func testMeetingTranscriberRepairsCollapsedRuns() {
        let result = MeetingStreamingTranscriber.normalizeTranscribedText(
            " Iproposeditto "
        )

        XCTAssertEqual(result, "I proposed it to")
    }

    func testOnlineCallMicSpeakerIgnoresBackendDiarizationLabels() {
        let resolved = MeetingStreamingTranscriber.resolvedSpeaker(
            configuredSpeaker: .you,
            segmentSpeaker: .participant(id: "SPEAKER_1")
        )

        XCTAssertEqual(resolved, .you)
    }

    func testOnlineCallSystemSpeakerIgnoresBackendDiarizationLabels() {
        let resolved = MeetingStreamingTranscriber.resolvedSpeaker(
            configuredSpeaker: .them,
            segmentSpeaker: .participant(id: "SPEAKER_0")
        )

        XCTAssertEqual(resolved, .them)
    }

    func testRoomModePreservesBackendDiarizationLabels() {
        let resolved = MeetingStreamingTranscriber.resolvedSpeaker(
            configuredSpeaker: .participant(id: "SPEAKER_0"),
            segmentSpeaker: .participant(id: "SPEAKER_2")
        )

        XCTAssertEqual(resolved, .participant(id: "SPEAKER_2"))
    }

    func testAttachedDiarizerSplitsTheFixedThemChannel() {
        let resolved = MeetingStreamingTranscriber.resolvedSpeaker(
            configuredSpeaker: .them,
            segmentSpeaker: .participant(id: "deepgram:0"),
            diarizer: StubAttributor(answer: .participant(id: "SPEAKER_2")),
            start: 0,
            end: 1
        )
        XCTAssertEqual(resolved, .participant(id: "SPEAKER_2"))
    }

    func testFixedChannelWithoutDiarizerKeepsItsLabel() {
        let resolved = MeetingStreamingTranscriber.resolvedSpeaker(
            configuredSpeaker: .them,
            segmentSpeaker: .participant(id: "deepgram:0"),
            diarizer: nil,
            start: 0,
            end: 1
        )
        XCTAssertEqual(resolved, .them)
    }

    func testRoomModeStillPrefersBackendLabelsOverDiarizer() {
        let resolved = MeetingStreamingTranscriber.resolvedSpeaker(
            configuredSpeaker: .participant(id: "SPEAKER_0"),
            segmentSpeaker: .participant(id: "deepgram:1"),
            diarizer: StubAttributor(answer: .participant(id: "SPEAKER_3")),
            start: 0,
            end: 1
        )
        XCTAssertEqual(resolved, .participant(id: "deepgram:1"))
    }

    func testDeepgramActionRequestUsesConvexProxyAndBase64Audio() throws {
        let requestBody = try MeetingDeepgramBackend.actionRequestBody(
            userID: "user123",
            audioData: Data([1, 2, 3]),
            languageCode: "de"
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
        let args = try XCTUnwrap(json["args"] as? [String: Any])

        XCTAssertEqual(json["path"] as? String, "meetingTranscription:transcribeDeepgram")
        XCTAssertEqual(args["userId"] as? String, "user123")
        XCTAssertEqual(args["audioBase64"] as? String, Data([1, 2, 3]).base64EncodedString())
        XCTAssertEqual(args["language"] as? String, "de")
        XCTAssertEqual(args["diarize"] as? Bool, true)
        XCTAssertEqual(args["utterances"] as? Bool, true)
    }

    func testDeepgramWAVDataUses16kMonoPCMHeader() {
        let data = MeetingDeepgramBackend.wavData(from: [-1, 0, 1])

        XCTAssertEqual(String(data: data[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: data[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: data[12..<16], encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: data[36..<40], encoding: .ascii), "data")
        XCTAssertEqual(data.count, 44 + 6)
        XCTAssertEqual(data.littleEndianUInt16(at: 20), 1)
        XCTAssertEqual(data.littleEndianUInt16(at: 22), 1)
        XCTAssertEqual(data.littleEndianUInt32(at: 24), 16_000)
        XCTAssertEqual(data.littleEndianUInt16(at: 34), 16)
        XCTAssertEqual(data.littleEndianUInt32(at: 40), 6)
        XCTAssertEqual(Int16(bitPattern: data.littleEndianUInt16(at: 44)), Int16.min)
        XCTAssertEqual(Int16(bitPattern: data.littleEndianUInt16(at: 46)), 0)
        XCTAssertEqual(Int16(bitPattern: data.littleEndianUInt16(at: 48)), Int16.max)
    }

    func testDeepgramTranscriptDecodesConvexActionValue() throws {
        let json = """
        {
          "status": "success",
          "value": {
            "text": "  We should ship the Deepgram option.  ",
            "durationMs": 123
          }
        }
        """.data(using: .utf8)!

        let transcript = try MeetingDeepgramBackend.transcript(fromConvexData: json)

        XCTAssertEqual(transcript, "We should ship the Deepgram option.")
    }

    func testDeepgramSegmentsDecodeConvexUtterances() throws {
        let json = """
        {
          "status": "success",
          "value": {
            "text": "Alice opens. Bob replies.",
            "utterances": [
              {
                "text": "  Alice opens.  ",
                "speaker": 0,
                "start": 0.12,
                "end": 1.4
              },
              {
                "transcript": "Bob replies.",
                "speaker": "SPEAKER_1",
                "start": 1.5,
                "end": 2.7
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let segments = try MeetingDeepgramBackend.transcriptionSegments(fromConvexData: json)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, "Alice opens.")
        XCTAssertEqual(segments[0].speaker, .participant(id: "SPEAKER_0"))
        XCTAssertEqual(try XCTUnwrap(segments[0].startOffset), 0.12, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(segments[0].endOffset), 1.4, accuracy: 0.001)
        XCTAssertEqual(segments[1].text, "Bob replies.")
        XCTAssertEqual(segments[1].speaker, .participant(id: "SPEAKER_1"))
        XCTAssertEqual(try XCTUnwrap(segments[1].startOffset), 1.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(segments[1].endOffset), 2.7, accuracy: 0.001)
    }

    func testDeepgramSegmentsGroupSpeakerWordsFromNestedResults() throws {
        let json = """
        {
          "status": "success",
          "value": {
            "results": {
              "channels": [
                {
                  "alternatives": [
                    {
                      "transcript": "Alice starts. Bob answers.",
                      "words": [
                        {
                          "punctuated_word": "Alice",
                          "start": 0.1,
                          "end": 0.4,
                          "speaker": 0
                        },
                        {
                          "punctuated_word": "starts.",
                          "start": 0.4,
                          "end": 0.8,
                          "speaker": 0
                        },
                        {
                          "punctuated_word": "Bob",
                          "start": 0.9,
                          "end": 1.2,
                          "speaker": 1
                        },
                        {
                          "punctuated_word": "answers.",
                          "start": 1.2,
                          "end": 1.8,
                          "speaker": 1
                        }
                      ]
                    }
                  ]
                }
              ]
            }
          }
        }
        """.data(using: .utf8)!

        let segments = try MeetingDeepgramBackend.transcriptionSegments(fromConvexData: json)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].text, "Alice starts.")
        XCTAssertEqual(segments[0].speaker, .participant(id: "SPEAKER_0"))
        XCTAssertEqual(try XCTUnwrap(segments[0].startOffset), 0.1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(segments[0].endOffset), 0.8, accuracy: 0.001)
        XCTAssertEqual(segments[1].text, "Bob answers.")
        XCTAssertEqual(segments[1].speaker, .participant(id: "SPEAKER_1"))
        XCTAssertEqual(try XCTUnwrap(segments[1].startOffset), 0.9, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(segments[1].endOffset), 1.8, accuracy: 0.001)
    }

    @MainActor
    func testDeepgramMeetingBackendStaysHiddenUntilBackendProxyShips() {
        XCTAssertTrue(ProGating.isProOnlyMeetingBackend(.deepgram))
        XCTAssertFalse(MeetingBackendKind.deepgram.isAvailable)
    }

    func testDrainTranscriberTasksFlushesCleanlyWithinBudgetAndBoundsHungTask() async {
        let flushed = OSAllocatedUnfairLock(initialState: false)
        let fastTask = Task.detached {
            try? await Task.sleep(for: .milliseconds(25))
            flushed.withLock { $0 = true }
        }
        let cleanDrain = await MeetingTranscriptionEngine.drainTranscriberTasks(
            [fastTask],
            flushTimeout: .seconds(1),
            cancelGrace: .milliseconds(100)
        )
        XCTAssertTrue(cleanDrain.completedCleanly)
        XCTAssertFalse(cleanDrain.timedOutDuringFlush)
        XCTAssertTrue(cleanDrain.allTasksExited)
        XCTAssertTrue(flushed.withLock { $0 })

        let hungGate = DispatchSemaphore(value: 0)
        let hungTask = Task.detached {
            // Simulate a non-cooperative blocking call that ignores Task cancellation.
            _ = hungGate.wait(timeout: .now() + .seconds(5))
        }
        let clock = ContinuousClock()
        let start = clock.now
        let hungDrain = await MeetingTranscriptionEngine.drainTranscriberTasks(
            [hungTask],
            flushTimeout: .milliseconds(60),
            cancelGrace: .milliseconds(60)
        )
        let elapsed = start.duration(to: clock.now)
        hungGate.signal()
        XCTAssertFalse(hungDrain.completedCleanly)
        XCTAssertTrue(hungDrain.timedOutDuringFlush)
        XCTAssertFalse(hungDrain.allTasksExited)
        let elapsedMs = Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
        XCTAssertLessThan(elapsedMs, 1_500)
    }

    func testDecodeAudioFileDecodesFull48kHzRecordingAndSupportsEarlyCancellation() async throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("decode-48k-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        do {
            let file = try AVAudioFile(forWriting: wavURL, settings: format.settings)
            let framesPerSecond = AVAudioFrameCount(48_000)
            let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerSecond))
            chunk.frameLength = framesPerSecond
            let ptr = try XCTUnwrap(chunk.floatChannelData?[0])
            for i in 0..<Int(framesPerSecond) {
                ptr[i] = 0.05 * Float(sin(2.0 * Double.pi * 220.0 * Double(i) / 48_000.0))
            }
            for _ in 0..<5 {
                try file.write(from: chunk)
            }
        }

        let stream = try MeetingRecorderManager.decodeAudioFileThrowing(url: wavURL)
        var totalDecodedFrames = 0
        for try await buffer in stream {
            totalDecodedFrames += Int(buffer.frameLength)
        }
        XCTAssertEqual(totalDecodedFrames, 80_000, accuracy: 512)

        // Early break cancels background decode task cleanly.
        let partialStream = try MeetingRecorderManager.decodeAudioFileThrowing(url: wavURL)
        var partialFrames = 0
        for try await buffer in partialStream {
            partialFrames += Int(buffer.frameLength)
            break
        }
        XCTAssertGreaterThan(partialFrames, 0)
    }

    func testDecodeAudioFilePullBasedBackpressureAndFullParity() async throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("decode-48k-pull-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        do {
            let file = try AVAudioFile(forWriting: wavURL, settings: format.settings)
            let framesPerSecond = AVAudioFrameCount(48_000)
            let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerSecond))
            chunk.frameLength = framesPerSecond
            let ptr = try XCTUnwrap(chunk.floatChannelData?[0])
            for i in 0..<Int(framesPerSecond) {
                ptr[i] = 0.05 * Float(sin(2.0 * Double.pi * 220.0 * Double(i) / 48_000.0))
            }
            for _ in 0..<10 {
                try file.write(from: chunk)
            }
        }

        let sourceReadCount = OSAllocatedUnfairLock(initialState: 0)
        let slowStream = try MeetingRecorderManager.decodeAudioFileThrowing(
            url: wavURL,
            onReadForTesting: {
                sourceReadCount.withLock { $0 += 1 }
            }
        )
        var iterator = slowStream.makeAsyncIterator()
        let firstBuffer = try await iterator.next()
        let firstBufferFrames = Int(try XCTUnwrap(firstBuffer).frameLength)
        let readsAfterFirstNext = sourceReadCount.withLock { $0 }
        try? await Task.sleep(for: .milliseconds(50))
        let readsAfterPause = sourceReadCount.withLock { $0 }
        XCTAssertGreaterThan(firstBufferFrames, 0)
        XCTAssertLessThan(firstBufferFrames, 4_000)
        XCTAssertEqual(readsAfterPause, readsAfterFirstNext, "Pull-based decoder must not read ahead while consumer is paused")
        XCTAssertLessThanOrEqual(readsAfterFirstNext, 2)

        let secondBuffer = try await iterator.next()
        XCTAssertNotNil(secondBuffer)
        let readsAfterSecondNext = sourceReadCount.withLock { $0 }
        XCTAssertGreaterThanOrEqual(readsAfterSecondNext, readsAfterPause + 1)

        // Two independent full decodes produce identical frame counts and byte-exact PCM SHA256 digests.
        func decodeDigestAndFrames() async throws -> (Int, Data) {
            let stream = try MeetingRecorderManager.decodeAudioFileThrowing(url: wavURL)
            var frames = 0
            var hash = SHA256()
            for try await buffer in stream {
                frames += Int(buffer.frameLength)
                if let ptr = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                    hash.update(data: Data(bytes: ptr, count: Int(buffer.frameLength) * MemoryLayout<Float>.size))
                }
            }
            return (frames, Data(hash.finalize()))
        }

        let run1 = try await decodeDigestAndFrames()
        let run2 = try await decodeDigestAndFrames()
        XCTAssertEqual(run1.0, 160_000, accuracy: 512)
        XCTAssertEqual(run1.0, run2.0)
        XCTAssertEqual(run1.1, run2.1)
    }

    func testSpeakerDiarizerConcurrentFeedQueryAndCleanupIsSafe() async {
        let modelBackend = ConcurrencyCheckingDiarizerBackend()
        let diarizer = MeetingSpeakerDiarizer(backend: modelBackend)
        let enrollOK = try? diarizer.enrollLocalUserVoice(samples: [Float](repeating: 0.01, count: 1_600))
        XCTAssertEqual(enrollOK, true)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    diarizer.feedAudio([Float](repeating: 0.01, count: 1_600))
                    _ = diarizer.dominantMeetingSpeaker(from: 0, to: 1, fallback: .them)
                    _ = diarizer.speakerProbabilities(from: 0, to: 1)
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(5))
                diarizer.cleanup()
            }
        }

        XCTAssertFalse(modelBackend.sawConcurrentAccess)
        XCTAssertGreaterThan(modelBackend.addAudioCalls, 0)
        XCTAssertEqual(modelBackend.cleanupCalls, 1)
        XCTAssertNil(diarizer.dominantSpeaker(from: 0, to: 1))
        XCTAssertTrue(diarizer.speakerProbabilities(from: 0, to: 1).isEmpty)
    }

    @MainActor
    func testEndSessionWaitsForDelayedFinalSegmentBeforeClosingWriter() async throws {
        let writer = try MeetingSessionWriter(sessionID: UUID())
        let manager = MeetingRecorderManager()
        let engine = MeetingTranscriptionEngine()

        let backend = TestControllableBackend()
        XCTAssertTrue(manager.configureForStopTesting(writer: writer, engine: engine))
        engine.configureForTeardownTesting(micBackend: backend)
        let utteranceHandler = engine.makeUtteranceHandlerForTesting(channel: .mic)
        let task = Task.detached {
            // Delay longer than the old 2s budget? No — prove finalize waits for delayed segment cleanly without truncating or cancelling.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let segments = try? await backend.transcribeSegments([Float](repeating: 0.1, count: 1_600), locale: Locale(identifier: "en"))
            for seg in segments ?? [] {
                await utteranceHandler(MeetingTranscribedSegment(text: seg.text, speaker: .you, start: 1.0, end: 2.0))
            }
        }
        engine.configureForTeardownTesting(micBackend: backend, micTranscriberTask: task)

        var endedSession: CompletedMeetingSession?
        var warnings: [String] = []
        manager.onSessionEnded = { completed in
            endedSession = completed
        }
        manager.onWarning = { message in
            warnings.append(message)
        }

        await manager.endSession()

        let completed = try XCTUnwrap(endedSession)
        XCTAssertEqual(completed.utterances.map(\.text), ["Delayed final segment"])
        XCTAssertEqual(warnings, [])
        let writerUtterances = await writer.recordedUtterances
        XCTAssertEqual(writerUtterances.map(\.text), ["Delayed final segment"])
        XCTAssertTrue(backend.didTearDown)
        await writer.deleteFile()
    }

    @MainActor
    func testEndSessionWarnsOnIncompleteTranscriptAndDefersBackendTeardown() async throws {
        let writer = try MeetingSessionWriter(sessionID: UUID())
        let manager = MeetingRecorderManager()
        let engine = MeetingTranscriptionEngine()

        let hungGate = DispatchSemaphore(value: 0)
        let backend = TestControllableBackend(textToReturn: "Recovered earlier")
        XCTAssertTrue(manager.configureForStopTesting(writer: writer, engine: engine))
        engine.configureForTeardownTesting(micBackend: backend)
        let firstUtteranceDelivered = expectation(description: "first utterance emitted")
        let utteranceHandler = engine.makeUtteranceHandlerForTesting(channel: .mic)
        let task = Task.detached {
            await utteranceHandler(MeetingTranscribedSegment(text: "First utterance", speaker: .you, start: 0, end: 1))
            firstUtteranceDelivered.fulfill()
            // Simulate a non-cooperative blocking call inside ASR backend.
            _ = hungGate.wait(timeout: .now() + .seconds(5))
        }
        engine.configureForTeardownTesting(micBackend: backend, micTranscriberTask: task)
        manager.finalizeTeardownPolicyForTesting = .finalize(
            flushTimeout: .milliseconds(40),
            cancelGrace: .milliseconds(40)
        )

        var endedSession: CompletedMeetingSession?
        var warnings: [String] = []
        manager.onSessionEnded = { completed in
            endedSession = completed
        }
        manager.onWarning = { message in
            warnings.append(message)
        }

        await fulfillment(of: [firstUtteranceDelivered], timeout: 2)
        await manager.endSession()

        let completed = try XCTUnwrap(endedSession)
        XCTAssertEqual(completed.utterances.map(\.text), ["First utterance"])
        XCTAssertTrue(warnings.contains(where: { $0.contains("incomplete") }))
        XCTAssertFalse(backend.didTearDown, "Backend must remain alive until hung transcriber task exits")

        hungGate.signal()
        let torndown = await backend.waitForTearDown(timeoutSeconds: 2.0)
        XCTAssertTrue(torndown)
        await writer.deleteFile()
    }

    @available(macOS 14.2, *)
    @MainActor
    func testSystemCaptureRestartPreservesChannelSampleClock() async throws {
        let engine = MeetingTranscriptionEngine()
        let backend = TestControllableBackend()
        let initialCapture = TestSystemCaptureController()
        let restartedCapture = TestSystemCaptureController()
        let vad = FixedSpeechVADProvider()

        let (initialStream, initialContinuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        initialCapture.onStop = {
            initialContinuation.finish()
        }
        let samplesIngested = expectation(description: "initial stream ingested 16k samples")
        let ingestedTotal = OSAllocatedUnfairLock(initialState: 0)
        let initialTranscriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en"),
            language: "en",
            vadProvider: vad,
            speaker: .them,
            channelLabel: "system-initial",
            initialSampleOffset: 0,
            onAudioSamples: { samples, _ in
                let shouldFulfill = ingestedTotal.withLock { total -> Bool in
                    let prev = total
                    total += samples.count
                    return prev < 16_000 && total >= 16_000
                }
                if shouldFulfill {
                    samplesIngested.fulfill()
                }
            }
        ) { _ in }
        let initialTask = Task.detached {
            await initialTranscriber.run(stream: initialStream)
        }

        let oneSecondFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        let oneSecondBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: oneSecondFormat, frameCapacity: 16_000))
        oneSecondBuffer.frameLength = 16_000
        initialContinuation.yield(oneSecondBuffer)
        await fulfillment(of: [samplesIngested], timeout: 2)

        engine.configureForSystemCaptureRestartTesting(
            systemCaptureFactory: { restartedCapture },
            backend: backend,
            vadProvider: vad,
            initialCapture: initialCapture,
            initialTranscriber: initialTranscriber,
            initialTranscriberTask: initialTask
        )

        await engine.triggerSystemCaptureRestartForTesting(scope: .device(nil))

        XCTAssertTrue(initialCapture.stopCalled)
        let restartedTranscriber = try XCTUnwrap(engine.systemTranscriberForTesting)
        XCTAssertEqual(restartedTranscriber.initialSampleOffset, 16_000)
        XCTAssertGreaterThanOrEqual(restartedTranscriber.ingestedSampleCount, 16_000)

        _ = await engine.teardown(policy: .discard())
    }

    @available(macOS 14.2, *)
    @MainActor
    func testSystemCaptureRestartRetainsHungTranscriberBlocksBackendReuseAndDefersTeardown() async throws {
        let engine = MeetingTranscriptionEngine()
        engine.restartDrainFlushTimeoutForTesting = .milliseconds(30)
        engine.restartDrainCancelGraceForTesting = .milliseconds(30)
        let backend = TestControllableBackend()
        let initialCapture = TestSystemCaptureController()
        let replacementCapture = TestSystemCaptureController()
        let vad = FixedSpeechVADProvider()

        let hungGate = DispatchSemaphore(value: 0)
        let hungEntered = expectation(description: "hung system transcriber entered")
        let hungTask = Task.detached {
            hungEntered.fulfill()
            _ = hungGate.wait(timeout: .now() + 5)
        }
        await fulfillment(of: [hungEntered], timeout: 2)

        var warnings: [String] = []
        var silentReasons: [MeetingSystemAudioIssueReason] = []
        engine.onWarning = { warnings.append($0) }
        engine.onSystemAudioSilent = { silentReasons.append($0) }
        engine.configureForSystemCaptureRestartTesting(
            systemCaptureFactory: { replacementCapture },
            backend: backend,
            vadProvider: vad,
            initialCapture: initialCapture,
            initialTranscriber: nil,
            initialTranscriberTask: hungTask
        )

        await engine.triggerSystemCaptureRestartForTesting(scope: .device(nil))

        XCTAssertTrue(initialCapture.stopCalled)
        XCTAssertEqual(replacementCapture.bufferStreamCallCount, 0)
        XCTAssertEqual(engine.lingeringSystemTranscriberTaskCountForTesting, 1)
        XCTAssertNil(engine.systemTranscriberTaskForTesting)
        XCTAssertEqual(silentReasons, [.captureFailed])
        XCTAssertFalse(warnings.isEmpty)

        // Subsequent restart attempt must also refuse to reuse the backend while the task lingers.
        await engine.triggerSystemCaptureRestartForTesting(scope: .device(nil))
        XCTAssertEqual(replacementCapture.bufferStreamCallCount, 0)

        let report = await engine.teardown(policy: .finalize(flushTimeout: .milliseconds(30), cancelGrace: .milliseconds(30)))
        XCTAssertFalse(report.completedCleanly)
        XCTAssertFalse(report.allTranscriberTasksExited)
        XCTAssertFalse(backend.didTearDown, "Backend must remain alive until lingering restart task exits")

        hungGate.signal()
        let torndown = await backend.waitForTearDown(timeoutSeconds: 2.0)
        XCTAssertTrue(torndown)
    }

    func testMeetingStreamingTranscriberFlushesPartialVADTailAtStreamEnd() async throws {
        let backend = TestControllableBackend()
        let vad = SpeechStartOnFirstChunkVADProvider()
        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream()
        let transcriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en"),
            language: "en",
            vadProvider: vad,
            speaker: .you,
            channelLabel: "tail-test"
        ) { _ in }

        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        // Two full 4,096-sample VAD chunks plus a 2,000-sample partial tail (= 10,192 > 8,000 minSpeechSamples).
        for count in [4_096, 4_096, 2_000] {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            continuation.yield(buffer)
        }
        continuation.finish()

        await transcriber.run(stream: stream)

        XCTAssertEqual(backend.transcribedSampleCounts, [10_192])
    }

    @available(macOS 14.2, *)
    @MainActor
    func testSystemCaptureRestartRacingWithTeardownStopsReplacementCapture() async throws {
        let engine = MeetingTranscriptionEngine()
        let backend = TestControllableBackend()
        let initialCapture = TestSystemCaptureController()
        let replacementCapture = TestSystemCaptureController()
        let vad = FixedSpeechVADProvider()

        let enteredReplacementOpen = expectation(description: "entered replacement bufferStream")
        replacementCapture.onBufferStreamEntered = { enteredReplacementOpen.fulfill() }
        replacementCapture.suspendBufferStream = true

        let initialTranscriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en"),
            language: "en",
            vadProvider: vad,
            speaker: .them,
            channelLabel: "system-initial",
            initialSampleOffset: 0
        ) { _ in }
        let initialTask = Task.detached {
            await initialTranscriber.run(stream: AsyncStream { $0.finish() })
        }

        engine.configureForSystemCaptureRestartTesting(
            systemCaptureFactory: { replacementCapture },
            backend: backend,
            vadProvider: vad,
            initialCapture: initialCapture,
            initialTranscriber: initialTranscriber,
            initialTranscriberTask: initialTask
        )

        let restartTask = Task {
            await engine.triggerSystemCaptureRestartForTesting(scope: .device(nil))
        }
        await fulfillment(of: [enteredReplacementOpen], timeout: 2)

        let teardownTask = Task {
            await engine.teardown(policy: .discard())
        }
        try? await Task.sleep(for: .milliseconds(30))
        replacementCapture.resumeBufferStream()

        await restartTask.value
        _ = await teardownTask.value

        XCTAssertTrue(replacementCapture.stopCalled)
        XCTAssertNil(engine.activeSystemCaptureForTesting)
        XCTAssertNil(engine.systemTranscriberTaskForTesting)
    }

    @MainActor
    func testImportAudioFileFailsOnMidFileDecodeErrorAfterYieldingValidBuffer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImportDecodeErrorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appendingPathComponent("corrupt-midstream.wav")
        try Data("stub".utf8).write(to: wavURL)

        let reader = try CorruptMidStreamAudioReader(sampleRate: 48_000)
        let manager = MeetingRecorderManager()
        manager.importOverridesForTesting = MeetingRecorderManager.ImportPipelineOverrides(
            makeBackend: { _ in TestControllableBackend() },
            makeVAD: { FixedSpeechVADProvider() },
            decodeAudio: { _ in
                MeetingRecorderManager.decodeAudioFileThrowing(source: reader)
            },
            audioDuration: { _ in 5.0 },
            makeDiarizer: { _ in nil }
        )

        var startedCount = 0
        var endedCount = 0
        var errors: [String] = []
        manager.onSessionStarted = { _ in startedCount += 1 }
        manager.onSessionEnded = { _ in endedCount += 1 }
        manager.onError = { message in errors.append(message) }

        let ok = await manager.importAudioFile(url: wavURL)

        XCTAssertFalse(ok)
        XCTAssertEqual(startedCount, 1)
        XCTAssertEqual(endedCount, 0)
        XCTAssertFalse(errors.isEmpty)
        XCTAssertEqual(reader.readCount, 2)
    }

    @available(macOS 14.2, *)
    @MainActor
    func testTeardownStopsMicCaptureBeforeAwaitingInFlightSystemRestart() async {
        let engine = MeetingTranscriptionEngine()
        engine.restartDrainFlushTimeoutForTesting = .seconds(5)
        engine.restartDrainCancelGraceForTesting = .milliseconds(50)
        let backend = TestControllableBackend()
        let initialCapture = TestSystemCaptureController()
        let replacementCapture = TestSystemCaptureController()
        let vad = FixedSpeechVADProvider()
        let micSource = TestMicCaptureSource()

        let stopGate = DispatchSemaphore(value: 0)
        let initialEntered = expectation(description: "initial transcriber waiting")
        let initialTask = Task.detached {
            initialEntered.fulfill()
            _ = stopGate.wait(timeout: .now() + 5)
        }
        await fulfillment(of: [initialEntered], timeout: 2)

        let oldStopCalled = expectation(description: "initial capture stopped")
        initialCapture.onStop = { oldStopCalled.fulfill() }

        engine.configureForSystemCaptureRestartTesting(
            systemCaptureFactory: { replacementCapture },
            backend: backend,
            vadProvider: vad,
            initialCapture: initialCapture,
            initialTranscriber: nil,
            initialTranscriberTask: initialTask,
            micCaptureSource: micSource
        )

        let restartTask = Task {
            await engine.triggerSystemCaptureRestartForTesting(scope: .device(nil))
        }
        await fulfillment(of: [oldStopCalled], timeout: 2)

        let teardownTask = Task {
            await engine.teardown(policy: .finalize(flushTimeout: .milliseconds(50), cancelGrace: .milliseconds(50)))
        }
        // Let teardown reach its first await so mic capture stops immediately even
        // while the system restart drain is still unwinding.
        for _ in 0..<20 where !micSource.stopCalled {
            await Task.yield()
        }
        XCTAssertTrue(micSource.stopCalled)
        XCTAssertFalse(initialTask.isCancelled)

        stopGate.signal()
        await restartTask.value
        _ = await teardownTask.value
        XCTAssertEqual(replacementCapture.bufferStreamCallCount, 0)
    }

    @available(macOS 14.2, *)
    @MainActor
    func testSystemCaptureRestartFlushTimeoutMarksTeardownTruncated() async throws {
        let engine = MeetingTranscriptionEngine()
        engine.restartDrainFlushTimeoutForTesting = .milliseconds(25)
        engine.restartDrainCancelGraceForTesting = .seconds(2)
        let backend = TestControllableBackend()
        let initialCapture = TestSystemCaptureController()
        let replacementCapture = TestSystemCaptureController()
        let vad = FixedSpeechVADProvider()

        let taskEntered = expectation(description: "slow system transcriber entered")
        let taskExited = expectation(description: "slow system transcriber exited after cancellation")
        let slowTask = Task.detached {
            taskEntered.fulfill()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(10))
            }
            try? await Task.sleep(for: .milliseconds(50))
            taskExited.fulfill()
        }
        await fulfillment(of: [taskEntered], timeout: 2)

        engine.configureForSystemCaptureRestartTesting(
            systemCaptureFactory: { replacementCapture },
            backend: backend,
            vadProvider: vad,
            initialCapture: initialCapture,
            initialTranscriber: nil,
            initialTranscriberTask: slowTask
        )

        await engine.triggerSystemCaptureRestartForTesting(scope: .device(nil))
        await fulfillment(of: [taskExited], timeout: 2)
        // Restart succeeded after cancelling the timed-out previous transcriber.
        XCTAssertEqual(replacementCapture.bufferStreamCallCount, 1)

        let report = await engine.teardown(policy: .finalize(flushTimeout: .milliseconds(200), cancelGrace: .milliseconds(200)))
        XCTAssertTrue(report.allTranscriberTasksExited)
        XCTAssertFalse(report.completedCleanly)
        XCTAssertTrue(report.didTruncateTranscript)
    }

    func testStreamingTranscriberThrowingStreamPreservesDecoderBackpressureWhenVADStalls() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImportBackpressureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavURL = tempDir.appendingPathComponent("long-import.wav")
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        do {
            let file = try AVAudioFile(
                forWriting: wavURL,
                settings: format.settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            chunk.frameLength = 16_000
            if let ch = chunk.floatChannelData?[0] {
                for i in 0..<16_000 { ch[i] = Float(sin(Double(i) * 0.01)) * 0.1 }
            }
            for _ in 0..<10 {
                try file.write(from: chunk)
            }
        }

        let sourceReadCount = OSAllocatedUnfairLock(initialState: 0)
        let slowStream = try MeetingRecorderManager.decodeAudioFileThrowing(
            url: wavURL,
            onReadForTesting: {
                sourceReadCount.withLock { $0 += 1 }
            }
        )
        let vadProvider = StallingOnceVADProvider()
        let backend = TestControllableBackend()
        let transcriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en_US"),
            vadProvider: vadProvider,
            speaker: .participant(id: "SPEAKER_0")
        ) { _ in }

        let runTask = Task {
            try await transcriber.run(throwingStream: slowStream)
        }
        await vadProvider.waitUntilStalled()
        let readsWhileStalled = sourceReadCount.withLock { $0 }
        try? await Task.sleep(for: .milliseconds(50))
        let readsAfterPause = sourceReadCount.withLock { $0 }

        XCTAssertLessThanOrEqual(readsWhileStalled, 4)
        XCTAssertEqual(readsAfterPause, readsWhileStalled, "Throwing import stream must not buffer ahead while VAD stalls")

        vadProvider.resume()
        try await runTask.value
        let totalReads = sourceReadCount.withLock { $0 }
        XCTAssertGreaterThanOrEqual(totalReads, 18)
    }

    func testStreamingTranscriberThrowingStreamIsLosslessPastLiveQueueCapacityUnderSlowBackend() async throws {
        let segmentCount = 65
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        let bufferStream = AsyncThrowingStream<AVAudioPCMBuffer, Error> { continuation in
            let framesPerSegment: AVAudioFrameCount = 4 * 4096
            for _ in 0..<segmentCount {
                guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerSegment) else {
                    continuation.finish()
                    return
                }
                buf.frameLength = framesPerSegment
                if let ptr = buf.floatChannelData?[0] {
                    for idx in 0..<Int(framesPerSegment) {
                        ptr[idx] = 0.1
                    }
                }
                continuation.yield(buf)
            }
            continuation.finish()
        }

        let backend = SequencedSlowBackend()
        let emittedLock = OSAllocatedUnfairLock(initialState: [String]())
        let transcriber = MeetingStreamingTranscriber(
            backend: backend,
            locale: Locale(identifier: "en_US"),
            vadProvider: FourChunkSegmentVADProvider(),
            speaker: .participant(id: "SPEAKER_0")
        ) { segment in
            emittedLock.withLock { $0.append(segment.text) }
        }

        try await transcriber.run(throwingStream: bufferStream)

        let emitted = emittedLock.withLock { $0 }
        let expected = (0..<segmentCount).map { "segment-\($0)" }
        XCTAssertEqual(emitted, expected)
    }

    func testStreamingTranscriberThrowingStreamPropagatesCancellationFromTailVADChunk() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        let tailFrameCount: AVAudioFrameCount = 512
        let bufferStream = AsyncThrowingStream<AVAudioPCMBuffer, Error> { continuation in
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: tailFrameCount) else {
                continuation.finish()
                return
            }
            buf.frameLength = tailFrameCount
            if let ptr = buf.floatChannelData?[0] {
                for idx in 0..<Int(tailFrameCount) {
                    ptr[idx] = 0.1
                }
            }
            continuation.yield(buf)
            continuation.finish()
        }

        let vadProvider = TailCancellationVADProvider()
        let transcriber = MeetingStreamingTranscriber(
            backend: SequencedSlowBackend(),
            locale: Locale(identifier: "en_US"),
            vadProvider: vadProvider,
            speaker: .participant(id: "SPEAKER_0")
        ) { _ in }

        do {
            try await transcriber.run(throwingStream: bufferStream)
            XCTFail("Expected CancellationError from trailing tail VAD chunk")
        } catch is CancellationError {
            XCTAssertEqual(vadProvider.callCount, 1)
        }
    }
}

private final class TestMicCaptureSource: MeetingMicrophoneCaptureSource, @unchecked Sendable {
    let resolvedDeviceUID: String? = nil
    let displayName = "Test Mic"
    let usesSystemDefault = true
    let configurationChangeNotificationObject: AnyObject? = nil
    private let lock = NSLock()
    private var _stopCalled = false

    var stopCalled: Bool { lock.withLock { _stopCalled } }

    func start() async throws {}

    func stop() {
        lock.withLock { _stopCalled = true }
    }
}

private final class TestControllableBackend: MeetingTranscriptionBackend, @unchecked Sendable {
    let displayName = "TestControllable"
    private let textToReturn: String
    private let lock = NSLock()
    private var _didTearDown = false
    private var _transcribedSampleCounts: [Int] = []
    private var tearDownWaiters: [CheckedContinuation<Void, Never>] = []

    init(textToReturn: String = "Delayed final segment") {
        self.textToReturn = textToReturn
    }

    var didTearDown: Bool { lock.withLock { _didTearDown } }
    var transcribedSampleCounts: [Int] { lock.withLock { _transcribedSampleCounts } }

    func prepare(onStatus: @Sendable (String) -> Void) async throws {}

    func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        lock.withLock { _transcribedSampleCounts.append(samples.count) }
        return textToReturn
    }

    func tearDown() async {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            _didTearDown = true
            let w = tearDownWaiters
            tearDownWaiters.removeAll()
            return w
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForTearDown(timeoutSeconds: TimeInterval) async -> Bool {
        if didTearDown { return true }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !didTearDown && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return didTearDown
    }
}

private struct FixedSpeechVADProvider: MeetingVADProvider {
    func makeSession() async -> any MeetingVADSession {
        Session()
    }

    private final class Session: MeetingVADSession, @unchecked Sendable {
        func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind? {
            nil
        }
    }
}

private struct SpeechStartOnFirstChunkVADProvider: MeetingVADProvider {
    func makeSession() async -> any MeetingVADSession {
        Session()
    }

    private final class Session: MeetingVADSession, @unchecked Sendable {
        private var chunkIndex = 0
        func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind? {
            defer { chunkIndex += 1 }
            return chunkIndex == 0 ? .speechStart : nil
        }
    }
}

@available(macOS 14.2, *)
private final class TestSystemCaptureController: MeetingSystemCaptureControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var _stopCalled = false
    private var _bufferStreamCallCount = 0
    private var continuation: AsyncStream<AVAudioPCMBuffer>.Continuation?
    private var bufferStreamContinuation: CheckedContinuation<Void, Never>?
    var suspendBufferStream = false
    var onBufferStreamEntered: (@Sendable () -> Void)?
    var onStop: (@Sendable () -> Void)?

    var audioLevel: Float { 0 }
    var stopCalled: Bool { lock.withLock { _stopCalled } }
    var bufferStreamCallCount: Int { lock.withLock { _bufferStreamCallCount } }

    func bufferStream(scope: SystemAudioCapture.CaptureScope) async throws -> SystemAudioCapture.CaptureStreams {
        lock.withLock { _bufferStreamCallCount += 1 }
        let onEntered = onBufferStreamEntered
        if suspendBufferStream {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.withLock { bufferStreamContinuation = cont }
                onEntered?()
            }
        } else {
            onEntered?()
        }
        let stream = AsyncStream<AVAudioPCMBuffer> { cont in
            self.lock.withLock { self.continuation = cont }
        }
        return SystemAudioCapture.CaptureStreams(
            systemAudio: stream,
            resolvedDeviceTransport: .unknown,
            isDeviceScoped: true
        )
    }

    func resumeBufferStream() {
        let cont = lock.withLock {
            let c = bufferStreamContinuation
            bufferStreamContinuation = nil
            return c
        }
        cont?.resume()
    }

    func stop() async {
        let (cont, stopHandler): (AsyncStream<AVAudioPCMBuffer>.Continuation?, (@Sendable () -> Void)?) = lock.withLock {
            _stopCalled = true
            let c = continuation
            continuation = nil
            return (c, onStop)
        }
        cont?.finish()
        stopHandler?()
    }

    func startObservingDefaultOutputChanges(onChange: @escaping @Sendable () -> Void) {}
}

private final class CorruptMidStreamAudioReader: MeetingRecorderManager.AudioFileChunkReading, @unchecked Sendable {
    let processingFormat: AVAudioFormat
    let length: AVAudioFramePosition = 48_000 * 5
    private(set) var framePosition: AVAudioFramePosition = 0
    private(set) var readCount = 0

    init(sampleRate: Double) throws {
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "Test", code: 1)
        }
        self.processingFormat = fmt
    }

    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        readCount += 1
        if readCount == 1 {
            let frames = min(frameCount, buffer.frameCapacity)
            buffer.frameLength = frames
            if let ptr = buffer.floatChannelData?[0] {
                for i in 0..<Int(frames) {
                    ptr[i] = 0.05 * Float(sin(2.0 * Double.pi * 220.0 * Double(i) / processingFormat.sampleRate))
                }
            }
            framePosition += AVAudioFramePosition(frames)
            return
        }
        throw NSError(
            domain: NSOSStatusErrorDomain,
            code: -50,
            userInfo: [NSLocalizedDescriptionKey: "corrupt mid-file audio packet"]
        )
    }
}

private final class ConcurrencyCheckingDiarizerBackend: MeetingSpeakerDiarizerBackend, @unchecked Sendable {
    private let concurrencyCheckLock = NSLock()
    private var inCriticalSection = false
    private(set) var sawConcurrentAccess = false
    private(set) var addAudioCalls = 0
    private(set) var cleanupCalls = 0
    private var sampleCount = 0

    private func enter() {
        concurrencyCheckLock.lock()
        if inCriticalSection { sawConcurrentAccess = true }
        inCriticalSection = true
        concurrencyCheckLock.unlock()
    }

    private func exit() {
        concurrencyCheckLock.lock()
        inCriticalSection = false
        concurrencyCheckLock.unlock()
    }

    func addAudio(_ samples: [Float]) {
        enter()
        defer { exit() }
        addAudioCalls += 1
        sampleCount += samples.count
    }

    func process() throws {
        enter()
        defer { exit() }
        Thread.sleep(forTimeInterval: 0.001)
    }

    func enrollSpeakerIndex(
        withAudio samples: [Float],
        sourceSampleRate: Double,
        named name: String,
        overwritingAssignedSpeakerName: Bool
    ) throws -> Int? {
        enter()
        defer { exit() }
        return 0
    }

    func speakerName(for speakerIndex: Int) -> String? {
        enter()
        defer { exit() }
        return speakerIndex == 0 ? MeetingSpeakerDiarizer.enrolledLocalSpeakerName : nil
    }

    func dominantSpeakerIndex(from startTime: Float, to endTime: Float) -> Int? {
        enter()
        defer { exit() }
        return sampleCount > 0 ? 0 : nil
    }

    func speakerOverlaps(from startTime: Float, to endTime: Float) -> [Int: Float] {
        enter()
        defer { exit() }
        guard endTime > startTime, sampleCount > 0 else { return [:] }
        return [0: endTime - startTime]
    }

    func timelineCounts() -> (speakers: Int, finalizedSegments: Int, tentativeSegments: Int) {
        (1, 0, 0)
    }

    func cleanup() {
        enter()
        defer { exit() }
        cleanupCalls += 1
    }
}

private extension Data {
    func littleEndianUInt16(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func littleEndianUInt32(at offset: Int) -> UInt32 {
        UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}

private final class StubAttributor: MeetingSpeakerAttributing, @unchecked Sendable {
    let answer: MeetingSpeaker?

    init(answer: MeetingSpeaker?) {
        self.answer = answer
    }

    func feedAudio(_ samples: [Float]) {}

    func dominantMeetingSpeaker(from startTime: Float, to endTime: Float, fallback: MeetingSpeaker) -> MeetingSpeaker {
        answer ?? fallback
    }

    func cleanup() {}
}

private final class StallingOnceVADProvider: MeetingVADProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var didEnter = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var stallContinuation: CheckedContinuation<Void, Never>?
    private var shouldStall = true

    func makeSession() async -> any MeetingVADSession {
        Session(owner: self)
    }

    func waitUntilStalled() async {
        let alreadyEntered = lock.withLock { didEnter }
        if alreadyEntered { return }
        await withCheckedContinuation { cont in
            lock.withLock {
                if didEnter {
                    cont.resume()
                } else {
                    enterWaiter = cont
                }
            }
        }
    }

    func resume() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            shouldStall = false
            let c = stallContinuation
            stallContinuation = nil
            return c
        }
        cont?.resume()
    }

    private func blockFirstChunkIfNeeded() async {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !didEnter else { return nil }
            didEnter = true
            let w = enterWaiter
            enterWaiter = nil
            return w
        }
        waiter?.resume()

        let needsWait = lock.withLock { shouldStall }
        if needsWait {
            await withCheckedContinuation { cont in
                let releaseImmediately = lock.withLock { () -> Bool in
                    if !shouldStall { return true }
                    stallContinuation = cont
                    return false
                }
                if releaseImmediately {
                    cont.resume()
                }
            }
        }
    }

    private final class Session: MeetingVADSession, @unchecked Sendable {
        let owner: StallingOnceVADProvider
        init(owner: StallingOnceVADProvider) { self.owner = owner }
        func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind? {
            await owner.blockFirstChunkIfNeeded()
            return nil
        }
    }
}

private struct FourChunkSegmentVADProvider: MeetingVADProvider {
    func makeSession() async -> any MeetingVADSession {
        Session()
    }

    private final class Session: MeetingVADSession, @unchecked Sendable {
        private var chunkIndex = 0
        func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind? {
            let phase = chunkIndex % 4
            chunkIndex += 1
            switch phase {
            case 0: return .speechStart
            case 3: return .speechEnd
            default: return nil
            }
        }
    }
}

private final class SequencedSlowBackend: MeetingTranscriptionBackend, @unchecked Sendable {
    let displayName = "SequencedSlow"
    private let counter = OSAllocatedUnfairLock(initialState: 0)

    func prepare(onStatus: @Sendable (String) -> Void) async throws {}

    func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        try? await Task.sleep(for: .milliseconds(2))
        let index = counter.withLock { value -> Int in
            let current = value
            value += 1
            return current
        }
        return "segment-\(index)"
    }

    func tearDown() async {}
}

private final class TailCancellationVADProvider: MeetingVADProvider, @unchecked Sendable {
    private let calls = OSAllocatedUnfairLock(initialState: 0)
    var callCount: Int { calls.withLock { $0 } }

    func makeSession() async -> any MeetingVADSession {
        Session(calls: calls)
    }

    private final class Session: MeetingVADSession, @unchecked Sendable {
        let calls: OSAllocatedUnfairLock<Int>
        init(calls: OSAllocatedUnfairLock<Int>) { self.calls = calls }

        func processChunk(_ chunk: [Float]) async throws -> MeetingVADEventKind? {
            calls.withLock { $0 += 1 }
            throw CancellationError()
        }
    }
}
