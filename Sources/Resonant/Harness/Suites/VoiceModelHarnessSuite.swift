import Foundation

/// Tests local CoreML voice models (Parakeet v3 + CTC Vocabulary Boost + Silero/energy VAD)
/// end-to-end with deterministic synthesized 16 kHz mono WAV audio and pure DSP negative gates.
@MainActor
struct VoiceModelHarnessSuite: HarnessSuite {
    let id = "voice_models"
    let title = "Local Voice Models & Acoustic Pipeline"
    let description = "Benchmarks installed CoreML STT models, token timing alignment, VAD segmentation, CTC vocabulary boost, and acoustic negative gates."

    func run(context: HarnessRunContext) async -> HarnessSuiteResult {
        var cases: [HarnessCase] = [
            HarnessCase("model_inventory", "Local voice model & CTC helper inventory") {
                try await runModelInventory(context: context, caseID: "voice_models.model_inventory")
            },
            HarnessCase("clean_prose", "Parakeet v3 clean prose decode, WER/CER & timings") {
                try await runVoiceFixtureCase(
                    context: context,
                    caseID: "voice_models.clean_prose",
                    slug: "clean-prose",
                    fixtureKind: "clean_prose",
                    phrase: "Good morning team. Let us review the release checklist before shipping Friday afternoon.",
                    configuration: PostProcessingConfiguration(
                        removeFillersEnabled: true,
                        removeFalseStartsEnabled: true,
                        itnEnabled: true,
                        autoPunctuationEnabled: true,
                        bulletPointsEnabled: true
                    ),
                    vocabTerms: [],
                    maxWER: 0.30,
                    maxCER: 0.22,
                    maxRTF: 0.75,
                    expectedTokensInProcessed: ["release", "checklist"]
                )
            },
            HarnessCase("itn_currency_numbers", "Audio -> Parakeet v3 -> ITN currency & percent") {
                try await runVoiceFixtureCase(
                    context: context,
                    caseID: "voice_models.itn_currency_numbers",
                    slug: "itn-currency",
                    fixtureKind: "itn_currency",
                    phrase: "The budget is two hundred fifty dollars and growth reached twelve percent.",
                    alternateReferences: ["The budget is $250 and growth reached 12%."],
                    configuration: PostProcessingConfiguration(
                        removeFillersEnabled: true,
                        removeFalseStartsEnabled: true,
                        itnEnabled: true,
                        autoPunctuationEnabled: true,
                        bulletPointsEnabled: false
                    ),
                    vocabTerms: [],
                    maxWER: 0.25,
                    maxCER: 0.20,
                    maxRTF: 0.75,
                    expectedTokensInProcessed: ["$250", "12%"]
                )
            },
            HarnessCase("question_inference", "Audio -> Parakeet v3 -> Question inference & punctuation") {
                try await runVoiceFixtureCase(
                    context: context,
                    caseID: "voice_models.question_inference",
                    slug: "question",
                    fixtureKind: "question_inference",
                    phrase: "Did we verify the audio pipeline before lunch?",
                    configuration: PostProcessingConfiguration(
                        removeFillersEnabled: true,
                        removeFalseStartsEnabled: true,
                        itnEnabled: true,
                        autoPunctuationEnabled: true,
                        bulletPointsEnabled: false
                    ),
                    vocabTerms: [],
                    maxWER: 0.35,
                    maxCER: 0.25,
                    maxRTF: 0.75,
                    expectedTokensInProcessed: ["?"]
                )
            },
            HarnessCase("fillers_and_false_starts", "Audio -> Parakeet v3 -> Filler & false start removal") {
                try await runVoiceFixtureCase(
                    context: context,
                    caseID: "voice_models.fillers_and_false_starts",
                    slug: "fillers",
                    fixtureKind: "filler_removal",
                    phrase: "Um I think we should update the release notes tomorrow morning.",
                    configuration: PostProcessingConfiguration(
                        removeFillersEnabled: true,
                        removeFalseStartsEnabled: true,
                        itnEnabled: true,
                        autoPunctuationEnabled: true,
                        bulletPointsEnabled: false
                    ),
                    vocabTerms: [],
                    maxWER: 0.35,
                    maxCER: 0.25,
                    maxRTF: 0.75,
                    expectedTokensInProcessed: ["update", "release", "notes"]
                )
            },
            HarnessCase("vocab_boost_engine", "CTC vocabulary boost rescoring & audit trail") {
                try await runVocabBoostCase(context: context, caseID: "voice_models.vocab_boost_engine")
            },
            HarnessCase("acoustic_negative_gates", "Silence, ultra-short, clipped & noisy floor acoustic gates") {
                try await runAcousticNegativeGates(context: context, caseID: "voice_models.acoustic_negative_gates")
            },
        ]

        // If Nemotron Streaming is also downloaded locally, benchmark it automatically too.
        let inventory = context.inventoryModels()
        if inventory.first(where: { $0.id == "nemotron-streaming-en-1120" })?.isDownloaded == true {
            cases.append(
                HarnessCase("nemotron_streaming_check", "Nemotron Streaming local inference check") {
                    try await runNemotronCheck(context: context, caseID: "voice_models.nemotron_streaming_check")
                }
            )
        }

        return await HarnessCaseRunner.executeSuite(
            id: id,
            title: title,
            description: description,
            context: context,
            cases: cases
        )
    }

