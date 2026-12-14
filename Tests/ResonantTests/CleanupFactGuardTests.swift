import XCTest
@testable import Resonant

final class CleanupFactGuardTests: XCTestCase {
    func testRejectsChangedNumber() {
        XCTAssertEqual(
            CleanupFactGuard.rejectionReason(
                original: "send them 15 units by friday and confirm the order",
                result: "Send them 50 units by Friday and confirm the order."
            ),
            "number-changed"
        )
    }

    func testRejectsPartialValuesBoundaryMatchesAndMixedSpelledNumbers() {
        for (original, result) in [
            ("send 15 units", "send 5 units"),
            ("send 1 box and 5 crates", "send 15 boxes"),
            ("send one box of 15 units", "send one box of 5 units"),
            ("send 1.5 liters", "send 15 liters"),
            ("send 15 units and 15 spares", "send 15 units and spares"),
        ] {
            XCTAssertEqual(CleanupFactGuard.rejectionReason(original: original, result: result), "number-changed")
        }
    }

    func testAllowsRegroupedDigits() {
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "the budget is 1,500 dollars call 555 1234",
            result: "The budget is $1500. Call 555-1234."
        ))
    }

    func testSkipsNumberCheckWhenInputSpellsNumbersOut() {
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "we need fifteen of them",
            result: "We need 15 of them."
        ))
    }

    func testRejectsDroppedSoleNegation() {
        XCTAssertEqual(
            CleanupFactGuard.rejectionReason(
                original: "we should not ship this on friday",
                result: "We should ship this on Friday."
            ),
            "negation-dropped"
        )
    }

    func testAllowsDeduplicatedAndRewordedNegation() {
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "i don't i don't think that works",
            result: "I don't think that works."
        ))
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "that is not possible this week",
            result: "That's impossible this week."
        ))
    }

    func testIgnoresTextWithoutNumbersOrNegation() {
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "um so lets meet tomorrow",
            result: "Let's meet tomorrow."
        ))
    }

    // MARK: - Names

    func testRejectsNameReadAsOrdinaryWords() {
        for (original, result) in [
            ("we can't mention them or Oldendorf, though", "We can't mention them or Old end or, though."),
            ("I just spoke with Anthony from Oldendorf today", "I just spoke with Anthony from Old end orf today."),
            ("put the brand above Thomas Schlossmacher and Nick", "Put the brand above Thomas Sch loss mac her and Nick."),
            ("Ich glaube, Fragebogen sind gute Ideen", "Ich glaube, Frag ebo gen sind gute Ideen."),
            // Title-cased or joined by no-break spaces, after an honorific, possessive.
            ("send the report to Oldendorf today", "Send the report to Old End Or today."),
            ("send the report to Oldendorf today", "Send the report to Old\u{00A0}end\u{00A0}or today."),
            ("send the report to Mr. Schlossmacher today", "Send the report to Mr. Sch loss mac her today."),
            ("send Oldendorf's report today", "Send Old end or's report today."),
            // The speaker said the pieces once; the name became a second copy.
            ("tell Oldendorf to fix the old end or replace it", "Tell old end or to fix the old end or replace it."),
            // Quoted, after a colon, and with a stutter the cleanup removed.
            ("send it to 'Oldendorf' today", "Send it to 'Old end or' today."),
            ("send this to our client: Oldendorf today", "Send this to our client: Old end or today."),
            ("send it to Oldendorf Oldendorf today", "Send it to Old end or today."),
            // The same name ending one sentence and starting the next is two mentions.
            ("send the details to Oldendorf. Oldendorf has the background",
             "Send the details to Old end or. Oldendorf has the background."),
            // A one-letter edge piece is a split, not a re-spaced name.
            ("we opened it in Adobe today", "We opened it in a do be today."),
            ("send the deck to Alistair today", "Send the deck to a list air today."),
            ("I asked Carolina about the schedule", "I asked Carol inn a about the schedule."),
            ("send the report to Oldendorf today", "Send the report to Old endor f today."),
            // Phrases that span a sentence break were not said as a phrase.
            ("at the old end. Or ask Oldendorf", "At the old end, ask Old end or."),
            // Line starts other than a bare line feed.
            ("we spoke\r\nand Oldendorf agreed", "We spoke\r\nand Old end or agreed."),
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "name-split",
                result
            )
        }
    }

    func testAllowsNameKeptRespelledOrRecased() {
        for (original, result) in [
            ("we can't mention them or Oldendorf, though", "We can't mention them or Oldendorf, though."),
            ("send it to Oldendorf today", "Send it to Oldendorff today."),
            ("send it to Oldendorf today", "Send it to oldendorf today."),
        ] {
            XCTAssertNil(CleanupFactGuard.rejectionReason(original: original, result: result), result)
        }
    }

    func testAllowsSplitsThatAreNotNames() {
        for (original, result) in [
            // A fused name split back with each piece capitalized.
            ("we flew to Newyork last week", "We flew to New York last week."),
            // Sentence and line starts are capitalized for grammar.
            ("Alright let's go", "All right, let's go."),
            ("that works. Alright then", "That works. All right then."),
            ("first line\nAlright then", "First line\nAll right then."),
            // Lowercase words are not names.
            ("we do this everyday at noon", "We do this every day at noon."),
            // Short capitalized words are left to the other gates.
            ("ask Anna about it", "Ask an na about it."),
            // The speaker said the pieces as words too.
            ("is it Oldendorf or old end or", "Is it Oldendorf or old end or?"),
            ("ask Oldendorf about the old end or the new one", "Ask Oldendorf about the old end or the new one."),
            ("is it Oldendorf or old end or", "Is it old end or?"),
            // A name that stays put is not split by words next to it.
            ("give Peter um a call about the report", "Give Peter a call about the report."),
            ("I had a um nice chat with Alice today", "I had a nice chat with Alice today."),
            // Casing and spacing repaired together.
            ("we do this Everyday at noon", "We do this every day at noon."),
            ("we give Everyday a different theme", "We give every day a different theme."),
            ("we visit Newyork a lot", "We visit New York a lot."),
            ("we visited Sanfransisco last summer", "We visited San Francisco last summer."),
            ("I think it is Alright to send", "I think it is all right to send."),
            ("we visited Saltlakecity last summer", "We visited Salt Lake City last summer."),
            // Re-spacing next to a short word the speaker said.
            ("we need a Newyork office next year", "We need a New York office next year."),
            ("I stayed in Saltlakecity a few years ago", "I stayed in Salt Lake City a few years ago."),
            ("we opened in Newyork a year ago", "We opened in New York a year ago."),
            // Quoted, or with lowercase particles inside.
            ("we visited 'Saltlakecity' last summer", "We visited 'Salt Lake City' last summer."),
            ("we flew to Riodejaneiro last week", "We flew to Rio de Janeiro last week."),
            ("we use Bankofamerica for payroll", "We use Bank of America for payroll."),
            // A dropped or changed name, and an unrelated phrase elsewhere
            // that happens to spell it.
            ("tell Alina sorry I meant Sarah I'm in a meeting", "Tell Sarah I am in a meeting."),
            ("ask Doctor Smith if we should do um it or wait", "Ask Dr. Smith if we should do it or wait."),
            ("tell Tomas it looks good to um me as well", "Tell Tomás it looks good to me as well."),
            ("tell Sheila sorry I meant Sarah, she is in a meeting", "Tell Sarah, she's in a meeting."),
            ("tell Sheila, Sheila, she is in a meeting", "Tell Sheila, she's in a meeting."),
            // Said as a phrase once; a sentence break makes a second match.
            ("is it Oldendorf or old end or? That's the old end, um. Or maybe not",
             "Is it old end or? That's the old end. Or maybe not."),
            // Windows line ending before a capitalized line start.
            ("first line\r\nUptodate docs are required", "First line\r\nUp to date docs are required."),
            // A stutter the cleanup removed is not a lost name.
            ("give Peter Peter um a call", "Give Peter a call."),
            ("I had a um nice chat with Alice Alice today", "I had a nice chat with Alice today."),
        ] {
            XCTAssertNil(CleanupFactGuard.rejectionReason(original: original, result: result), result)
        }
    }

    func testCloudSanitizerFallsBackWhenCleanupSplitsName() {
        let original = "We can't mention mention them or Oldendorf, though. They're private."
        let sanitized = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: original,
            result: "We can't mention them or Old end or, though. They're private."
        )
        XCTAssertFalse(sanitized.accepted)
        XCTAssertEqual(sanitized.reason, "name-split")
        XCTAssertEqual(sanitized.text, original)
    }

    // MARK: - URL and Context Entity Leakage

    func testRejectsInventedURLsAndPathExpansionWhileAllowingSpokenDomains() {
        XCTAssertEqual(
            CleanupFactGuard.rejectionReason(
                original: "Let's meet tomorrow afternoon.",
                result: "Let's meet tomorrow afternoon at https://example.com/page."
            ),
            "url-inserted"
        )
        XCTAssertEqual(
            CleanupFactGuard.rejectionReason(
                original: "Check github.com later.",
                result: "Check github.com/org/repo/pull/123 later."
            ),
            "url-inserted"
        )
        XCTAssertEqual(
            CleanupFactGuard.rejectionReason(
                original: "Open example.com/foobar today.",
                result: "Open example.com/foo today."
            ),
            "url-inserted"
        )
        XCTAssertNil(
            CleanupFactGuard.rejectionReason(
                original: "Go to example dot com for details.",
                result: "Go to example.com for details."
            )
        )
        for leaked in [
            "Join us on zoom.us later.",
            "See the doc on notion.so tomorrow.",
            "Ping t.me/alice tomorrow.",
            "Watch youtu.be/abc later.",
            "Check linktr.ee/team today.",
            "Visit example.info now.",
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(
                    original: "Let's meet tomorrow afternoon.",
                    result: leaked
                ),
                "url-inserted",
                leaked
            )
        }
        XCTAssertNil(
            CleanupFactGuard.rejectionReason(
                original: "I went home.In the morning we met.",
                result: "I went home.In the morning we met."
            )
        )
    }

    func testRejectsUnspokenForbiddenContextEntityWhileAllowingNameSpellingAlignment() {
        XCTAssertEqual(
            CleanupFactGuard.rejectionReason(
                original: "Let's meet tomorrow afternoon.",
                result: "Let's meet tomorrow afternoon, Sarah Chen.",
                forbiddenContextTerms: ["Sarah Chen", "Chen"]
            ),
            "context-entity-inserted"
        )
        XCTAssertNil(
            CleanupFactGuard.rejectionReason(
                original: "Hey Nick, are you free?",
                result: "Hey Nik, are you free?",
                forbiddenContextTerms: ["Sarah Chen"]
            )
        )
    }

    // MARK: - Currencies

    func testRejectsCurrencySwapsAndInventedCurrencySymbols() {
        let cases: [(original: String, result: String)] = [
            // Euro converted to USD and bare numbers stamped with $ in mixed-currency planning
            // (matches the real post-ITN input where digits are identical and introducesNumber passes).
            (
                "Let's do some quick planning. Client A, €190,000. 15,000 of which is paid, 15,000 due in 2 weeks. Vendor B, 6,000 US dollar. Vendor C, 2,000 US dollar. Client D, €4,000.",
                "Let's do some quick planning. Client A, $190,000. $15,000 of which is paid, $15,000 due in 2 weeks. Vendor B, $6,000. Vendor C, $2,000. Client D, €4,000."
            ),
            // Bare amount turned into $ when the only mentioned currency is Euro.
            (
                "Remove 15% from the total and 2,000 for assistance in part 1. Everything should be converted back to Euro.",
                "Remove 15% from the total and $2,000 for assistance in part 1. Everything should be converted back to Euro."
            ),
            // Standalone "Euro" cannot back stamping € onto an unrelated bare number.
            (
                "Remove 15% from the total and 2,000 for assistance. Everything should be converted back to Euro.",
                "Remove 15% from the total and €2,000 for assistance. Everything should be converted back to Euro."
            ),
            // Cross-swap between two amounts with identical per-currency totals.
            (
                "Client A is €100,000 and Vendor B is $6,000.",
                "Client A is $100,000 and Vendor B is €6,000."
            ),
            // Direct single-amount currency swaps.
            ("It costs €50.", "It costs $50."),
            ("It costs £20.", "It costs $20."),
            ("It costs CHF 500.", "It costs €500."),
            ("It costs 500 yen.", "It costs 500 CNY."),
            ("It costs 50 pounds.", "It costs $50."),
            // Regional dollar qualifier stripped to bare $.
            ("The invoice is 50 Canadian dollars.", "The invoice is $50."),
            ("The invoice is 50 Australian dollars.", "The invoice is $50."),
            // Explicit currency dropped without self-correction.
            ("It costs €50.", "It costs 50."),
            ("Send $1,000 tomorrow.", "Send 1,000 tomorrow."),
            // Subunit cannot back a whole-unit dollar amount.
            ("Pricing is two cents per task.", "Pricing is $2 per task."),
            // Singular article in "a euro account" cannot back inventing €2,000.
            ("Pay two thousand into a euro account.", "Pay €2,000 into an account."),
            // "$10 - 20%" does not authorize turning 20% into $20.
            ("Discount is $10 - 20% off.", "Discount is $10 - $20 off."),
            // Whole units cannot silently become cents at face value (100x price drop).
            ("Shipping is 50 dollars per shipment.", "Shipping is 50 cents per shipment."),
            // Currencies cannot swap across payees even with identical amounts or spelled amounts.
            ("Paris office owes €500 and London office owes £500.", "Paris office owes £500 and London office owes €500."),
            ("Charge the client fifty euros and budget twenty dollars for delivery.", "Charge the client $50 and budget €20 for delivery."),
            // Bare comma after an invoice/reference number must not turn it into a price (even with "or").
            ("Please look at invoice 123, 50 dollars for delivery on Monday.", "Please look at invoice $123, $50 for delivery on Monday."),
            ("Please look at invoice 123, 40 or 50 dollars for delivery on Monday.", "Please look at invoice $123, $40 or $50 for delivery on Monday."),
            // Weight-context pounds cannot become GBP (even with "costs" in another subclause); payment-context pounds cannot lose their unit.
            ("The package weighs 180 pounds.", "The package weighs £180."),
            ("The package weighs 50 pounds and costs extra to ship.", "The package weighs £50 and costs extra to ship."),
            ("The contractor charges 50 pounds for each hour.", "The contractor charges 50 for each hour."),
            // Real CAD price in a server/upgrade sentence must not be treated as a software version.
            ("The upgrade is CAD 500 for the server.", "The upgrade is 500 for the server."),
            // Suffix dollar sign added to a bare number must be rejected.
            ("Pay 50 before Friday.", "Pay 50$ before Friday."),
            ("Pay 50 before Friday.", "Pay 50 $ before Friday."),
        ]

        for sample in cases {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: sample.original, result: sample.result),
                "currency-changed",
                "Expected currency-changed for: \(sample.result)"
            )
        }

        // Value, magnitude, decimal, and sign losses on the same currency (or adjacent quantities) must be rejected.
        let valueDriftCases: [(original: String, result: String)] = [
            ("Two cents per request.", "$0.99 per request."),
            ("The construction budget is $5 million.", "The construction budget is $5."),
            ("The budget is EUR 5 Millionen.", "The budget is EUR 5."),
            ("The account balance is -$500.", "The account balance is $500."),
            ("Pricing is between ten and twenty euros.", "Pricing is between €10 and €99."),
            ("API cost is $0.125 per request.", "API cost is $125 per request."),
            ("Shipping is $50 for two boxes.", "Shipping is $50 for 20 boxes."),
            ("We raised two point five million dollars.", "We raised $5,000,000."),
        ]
        for sample in valueDriftCases {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: sample.original, result: sample.result),
                "number-changed",
                "Expected number-changed for: \(sample.result)"
            )
        }
    }

    func testAllowsLegitimateCurrencyNormalizationAndNonCurrencyTerms() {
        let cases: [(original: String, result: String)] = [
            ("Client A, 190,000 euro. Vendor B, 6,000 US dollar.", "Client A, €190,000. Vendor B, $6,000."),
            ("Client A, 190,000 euro.", "Client A, 190,000 €."),
            ("Client A, 190,000 euro.", "Client A, EUR 190,000."),
            ("Vendor B, 6,000 US dollar.", "Vendor B, $6,000 USD."),
            ("The invoice is 50 Canadian dollars.", "The invoice is CA$50."),
            ("The invoice is 50 Canadian dollars.", "The invoice is $50 CAD."),
            ("The invoice is 50 Australian dollars.", "The invoice is $50 AUD."),
            ("We spend fifteen dollars a day.", "We spend $15 a day."),
            ("Revenue hit five million euros.", "Revenue hit €5,000,000."),
            ("The construction budget is $5 million.", "The construction budget is $5M."),
            ("The construction budget is $5 million.", "The construction budget is $5,000,000."),
            ("The account balance is -$500.", "The account balance is $-500."),
            ("The account balance is minus 500 dollars.", "The account balance is -$500."),
            ("Budget is 100k euros.", "Budget is €100k."),
            ("Pricing is 10 to 20 dollars.", "Pricing is $10 to $20."),
            ("Pricing is 10-20 dollars.", "Pricing is $10-$20."),
            ("Pricing is 10, 20, or 30 euros.", "Pricing is €10, €20, or €30."),
            ("Pricing is $10 to 20.", "Pricing is $10 to $20."),
            ("Pricing is between ten and twenty euros.", "Pricing is between €10 and €20."),
            ("We quoted two hundred and fifty dollars.", "We quoted $250."),
            ("We raised two point five million dollars.", "We raised $2,500,000."),
            ("Performance at two cents per task.", "Performance at $0.02 per task."),
            ("API cost is $0.125 per request.", "API cost is $0.125 per request."),
            ("Fee is 50 cents.", "Fee is $0.50."),
            ("Total is five dollars and fifty cents.", "Total is $5.50."),
            ("Total is 1.500,50 euros.", "Total is €1,500.50."),
            ("There is a 50-dollar fee.", "There is a $50 fee."),
            ("It costs 50 dollars.", "It costs 50 $."),
            ("It costs 50 dollars.", "It costs 50$."),
            ("It costs fifty kronor.", "It costs SEK 50."),
            ("It costs 50 pounds.", "It costs £50."),
            ("The contractor charges 50 pounds for each hour.", "The contractor charges £50 for each hour."),
            ("The package weighs 180 pounds.", "The package weighs 180 lbs."),
            ("The package weighs 50 pounds and costs extra to ship.", "The package weighs 50 lbs and costs extra to ship."),
            ("I weigh 180 pounds.", "I weigh 180 lbs."),
            ("It costs 500 yen.", "It costs ¥500."),
            ("It costs 500 yuan.", "It costs ¥500."),
            ("Pay in euros euros tomorrow.", "Pay in euros tomorrow."),
            ("One dollar a day.", "$1 a day."),
            ("The 12,000 tax is Canadian. The 3,000 is Euro.", "The 12,000 tax is Canadian. The 3,000 is Euro."),
            // Non-currency tech / version / English terms must never false-positive.
            ("Please upgrade the production server to PHP version 8 before shipping the module.", "Please upgrade the production server to PHP 8 before shipping the module."),
            ("Check $PATH and $HOME in PHP or CAD with SGD and TRY AGAIN.", "Check $PATH and $HOME in PHP or CAD with SGD and TRY AGAIN."),
            ("Don't pound the table or buck the trend.", "Do not pound the table or buck the trend."),
        ]

        for sample in cases {
            XCTAssertNil(
                CleanupFactGuard.rejectionReason(original: sample.original, result: sample.result),
                "Unexpected rejection for: \(sample.result)"
            )
        }
        XCTAssertFalse(CleanupFactGuard.changesCurrency(original: "A dollar a day.", result: "$1 a day."))
    }

    func testCurrencySelfCorrectionScopesAbandonedClausesOnly() {
        let validSpelled = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Charge them fifty euros, no wait, sixty dollars for the workshop.",
            result: "Charge them $60 for the workshop."
        )
        XCTAssertTrue(validSpelled.accepted, "Reason: \(validSpelled.reason ?? "nil")")

        let validDigits = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Charge them 50 euros, no wait, 60 dollars for the workshop.",
            result: "Charge them $60 for the workshop."
        )
        XCTAssertTrue(validDigits.accepted, "Reason: \(validDigits.reason ?? "nil")")

        // Same-sentence non-monetary self-correction must preserve the earlier currency.
        let sameSentenceDateCorrection = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Pay €500 on Monday, no wait, Tuesday.",
            result: "Pay €500 on Tuesday."
        )
        XCTAssertTrue(sameSentenceDateCorrection.accepted, "Reason: \(sameSentenceDateCorrection.reason ?? "nil")")

        // Keeping the abandoned currency from before "no wait" must be rejected.
        let keptAbandonedCurrency = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Charge them fifty euros, no wait, sixty dollars for the workshop.",
            result: "Charge them €60 for the workshop."
        )
        XCTAssertFalse(keptAbandonedCurrency.accepted)
        XCTAssertEqual(keptAbandonedCurrency.reason, "currency-changed")

        // An unrelated self-correction must not allow dropping an earlier sentence's currency.
        let unrelatedCorrection = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "The venue deposit is €500. Let's book Monday, no wait, Tuesday.",
            result: "The venue deposit is 500. Let's book Tuesday."
        )
        XCTAssertFalse(unrelatedCorrection.accepted)
        XCTAssertEqual(unrelatedCorrection.reason, "currency-changed")

        let swappedCorrection = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Charge them fifty euros, no wait, sixty euros for the workshop.",
            result: "Charge them $60 for the workshop."
        )
        XCTAssertFalse(swappedCorrection.accepted)
        XCTAssertEqual(swappedCorrection.reason, "currency-changed")
    }
}
