import AVFoundation
import FluidAudio
import os
import XCTest
@testable import Resonant

final class FluidAudio018ModelsTests: XCTestCase {

    // MARK: - Nemotron Unified ASR 0.6B

    func testNemotronUnifiedLanguageMapping() {
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage(nil), .auto)
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage(""), .auto)
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage("auto"), .auto)
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage("en"), .en)
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage("de-DE"), .de)
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage("FR"), .fr)
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage("uk"), .uk)
        // Unsupported language gracefully falls back to auto.
        XCTAssertEqual(NemotronUnifiedAdapter.mapLanguage("ja"), .auto)
    }

    func testNemotronUnifiedAdapterMetadata() {
        let adapter = NemotronUnifiedAdapter()
        XCTAssertEqual(adapter.id, "nemotron-unified-multilingual-int8")
        XCTAssertTrue(adapter.supportsAutoLanguageDetection)
        XCTAssertTrue(adapter.supportsDiskBackedURLTranscription)
        XCTAssertEqual(adapter.supportedLanguageCodes.count, 25)
        XCTAssertTrue(adapter.supportedLanguageCodes.contains("en"))
        XCTAssertTrue(adapter.supportedLanguageCodes.contains("de"))
        XCTAssertTrue(adapter.supportedLanguageCodes.contains("uk"))
        XCTAssertFalse(adapter.supportedLanguageCodes.contains("auto"))
    }

    // MARK: - Nemotron 3.5 Transcribe Lite

    @available(macOS 15, *)
    func testNemotronTranscribeLiteWordTimings() {
        let words = [
            NemotronTranscribeLiteWord(text: "Hello", start: 0.12),
            NemotronTranscribeLiteWord(text: "world", start: 0.56),
        ]
        let timings = NemotronTranscribeLiteAdapter.tokenTimings(from: words, durationSeconds: 1.0)
        XCTAssertEqual(timings.count, 2)
        XCTAssertEqual(timings[0].token, "Hello")
        XCTAssertEqual(timings[0].startTime, 0.12, accuracy: 0.0001)
        XCTAssertEqual(timings[0].endTime, 0.56, accuracy: 0.0001)
        XCTAssertEqual(timings[1].token, " world")
        XCTAssertEqual(timings[1].startTime, 0.56, accuracy: 0.0001)
        XCTAssertEqual(timings[1].endTime, 0.60, accuracy: 0.0001)
    }

    @MainActor
    func testNemotron35LiteMeetingBackendRegistration() {
        XCTAssertEqual(MeetingBackendKind.nemotron35Lite.displayName, "Nemotron 3.5 Transcribe Lite")
        XCTAssertEqual(MeetingBackendDownloader.downloadSizeText(.nemotron35Lite), "~1.3 GB")
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.nemotron35Lite))
        XCTAssertTrue(MeetingBackendKind.nemotron35Lite.isListedInPicker)
        if #available(macOS 15, *) {
            XCTAssertTrue(MeetingBackendKind.nemotron35Lite.isAvailable)
            let backend = MeetingBackendFactory.make(.nemotron35Lite)
            XCTAssertEqual(backend.displayName, "Nemotron 3.5 Transcribe Lite")
        }
    }

    // MARK: - Parakeet Unified English 0.6B, Parakeet Ultra & Bark 3.0 Clean

    func testParakeetUnifiedEnglishMetadata() {
        let adapter = ParakeetUnifiedAdapter()
        XCTAssertEqual(adapter.id, "parakeet-unified-en-1120")
        XCTAssertEqual(adapter.supportedLanguageCodes, ["en"])
        XCTAssertFalse(adapter.supportsAutoLanguageDetection)
        XCTAssertTrue(adapter.supportsDiskBackedURLTranscription)
        XCTAssertEqual(ParakeetUnifiedAdapter.streamingConfig.contextSuffix, "70_7_7")
        XCTAssertEqual(ParakeetUnifiedAdapter.streamingConfig.latencyMs, 1120)
    }

    func testParakeetUltraAndBark3CleanVariants() {
        let ultra = FluidAudioAdapter(variant: .parakeetUltra)
        XCTAssertEqual(ultra.id, "parakeet-ultra-0.6b")
        XCTAssertEqual(ultra.variant.modelVersion, .ultra)
        XCTAssertEqual(ultra.variant.repo, .parakeetUltra)
        XCTAssertTrue(ultra.supportsAutoLanguageDetection)
        XCTAssertTrue(ultra.supportedLanguageCodes.contains("en"))
        XCTAssertTrue(ultra.supportedLanguageCodes.contains("de"))

        let bark = FluidAudioAdapter(variant: .bark3Clean)
        XCTAssertEqual(bark.id, "bark-3.0-clean")
        XCTAssertEqual(bark.variant.modelVersion, .bark3Clean)
        XCTAssertEqual(bark.variant.repo, .bark3Clean)
        XCTAssertFalse(bark.supportsAutoLanguageDetection)
        XCTAssertEqual(bark.supportedLanguageCodes, ["en"])

        XCTAssertEqual(FluidAudioAdapter.Variant.parakeetV3.repo, .parakeetV3)
    }

    func testParakeetV3AndUltraSupportAll25EuropeanLanguagesIncludingDutch() {
        let unifiedCodes = NemotronUnifiedAdapter().supportedLanguageCodes
        let expectedEuropeanCodes = [
            "nl", "en", "da", "el", "et", "fi", "hu", "lt", "lv", "mt", "sv",
        ]
        for adapter in [FluidAudioAdapter(variant: .parakeetV3), FluidAudioAdapter(variant: .parakeetUltra)] {
            XCTAssertEqual(adapter.supportedLanguageCodes.count, 25, adapter.id)
            XCTAssertEqual(adapter.supportedLanguageCodes, unifiedCodes, adapter.id)
            for code in expectedEuropeanCodes {
                XCTAssertTrue(adapter.supportedLanguageCodes.contains(code), "\(adapter.id) should support \(code)")
            }
        }

        XCTAssertNil(FluidAudioLanguageHint.map(nil))
        XCTAssertNil(FluidAudioLanguageHint.map(""))
        XCTAssertNil(FluidAudioLanguageHint.map("auto"))
        XCTAssertNil(FluidAudioLanguageHint.map("  AUTO  "))
        XCTAssertEqual(FluidAudioLanguageHint.map("en-US"), FluidAudioLanguageHint.map("en"))
        XCTAssertEqual(FluidAudioLanguageHint.map("nl-NL"), FluidAudioLanguageHint.map("nl"))
        XCTAssertEqual(FluidAudioLanguageHint.map("nl_BE"), FluidAudioLanguageHint.map("nl"))
    }

    @MainActor
    func testParakeetUltraMeetingBackendRegistration() {
        XCTAssertEqual(MeetingBackendKind.parakeetUltra.displayName, "Parakeet Ultra")
        XCTAssertEqual(MeetingBackendDownloader.downloadSizeText(.parakeetUltra), "~630 MB")
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.parakeetUltra))
        XCTAssertTrue(MeetingBackendKind.parakeetUltra.isAvailable)
        let backend = MeetingBackendFactory.make(.parakeetUltra)
        XCTAssertEqual(backend.displayName, "Parakeet Ultra")
    }

    @MainActor
    func testModelRegistryIncludesNewFluidAudio018Models() {
        let registry = ModelRegistry()
        let ids = Set(registry.all.map(\.id))
        XCTAssertTrue(ids.contains("parakeet-ultra-0.6b"))
        #if arch(arm64)
        XCTAssertTrue(ids.contains("parakeet-unified-en-1120"))
        XCTAssertTrue(ids.contains("nemotron-unified-multilingual-int8"))
        #endif
        if #available(macOS 15, *) {
            XCTAssertTrue(ids.contains("bark-3.0-clean"))
            XCTAssertTrue(ids.contains("nemotron-3.5-transcribe-lite"))
        }
    }

    @MainActor
    func testVocabularyBoostSupportAcrossParakeetAndUnifiedAdapters() {
        let registry = ModelRegistry()
        let boostSupportedIDs = Set(
            registry.all
                .filter { $0 is any VocabularyBoostSupporting }
                .map(\.id)
        )
        XCTAssertTrue(boostSupportedIDs.contains("parakeet-tdt-0.6b-v3"))
        XCTAssertTrue(boostSupportedIDs.contains("parakeet-ultra-0.6b"))
        #if arch(arm64)
        XCTAssertTrue(boostSupportedIDs.contains("parakeet-unified-en-1120"))
        XCTAssertTrue(boostSupportedIDs.contains("nemotron-unified-multilingual-int8"))
        #endif
        if #available(macOS 15, *) {
            XCTAssertTrue(boostSupportedIDs.contains("bark-3.0-clean"))
        }
    }

    // MARK: - WAV encoding

    func testWAVEncoderProducesValidPlayableHeader() throws {
        let samples: [Float] = [0.0, 0.5, -0.5, 1.5, -1.5, .nan]
        let wav = WAVEncoder.encode(samples: samples, sampleRate: 24_000)

        XCTAssertEqual(wav.count, 44 + samples.count * 2)
        XCTAssertEqual(String(data: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav[12..<16], encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wav[36..<40], encoding: .ascii), "data")

        let player = try AVAudioPlayer(data: wav)
        XCTAssertGreaterThan(player.duration, 0)
    }

    // MARK: - Pause-Committed Streaming Support

    @MainActor
    func testFluidAudioAdaptersAdvertiseSpeculativeStreamingAndPrerollEligibility() {
        for variant in [FluidAudioAdapter.Variant.parakeetV3, .parakeetUltra] {
            let adapter = FluidAudioAdapter(variant: variant)
            XCTAssertTrue(adapter.supportsSpeculativeStreaming)
            XCTAssertFalse(AppState.shouldPrepareSpeculativeStreamingCapture(for: adapter, isReady: false))
            XCTAssertTrue(AppState.shouldPrepareSpeculativeStreamingCapture(for: adapter, isReady: true))
        }
        let bark = FluidAudioAdapter(variant: .bark3Clean)
        XCTAssertFalse(bark.supportsSpeculativeStreaming)
        XCTAssertFalse(AppState.shouldPrepareSpeculativeStreamingCapture(for: bark, isReady: true))
        XCTAssertThrowsError(try bark.makeFluidAudioStream(language: "en", emitRollingPreview: false))
    }

    func testPauseCommittedDecoderMergesTimingsAndVocabularyBoostAuditsLosslessly() async throws {
        let audit1 = VocabularyBoostAudit(decisions: [
            VocabularyBoostAudit.Decision(
                outcome: .applied,
                term: "Anthropic",
                originalText: "antropic",
                guarded: false,
                source: .manual,
                originalWasRealWord: false,
                originalScore: -3.2,
                replacementScore: -0.4,
                similarity: 0.9
            )
        ])
        let audit2 = VocabularyBoostAudit(decisions: [
            VocabularyBoostAudit.Decision(
                outcome: .vetoed,
                term: "Codex",
                originalText: "model",
                guarded: true,
                source: .screen,
                originalWasRealWord: true,
                originalScore: -1.1,
                replacementScore: -1.0,
                similarity: 0.2
            )
        ])

        let chunkIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let decoder = PauseCommittedStreamingDecoder(
            emitRollingPreview: false,
            decodeSegment: { req in
                let idx = chunkIndex.withLock { value -> Int in
                    let cur = value
                    value += 1
                    return cur
                }
                if idx == 0 {
                    return PauseCommittedStreamingDecoder.DecodeResult(
                        text: "Hello Anthropic.",
                        detectedLanguage: "en",
                        tokenTimings: [
                            TranscriptTokenTiming(token: "Hello", startTime: 0.2, endTime: 0.6),
                            TranscriptTokenTiming(token: " Anthropic.", startTime: 0.7, endTime: 1.4),
                        ],
                        boostAudit: audit1
                    )
                }
                XCTAssertEqual(req.phase, .tail)
                return PauseCommittedStreamingDecoder.DecodeResult(
                    text: "Check the model.",
                    detectedLanguage: "en",
                    tokenTimings: [
                        TranscriptTokenTiming(token: "Check", startTime: 0.1, endTime: 0.4),
                        TranscriptTokenTiming(token: " model.", startTime: 0.5, endTime: 0.9),
                    ],
                    boostAudit: audit2
                )
            },
            isMeetingBusy: { false }
        )

        _ = try await decoder.append(Self.makeVoicedSpeech(seconds: 4.5))
        _ = try await decoder.append(Self.makeSilence(seconds: 1.0))
        let snap = await decoder.metricsSnapshot()
        XCTAssertEqual(snap.committedChunks, 1)

        let finished = try await decoder.finish(remainingSamples: Self.makeVoicedSpeech(seconds: 2.0))
        XCTAssertEqual(finished.text, "Hello Anthropic. Check the model.")
        XCTAssertEqual(finished.tokenTimings.map(\.token), ["Hello", " Anthropic.", " Check", " model."])
        XCTAssertGreaterThan(finished.tokenTimings[2].startTime, finished.tokenTimings[1].endTime)
        XCTAssertEqual(finished.boostAudit?.decisions.count, 2)
        XCTAssertEqual(finished.boostAudit?.appliedTerms, ["Anthropic"])
        XCTAssertEqual(finished.boostAudit?.vetoedTerms, ["Codex"])
    }

    func testPauseCommittedDecoderRejectsEmptyVoicedSegmentBusyCapAndKeepsRollingPreview() async throws {
        // 1. Empty voiced segment must reject so batch recovery runs.
        let emptyDecoder = PauseCommittedStreamingDecoder(
            emitRollingPreview: false,
            decodeSegment: { _ in
                PauseCommittedStreamingDecoder.DecodeResult(text: "   ", detectedLanguage: "en", tokenTimings: [])
            },
            isMeetingBusy: { false }
        )
        _ = try await emptyDecoder.append(Self.makeVoicedSpeech(seconds: 4.5))
        do {
            _ = try await emptyDecoder.append(Self.makeSilence(seconds: 1.0))
            XCTFail("Expected emptyVoicedSegment")
        } catch let error as PauseCommittedStreamingRejection {
            XCTAssertEqual(error, .emptyVoicedSegment)
        }

        // 2. Meeting busy at >=28s hard limit rejects and clears pending audio.
        let busyDecoder = PauseCommittedStreamingDecoder(
            emitRollingPreview: false,
            decodeSegment: { _ in
                XCTFail("Busy decoder should not run ASR")
                return PauseCommittedStreamingDecoder.DecodeResult(text: "", detectedLanguage: nil, tokenTimings: [])
            },
            isMeetingBusy: { true }
        )
        _ = try await busyDecoder.append(Self.makeVoicedSpeech(seconds: 10.0))
        do {
            _ = try await busyDecoder.append(Self.makeVoicedSpeech(seconds: 19.0))
            XCTFail("Expected pendingLimitExceededWhileBusy")
        } catch let error as PauseCommittedStreamingRejection {
            XCTAssertEqual(error, .pendingLimitExceededWhileBusy)
        }
        let busySnap = await busyDecoder.metricsSnapshot()
        XCTAssertEqual(busySnap.pendingSamples, 0)

        // 3. Rolling preview keeps earlier words beyond 6s and resets on commit.
        let nowLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 100.0)
        let previewIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
        let previewDecoder = PauseCommittedStreamingDecoder(
            emitRollingPreview: true,
            decodeSegment: { req in
                if req.phase != .preview {
                    return PauseCommittedStreamingDecoder.DecodeResult(
                        text: "One two three four",
                        detectedLanguage: "en",
                        tokenTimings: [TranscriptTokenTiming(token: "One", startTime: 0.1, endTime: 0.3)]
                    )
                }
                let step = previewIdx.withLock { cur -> Int in let v = cur; cur += 1; return v }
                if step == 0 {
                    return PauseCommittedStreamingDecoder.DecodeResult(
                        text: "One two",
                        detectedLanguage: "en",
                        tokenTimings: [
                            TranscriptTokenTiming(token: "One", startTime: 0.2, endTime: 0.5),
                            TranscriptTokenTiming(token: " two", startTime: 0.6, endTime: 0.9),
                        ]
                    )
                }
                return PauseCommittedStreamingDecoder.DecodeResult(
                    text: "three four",
                    detectedLanguage: "en",
                    tokenTimings: [
                        TranscriptTokenTiming(token: "three", startTime: 2.0, endTime: 2.3),
                        TranscriptTokenTiming(token: " four", startTime: 3.0, endTime: 3.3),
                    ]
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: { nowLock.withLock { $0 } }
        )
        _ = try await previewDecoder.append(Self.makeVoicedSpeech(seconds: 0.5))
        nowLock.withLock { $0 = 101.5 }
        let p1 = try await previewDecoder.append(Self.makeVoicedSpeech(seconds: 2.0))
        XCTAssertEqual(p1, "One two")
        nowLock.withLock { $0 = 105.0 }
        let p2 = try await previewDecoder.append(Self.makeVoicedSpeech(seconds: 5.5))
        XCTAssertTrue(p2.hasPrefix("One two "))
        XCTAssertTrue(p2.contains("three four"))
    }

    func testPauseCommittedSilentPreviewPreservesStreamAndDisplayedText() async throws {
        XCTAssertNil(try FluidAudioAdapter.preparePreviewInput(Self.makeSilence(seconds: 2.0)))
        XCTAssertNil(try FluidAudioAdapter.preparePreviewInput([]))
        XCTAssertNotNil(try FluidAudioAdapter.preparePreviewInput(Self.makeVoicedSpeech(seconds: 2.0)))

        let nowLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 200.0)
        let previewPhaseCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let decoder = PauseCommittedStreamingDecoder(
            policy: PauseCommittedStreamingPolicy(firstCommitMinSamples: 10 * 16_000),
            emitRollingPreview: true,
            decodeSegment: { req in
                if req.phase == .preview {
                    let count = previewPhaseCount.withLock { c -> Int in let cur = c; c += 1; return cur }
                    if count == 0 {
                        return PauseCommittedStreamingDecoder.DecodeResult(
                            text: "Keep visible",
                            detectedLanguage: "en",
                            tokenTimings: [
                                TranscriptTokenTiming(token: "Keep", startTime: 0.2, endTime: 0.6),
                                TranscriptTokenTiming(token: " visible", startTime: 0.7, endTime: 1.2),
                            ]
                        )
                    }
                    // Exercise FluidAudioAdapter's preview preparation on digital silence.
                    guard (try FluidAudioAdapter.preparePreviewInput(req.samples)) != nil else {
                        return PauseCommittedStreamingDecoder.DecodeResult(
                            text: "",
                            detectedLanguage: nil,
                            tokenTimings: []
                        )
                    }
                }
                return PauseCommittedStreamingDecoder.DecodeResult(
                    text: "Keep visible and finish cleanly.",
                    detectedLanguage: "en",
                    tokenTimings: [
                        TranscriptTokenTiming(token: "Keep", startTime: 0.2, endTime: 0.6),
                        TranscriptTokenTiming(token: " visible", startTime: 0.7, endTime: 1.2),
                    ]
                )
            },
            isMeetingBusy: { false },
            isLivePreviewSystemAllowed: { true },
            uptimeProvider: { nowLock.withLock { $0 } }
        )

        _ = try await decoder.append(Self.makeVoicedSpeech(seconds: 0.5))
        nowLock.withLock { $0 = 201.5 }
        let first = try await decoder.append(Self.makeVoicedSpeech(seconds: 2.0))
        XCTAssertEqual(first, "Keep visible")

        // Next rolling window contains digital silence; stream must stay valid and keep displayed text.
        nowLock.withLock { $0 = 206.0 }
        let afterSilence = try await decoder.append(Self.makeSilence(seconds: 6.5))
        XCTAssertEqual(afterSilence, "Keep visible")

        let snap = await decoder.metricsSnapshot()
        XCTAssertEqual(snap.rollingPreviewEmissions, 1)

        let finished = try await decoder.finish()
        XCTAssertEqual(finished.text, "Keep visible and finish cleanly.")
    }

    func testPauseCommittedStreamingVocabularyReplacementAcrossCommittedPrefixAndTail() async throws {
        let audit1 = VocabularyBoostAudit(decisions: [
            VocabularyBoostAudit.Decision(
                outcome: .applied,
                term: "Rotato",
                originalText: "rotato-like",
                guarded: false,
                source: .manual,
                originalWasRealWord: false,
                originalScore: -5.4,
                replacementScore: 4.1,
                similarity: 0.75
            ),
        ])
        let audit2 = VocabularyBoostAudit(decisions: [
            VocabularyBoostAudit.Decision(
                outcome: .applied,
                term: "Tice",
                originalText: "ties",
                guarded: false,
                source: .manual,
                originalWasRealWord: true,
                originalScore: -3.2,
                replacementScore: 4.8,
                similarity: 0.75
            ),
        ])

        let chunkIdx = OSAllocatedUnfairLock<Int>(initialState: 0)
        let decoder = PauseCommittedStreamingDecoder(
            emitRollingPreview: false,
            decodeSegment: { req in
                let idx = chunkIdx.withLock { v -> Int in let cur = v; v += 1; return cur }
                if idx == 0 {
                    XCTAssertEqual(req.phase, .commitPrefix)
                    return PauseCommittedStreamingDecoder.DecodeResult(
                        text: "Use some Rotato elements",
                        detectedLanguage: "en",
                        tokenTimings: [
                            TranscriptTokenTiming(token: "Use", startTime: 0.1, endTime: 0.3),
                            TranscriptTokenTiming(token: " some", startTime: 0.35, endTime: 0.55),
                            TranscriptTokenTiming(token: " Rotato", startTime: 0.6, endTime: 1.0),
                            TranscriptTokenTiming(token: " elements", startTime: 1.05, endTime: 1.5),
                        ],
                        boostAudit: audit1
                    )
                }
                XCTAssertEqual(req.phase, .tail)
                return PauseCommittedStreamingDecoder.DecodeResult(
                    text: "follow Tice notes.",
                    detectedLanguage: "en",
                    tokenTimings: [
                        TranscriptTokenTiming(token: "follow", startTime: 0.1, endTime: 0.4),
                        TranscriptTokenTiming(token: " Tice", startTime: 0.45, endTime: 0.75),
                        TranscriptTokenTiming(token: " notes.", startTime: 0.8, endTime: 1.2),
                    ],
                    boostAudit: audit2
                )
            },
            isMeetingBusy: { false }
        )

        _ = try await decoder.append(Self.makeVoicedSpeech(seconds: 4.5))
        _ = try await decoder.append(Self.makeSilence(seconds: 1.0))
        let snap = await decoder.metricsSnapshot()
        XCTAssertEqual(snap.committedChunks, 1)

        let finished = try await decoder.finish(remainingSamples: Self.makeVoicedSpeech(seconds: 2.0))
        XCTAssertTrue(finished.text.contains("Rotato") && finished.text.contains("Tice"), "Missing replaced terms in \(finished.text)")
        XCTAssertEqual(finished.boostAudit?.appliedTerms, ["Rotato", "Tice"])
        XCTAssertEqual(finished.boostAudit?.decisions.count, 2)
    }

    private static func makeVoicedSpeech(seconds: Double) -> [Float] {
        let count = Int(seconds * 16_000)
        return (0..<count).map { Float(sin(2 * Double.pi * 220 * Double($0) / 16_000)) * 0.2 }
    }

    private static func makeSilence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }
}