    // MARK: - Cases

    private func runModelInventory(context: HarnessRunContext, caseID: String) async throws -> HarnessCaseOutcome {
        let models = await HarnessCaseRunner.measureSpan(
            bus: context.bus,
            suiteID: id,
            caseID: caseID,
            name: "inventory_models"
        ) {
            context.inventoryModels()
        }

        let parakeet = models.first { $0.id == "parakeet-tdt-0.6b-v3" }
        let ctcDownloaded = ParakeetVocabularyBoostEngine.isModelDownloaded
        let downloadedNames = models.filter(\.isDownloaded).map(\.id)

        let assertions = [
            HarnessAssertionResult(
                name: "registry_has_adapters",
                passed: !models.isEmpty,
                expected: ">= 1 adapters",
                actual: "\(models.count)"
            ),
            HarnessAssertionResult(
                name: "parakeet_v3_downloaded",
                passed: parakeet?.isDownloaded == true,
                expected: "true",
                actual: "\(parakeet?.isDownloaded ?? false)"
            ),
            HarnessAssertionResult(
                name: "ctc_vocab_helper_present",
                passed: ctcDownloaded,
                expected: "true",
                actual: "\(ctcDownloaded)"
            ),
        ]

        return HarnessCaseOutcome(
            summary: "Inventoried \(models.count) adapters (\(downloadedNames.count) installed: \(downloadedNames.joined(separator: ", "))); CTC boost=\(ctcDownloaded)",
            assertions: assertions,
            metrics: [
                "registered_models": Double(models.count),
                "installed_models": Double(downloadedNames.count),
                "ctc_downloaded": ctcDownloaded ? 1 : 0,
            ],
            metadata: ["installed_ids": downloadedNames.joined(separator: ",")]
        )
    }

