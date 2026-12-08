import AVFoundation
import Foundation
import XCTest
@testable import Resonant

@MainActor
final class SentryInboxFixesTests: XCTestCase {

    private final class RecoveryStubTranscriber: Transcriber, @unchecked Sendable {
        let id = "stub-transcriber"
        let displayName = "Stub Transcriber"
        let description = "Stub"
        var isLoaded: Bool
        var isDownloaded: Bool
        let requiresDownload = true
        let downloadSizeBytes: Int64 = 0
        let modelURL: URL? = nil
        let supportedLanguageCodes: Set<String> = ["en"]
        let supportsAutoLanguageDetection = true
        var transcribeError: Error?
        private(set) var transcribeCallCount = 0

        init(isDownloaded: Bool, isLoaded: Bool, transcribeError: Error? = nil) {
            self.isDownloaded = isDownloaded
            self.isLoaded = isLoaded
            self.transcribeError = transcribeError
        }

        func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {}
        func load() async throws { isLoaded = true }
        func unload() { isLoaded = false }
        func purgeDownloadedModel() { isDownloaded = false; isLoaded = false }

        func transcribe(audioURL: URL, language: String?) async throws -> String {
            transcribeCallCount += 1
            if let transcribeError {
                throw transcribeError
            }
            return "recovered words"
        }

        func transcribe(audioSamples: [Float], language: String?) async throws -> String {
            transcribeCallCount += 1
            if let transcribeError {
                throw transcribeError
            }
            return "recovered words"
        }
    }

    private func writeWAV(to url: URL, samples: [Float]) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        guard !samples.isEmpty else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channelData = buffer.floatChannelData?[0] {
            for (idx, sample) in samples.enumerated() {
                channelData[idx] = sample
            }
        }
        try file.write(from: buffer)
    }

    private func makeIsolatedAppState(
        root: URL,
        transcriber: RecoveryStubTranscriber
    ) async -> (AppState, DataStore, RecoveryStore) {
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: root)
        let registry = ModelRegistry(adapters: [transcriber])
        registry.select(id: transcriber.id, persistSelection: false)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: recoveryStore
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        return (appState, dataStore, recoveryStore)
    }

    func testRecoverySkipsTranscribeWhenModelIsNotDownloaded() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recovery-not-downloaded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stub = RecoveryStubTranscriber(isDownloaded: false, isLoaded: false)
        let (appState, _, recoveryStore) = await makeIsolatedAppState(root: root, transcriber: stub)

        let audioURL = root.appendingPathComponent("capture.wav")
        try writeWAV(to: audioURL, samples: [Float](repeating: 0.1, count: 16_000))
        let marker = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(),
            audioPath: audioURL.path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        let saved = await recoveryStore.saveActiveCapture(marker)
        XCTAssertTrue(saved)
        await appState.reserveInterruptedCaptureForTesting()

        let stillPending = await appState.recoverInterruptedCaptureForTesting()
        XCTAssertTrue(stillPending)
        XCTAssertEqual(stub.transcribeCallCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        let loaded = await recoveryStore.loadActiveCapture()
        XCTAssertEqual(loaded?.id, marker.id)
    }

    private func runEmptyAudioRecovery(prefix: String, samples: [Float]) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stub = RecoveryStubTranscriber(
            isDownloaded: true,
            isLoaded: true,
            transcribeError: TranscriberError.transcriptionFailed("Audio too short")
        )
        let (appState, _, recoveryStore) = await makeIsolatedAppState(root: root, transcriber: stub)

        let audioURL = root.appendingPathComponent("empty.wav")
        try writeWAV(to: audioURL, samples: samples)
        let marker = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(),
            audioPath: audioURL.path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        let saved = await recoveryStore.saveActiveCapture(marker)
        XCTAssertTrue(saved)
        await appState.reserveInterruptedCaptureForTesting()

        _ = await appState.recoverInterruptedCaptureForTesting()
        XCTAssertEqual(stub.transcribeCallCount, 1)
        let markerAfter = await recoveryStore.loadActiveCaptureResult()
        XCTAssertEqual(markerAfter, .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testRecoveryClearsTrulyEmptyAudioThatThrowsAudioTooShort() async throws {
        try await runEmptyAudioRecovery(
            prefix: "recovery-empty-audio",
            samples: [Float](repeating: 0, count: 800)
        )
    }

    func testRecoveryClearsZeroFrameAudioThatThrowsAudioTooShort() async throws {
        try await runEmptyAudioRecovery(
            prefix: "recovery-zero-frame-audio",
            samples: []
        )
    }

    func testRecoveryPreservesNonEmptyAudioEvenIfDecoderThrowsAudioTooShort() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recovery-preserve-usable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stub = RecoveryStubTranscriber(
            isDownloaded: true,
            isLoaded: true,
            transcribeError: TranscriberError.transcriptionFailed("Audio too short")
        )
        let (appState, _, recoveryStore) = await makeIsolatedAppState(root: root, transcriber: stub)

        let audioURL = root.appendingPathComponent("usable.wav")
        try writeWAV(to: audioURL, samples: [Float](repeating: 0.25, count: 16_000))
        let marker = ActiveCaptureRecovery(
            id: UUID(),
            kind: .dictation,
            startedAt: Date(),
            audioPath: audioURL.path,
            targetAppName: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil
        )
        let saved = await recoveryStore.saveActiveCapture(marker)
        XCTAssertTrue(saved)
        await appState.reserveInterruptedCaptureForTesting()

        let stillPending = await appState.recoverInterruptedCaptureForTesting()
        XCTAssertTrue(stillPending)
        XCTAssertEqual(stub.transcribeCallCount, 1)
        let loaded = await recoveryStore.loadActiveCapture()
        XCTAssertEqual(loaded?.id, marker.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }
}
