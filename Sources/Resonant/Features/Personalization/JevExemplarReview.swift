import Foundation

/// Rollout switch. Off makes no requests; shadow records decisions
/// without changing selection; filter admits only reviewed style examples.
enum JevExemplarReviewMode: String, Sendable {
    case off, shadow, filter

    static var configured: Self {
        resolve(
            environmentValue: ProcessInfo.processInfo.environment["RESONANT_JEV_EXEMPLAR_MODE"],
            bundleValue: Bundle.main.object(forInfoDictionaryKey: "ResonantJevExemplarMode") as? String
        )
    }
    static func resolve(environmentValue: String?, bundleValue: String?) -> Self {
        Self(rawValue: environmentValue ?? bundleValue ?? "off") ?? .off
    }
}

struct JevExemplarReviewEligibility {
    static func allowsRequest(
        mode: JevExemplarReviewMode, cloudEnabled: Bool, examplesConsent: Bool,
        hipaaMode: Bool, hasCloudAccess: Bool, signedIn: Bool
    ) -> Bool {
        mode != .off && cloudEnabled && examplesConsent && !hipaaMode && hasCloudAccess && signedIn
    }
}

struct JevExemplarReview: Codable, Sendable, Equatable {
    enum Category: String, Codable, Sendable {
        case formatting, phrasing, recognition, contentChange, uncertain
    }

    static let currentPolicyVersion = "exemplar-v2"
    let policyVersion: String
    let model: String
    let category: Category
    let confidence: Double
    let meaningPreserved: Double
    let reusableStyle: Double

    var acceptsStyleExample: Bool {
        policyVersion == Self.currentPolicyVersion
            && !model.isEmpty
            && [confidence, meaningPreserved, reusableStyle].allSatisfy { $0.isFinite && (0...1).contains($0) }
            && (category == .formatting || category == .phrasing)
            && confidence >= 0.9 && meaningPreserved >= 0.95 && reusableStyle >= 0.9
    }

    var json: String? {
        (try? JSONEncoder().encode(self)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func decode(_ json: String?) -> Self? {
        guard let data = json?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    /// Redacted facts cannot be compared reliably. Leave those examples
    /// unreviewed rather than mistaking two different facts for the same one.
    static func sanitizedInput(_ exemplar: DictationEditExemplar) -> DictationEditExemplar? {
        guard let safe = DictationEditExemplarSanitizer.sanitizedCandidate(exemplar),
              !safe.original.contains("[redacted-"), !safe.edited.contains("[redacted-") else { return nil }
        return safe
    }
}
