import XCTest
@testable import Resonant

final class OnboardingPracticePolicyTests: XCTestCase {

    // MARK: - Gating

    func testContinueRequiresAResolvedPractice() {
        XCTAssertFalse(OnboardingPracticeGate.canContinue(outcome: nil))
        XCTAssertTrue(OnboardingPracticeGate.canContinue(outcome: .transcribed))
        XCTAssertTrue(OnboardingPracticeGate.canContinue(outcome: .alreadyActivated))
        XCTAssertTrue(OnboardingPracticeGate.canContinue(outcome: .skipped))
    }

    func testSkipIsHiddenWhileNothingSuggestsTheUserIsStuck() {
        XCTAssertNil(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: false,
                failedAttempts: 0,
                skipDelayElapsed: false
            )
        )
    }

    func testOneFailedAttemptDoesNotOfferSkip() {
        // A first too-short tap is common; the retry hint handles it.
        XCTAssertNil(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: false,
                failedAttempts: OnboardingPracticeGate.failedAttemptsBeforeSkip - 1,
                skipDelayElapsed: false
            )
        )
    }

    func testRepeatedFailedAttemptsOfferSkip() {
        XCTAssertEqual(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: false,
                failedAttempts: OnboardingPracticeGate.failedAttemptsBeforeSkip,
                skipDelayElapsed: false
            ),
            .attemptFailed
        )
    }

    func testModelDownloadFailureOffersSkipImmediately() {
        XCTAssertEqual(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: true,
                failedAttempts: 0,
                skipDelayElapsed: false
            ),
            .modelError
        )
    }

    func testSkipAppearsAfterTheDelayEvenWithoutAnObservedFailure() {
        XCTAssertEqual(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: false,
                failedAttempts: 0,
                skipDelayElapsed: true
            ),
            .timeout
        )
    }

    func testMostSpecificSkipReasonWins() {
        XCTAssertEqual(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: true,
                failedAttempts: 5,
                skipDelayElapsed: true
            ),
            .modelError
        )
        XCTAssertEqual(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: false,
                failedAttempts: 5,
                skipDelayElapsed: true
            ),
            .attemptFailed
        )
    }

    func testSkipIsNeverOfferedOnceThePracticeIsResolved() {
        for outcome in [OnboardingPracticeOutcome.transcribed, .alreadyActivated, .skipped] {
            XCTAssertNil(
                OnboardingPracticeGate.skipReason(
                    outcome: outcome,
                    modelDownloadFailed: true,
                    failedAttempts: 5,
                    skipDelayElapsed: true
                )
            )
        }
    }

    func testSkipDelayIsLongEnoughToAttemptAPractice() {
        XCTAssertGreaterThanOrEqual(OnboardingPracticeGate.skipDelay, .seconds(20))
    }

    // MARK: - Attempt tracking

    func testAttemptThatEndsWithoutTranscriptCountsAsFailed() {
        var tracker = OnboardingPracticeAttemptTracker()
        tracker.observe(isCapturing: true, hasTranscript: false)
        XCTAssertEqual(tracker.failedAttempts, 0)
        tracker.observe(isCapturing: false, hasTranscript: false)
        XCTAssertEqual(tracker.failedAttempts, 1)
    }

    func testAttemptThatEndsWithTranscriptIsNotAFailure() {
        var tracker = OnboardingPracticeAttemptTracker()
        tracker.observe(isCapturing: true, hasTranscript: false)
        tracker.observe(isCapturing: false, hasTranscript: true)
        XCTAssertEqual(tracker.failedAttempts, 0)
    }

    func testIdleObservationsNeverCountAsFailures() {
        var tracker = OnboardingPracticeAttemptTracker()
        tracker.observe(isCapturing: false, hasTranscript: false)
        tracker.observe(isCapturing: false, hasTranscript: false)
        XCTAssertEqual(tracker.failedAttempts, 0)
    }

    func testEachFailedAttemptIsCountedOnce() {
        var tracker = OnboardingPracticeAttemptTracker()
        for _ in 0..<2 {
            tracker.observe(isCapturing: true, hasTranscript: false)
            tracker.observe(isCapturing: true, hasTranscript: false)
            tracker.observe(isCapturing: false, hasTranscript: false)
            tracker.observe(isCapturing: false, hasTranscript: false)
        }
        XCTAssertEqual(tracker.failedAttempts, 2)
    }

    func testMicrophoneStartFailureCountsAsAFailedAttempt() {
        // The recording never started, so no capture was observed.
        var tracker = OnboardingPracticeAttemptTracker()
        tracker.recordStartFailure()
        XCTAssertEqual(tracker.failedAttempts, 1)
        XCTAssertTrue(tracker.lastFailureWasMicrophoneStart)

        tracker.recordStartFailure()
        XCTAssertEqual(
            OnboardingPracticeGate.skipReason(
                outcome: nil,
                modelDownloadFailed: false,
                failedAttempts: tracker.failedAttempts,
                skipDelayElapsed: false
            ),
            .attemptFailed
        )

        tracker.observe(isCapturing: true, hasTranscript: false)
        tracker.observe(isCapturing: false, hasTranscript: false)
        XCTAssertEqual(tracker.failedAttempts, 3)
        XCTAssertFalse(tracker.lastFailureWasMicrophoneStart)
    }

    func testMicrophonePickerIsOfferedWhilePracticeIsUnresolved() {
        XCTAssertTrue(OnboardingPracticeGate.showsMicrophonePicker(outcome: nil))
        XCTAssertFalse(OnboardingPracticeGate.showsMicrophonePicker(outcome: .transcribed))
        XCTAssertFalse(OnboardingPracticeGate.showsMicrophonePicker(outcome: .skipped))
    }

    // MARK: - Analytics

    func testOutcomeValuesStayStableForExistingDashboards() {
        XCTAssertEqual(OnboardingPracticeOutcome.transcribed.rawValue, "transcribed")
        XCTAssertEqual(OnboardingPracticeOutcome.alreadyActivated.rawValue, "already_activated")
        XCTAssertEqual(OnboardingPracticeOutcome.skipped.rawValue, "skipped")
        XCTAssertEqual(OnboardingAnalytics.Event.practiceResolved.rawValue, "onboarding_practice_resolved")
    }

    func testSkippedResolutionCarriesTheFallbackReason() {
        let properties = OnboardingPracticeGate.resolutionProperties(
            outcome: .skipped,
            skipReason: .attemptFailed,
            failedAttempts: 2
        )
        XCTAssertEqual(properties["outcome"] as? String, "skipped")
        XCTAssertEqual(properties["skip_reason"] as? String, "attempt_failed")
        XCTAssertEqual(properties["failed_attempts"] as? Int, 2)
    }

    func testTranscribedResolutionHasNoSkipReason() {
        let properties = OnboardingPracticeGate.resolutionProperties(
            outcome: .transcribed,
            skipReason: .timeout,
            failedAttempts: 1
        )
        XCTAssertEqual(properties["outcome"] as? String, "transcribed")
        XCTAssertNil(properties["skip_reason"])
        XCTAssertEqual(properties["failed_attempts"] as? Int, 1)
    }

    func testNewPracticePropertiesSurviveTheOnboardingSanitizer() {
        let sanitized = AnalyticsEventSanitizer.sanitizedProperties(
            OnboardingPracticeGate.resolutionProperties(
                outcome: .skipped,
                skipReason: .modelError,
                failedAttempts: 0
            ),
            eventName: OnboardingAnalytics.Event.practiceResolved.rawValue
        )
        XCTAssertEqual(sanitized["outcome"] as? String, "skipped")
        XCTAssertEqual(sanitized["skip_reason"] as? String, "model_error")
        XCTAssertEqual(sanitized["failed_attempts"] as? Int, 0)
    }
}
