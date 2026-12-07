import Defaults
import XCTest
@testable import Resonant

@MainActor
final class AnalyticsManagerTests: XCTestCase {

    private var attributionSnapshot: MarketingAttributionDefaults!

    override func setUp() {
        super.setUp()
        attributionSnapshot = MarketingAttributionDefaults()
        clearMarketingAttributionDefaults()
    }

    override func tearDown() {
        attributionSnapshot.restore()
        attributionSnapshot = nil
        super.tearDown()
    }

    func testCaptureMarketingAttributionMapsStandardUTMParamsToInitialAndLatestProperties() throws {
        let url = try XCTUnwrap(URL(string: "resonantmac://auth/complete?utm_source=resonant_email_signature&utm_medium=email&utm_campaign=sent_with_resonant&utm_content=footer_link"))

        XCTAssertTrue(AnalyticsManager.shared.captureMarketingAttribution(from: url, source: "test"))
        XCTAssertEqual(Defaults[.marketingInitialUTMSource], "resonant_email_signature")
        XCTAssertEqual(Defaults[.marketingLatestUTMSource], "resonant_email_signature")
        XCTAssertEqual(Defaults[.marketingInitialUTMMedium], "email")
        XCTAssertEqual(Defaults[.marketingLatestUTMMedium], "email")
        XCTAssertEqual(Defaults[.marketingInitialUTMCampaign], "sent_with_resonant")
        XCTAssertEqual(Defaults[.marketingLatestUTMCampaign], "sent_with_resonant")
        XCTAssertEqual(Defaults[.marketingInitialUTMContent], "footer_link")
        XCTAssertEqual(Defaults[.marketingLatestUTMContent], "footer_link")
        XCTAssertEqual(Defaults[.marketingInitialLandingPath], "/complete")
        XCTAssertEqual(Defaults[.marketingLatestLandingPath], "/complete")
    }

    func testCaptureMarketingAttributionDoesNotOverwriteExistingInitialUTMFromStandardParams() throws {
        Defaults[.marketingInitialUTMSource] = "original_source"

        let url = try XCTUnwrap(URL(string: "resonantmac://auth/complete?utm_source=resonant_email_signature"))

        XCTAssertTrue(AnalyticsManager.shared.captureMarketingAttribution(from: url, source: "test"))
        XCTAssertEqual(Defaults[.marketingInitialUTMSource], "original_source")
        XCTAssertEqual(Defaults[.marketingLatestUTMSource], "resonant_email_signature")
    }

    func testVocabularyAttemptTelemetryBuildsTwoUnitEventsInsteadOfCumulativeSnapshots() {
        let skipped = VocabularyBoostAttemptTelemetry.properties(
            for: .skipped(.unsupportedAdapter)
        )
        let attempted = VocabularyBoostAttemptTelemetry.properties(
            for: .attempted(result: .applied, language: .explicitEnglish)
        )

        XCTAssertEqual(skipped["schema_version"] as? Int, 1)
        XCTAssertEqual(skipped["pipeline_name"] as? String, "vocabulary_boost_attempt")
        XCTAssertEqual(skipped["attempt_total_count"] as? Int, 1)
        XCTAssertEqual(skipped["skip_unsupported_adapter_count"] as? Int, 1)
        XCTAssertNil(skipped["attempt_explicit_english_applied_count"])

        XCTAssertEqual(attempted["attempt_total_count"] as? Int, 1)
        XCTAssertEqual(attempted["attempt_explicit_english_applied_count"] as? Int, 1)
        XCTAssertNil(attempted["skip_unsupported_adapter_count"])
        XCTAssertEqual(
            (skipped["attempt_total_count"] as? Int ?? 0)
                + (attempted["attempt_total_count"] as? Int ?? 0),
            2
        )
        XCTAssertEqual(Set(skipped.keys).count, 4)
        XCTAssertEqual(Set(attempted.keys).count, 4)

        for properties in [skipped, attempted] {
            XCTAssertTrue(Set(properties.keys).isSubset(of: VocabularyBoostAttemptTelemetry.metricPropertyKeys))
            XCTAssertFalse(properties.keys.contains { key in
                key.contains("term") || key.contains("text") || key.contains("error")
            })
        }
    }

