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
}
