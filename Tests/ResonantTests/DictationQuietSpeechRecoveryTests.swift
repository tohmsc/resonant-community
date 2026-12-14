import Foundation
import XCTest
@testable import Resonant

final class DictationQuietSpeechRecoveryTests: XCTestCase {

    private let sampleRate = DictationQuietSpeechRecovery.sampleRate

    // MARK: - Helpers

    /// Generates a 16 kHz mono buffer with a subtle noise floor and a sine
    /// burst representing speech energy at a target RMS amplitude.
    private func makeClip(
        durationSeconds: TimeInterval,
        speechStartSeconds: TimeInterval,
        speechEndSeconds: TimeInterval,
        speechRMS: Float,
        noiseFloorRMS: Float = 0.0003
    ) -> [Float] {
        let count = Int((durationSeconds * Double(sampleRate)).rounded())
        let start = Int((speechStartSeconds * Double(sampleRate)).rounded())
        let end = Int((speechEndSeconds * Double(sampleRate)).rounded())
        let speechPeak = speechRMS * sqrtf(2)
        let noisePeak = noiseFloorRMS * sqrtf(2)

        var samples = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let noise = noisePeak * sinf(Float(i) * 0.73)
            if i >= start && i < end {
                let speech = speechPeak * sinf(2 * .pi * 240 * Float(i) / Float(sampleRate))
                samples[i] = speech + noise
            } else {
                samples[i] = noise
            }
        }
        return samples
    }

    private func writeCAF(samples: [Float]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quiet_recovery_\(UUID().uuidString).caf")
        let writer = try DictationCAFWriter(url: url)
        let int16Samples: [Int16] = samples.map { s in
            let clamped = max(-1, min(1, s))
            return Int16((clamped * 32_767).rounded())
        }
        try int16Samples.withUnsafeBufferPointer { try writer.append($0) }
        try writer.finalize()
        return url
    }

    // MARK: - Signal Analysis & Eligibility

    func testQuietHighSNRSpeechIsBoostedTowardTargetWithoutClipping() {
        // -42 dB RMS (~0.008) speech over -70 dB floor (28 dB SNR), 1.5 s total.
        let clip = makeClip(
            durationSeconds: 1.5,
            speechStartSeconds: 0.25,
            speechEndSeconds: 1.25,
            speechRMS: 0.008,
            noiseFloorRMS: 0.0003
        )

        let normalized = DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(clip)
        XCTAssertNotNil(normalized)
        guard let normalized else { return }

        XCTAssertEqual(normalized.gainLinear, DictationQuietSpeechRecovery.maximumGainLinear, accuracy: 0.01)
        XCTAssertEqual(normalized.gainDb, 24.08, accuracy: 0.2)

        let after = DictationQuietSpeechRecovery.analyze(normalized.samples)
        XCTAssertGreaterThan(after.peakDb, -20)
        XCTAssertLessThan(after.truePeak, 0.90)
    }

    func testModerateQuietSpeechReachesTargetPeakRMSWithoutOvershooting() {
        // -30 dB RMS (~0.0316) speech -> needs ~5x (+14 dB) to reach 0.16 RMS.
        let clip = makeClip(
            durationSeconds: 1.4,
            speechStartSeconds: 0.2,
            speechEndSeconds: 1.2,
            speechRMS: 0.0316,
            noiseFloorRMS: 0.001
        )

        let normalized = DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(clip)
        XCTAssertNotNil(normalized)
        guard let normalized else { return }

        XCTAssertEqual(normalized.gainLinear, 0.16 / 0.0316, accuracy: 0.25)
        let after = DictationQuietSpeechRecovery.analyze(normalized.samples)
        XCTAssertEqual(after.peakRMS, DictationQuietSpeechRecovery.targetPeakRMS, accuracy: 0.015)
        XCTAssertLessThan(after.truePeak, 0.90)
    }

    func testSoftLimiterCapsLoudPopInsideQuietSpeechBelowCeiling() {
        var clip = makeClip(
            durationSeconds: 1.5,
            speechStartSeconds: 0.2,
            speechEndSeconds: 1.3,
            speechRMS: 0.008,
            noiseFloorRMS: 0.0003
        )
        // Single transient click/pop inside quiet speech.
        clip[4_000] = 0.65
        clip[4_001] = -0.65

        let normalized = DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(clip)
        XCTAssertNotNil(normalized)
        guard let normalized else { return }

        let maxAbs = normalized.samples.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(maxAbs, 0.90, "Soft limiter must cap at or below 0.90 ceiling")
        XCTAssertLessThan(
            maxAbs,
            TranscriberAudioSupport.normalizationPeakCeiling,
            "Soft limiter must stay strictly below ASR normalization peak ceiling (0.95)"
        )
        XCTAssertGreaterThan(maxAbs, DictationQuietSpeechRecovery.softLimiterKnee)
    }

    func testDigitalSilenceAndDeadMicAreNeverAmplified() {
        let zeros = [Float](repeating: 0, count: sampleRate * 2)
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(zeros))

        // -70 dB noise floor only (dead mic).
        let deadMic = makeClip(
            durationSeconds: 2.0,
            speechStartSeconds: 0.5,
            speechEndSeconds: 1.5,
            speechRMS: 0.0003,
            noiseFloorRMS: 0.0003
        )
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(deadMic))
    }

    func testSteadyRoomHumWithLowSNRIsNeverAmplified() {
        // Steady -36 dB AC hum across the entire clip (SNR ~0 dB).
        let hum = makeClip(
            durationSeconds: 2.0,
            speechStartSeconds: 0.0,
            speechEndSeconds: 2.0,
            speechRMS: 0.015,
            noiseFloorRMS: 0.012
        )
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(hum))
    }

    func testShortAccidentalTapBelowMinimumDurationIsNotAmplified() {
        let tap = makeClip(
            durationSeconds: 0.30,
            speechStartSeconds: 0.05,
            speechEndSeconds: 0.25,
            speechRMS: 0.01,
            noiseFloorRMS: 0.0003
        )
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(tap))
    }

    func testIsolatedKeyClickInSilenceIsNotAmplified() {
        // 1.5 s silent room with a single 20 ms key click (~320 samples -> < 8 active frames).
        let click = makeClip(
            durationSeconds: 1.5,
            speechStartSeconds: 0.50,
            speechEndSeconds: 0.52,
            speechRMS: 0.02,
            noiseFloorRMS: 0.0002
        )
        let metrics = DictationQuietSpeechRecovery.analyze(click)
        XCTAssertLessThan(metrics.activeFrameCount, DictationQuietSpeechRecovery.minimumActiveFrameCount)
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(click))
    }

    func testNormalVolumeSpeechSkipsGainNormalization() {
        let loud = makeClip(
            durationSeconds: 1.5,
            speechStartSeconds: 0.2,
            speechEndSeconds: 1.2,
            speechRMS: 0.25,
            noiseFloorRMS: 0.001
        )
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(loud))
    }

    func testNonFiniteSamplesAreSanitizedCleanly() {
        var clip = makeClip(
            durationSeconds: 1.2,
            speechStartSeconds: 0.2,
            speechEndSeconds: 1.0,
            speechRMS: 0.01,
            noiseFloorRMS: 0.0003
        )
        clip[10] = .nan
        clip[20] = .infinity
        clip[30] = -.infinity

        let normalized = DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(clip)
        XCTAssertNotNil(normalized)
        XCTAssertTrue(normalized?.samples.allSatisfy(\.isFinite) == true)
    }

    // MARK: - Recovery Plan & Async Orchestration

    @MainActor
    func testEmptyDecodeRecoveryRescuesQuietClipLongerThanFiveSeconds() async throws {
        // 6.0 s quiet clip (above DictationSegmentRecovery's 5 s bound, previously skipped by voiced-window retry).
        let clip = makeClip(
            durationSeconds: 6.0,
            speechStartSeconds: 1.0,
            speechEndSeconds: 5.0,
            speechRMS: 0.009,
            noiseFloorRMS: 0.0003
        )
        var receivedPeakRMS: Float = 0
        let recovered = try await DictationQuietSpeechRecovery.recoverEmptyDecode(
            samples: clip,
            clipDuration: 6.0,
            alreadyBoostedOnInitialPass: false,
            segment: { working in
                // Even if segmenter finds no trimmable margins, boosted full clip still decodes.
                [DictationAudioAnalyzer.SpeechSegment(startSample: 0, endSample: working.count)]
            },
            decode: { samples in
                receivedPeakRMS = DictationQuietSpeechRecovery.analyze(samples).peakRMS
                return DetailedTranscription(
                    text: "recovered quiet six second dictation",
                    tokenTimings: [TranscriptTokenTiming(token: "recovered", startTime: 1.0, endTime: 1.4)]
                )
            }
        )

        XCTAssertEqual(recovered?.text, "recovered quiet six second dictation")
        XCTAssertGreaterThan(receivedPeakRMS, 0.10)
        // Untrimmed full-clip boost preserves raw timing coordinates.
        XCTAssertEqual(recovered?.tokenTimings.count, 1)
    }

    @MainActor
    func testEmptyDecodeRecoveryTrimsAndDropsTimingsWhenSilentMarginsAreRemoved() async throws {
        let clip = makeClip(
            durationSeconds: 3.0,
            speechStartSeconds: 1.0,
            speechEndSeconds: 1.8,
            speechRMS: 0.01,
            noiseFloorRMS: 0.0003
        )
        var decodedCount = 0
        let recovered = try await DictationQuietSpeechRecovery.recoverEmptyDecode(
            samples: clip,
            clipDuration: 3.0,
            alreadyBoostedOnInitialPass: false,
            segment: { _ in
                [DictationAudioAnalyzer.SpeechSegment(startSample: 16_000, endSample: 28_800)]
            },
            decode: { samples in
                decodedCount = samples.count
                return DetailedTranscription(
                    text: "trimmed and boosted",
                    tokenTimings: [TranscriptTokenTiming(token: "trimmed", startTime: 0.1, endTime: 0.4)]
                )
            }
        )

        XCTAssertEqual(recovered?.text, "trimmed and boosted")
        XCTAssertLessThan(decodedCount, clip.count)
        XCTAssertEqual(recovered?.tokenTimings, [])
    }

    @MainActor
    func testExplicitRetryDoesNotDoubleBoostOnEmptyRecovery() async throws {
        let clip = makeClip(
            durationSeconds: 2.0,
            speechStartSeconds: 0.1,
            speechEndSeconds: 1.9,
            speechRMS: 0.01,
            noiseFloorRMS: 0.0003
        )
        var decodeCalls = 0
        let recovered = try await DictationQuietSpeechRecovery.recoverEmptyDecode(
            samples: clip,
            clipDuration: 2.0,
            alreadyBoostedOnInitialPass: true,
            segment: { working in
                // Full-clip segment leaves < 200 ms to trim -> should not re-decode.
                [DictationAudioAnalyzer.SpeechSegment(startSample: 0, endSample: working.count)]
            },
            decode: { _ in
                decodeCalls += 1
                return DetailedTranscription(text: "should not run", tokenTimings: [])
            }
        )

        XCTAssertNil(recovered)
        XCTAssertEqual(decodeCalls, 0)
    }

    @MainActor
    func testEmptyDecodeRecoveryPropagatesCancellationAndTimeout() async {
        let clip = makeClip(
            durationSeconds: 1.5,
            speechStartSeconds: 0.2,
            speechEndSeconds: 1.2,
            speechRMS: 0.01,
            noiseFloorRMS: 0.0003
        )

        do {
            _ = try await DictationQuietSpeechRecovery.recoverEmptyDecode(
                samples: clip,
                clipDuration: 1.5,
                alreadyBoostedOnInitialPass: false,
                checkCancellation: { throw CancellationError() },
                decode: { _ in DetailedTranscription(text: "never", tokenTimings: []) }
            )
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await DictationQuietSpeechRecovery.recoverEmptyDecode(
                samples: clip,
                clipDuration: 1.5,
                alreadyBoostedOnInitialPass: false,
                segment: { _ in [] },
                decode: { _ in throw DictationError.transcriptionTimedOut }
            )
            XCTFail("Expected transcriptionTimedOut")
        } catch DictationError.transcriptionTimedOut {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - End-to-end DictationManager Pipeline Tests

    @MainActor
    func testExplicitRetryBoostsQuietClipBeforeFirstDecodeAndSucceeds() async throws {
        // Real 16 kHz CAF file with -42 dB quiet speech.
        let clip = makeClip(
            durationSeconds: 1.6,
            speechStartSeconds: 0.2,
            speechEndSeconds: 1.3,
            speechRMS: 0.008,
            noiseFloorRMS: 0.0003
        )
        let url = try writeCAF(samples: clip)
        defer { try? FileManager.default.removeItem(at: url) }

        // Stub transcriber behaves like real ASR: returns empty on quiet audio
        // (peakRMS < 0.05) and transcribes cleanly once boosted.
        let stub = LevelSensitiveTranscriber(minimumPeakRMS: 0.05, transcript: "Quiet dictation rescued")
        let registry = ModelRegistry(adapters: [stub])
        let manager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: registry,
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor()
        )

        let result = try await manager.retryTranscribeRecordedClip(
            at: url,
            duration: 1.6,
            targetApplication: nil
        )

        XCTAssertEqual(result.text, "Quiet dictation rescued")
        // Explicit retry boosted up front, so it succeeded on the very first pass.
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertGreaterThan(stub.lastObservedPeakRMS, 0.08)
    }

    @MainActor
    func testExplicitRetryLeavesDeadMicUnboostedAndFailsCleanly() async throws {
        let silence = [Float](repeating: 0.0001, count: sampleRate * 2)
        let url = try writeCAF(samples: silence)
        defer { try? FileManager.default.removeItem(at: url) }

        let stub = LevelSensitiveTranscriber(minimumPeakRMS: 0.05, transcript: "Should not hallucinate")
        let registry = ModelRegistry(adapters: [stub])
        let manager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: registry,
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor()
        )

        do {
            _ = try await manager.retryTranscribeRecordedClip(
                at: url,
                duration: 2.0,
                targetApplication: nil
            )
            XCTFail("Expected emptyTranscription for dead mic")
        } catch DictationError.emptyTranscription {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(stub.callCount, 1)
        XCTAssertLessThan(stub.lastObservedPeakRMS, 0.001)
    }

    func testSeparatedClicksDoNotSatisfySustainedSpeechRequirement() {
        // Four separated single-sample clicks over a -74 dB floor activate 8 total
        // overlapping frames and produce -45 dB peak / ~29 dB SNR, yet have no
        // sustained speech run and must NOT be amplified.
        var singleSampleClicks = [Float](repeating: 0, count: sampleRate * 2)
        for idx in singleSampleClicks.indices {
            singleSampleClicks[idx] = 0.0002 * sqrtf(2) * sinf(Float(idx) * 0.61)
        }
        for offsetSeconds in [0.25, 0.75, 1.25, 1.75] {
            let sampleIndex = Int(offsetSeconds * Double(sampleRate))
            singleSampleClicks[sampleIndex] = 0.10
        }

        let metrics = DictationQuietSpeechRecovery.analyze(singleSampleClicks)
        XCTAssertGreaterThanOrEqual(metrics.activeFrameCount, DictationQuietSpeechRecovery.minimumActiveFrameCount)
        XCTAssertGreaterThan(metrics.signalToNoiseDb, DictationQuietSpeechRecovery.minimumSignalToNoiseDb)
        XCTAssertLessThan(metrics.longestActiveFrameRun, DictationQuietSpeechRecovery.minimumConsecutiveActiveFrames)
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(singleSampleClicks))

        // Five separated 15 ms mechanical key clicks also fail the contiguous run check.
        var keyClicks = [Float](repeating: 0, count: sampleRate * 2)
        for idx in keyClicks.indices {
            keyClicks[idx] = 0.0002 * sqrtf(2) * sinf(Float(idx) * 0.61)
        }
        let clickSamples = Int(0.015 * Double(sampleRate))
        for offsetSeconds in [0.2, 0.55, 0.9, 1.25, 1.6] {
            let start = Int(offsetSeconds * Double(sampleRate))
            for i in 0..<clickSamples {
                keyClicks[start + i] = 0.008 * sqrtf(2) * sinf(Float(i) * 0.25)
            }
        }
        let keyMetrics = DictationQuietSpeechRecovery.analyze(keyClicks)
        XCTAssertGreaterThanOrEqual(keyMetrics.activeFrameCount, DictationQuietSpeechRecovery.minimumActiveFrameCount)
        XCTAssertLessThan(keyMetrics.longestActiveFrameRun, DictationQuietSpeechRecovery.minimumConsecutiveActiveFrames)
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(keyClicks))
    }

    func testBufferExceedingThirtySecondCapIsRejectedBeforeAnalysis() {
        let overCapCount = DictationQuietSpeechRecovery.maximumSampleCount + sampleRate
        let overCap = [Float](repeating: 0.005, count: overCapCount)

        XCTAssertFalse(DictationQuietSpeechRecovery.hasSupportedSampleCount(overCapCount))
        XCTAssertFalse(DictationQuietSpeechRecovery.isEligible(overCap))
        XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(overCap))
    }

    @MainActor
    func testSixSecondExplicitRetryStillCropsAlreadyBoostedQuietClip() async throws {
        // 6-second quiet clip with 1 quiet utterance surrounded by silence.
        let clip = makeClip(
            durationSeconds: 6.0,
            speechStartSeconds: 2.3,
            speechEndSeconds: 3.4,
            speechRMS: 0.006,
            noiseFloorRMS: 0.0003
        )
        let url = try writeCAF(samples: clip)
        defer { try? FileManager.default.removeItem(at: url) }

        // Simulates ASR failing on the full 6 s boosted buffer (96k samples)
        // because of long silent margins, then succeeding once cropped.
        let stub = LevelSensitiveTranscriber(
            minimumPeakRMS: 0.05,
            maximumSampleCount: sampleRate * 4,
            transcript: "Cropped long quiet retry"
        )
        let registry = ModelRegistry(adapters: [stub])
        let manager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: registry,
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor()
        )

        let result = try await manager.retryTranscribeRecordedClip(
            at: url,
            duration: 6.0,
            targetApplication: nil
        )

        XCTAssertEqual(result.text, "Cropped long quiet retry")
        XCTAssertEqual(stub.callCount, 2)
        XCTAssertEqual(stub.observedSampleCounts.first, clip.count)
        XCTAssertLessThan(stub.observedSampleCounts.last ?? clip.count, sampleRate * 4)
        XCTAssertGreaterThan(stub.lastObservedPeakRMS, 0.08)
    }

    @MainActor
    func testAlreadyBoostedSixSecondClipWithoutTrimmableMarginsDoesNotRedecodeFullBuffer() async throws {
        let boostedClip = makeClip(
            durationSeconds: 6.0,
            speechStartSeconds: 0.05,
            speechEndSeconds: 5.95,
            speechRMS: 0.14,
            noiseFloorRMS: 0.002
        )
        var decodeCalls = 0

        let recovered = try await DictationQuietSpeechRecovery.recoverEmptyDecode(
            samples: boostedClip,
            clipDuration: 6.0,
            alreadyBoostedOnInitialPass: true,
            segment: { samples in
                [DictationAudioAnalyzer.SpeechSegment(startSample: 0, endSample: samples.count)]
            },
            decode: { _ in
                decodeCalls += 1
                return DetailedTranscription(text: "should not run", tokenTimings: [])
            }
        )

        XCTAssertNil(recovered)
        XCTAssertEqual(decodeCalls, 0)
    }

    @MainActor
    func testLiveStopPipelinePreservesAndRecoversQuietShortWordRejectedByLegacyGate() async throws {
        // 1-second clip with a 120 ms burst at -56 dB peak RMS over a -74 dB floor:
        // legacy pre-transcription gate rejects it (0 segments & peakRMS < 0.002),
        // but quiet-speech recovery recognizes the high-SNR burst and rescues it.
        let peakRMS = powf(10, -56.0 / 20.0)   // ~0.001585 < 0.002
        let floorRMS = powf(10, -74.0 / 20.0)  // ~0.000200
        let clip = makeClip(
            durationSeconds: 1.0,
            speechStartSeconds: 0.44,
            speechEndSeconds: 0.56,
            speechRMS: peakRMS,
            noiseFloorRMS: floorRMS
        )

        let legacyDiagnostics = try DictationAudioAnalyzer.preTranscriptionGateDiagnostics(audioSamples: clip)
        XCTAssertTrue(
            DictationAudioAnalyzer.shouldRejectBeforeTranscription(legacyDiagnostics),
            "Fixture must exercise the exact boundary that the legacy gate rejected"
        )
        XCTAssertTrue(DictationQuietSpeechRecovery.isEligible(clip))

        let url = try writeCAF(samples: clip)
        defer { try? FileManager.default.removeItem(at: url) }

        // Pass 1 sees raw quiet audio (< 0.05) and returns empty; recovery boosts and rescues it.
        let stub = LevelSensitiveTranscriber(minimumPeakRMS: 0.02, transcript: "Yes")
        let manager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: ModelRegistry(adapters: [stub]),
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor()
        )

        let result = try await manager.retryTranscribeRecordedClip(
            at: url,
            duration: 1.0,
            targetApplication: nil,
            bypassesPreTranscriptionGate: false
        )

        XCTAssertEqual(result.text, "Yes")
        XCTAssertEqual(stub.callCount, 2)
        XCTAssertGreaterThan(stub.lastObservedPeakRMS, 0.02)

        // When even boosted ASR returns empty, the eligible recording must NOT be
        // discarded from disk so explicit Retry remains available.
        let alwaysEmpty = LevelSensitiveTranscriber(minimumPeakRMS: 99.0, transcript: "")
        let failingManager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: ModelRegistry(adapters: [alwaysEmpty]),
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor()
        )
        let failureURL = try writeCAF(samples: clip)
        defer { try? FileManager.default.removeItem(at: failureURL) }

        do {
            _ = try await failingManager.retryTranscribeRecordedClip(
                at: failureURL,
                duration: 1.0,
                targetApplication: nil,
                bypassesPreTranscriptionGate: false
            )
            XCTFail("Expected emptyTranscription or speechDetectedButNoText when ASR returns empty on both passes")
        } catch DictationError.emptyTranscription, DictationError.speechDetectedButNoText {
            // Expected — depends on whether cached Silero VAD flags the quiet burst.
        }
        XCTAssertFalse(failingManager.lastFailureDiscardedRecording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failureURL.path))
        XCTAssertNotNil(failingManager.lastFailedRecordingStash)

        // Contrast: dead-mic silence is still rejected at the pre-transcription gate and discarded.
        let deadMicURL = try writeCAF(samples: [Float](repeating: 0.0001, count: sampleRate))
        defer { try? FileManager.default.removeItem(at: deadMicURL) }
        let deadMicStub = LevelSensitiveTranscriber(minimumPeakRMS: 0.02, transcript: "No")
        let deadMicManager = DictationManager(
            audioRecorder: AudioRecorder(),
            modelRegistry: ModelRegistry(adapters: [deadMicStub]),
            postProcessor: PostProcessor(dictionaryStore: DictionaryStore()),
            contextExtractor: ContextExtractor()
        )
        do {
            _ = try await deadMicManager.retryTranscribeRecordedClip(
                at: deadMicURL,
                duration: 1.0,
                targetApplication: nil,
                bypassesPreTranscriptionGate: false
            )
            XCTFail("Expected emptyTranscription for dead mic")
        } catch DictationError.emptyTranscription {
            // Expected.
        }
        XCTAssertEqual(deadMicStub.callCount, 0)
        XCTAssertEqual(deadMicManager.lastSilenceDiagnosticsReason, "pre_transcription_gate")
        XCTAssertTrue(deadMicManager.lastFailureDiscardedRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: deadMicURL.path))
    }

    @MainActor
    func testCancellationUnblocksStalledSegmentationImmediately() async throws {
        let clip = makeClip(
            durationSeconds: 1.6,
            speechStartSeconds: 0.3,
            speechEndSeconds: 1.1,
            speechRMS: 0.008,
            noiseFloorRMS: 0.0003
        )
        let started = expectation(description: "segmentation started")

        let task = Task { @MainActor in
            try await DictationQuietSpeechRecovery.recoverEmptyDecode(
                samples: clip,
                clipDuration: 1.6,
                alreadyBoostedOnInitialPass: false,
                segment: { _ in
                    started.fulfill()
                    return try await DictationAsyncDeadline.throwingValueUnlessCancelled {
                        try await Task.sleep(nanoseconds: 30_000_000_000)
                        return []
                    }
                },
                decode: { _ in
                    XCTFail("Decode must not run after cancellation")
                    return DetailedTranscription(text: "", tokenTimings: [])
                }
            )
        }

        await fulfillment(of: [started], timeout: 2.0)
        let cancelStart = Date()
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 1.0)
        }
    }

    // MARK: - Opt-in Real Local Model End-to-End Verification

    @MainActor
    func testLiveModelsQuietSpeechRecoveryEndToEnd() async throws {
        guard ProcessInfo.processInfo.environment["RESONANT_RUN_LIVE_QUIET_SPEECH_E2E"] == "1" else {
            throw XCTSkip("Set RESONANT_RUN_LIVE_QUIET_SPEECH_E2E=1 with cached Parakeet/Cohere models to run live E2E.")
        }
        let fixturePath = ProcessInfo.processInfo.environment["RESONANT_LIVE_E2E_WAV"]
            ?? "/tmp/quiet-e2e/speech_16k.wav"
        let fixtureURL = URL(fileURLWithPath: fixturePath)
        guard FileManager.default.fileExists(atPath: fixtureURL.path) else {
            throw XCTSkip("Missing speech fixture at \(fixturePath)")
        }

        let rawSpeech = try DictationAudioAnalyzer.loadMono16kSamples(from: fixtureURL)
        let rawMetrics = DictationQuietSpeechRecovery.analyze(rawSpeech)
        XCTAssertGreaterThan(rawMetrics.peakRMS, 0.05)

        // Attenuate real human-like speech to -42, -48, and -52 dB RMS over a -72 dB room noise floor.
        func attenuated(targetPeakRMS: Float) -> [Float] {
            let scale = targetPeakRMS / max(rawMetrics.peakRMS, 1e-6)
            return rawSpeech.enumerated().map { idx, s in
                let noise = 0.00025 * sinf(Float(idx) * 0.73)
                return s * scale + noise
            }
        }

        let models: [any Transcriber] = [
            FluidAudioAdapter(variant: .parakeetV3),
            CohereTranscribe2Adapter(variant: .nano),
        ]
        let downloadedModels = models.filter { $0.isDownloaded }
        guard !downloadedModels.isEmpty else {
            throw XCTSkip("No cached Parakeet v3 or Cohere Transcribe 2 Nano models downloaded locally.")
        }

        var ranModelIDs: [String] = []
        for model in downloadedModels {
            ranModelIDs.append(model.id)
            try await model.load()
            defer { model.unload() }

            for targetDb: Float in [-42, -48, -52] {
                let targetRMS = powf(10, targetDb / 20)
                let quietSamples = attenuated(targetPeakRMS: targetRMS)
                let quietPeakDb = DictationQuietSpeechRecovery.analyze(quietSamples).peakDb

                let rawResult = try await model.transcribeDetailed(audioSamples: quietSamples, language: "en")
                let normalized = try XCTUnwrap(
                    DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(quietSamples),
                    "Expected quiet speech at \(quietPeakDb) dB to be eligible for boost"
                )
                let boostedResult = try await model.transcribeDetailed(audioSamples: normalized.samples, language: "en")
                print(
                    "[LIVE-E2E] model=\(model.id) level=\(String(format: "%.1f", quietPeakDb))dB gain=+\(String(format: "%.1f", normalized.gainDb))dB | raw='\(rawResult.text)' | boosted='\(boostedResult.text)'"
                )
                XCTAssertFalse(
                    boostedResult.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Boosted \(targetDb) dB speech must transcribe on \(model.id)"
                )
            }

            // Negative control: steady room noise / silence must NOT be normalized.
            let silence = [Float](repeating: 0, count: sampleRate * 2)
            XCTAssertNil(DictationQuietSpeechRecovery.normalizeQuietSpeechIfEligible(silence))
        }
        print("[LIVE-E2E] Verified models: \(ranModelIDs.joined(separator: ", "))")
    }
}

