import AVFoundation
import XCTest
@testable import Resonant

@MainActor
final class DictationStreamingTests: XCTestCase {
    func testFinalizationReusesExactAudioPrefixAndAppendsFileTailOnce() async throws {
        let decoder = RecordingStreamDecoder()
        let model = StreamingTestTranscriber(decoder: decoder)
        let buffer = DictationStreamingAudioBuffer()
        let controller = DictationStreamingController()
        let audio = (0..<32_000).map { Float($0 % 100) / 200 }
        controller.begin(buffer: buffer, transcriber: model, language: "en")
        buffer.append(Array(audio.prefix(24_000)), uptime: 1)
        await decoder.waitForAppend()
        let result = await controller.finish(canonicalSamples: audio)
        XCTAssertEqual(result?.text, "Complete transcript")
        let received = await decoder.samples
        XCTAssertEqual(received, audio, "Every sample must be consumed exactly once, including the final tail")
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
    }

    func testLongRecordingFinalizesFromDiskWithoutLoadingItAllAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("long.caf")
        let audio = [Float](repeating: 0.125, count: 60 * 16_000)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.count)))
            pcm.frameLength = AVAudioFrameCount(audio.count)
            let channel = try XCTUnwrap(pcm.floatChannelData?[0])
            audio.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: audio.count) }
            try file.write(from: pcm)
        }
        let decoder = RecordingStreamDecoder()
        let controller = DictationStreamingController()
        let buffer = DictationStreamingAudioBuffer()
        controller.begin(buffer: buffer, transcriber: StreamingTestTranscriber(decoder: decoder), language: "en")
        buffer.append(Array(audio.prefix(24_000)), uptime: 1)
        await decoder.waitForAppend()
        let result = await controller.finish(canonicalSamples: nil, audioURL: url)
        XCTAssertEqual(result?.text, "Complete transcript")
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
        let received = await decoder.samples
        XCTAssertEqual(received.count, audio.count)
        XCTAssertTrue(received == audio)
    }

    func testMissingOrDifferentOpeningAudioRejectsSpeculativeResult() async {
        let decoder = RecordingStreamDecoder()
        let buffer = DictationStreamingAudioBuffer()
        let controller = DictationStreamingController()
        controller.begin(buffer: buffer, transcriber: StreamingTestTranscriber(decoder: decoder), language: "en")
        buffer.append([Float](repeating: 0.2, count: 24_000), uptime: 1)
        await decoder.waitForAppend()
        let result = await controller.finish(canonicalSamples: [Float](repeating: 0.3, count: 32_000))
        XCTAssertNil(result)
        XCTAssertEqual(controller.lastOutcome, "fallback_audio_mismatch")
        let cancelled = await decoder.cancelled
        XCTAssertTrue(cancelled)
    }

    func testOverflowFailsClosedWithoutRetainingUnboundedAudio() {
        let buffer = DictationStreamingAudioBuffer(capacity: 4)
        buffer.begin()
        buffer.append([1, 2, 3], uptime: 1)
        buffer.append([4, 5], uptime: 2)
        XCTAssertFalse(buffer.isValid)
        XCTAssertNil(buffer.take(maximum: 4, keepingTail: 0))
        buffer.reset()
        buffer.begin()
        buffer.append([6], uptime: 3)
        XCTAssertEqual(buffer.take(maximum: 4, keepingTail: 0), [6])
        XCTAssertEqual(buffer.firstAudioUptime, 3)
    }

    func testCancelledDecoderCannotPublishIntoNextSession() async {
        let decoder = RecordingStreamDecoder(blockAppend: true)
        let controller = DictationStreamingController()
        let buffer = DictationStreamingAudioBuffer()
        var partials: [String] = []
        controller.onPartial = { partials.append($0) }
        controller.begin(buffer: buffer, transcriber: StreamingTestTranscriber(decoder: decoder), language: "en")
        buffer.append([Float](repeating: 0.1, count: 24_000), uptime: 1)
        await decoder.waitForAppend()
        let retirement = controller.cancel()
        let next = RecordingStreamDecoder()
        let nextBuffer = DictationStreamingAudioBuffer()
        controller.begin(buffer: nextBuffer, transcriber: StreamingTestTranscriber(decoder: next), language: "en")
        nextBuffer.append([Float](repeating: 0.2, count: 24_000), uptime: 2)
        await decoder.unblock()
        await retirement?.value
        await next.waitForAppend()
        await controller.cancel()?.value
        XCTAssertEqual(partials, ["Partial"])
        let cancelled = await decoder.cancelled
        XCTAssertTrue(cancelled)
    }

    func testLateFinalResultCannotResetANewerCapture() async {
        let oldDecoder = RecordingStreamDecoder(blockFinish: true)
        let controller = DictationStreamingController()
        let oldBuffer = DictationStreamingAudioBuffer()
        let audio = [Float](repeating: 0.1, count: 32_000)
        controller.begin(buffer: oldBuffer, transcriber: StreamingTestTranscriber(decoder: oldDecoder), language: "en")
        oldBuffer.append(Array(audio.prefix(24_000)), uptime: 1)
        await oldDecoder.waitForAppend()
        let oldFinalization = Task { await controller.finish(canonicalSamples: audio) }
        await oldDecoder.waitForFinish()
        controller.cancel()

        let nextDecoder = RecordingStreamDecoder()
        let nextBuffer = DictationStreamingAudioBuffer()
        controller.begin(buffer: nextBuffer, transcriber: StreamingTestTranscriber(decoder: nextDecoder), language: "en")
        nextBuffer.append(Array(audio.prefix(24_000)), uptime: 2)
        await nextDecoder.waitForAppend()
        await oldDecoder.unblockFinish()
        let staleResult = await oldFinalization.value
        XCTAssertNil(staleResult)
        XCTAssertTrue(nextBuffer.isValid)
        XCTAssertEqual(controller.lastOutcome, "streaming")
        let nextResult = await controller.finish(canonicalSamples: audio)
        XCTAssertEqual(nextResult?.text, "Complete transcript")
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
    }

    func testFinishWakesEventDrivenWaiterImmediatelyOnSeal() async throws {
        let decoder = RecordingStreamDecoder()
        let buffer = DictationStreamingAudioBuffer()
        let controller = DictationStreamingController()
        let audio = (0..<24_000).map { Float($0 % 100) / 200 }
        controller.begin(buffer: buffer, transcriber: StreamingTestTranscriber(decoder: decoder), language: "en")
        buffer.append(Array(audio.prefix(16_000)), uptime: 1)
        await decoder.waitForAppend()

        let start = ContinuousClock.now
        let result = await controller.finish(canonicalSamples: audio)
        let elapsedMs = Double(start.duration(to: .now).components.attoseconds) / 1e15
            + Double(start.duration(to: .now).components.seconds) * 1_000.0
        XCTAssertEqual(result?.text, "Complete transcript")
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
        XCTAssertLessThan(elapsedMs, 15.0)
    }

    func testWaitForReadableOrEndCancelledDoesNotHangOrDoubleResume() async throws {
        let buffer = DictationStreamingAudioBuffer()
        buffer.begin()
        let task = Task {
            await buffer.waitForReadableOrEnd(keepingTail: 8_000)
        }
        try await Task.sleep(for: .milliseconds(2))
        task.cancel()
        await task.value
        buffer.seal()
    }

    func testNonFiniteOrOutOfRangeCanonicalSamplesRejectSpeculativeReuse() async {
        for badSample in [Float.nan, Float.infinity, -Float.infinity, 2.5] {
            let decoder = RecordingStreamDecoder()
            let buffer = DictationStreamingAudioBuffer()
            let controller = DictationStreamingController()
            var audio = [Float](repeating: 0.1, count: 24_000)
            controller.begin(buffer: buffer, transcriber: StreamingTestTranscriber(decoder: decoder), language: "en")
            buffer.append(Array(audio.prefix(16_000)), uptime: 1)
            await decoder.waitForAppend()
            audio[20_000] = badSample
            let result = await controller.finish(canonicalSamples: audio)
            XCTAssertNil(result)
            XCTAssertEqual(controller.lastOutcome, "fallback_audio_mismatch")
        }
    }

    func testCancelDuringBlockedAppendWaitsForRetirementBeforeFinishReturnsNil() async throws {
        let lease = ExclusiveLeaseTracker()
        let decoder = RecordingStreamDecoder(blockAppend: true, exclusiveLease: lease)
        let buffer = DictationStreamingAudioBuffer()
        let controller = DictationStreamingController()
        let audio = [Float](repeating: 0.1, count: 24_000)

        controller.begin(buffer: buffer, transcriber: StreamingTestTranscriber(decoder: decoder), language: "en")
        buffer.append(Array(audio.prefix(16_000)), uptime: 1)
        await decoder.waitForAppend()
        let busyBeforeCancel = await lease.isLocked
        XCTAssertTrue(busyBeforeCancel)

        // Language switch cancels streaming while append holds the exclusive decoder lease.
        _ = controller.cancel()
        XCTAssertFalse(controller.isActive)

        let finishTask = Task { @MainActor in
            await controller.finish(canonicalSamples: audio)
        }
        try await Task.sleep(for: .milliseconds(10))
        let busyWhileWaiting = await lease.isLocked
        XCTAssertTrue(busyWhileWaiting)

        await decoder.unblock()
        let finished = await finishTask.value
        XCTAssertNil(finished)
        let busyAfterFinish = await lease.isLocked
        XCTAssertFalse(busyAfterFinish, "finish() must await retirement completion before batch decode reacquires the decoder")
    }

    func testStreamFailureClearsIsActiveAndNotifiesOnUnavailable() async {
        let decoder = FailingStreamDecoder()
        let buffer = DictationStreamingAudioBuffer()
        let controller = DictationStreamingController()
        let unavailableCalled = expectation(description: "onUnavailable fired")
        controller.onUnavailable = {
            unavailableCalled.fulfill()
        }

        controller.begin(
            buffer: buffer,
            transcriber: FailingStreamingTranscriber(decoder: decoder),
            language: "en"
        )
        XCTAssertTrue(controller.isActive)
        buffer.append([Float](repeating: 0.1, count: 16_000), uptime: 1)
        await fulfillment(of: [unavailableCalled], timeout: 2.0)

        XCTAssertFalse(controller.isActive)
        XCTAssertEqual(controller.lastOutcome, "fallback_stream_error")
    }

    func testPreviewTranscriptWithInitialConfirmedPreservesPrefixOnResetWindow() {
        var transcript = DictationPreviewTranscript(initialConfirmed: "Earlier words")
        let tokens = [
            TranscriptTokenTiming(token: "after", startTime: 0.1, endTime: 0.4),
            TranscriptTokenTiming(token: " switch", startTime: 0.5, endTime: 0.8),
        ]
        XCTAssertEqual(transcript.update(tokens: tokens, windowStart: 0.0), "Earlier words after switch")
    }

    func testLivePreviewControllerPreservesDisplayedPrefixWhenStartingWithInitialConfirmed() async {
        let controller = DictationLivePreviewController(
            interval: .milliseconds(10),
            initialInterval: .milliseconds(5),
            minimumSamples: 100,
            shouldRun: { true }
        )
        let buffer = DictationPreviewBuffer(capacity: 1_000)
        var emitted: [String] = []
        let firstPreviewReceived = expectation(description: "first preview emitted")
        controller.onPreviewText = { text in
            emitted.append(text)
            if !text.isEmpty {
                firstPreviewReceived.fulfill()
            }
        }

        controller.begin(
            buffer: buffer,
            decode: { _ in
                [
                    TranscriptTokenTiming(token: "fresh", startTime: 0.05, endTime: 0.2),
                    TranscriptTokenTiming(token: " audio", startTime: 0.25, endTime: 0.4),
                ]
            },
            initialConfirmed: "Earlier words"
        )
        buffer.append([Float](repeating: 0.1, count: 200))
        await fulfillment(of: [firstPreviewReceived], timeout: 2.0)

        XCTAssertFalse(emitted.contains(""), "Handoff start must not clear existing displayed preview text")
        XCTAssertEqual(emitted.last, "Earlier words fresh audio")
        await controller.unload()
    }

    func testControllerFinishForwardsTrailingSamplesDirectlyToFinishRemainingSamples() async throws {
        let decoder = DirectFinishStreamDecoder()
        let transcriber = DirectFinishStreamingTranscriber(decoder: decoder)
        let buffer = DictationStreamingAudioBuffer()
        let controller = DictationStreamingController()

        let prefix = [Float](repeating: 0.25, count: 24_000)
        let tail = [Float](repeating: 0.5, count: 2_500)
        controller.begin(buffer: buffer, transcriber: transcriber, language: "en")
        buffer.append(prefix, uptime: 1)
        await decoder.waitForAppend()

        var fullRecording = prefix
        fullRecording.append(contentsOf: tail)
        let result = await controller.finish(canonicalSamples: fullRecording)
        XCTAssertEqual(result?.text, "Direct tail complete")

        let appended = await decoder.appendedCounts
        let appendedSum = appended.reduce(0, +)
        let rawRemaining = await decoder.finishedRemainingCount
        let finishedRemaining = try XCTUnwrap(rawRemaining)
        XCTAssertGreaterThan(appendedSum, 0)
        XCTAssertEqual(appendedSum + finishedRemaining, fullRecording.count)
        XCTAssertGreaterThanOrEqual(finishedRemaining, 8_000 + tail.count)
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
    }
}

