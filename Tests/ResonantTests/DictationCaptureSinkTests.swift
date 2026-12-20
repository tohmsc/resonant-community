import AVFoundation
import CoreMedia
import XCTest
@testable import Resonant

private func temporaryCaptureURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("capture-sink-\(UUID().uuidString).caf")
}

private func readInt16Samples(_ url: URL) throws -> [Int16] {
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
    XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
    XCTAssertEqual(file.processingFormat.channelCount, 1)
    guard file.length > 0 else { return [] }
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(
        pcmFormat: file.processingFormat,
        frameCapacity: AVAudioFrameCount(file.length)
    ))
    // One read may return fewer frames than asked for.
    var samples: [Int16] = []
    while file.framePosition < file.length {
        try file.read(into: buffer)
        guard buffer.frameLength > 0 else { break }
        let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
    return samples
}

private func ramp(_ range: Range<Int>) -> [Int16] {
    range.map { Int16(truncatingIfNeeded: $0 % 30_000) }
}

final class DictationCAFWriterTests: XCTestCase {
    func testFinalizedFileReadsBackSampleForSample() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = ramp(0..<20_000)

        let writer = try DictationCAFWriter(url: url)
        try Array(samples[0..<7_000]).withUnsafeBufferPointer { try writer.append($0) }
        try Array(samples[7_000...]).withUnsafeBufferPointer { try writer.append($0) }
        try writer.finalize()

        XCTAssertEqual(writer.frameCount, samples.count)
        XCTAssertEqual(try readInt16Samples(url), samples)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertEqual(size, DictationCAFWriter.headerByteCount + samples.count * 2)
    }

    func testFlushedAudioIsReadableBeforeFinalize() throws {
        // A killed process never finalizes; what reached the disk must still load.
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = ramp(0..<16_000)

        let writer = try DictationCAFWriter(url: url)
        try samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.flush()

        XCTAssertEqual(try readInt16Samples(url), samples)
        let decoded = try DictationAudioAnalyzer.loadMono16kSamples(from: url)
        XCTAssertEqual(decoded.count, samples.count)
        try writer.finalize()
    }

    func testFinalizeIsIdempotentAndStopsWrites() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try DictationCAFWriter(url: url)
        try ramp(0..<100).withUnsafeBufferPointer { try writer.append($0) }
        try writer.finalize()
        try writer.finalize()
        try ramp(0..<100).withUnsafeBufferPointer { try writer.append($0) }
        XCTAssertEqual(try readInt16Samples(url).count, 100)
    }
}

final class DictationCaptureSinkTests: XCTestCase {
    func testAudioFromKeyDownOpensTheRecording() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()

        sink.arm()
        sink.append(ramp(0..<800), arrivalUptime: 10.0)
        sink.append(ramp(800..<1_600), arrivalUptime: 10.05)
        XCTAssertTrue(sink.hasAudio)
        XCTAssertFalse(sink.isRecording)

        let token = try sink.beginRecording(to: url)
        XCTAssertTrue(sink.isRecording)
        sink.append(ramp(1_600..<4_000), arrivalUptime: 10.1)
        let summary = try XCTUnwrap(sink.finish(token))

