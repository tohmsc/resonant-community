import XCTest
@testable import Resonant

final class AnalyticsEventSanitizerTests: XCTestCase {

    func testRedactsFreeformSupportText() {
        let properties = AnalyticsEventSanitizer.sanitizedProperties([
            "description": "My private bug report text",
            "prompt": "Sensitive dictated content",
            "severity": "should-fix",
        ])

        XCTAssertEqual(properties["description"] as? String, AnalyticsEventSanitizer.redactedPlaceholder)
        XCTAssertEqual(properties["prompt"] as? String, AnalyticsEventSanitizer.redactedPlaceholder)
        XCTAssertEqual(properties["severity"] as? String, "should-fix")
    }

    func testPreservesQualityMetricFieldsWhenPayloadIsCapped() {
        var input: [String: Any] = Dictionary(
            uniqueKeysWithValues: (0..<120).map { index in
                ("aaa_filler_\(index)", index)
            }
        )
        input["accepted_readback"] = true
        input["quality_evaluable"] = true
        input["readback_status"] = "accepted"
        input["zero_edit_proxy"] = true
        input["boost_applied_count"] = 2
        input["boost_vetoed_count"] = 3
        input["boost_dropped_with_veto_count"] = 1
        input["boost_guarded_veto_count"] = 2

        let properties = AnalyticsEventSanitizer.sanitizedProperties(input)

        XCTAssertLessThanOrEqual(properties.count, 80)
        XCTAssertEqual(properties["accepted_readback"] as? Bool, true)
        XCTAssertEqual(properties["quality_evaluable"] as? Bool, true)
        XCTAssertEqual(properties["readback_status"] as? String, "accepted")
        XCTAssertEqual(properties["zero_edit_proxy"] as? Bool, true)
        XCTAssertEqual(properties["boost_applied_count"] as? Int, 2)
        XCTAssertEqual(properties["boost_vetoed_count"] as? Int, 3)
        XCTAssertEqual(properties["boost_dropped_with_veto_count"] as? Int, 1)
        XCTAssertEqual(properties["boost_guarded_veto_count"] as? Int, 2)
    }

    func testPreservesConfidenceMetricFieldsWhenPayloadIsCapped() {
        var input: [String: Any] = Dictionary(
            uniqueKeysWithValues: (0..<120).map { index in
                ("aaa_filler_\(index)", index)
            }
        )
        input["confidence_overall_bucket"] = "high"
        input["confidence_recognition_bucket"] = "high"
        input["confidence_rewrite_bucket"] = "medium"
        input["confidence_delivery_bucket"] = "high"
        input["confidence_reasons"] = "segment_recovery_used"
        input["postproc_changed_stage_count"] = 2

        let properties = AnalyticsEventSanitizer.sanitizedProperties(input)

        XCTAssertLessThanOrEqual(properties.count, 80)
        XCTAssertEqual(properties["confidence_overall_bucket"] as? String, "high")
        XCTAssertEqual(properties["confidence_recognition_bucket"] as? String, "high")
        XCTAssertEqual(properties["confidence_rewrite_bucket"] as? String, "medium")
        XCTAssertEqual(properties["confidence_delivery_bucket"] as? String, "high")
        XCTAssertEqual(properties["confidence_reasons"] as? String, "segment_recovery_used")
        XCTAssertEqual(properties["postproc_changed_stage_count"] as? Int, 2)
    }

    func testClassifiesCancelledCloudFailuresAsDroppable() {
        let errorProperties = AnalyticsEventSanitizer.errorProperties(for: URLError(.cancelled))

        XCTAssertEqual(errorProperties["error_kind"] as? String, "cancelled")
        XCTAssertTrue(
            AnalyticsEventSanitizer.shouldDropCapturedEvent(
                eventName: "cloud_processing_failed",
                properties: errorProperties
            )
        )
    }

    func testUsesStructuredConvexErrorProperties() {
        let errorProperties = AnalyticsEventSanitizer.errorProperties(
            for: ConvexError.serverError("[Request ID: abc123] Server Error")
        )

        XCTAssertEqual(errorProperties["error_kind"] as? String, "server_error")
        XCTAssertEqual(errorProperties["error_domain"] as? String, "ConvexError")
        XCTAssertEqual(errorProperties["error_type"] as? String, "ConvexError.serverError")
        XCTAssertNil(errorProperties["error"])
    }

