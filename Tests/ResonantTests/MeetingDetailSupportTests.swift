import Defaults
import XCTest
@testable import Resonant

@MainActor
final class MeetingDetailSupportTests: XCTestCase {

    // MARK: Domain icons

    func testPersonalMailDomainsGetNoCompanyIcon() {
        for domain in ["gmail.com", "Outlook.com", "proton.me", "icloud.com", "yahoo.co.jp", "hotmail.de", "resource.calendar.google.com"] {
            XCTAssertNil(DomainIconFetcher.normalized(domain), domain)
        }
    }

    func testCompanyDomainsAreNormalized() {
        XCTAssertEqual(DomainIconFetcher.normalized(" Speedinvest.COM "), "speedinvest.com")
        XCTAssertEqual(DomainIconFetcher.normalized("oldendorff.com"), "oldendorff.com")
    }

    func testMalformedDomainsAreRejected() {
        for domain in ["", "localhost", ".com", "evil.com/../x", "a b.com", "x.com:8080"] {
            XCTAssertNil(DomainIconFetcher.normalized(domain), domain)
        }
    }

    func testIconLinksPreferLargestAndResolveRelativeHrefs() {
        let html = """
        <head>
          <link rel="icon" href="/favicon-32.png" sizes="32x32">
          <link rel='apple-touch-icon' href='https://cdn.example.com/touch.png' sizes='180x180'>
          <link rel="mask-icon" href="/mask.svg">
          <link rel="icon" type="image/svg+xml" href="/icon.svg">
          <link rel="stylesheet" href="/site.css">
        </head>
        """
        let links = DomainIconFetcher.iconLinks(in: html, base: URL(string: "https://example.com/")!)
        XCTAssertEqual(links.map(\.absoluteString), [
            "https://cdn.example.com/touch.png",
            "https://example.com/favicon-32.png",
        ])
    }

    // MARK: Calendar

    func testConferencingLinksAreNotLocations() {
        XCTAssertTrue(MeetingCalendarEventDetails.isConferencingLink("https://zoom.us/j/123"))
        XCTAssertTrue(MeetingCalendarEventDetails.isConferencingLink("meet.google.com/abc-defg-hij"))
        XCTAssertTrue(MeetingCalendarEventDetails.isConferencingLink("Microsoft Teams Meeting"))
        XCTAssertFalse(MeetingCalendarEventDetails.isConferencingLink("Room 4.12, Torstraße 109, Berlin"))
    }

    func testCalendarAppURLForSingleEvent() {
        let url = MeetingCalendarEventDetails.calendarAppURL(itemIdentifier: "ABC-123", start: Date(timeIntervalSince1970: 0), recurring: false)
        XCTAssertEqual(url?.absoluteString, "ical://ekevent/ABC-123?method=show&options=more")
    }

    func testCalendarAppURLForRecurringOccurrenceCarriesItsStartInUTC() {
        let start = Date(timeIntervalSince1970: 1_764_237_600) // 2025-11-27 10:00:00 UTC
        let url = MeetingCalendarEventDetails.calendarAppURL(itemIdentifier: "ABC-123", start: start, recurring: true)
        XCTAssertEqual(url?.absoluteString, "ical://ekevent/20251127T100000Z/ABC-123?method=show&options=more")
    }

    func testGoogleCalendarLinkOnlyForGoogleEvents() {
        let start = Date(timeIntervalSince1970: 1_764_237_600)
        let google = MeetingCalendarEventDetails(location: nil, calendarTitle: "Work", accountTitle: "Google", isGoogle: true,
                                                 isRecurring: false, startDate: start, calendarAppURL: nil)
        let icloud = MeetingCalendarEventDetails(location: nil, calendarTitle: "Home", accountTitle: "iCloud", isGoogle: false,
                                                 isRecurring: false, startDate: start, calendarAppURL: nil)
        XCTAssertNotNil(google.googleCalendarURL)
        XCTAssertTrue(google.googleCalendarURL!.absoluteString.hasPrefix("https://calendar.google.com/calendar/r/day/2025/11/"))
        XCTAssertNil(icloud.googleCalendarURL)
    }

    // MARK: Imported action items

    func testFirefliesActionItemsAreReadFromTheMarkdown() {
        let md = """
        # Weekly

        ## Summary

        Talked about onboarding.

        ## Action Items

        **Sara Kim**
        Rewrite the permission copy (02:15)
        **Nik Weber**
        - Ship the level meter (00:30)
        - [x] Book the room

        ## Transcript

        **Sara** (0:00)
        Hello.
        """
        let items = WebUIBridge.actionItems(fromMarkdown: md)
        XCTAssertEqual(items.map(\.text), ["Rewrite the permission copy", "Ship the level meter", "Book the room"])
        XCTAssertEqual(items.map(\.owner), ["Sara Kim", "Nik Weber", "Nik Weber"])
        XCTAssertEqual(items.map(\.seconds), [135, 30, nil])
        XCTAssertEqual(items.map(\.done), [false, false, true])

        let embeddedEnhanced = """
        ## Enhanced Notes

        \(MeetingMarkdownExporter.enhancedNotesStartMarker)
        ### Overview
        Discussed roadmap.

        ### Action Items
        *No action items.*
        \(MeetingMarkdownExporter.enhancedNotesEndMarker)

        ## Transcript

        **You** (0:00)
        Hello.
        """
        XCTAssertTrue(WebUIBridge.actionItems(fromMarkdown: embeddedEnhanced).isEmpty)
    }