    func testLabsSessionSnapshotPropertiesContainNoSensitiveKeysAndRespectGlassOrb() {
        let settings = SettingsManager.shared
        let saved = (
            settings.labsAllIndicatorsEnabled,
            settings.glassPillClearGlass,
            settings.liveFieldStreamingEnabled,
            settings.dictationIndicatorStyle,
            settings.bottomPillLayout,
            settings.meetingIndicatorStyle,
            settings.glassOrbSize,
            settings.glassOrbTint
        )
        let wasGlassOnly = IndicatorOffering.glassOnly
        defer {
            IndicatorOffering.glassOnly = wasGlassOnly
            settings.labsAllIndicatorsEnabled = saved.0
            settings.glassPillClearGlass = saved.1
            settings.liveFieldStreamingEnabled = saved.2
            settings.dictationIndicatorStyle = saved.3
            settings.bottomPillLayout = saved.4
            settings.meetingIndicatorStyle = saved.5
            settings.glassOrbSize = saved.6
            settings.glassOrbTint = saved.7
        }

        IndicatorOffering.glassOnly = false
        settings.labsAllIndicatorsEnabled = true
        settings.glassPillClearGlass = true
        settings.liveFieldStreamingEnabled = false
        settings.dictationIndicatorStyle = .bottomPill
        settings.bottomPillLayout = .glass
        settings.meetingIndicatorStyle = .screenEdge

        let pillSnapshot = AnalyticsManager.labsSessionSnapshotProperties(settings: settings, trigger: "app_launched")
        XCTAssertEqual(pillSnapshot["trigger"] as? String, "app_launched")
        XCTAssertEqual(pillSnapshot["labs_all_indicators"] as? Bool, true)
        XCTAssertEqual(pillSnapshot["labs_clear_glass_pill"] as? Bool, true)
        XCTAssertEqual(pillSnapshot["labs_live_field_streaming"] as? Bool, false)
        XCTAssertEqual(pillSnapshot["dictation_indicator_style"] as? String, "bottomPill")
        XCTAssertEqual(pillSnapshot["bottom_pill_layout"] as? String, "glass")
        XCTAssertEqual(pillSnapshot["meeting_indicator_style"] as? String, "screenEdge")
        XCTAssertNil(pillSnapshot["glass_orb_size"])
        XCTAssertNil(pillSnapshot["glass_orb_tint"])

        settings.dictationIndicatorStyle = .glassOrb
        settings.glassOrbSize = .large
        settings.glassOrbTint = .violet
        let orbSnapshot = AnalyticsManager.labsSessionSnapshotProperties(settings: settings, trigger: "daily_active")
        XCTAssertEqual(orbSnapshot["glass_orb_size"] as? String, "large")
        XCTAssertEqual(orbSnapshot["glass_orb_tint"] as? String, "violet")

        let sanitized = AnalyticsEventSanitizer.sanitizedProperties(orbSnapshot, eventName: "labs_session_snapshot")
        XCTAssertFalse(String(describing: sanitized).contains(AnalyticsEventSanitizer.redactedPlaceholder))
    }

    func testIsExtendedTelemetryAllowedRespectsAnalyticsAndHIPAAMode() {
        let settings = SettingsManager.shared
        let saved = (settings.analyticsEnabled, settings.extendedTelemetryEnabled, settings.hipaaMode)
        defer {
            settings.hipaaMode = saved.2
            settings.analyticsEnabled = saved.0
            settings.extendedTelemetryEnabled = saved.1
        }

        settings.hipaaMode = false
        settings.analyticsEnabled = true
        settings.extendedTelemetryEnabled = false
        XCTAssertFalse(AnalyticsManager.shared.isExtendedTelemetryAllowed)

        settings.extendedTelemetryEnabled = true
        XCTAssertTrue(AnalyticsManager.shared.isExtendedTelemetryAllowed)

        settings.analyticsEnabled = false
        XCTAssertFalse(AnalyticsManager.shared.isExtendedTelemetryAllowed)
        XCTAssertFalse(settings.extendedTelemetryEnabled)

        settings.analyticsEnabled = true
        settings.extendedTelemetryEnabled = true
        XCTAssertTrue(AnalyticsManager.shared.isExtendedTelemetryAllowed)

        settings.hipaaMode = true
        XCTAssertFalse(AnalyticsManager.shared.isExtendedTelemetryAllowed)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
    }