    func testVocabularyBoostDecisionUsesMetricOnlyAllowlist() {
        let properties = AnalyticsEventSanitizer.sanitizedProperties([
            "analytics_source": "resonant_swift",
            "outcome": "vetoed",
            "term_source": "auto_learned",
            "original_was_real_word": true,
            "original_score": -3.0,
            "replacement_score": -1.0,
            "mode": "dictation",
            "term": "SENTINEL_PRIVATE_TERM",
            "matched_term": "SENTINEL_PRIVATE_MATCH",
            "original_text": "SENTINEL_PRIVATE_TRANSCRIPT",
            "unexpected_future_field": "SENTINEL_PRIVATE_FUTURE",
        ], eventName: "vocabulary_boost_decision")

        XCTAssertEqual(properties["term_source"] as? String, "auto_learned")
        XCTAssertEqual(properties["outcome"] as? String, "vetoed")
        XCTAssertNil(properties["term"])
        XCTAssertNil(properties["matched_term"])
        XCTAssertNil(properties["original_text"])
        XCTAssertNil(properties["unexpected_future_field"])
        XCTAssertFalse(String(describing: properties).contains("SENTINEL_PRIVATE"))
    }

    func testDictationQualityUsesClosedMetricOnlyAllowlist() {
        var input: [String: Any] = Dictionary(
            uniqueKeysWithValues: (0..<120).map { index in
                ("unexpected_\(index)", "SENTINEL_PRIVATE_UNKNOWN_\(index)")
            }
        )
        input["schema_version"] = 4
        input["readback_status"] = "accepted"
        input["context_personalization_policy"] = "context_personalization"
        input["context_personalization_assigned_variant"] = "personalized"
        input["context_personalization_opportunity"] = true
        input["context_personalization_packet_entity_offered_count"] = 2
        input["context_personalization_local_entity_considered_count"] = 2
        input["context_personalization_local_entity_matched_count"] = 1
        input["context_personalization_local_entity_applied_count"] = 1
        input["context_personalization_cloud_entity_submitted_count"] = 2
        input["context_personalization_applied"] = true
        input["install_id"] = "SENTINEL_PRIVATE_INSTALL_ID"
        input["dictation_id"] = "SENTINEL_PRIVATE_DICTATION_ID"
        input["profile_hash"] = "SENTINEL_PRIVATE_PROFILE_HASH"
        input["surface_hash"] = "SENTINEL_PRIVATE_SURFACE_HASH"
        input["target_fingerprint"] = "SENTINEL_PRIVATE_FINGERPRINT"
        input["raw_transcript"] = "SENTINEL_PRIVATE_TRANSCRIPT"
        input["learned_terms"] = ["SENTINEL_PRIVATE_TERM"]

        let properties = AnalyticsEventSanitizer.sanitizedProperties(
            input,
            eventName: "dictation_quality_v1"
        )

        XCTAssertEqual(properties["context_personalization_policy"] as? String, "context_personalization")
        XCTAssertEqual(properties["context_personalization_assigned_variant"] as? String, "personalized")
        XCTAssertEqual(properties["context_personalization_opportunity"] as? Bool, true)
        XCTAssertEqual(properties["context_personalization_packet_entity_offered_count"] as? Int, 2)
        XCTAssertEqual(properties["context_personalization_local_entity_applied_count"] as? Int, 1)
        XCTAssertEqual(properties["context_personalization_cloud_entity_submitted_count"] as? Int, 2)
        XCTAssertEqual(properties["context_personalization_applied"] as? Bool, true)
        for forbidden in [
            "install_id", "dictation_id", "profile_hash", "surface_hash",
            "target_fingerprint", "raw_transcript", "learned_terms", "unexpected_0",
        ] {
            XCTAssertNil(properties[forbidden], "unexpected key survived: \(forbidden)")
        }
        XCTAssertFalse(String(describing: properties).contains("SENTINEL_PRIVATE"))
    }