        XCTAssertEqual(summary.url, url)
        XCTAssertEqual(summary.frameCount, 4_000)
        XCTAssertEqual(summary.preRollFrameCount, 1_600)
        XCTAssertNil(summary.writeFailure)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<4_000))
        XCTAssertFalse(sink.isArmed)
        XCTAssertFalse(sink.hasAudio)
    }

    func testFirstAudioUptimeIsTheFirstKeptBuffer() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        sink.append(ramp(0..<100), arrivalUptime: 1.0)
        XCTAssertNil(sink.firstAudioUptime)
        sink.arm()
        sink.append(ramp(0..<100), arrivalUptime: 2.0)
        sink.append(ramp(0..<100), arrivalUptime: 3.0)
        XCTAssertEqual(sink.firstAudioUptime, 2.0)
        let token = try sink.beginRecording(to: url)
        XCTAssertEqual(sink.firstAudioUptime, 2.0)
        sink.abort(token)
    }

    func testIdleDeliveryIsNotedButNotKept() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()

        sink.append(ramp(0..<500), arrivalUptime: 4.0)
        XCTAssertEqual(sink.lastDeliveryUptime, 4.0)
        XCTAssertFalse(sink.hasAudio)
        sink.noteDelivery(at: 5.0)
        XCTAssertEqual(sink.lastDeliveryUptime, 5.0)

        let token = try sink.beginRecording(to: url)
        sink.append(ramp(0..<300), arrivalUptime: 6.0)
        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.frameCount, 300)
        XCTAssertEqual(summary.preRollFrameCount, 0)
    }

    func testRetainedAudioKeepsTheOldestSamplesAtTheCap() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink(maximumRetainedSamples: 1_000)
        sink.arm()
        sink.append(ramp(0..<800), arrivalUptime: 1)
        sink.append(ramp(800..<1_600), arrivalUptime: 2)
        sink.append(ramp(1_600..<2_400), arrivalUptime: 3)

        let token = try sink.beginRecording(to: url)
        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.preRollFrameCount, 1_000)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<1_000))
    }

    func testDisarmDropsUnusedAudioButNeverARecording() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        sink.arm()
        sink.append(ramp(0..<500), arrivalUptime: 1)
        sink.disarm()
        XCTAssertFalse(sink.isArmed)

        sink.arm()
        sink.append(ramp(500..<700), arrivalUptime: 2)
        let token = try sink.beginRecording(to: url)
        sink.disarm()
        XCTAssertTrue(sink.isRecording)
        sink.append(ramp(700..<900), arrivalUptime: 3)
        XCTAssertEqual(try XCTUnwrap(sink.finish(token)).frameCount, 400)
        XCTAssertEqual(try readInt16Samples(url), ramp(500..<900))
    }

    func testRepeatedArmKeepsAudioSinceTheFirstArm() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        sink.arm()
        sink.append(ramp(0..<300), arrivalUptime: 1)
        sink.arm()
        sink.append(ramp(300..<600), arrivalUptime: 2)
        let token = try sink.beginRecording(to: url)
        XCTAssertEqual(try XCTUnwrap(sink.finish(token)).frameCount, 600)
    }

    func testExpiringArmDropsAudioThatNeverBecameARecording() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let now = ProcessInfo.processInfo.systemUptime

        sink.arm(expiresAfter: 0.05)
        sink.append(ramp(0..<400), arrivalUptime: now)
        XCTAssertTrue(sink.hasAudio)
        // The next buffer after the deadline drops what was kept.
        sink.append(ramp(400..<800), arrivalUptime: now + 1)
        XCTAssertFalse(sink.isArmed)
        XCTAssertFalse(sink.hasAudio)

        let token = try sink.beginRecording(to: url)
        sink.append(ramp(800..<1_000), arrivalUptime: now + 2)
        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.preRollFrameCount, 0)
        XCTAssertEqual(try readInt16Samples(url), ramp(800..<1_000))
    }

    func testExpiredArmIsNotWrittenEvenWithoutALaterBuffer() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        sink.arm(expiresAfter: 0.01)
        sink.append(ramp(0..<400), arrivalUptime: ProcessInfo.processInfo.systemUptime)
        usleep(30_000)
        XCTAssertFalse(sink.isArmed)
        let token = try sink.beginRecording(to: url)
        XCTAssertEqual(try XCTUnwrap(sink.finish(token)).frameCount, 0)
    }

    func testMainActorArmTakesOverAnExpiringArm() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let now = ProcessInfo.processInfo.systemUptime

        // Event-tap thread arms at the press; the main actor confirms later.
        sink.arm(expiresAfter: 0.5)
        sink.append(ramp(0..<400), arrivalUptime: now)
        sink.arm()
        sink.append(ramp(400..<800), arrivalUptime: now + 5)
        XCTAssertTrue(sink.isArmed)

        let token = try sink.beginRecording(to: url)
        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.preRollFrameCount, 800)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<800))
    }

    func testExpiringArmNeverShortensAnActiveRecording() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let now = ProcessInfo.processInfo.systemUptime
        let token = try sink.beginRecording(to: url)
        // The press that stops a toggle dictation also reaches the event tap.
        sink.arm(expiresAfter: 0.01)
        sink.append(ramp(0..<400), arrivalUptime: now + 10)
        XCTAssertTrue(sink.isRecording)
        XCTAssertEqual(try XCTUnwrap(sink.finish(token)).frameCount, 400)
    }

    func testStaleTokenCannotCloseANewerRecording() throws {
        let first = temporaryCaptureURL()
        let second = temporaryCaptureURL()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let sink = DictationCaptureSink()
        let firstToken = try sink.beginRecording(to: first)
        sink.append(ramp(0..<200), arrivalUptime: 1)
        XCTAssertNotNil(sink.finish(firstToken))

        let secondToken = try sink.beginRecording(to: second)
        sink.append(ramp(0..<200), arrivalUptime: 2)
        sink.abort(firstToken)
        XCTAssertNil(sink.finish(firstToken))
        XCTAssertTrue(sink.isRecording)
        sink.append(ramp(200..<400), arrivalUptime: 3)
        XCTAssertEqual(try XCTUnwrap(sink.finish(secondToken)).frameCount, 400)
        XCTAssertEqual(try readInt16Samples(second), ramp(0..<400))
    }

    func testAbortLeavesAValidFile() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let token = try sink.beginRecording(to: url)
        sink.append(ramp(0..<2_000), arrivalUptime: 1)
        sink.abort(token)
        XCTAssertFalse(sink.isRecording)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<2_000))
    }

    func testBeginRecordingFailsForAnUnwritableLocation() {
        let sink = DictationCaptureSink()
        let url = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/capture.caf")
        XCTAssertThrowsError(try sink.beginRecording(to: url))
        XCTAssertFalse(sink.isRecording)
    }

    func testAveragePowerCoversTheAudioSinceLastRead() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let token = try sink.beginRecording(to: url)
        XCTAssertEqual(sink.consumeAveragePower(), -160)

        sink.append([Int16](repeating: 16_384, count: 160), arrivalUptime: 1)
        XCTAssertEqual(sink.consumeAveragePower(), -6.02, accuracy: 0.05)

        // Half the window silent: mean power drops by 3 dB.
        sink.append([Int16](repeating: 0, count: 160), arrivalUptime: 2)
        sink.append([Int16](repeating: 16_384, count: 160), arrivalUptime: 3)
        XCTAssertEqual(sink.consumeAveragePower(), -9.03, accuracy: 0.05)
        XCTAssertEqual(sink.consumeAveragePower(), -160)
        sink.abort(token)
    }

    func testNoSampleIsLostOrRepeatedWhenRecordingBeginsMidStream() throws {
        // Buffers keep arriving on the capture queue while `start` opens the file.
        for _ in 0..<20 {
            let url = temporaryCaptureURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let sink = DictationCaptureSink()
            sink.arm()

            let total = 400
            let chunk = 160
            let producer = DispatchQueue(label: "capture-sink-test-producer")
            let done = expectation(description: "producer finished")
            producer.async {
                for index in 0..<total {
                    sink.append(ramp((index * chunk)..<((index + 1) * chunk)), arrivalUptime: Double(index))
                }
                done.fulfill()
            }
            usleep(UInt32.random(in: 0...400))
            let token = try sink.beginRecording(to: url)
            wait(for: [done], timeout: 10)
            let summary = try XCTUnwrap(sink.finish(token))

            XCTAssertEqual(summary.frameCount, total * chunk)
            let recorded = try readInt16Samples(url)
            let expected = ramp(0..<(total * chunk))
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
            XCTAssertEqual(size, DictationCAFWriter.headerByteCount + expected.count * 2)
            XCTAssertEqual(recorded.count, expected.count)
            let firstMismatch = zip(recorded, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            XCTAssertNil(firstMismatch, "first differing sample; pre-roll was \(summary.preRollFrameCount) frames")
        }
    }

    // MARK: Digital silence

    func testIdleDeliveryTracksSignalSeparatelyFromDelivery() {
        let sink = DictationCaptureSink()
        XCTAssertNil(sink.lastNonZeroDeliveryUptime)
        XCTAssertNil(sink.digitalSilenceStartUptime)

        sink.noteDelivery(at: 1.0, hasNonZeroSignal: false)
        sink.noteDelivery(at: 1.1, hasNonZeroSignal: false)
        XCTAssertEqual(sink.lastDeliveryUptime, 1.1)
        XCTAssertNil(sink.lastNonZeroDeliveryUptime)
        // The run is dated from its first zero-only buffer.
        XCTAssertEqual(sink.digitalSilenceStartUptime, 1.0)

        sink.noteDelivery(at: 1.2, hasNonZeroSignal: true)
        XCTAssertEqual(sink.lastNonZeroDeliveryUptime, 1.2)
        XCTAssertNil(sink.digitalSilenceStartUptime)

        sink.noteDelivery(at: 1.3, hasNonZeroSignal: false)
        XCTAssertEqual(sink.lastNonZeroDeliveryUptime, 1.2)
        XCTAssertEqual(sink.digitalSilenceStartUptime, 1.3)

        // Existing callers that cannot inspect samples count as signal.
        sink.noteDelivery(at: 1.4)
        XCTAssertEqual(sink.lastNonZeroDeliveryUptime, 1.4)
        XCTAssertNil(sink.digitalSilenceStartUptime)
    }

    func testAppendTracksSignalWhetherOrNotAudioIsKept() {
        let sink = DictationCaptureSink()
        sink.append([Int16](repeating: 0, count: 160), arrivalUptime: 2.0)
        XCTAssertEqual(sink.lastDeliveryUptime, 2.0)
        XCTAssertNil(sink.lastNonZeroDeliveryUptime)
        XCTAssertEqual(sink.digitalSilenceStartUptime, 2.0)
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)

        // One quiet sample is enough: real noise floors are never exactly zero.
        var nearlySilent = [Int16](repeating: 0, count: 160)
        nearlySilent[159] = -1
        sink.append(nearlySilent, arrivalUptime: 2.1)
        XCTAssertEqual(sink.lastNonZeroDeliveryUptime, 2.1)
        XCTAssertNil(sink.digitalSilenceStartUptime)
        // Nothing was kept, so the next capture has not seen signal yet.
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)
    }

    func testSummaryReportsAZeroOnlyRecording() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        sink.arm()
        sink.append([Int16](repeating: 0, count: 320), arrivalUptime: 1)
        let token = try sink.beginRecording(to: url)
        sink.append([Int16](repeating: 0, count: 320), arrivalUptime: 2)
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)
        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.frameCount, 640)
        XCTAssertFalse(summary.hasNonZeroAudio)
    }

    func testSummaryReportsSignalFromPreRollOrRecording() throws {
        let preRollURL = temporaryCaptureURL()
        let recordingURL = temporaryCaptureURL()
        defer {
            try? FileManager.default.removeItem(at: preRollURL)
            try? FileManager.default.removeItem(at: recordingURL)
        }
        let sink = DictationCaptureSink()

        sink.arm()
        sink.append(ramp(1..<161), arrivalUptime: 1)
        let first = try sink.beginRecording(to: preRollURL)
        sink.append([Int16](repeating: 0, count: 160), arrivalUptime: 2)
        XCTAssertTrue(sink.currentCaptureHasNonZeroAudio)
        XCTAssertEqual(sink.finish(first)?.hasNonZeroAudio, true)
        // Finishing resets the flag so the next capture starts unproven.
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)

        let second = try sink.beginRecording(to: recordingURL)
        sink.append([Int16](repeating: 0, count: 160), arrivalUptime: 3)
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)
        sink.append(ramp(1..<161), arrivalUptime: 4)
        XCTAssertTrue(sink.currentCaptureHasNonZeroAudio)
        XCTAssertEqual(sink.finish(second)?.hasNonZeroAudio, true)
    }

    func testFreshArmForgetsSignalFromAnAbandonedPress() {
        let sink = DictationCaptureSink()
        sink.arm()
        sink.append(ramp(1..<161), arrivalUptime: 1)
        XCTAssertTrue(sink.currentCaptureHasNonZeroAudio)
        sink.disarm()
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)
        sink.arm()
        sink.append([Int16](repeating: 0, count: 160), arrivalUptime: 2)
        XCTAssertFalse(sink.currentCaptureHasNonZeroAudio)
        // Signal history outlives captures: it describes the microphone.
        XCTAssertEqual(sink.lastNonZeroDeliveryUptime, 1)
        sink.disarm()
    }

    func testArmDoesNotBlockWhileDiskWriteHoldsIOLock() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let firstFlush = LockedBool(false)
        sink.onBeforeDiskWriteForTesting = {
            if firstFlush.exchangeTrue() {
                writeEntered.signal()
                _ = releaseWrite.wait(timeout: .now() + 5)
            }
        }

        let token = try sink.beginRecording(to: url)
        let firstChunk = ramp(0..<1_600)
        let tailChunk = ramp(1_600..<2_000)
        let writerDone = expectation(description: "writer finished")
        DispatchQueue.global(qos: .userInitiated).async {
            sink.append(firstChunk, arrivalUptime: 1.0)
            sink.append(tailChunk, arrivalUptime: 1.1)
            writerDone.fulfill()
        }

        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2), .success)
        let armFinishedBeforeWriteReleased = LockedBool(false)
        let armDone = expectation(description: "arm completed off ioLock")
        DispatchQueue.global(qos: .userInteractive).async {
            sink.arm(expiresAfter: 10)
            armFinishedBeforeWriteReleased.setTrue()
            armDone.fulfill()
        }
        wait(for: [armDone], timeout: 1.0)
        XCTAssertTrue(armFinishedBeforeWriteReleased.value)

        releaseWrite.signal()
        wait(for: [writerDone], timeout: 2.0)
        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.frameCount, 2_000)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<2_000))
    }

    @MainActor
    func testPreRollSyncsToStreamingBufferBeforeAndAfterBeginRecording() async throws {
        let preRoll = (0..<4_000).map { Int16(truncatingIfNeeded: (($0 * 73 + 19) % 16_384) - 8_192) }
        let active = (0..<28_000).map { Int16(truncatingIfNeeded: ((($0 + 4_000) * 73 + 19) % 16_384) - 8_192) }
        let fullExpected = preRoll + active

        for enableBeforeBeginRecording in [true, false] {
            let url = temporaryCaptureURL()
            defer { try? FileManager.default.removeItem(at: url) }

            let sink = DictationCaptureSink()
            let buffer = DictationStreamingAudioBuffer()
            let decoder = SinkTestStreamDecoder()
            let transcriber = SinkTestStreamingTranscriber(decoder: decoder)
            let controller = DictationStreamingController()

            sink.arm(expiresAfter: 10)
            sink.append(preRoll, arrivalUptime: 10.0)

            let token: UInt64
            if enableBeforeBeginRecording {
                sink.enableStreaming(buffer)
                controller.begin(buffer: buffer, transcriber: transcriber, language: "en")
                token = try sink.beginRecording(to: url)
            } else {
                token = try sink.beginRecording(to: url)
                sink.enableStreaming(buffer)
                controller.begin(buffer: buffer, transcriber: transcriber, language: "en")
            }

            for offset in stride(from: 0, to: active.count, by: 800) {
                let end = min(offset + 800, active.count)
                sink.append(Array(active[offset..<end]), arrivalUptime: 10.25 + Double(offset) / 16_000.0)
            }
            let reachedThreshold = await decoder.waitUntilAppended(atLeast: 16_000)
            XCTAssertTrue(reachedThreshold)
            let summary = try XCTUnwrap(sink.finish(token))
            XCTAssertEqual(summary.preRollFrameCount, 4_000)
            XCTAssertEqual(try readInt16Samples(url), fullExpected)

            let result = await controller.finish(canonicalSamples: nil, audioURL: url)
            XCTAssertEqual(result?.text, "Complete")
            XCTAssertEqual(controller.lastOutcome, "reused_stream")
            let decoded = await decoder.samples
            XCTAssertEqual(decoded.count, fullExpected.count)
            XCTAssertEqual(decoded, fullExpected.map { Float($0) / 32_768 })
        }
    }

    @MainActor
    func testNormalStopSequenceFinishSealDisarmReusesNemotronStream() async throws {
        let preRoll = (0..<4_000).map { Int16(truncatingIfNeeded: (($0 * 73 + 19) % 16_384) - 8_192) }
        let active = (0..<28_000).map { Int16(truncatingIfNeeded: ((($0 + 4_000) * 73 + 19) % 16_384) - 8_192) }
        let fullExpected = preRoll + active

        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let sink = DictationCaptureSink()
        let buffer = DictationStreamingAudioBuffer()
        let decoder = SinkTestStreamDecoder()
        let transcriber = SinkTestStreamingTranscriber(decoder: decoder)
        let controller = DictationStreamingController()

        sink.arm(expiresAfter: 10)
        sink.append(preRoll, arrivalUptime: 10.0)

        let token = try sink.beginRecording(to: url)
        sink.enableStreaming(buffer)
        controller.begin(buffer: buffer, transcriber: transcriber, language: "en")

        for offset in stride(from: 0, to: active.count, by: 800) {
            let end = min(offset + 800, active.count)
            sink.append(Array(active[offset..<end]), arrivalUptime: 10.25 + Double(offset) / 16_000.0)
        }
        let reachedThreshold = await decoder.waitUntilAppended(atLeast: 16_000)
        XCTAssertTrue(reachedThreshold)

        // Exact production AudioRecorder.completeFinalization sequence:
        // finish(token) -> buffer.seal() -> retirePreRoll()/disarm() -> controller.finish(...)
        let summary = try XCTUnwrap(sink.finish(token))
        buffer.seal()
        sink.disarm()

        XCTAssertTrue(buffer.isValid, "disarm() after finish(token) must not reset detached streaming buffer")
        XCTAssertTrue(buffer.isSealed)
        XCTAssertEqual(summary.preRollFrameCount, 4_000)

        let result = await controller.finish(canonicalSamples: nil, audioURL: url)
        XCTAssertEqual(result?.text, "Complete")
        XCTAssertEqual(controller.lastOutcome, "reused_stream")
        let decoded = await decoder.samples
        XCTAssertEqual(decoded, fullExpected.map { Float($0) / 32_768 })
    }

    func testFinishSeesFinalNonZeroChunkMetadataAndWaitsForCommittedDelivery() async throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let sink = DictationCaptureSink()
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let pauseFinalChunk = LockedBool(false)
        sink.onBeforeDiskWriteForTesting = {
            if pauseFinalChunk.value {
                pauseFinalChunk.setValue(false)
                writeEntered.signal()
                _ = releaseWrite.wait(timeout: .now() + 5)
            }
        }

        let token = try sink.beginRecording(to: url)
        let silencePrefix = [Int16](repeating: 0, count: 1_600)
        sink.append(silencePrefix, arrivalUptime: 50.0)
        XCTAssertEqual(sink.lastCommittedDeliveryUptime(for: token), 50.0)

        // Next chunk triggers DictationCAFWriter.flush() (>= 3200 bytes) and holds the ONLY non-zero samples.
        let finalNonZeroChunk = ramp(1..<2_401)
        let finalUptime = 50.5
        pauseFinalChunk.setValue(true)

        let appendDone = expectation(description: "final chunk committed")
        DispatchQueue.global(qos: .userInitiated).async {
            sink.append(finalNonZeroChunk, arrivalUptime: finalUptime)
            appendDone.fulfill()
        }

        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2), .success)
        // Before ioLock releases and commits metadata, committed delivery must still reflect 50.0 (not 50.5).
        XCTAssertEqual(sink.lastCommittedDeliveryUptime(for: token), 50.0)

        releaseWrite.signal()
        await fulfillment(of: [appendDone], timeout: 2)
        XCTAssertEqual(sink.lastCommittedDeliveryUptime(for: token), finalUptime)

        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertEqual(summary.frameCount, 4_000)
        XCTAssertTrue(summary.hasNonZeroAudio)
        XCTAssertEqual(try readInt16Samples(url), silencePrefix + finalNonZeroChunk)
    }

    func testExpiredPreRollResetsAttachedStreamingBuffer() {
        let sink = DictationCaptureSink()
        let buffer = DictationStreamingAudioBuffer()
        let now = ProcessInfo.processInfo.systemUptime
        sink.arm(expiresAfter: 0.05)
        sink.enableStreaming(buffer)
        sink.append(ramp(0..<400), arrivalUptime: now)
        XCTAssertTrue(buffer.isValid)

        sink.append(ramp(400..<800), arrivalUptime: now + 1.0)
        XCTAssertFalse(sink.isArmed)
        XCTAssertFalse(buffer.isValid)
        XCTAssertFalse(buffer.isEnabled)
    }

    func testFinishWithEffectiveEndUptimeTrimsPostReleaseGapAudio() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()

        sink.arm()
        sink.append(ramp(0..<1_280), arrivalUptime: 100.08)
        let token = try sink.beginRecording(to: url)
        sink.append(ramp(1_280..<2_560), arrivalUptime: 100.16)
        sink.append(ramp(2_560..<5_440), arrivalUptime: 100.34)
        sink.append(ramp(5_440..<8_320), arrivalUptime: 100.52)

        // Keeps 50 ms tolerance past effectiveEndUptime (100.16 -> 100.21 = 2_560 + 800 frames).
        let summary = try XCTUnwrap(sink.finish(token, effectiveEndUptime: 100.16))
        XCTAssertEqual(summary.frameCount, 3_360)
        XCTAssertEqual(summary.preRollFrameCount, 1_280)
        XCTAssertFalse(summary.trimmedToEmpty)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<3_360))
    }

    func testFinishWithEffectiveEndUptimeInterpolatesStraddlingChunk() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()

        sink.arm()
        let token = try sink.beginRecording(to: url)
        sink.append(ramp(0..<1_600), arrivalUptime: 100.10)
        sink.append(ramp(1_600..<3_200), arrivalUptime: 100.20)
        sink.append(ramp(3_200..<4_800), arrivalUptime: 100.30)

        // With 50 ms tolerance, effectiveEndUptime 100.10 cuts off at 100.15 (halfway through chunk 2).
        let summary = try XCTUnwrap(sink.finish(token, effectiveEndUptime: 100.10))
        XCTAssertEqual(summary.frameCount, 2_400)
        XCTAssertFalse(summary.trimmedToEmpty)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<2_400))
    }

    func testFinishWithEffectiveEndUptimeHandlesColdStartTrimToEmpty() throws {
        do {
            let url = temporaryCaptureURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let sink = DictationCaptureSink()

            sink.arm()
            sink.append(ramp(1..<801), arrivalUptime: 100.30)
            let token = try sink.beginRecording(to: url)

            // Chunk starts at 100.25, past cutoff 100.18 + 0.05 = 100.23.
            let summary = try XCTUnwrap(sink.finish(token, effectiveEndUptime: 100.18))
            XCTAssertEqual(summary.frameCount, 0)
            XCTAssertEqual(summary.preRollFrameCount, 0)
            XCTAssertTrue(summary.trimmedToEmpty)
            XCTAssertTrue(summary.hasNonZeroAudio)
            XCTAssertEqual(try readInt16Samples(url), [])
        }

        // Audio arriving just past release inside the 50 ms tolerance is preserved rather than clipped.
        do {
            let url = temporaryCaptureURL()
            defer { try? FileManager.default.removeItem(at: url) }
            let sink = DictationCaptureSink()

            sink.arm()
            sink.append(ramp(1..<801), arrivalUptime: 100.25)
            let token = try sink.beginRecording(to: url)

            let summary = try XCTUnwrap(sink.finish(token, effectiveEndUptime: 100.18))
            XCTAssertEqual(summary.frameCount, 480)
            XCTAssertFalse(summary.trimmedToEmpty)
            XCTAssertEqual(try readInt16Samples(url), ramp(1..<481))
        }
    }

    func testFinishMirrorsCanonicalSamplesMatchingDiskCAF() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()

        sink.arm()
        sink.append(ramp(0..<800), arrivalUptime: 10.0)
        let token = try sink.beginRecording(to: url)
        sink.append(ramp(800..<2_400), arrivalUptime: 10.1)

        let summary = try XCTUnwrap(sink.finish(token))
        let mirrored = try XCTUnwrap(summary.canonicalSamples)
        let decoded = try DictationAudioAnalyzer.loadMono16kSamples(from: url)

        XCTAssertEqual(mirrored.count, 2_400)
        XCTAssertEqual(mirrored.count, decoded.count)
        for index in mirrored.indices {
            XCTAssertEqual(mirrored[index], decoded[index], accuracy: 1e-4)
        }
    }

    func testFinishTrimsCanonicalSamplesToEffectiveEndUptime() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()

        sink.arm()
        sink.append(ramp(1..<1_601), arrivalUptime: 100.10)
        let token = try sink.beginRecording(to: url)
        sink.append(ramp(1_601..<3_201), arrivalUptime: 100.20)

        let summary = try XCTUnwrap(sink.finish(token, effectiveEndUptime: 100.10))
        let mirrored = try XCTUnwrap(summary.canonicalSamples)
        let decoded = try DictationAudioAnalyzer.loadMono16kSamples(from: url)

        XCTAssertEqual(summary.frameCount, 2_400)
        XCTAssertEqual(mirrored.count, 2_400)
        XCTAssertEqual(mirrored.count, decoded.count)
        for index in mirrored.indices {
            XCTAssertEqual(mirrored[index], decoded[index], accuracy: 1e-4)
        }
    }

    func testFinishDropsCanonicalSamplesWhenOverInMemoryCap() throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink(maximumInMemorySamples: 1_500)

        let token = try sink.beginRecording(to: url)
        sink.append(ramp(0..<1_000), arrivalUptime: 10.0)
        sink.append(ramp(1_000..<2_000), arrivalUptime: 10.1)

        let summary = try XCTUnwrap(sink.finish(token))
        XCTAssertNil(summary.canonicalSamples)
        XCTAssertEqual(summary.frameCount, 2_000)
        XCTAssertEqual(try readInt16Samples(url), ramp(0..<2_000))
    }

    func testWaitForCommittedDeliveryWakesImmediatelyOnCommitAndRespectsTimeout() async throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let token = try sink.beginRecording(to: url)

        // Already committed before requestedAt: returns immediately even with long timeout.
        sink.append(ramp(0..<160), arrivalUptime: 20.0)
        let fastStart = ContinuousClock.now
        await sink.waitForCommittedDelivery(for: token, atOrAfter: 20.0, timeout: 1.0)
        XCTAssertLessThan(fastStart.duration(to: .now), .milliseconds(50))

        // Unblocked immediately when matching chunk commits mid-wait.
        let waiterStart = ContinuousClock.now
        let commitTask = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(15))
            sink.append(ramp(160..<320), arrivalUptime: 25.0)
        }
        await sink.waitForCommittedDelivery(for: token, atOrAfter: 25.0, timeout: 1.0)
        await commitTask.value
        XCTAssertLessThan(waiterStart.duration(to: .now), .milliseconds(250))

        // Timeout expires cleanly when no subsequent buffer arrives.
        let timeoutStart = ContinuousClock.now
        await sink.waitForCommittedDelivery(for: token, atOrAfter: 30.0, timeout: 0.03)
        XCTAssertLessThan(timeoutStart.duration(to: .now), .milliseconds(250))
        _ = sink.finish(token)
    }

    func testWaitForCommittedDeliveryUnblocksOnTaskCancellation() async throws {
        let url = temporaryCaptureURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = DictationCaptureSink()
        let token = try sink.beginRecording(to: url)

        let started = ContinuousClock.now
        let waitTask = Task {
            await sink.waitForCommittedDelivery(for: token, atOrAfter: 99.0, timeout: 5.0)
        }
        try? await Task.sleep(for: .milliseconds(15))
        waitTask.cancel()
        await waitTask.value
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(300))
        _ = sink.finish(token)
    }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(_ value: Bool) { storage = value }
    var value: Bool { lock.withLock { storage } }
    func setTrue() { lock.withLock { storage = true } }
    func setValue(_ newValue: Bool) { lock.withLock { storage = newValue } }
    func exchangeTrue() -> Bool {
        lock.withLock {
            if storage { return false }
            storage = true
            return true
        }
    }
}

