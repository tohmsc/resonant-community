import AVFoundation
import FluidAudio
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
}