private actor DirectFinishStreamDecoder: DictationStreamingDecoder {
    private(set) var appendedCounts: [Int] = []
    private(set) var finishedRemainingCount: Int?
    private var appendWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForAppend() async {
        if !appendedCounts.isEmpty { return }
        await withCheckedContinuation { appendWaiters.append($0) }
    }

    func append(_ samples: [Float]) async throws -> String {
        appendedCounts.append(samples.count)
        appendWaiters.forEach { $0.resume() }
        appendWaiters.removeAll()
        return "Partial"
    }

    func finish() async throws -> DetailedTranscription {
        .init(text: "Chunked fallback", tokenTimings: [])
    }

    func finish(remainingSamples: [Float]) async throws -> DetailedTranscription {
        finishedRemainingCount = remainingSamples.count
        return .init(text: "Direct tail complete", tokenTimings: [])
    }

    func cancel() async {}
}

private final class DirectFinishStreamingTranscriber: StreamingDictationTranscriber, Sendable {
    let decoder: DirectFinishStreamDecoder
    init(decoder: DirectFinishStreamDecoder) { self.decoder = decoder }
    let id = "test-direct-finish-stream"
    let displayName = "Test"
    let description = "Test"
    let isLoaded = true
    let isDownloaded = true
    let requiresDownload = false
    let downloadSizeBytes: Int64 = 0
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func unload() {}
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder { decoder }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "Batch" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "Batch" }
}