    func testVocabularyAttemptUsesClosedCountOnlyAllowlist() {
        let properties = AnalyticsEventSanitizer.sanitizedProperties([
            "schema_version": 1,
            "pipeline_name": "vocabulary_boost_attempt",
            "attempt_total_count": 1,
            "skip_unsupported_adapter_count": 1,
            "install_id": "SENTINEL_PRIVATE_INSTALL_ID",
            "term": "SENTINEL_PRIVATE_TERM",
            "transcript": "SENTINEL_PRIVATE_TRANSCRIPT",
            "download_error": "SENTINEL_PRIVATE_DOWNLOAD_ERROR",
            "model_path": "SENTINEL_PRIVATE_MODEL_PATH",
            "unexpected_future_field": "SENTINEL_PRIVATE_FUTURE",
        ], eventName: VocabularyBoostAttemptTelemetry.eventName)

        XCTAssertEqual(properties["attempt_total_count"] as? Int, 1)
        XCTAssertEqual(properties["skip_unsupported_adapter_count"] as? Int, 1)
        for forbidden in [
            "install_id", "term", "transcript", "download_error",
            "model_path", "unexpected_future_field",
        ] {
            XCTAssertNil(properties[forbidden], "unexpected key survived: \(forbidden)")
        }
        XCTAssertFalse(String(describing: properties).contains("SENTINEL_PRIVATE"))
    }

    func testClosedSchemasPreserveTheirCompleteAllowedPropertiesAndRejectSentinels() throws {
        let eventNames = [
            "dictation_quality_v1",
            OnboardingAnalytics.Event.started.rawValue,
            ModelPreparationTelemetry.Event.started.rawValue,
            ModelPreparationTelemetry.Event.succeeded.rawValue,
            ModelPreparationTelemetry.Event.failed.rawValue,
        ]

        for eventName in eventNames {
            let allowed = try XCTUnwrap(AnalyticsEventSanitizer.allowedPropertyKeys(for: eventName))
            var input = Dictionary(uniqueKeysWithValues: allowed.map { ($0, "safe_metric") })
            input["install_id"] = "SENTINEL_PRIVATE_INSTALL_ID"
            input["dictation_id"] = "SENTINEL_PRIVATE_DICTATION_ID"
            input["model"] = "SENTINEL_PRIVATE_MODEL_ID"
            input["model_id"] = "SENTINEL_PRIVATE_MODEL_ID"
            input["model_path"] = "SENTINEL_PRIVATE_MODEL_PATH"
            input["landed_bundle_id"] = "SENTINEL_PRIVATE_BUNDLE_ID"
            input["marketing_attribution_id"] = "SENTINEL_PRIVATE_ATTRIBUTION"
            input["raw_transcript"] = "SENTINEL_PRIVATE_TRANSCRIPT"
            input["error"] = "SENTINEL_PRIVATE_ERROR"
            input["unexpected_future_field"] = "SENTINEL_PRIVATE_FUTURE"

            let properties = AnalyticsEventSanitizer.sanitizedProperties(
                input,
                eventName: eventName
            )

            XCTAssertEqual(Set(properties.keys), allowed, "schema mismatch for \(eventName)")
            XCTAssertLessThanOrEqual(
                properties.count,
                AnalyticsEventSanitizer.propertyLimit(for: eventName)
            )
            XCTAssertFalse(
                String(describing: properties).contains("SENTINEL_PRIVATE"),
                "private sentinel survived for \(eventName)"
            )
        }
    }

    func testPreservesIntegerZeroAndOneWithoutCoercingToBool() throws {
        let input: [String: Any] = [
            "schema_version": NSNumber(value: 1),
            "download_retry_count": NSNumber(value: 0),
            "attempt_total_count": 1,
            "skip_disabled_count": 0,
            "recovery_used": false,
            "zero_edit_proxy": true,
            "ns_bool_true": NSNumber(value: true),
            "ns_bool_false": NSNumber(value: false),
        ]

        let properties = AnalyticsEventSanitizer.sanitizedProperties(input)
        let data = try JSONSerialization.data(withJSONObject: properties, options: [.sortedKeys])
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(json.contains("\"schema_version\":1"), json)
        XCTAssertTrue(json.contains("\"download_retry_count\":0"), json)
        XCTAssertTrue(json.contains("\"attempt_total_count\":1"), json)
        XCTAssertTrue(json.contains("\"skip_disabled_count\":0"), json)
        XCTAssertTrue(json.contains("\"recovery_used\":false"), json)
        XCTAssertTrue(json.contains("\"zero_edit_proxy\":true"), json)
        XCTAssertTrue(json.contains("\"ns_bool_true\":true"), json)
        XCTAssertTrue(json.contains("\"ns_bool_false\":false"), json)
    }

