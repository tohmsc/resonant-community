import XCTest
@testable import Resonant

final class BillingCheckoutURLBuilderTests: XCTestCase {
    func testCheckoutURLBuildsAppCheckoutContract() throws {
        let builder = BillingCheckoutURLBuilder(
            authBaseURL: try XCTUnwrap(URL(string: "https://www.onresonant.com")),
            callbackScheme: "resonantmac"
        )

        let url = try XCTUnwrap(builder.checkoutURL(
            plan: .yearly,
            source: .proTab,
            customerEmail: " user@example.com ",
            userID: " user_123 "
        ))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = queryDictionary(from: components)

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.onresonant.com")
        XCTAssertEqual(components.path, "/api/checkout")
        XCTAssertEqual(query["plan"], "yearly")
        XCTAssertEqual(query["source"], "pro_tab")
        XCTAssertEqual(query["client"], "mac_app")
        XCTAssertEqual(query["returnTo"], "resonantmac://billing/success")
        XCTAssertEqual(query["customerEmail"], "user@example.com")
        XCTAssertEqual(query["userId"], "user_123")
    }

    func testCheckoutURLOmitsBlankIdentityFields() throws {
        let builder = BillingCheckoutURLBuilder(
            authBaseURL: try XCTUnwrap(URL(string: "https://www.onresonant.com")),
            callbackScheme: "resonantmac-dev"
        )

        let url = try XCTUnwrap(builder.checkoutURL(
            plan: .monthly,
            source: .sidebarPlanCard,
            customerEmail: " ",
            userID: nil
        ))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = queryDictionary(from: components)

        XCTAssertEqual(query["plan"], "monthly")
        XCTAssertEqual(query["source"], "sidebar_plan_card")
        XCTAssertEqual(query["returnTo"], "resonantmac-dev://billing/success")
        XCTAssertNil(query["customerEmail"])
        XCTAssertNil(query["userId"])
    }

    func testCheckoutURLIncludesMarketingAttribution() throws {
        let builder = BillingCheckoutURLBuilder(
            authBaseURL: try XCTUnwrap(URL(string: "https://www.onresonant.com")),
            callbackScheme: "resonantmac"
        )

        let url = try XCTUnwrap(builder.checkoutURL(
            plan: .yearly,
            source: .proTab,
            customerEmail: nil,
            userID: nil,
            marketingAttributionQueryItems: [
                URLQueryItem(name: "marketing_attribution_id", value: "attr_123"),
                URLQueryItem(name: "initial_utm_source", value: "email"),
                URLQueryItem(name: "latest_utm_campaign", value: "welcome"),
                URLQueryItem(name: "latest_utm_medium", value: " ")
            ]
        ))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = queryDictionary(from: components)

        XCTAssertEqual(query["marketing_attribution_id"], "attr_123")
        XCTAssertEqual(query["initial_utm_source"], "email")
        XCTAssertEqual(query["latest_utm_campaign"], "welcome")
        XCTAssertNil(query["latest_utm_medium"])
    }

    func testReturnURLMatchingAndCheckoutIDParsing() throws {
        let url = try XCTUnwrap(URL(string: "resonantmac://billing/success?checkoutId=%20chk_123%20"))

        XCTAssertTrue(BillingCheckoutReturnURL.matches(url))
        XCTAssertEqual(BillingCheckoutReturnURL.checkoutID(in: url), "chk_123")
    }

    func testReturnURLIgnoresNonBillingHosts() throws {
        let url = try XCTUnwrap(URL(string: "resonantmac://auth/callback?checkoutId=chk_123"))

        XCTAssertFalse(BillingCheckoutReturnURL.matches(url))
        XCTAssertEqual(BillingCheckoutReturnURL.checkoutID(in: url), "chk_123")
    }

    private func queryDictionary(from components: URLComponents) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
    }
}