private actor ExclusiveLeaseTracker {
    private(set) var isLocked = false
    func acquire() { isLocked = true }
    func release() { isLocked = false }
}

private actor RecordingStreamDecoder: DictationStreamingDecoder {
    private(set) var samples: [Float] = []
    private(set) var cancelled = false
    private var started: [CheckedContinuation<Void, Never>] = []
    private var blocked: CheckedContinuation<Void, Never>?
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var blockedFinish: CheckedContinuation<Void, Never>?
    private var finishStarted = false
    private let blockAppend: Bool
    private let blockFinish: Bool
    private let exclusiveLease: ExclusiveLeaseTracker?
    init(blockAppend: Bool = false, blockFinish: Bool = false, exclusiveLease: ExclusiveLeaseTracker? = nil) {
        self.blockAppend = blockAppend
        self.blockFinish = blockFinish
        self.exclusiveLease = exclusiveLease
    }
    func waitForAppend() async {
        if !samples.isEmpty { return }
        await withCheckedContinuation { started.append($0) }
    }
    func append(_ samples: [Float]) async throws -> String {
        await exclusiveLease?.acquire()
        self.samples += samples
        started.forEach { $0.resume() }; started = []
        if blockAppend { await withCheckedContinuation { blocked = $0 } }
        await exclusiveLease?.release()
        return "Partial"
    }
    func unblock() { blocked?.resume(); blocked = nil }
    func waitForFinish() async {
        if finishStarted { return }
        await withCheckedContinuation { finishWaiters.append($0) }
    }
    func unblockFinish() { blockedFinish?.resume(); blockedFinish = nil }
    func finish() async throws -> DetailedTranscription {
        finishStarted = true
        finishWaiters.forEach { $0.resume() }; finishWaiters = []
        if blockFinish { await withCheckedContinuation { blockedFinish = $0 } }
        return .init(text: "Complete transcript", tokenTimings: [])
    }
    func cancel() async { cancelled = true }
}