private final class LevelSensitiveTranscriber: Transcriber, @unchecked Sendable {
    let id = "level-sensitive-stub"
    let displayName = "Level Sensitive Stub"
    let description = "Test stub"
    let isLoaded = true
    let isDownloaded = true
    let requiresDownload = false
    let downloadSizeBytes: Int64 = 0
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = ["en"]
    let supportsAutoLanguageDetection = true

    private let minimumPeakRMS: Float
    private let maximumSampleCount: Int?
    private let transcript: String
    private let lock = NSLock()
    private var _callCount = 0
    private var _lastObservedPeakRMS: Float = 0
    private var _observedSampleCounts: [Int] = []

    var callCount: Int { lock.withLock { _callCount } }
    var lastObservedPeakRMS: Float { lock.withLock { _lastObservedPeakRMS } }
    var observedSampleCounts: [Int] { lock.withLock { _observedSampleCounts } }

    init(minimumPeakRMS: Float, maximumSampleCount: Int? = nil, transcript: String) {
        self.minimumPeakRMS = minimumPeakRMS
        self.maximumSampleCount = maximumSampleCount
        self.transcript = transcript
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
    func load() async throws {}
    func unload() {}

    func transcribe(audioURL: URL, language: String?) async throws -> String {
        let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: audioURL)
        return try await transcribe(audioSamples: samples, language: language)
    }

    func transcribe(audioSamples: [Float], language: String?) async throws -> String {
        try await transcribeDetailed(audioSamples: audioSamples, language: language).text
    }

    func transcribeDetailed(audioSamples: [Float], language: String?) async throws -> DetailedTranscription {
        let metrics = DictationQuietSpeechRecovery.analyze(audioSamples)
        lock.withLock {
            _callCount += 1
            _lastObservedPeakRMS = metrics.peakRMS
            _observedSampleCounts.append(audioSamples.count)
        }
        guard metrics.peakRMS >= minimumPeakRMS else {
            return DetailedTranscription(text: "", tokenTimings: [])
        }
        if let maximumSampleCount, audioSamples.count > maximumSampleCount {
            return DetailedTranscription(text: "", tokenTimings: [])
        }
        return DetailedTranscription(text: transcript, tokenTimings: [])
    }
}
