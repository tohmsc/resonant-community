import CTranscribe
import Foundation
import os
import XCTest
@testable import Resonant

final class CohereTranscribe2StreamingTests: XCTestCase {

    private final class RecordedRequests: Sendable {
        private let state = OSAllocatedUnfairLock<(items: [CohereTranscribe2StreamingDecoder.ChunkDecodeRequest], abortedPreviews: Int)>(
            initialState: (items: [], abortedPreviews: 0)
        )

        func record(_ request: CohereTranscribe2StreamingDecoder.ChunkDecodeRequest) {
            state.withLock { $0.items.append(request) }
        }

        func incrementAbortedPreview() {
            state.withLock { $0.abortedPreviews += 1 }
        }

        func abortedCount() -> Int {
            state.withLock { $0.abortedPreviews }
        }

        func snapshot() -> [CohereTranscribe2StreamingDecoder.ChunkDecodeRequest] {
            state.withLock { $0.items }
        }
    }

    private func makeSpeechSamples(seconds: Double, amplitude: Float = 0.08) -> [Float] {
        let count = Int((seconds * 16_000.0).rounded())
        return (0..<count).map { idx in
            let phase = Float(idx) * 2.0 * .pi * 220.0 / 16_000.0
            return sin(phase) * amplitude
        }
    }

    private func makeSilenceSamples(seconds: Double) -> [Float] {
        let count = Int((seconds * 16_000.0).rounded())
        return [Float](repeating: 0, count: count)
    }