    func testLocalTelemetryMirrorPolicyDefaultsAndOverrides() throws {
        let suiteName = "AnalyticsManagerTests.LocalTelemetryMirror.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(
            LocalTelemetryMirror.isEnabled(
                environment: .development,
                defaults: defaults,
                hipaaMode: false,
                isRunningTests: false
            )
        )
        XCTAssertFalse(
            LocalTelemetryMirror.isEnabled(
                environment: .production,
                defaults: defaults,
                hipaaMode: false,
                isRunningTests: false
            )
        )
        XCTAssertFalse(
            LocalTelemetryMirror.isEnabled(
                environment: .development,
                defaults: defaults,
                hipaaMode: false,
                isRunningTests: true
            )
        )

        defaults.set(true, forKey: LocalTelemetryMirror.defaultsKey)
        XCTAssertTrue(
            LocalTelemetryMirror.isEnabled(
                environment: .production,
                defaults: defaults,
                hipaaMode: false,
                isRunningTests: false
            )
        )
        XCTAssertFalse(
            LocalTelemetryMirror.isEnabled(
                environment: .production,
                defaults: defaults,
                hipaaMode: true,
                isRunningTests: false
            )
        )
        XCTAssertFalse(
            LocalTelemetryMirror.isEnabled(
                environment: .development,
                defaults: defaults,
                hipaaMode: true,
                isRunningTests: false
            )
        )

