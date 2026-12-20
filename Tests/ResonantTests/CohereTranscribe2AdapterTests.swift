import CTranscribe
import FluidAudio
import XCTest
@testable import Resonant

final class CohereTranscribe2AdapterTests: XCTestCase {

    func testVariantMetadataAndManifests() {
        let nano = CohereTranscribe2Adapter(variant: .nano)
        let large = CohereTranscribe2Adapter(variant: .large)

        XCTAssertEqual(nano.id, "cohere-transcribe-2-nano-q8")
        XCTAssertEqual(large.id, "cohere-transcribe-2-q8")
        XCTAssertEqual(nano.displayName, "Cohere Transcribe 2 Nano")
        XCTAssertEqual(large.displayName, "Cohere Transcribe 2")
        XCTAssertTrue(nano.requiresDownload)
        XCTAssertTrue(large.requiresDownload)
        XCTAssertTrue(nano.supportsAutoLanguageDetection)
        XCTAssertTrue(large.supportsAutoLanguageDetection)
        XCTAssertEqual(
            nano.modelURL?.absoluteString,
            "https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano"
        )
        XCTAssertEqual(
            large.modelURL?.absoluteString,
            "https://huggingface.co/CohereLabs/cohere-transcribe-2.0"
        )

        let expectedLanguages: Set<String> = [
            "ar", "de", "el", "en", "es", "fr", "it",
            "ja", "ko", "nl", "pl", "pt", "vi", "zh",
        ]
        XCTAssertEqual(CohereTranscribe2Adapter.supportedLanguages.count, 14)
        XCTAssertEqual(nano.supportedLanguageCodes, expectedLanguages)
        XCTAssertEqual(large.supportedLanguageCodes, expectedLanguages)

        for variant in CohereTranscribe2Adapter.Variant.allCases {
            let manifest = variant.manifest
            XCTAssertEqual(manifest.files.count, 1)
            let file = manifest.files[0]
            XCTAssertGreaterThan(file.size, 0)
            XCTAssertEqual(file.sha256.count, 64)
            XCTAssertTrue(file.sha256.allSatisfy { $0.isHexDigit })
        }
        XCTAssertEqual(CohereTranscribe2Adapter.Variant.nano.fileSpec.path, "cohere-transcribe-2.0-nano-Q8_0.gguf")
        XCTAssertEqual(CohereTranscribe2Adapter.Variant.large.fileSpec.path, "cohere-transcribe-2.0-Q8_0.gguf")
    }

    func testResolvedLanguageHint() {
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedLanguageHint("es", durationSeconds: 1.5, primedLanguages: []),
            "es"
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedLanguageHint("en-US", durationSeconds: 6.0, primedLanguages: ["fr"]),
            "en"
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedLanguageHint("zh_CN", durationSeconds: 2.0, primedLanguages: []),
            "zh"
        )
        // Unsupported explicit code falls back to auto-detect (nil).
        XCTAssertNil(
            CohereTranscribe2Adapter.resolvedLanguageHint("sv", durationSeconds: 6.0, primedLanguages: ["en"])
        )

        // Clips >= 4 s let Cohere 2 auto-detect even when one language is primed.
        XCTAssertNil(
            CohereTranscribe2Adapter.resolvedLanguageHint("auto", durationSeconds: 4.0, primedLanguages: ["fr"])
        )
        XCTAssertNil(
            CohereTranscribe2Adapter.resolvedLanguageHint(nil, durationSeconds: 5.5, primedLanguages: ["fr"])
        )

