import XCTest
@testable import Resonant

/// Greetings and sign-offs as dictated into Gmail, run through the same mode
/// selection and local formatting the delivery pipeline uses. Several inputs
/// are real dictations that used to come out wrong.
final class EmailGreetingAndClosingTests: XCTestCase {
    private func formatted(_ transcript: String, draft: String? = nil) -> String {
        let mode = CloudProcessingSupport.emailDictationMode(
            transcript: transcript,
            focusedFieldContent: draft,
            appName: "Brave Browser",
            bundleId: "com.brave.Browser",
            windowTitle: "Inbox - thomas@supercenter.app - anyscrape Mail",
            browserURL: nil,
            fallbackSenderName: "Thomas"
        )
        return EmailSignatureSupport.normalizeDictatedEmailText(
            transcript,
            mode: mode,
            fallbackSenderName: "Thomas",
            existingFieldContent: draft
        )
    }

    // MARK: - Previously broken

    func testBareBestRegardsWithPeriodIsNotSplitIntoPhraseAndName() {
        XCTAssertEqual(
            formatted("Best regards.", draft: "Hi Martha,\n\nLooking forward to it."),
            "Best regards,\nThomas"
        )
    }

    func testGreetingWithCommaBeforeNameAndNothingElse() {
        XCTAssertEqual(formatted("Hi, Alexander."), "Hi Alexander,")
    }

    func testGermanClosingIsRecognizedWithoutComma() {
        XCTAssertEqual(
            formatted("Hi Renate, ich wollte nachfragen, wie die Invitations laufen und ob ich da helfen kann. Liebe Grüße, Thomas."),
            "Hi Renate,\n\nIch wollte nachfragen, wie die Invitations laufen und ob ich da helfen kann.\n\nLiebe Grüße\nThomas"
        )
    }

    func testShortClosingWithoutCommaBeforeSenderName() {
        XCTAssertEqual(
            formatted("Hi Andreas. No stress. I will send over a draft. Best Thomas."),
            "Hi Andreas,\n\nNo stress. I will send over a draft.\n\nBest,\nThomas"
        )
    }

    // MARK: - Greeting variety

    func testGreetingVariants() {
        let cases: [(String, String)] = [
            ("Dear Mr. Smith, thanks for your patience.", "Dear Mr. Smith,\n\nThanks for your patience."),
            ("Dear all, the agenda is attached.", "Dear all,\n\nThe agenda is attached."),
            ("Hello everyone, quick update below.", "Hello everyone,\n\nQuick update below."),
            ("Hi there, how are you?", "Hi there,\n\nHow are you?"),
            ("Hallo zusammen, kurzes Update zum Projekt.", "Hallo zusammen,\n\nKurzes Update zum Projekt."),
            ("Servus Martin, passt für mich.", "Servus Martin,\n\nPasst für mich."),
            ("Liebe Renate, danke für die Einladung.", "Liebe Renate,\n\nDanke für die Einladung."),
            ("Lieber Herr Huber, anbei die Unterlagen.", "Lieber Herr Huber,\n\nAnbei die Unterlagen."),
            ("Sehr geehrte Frau Dr. Müller, anbei das Angebot.", "Sehr geehrte Frau Dr. Müller,\n\nAnbei das Angebot."),
            ("Sehr geehrte Damen und Herren, anbei das Angebot.", "Sehr geehrte Damen und Herren,\n\nAnbei das Angebot."),
            ("Guten Morgen Jakob, wie besprochen die Folien.", "Guten Morgen Jakob,\n\nWie besprochen die Folien."),
            ("Hey Martha. Would you be available tomorrow?", "Hey Martha,\n\nWould you be available tomorrow?"),
            ("Hi Andreas thank you so much for sending this over.", "Hi Andreas,\n\nThank you so much for sending this over."),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(formatted(input), expected, input)
        }
    }

