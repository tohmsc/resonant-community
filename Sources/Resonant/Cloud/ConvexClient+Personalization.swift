import Foundation

extension ConvexClient {
    private var canReviewDictationExemplars: Bool {
        JevExemplarReviewEligibility.allowsRequest(
            mode: JevExemplarReviewMode.configured,
            cloudEnabled: settings.cloudProcessingEnabled,
            examplesConsent: settings.cloudPersonalizationExamplesEnabled,
            hipaaMode: settings.hipaaMode,
            hasCloudAccess: canPerformCloudRequest(allowFreeUsage: false),
            signedIn: resolvedUserID != nil
        )
    }
    /// Background-only, with no raw transcript, window title, or screen text.
    /// Provider credentials and questions live on the authenticated backend.
    func reviewDictationExemplar(
        _ exemplar: DictationEditExemplar,
        surfaceKind: String
    ) async -> JevExemplarReview? {
        guard canReviewDictationExemplars,
              let userID = resolvedUserID,
              let safe = JevExemplarReview.sanitizedInput(exemplar) else { return nil }
        do {
            let review: JevExemplarReview? = try await request(
                type: .action,
                path: "jevPersonalization:reviewExemplar",
                args: [
                    "userId": userID,
                    "original": safe.original,
                    "edited": safe.edited,
                    "surfaceKind": surfaceKind,
                    "examplesConsent": true
                ],
                authorizationMode: .requiredConvexBearer,
                timeoutMs: 3_000
            )
            guard !Task.isCancelled,
                  resolvedUserID == userID,
                  canReviewDictationExemplars else { return nil }
            return review
        } catch {
            // An unavailable reviewer never blocks dictation or grants approval.
            // Do not log errors that might echo request text from a provider.
            return nil
        }
    }
}
