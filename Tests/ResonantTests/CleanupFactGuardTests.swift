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

    func testRejectsInsertedNegationOnAffirmativeInput() {
        let affirmative = "please make sure to send the report to the whole team before the end of the day"
        for negated in [
            "Do not send the report.",
            "Don't send the report.",
            "Never send the report.",
            "No report.",
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: affirmative, result: negated),
                "negation-inserted",
                "Expected negation-inserted for '\(negated)'"
            )
        }
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "that's impossible this week",
            result: "That is not possible this week."
        ))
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
        for (original, result) in [
            ("send it Monday actually no Wednesday", "Send it Wednesday."),
            ("send it to tom wait no tim", "Send it to Tim."),
            ("Pay €500 on Monday, no wait, Tuesday.", "Pay €500 on Tuesday."),
            ("Please send 12, no wait, 14 copies to the printer.", "Please send 14 copies to the printer."),
            ("Meet at 3 pm actually no 4 pm.", "Meet at 4 pm."),
            ("That is not possible without approval.", "That's impossible without approval."),
            ("That's impossible without approval.", "That is not possible without approval."),
            ("Don't don't ship without review.", "Don't ship without review."),
            ("Do not ship on Monday, no wait, Tuesday.", "Do not ship on Tuesday."),
            ("Please review No\u{0301}mina before Friday.", "Please review Nómina before Friday."),
            ("Can you help me, no wait, can I help you?", "Can I help you?"),
        ] {
            XCTAssertNil(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "Expected self-correction to pass: \(original) -> \(result)"
            )
        }
    }

    func testRejectsNoWithoutWaitNounAndUnconsumedNegativePrepositionDrift() {
        for (original, result) in [
            ("No refunds are allowed after the deadline.", "Refunds are allowed after the deadline."),
            ("Please ship without review.", "Please ship with review."),
            ("There is no wait time for urgent appointments.", "There is a wait time for urgent appointments."),
            ("The clinic offers walk-ins, but no wait is guaranteed.", "The clinic offers walk-ins and a delay is guaranteed."),
            ("The clinic currently offers walk-ins, but no wait is guaranteed.", "The clinic offers walk-ins and a delay is guaranteed."),
            ("The clinic currently offers walk-ins. No wait is guaranteed.", "The clinic offers walk-ins. A delay is guaranteed."),
            ("Just to be clear about our policy, actually no refunds are allowed.", "Refunds are allowed."),
            ("The store offers exchanges, but sorry, no refunds.", "The store offers exchanges and refunds."),
            ("The store offers exchanges, but actually no refunds.", "The store offers exchanges and refunds."),
            ("Our store only offers exchanges, actually no refunds.", "Our store offers exchanges and refunds."),
            ("Wait, no refunds are allowed.", "Refunds are allowed."),
            ("Do not check the invoice against the contract.", "Check the invoice against the contract."),
            ("Do not ship on Monday, no wait, Tuesday.", "Ship on Tuesday."),
            ("Please do not ship the order without a final review.", "Please ship the order without a final review."),
            ("We should never skip tests and do not ship without review.", "Never skip tests and ship without review."),
            ("That is not possible without approval.", "That's impossible with approval."),
            ("Don't don't ship without review.", "Ship without review."),
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "negation-dropped",
                "Expected negation-dropped for: \(original) -> \(result)"
            )
        }

        for (original, result) in [
            ("Please check the invoice against the contract.", "Please do not check the invoice against the contract."),
            ("That's impossible; please send the invoice.", "That's impossible; please do not send the invoice."),
            ("Pay €500 on Monday, no wait, Tuesday.", "Do not pay €500 on Tuesday."),
            ("Please ship the order without a final review.", "Please do not ship the order without a final review."),
            ("We should never ship without review.", "We should never not ship without review."),
            ("Please review No\u{0301}mina before Friday.", "Please do not review Nómina before Friday."),
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "negation-inserted",
                "Expected negation-inserted for: \(original) -> \(result)"
            )
        }
    }

    func testRejectsMovedNegationBetweenClausesWhileAllowingReorderedOrNormalizedClauses() {
        for (original, result) in [
            ("We can ship today. We cannot bill today.", "We cannot ship today. We can bill today."),
            ("We can ship today, and we cannot bill today.", "We cannot ship today, and we can bill today."),
            ("We ship today. We do not bill today.", "We do not ship today. We bill today."),
            ("We'll ship today. We won't bill today.", "We won't ship today. We'll bill today."),
            ("That is not possible. We can ship today.", "That's impossible. We cannot ship today."),
            ("we can ship today we cannot bill today", "We cannot ship today. We can bill today."),
            ("We can ship today. We cannot bill today.", "We cannot ship today we can bill today."),
            ("we ship today we do not bill today", "We do not ship today. We bill today."),
            ("We can ship because we cannot wait.", "We cannot ship because we can wait."),
            ("We cannot ship until we can verify.", "We can ship until we cannot verify."),
            ("We can ship if we cannot delay.", "We cannot ship if we can delay."),
            ("We cannot ship unless we can verify.", "We can ship unless we cannot verify."),
            ("We can ship so we cannot cancel.", "We cannot ship so we can cancel."),
            ("We can ship or we cannot cancel.", "We cannot ship or we can cancel."),
            ("We cannot confirm we can ship today.", "We can confirm we cannot ship today."),
            ("We can't confirm we can ship today.", "We can confirm we can't ship today."),
            ("We cannot confirm we can ship today.", "We can confirm we can not ship today."),
            ("I don't think we will ship today.", "I think we won't ship today."),
            ("I did not say to cancel.", "I did say not to cancel."),
            ("We do not have to cancel.", "We have not to cancel."),
            ("Not everyone did come.", "Everyone did not come."),
            ("Not everyone can come.", "Everyone cannot come."),
            ("We cannot confirm we can ship today. Please send the invoice.", "We can confirm we cannot ship today. Send the invoice."),
            ("I did not say to cancel. Please send the invoice.", "I did say not to cancel. Send the invoice."),
            ("If approved, pay them. If denied, do not pay them. Please send the receipt.", "If approved, do not pay them. If denied, pay them. Send the receipt."),
            ("If approved, pay them. If denied, do not pay them. Please send the receipt.", "If approved do not pay them. If denied pay them. Send the receipt."),
            ("If approved, pay them. Please wait. If denied, do not pay them.", "If approved, do not pay them. Wait. If denied, pay them."),
            ("If approved, pay them. If denied, do not pay them.", "Do not pay them if approved. Pay them if denied."),
            ("If approved, pay them, and if denied, do not pay them.", "Do not pay them if approved, and pay them if denied."),
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "negation-moved",
                "Expected negation-moved for: \(original) -> \(result)"
            )
        }

        for (original, result) in [
            ("We can ship today. We cannot bill today.", "We cannot bill today. We can ship today."),
            ("We can ship today. We can't bill today.", "We can ship today. We cannot bill today."),
            ("We can ship today. We cannot bill today.", "We can ship today, and we cannot bill today."),
            ("That is not possible. We can ship today.", "That's impossible. We can ship today."),
            ("I don't, I don't think so.", "I don't think so."),
            ("we can ship today we cannot bill today", "We can ship today. We cannot bill today."),
            ("maybe not we can ship", "Maybe not. We can ship."),
            ("we can ship because we cannot wait", "We can ship because we cannot wait."),
            ("we cannot ship until we can verify", "We cannot ship until we can verify."),
            ("we can ship if we cannot delay", "We can ship if we cannot delay."),
            ("we can ship so we cannot cancel", "We can ship so we cannot cancel."),
            ("we can ship or we cannot cancel", "We can ship or we cannot cancel."),
            ("We cannot confirm we can ship today.", "We can't confirm we can ship today."),
            ("We cannot confirm we can ship today.", "We can not confirm we can ship today."),
            ("We won't ship today.", "We will not ship today."),
            ("We do not have time.", "We have no time."),
            ("We can't ship today.", "We can not ship today."),
            ("It isn't ready.", "It's not ready."),
            ("We have never seen it.", "We never have seen it."),
            ("We do not have time. Please send the invoice.", "We have no time. Send the invoice."),
            ("We can't ship today. Please send the invoice.", "We cannot ship today. Send the invoice."),
            ("If approved, pay them. If denied, do not pay them.", "If denied, do not pay them. If approved, pay them."),
            ("If approved, pay them. If denied, do not pay them. Please send the receipt.", "If approved, pay them. If denied, do not pay them. Send the receipt."),
            ("If approved, pay them. If denied, do not pay them.", "Pay them if approved. Do not pay them if denied."),
            ("If approved, pay them, and if denied, do not pay them.", "Pay them if approved, and do not pay them if denied."),
        ] {
            XCTAssertNil(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "Expected clause-preserving cleanup to pass: \(original) -> \(result)"
            )
        }
    }

    func testIgnoresTextWithoutNumbersOrNegation() {
        XCTAssertNil(CleanupFactGuard.rejectionReason(
            original: "um so lets meet tomorrow",
            result: "Let's meet tomorrow."
        ))
    }

    func testRejectsChangedOrDroppedConditionalClausesWhileAllowingEquivalentRewrites() {
        for (original, result) in [
            ("Release funds only after legal gives written approval.", "Release funds."),
            ("Please release the Q4 vendor funds only after legal gives written approval.", "Please release the Q4 vendor funds."),
            ("Ship the order unless the customer cancels.", "Ship the order."),
            ("Approve the transfer if the audit passes.", "Approve the transfer."),
            ("Email the customer unless the customer cancels.", "Email the customer."),
            ("Email the customer unless the customer cancels.", "Email the customer and the customer cancels."),
            ("Release funds only after legal gives written approval.", "Release funds. Legal gives written approval."),
            ("Please just go ahead and make sure to release the funds only after legal approval.", "Release funds before legal approval."),
            ("Release the funds only after legal approval.", "Release the funds only before legal approval."),
            ("Please release funds after approval.", "Release funds before approval."),
            ("Send the draft before legal approval.", "Send the draft after legal approval."),
            ("Email the customer unless the customer cancels.", "Email the customer if the customer cancels."),
            ("Approve the transfer if the audit passes.", "Approve the transfer unless the audit passes."),
            ("Wait until legal approves.", "Wait after legal approves."),
            ("Release the funds if approved.", "Release the funds unless approved."),
            ("Release the funds once approved.", "Release the funds before approved."),
            ("Release funds after legal approval. Ship goods after finance approval.", "Release funds after finance approval. Ship goods after legal approval."),
            ("Release funds after legal approval.", "Release funds after finance approval."),
            ("Release the funds only after legal approval, and notify finance.", "Release the funds, and notify finance after legal approval."),
            ("If approved, email them, and if denied, call them.", "Call them if approved, and email them if denied."),
            ("If anything changes, cancel the entire production rollout immediately.", "Cancel the entire production rollout immediately."),
            ("Once more tests pass, deploy the build.", "Deploy the build."),
            ("Pay Alice if approved. Notify Bob if denied.", "Notify Alice if approved. Pay Bob if denied."),
            ("Pay Alice Johnson if approved. Notify Bob Smith if denied.", "Notify Alice Johnson if approved. Pay Bob Smith if denied."),
            ("If approved pay Alice. If denied notify Bob.", "If approved notify Alice. If denied pay Bob."),
            ("If approved pay Alice. If denied notify Bob.", "If approved, notify Alice. If denied, pay Bob."),
            ("If approved pay Alice. If denied notify Bob.", "If approved pay Bob. If denied notify Alice."),
            ("If approved pay Alice. If denied notify Bob.", "Pay Alice if denied. Notify Bob if approved."),
            ("If approved, pay Alice immediately. If denied notify Bob.", "If approved, notify Alice immediately. If denied pay Bob."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor unless I say so."),
            ("Hold the payment until I say so.", "Hold the payment."),
            ("Do not send the invoice unless I tell you to.", "Do not send the invoice."),
            ("If approved pay Alice. If denied notify Bob.", "If approved or denied, pay Alice and notify Bob."),
            ("If approved pay Alice. If denied notify Bob.", "If approved or denied pay Alice and notify Bob."),
            ("If approved, pay Alice. If denied, notify Bob.", "If approved or denied, pay Alice and notify Bob."),
            ("Pay Alice if legal approved. Notify Bob if finance approved.", "Pay Alice and notify Bob if legal or finance approved."),
            ("If approved pay Mark. If denied pay Mary.", "If approved, pay Mary. If denied, pay Mark."),
            ("If approved, pay Mark. If denied, pay Mary.", "If approved, pay Mary. If denied, pay Mark."),
            ("If approved pay Mark. If denied pay Mark.", "If approved or denied pay Mark."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if we say so."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if you say so."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if I or we say so."),
            ("Do not send the invoice unless I tell you to.", "Do not send the invoice unless we tell you to."),
            ("If sales rise pay Alice. If sales fall notify Bob.", "If sales rise or fall pay Alice and notify Bob."),
            ("If sales rise pay Alice. If sales fall notify Bob.", "If sales rise or fall, pay Alice and notify Bob."),
            ("If sales rise pay Alice. If sales fall notify Bob.", "If sales, pay Alice and notify Bob."),
            ("Pay Mark if approved. Notify Mary about the decision.", "Pay Mary if approved. Notify Mark about the decision."),
            ("Send the invoice to Mark if approved. Notify Mary about the decision.", "Send the invoice to Mary if approved. Notify Mark about the decision."),
            ("If approved send the invoice to Mark. Notify Mary about the decision.", "If approved, send the invoice to Mary. Notify Mark about the decision."),
            ("Send the budget if Mark signs off. Notify Mary about the decision.", "Send the budget if Mary signs off. Notify Mark about the decision."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if you or I say so."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if I or you say so."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if you and I say so."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if I say so or if you say so."),
            ("Pay Alice if Mark approves. Notify Bob if Mark objects. Email Mary the decision.", "Pay Alice if Mary approves. Notify Bob if Mark objects. Email Mark the decision."),
            ("Email Mark if Mark approves. Notify Mary about the decision.", "Email Mark if Mary approves. Notify Mark about the decision."),
            ("Release the funds only if I approve.", "Release the funds only if you or I approve."),
            ("Release the funds only if I approve.", "Release the funds only if we approve."),
            ("Release the funds only if I approve.", "Release the funds only if approved."),
            ("Release the funds if I approve.", "Release the funds if you or I approve."),
            ("Release the funds only if I approve.", "Release the funds only if I approve or if you approve."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal or finance approve."),
            ("Release funds only if legal or finance approve.", "Release funds only if legal and finance approve."),
            ("Release funds only if legal, finance, and compliance approve.", "Release funds only if legal, finance, or compliance approve."),
            ("Release funds only if legal, finance, or compliance approve.", "Release funds only if legal, finance, and compliance approve."),
            ("If legal and finance approve pay Alice.", "If legal or finance approve, pay Alice."),
            ("If legal or finance approve pay Alice.", "If legal and finance approve, pay Alice."),
            ("Release the funds only if I'm happy with it.", "Release the funds only if we are happy with it."),
            ("Release the funds only if I approve.", "Release the funds only if I approve, or if you approve."),
            ("Release the funds only if legal approves.", "Release the funds only if legal approves, or if finance approves."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal and I approve."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal and Bob approve."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal approves."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal and they approve."),
            ("If I approve release the funds.", "If I approve, they release the funds."),
            ("If I approve, release the funds.", "If I approve, they release the funds."),
            ("Release funds only if I'm in.", "Release funds only if I'm out."),
            ("Release funds only if I'm in.", "Release funds only if we are in."),
            ("Release funds only if legal approves, and if finance approves.", "Release funds only if legal approves, or if finance approves."),
            ("Release funds only if legal approves and if finance approves.", "Release funds only if legal approves or if finance approves."),
            ("Release funds only if legal approves, or if finance approves.", "Release funds only if legal approves, and if finance approves."),
            ("Release funds only if legal approves and finance approves.", "Release funds only if finance approves."),
            ("Release funds only if legal approves and finance approves.", "Release funds only if legal approves."),
            ("Release funds only if legal approves and finance approves.", "Release funds only if Bob approves and finance approves."),
            ("They will release funds only if legal approves.", "Release funds only if legal approves."),
            ("If legal approves, they'll release funds.", "Release funds if legal approves."),
            ("When I get home I will send the report.", "When I get home, send the report."),
            ("let me know once deploy finishes", "Let them know once deploy finishes."),
            ("Release funds only if legal approves, or if finance approves.", "Release funds only if finance approves, and if legal approves."),
            ("Release funds only if legal approves, and if finance approves.", "Release funds only if finance approves, or if legal approves."),
            ("Release funds only if legal approves, and finance approves.", "Release funds only if legal approves."),
            ("Release funds only if legal approves, and finance approves.", "Release funds only if finance approves."),
            ("Release funds only if legal approves, and I approve.", "Release funds only if legal approves."),
            ("You should send the signed contract to Alex only if legal approves.", "Alex should send the signed contract to you only if legal approves."),
            ("Alex should send the signed contract to you only if legal approves.", "You should send the signed contract to Alex only if legal approves."),
            ("ill call once deploy finishes", "Call once deploy finishes."),
            ("Once deploy finishes, ill call.", "Once deploy finishes, call."),
            ("Stay home if you are ill.", "Stay home."),
            ("Release funds if legal approves. Ship goods if finance approves.", "Release funds if legal objects. Ship goods if finance approves."),
            ("Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.", "Email Alice only if phase 1 fails. Notify Bob only if phase 2 passes."),
            ("Release funds only if legal team approves. Ship goods only if finance team approves.", "Release funds only if legal team waits. Ship goods only if finance team approves."),
            ("Release funds only if legal approves.", "Release funds only if legal and finance approve."),
            ("Release funds only if legal approves.", "Release funds only if legal approves, and if finance approves."),
            ("Release funds only if legal approves.", "Release funds only if finance approves, and if legal approves."),
            ("Alex should send the signed contract to you and Sam only if legal approves.", "You and Sam should send the signed contract to Alex only if legal approves."),
            ("You should send the signed contract to Alex only if legal approves.", "Alex should send the signed contract to Sam and you only if legal approves."),
            ("Alex should send the signed contract to Sam and you only if legal approves.", "You should send the signed contract to Alex and Sam only if legal approves."),
            ("Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.", "Email Alice only if phase 2 passes. Notify Bob only if phase 1 passes."),
            ("Email Alice only if phase 1 security review passes. Notify Bob only if phase 2 security review passes.", "Email Alice only if phase 2 security review passes. Notify Bob only if phase 1 security review passes."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal approves, and ship goods if finance approves."),
            ("They will release funds only if legal and finance approve.", "They will release funds only if legal approves, and I will release funds if finance approves."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal, finance, and compliance approve."),
            ("Release funds only if legal and finance approve in writing.", "Release funds only if legal, finance, and compliance approve in writing."),
            ("I call Sam and you send the contract only if legal approves.", "I call Sam and send the contract only if legal approves."),
            ("I call Sam and you immediately send the contract only if legal approves.", "I call Sam and immediately send the contract only if legal approves."),
            ("Email Alice only if phase 1 passes.", "Email Alice only if phase 1 fails."),
            ("Email Alice only if phase one passes.", "Email Alice only if phase one fails."),
            ("Release funds only if legal and finance approve in writing.", "Release funds only if legal and compliance approve in writing."),
            ("Release funds if legal and finance approve in writing.", "Release funds if legal and compliance approve in writing."),
            ("Send the contract only if legal approves. Notify finance.", "Send the contract only if legal approves. Notify finance if legal approves."),
            ("Ship order 12 to London only if legal approves. Hold order 34 in Berlin.", "Ship order 34 to London only if legal approves. Hold order 12 in Berlin."),
            ("Ship order 12 only if legal approves.", "Hold order 12 only if legal approves."),
            ("Send the draft, scratch that, send the signed contract only if legal approves.", "Send the signed contract unless legal approves."),
            ("Send the draft, scratch that, send the signed contract only if legal approves.", "Send the signed contract."),
            ("Email Alice only if phase one passes. Notify Bob only if phase two passes.", "Email Alice only if phase 2 passes. Notify Bob only if phase 1 passes."),
            ("Email Alice only if phase one passes.", "Email Alice only if phase two passes."),
            ("Release the quarterly vendor funds or notify finance only if legal approves.", "Release the quarterly vendor funds only if legal approves. Notify finance only if legal approves."),
            ("Email Alice or notify Bob only if legal approves.", "Email Alice and notify Bob only if legal approves."),
            ("If legal approves, release the funds on Monday, I meant Tuesday.", "Unless legal approves, release the funds on Tuesday."),
            ("Book the clinic only if there is no wait time.", "Book the clinic unless there is no wait time."),
            ("Send the signed contract to Alice tomorrow.", "Send the signed contract to Alice tomorrow only if legal approves."),
            ("Send the signed contract to Alice tomorrow.", "Send the signed contract to Alice tomorrow if legal approves."),
            ("Release funds only if legal and the finance director approve.", "Release funds only if legal and the finance intern approve."),
            ("Email Alice and notify Bob only if legal and finance approve.", "Email Alice only if legal and finance approve. Notify Bob only if legal or finance approve."),
            ("If legal or finance approves email Alice and notify Bob.", "And if legal or finance approves, email Alice or notify Bob."),
            ("Set the discount to 25% only if legal approves.", "Set the discount to 25 only if legal approves."),
            ("Set the discount to 25 only if legal approves.", "Set the discount to 25% only if legal approves."),
            ("If legal approves, release the funds Monday, I meant next Tuesday morning.", "Release the funds next Tuesday morning."),
            ("Send the signed contract to Alice tomorrow.", "Send the signed contract to Alice tomorrow upon legal approval."),
            ("Release funds after Monday, I meant Tuesday.", "Release funds after Monday."),
            ("Release funds after Monday, I meant Tuesday.", "Release funds Tuesday."),
            ("Apply a 10% discount to 20 invoices only if legal approves.", "Apply a 20% discount to 10 invoices only if legal approves."),
            ("Release the funds upon approval. Archive the documents.", "Release the funds. Archive the documents upon approval."),
            ("Send the draft without attachments. Release funds only if legal approves.", "Send the draft. Release funds without attachments only if legal approves."),
            ("Ship only if stock is above 50 units.", "Ship only if stock is below 50 units."),
            ("Ship only if stock is over 50 units.", "Ship only if stock is under 50 units."),
            ("Ship only if stock is at least 50 units.", "Ship only if stock is at most 50 units."),
            ("Ship only if stock is above 50 units.", "Ship only if stock is 50 units."),
        ] {
            XCTAssertEqual(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "conditional-changed",
                "Expected conditional-changed for: \(original) -> \(result)"
            )
        }

        XCTAssertTrue(
            CleanupFactGuard.changesConditionalClause(
                original: "Pay twenty five dollars only if legal approves.",
                result: "Pay $35 only if legal approves."
            )
        )
        XCTAssertNotNil(
            CleanupFactGuard.rejectionReason(
                original: "Pay twenty five dollars only if legal approves.",
                result: "Pay $35 only if legal approves."
            )
        )
        XCTAssertTrue(
            CleanupFactGuard.changesConditionalClause(
                original: "Pay $25 only if legal approves. Pay €25 only if finance approves.",
                result: "Pay €25 only if legal approves. Pay $25 only if finance approves."
            )
        )
        XCTAssertNotNil(
            CleanupFactGuard.rejectionReason(
                original: "Pay $25 only if legal approves. Pay €25 only if finance approves.",
                result: "Pay €25 only if legal approves. Pay $25 only if finance approves."
            )
        )
        XCTAssertTrue(
            CleanupFactGuard.changesConditionalClause(
                original: "Pay $1,000 only if legal approves. Pay $2,000 only if finance approves.",
                result: "Pay $1,000 only if finance approves. Pay $2,000 only if legal approves."
            )
        )
        XCTAssertNotNil(
            CleanupFactGuard.rejectionReason(
                original: "Pay $1,000 only if legal approves. Pay $2,000 only if finance approves.",
                result: "Pay $1,000 only if finance approves. Pay $2,000 only if legal approves."
            )
        )
        XCTAssertTrue(
            CleanupFactGuard.changesConditionalClause(
                original: "Pay $10 for 20 seats only if legal approves.",
                result: "Pay $20 for 10 seats only if legal approves."
            )
        )
        XCTAssertNotNil(
            CleanupFactGuard.rejectionReason(
                original: "Pay $10 for 20 seats only if legal approves.",
                result: "Pay $20 for 10 seats only if legal approves."
            )
        )

        let polishedRejected = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "Release the funds only after legal approval.",
            result: "Release the funds only before legal approval.",
            profile: .default,
            polishLevel: .polished
        )
        XCTAssertFalse(polishedRejected.accepted)
        XCTAssertEqual(polishedRejected.reason, "conditional-changed")

        for (original, result) in [
            ("Release funds only after legal gives written approval.", "Release funds once legal approves in writing."),
            ("Please just go ahead and make sure to release the funds only after legal approval.", "Release funds once legal approves."),
            ("Please just go ahead and make sure to release the funds only after legal approval.", "Release funds after legal approval."),
            ("Release the funds only after legal approval, and notify finance.", "Once legal approves, release the funds, and notify finance."),
            ("Ship only if approved, scratch that, ship now.", "Ship now."),
            ("Email the customer unless the customer cancels.", "Email the customer unless they cancel."),
            ("Email the customer unless the customer cancels.", "Unless they cancel, email the customer."),
            ("Release the funds if approved.", "If approved, release the funds."),
            ("Release the funds once approved.", "Once approved, release the funds."),
            ("When I get home I will send the report.", "When I get home, I will send the report."),
            ("If approved, email them, and if denied, call them.", "Email them if approved, and call them if denied."),
            ("Release funds after legal approval. Ship goods after finance approval.", "Release funds once legal approves. Ship goods once finance approves."),
            ("um I just wanted to quickly let you know that we should probably ship the release tomorrow morning if possible", "We should ship the release tomorrow morning."),
            ("Let's review the budget once again.", "Let's review the budget."),
            ("What happens when you have multiple harnesses or different environments or your own local models and your own local harnesses?", "What happens when you have multiple harnesses, or different environments, or your own local models and your own local harnesses?"),
            ("Release funds after legal finance and compliance approve.", "Release funds after legal, finance, and compliance approve."),
            ("If anything, we should ship earlier.", "We should ship earlier."),
            ("If anything changes, cancel the entire production rollout immediately.", "Cancel the production rollout immediately if anything changes."),
            ("Pay Alice if approved. Notify Bob if approved.", "Pay Alice and notify Bob if approved."),
            ("Ask Doctor Smith if we should do um it or wait", "Ask Dr. Smith if we should do it or wait."),
            ("If approved pay Alice. If denied notify Bob.", "If approved, pay Alice. If denied, notify Bob."),
            ("If approved pay Alice. If denied notify Bob.", "Pay Alice if approved. Notify Bob if denied."),
            ("If approved pay Alice. If approved notify Bob.", "If approved, pay Alice. If approved, notify Bob."),
            ("If approved pay Alice. If approved notify Bob.", "If approved, pay Alice and notify Bob."),
            ("Release the full payment to the vendor only if I say so.", "Release the payment to the vendor only if I say so."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor if I say so."),
            ("Hold the payment until I say so.", "Hold the payment until I say so."),
            ("Bring an umbrella just in case.", "Bring an umbrella."),
            ("If approved pay Mark. If denied pay Mary.", "If approved, pay Mark. If denied, pay Mary."),
            ("Release the full payment to the vendor only if I say so.", "Release the full payment to the vendor only if I tell you so."),
            ("Do not send the invoice unless I tell you to.", "Do not send the invoice unless I tell you."),
            ("If sales rise pay Alice. If sales rise notify Bob.", "If sales rise, pay Alice and notify Bob."),
            ("Pay Mark if approved. Notify Mary about the decision.", "If approved, pay Mark. Notify Mary about the decision."),
            ("Pay Alice if Mark approves. Notify Bob if Mark objects. Email Mary the decision.", "If Mark approves, pay Alice. If Mark objects, notify Bob. Email Mary the decision."),
            ("Email Mark if Mark approves. Notify Mary about the decision.", "Email Mark if he approves. Notify Mary about the decision."),
            ("Release the funds only if I'm happy with it.", "Release the funds only if I am happy with it."),
            ("Release the funds only if I approve.", "Release the funds only if I tell you I approve."),
            ("If you go ahead and approve the budget, we can ship.", "If you approve the budget, we can ship."),
            ("When I get home I will send you the report.", "When I get home, I will send you the report."),
            ("Release funds only if I'm in.", "Release funds only if I am in."),
            ("Release funds only if I am in.", "Release funds only if I'm in."),
            ("Release funds only if legal and finance give written approval.", "Release funds only if legal and finance approve in writing."),
            ("Email finance and release funds only if legal and finance approve.", "Email finance and release funds only if legal and they approve."),
            ("let me know once deploy finishes", "Let me know once deploy finishes."),
            ("let me know when the next deploy window opens", "Let me know when the next deploy window opens."),
            ("let me know when deploy opens", "Let me know when deploy opens."),
            ("Need to check the logs before release.", "I need to check the logs before release."),
            ("Do you know how I can fix this configuration issue before release?", "How can I fix this configuration issue before release?"),
            ("Can you tell me how I can fix this configuration issue before release?", "How can I fix this configuration issue before release?"),
            ("Release funds only if legal approves and finance approves.", "Release funds only if legal and finance approve."),
            ("Release funds only if legal approves, and if finance approves.", "Release funds only if legal approves and if finance approves."),
            ("Release funds only if legal approves, or if finance approves.", "Release funds only if finance approves, or if legal approves."),
            ("They will release funds only if legal approves.", "Only if legal approves, they will release funds."),
            ("If legal approves, they'll release funds.", "They will release funds if legal approves."),
            ("Email finance and release funds only if legal approves and finance approves.", "Email finance and release funds only if legal approves and they approve."),
            ("Release funds only if legal approves, and if finance approves.", "Release funds only if finance approves, and if legal approves."),
            ("Release funds only if legal approves, and finance approves.", "Release funds only if legal and finance approve."),
            ("You should send the signed contract to Alex only if legal approves.", "Only if legal approves, you should send the signed contract to Alex."),
            ("ill call once deploy finishes", "I'll call once deploy finishes."),
            ("ill call once deploy finishes", "I will call once deploy finishes."),
            ("Once deploy finishes, ill call.", "Once deploy finishes, I'll call."),
            ("Stay home if you are ill.", "Stay home if you are ill."),
            ("Release funds if legal approves. Ship goods if finance approves.", "If legal approves, release funds. If finance approves, ship goods."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal approves, and if finance approves."),
            ("Alex should send the signed contract to you and Sam only if legal approves.", "Only if legal approves, Alex should send the signed contract to you and Sam."),
            ("Alex should send the signed contract to Sam and you only if legal approves.", "Only if legal approves, Alex should send the signed contract to Sam and you."),
            ("Send it to Sam and you will get the update once deploy finishes.", "Send it to Sam and you'll get the update once deploy finishes."),
            ("Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.", "If phase 1 passes, email Alice. If phase 2 passes, notify Bob."),
            ("Release funds only if legal and finance approve.", "Release funds only if legal approves, and release funds if finance approves."),
            ("Alex should send the signed contract to Sam and you by Friday only if legal approves.", "Only if legal approves, Alex should send the signed contract to Sam and you by Friday."),
            ("I call Sam and you send the contract only if legal approves.", "Only if legal approves, I call Sam and you send the contract."),
            ("Email Alice only if phase 1 passes.", "If phase 1 passes, email Alice."),
            ("Email Alice only if phase one passes. Notify Bob only if phase two passes.", "Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes."),
            ("Ship order 12 to London only if legal approves. Hold order 34 in Berlin.", "Only if legal approves, ship order 12 to London. Hold order 34 in Berlin."),
            ("Send the draft, scratch that, send the signed contract only if legal approves.", "Send the signed contract only if legal approves."),
            ("Release the quarterly vendor funds and notify finance only if legal approves.", "Release the quarterly vendor funds only if legal approves. Notify finance only if legal approves."),
            ("Pay twenty five dollars only if legal approves.", "Pay $25 only if legal approves."),
            ("If legal approves, release the funds on Monday, I meant Tuesday.", "If legal approves, release the funds on Tuesday."),
            ("Book the clinic only if there is no wait time.", "Only if there is no wait time, book the clinic."),
            ("Release funds only if legal and the finance director approve.", "Only if legal and the finance director approve, release funds."),
            ("Send the draft without attachments. Release funds only if legal approves.", "Send the draft without attachments. Only if legal approves, release funds."),
            ("Email Alice and notify Bob only if legal approves.", "Email Alice only if legal approves. Notify Bob only if legal approves."),
            ("Pay one thousand dollars only if legal approves.", "Pay $1,000 only if legal approves."),
            ("Set the discount to ten percent only if legal approves.", "Set the discount to 10% only if legal approves."),
            ("If legal approves, release the funds Monday, I meant next Tuesday morning.", "If legal approves, release the funds next Tuesday morning."),
            ("Send the signed contract upon receipt.", "Send the signed contract upon receipt."),
            ("Send the draft with no attachments.", "Send the draft without attachments."),
            ("If legal or finance approves email Alice and notify Bob.", "And if legal or finance approves, email Alice and notify Bob."),
            ("Release funds after Monday, I meant Tuesday.", "Release funds after Tuesday."),
            ("Apply a ten percent discount to twenty invoices only if legal approves.", "Apply a 10% discount to 20 invoices only if legal approves."),
            ("Release the funds upon approval. Archive the documents.", "Upon approval, release the funds. Archive the documents."),
            ("Ship only if stock is above 50 units.", "Ship only if stock is over 50 units."),
            ("Ship only if stock is above 50 units.", "Ship only if stock is > 50 units."),
            ("Ship only if stock is at least 50 units.", "Ship only if stock is >= 50 units."),
        ] {
            XCTAssertNil(
                CleanupFactGuard.rejectionReason(original: original, result: result),
                "Expected valid conditional cleanup to pass: \(original) -> \(result)"
            )
        }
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

    func testAcceptsUnpunctuatedSTTContractionsAndRunOnSplitsAndRejectsSemanticDrops() {
        let accepted: [(String, String)] = [
            ("i cant join tomorrow", "I can't join tomorrow"),
            ("i dont know yet", "I don't know yet."),
            ("We dont have time", "We have no time."),
            ("alright lets get this PR merged before standup", "Alright, let's get this PR merged before standup."),
            ("heres the corrected text please check the numbers before noon", "Here's the corrected text:\nPlease check the numbers before noon."),
            ("heres a draft lets review the final release notes carefully before noon", "Here's a draft. Let's review the final release notes carefully before noon."),
            ("whats the meeting time please review the deployment checklist carefully before tomorrow", "What's the meeting time? Please review the deployment checklist carefully before tomorrow."),
            ("I mean please review the deployment plan before Friday.", "I mean, please review the deployment plan before Friday."),
        ]
        for (raw, cand) in accepted {
            let outcome = CloudProcessingSupport.sanitizePostProcessingOutput(
                original: raw,
                result: cand
            )
            XCTAssertTrue(outcome.accepted, "Expected accept (\(outcome.reason ?? "nil")): \(raw) -> \(cand)")
        }

        let droppedNeg = CloudProcessingSupport.sanitizePostProcessingOutput(
            original: "i cant join tomorrow",
            result: "I can join tomorrow."
        )
        XCTAssertFalse(droppedNeg.accepted)
        XCTAssertEqual(droppedNeg.reason, "negation-dropped")

        let rejectedConditionals: [(String, String)] = [
            ("Ship the build and please notify customers before Friday.", "Ship the build. Please notify customers before Friday."),
            ("Block requests to delete backups if validation fails.", "Block requests. Delete backups if validation fails."),
            ("Block requests to delete backups before midnight.", "Block requests. Delete backups before midnight."),
            ("Here's a rule to block backups before midnight.", "Here's a rule. Block backups before midnight."),
            ("Here's a draft please check the numbers before noon", "Please check the numbers before noon. Here's a draft."),
            ("Here's how to make the cleanup script delete backups before midnight.", "Here's how to make the cleanup script. Delete backups before midnight."),
            ("Here's how to make the script delete backups before midnight.", "Here's how to make the script. Delete backups before midnight."),
            ("Here's a request for access to production before midnight.", "Here's a request. Access production before midnight."),
        ]
        for (raw, cand) in rejectedConditionals {
            let outcome = CloudProcessingSupport.sanitizePostProcessingOutput(
                original: raw,
                result: cand
            )
            XCTAssertFalse(outcome.accepted, "Expected reject: \(raw) -> \(cand)")
            XCTAssertEqual(outcome.reason, "conditional-changed", "\(raw) -> \(cand)")
        }
    }
}