private actor SinkTestStreamDecoder: DictationStreamingDecoder {
    private(set) var samples: [Float] = []
    private var waiters: [(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>)] = []

    func append(_ samples: [Float]) async throws -> String {
        self.samples.append(contentsOf: samples)
        let current = self.samples.count
        var remaining: [(id: UUID, target: Int, cont: CheckedContinuation<Bool, Never>)] = []
        for entry in waiters {
            if current >= entry.target { entry.cont.resume(returning: true) }
            else { remaining.append(entry) }
        }
        waiters = remaining
        return "Partial"
    }

    func waitUntilAppended(atLeast target: Int, timeout: Duration = .seconds(3)) async -> Bool {
        if samples.count >= target { return true }
        let waiterID = UUID()
        return await withCheckedContinuation { cont in
            waiters.append((waiterID, target, cont))
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expireWaiter(id: waiterID)
            }
        }
    }

    private func expireWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let entry = waiters.remove(at: idx)
        entry.cont.resume(returning: samples.count >= entry.target)
    }

    func finish() async throws -> DetailedTranscription {
        DetailedTranscription(text: "Complete", tokenTimings: [])
    }

    func cancel() async {}
}

private final class SinkTestStreamingTranscriber: StreamingDictationTranscriber, @unchecked Sendable {
    let decoder: SinkTestStreamDecoder
    init(decoder: SinkTestStreamDecoder) { self.decoder = decoder }
    let id = "sink-test-stream"
    let displayName = "SinkTestStream"
    let description = "SinkTestStream"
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

final class CaptureStallPolicyTests: XCTestCase {
    func testHealthyDeliveryNeverRestarts() {
        XCTAssertFalse(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: 30, secondsSinceLastDelivery: 0.02, restartsSoFar: 0
        ))
        XCTAssertFalse(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: 30,
            secondsSinceLastDelivery: CaptureStallPolicy.stalledAfterSeconds - 0.01,
            restartsSoFar: 0
        ))
    }

    func testDeliveryThatStopsMidCaptureRestarts() {
        XCTAssertTrue(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: 30,
            secondsSinceLastDelivery: CaptureStallPolicy.stalledAfterSeconds,
            restartsSoFar: 0
        ))
    }

    func testANewSessionGetsItsFirstBufferGrace() {
        // The last delivery predates this session: only the grace period applies.
        XCTAssertFalse(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: 1.5, secondsSinceLastDelivery: 40, restartsSoFar: 1
        ))
        XCTAssertFalse(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: 1.5, secondsSinceLastDelivery: nil, restartsSoFar: 0
        ))
        XCTAssertTrue(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: CaptureStallPolicy.firstBufferGraceSeconds,
            secondsSinceLastDelivery: nil,
            restartsSoFar: 0
        ))
        XCTAssertTrue(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: CaptureStallPolicy.firstBufferGraceSeconds,
            secondsSinceLastDelivery: 40,
            restartsSoFar: 1
        ))
    }

    func testRestartsAreBoundedPerCapture() {
        XCTAssertFalse(CaptureStallPolicy.shouldRestart(
            secondsSinceSessionStart: 30,
            secondsSinceLastDelivery: 10,
            restartsSoFar: CaptureStallPolicy.maximumRestartsPerCapture
        ))
    }

    func testWarmSessionMustBeDeliveringNow() {
        XCTAssertTrue(CaptureStallPolicy.isWarmSessionDelivering(secondsSinceLastDelivery: 0.02))
        XCTAssertFalse(CaptureStallPolicy.isWarmSessionDelivering(secondsSinceLastDelivery: 2))
        XCTAssertFalse(CaptureStallPolicy.isWarmSessionDelivering(secondsSinceLastDelivery: nil))
    }

    // MARK: Digital silence

    func testDigitalSilenceIsMeasuredWithinTheSession() {
        // Newest buffer had signal.
        XCTAssertNil(CaptureStallPolicy.secondsOfDigitalSilence(
            secondsSinceSessionStart: 10, secondsSinceLastDelivery: 0.02, secondsSinceDigitalSilenceBegan: nil
        ))
        // Nothing delivered since this session started: a delivery stall, not silence.
        XCTAssertNil(CaptureStallPolicy.secondsOfDigitalSilence(
            secondsSinceSessionStart: 1, secondsSinceLastDelivery: 5, secondsSinceDigitalSilenceBegan: 30
        ))
        XCTAssertEqual(CaptureStallPolicy.secondsOfDigitalSilence(
            secondsSinceSessionStart: 10, secondsSinceLastDelivery: 0.02, secondsSinceDigitalSilenceBegan: 4
        ), 4)
        // A run inherited from the previous session counts from this one's start.
        XCTAssertEqual(CaptureStallPolicy.secondsOfDigitalSilence(
            secondsSinceSessionStart: 1.5, secondsSinceLastDelivery: 0.02, secondsSinceDigitalSilenceBegan: 600
        ), 1.5)
    }

    func testZeroOnlyWarmSessionIsNotHealthy() {
        // The incident: a session rebuilt after a hardware change delivers on
        // schedule, every sample zero.
        XCTAssertTrue(CaptureStallPolicy.isWarmSessionDelivering(secondsSinceLastDelivery: 0.02))
        XCTAssertTrue(CaptureStallPolicy.isWarmSessionDigitallySilent(
            secondsSinceSessionStart: 120,
            secondsSinceLastDelivery: 0.02,
            secondsSinceDigitalSilenceBegan: 119.9
        ))
        // Leading zeros while a device starts are not silence yet.
        XCTAssertFalse(CaptureStallPolicy.isWarmSessionDigitallySilent(
            secondsSinceSessionStart: CaptureStallPolicy.warmDigitalSilenceSeconds - 0.1,
            secondsSinceLastDelivery: 0.02,
            secondsSinceDigitalSilenceBegan: 600
        ))
        // A live microphone in a silent room still has a noise floor.
        XCTAssertFalse(CaptureStallPolicy.isWarmSessionDigitallySilent(
            secondsSinceSessionStart: 120, secondsSinceLastDelivery: 0.02, secondsSinceDigitalSilenceBegan: nil
        ))
        // Signal earlier, then exact zeros long enough: the graph went dead.
        XCTAssertTrue(CaptureStallPolicy.isWarmSessionDigitallySilent(
            secondsSinceSessionStart: 120,
            secondsSinceLastDelivery: 0.02,
            secondsSinceDigitalSilenceBegan: CaptureStallPolicy.warmDigitalSilenceSeconds
        ))
    }

    func testActiveCaptureRestartsOnceForDigitalSilence() {
        func shouldRestart(
            sessionAge: TimeInterval = 5,
            silence: TimeInterval? = 1.2,
            captureHasSignal: Bool = false,
            restarts: Int = 0,
            silenceRestarts: Int = 0
        ) -> Bool {
            CaptureStallPolicy.shouldRestartForDigitalSilence(
                secondsSinceSessionStart: sessionAge,
                secondsSinceLastDelivery: 0.02,
                secondsSinceDigitalSilenceBegan: silence,
                captureHasNonZeroAudio: captureHasSignal,
                restartsSoFar: restarts,
                digitalSilenceRestartsSoFar: silenceRestarts
            )
        }
        XCTAssertTrue(shouldRestart())
        XCTAssertTrue(shouldRestart(silence: CaptureStallPolicy.digitalSilenceRestartAfterSeconds))
        XCTAssertFalse(shouldRestart(silence: CaptureStallPolicy.digitalSilenceRestartAfterSeconds - 0.01))
        XCTAssertFalse(shouldRestart(silence: nil))
        // A promoted zombie whose zeros predate the capture restarts once the
        // session itself is old enough.
        XCTAssertFalse(shouldRestart(sessionAge: 0.5, silence: 600))
        XCTAssertTrue(shouldRestart(sessionAge: 1.0, silence: 600))
        // Speech earlier in the capture proves the graph; later zeros are a mute.
        XCTAssertFalse(shouldRestart(captureHasSignal: true))
        // Anti-thrash: one silence rebuild per capture, within the overall cap.
        XCTAssertFalse(shouldRestart(silenceRestarts: CaptureStallPolicy.maximumDigitalSilenceRestartsPerCapture))
        XCTAssertFalse(shouldRestart(restarts: CaptureStallPolicy.maximumRestartsPerCapture))
        XCTAssertEqual(CaptureStallPolicy.maximumDigitalSilenceRestartsPerCapture, 1)
    }

    func testDigitalSilenceNeverMasksADeliveryStall() {
        // A session that stopped delivering is the delivery rule's job.
        XCTAssertFalse(CaptureStallPolicy.shouldRestartForDigitalSilence(
            secondsSinceSessionStart: 1.5,
            secondsSinceLastDelivery: 40,
            secondsSinceDigitalSilenceBegan: 60,
            captureHasNonZeroAudio: false,
            restartsSoFar: 1,
            digitalSilenceRestartsSoFar: 0
        ))
    }

    func testWarmSilenceRebuildWaitsForSignalBeforeRepeating() {
        XCTAssertTrue(CaptureStallPolicy.mayRebuildWarmSessionForDigitalSilence(
            secondsSincePreviousSilenceRebuild: nil, secondsSinceLastNonZeroDelivery: nil
        ))
        // A hardware-muted microphone on a desk: rebuilt once, then left alone.
        XCTAssertFalse(CaptureStallPolicy.mayRebuildWarmSessionForDigitalSilence(
            secondsSincePreviousSilenceRebuild: 3_600, secondsSinceLastNonZeroDelivery: nil
        ))
        XCTAssertFalse(CaptureStallPolicy.mayRebuildWarmSessionForDigitalSilence(
            secondsSincePreviousSilenceRebuild: 20, secondsSinceLastNonZeroDelivery: 30
        ))
        // Signal since the last rebuild re-arms it.
        XCTAssertTrue(CaptureStallPolicy.mayRebuildWarmSessionForDigitalSilence(
            secondsSincePreviousSilenceRebuild: 20, secondsSinceLastNonZeroDelivery: 10
        ))
    }
}