    // MARK: Icon fetch safety

    func testIconFetchesStayOnTheAttendeesDomainOverHTTPS() {
        XCTAssertTrue(DomainIconFetcher.isAllowed(URL(string: "https://acme.com/favicon.ico")!, domain: "acme.com"))
        XCTAssertTrue(DomainIconFetcher.isAllowed(URL(string: "https://cdn.acme.com/i.png")!, domain: "acme.com"))
        XCTAssertFalse(DomainIconFetcher.isAllowed(URL(string: "http://acme.com/favicon.ico")!, domain: "acme.com"))
        XCTAssertFalse(DomainIconFetcher.isAllowed(URL(string: "https://evilacme.com/i.png")!, domain: "acme.com"))
        XCTAssertFalse(DomainIconFetcher.isAllowed(URL(string: "https://169.254.169.254/latest")!, domain: "acme.com"))
        XCTAssertFalse(DomainIconFetcher.isAllowed(URL(string: "https://acme.com:8443/i.png")!, domain: "acme.com"))
    }

    func testPrivateAddressesAreRefused() {
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv4([127, 0, 0, 1]))
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv4([10, 1, 2, 3]))
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv4([172, 20, 0, 1]))
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv4([192, 168, 1, 1]))
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv4([169, 254, 169, 254]))
        XCTAssertFalse(DomainIconFetcher.isPrivateIPv4([93, 184, 216, 34]))
        var loopback6 = [UInt8](repeating: 0, count: 16); loopback6[15] = 1
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv6(loopback6))
        XCTAssertTrue(DomainIconFetcher.isPrivateIPv6([0xFD] + [UInt8](repeating: 0, count: 15)))
        XCTAssertFalse(DomainIconFetcher.isPrivateIPv6([0x26, 0x06, 0x47, 0x00] + [UInt8](repeating: 1, count: 12)))
    }

    // MARK: Redesign support

    func testSanitizeOutOfRangeTimestampsDirectAndViaValidatedRefinedNotes() {
        let transcriptLines = [
            MeetingTranscriptLine(speakerLabel: "You", text: "Budget approved.", offsetSeconds: 75),
            MeetingTranscriptLine(speakerLabel: "Sarah", text: "Launch next Tuesday.", offsetSeconds: 180),
        ]

        let rawNotes = """
        ## Overview

        Aligned on budget [01:15] and target launch window [03:05].

        ## Decisions

        - **Budget:** Approved at $50k [45:00]
        - **Bad seconds:** Ignore invalid timestamp [01:75]
        - **Range check:** Confirmed launch timeline [03:00] and phantom quote [99:00]
        """

        let cleanedDirect = MeetingIntelligenceService.sanitizeOutOfRangeTimestamps(
            in: rawNotes,
            transcriptLines: transcriptLines
        )
        XCTAssertTrue(cleanedDirect.contains("[01:15]"))
        XCTAssertTrue(cleanedDirect.contains("[03:05]"), "within +15s tolerance")
        XCTAssertTrue(cleanedDirect.contains("[03:00]"))
        XCTAssertFalse(cleanedDirect.contains("[45:00]"))
        XCTAssertFalse(cleanedDirect.contains("[01:75]"))
        XCTAssertFalse(cleanedDirect.contains("[99:00]"))

        let validated = MeetingIntelligenceService.validatedRefinedNotes(
            rawNotes,
            humanNotes: "",
            transcriptLines: transcriptLines
        )
        XCTAssertNotNil(validated)
        XCTAssertTrue(validated?.contains("[01:15]") == true)
        XCTAssertFalse(validated?.contains("[45:00]") == true)
        XCTAssertFalse(validated?.contains("[01:75]") == true)
    }

    func testBuildSpeakerStatusesCoversConfirmedSuggestedAndUnknown() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("detail-speaker-status-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let vault = MeetingVoiceprintVault(rootURL: tempRoot)
        let meetingID = UUID()
        let now = Date(timeIntervalSince1970: 1_760_300_000)

        var alexEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        alexEmb[0] = 1.0
        var sarahEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        sarahEmb[1] = 1.0
        var calEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        calEmb[2] = 1.0
        var customEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        customEmb[3] = 1.0
        var unknownEmb = [Float](repeating: 0, count: MeetingVoiceprintVault.embeddingDimension)
        unknownEmb[4] = 1.0

        try vault.saveMeetingClusterEmbeddings(
            [
                MeetingVoiceprintVault.MeetingClusterEmbedding(storageKey: "participant:1", embedding: alexEmb, cleanSpeechSeconds: 20),
                MeetingVoiceprintVault.MeetingClusterEmbedding(storageKey: "participant:2", embedding: sarahEmb, cleanSpeechSeconds: 20),
                MeetingVoiceprintVault.MeetingClusterEmbedding(storageKey: "participant:3", embedding: calEmb, cleanSpeechSeconds: 20),
                MeetingVoiceprintVault.MeetingClusterEmbedding(storageKey: "participant:4", embedding: customEmb, cleanSpeechSeconds: 20),
                MeetingVoiceprintVault.MeetingClusterEmbedding(storageKey: "participant:5", embedding: unknownEmb, cleanSpeechSeconds: 20),
            ],
            meetingID: meetingID,
            now: now
        )
        _ = try vault.enrollOrUpdate(
            displayName: "Alex Rivera",
            email: "alex@acme.com",
            embedding: alexEmb,
            speechSeconds: 20,
            sourceMeetingID: meetingID,
            now: now
        )
        _ = try vault.enrollOrUpdate(
            displayName: "Sarah Chen",
            email: "sarah@acme.com",
            embedding: sarahEmb,
            speechSeconds: 20,
            sourceMeetingID: UUID(),
            now: now.addingTimeInterval(-3600)
        )

        let statuses = WebUIBridge.buildSpeakerStatuses(
            meetingID: meetingID,
            speakerAliases: [
                "participant:1": "Alex Rivera",
                "participant:3": "Jordan Lee",
                "participant:4": "Guest PM",
            ],
            attendeeNames: ["Alex Rivera", "Sarah Chen", "Jordan Lee", "Morgan"],
            attendeeEmails: ["alex@acme.com", "sarah@acme.com", "jordan@acme.com", "morgan@acme.com"],
            organizerName: nil,
            userDisplayName: nil,
            userEmail: nil,
            transcript: nil,
            vault: vault,
            voiceIdEnabled: true
        )

        let byKey = Dictionary(uniqueKeysWithValues: statuses.map { ($0.speakerKey, $0) })

        XCTAssertEqual(byKey["participant:1"]?.state, "confirmed")
        XCTAssertEqual(byKey["participant:1"]?.voiceKnown, true)
        XCTAssertEqual(byKey["participant:1"]?.email, "alex@acme.com")

        XCTAssertEqual(byKey["participant:2"]?.state, "suggested")
        XCTAssertEqual(byKey["participant:2"]?.displayName, "Sarah Chen")
        XCTAssertEqual(byKey["participant:2"]?.email, "sarah@acme.com")
        XCTAssertEqual(byKey["participant:2"]?.reason, "Voice match")
        XCTAssertNotNil(byKey["participant:2"]?.confidence)

        XCTAssertEqual(byKey["participant:3"]?.state, "suggested")
        XCTAssertEqual(byKey["participant:3"]?.displayName, "Jordan Lee")
        XCTAssertEqual(byKey["participant:3"]?.reason, "Calendar invite")

        XCTAssertEqual(byKey["participant:4"]?.state, "confirmed", "Non-calendar custom names are never flagged as calendar suggestions")
        XCTAssertEqual(byKey["participant:5"]?.state, "unknown")

        // Turning Voice ID off stops calendar-aliased speakers from being surfaced as suggested
        let voiceOffStatuses = WebUIBridge.buildSpeakerStatuses(
            meetingID: meetingID,
            speakerAliases: ["participant:3": "Jordan Lee"],
            attendeeNames: ["Jordan Lee"],
            attendeeEmails: ["jordan@acme.com"],
            organizerName: nil,
            userDisplayName: nil,
            userEmail: nil,
            transcript: nil,
            vault: vault,
            voiceIdEnabled: false
        )
        let byKeyOff = Dictionary(uniqueKeysWithValues: voiceOffStatuses.map { ($0.speakerKey, $0) })
        XCTAssertEqual(byKeyOff["participant:3"]?.state, "confirmed")
    }

    func testVoiceIdDefaultsOnAndMeetingTagsDefaultsOff() {
        let suite = AppDefaults.suite
        let voiceKey = "meetingVoiceprintLearningEnabled"
        let tagsKey = "labsMeetingTagsEnabled"
        let domain = suite.persistentDomain(forName: AppRuntime.defaultsSuiteName) ?? [:]
        defer {
            if let v = domain[voiceKey] { suite.set(v, forKey: voiceKey) } else { suite.removeObject(forKey: voiceKey) }
            if let t = domain[tagsKey] { suite.set(t, forKey: tagsKey) } else { suite.removeObject(forKey: tagsKey) }
        }
        suite.removeObject(forKey: voiceKey)
        suite.removeObject(forKey: tagsKey)

        XCTAssertTrue(Defaults[.meetingVoiceprintLearningEnabled])
        XCTAssertFalse(Defaults[.labsMeetingTagsEnabled])

        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        XCTAssertTrue(settings.meetingVoiceprintLearningEnabled)
        XCTAssertFalse(settings.labsMeetingTagsEnabled)
    }
}