    func testClosedSchemasPreserveSDKMetadataAndPlatformFamily() {
        let closedEvents = [
            "dictation_quality_v1",
            ModelPreparationTelemetry.Event.succeeded.rawValue,
            OnboardingAnalytics.Event.started.rawValue,
            VocabularyBoostAttemptTelemetry.eventName,
            "vocabulary_boost_decision",
        ]

        for eventName in closedEvents {
            let input: [String: Any] = [
                "analytics_source": "resonant_swift",
                "platform": "macOS",
                "platform_family": "macOS",
                "$lib": "posthog-ios",
                "$lib_version": "4.1.1",
                "raw_transcript": "SENTINEL_PRIVATE_TRANSCRIPT",
                "unexpected_field": "SENTINEL_PRIVATE_EXTRA",
            ]

            let properties = AnalyticsEventSanitizer.sanitizedProperties(
                input,
                eventName: eventName
            )

            XCTAssertEqual(properties["analytics_source"] as? String, "resonant_swift", eventName)
            XCTAssertEqual(properties["platform_family"] as? String, "macOS", eventName)
            XCTAssertEqual(properties["$lib"] as? String, "posthog-ios", eventName)
            XCTAssertEqual(properties["$lib_version"] as? String, "4.1.1", eventName)
            XCTAssertNil(properties["raw_transcript"], eventName)
            XCTAssertNil(properties["unexpected_field"], eventName)
        }
    }

    func testRedactsTypedDictatedAndVaultContentKeys() {
        let properties = AnalyticsEventSanitizer.sanitizedProperties([
            "typed_text": "SECRET_TYPED_TEXT",
            "dictated_text": "SECRET_DICTATED_TEXT",
            "vault_content": "SECRET_VAULT_CONTENT",
            "note_text": "SECRET_NOTE_TEXT",
            "memo_text": "SECRET_MEMO_TEXT",
            "meeting_notes": "SECRET_MEETING_NOTES",
            "meeting_summary": "SECRET_MEETING_SUMMARY",
            "search_query": "SECRET_SEARCH_QUERY",
            "clipboard_text": "SECRET_CLIPBOARD_TEXT",
            "feature": "vault",
            "action": "reveal",
            "surface": "main",
            "transcription_ms": 412,
        ])

        for key in [
            "typed_text",
            "dictated_text",
            "vault_content",
            "note_text",
            "memo_text",
            "meeting_notes",
            "meeting_summary",
            "search_query",
            "clipboard_text",
        ] {
            XCTAssertEqual(
                properties[key] as? String,
                AnalyticsEventSanitizer.redactedPlaceholder,
                key
            )
        }
        XCTAssertEqual(properties["feature"] as? String, "vault")
        XCTAssertEqual(properties["action"] as? String, "reveal")
        XCTAssertEqual(properties["surface"] as? String, "main")
        XCTAssertEqual(properties["transcription_ms"] as? Int, 412)
    }

    func testRedactsDictationMeetingAndMemoContentWhilePreservingMetrics() {
        let properties = AnalyticsEventSanitizer.sanitizedProperties([
            "dictation_text": "SECRET_DICTATION_TEXT",
            "final_text": "SECRET_FINAL_TEXT",
            "cleaned_text": "SECRET_CLEANED_TEXT",
            "meeting_title": "SECRET_MEETING_TITLE",
            "meeting_transcript": "SECRET_MEETING_TRANSCRIPT",
            "enhanced_notes": "SECRET_ENHANCED_NOTES",
            "user_notes": "SECRET_USER_NOTES",
            "memo_title": "SECRET_MEMO_TITLE",
            "memo_body": "SECRET_MEMO_BODY",
            "error_message": "SECRET_ERROR_MESSAGE",
            "window_title": "SECRET_WINDOW_TITLE",
            "conferencing_url": "https://meet.google.com/secret-room",
            "audio_path": "/Users/example/Documents/secret.wav",
            "device_name": "Alice AirPods Pro",
            "mic_name": "Alice Studio Mic",
            "has_notes": true,
            "summary_length": 240,
            "word_count": 48,
            "duration_seconds": 12.5,
            "url_host": "onresonant.com",
            "has_conferencing_url": true,
            "written_length": 11,
            "error_kind": "transcription_failed",
        ])

        for forbidden in [
            "dictation_text",
            "final_text",
            "cleaned_text",
            "meeting_title",
            "meeting_transcript",
            "enhanced_notes",
            "user_notes",
            "memo_title",
            "memo_body",
            "error_message",
            "window_title",
            "conferencing_url",
            "audio_path",
            "device_name",
            "mic_name",
        ] {
            XCTAssertEqual(
                properties[forbidden] as? String,
                AnalyticsEventSanitizer.redactedPlaceholder,
                forbidden
            )
        }

        XCTAssertEqual(properties["has_notes"] as? Bool, true)
        XCTAssertEqual(properties["summary_length"] as? Int, 240)
        XCTAssertEqual(properties["word_count"] as? Int, 48)
        XCTAssertEqual(properties["duration_seconds"] as? Double, 12.5)
        XCTAssertEqual(properties["url_host"] as? String, "onresonant.com")
        XCTAssertEqual(properties["has_conferencing_url"] as? Bool, true)
        XCTAssertEqual(properties["written_length"] as? Int, 11)
        XCTAssertEqual(properties["error_kind"] as? String, "transcription_failed")
        XCTAssertFalse(String(describing: properties).contains("SECRET_"))
    }

