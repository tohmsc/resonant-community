import Foundation
import os

/// Best-effort preview of the latest speech. One bounded PCM window and one
/// awaited inference at a time, using the recorder's microphone and the batch
/// model's weights. Final transcription always reads the complete audio file.
@MainActor
final class DictationLivePreviewController {
    typealias Decode = @Sendable ([Float]) async throws -> [TranscriptTokenTiming]
    var onPreviewText: ((String) -> Void)?

    private let log = Logger.resonant("DictationLivePreview")
    private var task: Task<Void, Never>?
    private var buffer: DictationPreviewBuffer?
    private var generation: UInt64 = 0
    private let interval: Duration
    private let initialInterval: Duration
    private let minimumSamples: Int
    private let shouldRun: @MainActor () -> Bool

    // Short first feedback, then a bounded rolling window. A measured duty
    // cycle keeps cosmetic batch preview from occupying the decoder under load;
    // native streaming models reuse their work through DictationManager.
    init(
        interval: Duration = .seconds(2),
        initialInterval: Duration = .seconds(1),
        minimumSamples: Int = 16_000,
        shouldRun: @escaping @MainActor () -> Bool = { SystemLoadMonitor.shared.level.allowsLiveTranscriptPreview }
    ) {
        self.interval = interval
        self.initialInterval = initialInterval
        self.minimumSamples = minimumSamples
        self.shouldRun = shouldRun
    }

    static func isEligible(settings: SettingsManager, modelRegistry: ModelRegistry) -> Bool {
        guard settings.liveTranscriptPreviewEnabled
            || (settings.liveFieldStreamingEnabled && settings.autoPasteEnabled),
            let adapter = modelRegistry.active as? any LivePreviewCapableTranscriber
        else { return false }
        return adapter.isLoaded && adapter.supportsLivePreview
    }

    func begin(
        buffer: DictationPreviewBuffer,
        decode: @escaping Decode,
        initialConfirmed: String = ""
    ) {
        let trimmedConfirmed = initialConfirmed.trimmingCharacters(in: .whitespacesAndNewlines)
        end(clearDisplayedText: trimmedConfirmed.isEmpty)
        generation &+= 1
        let session = generation
        let priorTask = task
        self.buffer = buffer
        buffer.activate()
        let interval = interval
        let initialInterval = initialInterval
        let minimumSamples = minimumSamples
        let shouldRun = shouldRun
        // Retain the old task until it quiesces: an uncancellable Core ML
        // prediction must not overlap a newer generation's preview decoder.
        task = Task { [weak self] in
            await priorTask?.value
            guard !Task.isCancelled else { return }
            var revision: UInt64 = 0
            var transcript = DictationPreviewTranscript(initialConfirmed: trimmedConfirmed)
            var delay = initialInterval
            defer {
                if self?.generation == session {
                    self?.buffer?.deactivate()
                    self?.buffer = nil
                    self?.task = nil
                }
            }
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: delay)
                    delay = interval
                    guard shouldRun() else { return }
                    guard let snapshot = buffer.snapshot(after: revision, minimumSamples: minimumSamples) else {
                        if revision == 0 { delay = .milliseconds(100) }
                        continue
                    }
                    revision = snapshot.revision
                    let previewSamples = Array(snapshot.samples.suffix(6 * 16_000))
                    let began = ContinuousClock.now
                    let tokens = try await decode(previewSamples)
                    // At most ~10% decoder duty cycle, with a two-second floor.
                    delay = max(interval, began.duration(to: .now) * 9)

                    guard !Task.isCancelled, let self, self.generation == session else { return }
                    let windowStart = Double(snapshot.revision - UInt64(previewSamples.count)) / 16_000
                    self.onPreviewText?(transcript.update(tokens: tokens, windowStart: windowStart))
                }
            } catch is CancellationError {
                // End, unload, or superseding capture.
            } catch {
                self?.log.info("Live preview unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func end(clearDisplayedText: Bool = true) {
        generation &+= 1
        buffer?.deactivate()
        buffer = nil
        task?.cancel()
        if clearDisplayedText {
            onPreviewText?("")
        }
        // Keep the task as a join handle, but release its closure/model when
        // it finishes. Never let an old cleanup clear a newer session.
        let retired = task
        let endedGeneration = generation
        Task { [weak self] in
            await retired?.value
            if self?.generation == endedGeneration { self?.task = nil }
        }
    }

    func unload() async {
        end()
        await task?.value
    }
}