        // Short clips (< 4 s) receive a hint only when there is one supported primed language.
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedLanguageHint("auto", durationSeconds: 2.5, primedLanguages: ["fr"]),
            "fr"
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedLanguageHint(nil, durationSeconds: 2.5, primedLanguages: ["sv", "de"]),
            "de"
        )
        XCTAssertNil(
            CohereTranscribe2Adapter.resolvedLanguageHint("auto", durationSeconds: 2.5, primedLanguages: ["en-US", "fr"])
        )
        XCTAssertNil(
            CohereTranscribe2Adapter.resolvedLanguageHint("auto", durationSeconds: 2.5, primedLanguages: ["sv"])
        )
    }

    func testTokenTimingsSpacingPunctuationAndCJK() {
        let englishWords: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "Hello", startTime: 0.10, endTime: 0.40),
            .init(text: "world", startTime: 0.50, endTime: 0.80),
            .init(text: ",", startTime: 0.80, endTime: 0.85),
            .init(text: "   ", startTime: 0.85, endTime: 0.90),
            .init(text: "again!", startTime: 1.00, endTime: 1.40),
        ]
        let englishTimings = CohereTranscribe2Adapter.tokenTimings(from: englishWords, language: "en")
        XCTAssertEqual(englishTimings.map(\.token), ["Hello", " world", ",", " again!"])
        XCTAssertEqual(englishTimings[0].startTime, 0.10, accuracy: 0.001)
        XCTAssertEqual(englishTimings[1].endTime, 0.80, accuracy: 0.001)

        let chineseWords: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "你", startTime: 0.10, endTime: 0.20),
            .init(text: "好", startTime: 0.20, endTime: 0.40),
        ]
        XCTAssertEqual(
            CohereTranscribe2Adapter.tokenTimings(from: chineseWords, language: "zh").map(\.token),
            ["你", "好"]
        )

        let japaneseWords: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "こん", startTime: 0.10, endTime: 0.30),
            .init(text: "にちは", startTime: 0.30, endTime: 0.60),
        ]
        XCTAssertEqual(
            CohereTranscribe2Adapter.tokenTimings(from: japaneseWords, language: "ja-JP").map(\.token),
            ["こん", "にちは"]
        )
    }

    func testSplitAudioRangesContiguousAtLowEnergyBoundary() {
        XCTAssertEqual(CohereTranscribe2Adapter.splitAudioRanges(samples: [], maxChunkSamples: 1000), [])

        let shortSamples = [Float](repeating: 0.1, count: 8000)
        XCTAssertEqual(
            CohereTranscribe2Adapter.splitAudioRanges(samples: shortSamples, maxChunkSamples: 16_000),
            [0..<8000]
        )

        let sampleRate = 16_000
        var samples = [Float](repeating: 0.25, count: 3 * sampleRate)
        // Carve a silent pause around 0.80 s inside the first chunk's search window.
        let silenceStart = 12_800
        let silenceEnd = 14_400
        for idx in silenceStart..<silenceEnd {
            samples[idx] = 0
        }
        let maxChunkSamples = 16_000
        let ranges = CohereTranscribe2Adapter.splitAudioRanges(
            samples: samples,
            maxChunkSamples: maxChunkSamples,
            sampleRate: sampleRate
        )
        XCTAssertGreaterThan(ranges.count, 1)
        XCTAssertEqual(ranges.first?.lowerBound, 0)
        XCTAssertEqual(ranges.last?.upperBound, samples.count)
        for index in ranges.indices {
            XCTAssertLessThanOrEqual(ranges[index].count, maxChunkSamples)
            XCTAssertGreaterThan(ranges[index].count, 0)
            if index + 1 < ranges.count {
                XCTAssertEqual(ranges[index].upperBound, ranges[index + 1].lowerBound)
            }
        }
        XCTAssertTrue((silenceStart...silenceEnd).contains(ranges[0].upperBound))

        // 1 sample past maxChunkSamples must balance near midpoint rather than leaving a tiny tail.
        let oneOverMax = 10 * sampleRate + 1
        let balancedSamples = [Float](repeating: 0.2, count: oneOverMax)
        let balanced = CohereTranscribe2Adapter.splitAudioRanges(
            samples: balancedSamples,
            maxChunkSamples: 10 * sampleRate,
            sampleRate: sampleRate
        )
        XCTAssertEqual(balanced.count, 2)
        XCTAssertGreaterThanOrEqual(balanced[0].count, 2 * sampleRate)
        XCTAssertGreaterThanOrEqual(balanced[1].count, 2 * sampleRate)
        XCTAssertEqual(balanced[0].upperBound, balanced[1].lowerBound)
        XCTAssertEqual(balanced[1].upperBound, oneOverMax)
    }

    func testScriptAwareSpacingAndChunkJoining() {
        // Empty detected language on pure CJK still avoids spaces between Han/Kana tokens.
        let cjkNilLang: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "你", startTime: 0.1, endTime: 0.2),
            .init(text: "好", startTime: 0.2, endTime: 0.4),
        ]
        XCTAssertEqual(
            CohereTranscribe2Adapter.tokenTimings(from: cjkNilLang, language: nil).map(\.token),
            ["你", "好"]
        )

        // Latin words inside a CJK utterance keep spaces between adjacent Latin tokens.
        let mixedWords: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "我", startTime: 0.1, endTime: 0.2),
            .init(text: "love", startTime: 0.2, endTime: 0.4),
            .init(text: "Swift", startTime: 0.4, endTime: 0.6),
            .init(text: "!", startTime: 0.6, endTime: 0.7),
        ]
        XCTAssertEqual(
            CohereTranscribe2Adapter.tokenTimings(from: mixedWords, language: "zh").map(\.token),
            ["我", "love", " Swift", "!"]
        )

        XCTAssertEqual(CohereTranscribe2Adapter.joinChunkTexts(["Hello", "world"]), "Hello world")
        XCTAssertEqual(CohereTranscribe2Adapter.joinChunkTexts(["你", "好"]), "你好")
    }

    func testTruncationContinuationStartSample() {
        let sliceCount = 160_000 // 10 s
        XCTAssertNil(CohereTranscribe2Adapter.truncationContinuationStartSample(sliceCount: sliceCount, words: []))

        let midWords: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "Hello", startTime: 0.2, endTime: 0.8),
            .init(text: "world", startTime: 0.9, endTime: 4.5),
        ]
        XCTAssertEqual(
            CohereTranscribe2Adapter.truncationContinuationStartSample(sliceCount: sliceCount, words: midWords),
            72_000
        )

        let nearEndWords: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "Done", startTime: 9.0, endTime: 9.8),
        ]
        XCTAssertNil(
            CohereTranscribe2Adapter.truncationContinuationStartSample(sliceCount: sliceCount, words: nearEndWords)
        )

        // Stuck word at 0–0 s yields continuationStartSample == nil and must trigger bisection when >= 4 s.
        let stuckWord: [CohereTranscribe2Handle.RawWord] = [
            .init(text: "Before", startTime: 0.0, endTime: 0.0),
        ]
        let stuckStart = CohereTranscribe2Adapter.truncationContinuationStartSample(sliceCount: sliceCount, words: stuckWord)
        XCTAssertNil(stuckStart)
        XCTAssertTrue(
            CohereTranscribe2Adapter.shouldBisectTruncatedChunk(
                sliceCount: 6 * 16_000,
                continuationStartSample: stuckStart
            )
        )
        XCTAssertFalse(
            CohereTranscribe2Adapter.shouldBisectTruncatedChunk(
                sliceCount: 6 * 16_000,
                continuationStartSample: 72_000
            )
        )
        XCTAssertFalse(
            CohereTranscribe2Adapter.shouldBisectTruncatedChunk(
                sliceCount: 3 * 16_000,
                continuationStartSample: stuckStart
            )
        )
    }

    func testMeetingLanguageResolution() {
        // Explicit configured language is honored at both short (< 4 s) and long (>= 4 s) durations.
        XCTAssertEqual(
            MeetingCohere2Backend.resolveMeetingLanguageHint(
                configuredLanguage: "fr-FR",
                durationSeconds: 1.5,
                lastDetectedLanguage: "de",
                primedLanguages: ["es"]
            ),
            "fr"
        )
        XCTAssertEqual(
            MeetingCohere2Backend.resolveMeetingLanguageHint(
                configuredLanguage: "fr",
                durationSeconds: 8.0,
                lastDetectedLanguage: "de",
                primedLanguages: ["es"]
            ),
            "fr"
        )

        // Auto mode >= 4 s always auto-detects regardless of prior or primed languages.
        XCTAssertNil(
            MeetingCohere2Backend.resolveMeetingLanguageHint(
                configuredLanguage: "auto",
                durationSeconds: 4.0,
                lastDetectedLanguage: "de",
                primedLanguages: ["es"]
            )
        )

        // Auto mode < 4 s prefers last detected channel language, else single supported primed language.
        XCTAssertEqual(
            MeetingCohere2Backend.resolveMeetingLanguageHint(
                configuredLanguage: "auto",
                durationSeconds: 2.0,
                lastDetectedLanguage: "de",
                primedLanguages: ["es"]
            ),
            "de"
        )
        XCTAssertEqual(
            MeetingCohere2Backend.resolveMeetingLanguageHint(
                configuredLanguage: "auto",
                durationSeconds: 2.0,
                lastDetectedLanguage: nil,
                primedLanguages: ["es"]
            ),
            "es"
        )
        XCTAssertNil(
            MeetingCohere2Backend.resolveMeetingLanguageHint(
                configuredLanguage: "auto",
                durationSeconds: 2.0,
                lastDetectedLanguage: nil,
                primedLanguages: ["es", "en"]
            )
        )
    }

    func testAppTerminationGateObserverLifecycle() {
        AppTerminationGate.resetForTesting()
        defer { AppTerminationGate.resetForTesting() }

        let lock = NSLock()
        var callCount = 0
        let keepId = AppTerminationGate.registerObserver {
            lock.withLock { callCount += 1 }
        }
        let removedId = AppTerminationGate.registerObserver {
            lock.withLock { callCount += 10 }
        }
        AppTerminationGate.unregisterObserver(removedId)

        let teardownOkId = AppTerminationGate.registerTeardownObserver { true }
        let quiesced = AppTerminationGate.markTerminating()
        XCTAssertTrue(quiesced)
        XCTAssertFalse(AppTerminationGate.didTeardownTimeOut)
        XCTAssertTrue(AppTerminationGate.isTerminating)
        XCTAssertEqual(lock.withLock { callCount }, 1)

        AppTerminationGate.unregisterObserver(keepId)
        AppTerminationGate.unregisterTeardownObserver(teardownOkId)

        AppTerminationGate.resetForTesting()
        let timedOutId = AppTerminationGate.registerTeardownObserver { false }
        let quiescedAfterTimeout = AppTerminationGate.markTerminating()
        XCTAssertFalse(quiescedAfterTimeout)
        XCTAssertTrue(AppTerminationGate.didTeardownTimeOut)
        AppTerminationGate.unregisterTeardownObserver(timedOutId)
    }

    func testMeetingBackendCancelledPrepareAfterTeardownThrowsNotPrepared() async throws {
        let loaderStarted = XCTestExpectation(description: "cohere2 loader started")
        let gateLock = NSLock()
        var resumeContinuation: CheckedContinuation<Void, Never>?

        let store = MeetingSharedModelStore(
            cohere2NanoLoader: {
                loaderStarted.fulfill()
                await withCheckedContinuation { cont in
                    gateLock.withLock { resumeContinuation = cont }
                }
                throw CancellationError()
            }
        )
        let backend = MeetingCohere2Backend(variant: .nano, store: store)

        let prepareTask = Task {
            try await backend.prepare { _ in }
        }
        await fulfillment(of: [loaderStarted], timeout: 2.0)

        await backend.tearDown()
        prepareTask.cancel()
        let continuation = gateLock.withLock { resumeContinuation }
        continuation?.resume()

        do {
            try await prepareTask.value
            XCTFail("Expected cancelled prepare after tearDown to throw")
        } catch is CancellationError {
            // Expected
        }

        do {
            _ = try await backend.transcribeSegments([Float](repeating: 0.1, count: 16_000), locale: Locale(identifier: "en_US"))
            XCTFail("Expected torn-down backend to throw notPrepared")
        } catch MeetingTranscriptionBackendError.notPrepared {
            // Expected
        }
    }

    @MainActor
    func testModelRegistryAndMeetingBackendWiring() {
        let registry = ModelRegistry()
        let ids = registry.all.map(\.id)
        XCTAssertTrue(ids.contains("cohere-transcribe-2-nano-q8"))
        XCTAssertTrue(ids.contains("cohere-transcribe-2-q8"))

        XCTAssertEqual(MeetingBackendKind.cohere2Nano.displayName, "Cohere Transcribe 2 Nano")
        XCTAssertEqual(MeetingBackendKind.cohere2.displayName, "Cohere Transcribe 2")
        XCTAssertEqual(MeetingBackendKind.cohere2Nano.sharedDictationModelID, "cohere-transcribe-2-nano-q8")
        XCTAssertEqual(MeetingBackendKind.cohere2.sharedDictationModelID, "cohere-transcribe-2-q8")
        XCTAssertTrue(MeetingBackendKind.cohere2Nano.isAvailable)
        XCTAssertTrue(MeetingBackendKind.cohere2.isAvailable)
        XCTAssertNil(MeetingBackendKind.cohere2Nano.unavailability)
        XCTAssertNil(MeetingBackendKind.cohere2.unavailability)

        let nanoBackend = MeetingBackendFactory.make(.cohere2Nano)
        let largeBackend = MeetingBackendFactory.make(.cohere2)
        XCTAssertTrue(nanoBackend is MeetingCohere2Backend)
        XCTAssertTrue(largeBackend is MeetingCohere2Backend)
        XCTAssertEqual((nanoBackend as? MeetingCohere2Backend)?.variant, .nano)
        XCTAssertEqual((largeBackend as? MeetingCohere2Backend)?.variant, .large)

        XCTAssertEqual(WebUIBridge.meetingBackendMaker(.cohere2Nano), "cohere")
        XCTAssertEqual(WebUIBridge.meetingBackendMaker(.cohere2), "cohere")
        XCTAssertFalse(WebUIBridge.meetingBackendDescription(.cohere2Nano).isEmpty)
        XCTAssertFalse(WebUIBridge.meetingBackendDescription(.cohere2).isEmpty)
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.cohere2Nano))
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.cohere2))

        let snapshot = WebUIBridge.makeModelsSnapshot(
            registry: registry,
            activeMeetingBackend: .cohere2Nano,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil
        )
        let meetingByID = Dictionary(uniqueKeysWithValues: snapshot.meeting.map { ($0.id, $0) })
        XCTAssertEqual(meetingByID["cohere2Nano"]?.sharesMemory, true)
        XCTAssertEqual(meetingByID["cohere2Nano"]?.isDefault, true)
        XCTAssertEqual(meetingByID["cohere2"]?.sharesMemory, true)
        XCTAssertEqual(meetingByID["parakeet"]?.sharesMemory, true)
        XCTAssertEqual(meetingByID["parakeet"]?.isDefault, false)
        XCTAssertEqual(meetingByID["qwen3"]?.sharesMemory, false)

        #if arch(arm64)
        if #available(macOS 15, *) {
            XCTAssertTrue(ids.contains("cohere-transcribe-2-nano-ane"))
        }
        #endif
    }

    func testResolvedTranscriptStyleHonorsFillerAndFalseStartToggles() {
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedTranscriptStyle(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true
            ),
            .clean
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedTranscriptStyle(
                removeFillersEnabled: false,
                removeFalseStartsEnabled: true
            ),
            .verbatim
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedTranscriptStyle(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: false
            ),
            .verbatim
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedTranscriptStyle(
                removeFillersEnabled: false,
                removeFalseStartsEnabled: false
            ),
            .verbatim
        )
    }

    func testLivePreviewCapabilityForCohere2Variants() {
        let nano = CohereTranscribe2Adapter(variant: .nano)
        let large = CohereTranscribe2Adapter(variant: .large)

        XCTAssertTrue(nano.supportsLivePreview)
        XCTAssertFalse(large.supportsLivePreview)
        // Unloaded adapters must never start loads/downloads for preview.
        XCTAssertNil(nano.makePreviewDecoder(language: "auto"))
        XCTAssertNil(large.makePreviewDecoder(language: "auto"))
    }

    func testFluidAudio0186CohereCoreMLVariantsAndPrompting() {
        let legacy = CohereTranscribeAdapter(variant: .march2026)
        let nanoANE = CohereTranscribeAdapter(variant: .transcribe2NanoANE)

        XCTAssertEqual(legacy.id, "cohere-transcribe-q8")
        XCTAssertFalse(legacy.supportsAutoLanguageDetection)
        XCTAssertEqual(legacy.variant.cohereModel, .transcribeMarch2026)
        XCTAssertEqual(legacy.variant.repo, .cohereTranscribeCoreml)
        XCTAssertTrue(legacy.variant.needsRootVocabWorkaround)

        XCTAssertEqual(nanoANE.id, "cohere-transcribe-2-nano-ane")
        XCTAssertTrue(nanoANE.supportsAutoLanguageDetection)
        XCTAssertEqual(nanoANE.variant.cohereModel, .transcribe2Nano)
        XCTAssertEqual(nanoANE.variant.repo, .cohereTranscribe2NanoCoreml)
        XCTAssertFalse(nanoANE.variant.needsRootVocabWorkaround)
        XCTAssertEqual(nanoANE.supportedLanguageCodes.count, 14)
        XCTAssertEqual(nanoANE.downloadSizeBytes, ModelFileManifest.cohereTranscribe2NanoANE.totalBytes)
        XCTAssertTrue(nanoANE.description.contains(ModelFileManifest.cohereTranscribe2NanoANE.approximateSizeText))
        XCTAssertEqual(
            CohereTranscribeAdapter.repoDirectory(for: .transcribe2NanoANE).appendingPathComponent("q8", isDirectory: true),
            CohereTranscribeAdapter.modelDirectory(for: .transcribe2NanoANE)
        )

        // Legacy 03-2026 always resolves to a concrete language (no auto-detect).
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLLanguage(
                for: .march2026,
                language: "auto",
                durationSeconds: 8.0,
                primedLanguages: []
            ),
            .english
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLLanguage(
                for: .march2026,
                language: "auto",
                durationSeconds: 8.0,
                primedLanguages: ["de"]
            ),
            .german
        )

        // 2.0 Nano ANE auto-detects >= 4 s and primes single supported language < 4 s.
        XCTAssertNil(
            CohereTranscribeAdapter.resolvedCoreMLLanguage(
                for: .transcribe2NanoANE,
                language: "auto",
                durationSeconds: 5.0,
                primedLanguages: ["fr"]
            )
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLLanguage(
                for: .transcribe2NanoANE,
                language: "auto",
                durationSeconds: 2.0,
                primedLanguages: ["fr"]
            ),
            .french
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLLanguage(
                for: .transcribe2NanoANE,
                language: "ja-JP",
                durationSeconds: 8.0,
                primedLanguages: []
            ),
            .japanese
        )

        // Transcript mode resolution: Nano ANE honors toggles; 03-2026 stays verbatim.
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLTranscriptMode(
                for: .transcribe2NanoANE,
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true
            ),
            .clean
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLTranscriptMode(
                for: .transcribe2NanoANE,
                removeFillersEnabled: false,
                removeFalseStartsEnabled: true
            ),
            .verbatim
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLTranscriptMode(
                for: .march2026,
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true
            ),
            .verbatim
        )

        // Auto mode with primed ja/zh uses pause-aligned chunking to avoid sliding-window drops.
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLChunkingMode(resolvedLanguage: nil, primedLanguages: ["en", "ja"]),
            .pauseAligned()
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLChunkingMode(resolvedLanguage: nil, primedLanguages: ["zh-CN"]),
            .pauseAligned()
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLChunkingMode(resolvedLanguage: nil, primedLanguages: ["en", "de"]),
            .automatic
        )
        XCTAssertEqual(
            CohereTranscribeAdapter.resolvedCoreMLChunkingMode(resolvedLanguage: .japanese, primedLanguages: ["ja"]),
            .automatic
        )
    }

    func testDictationPreviewTranscriptHandlesCJKRollingWindowsWithoutStraySpaces() {
        var preview = DictationPreviewTranscript()
        let first = preview.update(
            tokens: [
                TranscriptTokenTiming(token: "今", startTime: 0.2, endTime: 0.5),
                TranscriptTokenTiming(token: "日", startTime: 0.6, endTime: 0.9),
                TranscriptTokenTiming(token: "は", startTime: 1.0, endTime: 1.3),
            ],
            windowStart: 0.0
        )
        XCTAssertEqual(first, "今日は")

        // Next rolling window starts at 0.8 s: "今" and "日" confirm, "は" overlaps, "良い" is new.
        let second = preview.update(
            tokens: [
                TranscriptTokenTiming(token: "は", startTime: 0.2, endTime: 0.5),
                TranscriptTokenTiming(token: "良", startTime: 0.6, endTime: 0.9),
                TranscriptTokenTiming(token: "い", startTime: 1.0, endTime: 1.3),
            ],
            windowStart: 0.8
        )
        XCTAssertEqual(second, "今日は良い")
    }

    func testCTranscribeFFISmoke() {
        let versionPtr = transcribe_version()
        let version = versionPtr.map { String(cString: $0) } ?? ""
        XCTAssertFalse(version.isEmpty)
        XCTAssertEqual(version, "\(TRANSCRIBE_VERSION_MAJOR).\(TRANSCRIBE_VERSION_MINOR).\(TRANSCRIBE_VERSION_PATCH)")

        var loadParams = transcribe_model_load_params()
        transcribe_model_load_params_init(&loadParams)
        XCTAssertEqual(loadParams.struct_size, UInt64(transcribe_abi_struct_size(TRANSCRIBE_ABI_MODEL_LOAD_PARAMS)))

        var sessionParams = transcribe_session_params()
        transcribe_session_params_init(&sessionParams)
        XCTAssertEqual(sessionParams.struct_size, UInt64(transcribe_abi_struct_size(TRANSCRIBE_ABI_SESSION_PARAMS)))

        var runParams = transcribe_run_params()
        transcribe_run_params_init(&runParams)
        XCTAssertEqual(runParams.struct_size, UInt64(transcribe_abi_struct_size(TRANSCRIBE_ABI_RUN_PARAMS)))

        var caps = transcribe_capabilities()
        transcribe_capabilities_init(&caps)
        XCTAssertEqual(caps.struct_size, UInt64(transcribe_abi_struct_size(TRANSCRIBE_ABI_CAPABILITIES)))

        var limits = transcribe_session_limits()
        transcribe_session_limits_init(&limits)
        XCTAssertEqual(limits.struct_size, UInt64(transcribe_abi_struct_size(TRANSCRIBE_ABI_SESSION_LIMITS)))

        var word = transcribe_word()
        transcribe_word_init(&word)
        XCTAssertEqual(word.struct_size, UInt64(transcribe_abi_struct_size(TRANSCRIBE_ABI_WORD)))
    }

    func testPreservesVerifiedDownloadOnLoadTimeout() {
        XCTAssertTrue(CohereTranscribe2Adapter(variant: .nano).preservesVerifiedDownloadOnLoadTimeout)
        XCTAssertTrue(CohereTranscribe2Adapter(variant: .large).preservesVerifiedDownloadOnLoadTimeout)
        XCTAssertTrue(CohereTranscribeAdapter(variant: .transcribe2NanoANE).preservesVerifiedDownloadOnLoadTimeout)
        XCTAssertFalse(CohereTranscribeAdapter(variant: .march2026).preservesVerifiedDownloadOnLoadTimeout)
    }

    func testResolvedCPUThreadCountPrefersPerfLevel0AndClamps() {
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedCPUThreadCount(
                perfLevel0PhysicalCores: 4,
                physicalCores: 8,
                activeProcessorCount: 8
            ),
            4
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedCPUThreadCount(
                perfLevel0PhysicalCores: nil,
                physicalCores: 6,
                activeProcessorCount: 12
            ),
            6
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedCPUThreadCount(
                perfLevel0PhysicalCores: 0,
                physicalCores: nil,
                activeProcessorCount: 12
            ),
            8
        )
        XCTAssertEqual(
            CohereTranscribe2Adapter.resolvedCPUThreadCount(
                perfLevel0PhysicalCores: nil,
                physicalCores: nil,
                activeProcessorCount: 0
            ),
            1
        )
        XCTAssertTrue((1...8).contains(CohereTranscribe2Adapter.optimalCPUThreadCount()))
    }

    func testIsSilentAudioRejectsSilenceAndPreservesQuietSpeech() {
        XCTAssertTrue(CohereTranscribe2Adapter.isSilentAudio([]))
        XCTAssertTrue(CohereTranscribe2Adapter.isSilentAudio([Float](repeating: 0, count: 32_000)))
        XCTAssertTrue(CohereTranscribe2Adapter.isSilentAudio([Float](repeating: 1e-4, count: 16_000)))
        XCTAssertTrue(CohereTranscribe2Adapter.isSilentAudio([Float](repeating: 0, count: 160)))
        XCTAssertFalse(CohereTranscribe2Adapter.isSilentAudio([Float](repeating: 0.002, count: 160)))

        var singleSampleClick = [Float](repeating: 0, count: 32_000)
        singleSampleClick[8_000] = 0.002
        XCTAssertTrue(CohereTranscribe2Adapter.isSilentAudio(singleSampleClick))

        var loudSingleClick = [Float](repeating: 0, count: 32_000)
        loudSingleClick[8_000] = 0.5
        XCTAssertTrue(CohereTranscribe2Adapter.isSilentAudio(loudSingleClick))

        var longQuietBurst = [Float](repeating: 0, count: 160_000)
        for index in 40_000..<41_600 {
            longQuietBurst[index] = 0.002
        }
        XCTAssertFalse(CohereTranscribe2Adapter.isSilentAudio(longQuietBurst))

        var trailingQuietBurst = [Float](repeating: 0, count: 32_100)
        for index in (trailingQuietBurst.count - 320)..<trailingQuietBurst.count {
            trailingQuietBurst[index] = 0.002
        }
        XCTAssertFalse(CohereTranscribe2Adapter.isSilentAudio(trailingQuietBurst))
    }

    @MainActor
    func testMeetingBackendCohere2NanoANEAndWordAlignment() {
        XCTAssertEqual(MeetingBackendKind.cohere2NanoANE.displayName, "Cohere Transcribe 2 Nano (ANE)")
        XCTAssertEqual(MeetingBackendKind.cohere2NanoANE.sharedDictationModelID, "cohere-transcribe-2-nano-ane")
        XCTAssertEqual(
            MeetingBackendDownloader.downloadSizeText(.cohere2NanoANE),
            ModelFileManifest.cohereTranscribe2NanoANE.approximateSizeText
        )
        XCTAssertEqual(WebUIBridge.meetingBackendMaker(.cohere2NanoANE), "cohere")
        XCTAssertFalse(WebUIBridge.meetingBackendDescription(.cohere2NanoANE).isEmpty)
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.cohere2NanoANE))

        if #available(macOS 15, *) {
            #if arch(arm64)
            XCTAssertTrue(MeetingBackendKind.cohere2NanoANE.isAvailable)
            XCTAssertNil(MeetingBackendKind.cohere2NanoANE.unavailability)
            #endif
            let backend = MeetingBackendFactory.make(.cohere2NanoANE)
            XCTAssertEqual(backend.displayName, "Cohere Transcribe 2 Nano (ANE)")

            let timings = [
                WordTiming(word: "hello", startTime: 0.5, endTime: 0.9),
                WordTiming(word: "world", startTime: 1.0, endTime: 1.4),
            ]
            let aligned = MeetingCohereBackend.alignedWords(
                from: timings,
                text: "Hello world",
                leadingOffset: 0.2,
                rawDuration: 1.1
            )
            XCTAssertEqual(aligned.count, 2)
            XCTAssertEqual(aligned[0].text, "Hello")
            XCTAssertEqual(aligned[0].startOffset, 0.3, accuracy: 0.001)
            XCTAssertEqual(aligned[0].endOffset, 0.7, accuracy: 0.001)
            XCTAssertEqual(aligned[1].text, "world")
            XCTAssertEqual(aligned[1].startOffset, 0.8, accuracy: 0.001)
            XCTAssertEqual(aligned[1].endOffset, 1.1, accuracy: 0.001)
        }
    }
}
