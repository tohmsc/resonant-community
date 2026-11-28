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
    init(blockAppend: Bool = false, blockFinish: Bool = false) {
        self.blockAppend = blockAppend
        self.blockFinish = blockFinish
    }
    func waitForAppend() async {
        if !samples.isEmpty { return }
        await withCheckedContinuation { started.append($0) }
    }
    func append(_ samples: [Float]) async throws -> String {
        self.samples += samples
        started.forEach { $0.resume() }; started = []
        if blockAppend { await withCheckedContinuation { blocked = $0 } }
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