    func testMeetingErrorKindClassifiesWithoutLeakingRawText() {
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Screen recording permission denied for Zoom meeting 'Secret Roadmap'"),
            "permission_denied"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Failed to create audio tap for system audio"),
            "system_audio_failed"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Microphone input device unavailable: Jane's AirPods"),
            "audio_device_error"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Speech model parakeet-v3 not downloaded"),
            "model_unavailable"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Transcriber failed while processing utterances"),
            "transcription_failed"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Could not save SQLite store on disk"),
            "storage_failed"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "User cancelled recording"),
            "cancelled"
        )
        XCTAssertEqual(
            AnalyticsEventSanitizer.meetingErrorKind(for: "Something unexpected with Jane's private notes"),
            "unknown"
        )
    }

    func testDictationQualityContractPinsV4CapAndExcludesPIIKeys() throws {
        let allowed = try XCTUnwrap(AnalyticsEventSanitizer.allowedPropertyKeys(for: "dictation_quality_v1"))
        XCTAssertEqual(AnalyticsEventSanitizer.propertyLimit(for: "dictation_quality_v1"), 128)

        let forbiddenPIIKeys = [
            "install_id",
            "dictation_id",
            "transcript",
            "raw_transcript",
            "pasted_text",
            "edited_text",
            "window_title",
            "url",
            "app_name",
            "bundle_id",
        ]
        for key in forbiddenPIIKeys {
            XCTAssertFalse(allowed.contains(key), "dictation_quality_v1 must exclude PII/ID key \(key)")
        }

        var oversized: [String: Any] = Dictionary(
            uniqueKeysWithValues: allowed.prefix(128).map { ($0, "safe") }
        )
        oversized["schema_version"] = NSNumber(value: 4)
        oversized["extra_overflow_key_1"] = "drop_me"
        oversized["extra_overflow_key_2"] = "drop_me"

        let sanitized = AnalyticsEventSanitizer.sanitizedProperties(
            oversized,
            eventName: "dictation_quality_v1"
        )
        XCTAssertEqual(sanitized["schema_version"] as? Int, 4)
        XCTAssertLessThanOrEqual(sanitized.count, 128)
        XCTAssertNil(sanitized["extra_overflow_key_1"])
    }

    func testClosedSchemasPreserveAppEnvironmentWithinPropertyLimit() throws {
        let closedEvents = [
            "dictation_quality_v1",
            OnboardingAnalytics.Event.started.rawValue,
            ModelPreparationTelemetry.Event.succeeded.rawValue,
            VocabularyBoostAttemptTelemetry.eventName,
            "vocabulary_boost_decision",
        ]

        for eventName in closedEvents {
            let input: [String: Any] = [
                "analytics_source": "resonant_swift",
                "app_environment": "development",
                "schema_version": 4,
                "readback_status": "accepted",
            ]
            let sanitized = AnalyticsEventSanitizer.sanitizedProperties(input, eventName: eventName)
            XCTAssertEqual(sanitized["app_environment"] as? String, "development", eventName)
        }

        let allowed = try XCTUnwrap(AnalyticsEventSanitizer.allowedPropertyKeys(for: "dictation_quality_v1"))
        XCTAssertTrue(allowed.contains("app_environment"))
        XCTAssertLessThanOrEqual(allowed.count, 128)
    }
}
