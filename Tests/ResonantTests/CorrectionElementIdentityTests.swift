import ApplicationServices
import XCTest
@testable import Resonant

final class CorrectionElementIdentityTests: XCTestCase {
    func testTransientWindowLookupDuringDeliveryPreservesMetadataEvidence() {
        let exact = element()
        XCTAssertEqual(CorrectionElementIdentity.deliveryEvidence(baseline: nil, settled: exact), .metadataOnly)
        XCTAssertEqual(CorrectionElementIdentity.deliveryEvidence(baseline: exact, settled: nil), .metadataOnly)
        XCTAssertEqual(CorrectionElementIdentity.deliveryEvidence(baseline: nil, settled: nil), .metadataOnly)
        XCTAssertEqual(CorrectionElementIdentity.deliveryEvidence(baseline: exact, settled: element()), .exact(exact))
        XCTAssertEqual(CorrectionElementIdentity.deliveryEvidence(baseline: exact, settled: element(window: 201)), .conflicting)
    }

    func testRecoveredWindowLookupStillRequiresStrictDeliveryMetadata() {
        let delivery = identity(identifier: "known-field")
        XCTAssertEqual(CorrectionTargetMatcher.match(
            delivery: delivery, observed: identity(element: element(), identifier: "known-field")
        ), .match)
        XCTAssertEqual(CorrectionTargetMatcher.match(
            delivery: delivery, observed: identity(element: element(), identifier: "other-field")
        ), .mismatch)
        XCTAssertEqual(CorrectionTargetMatcher.match(
            delivery: identity(), observed: identity(element: element())
        ), .insufficientEvidence)
        XCTAssertEqual(CorrectionTargetMatcher.insufficientEvidenceReason(
            delivery: identity(), observed: identity(element: element())
        ), .missingFallbackGeometry)
    }

    func testExactFieldAndWindowMatchWithoutOptionalAXMetadata() {
        // Separately created CF wrappers still refer to the same AX objects.
        let delivery = identity(element: element())
        let observed = identity(element: element())
        XCTAssertEqual(CorrectionTargetMatcher.match(delivery: delivery, observed: observed), .match)
        XCTAssertEqual(CorrectionTargetMatcher.match(delivery: identity(), observed: identity()), .insufficientEvidence)
    }

    func testDifferentFieldOrWindowOverridesEvenMatchingAXIdentifiers() {
        let delivery = identity(element: element(), identifier: "shared-id")
        for other in [element(field: 101), element(window: 201)] {
            XCTAssertEqual(CorrectionTargetMatcher.match(
                delivery: delivery, observed: identity(element: other, identifier: "shared-id")
            ), .mismatch)
        }
    }

    func testExactReferenceDoesNotBypassPrivacyOrProcessChecks() {
        let delivery = identity(element: element())
        let cases: [(CorrectionTargetIdentity, CorrectionTargetMatchResult)] = [
            (identity(element: element(), sensitive: true), .mismatch),
            (identity(element: element(), sensitive: nil), .insufficientEvidence),
            (identity(element: element(), pid: 99), .mismatch),
            (identity(element: element(), bundle: "other.app"), .mismatch),
            (identity(element: element(), role: nil), .insufficientEvidence),
            (identity(element: element(), role: "AXTextField"), .mismatch),
        ]
        for (observed, result) in cases {
            XCTAssertEqual(CorrectionTargetMatcher.match(delivery: delivery, observed: observed), result)
        }
        XCTAssertEqual(CorrectionTargetMatcher.match(
            delivery: identity(element: element(), identifier: "one"),
            observed: identity(element: element(), identifier: "two")
        ), .mismatch)
    }

    func testMissingRetainedReferenceCannotFallBackToReusedIdentifier() {
        let delivery = identity(element: element(), identifier: "shared-id")
        let observed = identity(identifier: "shared-id")
        XCTAssertEqual(CorrectionTargetMatcher.match(delivery: delivery, observed: observed), .insufficientEvidence)
        XCTAssertEqual(CorrectionTargetMatcher.insufficientEvidenceReason(
            delivery: delivery, observed: observed
        ), .missingElementReference)
    }

    func testDiagnosticsDistinguishMissingGeometryLabelsAndSensitivity() {
        let weak = identity()
        XCTAssertEqual(CorrectionTargetMatcher.insufficientEvidenceReason(delivery: weak, observed: weak), .missingFallbackGeometry)
        let labelsMissing = identity(subrole: "AXStandardTextArea", frame: "1:2:3:4")
        XCTAssertEqual(CorrectionTargetMatcher.insufficientEvidenceReason(
            delivery: labelsMissing, observed: labelsMissing
        ), .missingFallbackLabels)
        XCTAssertEqual(CorrectionTargetMatcher.insufficientEvidenceReason(
            delivery: identity(element: element()), observed: identity(element: element(), sensitive: nil)
        ), .unknownSensitivity)
        XCTAssertNil(CorrectionTargetMatcher.insufficientEvidenceReason(
            delivery: identity(element: element()), observed: identity(element: element())
        ))
    }

    private func element(field: pid_t = 100, window: pid_t = 200) -> CorrectionElementIdentity {
        CorrectionElementIdentity(element: AXUIElementCreateApplication(field), window: AXUIElementCreateApplication(window))
    }

    private func identity(
        element: CorrectionElementIdentity? = nil, identifier: String? = nil,
        sensitive: Bool? = false, pid: pid_t = 100, bundle: String = "test.editor",
        role: String? = "AXTextArea", subrole: String? = nil, frame: String? = nil
    ) -> CorrectionTargetIdentity {
        CorrectionTargetIdentity(
            processIdentifier: pid, bundleIdentifier: bundle, isSensitiveInput: sensitive,
            fingerprint: ContextTargetFingerprint(
                role: role, subrole: subrole, isSensitiveInput: sensitive,
                identifierToken: identifier, titleToken: nil, descriptionToken: nil,
                placeholderToken: nil, helpToken: nil, frameBucket: frame, selectedRangeBucket: nil
            ), elementIdentity: element
        )
    }
}