    func testZeroCommitShortUtteranceUsesExactBatchPreparedInput() async throws {
        let recorded = RecordedRequests()
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: nil,
            primedLanguages: ["de"],
            style: .clean,
            emitRollingPreview: false,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "Hallo Welt",
                    detectedLanguage: "de",
                    words: [
                        .init(text: "Hallo", startTime: 0.1, endTime: 0.4),
                        .init(text: "Welt", startTime: 0.45, endTime: 0.8),
                    ],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false }
        )

        // 2.5s continuous speech without a sustained pause (< 5s first-commit floor).
        let audio = makeSpeechSamples(seconds: 2.5)
        let partial = try await decoder.append(audio)
        XCTAssertEqual(partial, "")

        let snapshotBeforeFinish = await decoder.metricsSnapshot()
        XCTAssertEqual(snapshotBeforeFinish.committedChunks, 0)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Hallo Welt")
        XCTAssertEqual(finished.tokenTimings.map(\.token), ["Hallo", " Welt"])

        let calls = recorded.snapshot()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].languageHint, "de")
        XCTAssertEqual(calls[0].timestamps, TRANSCRIBE_TIMESTAMPS_WORD)
    }

    func testPauseCommittedStreamingCommitsChunkAndSkipsSilentTailAtFinish() async throws {
        let recorded = RecordedRequests()
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: nil,
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: false,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "First clause ended cleanly.",
                    detectedLanguage: "en",
                    words: [
                        .init(text: "First", startTime: 0.2, endTime: 0.5),
                        .init(text: "clause", startTime: 0.6, endTime: 1.0),
                        .init(text: "ended", startTime: 1.1, endTime: 1.5),
                        .init(text: "cleanly.", startTime: 1.6, endTime: 2.1),
                    ],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false }
        )

        // 4.5s speech + 0.9s silence = 5.4s (> 5.0s firstCommitMinSamples + > 700ms pause).
        let segment = makeSpeechSamples(seconds: 4.5) + makeSilenceSamples(seconds: 0.9)
        let partial = try await decoder.append(segment)
        XCTAssertEqual(partial, "First clause ended cleanly.")

        let snapshot = await decoder.metricsSnapshot()
        XCTAssertEqual(snapshot.committedChunks, 1)
        XCTAssertGreaterThan(snapshot.committedSamples, 4 * 16_000)

        // Only silent margin remains, so finish() skips redundant ASR calls.
        let callsBeforeFinish = recorded.snapshot().count
        let finished = try await decoder.finish()
        let callsAfterFinish = recorded.snapshot().count
        XCTAssertEqual(callsAfterFinish, callsBeforeFinish)
        XCTAssertEqual(finished.text, "First clause ended cleanly.")
        XCTAssertEqual(finished.tokenTimings.count, 4)
    }

    func testMultiChunkStitchingOffsetsTailTimingsAndPreservesScriptSpacing() async throws {
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: false,
            decodeChunk: { req in
                if req.samples.count >= 4 * 16_000 {
                    return CohereTranscribe2Handle.Result(
                        text: "Alpha beta",
                        detectedLanguage: "en",
                        words: [
                            .init(text: "Alpha", startTime: 0.2, endTime: 0.5),
                            .init(text: "beta", startTime: 0.6, endTime: 1.0),
                        ],
                        wasTruncated: false
                    )
                }
                return CohereTranscribe2Handle.Result(
                    text: "gamma delta",
                    detectedLanguage: "en",
                    words: [
                        .init(text: "gamma", startTime: 0.4, endTime: 0.7),
                        .init(text: "delta", startTime: 0.75, endTime: 1.1),
                    ],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false }
        )

        let chunk1 = makeSpeechSamples(seconds: 4.5) + makeSilenceSamples(seconds: 0.9)
        _ = try await decoder.append(chunk1)
        let snapshot = await decoder.metricsSnapshot()
        XCTAssertEqual(snapshot.committedChunks, 1)

        // Voiced trailing tail (< 4s).
        let tail = makeSpeechSamples(seconds: 1.5)
        _ = try await decoder.append(tail)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Alpha beta gamma delta")
        XCTAssertEqual(finished.tokenTimings.map(\.token), ["Alpha", " beta", " gamma", " delta"])
        let expectedOffset = Double(snapshot.committedSamples) / 16_000.0
        XCTAssertEqual(finished.tokenTimings[2].startTime, expectedOffset + 0.4, accuracy: 0.02)
        XCTAssertEqual(finished.tokenTimings[3].endTime, expectedOffset + 1.1, accuracy: 0.02)
    }

    func testMeetingBusyYieldsWithoutSpeculativeCommitOrPreview() async throws {
        let recorded = RecordedRequests()
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: nil,
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "Final only",
                    detectedLanguage: "en",
                    words: [.init(text: "Final", startTime: 0.1, endTime: 0.4)],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { true }
        )

        let longWithPause = makeSpeechSamples(seconds: 5.0) + makeSilenceSamples(seconds: 1.0)
        _ = try await decoder.append(longWithPause)
        XCTAssertEqual(recorded.snapshot().count, 0)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Final only")
        XCTAssertEqual(recorded.snapshot().count, 1)
    }

    func testPrepareForFinishAbortsInFlightPreviewPromptly() async throws {
        let recorded = RecordedRequests()
        let previewStarted = expectation(description: "preview started")
        let clockLock = NSLock()
        var currentUptime = 100.0

        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                recorded.record(req)
                if req.isPreview {
                    previewStarted.fulfill()
                    do {
                        while !Task.isCancelled {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        recorded.incrementAbortedPreview()
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled || error is CancellationError {
                            recorded.incrementAbortedPreview()
                        }
                        throw error
                    }
                }
                return CohereTranscribe2Handle.Result(
                    text: "Final batch decode",
                    detectedLanguage: "en",
                    words: [.init(text: "Final", startTime: 0.1, endTime: 0.4)],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: {
                clockLock.withLock { currentUptime }
            }
        )

        _ = try await decoder.append(makeSpeechSamples(seconds: 1.0))
        clockLock.withLock { currentUptime = 102.0 }

        let appendTask = Task {
            try await decoder.append(makeSpeechSamples(seconds: 0.5))
        }
        await fulfillment(of: [previewStarted], timeout: 2.0)

        await decoder.prepareForFinish()
        _ = try await appendTask.value
        XCTAssertEqual(recorded.abortedCount(), 1)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Final batch decode")
    }

    func testAppendAfterPrepareForFinishSkipsPreviewAndPauseCommitsUntilFinish() async throws {
        let recorded = RecordedRequests()
        let clockLock = NSLock()
        var currentUptime = 100.0

        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "Full tail decode",
                    detectedLanguage: "en",
                    words: [
                        .init(text: "Full", startTime: 0.1, endTime: 0.3),
                        .init(text: "tail", startTime: 0.35, endTime: 0.55),
                        .init(text: "decode", startTime: 0.6, endTime: 0.9),
                    ],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: {
                clockLock.withLock { currentUptime }
            }
        )

        _ = try await decoder.append(makeSpeechSamples(seconds: 4.5))
        clockLock.withLock { currentUptime = 105.0 }
        await decoder.prepareForFinish()

        // Appending a tail containing a 900ms pause and past preview interval must not trigger
        // any preview or pause-commit decodes once finish preparation has started.
        let tailText = try await decoder.append(makeSilenceSamples(seconds: 0.9) + makeSpeechSamples(seconds: 0.8))
        XCTAssertEqual(tailText, "")
        XCTAssertEqual(recorded.snapshot().count, 0)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Full tail decode")
        XCTAssertEqual(recorded.snapshot().count, 1)
    }

    func testEmptyFirstVoicedSegmentInvalidatesStreamAndTriggersFallback() async throws {
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: false,
            decodeChunk: { _ in
                CohereTranscribe2Handle.Result(
                    text: "   ",
                    detectedLanguage: "en",
                    words: [],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false }
        )

        let part1 = makeSpeechSamples(seconds: 4.5) + makeSilenceSamples(seconds: 1.4)
        let part2 = makeSpeechSamples(seconds: 1.0)
        let fullAudio = part1 + part2
        let buffer = DictationStreamingAudioBuffer(capacity: max(DictationStreamingAudioBuffer.defaultCapacity, fullAudio.count + 16_000))
        let adapter = CohereTranscribe2Adapter(variant: .nano)
        let transcriber = MockCohereStreamingTranscriber(base: adapter, decoder: decoder)
        let controller = await MainActor.run {
            let instance = DictationStreamingController()
            instance.begin(buffer: buffer, transcriber: transcriber, language: "en", rollingPreviewEnabled: false)
            return instance
        }
        for offset in stride(from: 0, to: fullAudio.count, by: 1_600) {
            let end = min(offset + 1_600, fullAudio.count)
            buffer.append(Array(fullAudio[offset..<end]), uptime: Double(end) / 16_000.0)
            await Task.yield()
        }
        for _ in 0..<200 {
            let outcome = await MainActor.run { controller.lastOutcome }
            if outcome == "fallback_stream_error" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let finished = await controller.finish(canonicalSamples: fullAudio)
        XCTAssertNil(finished)
        let finalOutcome = await MainActor.run { controller.lastOutcome }
        XCTAssertEqual(finalOutcome, "fallback_stream_error")
    }

    func testEmptyMiddleVoicedSegmentInvalidatesStreamEvenAfterValidFirstSegment() async throws {
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: false,
            decodeChunk: { _ in
                let idx = callIndex.withLock { current -> Int in
                    let value = current
                    current += 1
                    return value
                }
                if idx == 0 {
                    return CohereTranscribe2Handle.Result(
                        text: "First segment ok",
                        detectedLanguage: "en",
                        words: [.init(text: "First", startTime: 0.1, endTime: 0.4)],
                        wasTruncated: false
                    )
                }
                return CohereTranscribe2Handle.Result(
                    text: "",
                    detectedLanguage: "en",
                    words: [],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false }
        )

        let chunk1 = makeSpeechSamples(seconds: 4.5) + makeSilenceSamples(seconds: 0.9)
        let partial1 = try await decoder.append(chunk1)
        XCTAssertEqual(partial1, "First segment ok")

        let chunk2 = makeSpeechSamples(seconds: 3.5) + makeSilenceSamples(seconds: 0.9)
        do {
            _ = try await decoder.append(chunk2)
            XCTFail("Expected emptyVoicedSegment rejection on empty voiced middle segment")
        } catch let error as CohereTranscribe2StreamingDecoder.StreamingRejection {
            XCTAssertEqual(error, .emptyVoicedSegment)
        }
        do {
            _ = try await decoder.finish()
            XCTFail("Expected finish() to remain invalidated after empty voiced middle segment")
        } catch let error as CohereTranscribe2StreamingDecoder.StreamingRejection {
            XCTAssertEqual(error, .emptyVoicedSegment)
        }
    }

    func testEmptyNonSilentFinalTailInvalidatesWhileRoomNoiseTailPreservesCommittedText() async throws {
        func makeEmptyTailDecoder() -> CohereTranscribe2StreamingDecoder {
            CohereTranscribe2StreamingDecoder(
                explicitLanguage: "en",
                primedLanguages: ["en"],
                style: .clean,
                emitRollingPreview: false,
                decodeChunk: { req in
                    if req.samples.count >= 4 * 16_000 {
                        return CohereTranscribe2Handle.Result(
                            text: "Committed prefix",
                            detectedLanguage: "en",
                            words: [.init(text: "Committed", startTime: 0.1, endTime: 0.4)],
                            wasTruncated: false
                        )
                    }
                    return CohereTranscribe2Handle.Result(
                        text: "",
                        detectedLanguage: "en",
                        words: [],
                        wasTruncated: false
                    )
                },
                isMeetingBusy: { false }
            )
        }

        let prefix = makeSpeechSamples(seconds: 4.5) + makeSilenceSamples(seconds: 0.9)

        // Case A: sustained spoken tail (1.2s) returning empty must throw `.emptyVoicedSegment`.
        let nonSilentDecoder = makeEmptyTailDecoder()
        _ = try await nonSilentDecoder.append(prefix)
        _ = try await nonSilentDecoder.append(makeSpeechSamples(seconds: 1.2))
        do {
            _ = try await nonSilentDecoder.finish()
            XCTFail("Expected finish() to reject empty non-silent tail")
        } catch let error as CohereTranscribe2StreamingDecoder.StreamingRejection {
            XCTAssertEqual(error, .emptyVoicedSegment)
        }

        // Case B: low-level room noise tail returning empty preserves committed text instead of discarding work.
        let noiseDecoder = makeEmptyTailDecoder()
        _ = try await noiseDecoder.append(prefix)
        _ = try await noiseDecoder.append(makeSpeechSamples(seconds: 0.6, amplitude: 0.0012))
        let noiseFinished = try await noiseDecoder.finish()
        XCTAssertEqual(noiseFinished.text, "Committed prefix")

        // Case C: brief 60 ms mechanical key-release thud returning empty also preserves committed text.
        let clickDecoder = makeEmptyTailDecoder()
        _ = try await clickDecoder.append(prefix)
        _ = try await clickDecoder.append(makeSpeechSamples(seconds: 0.06, amplitude: 0.08))
        let clickFinished = try await clickDecoder.finish()
        XCTAssertEqual(clickFinished.text, "Committed prefix")
    }

    func testRollingPreviewRetainsEarlierWordsBeyondSixSecondsAndResetsAfterCommit() async throws {
        let clockLock = NSLock()
        var currentUptime = 100.0
        let previewIndex = OSAllocatedUnfairLock<Int>(initialState: 0)

        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                if !req.isPreview {
                    return CohereTranscribe2Handle.Result(
                        text: "One two three four five six seven eight.",
                        detectedLanguage: "en",
                        words: [
                            .init(text: "One", startTime: 0.2, endTime: 0.6),
                            .init(text: "eight.", startTime: 7.0, endTime: 7.4),
                        ],
                        wasTruncated: false
                    )
                }
                let idx = previewIndex.withLock { current -> Int in
                    let value = current
                    current += 1
                    return value
                }
                if idx == 0 {
                    return CohereTranscribe2Handle.Result(
                        text: "One two three",
                        detectedLanguage: "en",
                        words: [
                            .init(text: "One", startTime: 0.2, endTime: 0.6),
                            .init(text: "two", startTime: 0.8, endTime: 1.2),
                            .init(text: "three", startTime: 1.3, endTime: 1.7),
                        ],
                        wasTruncated: false
                    )
                }
                // Window shifted past 2.0s: audio only contains [2.0s, 8.0s] -> words "three".."six"
                return CohereTranscribe2Handle.Result(
                    text: "four five six",
                    detectedLanguage: "en",
                    words: [
                        .init(text: "four", startTime: 2.0, endTime: 2.4),
                        .init(text: "five", startTime: 3.0, endTime: 3.4),
                        .init(text: "six", startTime: 4.0, endTime: 4.4),
                    ],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: { clockLock.withLock { currentUptime } }
        )

        _ = try await decoder.append(makeSpeechSamples(seconds: 0.5))
        clockLock.withLock { currentUptime = 101.5 }
        let p1 = try await decoder.append(makeSpeechSamples(seconds: 2.0))
        XCTAssertEqual(p1, "One two three")

        clockLock.withLock { currentUptime = 105.0 }
        let p2 = try await decoder.append(makeSpeechSamples(seconds: 5.5))
        XCTAssertTrue(p2.hasPrefix("One two three "), "Expected earlier words retained across 6s window shift, got: \(p2)")
        XCTAssertTrue(p2.contains("four five six"))

        // Sustained pause commits the whole segment cleanly without duplicating preview history.
        let pCommitted = try await decoder.append(makeSilenceSamples(seconds: 1.0))
        XCTAssertEqual(pCommitted, "One two three four five six seven eight.")
    }

    func testMeetingBusyRejectsAndClearsAudioAtHardPendingLimit() async throws {
        let recorded = RecordedRequests()
        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: false,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "Batch",
                    detectedLanguage: "en",
                    words: [],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { true }
        )

        _ = try await decoder.append(makeSpeechSamples(seconds: 10.0))
        do {
            _ = try await decoder.append(makeSpeechSamples(seconds: 19.0))
            XCTFail("Expected pendingLimitExceededWhileBusy when exceeding 28s under meeting contention")
        } catch let error as CohereTranscribe2StreamingDecoder.StreamingRejection {
            XCTAssertEqual(error, .pendingLimitExceededWhileBusy)
        }
        let snap = await decoder.metricsSnapshot()
        XCTAssertEqual(snap.pendingSamples, 0)
        XCTAssertEqual(recorded.snapshot().count, 0)
    }

    func testPrepareForFinishDuringMeetingBusyCheckPreventsStartingPreviewDecode() async throws {
        let recorded = RecordedRequests()
        let clockLock = NSLock()
        var currentUptime = 100.0
        let busyState = OSAllocatedUnfairLock<(armed: Bool, armedCalls: Int)>(initialState: (false, 0))
        let busyCheckEntered = expectation(description: "busy check entered")
        let gate = AsyncGate()

        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "Final only",
                    detectedLanguage: "en",
                    words: [.init(text: "Final", startTime: 0.1, endTime: 0.3)],
                    wasTruncated: false
                )
            },
            isMeetingBusy: {
                let shouldBlock = busyState.withLock { state -> Bool in
                    guard state.armed else { return false }
                    state.armedCalls += 1
                    // Call #1 is commitPauseSegmentIfReady; call #2 is decodeRollingPreviewIfDue.
                    return state.armedCalls == 2
                }
                if shouldBlock {
                    busyCheckEntered.fulfill()
                    await gate.wait()
                }
                return false
            },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: { clockLock.withLock { currentUptime } }
        )

        _ = try await decoder.append(makeSpeechSamples(seconds: 1.5))
        clockLock.withLock { currentUptime = 102.0 }
        busyState.withLock { $0.armed = true }

        let appendTask = Task {
            try await decoder.append(makeSpeechSamples(seconds: 0.5))
        }
        await fulfillment(of: [busyCheckEntered], timeout: 2.0)

        await decoder.prepareForFinish()
        await gate.open()
        let text = try await appendTask.value
        XCTAssertEqual(text, "")
        XCTAssertEqual(recorded.snapshot().count, 0, "Preview must not launch when prepareForFinish ran during isMeetingBusy")

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Final only")
        XCTAssertEqual(recorded.snapshot().count, 1)
    }

    func testSetRollingPreviewEnabledFalseSuppressesRollingPreview() async throws {
        let recorded = RecordedRequests()
        let clockLock = NSLock()
        var currentUptime = 100.0

        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                recorded.record(req)
                return CohereTranscribe2Handle.Result(
                    text: "Final batch",
                    detectedLanguage: "en",
                    words: [.init(text: "Final", startTime: 0.1, endTime: 0.3)],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: { clockLock.withLock { currentUptime } }
        )

        decoder.setRollingPreviewEnabled(false)
        clockLock.withLock { currentUptime = 102.0 }
        let partial = try await decoder.append(makeSpeechSamples(seconds: 2.0))
        XCTAssertEqual(partial, "")
        XCTAssertEqual(recorded.snapshot().count, 0)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Final batch")
    }

    @MainActor
    func testShouldPrepareSpeculativeStreamingCaptureRespectsSupportsSpeculativeStreaming() {
        let large = CohereTranscribe2Adapter(variant: .large)
        let nano = CohereTranscribe2Adapter(variant: .nano)

        XCTAssertFalse(large.supportsSpeculativeStreaming)
        XCTAssertTrue(nano.supportsSpeculativeStreaming)
        XCTAssertFalse(AppState.shouldPrepareSpeculativeStreamingCapture(for: nil, isReady: true))
        XCTAssertFalse(AppState.shouldPrepareSpeculativeStreamingCapture(for: large, isReady: true))
        XCTAssertFalse(AppState.shouldPrepareSpeculativeStreamingCapture(for: nano, isReady: false))
        XCTAssertTrue(AppState.shouldPrepareSpeculativeStreamingCapture(for: nano, isReady: true))
    }

    func testContinuousSpeechHardSplitPreservesLivePreviewTailWords() async throws {
        let clockLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 100.0)
        var uptime: TimeInterval {
            get { clockLock.withLock { $0 } }
            set { clockLock.withLock { $0 = newValue } }
        }
        let committedTextLock = OSAllocatedUnfairLock<String?>(initialState: nil)

        let decoder = CohereTranscribe2StreamingDecoder(
            explicitLanguage: "en",
            primedLanguages: ["en"],
            style: .clean,
            emitRollingPreview: true,
            decodeChunk: { req in
                if req.isPreview {
                    let elapsed = clockLock.withLock { $0 } - 100.0
                    if elapsed < 15.0 {
                        return CohereTranscribe2Handle.Result(
                            text: "alpha bravo charlie delta echo",
                            detectedLanguage: "en",
                            words: [
                                .init(text: " alpha", startTime: 0.2, endTime: 0.8),
                                .init(text: " bravo", startTime: 1.0, endTime: 1.8),
                                .init(text: " charlie", startTime: 2.0, endTime: 2.8),
                                .init(text: " delta", startTime: 3.5, endTime: 4.3),
                                .init(text: " echo", startTime: 4.5, endTime: 5.5),
                            ],
                            wasTruncated: false
                        )
                    }
                    if elapsed < 25.0 {
                        return CohereTranscribe2Handle.Result(
                            text: "foxtrot golf hotel india",
                            detectedLanguage: "en",
                            words: [
                                .init(text: " foxtrot", startTime: 0.3, endTime: 1.1),
                                .init(text: " golf", startTime: 1.5, endTime: 2.3),
                                .init(text: " hotel", startTime: 3.0, endTime: 3.9),
                                .init(text: " india", startTime: 4.4, endTime: 5.4),
                            ],
                            wasTruncated: false
                        )
                    }
                    return CohereTranscribe2Handle.Result(
                        text: "juliet kilo",
                        detectedLanguage: "en",
                        words: [
                            .init(text: " juliet", startTime: 1.0, endTime: 2.0),
                            .init(text: " kilo", startTime: 3.0, endTime: 4.0),
                        ],
                        wasTruncated: false
                    )
                }
                let isFirstCommit = committedTextLock.withLock { cur -> Bool in
                    guard cur == nil else { return false }
                    cur = "Committed first half"
                    return true
                }
                if isFirstCommit {
                    return CohereTranscribe2Handle.Result(
                        text: "Committed first half",
                        detectedLanguage: "en",
                        words: [.init(text: "Committed", startTime: 0.2, endTime: 0.9)],
                        wasTruncated: false
                    )
                }
                return CohereTranscribe2Handle.Result(
                    text: "tail words final",
                    detectedLanguage: "en",
                    words: [.init(text: "tail", startTime: 0.2, endTime: 0.8)],
                    wasTruncated: false
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: { clockLock.withLock { $0 } }
        )

        // Feed continuous voiced speech without pauses in increments while rolling previews decode.
        _ = try await decoder.append(makeSpeechSamples(seconds: 6.0))
        uptime = 110.0
        let firstPreview = try await decoder.append(makeSpeechSamples(seconds: 6.0))
        XCTAssertTrue(firstPreview.contains("echo"), "Expected initial rolling preview words: \(firstPreview)")

        // Window ~[16..22s]: words in confirmed/pending should include both pre-cut and post-cut tail.
        uptime = 122.0
        let midPreview = try await decoder.append(makeSpeechSamples(seconds: 10.0))
        XCTAssertTrue(midPreview.contains("foxtrot") && midPreview.contains("india"), "Expected rolling history: \(midPreview)")

        // Trigger the 28s hard split (~14s prefix commit). Post-cut preview words (16..22s) must survive!
        uptime = 127.0
        let postSplitPartial = try await decoder.append(makeSpeechSamples(seconds: 6.5))
        let snapAfterSplit = await decoder.metricsSnapshot()
        XCTAssertEqual(snapAfterSplit.committedChunks, 1, "Expected 28s hard split to commit prefix")
        XCTAssertTrue(postSplitPartial.contains("Committed first half"), "Expected committed prefix in \(postSplitPartial)")
        XCTAssertTrue(
            postSplitPartial.contains("foxtrot") && postSplitPartial.contains("india"),
            "Forced hard split erased live preview tail words: \(postSplitPartial)"
        )

        // Subsequent rolling preview at 30s must keep the survived middle words plus new tail words.
        uptime = 132.0
        let latePreview = try await decoder.append(makeSpeechSamples(seconds: 2.0))
        XCTAssertTrue(latePreview.contains("Committed first half"), "Expected committed prefix in \(latePreview)")
        XCTAssertTrue(latePreview.contains("foxtrot"), "Expected post-split middle words to remain in \(latePreview)")
        XCTAssertTrue(latePreview.contains("kilo"), "Expected latest tail words in \(latePreview)")
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }
}

private final class MockCohereStreamingTranscriber: StreamingDictationTranscriber, Sendable {
    private let base: CohereTranscribe2Adapter
    private let decoder: CohereTranscribe2StreamingDecoder

    init(base: CohereTranscribe2Adapter, decoder: CohereTranscribe2StreamingDecoder) {
        self.base = base
        self.decoder = decoder
    }

    var id: String { base.id }
    var displayName: String { base.displayName }
    var description: String { base.description }
    var isLoaded: Bool { base.isLoaded }
    var isDownloaded: Bool { base.isDownloaded }
    var requiresDownload: Bool { base.requiresDownload }
    var downloadSizeBytes: Int64 { base.downloadSizeBytes }
    var modelURL: URL? { base.modelURL }
    var supportedLanguageCodes: Set<String> { base.supportedLanguageCodes }
    var supportsAutoLanguageDetection: Bool { base.supportsAutoLanguageDetection }
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        try await base.download(onProgress: onProgress)
    }
    func load() async throws { try await base.load() }
    func unload() { base.unload() }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder { decoder }
}