    private func runVoiceFixtureCase(
        context: HarnessRunContext,
        caseID: String,
        slug: String,
        fixtureKind: String,
        phrase: String,
        alternateReferences: [String] = [],
        configuration: PostProcessingConfiguration,
        vocabTerms: [String],
        maxWER: Double,
        maxCER: Double,
        maxRTF: Double,
        expectedTokensInProcessed: [String]
    ) async throws -> HarnessCaseOutcome {
        let wavURL = try await HarnessCaseRunner.measureSpan(
            bus: context.bus,
            suiteID: id,
            caseID: caseID,
            name: "synthesize_wav"
        ) {
            try SyntheticAudioFixtureGenerator.synthesizeSpeechWAV(
                phrase: phrase,
                slug: slug,
                cacheDirectory: context.audioCacheDir
            )
        }

        let telemetry = try await Self.executeVoiceProbeTelemetry(
            context: context,
            suiteID: id,
            caseID: caseID,
            modelID: "parakeet-tdt-0.6b-v3",
            fixtureKind: fixtureKind,
            expectedPhrase: phrase,
            alternateReferences: alternateReferences,
            wavURL: wavURL,
            configuration: configuration,
            vocabTerms: vocabTerms
        )
        context.bus.recordVoiceSample(telemetry)

        var assertions: [HarnessAssertionResult] = [
            HarnessAssertionResult(
                name: "transcript_non_empty",
                passed: !telemetry.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                expected: "non-empty",
                actual: telemetry.rawTranscript
            ),
            HarnessAssertionResult(
                name: "wer_within_budget",
                passed: (telemetry.wer ?? 1.0) <= maxWER,
                expected: "<= \(maxWER)",
                actual: "\(telemetry.wer ?? 1.0)"
            ),
            HarnessAssertionResult(
                name: "cer_within_budget",
                passed: (telemetry.cer ?? 1.0) <= maxCER,
                expected: "<= \(maxCER)",
                actual: "\(telemetry.cer ?? 1.0)"
            ),
            HarnessAssertionResult(
                name: "rtf_within_budget",
                passed: telemetry.realTimeFactor <= maxRTF,
                expected: "<= \(maxRTF)",
                actual: "\(telemetry.realTimeFactor)"
            ),
            HarnessAssertionResult(
                name: "token_timings_valid_and_aligned",
                passed: telemetry.timingValid && telemetry.timingAligned,
                expected: "valid=true, aligned=true",
                actual: "valid=\(telemetry.timingValid), aligned=\(telemetry.timingAligned)"
            ),
            HarnessAssertionResult(
                name: "vad_detected_speech",
                passed: telemetry.audioDiagnostics.speechSegmentCount >= 1,
                expected: ">= 1 VAD segment",
                actual: "\(telemetry.audioDiagnostics.speechSegmentCount)"
            ),
        ]

        for token in expectedTokensInProcessed {
            let contains = telemetry.processedText.localizedCaseInsensitiveContains(token)
            assertions.append(
                HarnessAssertionResult(
                    name: "processed_contains_\(token)",
                    passed: contains,
                    expected: "contains '\(token)'",
                    actual: telemetry.processedText
                )
            )
        }

        return HarnessCaseOutcome(
            summary: "RTF \(telemetry.realTimeFactor), WER \(telemetry.wer ?? 0), decode \(telemetry.decodeMs) ms -> \"\(telemetry.processedText)\"",
            assertions: assertions,
            metrics: [
                "audio_seconds": telemetry.audioSeconds,
                "decode_ms": telemetry.decodeMs,
                "post_process_ms": telemetry.postProcessMs,
                "rtf": telemetry.realTimeFactor,
                "wer": telemetry.wer ?? 0,
                "cer": telemetry.cer ?? 0,
                "token_count": Double(telemetry.tokenCount),
            ],
            metadata: [
                "raw": telemetry.rawTranscript,
                "processed": telemetry.processedText,
            ]
        )
    }

    private func runVocabBoostCase(context: HarnessRunContext, caseID: String) async throws -> HarnessCaseOutcome {
        let helperState: VocabularyBoostHelperDownloadState =
            ParakeetVocabularyBoostEngine.isModelDownloaded ? .ready : .absent
        let state = VocabularyBoostRuntimeState.resolve(
            enabled: true,
            liveAdapterSupportsBoosting: true,
            lowLatencyMode: false,
            selectedLanguage: "en",
            eligibleTermCount: 3,
            helperDownloadState: helperState
        )

        let phrase = "Open Resonant workspace and check Parakeet telemetry with FluidAudio."
        let wavURL = try SyntheticAudioFixtureGenerator.synthesizeSpeechWAV(
            phrase: phrase,
            slug: "vocab-boost",
            cacheDirectory: context.audioCacheDir
        )
        let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: wavURL)
        let (adapter, coldLoadMs) = try await context.adapter(for: "parakeet-tdt-0.6b-v3")

