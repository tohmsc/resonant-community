import Foundation

struct BillingCheckoutURLBuilder {
    let authBaseURL: URL
    let callbackScheme: String

    var accountBillingURL: URL {
        authBaseURL.appending(path: "account/billing")
    }

    func checkoutURL(
        plan: BillingCheckoutPlan,
        source: BillingPaywallSource,
        customerEmail: String?,
        userID: String?,
        marketingAttributionQueryItems: [URLQueryItem] = []
    ) -> URL? {
        var components = URLComponents(
            url: authBaseURL.appending(path: "api/checkout"),
            resolvingAgainstBaseURL: false
        )

        var queryItems = [
            URLQueryItem(name: "plan", value: plan.rawValue),
            URLQueryItem(name: "source", value: source.rawValue),
            URLQueryItem(name: "client", value: "mac_app"),
            URLQueryItem(name: "returnTo", value: "\(callbackScheme)://billing/success")
        ]

        if let customerEmail = normalized(customerEmail) {
            queryItems.append(URLQueryItem(name: "customerEmail", value: customerEmail))
        }

        if let userID = normalized(userID) {
            queryItems.append(URLQueryItem(name: "userId", value: userID))
        }
        queryItems.append(contentsOf: marketingAttributionQueryItems.filter { normalized($0.value) != nil })

        components?.queryItems = queryItems
        return components?.url
    }

    private func normalized(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

enum BillingCheckoutReturnURL {
    static let host = "billing"

    static func matches(_ url: URL) -> Bool {
        url.host == host
    }

    static func checkoutID(in url: URL) -> String? {
        queryItemValue(named: "checkoutId", in: url)
    }

    static func queryItemValue(named name: String, in url: URL) -> String? {
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == name })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
