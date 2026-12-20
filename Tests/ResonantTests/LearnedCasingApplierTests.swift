import Foundation
import XCTest
@testable import Resonant

final class LearnedCasingApplierTests: XCTestCase {

    func testAppliesLearnedWordCasing() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(["figma": "Figma"], to: "open the figma file"),
            "open the Figma file"
        )
    }

    func testEmptyCasingsLeaveTextUntouched() {
        XCTAssertEqual(
            LearnedCasingApplier.apply([:], to: "open the figma file"),
            "open the figma file"
        )
    }

    func testDoesNotRecaseDomainLeadingLabel() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(["substack": "Substack"], to: "visit substack.com today"),
            "visit substack.com today"
        )
    }

    func testDoesNotRecaseEmailLocalPartOrHandle() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(["figma": "Figma"], to: "mail figma@example.com or @figma"),
            "mail figma@example.com or @figma"
        )
    }

    func testLowercasePreferenceSkipsSentenceInitialPosition() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(["vim": "vim"], to: "I use Vim daily. Vim is fast."),
            "I use vim daily. Vim is fast."
        )
    }

    func testRecasesFullEmailAddress() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(
                ["john.doe@company.com": "John.Doe@Company.com"],
                to: "reach me at john.doe@company.com please"
            ),
            "reach me at John.Doe@Company.com please"
        )
    }

    func testEmailPreferenceWinsOverEmbeddedWordPreference() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(
                [
                    "john.doe@company.com": "John.Doe@Company.com",
                    "company": "COMPANY",
                ],
                to: "john.doe@company.com runs the company"
            ),
            "John.Doe@Company.com runs the COMPANY"
        )
    }

    func testMixedCaseBrandRestoresAtSentenceStartWhileAllLowercaseStillSkips() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(
                ["iphone": "iPhone"],
                to: "Iphone works well. iphone is fast."
            ),
            "iPhone works well. iPhone is fast."
        )
    }

    func testDoesNotRecasePortBearingBareAndMarkdownURLs() {
        XCTAssertEqual(
            LearnedCasingApplier.apply(
                ["acme": "Acme"],
                to: "Visit example.com:8443/acme or localhost:3000/acme or [Docs](example.com:8443/acme) for acme."
            ),
            "Visit example.com:8443/acme or localhost:3000/acme or [Docs](example.com:8443/acme) for Acme."
        )
    }

    func testBridgedNonASCIIMultiMatchPreservesURLsSafely() {
        let bridged = ("Café’s acme — acme works with https://example.com/acme and acme." as NSString) as String
        XCTAssertEqual(
            LearnedCasingApplier.apply(["acme": "Acme"], to: bridged),
            "Café’s Acme — Acme works with https://example.com/acme and Acme."
        )
    }

    func testDoesNotRecaseUnicodeIDNPunycodeOrIPv4PathsWhileCasingVersionStrings() {
        let input = "See bücher.de/acme über.de/acme?x=1 пример.рф/acme example.xn--p1ai/acme xn--bcher-kva.de/acme bücher.de./acme 127.0.0.1:8080/acme v1.2/acme foo/acme and acme."
        XCTAssertEqual(
            LearnedCasingApplier.apply(["acme": "Acme"], to: input),
            "See bücher.de/acme über.de/acme?x=1 пример.рф/acme example.xn--p1ai/acme xn--bcher-kva.de/acme bücher.de./acme 127.0.0.1:8080/acme v1.2/Acme foo/Acme and Acme."
        )
    }
}