        let terms = [
            VocabularyBoostTerm(text: "Resonant", source: .manual),
            VocabularyBoostTerm(text: "FluidAudio", source: .manual),
            VocabularyBoostTerm(text: "Parakeet", source: .manual),
        ]
        let boostEngine = ParakeetVocabularyBoostEngine(
            termsProvider: { terms },
            runtimeConfigurationProvider: {
                VocabularyBoostEngineRuntimeConfiguration(enabled: true, lowLatencyMode: false)
            },
            modelDownloadedProvider: { ParakeetVocabularyBoostEngine.isModelDownloaded }
        )

        let parakeetAdapter = adapter as? FluidAudioAdapter
        parakeetAdapter?.installVocabularyBoostEngine(boostEngine)
        defer { parakeetAdapter?.installVocabularyBoostEngine(nil) }

        let decodeSw = HarnessStopwatch()
        let detailed = try await HarnessCaseRunner.measureSpan(
            bus: context.bus,
            suiteID: id,
            caseID: caseID,
            name: "parakeet_with_ctc_boost"
        ) {
            try await adapter.transcribeDetailed(audioSamples: samples, language: "en")
        }
        let decodeMs = HarnessStatsMath.round2(decodeSw.elapsedMs())
        let audioSeconds = HarnessStatsMath.round2(Double(samples.count) / Double(DictationAudioAnalyzer.sampleRate))

        let config = PostProcessingConfiguration(
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: false
        )
        let postSw = HarnessStopwatch()
        let postResult = PostProcessingPipeline.run(
            detailed.text,
            configuration: config,
            corrections: [],
            tokenTimings: detailed.tokenTimings,
            language: "en"
        )
        let postMs = HarnessStatsMath.round2(postSw.elapsedMs())

        let diag = await DictationAudioAnalyzer.diagnose(audioSamples: samples)
        let vadSegs = try? await DictationAudioAnalyzer.analyze(audioSamples: samples)
        let timingsCheck = SyntheticAudioFixtureGenerator.validateTimings(
            detailed.tokenTimings,
            transcriptText: detailed.text,
            audioSeconds: audioSeconds
        )
        let boostAudit = detailed.boostAudit
        let appliedCount = boostAudit?.decisions.filter { $0.outcome == .applied }.count ?? 0
        let telemetry = Self.buildTelemetry(
            sampleID: "vocab_boost_engine",
            caseID: caseID,
            modelID: adapter.id,
            fixtureKind: "vocab_boost",
            expectedPhrase: phrase,
            rawTranscript: detailed.text,
            processedText: postResult.text,
            samples: samples,
            coldLoadMs: coldLoadMs,
            decodeMs: decodeMs,
            postProcessMs: postMs,
            tokenCount: detailed.tokenTimings.count,
            timingValid: timingsCheck.valid,
            timingAligned: timingsCheck.aligned,
            boostApplied: boostAudit != nil,
            boostReplacementCount: appliedCount,
            qualityLintIssues: [],
            diagnostics: diag,
            segments: vadSegs?.speechSegments ?? [],
            stageChanges: postResult.trace.stageChanges,
            passed: !detailed.text.isEmpty,
            notes: "Boost audit decisions=\(boostAudit?.decisions.count ?? 0), applicability=\(state.applicability)"
        )
        context.bus.recordVoiceSample(telemetry)

        let assertions = [
            HarnessAssertionResult(
                name: "vocab_boost_runtime_eligible",
                passed: state.applicability == .eligible && state.helper == .ready,
                expected: "eligible + ready",
                actual: "\(state.applicability) + \(state.helper)"
            ),
            HarnessAssertionResult(
                name: "boosted_decode_non_empty",
                passed: !detailed.text.isEmpty,
                expected: "non-empty",
                actual: detailed.text
            ),
        ]