        defaults.set(false, forKey: LocalTelemetryMirror.defaultsKey)
        XCTAssertFalse(
            LocalTelemetryMirror.isEnabled(
                environment: .development,
                defaults: defaults,
                hipaaMode: false,
                isRunningTests: false
            )
        )
    }

    func testLocalTelemetryMirrorWritesSecuredJSONLAndPrunesExpiredFiles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalTelemetryMirrorTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let expiredURL = tempDir.appendingPathComponent("telemetry-development-2026-11-20.jsonl")
        let keptURL = tempDir.appendingPathComponent("telemetry-development-2026-12-02.jsonl")
        try "{}\n".write(to: expiredURL, atomically: true, encoding: .utf8)
        try "{}\n".write(to: keptURL, atomically: true, encoding: .utf8)

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2026
        components.month = 12
        components.day = 7
        components.hour = 12
        let fixedDate = try XCTUnwrap(components.date)

        let mirror = LocalTelemetryMirror(
            baseDirectory: tempDir,
            nowProvider: { fixedDate },
            isRunningTests: false
        )
        mirror.record(
            channel: "posthog",
            name: "dev_telemetry_self_test",
            environment: .development,
            deliveredRemotely: true,
            properties: [
                "app_environment": "development",
                "count": 2,
                "non_finite": Double.infinity,
            ]
        )
        mirror.recordStall(milliseconds: 1_250, environment: .development)
        mirror.flushForTesting()

        let currentURL = mirror.currentLogFileURL(environment: .development)
        XCTAssertEqual(currentURL.lastPathComponent, "telemetry-development-2026-12-07.jsonl")
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptURL.path))

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: tempDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: currentURL.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let lines = try String(contentsOf: currentURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.count, 2)

        let first = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        XCTAssertEqual(first["channel"] as? String, "posthog")
        XCTAssertEqual(first["environment"] as? String, "development")
        XCTAssertEqual(first["name"] as? String, "dev_telemetry_self_test")
        XCTAssertEqual(first["delivered_remotely"] as? Bool, true)
        let firstProps = try XCTUnwrap(first["properties"] as? [String: Any])
        XCTAssertEqual(firstProps["app_environment"] as? String, "development")
        XCTAssertEqual(firstProps["count"] as? Int, 2)

        let second = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        )
        XCTAssertEqual(second["channel"] as? String, "stall")
        XCTAssertEqual(second["name"] as? String, "main_actor_stall")
        let secondProps = try XCTUnwrap(second["properties"] as? [String: Any])
        XCTAssertEqual(secondProps["stall_ms"] as? Int, 1_250)
    }

    private func clearMarketingAttributionDefaults() {
        Defaults[.marketingAttributionId] = nil
        Defaults[.marketingInitialUTMSource] = nil
        Defaults[.marketingInitialUTMMedium] = nil
        Defaults[.marketingInitialUTMCampaign] = nil
        Defaults[.marketingInitialUTMContent] = nil
        Defaults[.marketingInitialUTMTerm] = nil
        Defaults[.marketingInitialUTMId] = nil
        Defaults[.marketingInitialSourceLink] = nil
        Defaults[.marketingInitialLandingPath] = nil
        Defaults[.marketingInitialReferrer] = nil
        Defaults[.marketingLatestUTMSource] = nil
        Defaults[.marketingLatestUTMMedium] = nil
        Defaults[.marketingLatestUTMCampaign] = nil
        Defaults[.marketingLatestUTMContent] = nil
        Defaults[.marketingLatestUTMTerm] = nil
        Defaults[.marketingLatestUTMId] = nil
        Defaults[.marketingLatestSourceLink] = nil
        Defaults[.marketingLatestLandingPath] = nil
        Defaults[.marketingLatestReferrer] = nil
    }

    private struct MarketingAttributionDefaults {
        let attributionId = Defaults[.marketingAttributionId]
        let initialUTMSource = Defaults[.marketingInitialUTMSource]
        let initialUTMMedium = Defaults[.marketingInitialUTMMedium]
        let initialUTMCampaign = Defaults[.marketingInitialUTMCampaign]
        let initialUTMContent = Defaults[.marketingInitialUTMContent]
        let initialUTMTerm = Defaults[.marketingInitialUTMTerm]
        let initialUTMId = Defaults[.marketingInitialUTMId]
        let initialSourceLink = Defaults[.marketingInitialSourceLink]
        let initialLandingPath = Defaults[.marketingInitialLandingPath]
        let initialReferrer = Defaults[.marketingInitialReferrer]
        let latestUTMSource = Defaults[.marketingLatestUTMSource]
        let latestUTMMedium = Defaults[.marketingLatestUTMMedium]
        let latestUTMCampaign = Defaults[.marketingLatestUTMCampaign]
        let latestUTMContent = Defaults[.marketingLatestUTMContent]
        let latestUTMTerm = Defaults[.marketingLatestUTMTerm]
        let latestUTMId = Defaults[.marketingLatestUTMId]
        let latestSourceLink = Defaults[.marketingLatestSourceLink]
        let latestLandingPath = Defaults[.marketingLatestLandingPath]
        let latestReferrer = Defaults[.marketingLatestReferrer]

        func restore() {
            Defaults[.marketingAttributionId] = attributionId
            Defaults[.marketingInitialUTMSource] = initialUTMSource
            Defaults[.marketingInitialUTMMedium] = initialUTMMedium
            Defaults[.marketingInitialUTMCampaign] = initialUTMCampaign
            Defaults[.marketingInitialUTMContent] = initialUTMContent
            Defaults[.marketingInitialUTMTerm] = initialUTMTerm
            Defaults[.marketingInitialUTMId] = initialUTMId
            Defaults[.marketingInitialSourceLink] = initialSourceLink
            Defaults[.marketingInitialLandingPath] = initialLandingPath
            Defaults[.marketingInitialReferrer] = initialReferrer
            Defaults[.marketingLatestUTMSource] = latestUTMSource
            Defaults[.marketingLatestUTMMedium] = latestUTMMedium
            Defaults[.marketingLatestUTMCampaign] = latestUTMCampaign
            Defaults[.marketingLatestUTMContent] = latestUTMContent
            Defaults[.marketingLatestUTMTerm] = latestUTMTerm
            Defaults[.marketingLatestUTMId] = latestUTMId
            Defaults[.marketingLatestSourceLink] = latestSourceLink
            Defaults[.marketingLatestLandingPath] = latestLandingPath
            Defaults[.marketingLatestReferrer] = latestReferrer
        }
    }
}
