import XCTest
@testable import Resonant

final class NotchIssuePresentationTests: XCTestCase {
    func testNoSpeechFromNamedMicrophoneDoesNotRenderAsUnavailable() {
        let presentation = notchIssuePresentation(
            message: "No speech recognized from MacBook Pro Microphone.",
            subtype: .transcription
        )

        XCTAssertEqual(presentation.title, "No speech detected")
        XCTAssertEqual(presentation.actionLabel, "Check Mic")
    }

    func testSpeechDetectedButNoTextDoesNotRenderAsNoSpeech() {
        let presentation = notchIssuePresentation(
            message: "Speech was detected from MacBook Pro Microphone (1.2s), but no text was produced.",
            subtype: .transcription
        )

        XCTAssertEqual(presentation.title, "Transcription missed speech")
        XCTAssertEqual(presentation.actionLabel, "Settings")
    }

    func testInterruptedRecordingDoesNotRenderAsMicrophoneUnavailable() {
        let presentation = notchIssuePresentation(
            message: "Recording interrupted",
            subtype: .transcription
        )

        XCTAssertEqual(presentation.title, "Recording interrupted")
        XCTAssertEqual(presentation.detail, "Retry, or open Dictation settings if this keeps happening.")
    }

    func testStartFailureStillRendersAsMicrophoneUnavailable() {
        let presentation = notchIssuePresentation(
            message: "Could not start MacBook Pro Microphone",
            subtype: .microphone
        )

        XCTAssertEqual(presentation.title, "Microphone unavailable")
        XCTAssertEqual(presentation.actionLabel, "Check Mic")
    }

    func testRetryableTranscriptionFailureOffersRetryAction() {
        let presentation = notchIssuePresentation(
            message: "Speech was detected from MacBook Pro Microphone (1.2s), but no text was produced.",
            subtype: .transcription,
            offersRetry: true
        )

        XCTAssertEqual(presentation.actionLabel, "Retry")
        XCTAssertTrue(presentation.performsRetry)
        XCTAssertEqual(presentation.title, "Transcription missed speech")
    }

    func testRetryableModelFailureOffersRetryAction() {
        let presentation = notchIssuePresentation(
            message: "Local model not ready",
            subtype: .model,
            offersRetry: true
        )

        XCTAssertEqual(presentation.actionLabel, "Retry")
        XCTAssertTrue(presentation.performsRetry)
    }

    func testRetryIsNotOfferedForMicrophoneFailures() {
        // Mic/start failures have no surviving audio to retry — the action
        // must stay a settings/device affordance.
        let presentation = notchIssuePresentation(
            message: "Could not start MacBook Pro Microphone",
            subtype: .microphone,
            offersRetry: true
        )

        XCTAssertEqual(presentation.actionLabel, "Check Mic")
        XCTAssertFalse(presentation.performsRetry)
    }

    func testNoRetryActionWithoutSurvivingClip() {
        let presentation = notchIssuePresentation(
            message: "Speech was detected from MacBook Pro Microphone (1.2s), but no text was produced.",
            subtype: .transcription,
            offersRetry: false
        )

        XCTAssertEqual(presentation.actionLabel, "Settings")
        XCTAssertFalse(presentation.performsRetry)
    }

    func testDownloadingRecentlyChosenModelShowsWaitAndNotifyGuidance() {
        let message = DictationModelDownloadGuidance.downloadingMessage(
            modelName: "Cohere Transcribe (Beta)",
            progress: 0.42,
            recentlyChosen: true
        )
        let presentation = notchIssuePresentation(
            message: message,
            subtype: .model,
            offersRetry: true
        )

        XCTAssertEqual(presentation.icon, "arrow.down.circle.fill")
        XCTAssertEqual(presentation.title, "Cohere Transcribe is still downloading · 42%")
        XCTAssertEqual(
            presentation.detail,
            "Can't dictate until your new model finishes. Please wait — we'll notify you when it's done."
        )
        XCTAssertEqual(presentation.actionLabel, "Models")
        XCTAssertFalse(presentation.performsRetry, "Downloading model must not offer stale clip retry")
    }

    func testDownloadingModelAtZeroPercentOmitsPercentage() {
        let message = DictationModelDownloadGuidance.downloadingMessage(
            modelName: "Parakeet Ultra",
            progress: 0,
            recentlyChosen: true
        )
        let presentation = notchIssuePresentation(
            message: message,
            subtype: .model
        )

        XCTAssertEqual(presentation.title, "Parakeet Ultra is still downloading")
        XCTAssertEqual(presentation.actionLabel, "Models")
    }

    func testFailedModelDownloadKeepsModelsActionEvenWhenRetryableClipExists() {
        let presentation = notchIssuePresentation(
            message: DictationModelDownloadGuidance.preparationFailedMessage(
                modelName: "Parakeet Ultra",
                phase: .download,
                errorMessage: "Network connection lost"
            ),
            subtype: .model,
            offersRetry: true
        )

        XCTAssertEqual(presentation.title, "Model download failed")
        XCTAssertEqual(presentation.detail, "Open Speech Models to try again.")
        XCTAssertEqual(presentation.actionLabel, "Models")
        XCTAssertFalse(presentation.performsRetry, "Model download failure must not replay an unrelated failed clip")
    }

    func testFailedModelLoadShowsSetupFailureAndKeepsModelsAction() {
        let presentation = notchIssuePresentation(
            message: DictationModelDownloadGuidance.preparationFailedMessage(
                modelName: "Parakeet Ultra",
                phase: .load,
                errorMessage: "CoreML compilation timed out"
            ),
            subtype: .model,
            offersRetry: true
        )

        XCTAssertEqual(presentation.title, "Model couldn't finish setup")
        XCTAssertEqual(presentation.detail, "Open Speech Models to try again.")
        XCTAssertEqual(presentation.actionLabel, "Models")
        XCTAssertFalse(presentation.performsRetry, "Model load failure must not replay an unrelated failed clip")
    }
}