        return HarnessCaseOutcome(
            summary: "Vocab boost applicability=\(state.applicability), helper=\(state.helper), decisions=\(boostAudit?.decisions.count ?? 0), decode=\(decodeMs) ms",
            assertions: assertions,
            metrics: [
                "decode_ms": decodeMs,
                "rtf": telemetry.realTimeFactor,
                "decisions": Double(boostAudit?.decisions.count ?? 0),
                "applied": Double(appliedCount),
            ],
            metadata: ["processed": postResult.text]
        )
    }

    private func runAcousticNegativeGates(context: HarnessRunContext, caseID: String) async throws -> HarnessCaseOutcome {
        let sandbox = try HarnessSandbox(name: "acoustic-gates")
        defer { sandbox.cleanup() }

        let silenceURL = sandbox.fileURL("silence_1s.wav")
        let shortURL = sandbox.fileURL("ultra_short_50ms.wav")
        let clippedURL = sandbox.fileURL("clipped_tone.wav")
        let noisyURL = sandbox.fileURL("noisy_floor.wav")

        try SyntheticAudioFixtureGenerator.writeSilenceWAV(durationSeconds: 1.0, to: silenceURL)
        try SyntheticAudioFixtureGenerator.writeSilenceWAV(durationSeconds: 0.05, to: shortURL)
        try SyntheticAudioFixtureGenerator.writeClippedToneWAV(durationSeconds: 0.8, to: clippedURL)
        try SyntheticAudioFixtureGenerator.writeNoisyFloorWAV(durationSeconds: 1.0, to: noisyURL)

        let silenceDiag = await DictationAudioAnalyzer.diagnose(audioURL: silenceURL)
        let shortDiag = await DictationAudioAnalyzer.diagnose(audioURL: shortURL)
        let clippedDiag = await DictationAudioAnalyzer.diagnose(audioURL: clippedURL)
        let noisyDiag = await DictationAudioAnalyzer.diagnose(audioURL: noisyURL)

        let isSilentMic = DictationSilentMicrophonePolicy.isSilentMicrophone(
            error: DictationError.emptyTranscription,
            wallClockDurationMs: 1_000,
            silenceDiagnostics: silenceDiag,
            captureIsIntact: true
        )
        let isShortTap = DictationCaptureFailurePolicy.isShortTapWithoutSpeech(
            error: DictationError.emptyTranscription,
            wallClockDurationMs: 120,
            silenceDiagnostics: shortDiag
        )
        let isClipping = clippedDiag?.indicatesClipping ?? false
        let noisyFloorElevated = (noisyDiag?.noiseFloorDb ?? -120) > DictationAudioAnalyzer.Diagnostics.elevatedNoiseFloorDb

        let assertions = [
            HarnessAssertionResult(
                name: "silence_classified_as_silent_mic",
                passed: isSilentMic && (silenceDiag?.speechSegmentCount == 0),
                expected: "isSilentMic=true, segments=0",
                actual: "isSilentMic=\(isSilentMic), segments=\(silenceDiag?.speechSegmentCount ?? -1)"
            ),
            HarnessAssertionResult(
                name: "ultra_short_classified_as_short_tap",
                passed: isShortTap,
                expected: "true",
                actual: "\(isShortTap)"
            ),
            HarnessAssertionResult(
                name: "clipped_tone_detected",
                passed: isClipping && (clippedDiag?.clipRatio ?? 0) > 0.01,
                expected: "indicatesClipping=true",
                actual: "indicatesClipping=\(isClipping), clipRatio=\(clippedDiag?.clipRatio ?? 0)"
            ),
            HarnessAssertionResult(
                name: "noisy_floor_measured_above_threshold",
                passed: noisyFloorElevated,
                expected: "> \(DictationAudioAnalyzer.Diagnostics.elevatedNoiseFloorDb) dB",
                actual: "\(noisyDiag?.noiseFloorDb ?? -120) dB"
            ),
        ]

        return HarnessCaseOutcome(
            summary: "Verified 4 negative acoustic gates: silence, short tap, clipping (ratio=\(HarnessStatsMath.round2(Double(clippedDiag?.clipRatio ?? 0)))), noise floor (\(HarnessStatsMath.round2(Double(noisyDiag?.noiseFloorDb ?? -120))) dB)",
            assertions: assertions,
            metrics: [
                "silence_peak_db": Double(silenceDiag?.peakDb ?? -120),
                "clipped_ratio": Double(clippedDiag?.clipRatio ?? 0),
                "noisy_floor_db": Double(noisyDiag?.noiseFloorDb ?? -120),
            ]
        )
    }

    private func runNemotronCheck(context: HarnessRunContext, caseID: String) async throws -> HarnessCaseOutcome {
        let phrase = "Testing local Nemotron streaming model verification."
        let wavURL = try SyntheticAudioFixtureGenerator.synthesizeSpeechWAV(
            phrase: phrase,
            slug: "nemotron-check",
            cacheDirectory: context.audioCacheDir
        )
        let telemetry = try await Self.executeVoiceProbeTelemetry(
            context: context,
            suiteID: id,
            caseID: caseID,
            modelID: "nemotron-streaming-en-1120",
            fixtureKind: "nemotron_streaming",
            expectedPhrase: phrase,
            wavURL: wavURL,
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: true,
                removeFalseStartsEnabled: true,
                itnEnabled: true,
                autoPunctuationEnabled: true,
                bulletPointsEnabled: false
            ),
            vocabTerms: []
        )
        context.bus.recordVoiceSample(telemetry)

        return HarnessCaseOutcome(
            summary: "Nemotron decode RTF \(telemetry.realTimeFactor), WER \(telemetry.wer ?? 0): \"\(telemetry.processedText)\"",
            assertions: [
                HarnessAssertionResult(
                    name: "nemotron_transcript_non_empty",
                    passed: !telemetry.rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    expected: "non-empty",
                    actual: telemetry.rawTranscript
                )
            ],
            metrics: [
                "decode_ms": telemetry.decodeMs,
                "rtf": telemetry.realTimeFactor,
                "wer": telemetry.wer ?? 0,
            ]
        )
    }

    // MARK: - Shared Voice Probe Runner (used by suites AND `probe` CLI)

    static func runInteractiveProbe(
        phrase: String,
        modelID: String,
        wavPath: String?,
        vocabTerms: [String],
        removeFillers: Bool,
        itnEnabled: Bool,
        autoPunctuation: Bool
    ) async throws -> VoiceProbeResult {
        let bus = HarnessEventBus(runID: "probe-\(UUID().uuidString.prefix(8))", streamNDJSON: false)
        let context = HarnessRunContext(bus: bus)
        let totalSw = HarnessStopwatch()

        let audioSource: String
        let wavURL: URL
        if let wavPath, !wavPath.isEmpty {
            wavURL = URL(fileURLWithPath: wavPath)
            audioSource = "wav_file"
        } else {
            wavURL = try SyntheticAudioFixtureGenerator.synthesizeSpeechWAV(
                phrase: phrase,
                slug: "probe",
                cacheDirectory: context.audioCacheDir
            )
            audioSource = "macos_tts_16khz"
        }

        let config = PostProcessingConfiguration(
            removeFillersEnabled: removeFillers,
            removeFalseStartsEnabled: removeFillers,
            itnEnabled: itnEnabled,
            autoPunctuationEnabled: autoPunctuation,
            bulletPointsEnabled: true
        )
        let sample = try await executeVoiceProbeTelemetry(
            context: context,
            suiteID: "voice_lab",
            caseID: "voice_lab.probe",
            modelID: modelID,
            fixtureKind: audioSource,
            expectedPhrase: phrase,
            wavURL: wavURL,
            configuration: config,
            vocabTerms: vocabTerms
        )

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return VoiceProbeResult(
            probeID: bus.runID,
            timestamp: iso.string(from: Date()),
            modelID: modelID,
            inputPhrase: phrase,
            audioSource: audioSource,
            rawTranscript: sample.rawTranscript,
            processedText: sample.processedText,
            coldLoadMs: sample.coldLoadMs,
            decodeMs: sample.decodeMs,
            postProcessMs: sample.postProcessMs,
            totalMs: HarnessStatsMath.round2(totalSw.elapsedMs()),
            audioSeconds: sample.audioSeconds,
            realTimeFactor: sample.realTimeFactor,
            wer: sample.wer,
            cer: sample.cer,
            tokenCount: sample.tokenCount,
            timingValid: sample.timingValid,
            timingAligned: sample.timingAligned,
            boostApplied: sample.boostApplied,
            boostTermsRequested: vocabTerms,
            qualityLintIssues: sample.qualityLintIssues,
            audioDiagnostics: sample.audioDiagnostics,
            vadSegments: sample.vadSegments,
            waveformPeaks: sample.waveformPeaks,
            stageDiffs: sample.stageDiffs,
            installedModels: context.inventoryModels()
        )
    }

    static func executeVoiceProbeTelemetry(
        context: HarnessRunContext,
        suiteID: String,
        caseID: String,
        modelID: String,
        fixtureKind: String,
        expectedPhrase: String,
        alternateReferences: [String] = [],
        wavURL: URL,
        configuration: PostProcessingConfiguration,
        vocabTerms: [String]
    ) async throws -> VoiceModelSampleTelemetry {
        let samples = try DictationAudioAnalyzer.loadMono16kSamples(from: wavURL)
        let audioSeconds = HarnessStatsMath.round2(Double(samples.count) / Double(DictationAudioAnalyzer.sampleRate))

        let (adapter, coldLoadMs) = try await HarnessCaseRunner.measureSpan(
            bus: context.bus,
            suiteID: suiteID,
            caseID: caseID,
            name: "load_model_\(modelID)"
        ) {
            try await context.adapter(for: modelID)
        }

        let parakeetAdapter = adapter as? FluidAudioAdapter
        if !vocabTerms.isEmpty, let parakeetAdapter {
            let terms = vocabTerms.map { VocabularyBoostTerm(text: $0, source: .manual) }
            let engine = ParakeetVocabularyBoostEngine(
                termsProvider: { terms },
                runtimeConfigurationProvider: {
                    VocabularyBoostEngineRuntimeConfiguration(enabled: true, lowLatencyMode: false)
                },
                modelDownloadedProvider: { ParakeetVocabularyBoostEngine.isModelDownloaded }
            )
            parakeetAdapter.installVocabularyBoostEngine(engine)
        }
        defer {
            if !vocabTerms.isEmpty {
                parakeetAdapter?.installVocabularyBoostEngine(nil)
            }
        }

        let decodeSw = HarnessStopwatch()
        let detailed = try await HarnessCaseRunner.measureSpan(
            bus: context.bus,
            suiteID: suiteID,
            caseID: caseID,
            name: "transcribe_\(modelID)"
        ) {
            try await adapter.transcribeDetailed(audioSamples: samples, language: "en")
        }
        let decodeMs = HarnessStatsMath.round2(decodeSw.elapsedMs())

        let postSw = HarnessStopwatch()
        let postResult = await HarnessCaseRunner.measureSpan(
            bus: context.bus,
            suiteID: suiteID,
            caseID: caseID,
            name: "post_process"
        ) {
            PostProcessingPipeline.run(
                detailed.text,
                configuration: configuration,
                corrections: [],
                tokenTimings: detailed.tokenTimings,
                language: "en"
            )
        }
        let postMs = HarnessStatsMath.round2(postSw.elapsedMs())

        let analysis = try? await DictationAudioAnalyzer.analyze(audioSamples: samples)
        let diag = await DictationAudioAnalyzer.diagnose(audioSamples: samples)
        let timingsCheck = SyntheticAudioFixtureGenerator.validateTimings(
            detailed.tokenTimings,
            transcriptText: detailed.text,
            audioSeconds: audioSeconds
        )
        let appliedCount = detailed.boostAudit?.decisions.filter { $0.outcome == .applied }.count ?? 0

        return buildTelemetry(
            sampleID: caseID,
            caseID: caseID,
            modelID: adapter.id,
            fixtureKind: fixtureKind,
            expectedPhrase: expectedPhrase,
            alternateReferences: alternateReferences,
            rawTranscript: detailed.text,
            processedText: postResult.text,
            samples: samples,
            coldLoadMs: coldLoadMs,
            decodeMs: decodeMs,
            postProcessMs: postMs,
            tokenCount: detailed.tokenTimings.count,
            timingValid: timingsCheck.valid,
            timingAligned: timingsCheck.aligned,
            boostApplied: detailed.boostAudit != nil,
            boostReplacementCount: appliedCount,
            qualityLintIssues: [],
            diagnostics: diag,
            segments: analysis?.speechSegments ?? [],
            stageChanges: postResult.trace.stageChanges,
            passed: !detailed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            notes: nil
        )
    }

    static func buildTelemetry(
        sampleID: String,
        caseID: String,
        modelID: String,
        fixtureKind: String,
        expectedPhrase: String,
        alternateReferences: [String] = [],
        rawTranscript: String,
        processedText: String,
        samples: [Float],
        coldLoadMs: Double?,
        decodeMs: Double,
        postProcessMs: Double,
        tokenCount: Int,
        timingValid: Bool,
        timingAligned: Bool,
        boostApplied: Bool,
        boostReplacementCount: Int,
        qualityLintIssues: [String],
        diagnostics: DictationAudioAnalyzer.Diagnostics?,
        segments: [DictationAudioAnalyzer.SpeechSegment],
        stageChanges: [PostProcessingTrace.StageChange],
        passed: Bool,
        notes: String?
    ) -> VoiceModelSampleTelemetry {
        let audioSeconds = max(0.001, Double(samples.count) / Double(DictationAudioAnalyzer.sampleRate))
        let rtf = HarnessStatsMath.round4((decodeMs / 1_000.0) / audioSeconds)
        let scored = SyntheticAudioFixtureGenerator.bestWERAndCER(
            references: [expectedPhrase] + alternateReferences,
            hypothesis: rawTranscript
        )
        let wer = scored?.wer
        let cer = scored?.cer

        let audioDiag = VoiceAudioDiagnostics(
            durationSeconds: HarnessStatsMath.round2(audioSeconds),
            sampleRate: DictationAudioAnalyzer.sampleRate,
            sampleCount: samples.count,
            peakRMSDb: Double(diagnostics?.peakDb ?? -120),
            truePeak: HarnessStatsMath.round4(Double(diagnostics?.truePeak ?? 0)),
            clipRatio: HarnessStatsMath.round4(Double(diagnostics?.clipRatio ?? 0)),
            meanRMSDb: Double(diagnostics?.meanDb ?? -120),
            noiseFloorDb: Double(diagnostics?.noiseFloorDb ?? -120),
            thresholdRMSDb: Double(diagnostics?.thresholdDb ?? -120),
            speechSegmentCount: diagnostics?.speechSegmentCount ?? segments.count,
            voicedDurationSeconds: HarnessStatsMath.round2(diagnostics?.voicedDurationSeconds ?? 0),
            segmenterSource: diagnostics?.segmenterSource.rawValue ?? "unknown",
            guidanceIssue: (diagnostics?.indicatesClipping == true) ? "clipping" : nil
        )

        let vadSegs = segments.map {
            VoiceVADSegment(
                startSeconds: HarnessStatsMath.round2($0.startTime),
                endSeconds: HarnessStatsMath.round2($0.endTime),
                durationSeconds: HarnessStatsMath.round2($0.durationSeconds)
            )
        }

        let stageDiffs = stageChanges.map {
            PostProcessingStageDiff(
                stage: $0.stage,
                changed: $0.changed,
                beforeLengthBucket: $0.beforeLengthBucket,
                afterLengthBucket: $0.afterLengthBucket
            )
        }

        return VoiceModelSampleTelemetry(
            sampleID: sampleID,
            caseID: caseID,
            modelID: modelID,
            fixtureKind: fixtureKind,
            expectedText: expectedPhrase,
            rawTranscript: rawTranscript,
            processedText: processedText,
            audioSeconds: HarnessStatsMath.round2(audioSeconds),
            coldLoadMs: coldLoadMs,
            decodeMs: decodeMs,
            postProcessMs: postProcessMs,
            realTimeFactor: rtf,
            wer: wer,
            cer: cer,
            tokenCount: tokenCount,
            timingValid: timingValid,
            timingAligned: timingAligned,
            boostApplied: boostApplied,
            boostReplacementCount: boostReplacementCount,
            qualityLintIssues: qualityLintIssues,
            audioDiagnostics: audioDiag,
            vadSegments: vadSegs,
            waveformPeaks: SyntheticAudioFixtureGenerator.waveformPeaks(samples: samples),
            stageDiffs: stageDiffs,
            passed: passed,
            notes: notes
        )
    }
}