private actor FailingStreamDecoder: DictationStreamingDecoder {
    enum TestFailure: Error { case boom }
    func append(_ samples: [Float]) async throws -> String {
        throw TestFailure.boom
    }
    func finish() async throws -> DetailedTranscription {
        throw TestFailure.boom
    }
    func cancel() async {}
}

private final class FailingStreamingTranscriber: StreamingDictationTranscriber, Sendable {
    let decoder: FailingStreamDecoder
    init(decoder: FailingStreamDecoder) { self.decoder = decoder }
    let id = "test-failing-stream"
    let displayName = "Test"
    let description = "Test"
    let isLoaded = true
    let isDownloaded = true
    let requiresDownload = false
    let downloadSizeBytes: Int64 = 0
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func unload() {}
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder { decoder }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "Batch" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "Batch" }
}

private final class StreamingTestTranscriber: StreamingDictationTranscriber, @unchecked Sendable {
    let decoder: RecordingStreamDecoder
    init(decoder: RecordingStreamDecoder) { self.decoder = decoder }
    let id = "test-stream"
    let displayName = "Test"
    let description = "Test"
    let isLoaded = true
    let isDownloaded = true
    let requiresDownload = false
    let downloadSizeBytes: Int64 = 0
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = false
    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func unload() {}
    func makeDictationStream(language: String?) async throws -> any DictationStreamingDecoder { decoder }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "Batch" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "Batch" }
}