    func testGreetingDoesNotSwallowTheFirstSentence() {
        XCTAssertEqual(
            formatted("Hi, just checking in on the proposal."),
            "Hi,\n\nJust checking in on the proposal."
        )
        XCTAssertEqual(
            formatted("Hey, quick question about the invoice."),
            "Hey,\n\nQuick question about the invoice."
        )
    }

    // MARK: - Closing variety

    func testClosingVariants() {
        let body = "Hi Sarah, the slides are attached."
        let cases: [(String, String)] = [
            ("Warm regards, Thomas.", "Warm regards,\nThomas"),
            ("Kind regards", "Kind regards,\nThomas"),
            ("Thanks so much, Thomas", "Thanks so much,\nThomas"),
            ("Thanks, Thomas", "Thanks,\nThomas"),
            ("Have a great weekend, Thomas.", "Have a great weekend,\nThomas"),
            ("Cheers, Thomas", "Cheers,\nThomas"),
            ("Beste Grüße, Thomas", "Beste Grüße\nThomas"),
            ("Liebe Grüsse Thomas", "Liebe Grüsse\nThomas"),
            ("Mit freundlichen Grüßen Thomas", "Mit freundlichen Grüßen\nThomas"),
            ("Vielen Dank, Thomas", "Vielen Dank\nThomas"),
            ("Danke, Thomas.", "Danke\nThomas"),
            ("LG Thomas", "LG\nThomas"),
            ("BG Thomas", "BG\nThomas"),
        ]
        for (closing, expected) in cases {
            XCTAssertEqual(
                formatted("\(body) \(closing)"),
                "Hi Sarah,\n\nThe slides are attached.\n\n\(expected)",
                closing
            )
        }
    }

    func testBareAbbreviatedClosingAfterSentenceGetsSenderName() {
        XCTAssertEqual(
            formatted("Hey Lukas, die Folien sind angehängt. Bis bald. LG"),
            "Hey Lukas,\n\nDie Folien sind angehängt. Bis bald.\n\nLG\nThomas"
        )
    }

    func testThankYouInsideABodySentenceStaysBody() {
        XCTAssertEqual(
            formatted("Hi Mia, I wanted to say thank you."),
            "Hi Mia,\n\nI wanted to say thank you."
        )
        XCTAssertEqual(
            formatted("Hi Mia, the beta is the best."),
            "Hi Mia,\n\nThe beta is the best."
        )
    }

    func testSignoffOnlyDictationsIntoExistingDraft() {
        let draft = "Hi Martha,\n\nLooking forward to it."
        XCTAssertEqual(formatted("Liebe Grüße", draft: draft), "Liebe Grüße\nThomas")
        XCTAssertEqual(formatted("Warm regards.", draft: draft), "Warm regards,\nThomas")
        XCTAssertEqual(formatted("Best Thomas.", draft: draft), "Best,\nThomas")
        XCTAssertEqual(formatted("Have a great weekend!", draft: draft), "Have a great weekend,\nThomas")
    }

    func testPunctuatedMultilineClosingIsRemovedBeforeRendering() {
        let body = "Hi Sarah,\n\nThe slides are attached."
        for closing in ["Thanks!\nThomas", "Thanks.\nThomas", "Thanks,\nThomas", "Thanks\nThomas"] {
            let result = formatted("\(body)\n\n\(closing)")
            XCTAssertEqual(result, "\(body)\n\nThanks,\nThomas", closing)
            XCTAssertEqual(formatted(result), result, "Formatting should be idempotent")
        }
    }

    func testPunctuatedClosingIsRemovedFromFragmentsAndDuplicateSignoffs() {
        let body = "The slides are attached."
        let text = "\(body)\n\nThanks!\nThomas"
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(text, mode: .fragment, fallbackSenderName: "Thomas"),
            body
        )
        XCTAssertEqual(
            EmailSignatureSupport.removingDuplicateClosingIfNeeded(
                from: text, appName: "Mail", bundleId: "com.apple.mail", windowTitle: nil, browserURL: nil,
                existingFieldContent: "Earlier draft.\n\nThanks,\nThomas"
            ),
            body
        )
    }
}
