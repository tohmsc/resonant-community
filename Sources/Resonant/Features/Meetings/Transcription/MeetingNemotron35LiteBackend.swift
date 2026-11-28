import FluidAudio
import Foundation
import os

/// Ultra-fast English meeting transcription backend backed by NVIDIA Nemotron 3.5
/// Transcribe Lite (ASR encoder + CTC timestamp head on GPU/ANE).
/// Shares one loaded `NemotronTranscribeLiteManager` across mic + system channels
/// via `MeetingSharedModelStore`.
@available(macOS 15, *)
final class MeetingNemotron35LiteBackend: MeetingTranscriptionBackend, @unchecked Sendable {

    let displayName = "Nemotron 3.5 Transcribe Lite"

    private static let log = Logger.resonant("MeetingNemotron35LiteBackend")

    private var manager: NemotronTranscribeLiteManager?
    private var holding = false

    func prepare(onStatus: @Sendable (String) -> Void) async throws {
        onStatus("Loading Nemotron 3.5 Lite model...")
        manager = try await MeetingSharedModelStore.shared.acquireNemotron35Lite()
        holding = true
    }

    func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        guard let manager else {
            throw MeetingTranscriptionBackendError.notPrepared
        }
        let prepared = try TranscriberAudioSupport.preparedSamples(samples)
        let result = try await manager.transcribe(audio: prepared)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func tearDown() async {
        guard holding else { return }
        holding = false
        manager = nil
        await MeetingSharedModelStore.shared.releaseNemotron35Lite()
    }
}
