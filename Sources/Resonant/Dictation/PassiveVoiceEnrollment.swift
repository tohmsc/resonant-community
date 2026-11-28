@preconcurrency import AVFoundation
import Defaults
import Foundation
import os

/// Passively builds the local user voice profile from dictation recordings.
/// When a dictation finishes and the captured audio is long enough, the file
/// is copied into `MeetingVoiceProfileStore`. The next meeting recording then
/// auto-enrolls the user's voice into the diarizer (handled by
/// `MeetingTranscriptionEngine`).
///
/// Runs at most once per device: once an enrollment file exists it is left
/// alone unless the user explicitly clears it.
@MainActor
enum PassiveVoiceEnrollment {
    private static let log = Logger.resonant("PassiveVoiceEnrollment")
    private static let store = MeetingVoiceProfileStore()
    private static var activeIngestion: (id: UUID, task: Task<Void, Never>)?

    /// Minimum dictation length we'll accept as a voice sample. 12 s matches
    /// `MeetingVoiceProfileStore.recommendedEnrollmentDuration` so the diarizer
    /// gets a useful enrollment rather than the bare 4 s minimum.
    private static let minimumDuration: TimeInterval = MeetingVoiceProfileStore.recommendedEnrollmentDuration

    static func handleDictationFinished(recordingURL: URL?, audioRetentionAllowed: Bool) {
        guard Defaults[.passiveVoiceEnrollmentEnabled] else { return }
        guard audioRetentionAllowed else { return }
        guard let recordingURL else { return }
        guard !store.hasEnrollment else { return }
        guard activeIngestion == nil else { return }
        guard FileManager.default.fileExists(atPath: recordingURL.path) else { return }

        // Snapshot the file before scheduling async work — the original is
        // cleaned up shortly after handleResult returns.
        let snapshotURL: URL
        do {
            snapshotURL = try snapshotRecording(at: recordingURL)
        } catch {
            log.debug("Snapshot failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        let ingestionID = UUID()
        let task = Task.detached(priority: .utility) {
            await ingest(snapshotURL: snapshotURL)
        }
        activeIngestion = (ingestionID, task)
        Task { @MainActor in
            await task.value
            if activeIngestion?.id == ingestionID {
                activeIngestion = nil
            }
        }
    }

    static func cancelAndWait() async {
        guard let activeIngestion else { return }
        activeIngestion.task.cancel()
        await activeIngestion.task.value
        if self.activeIngestion?.id == activeIngestion.id {
            self.activeIngestion = nil
        }
    }

    private static func snapshotRecording(at url: URL) throws -> URL {
        let ext = url.pathExtension.isEmpty ? "caf" : url.pathExtension.lowercased()
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-enroll-\(UUID().uuidString).\(ext)")
        try FileManager.default.copyItem(at: url, to: tempURL)
        return tempURL
    }

    private static func ingest(snapshotURL: URL) async {
        defer { try? FileManager.default.removeItem(at: snapshotURL) }

        guard !Task.isCancelled else { return }
        guard !store.hasEnrollment else { return }

        let asset = AVURLAsset(url: snapshotURL)
        let duration: TimeInterval
        do {
            duration = try await asset.load(.duration).seconds
        } catch {
            log.debug("Asset duration load failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard !Task.isCancelled else { return }
        guard duration >= minimumDuration else { return }

        do {
            try Task.checkCancellation()
            if try store.saveEnrollmentIfAbsent(from: snapshotURL) != nil {
                log.info("Passively enrolled local voice profile (duration=\(duration, privacy: .public)s)")
            }
        } catch is CancellationError {
            return
        } catch {
            log.warning("Passive voice enrollment save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