final class DictationPreviewAudioSourceSignalTests: XCTestCase {
    private func sampleBuffer(_ values: [Int16]) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count)))
        pcm.frameLength = AVAudioFrameCount(values.count)
        let channel = try XCTUnwrap(pcm.int16ChannelData?[0])
        for (index, value) in values.enumerated() { channel[index] = value }
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: format.streamDescription,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description
        ), noErr)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 16_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: try XCTUnwrap(description),
            sampleCount: values.count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sampleBuffer
        ), noErr)
        let sample = try XCTUnwrap(sampleBuffer)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(
            sample, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList
        ), noErr)
        return sample
    }

    func testZeroScanReadsTheSampleBufferInPlace() throws {
        XCTAssertFalse(DictationPreviewAudioSource.containsNonZeroSample(
            try sampleBuffer([Int16](repeating: 0, count: 1_024))
        ))
        var lastSampleOnly = [Int16](repeating: 0, count: 1_024)
        lastSampleOnly[1_023] = 1
        XCTAssertTrue(DictationPreviewAudioSource.containsNonZeroSample(try sampleBuffer(lastSampleOnly)))
        XCTAssertTrue(DictationPreviewAudioSource.containsNonZeroSample(try sampleBuffer([-256, 0])))
    }

    func testIdleWarmPathReportsDigitalSilenceToTheSink() throws {
        let sink = DictationCaptureSink()
        let source = DictationPreviewAudioSource(sink: sink)
        source.consume(try sampleBuffer([Int16](repeating: 0, count: 160)))
        XCTAssertNotNil(sink.lastDeliveryUptime)
        XCTAssertNil(sink.lastNonZeroDeliveryUptime)
        XCTAssertNotNil(sink.digitalSilenceStartUptime)
        XCTAssertFalse(sink.hasAudio)

        source.consume(try sampleBuffer(ramp(1..<161)))
        XCTAssertNotNil(sink.lastNonZeroDeliveryUptime)
        XCTAssertNil(sink.digitalSilenceStartUptime)
        XCTAssertFalse(sink.hasAudio)
    }
}
