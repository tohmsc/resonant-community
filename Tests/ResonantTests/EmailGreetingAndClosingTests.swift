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

    func testProtonMailCompoundHolidayClosingFormatsCleanly() {
        let input = "Hey Elona, just wanted to close the loop with you. Everything worked out just fine. Appreciate your help here. Kind regards and have a great holiday season, Thomas."
        let mode = CloudProcessingSupport.emailDictationMode(
            transcript: input,
            focusedFieldContent: nil,
            appName: "Brave Browser",
            bundleId: "com.brave.Browser",
            windowTitle: "Proton Mail",
            browserURL: "https://mail.proton.me/u/0/inbox",
            fallbackSenderName: "Thomas"
        )
        XCTAssertEqual(mode, .fullEmail)
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(
                input,
                mode: mode,
                fallbackSenderName: "Thomas"
            ),
            """
            Hey Elona,

            Just wanted to close the loop with you. Everything worked out just fine. Appreciate your help here.

            Kind regards and have a great holiday season,
            Thomas
            """
        )
    }

    func testCompoundAndWishClosingVariants() {
        let body = "Hi Sarah, the slides are attached."
        let cases: [(String, String)] = [
            ("Kind regards, and have a great holiday season, Thomas.", "Kind regards, and have a great holiday season,\nThomas"),
            ("Have a great holiday season and kind regards, Thomas.", "Have a great holiday season and kind regards,\nThomas"),
            ("Merry Christmas and a happy new year, Thomas.", "Merry Christmas and a happy New Year,\nThomas"),
            ("Happy New Year, Thomas.", "Happy New Year,\nThomas"),
            ("Wishing you a bright 2027, Thomas.", "Wishing you a bright 2027,\nThomas"),
            ("Liebe Grüße und schöne Feiertage, Thomas.", "Liebe Grüße und schöne Feiertage\nThomas"),
            ("Saludos y muchas gracias, Tomás.", "Saludos y muchas gracias,\nTomás"),
        ]
        for (closing, expected) in cases {
            XCTAssertEqual(
                formatted("\(body) \(closing)"),
                "Hi Sarah,\n\nThe slides are attached.\n\n\(expected)",
                closing
            )
        }
    }

    func testStructuralClosingGuardsAvoidFalsePositives() {
        // When greeting recipient matches fallback sender name, Tier 3 must not
        // misinterpret a sentence ending in ", Thomas." as a sign-off.
        let selfAddressed = "Hi Thomas, wishing you the best outcome, Thomas."
        XCTAssertEqual(
            formatted(selfAddressed),
            "Hi Thomas,\n\nWishing you the best outcome, Thomas."
        )

        // Ordinary sentence starting with "All" must not trigger Tier 3.
        let nonClosing = "Hi Sarah. All the files are ready, Thomas."
        XCTAssertEqual(
            formatted(nonClosing),
            "Hi Sarah,\n\nAll the files are ready, Thomas."
        )

        // Mid-sentence wishes and recipient echoes stay in the body.
        XCTAssertEqual(
            formatted("Hi Sarah. I wish you happy holidays, Sarah."),
            "Hi Sarah,\n\nI wish you happy holidays, Sarah."
        )
        XCTAssertEqual(
            formatted("Hi Thomas. We need to stay safe, Thomas."),
            "Hi Thomas,\n\nWe need to stay safe, Thomas."
        )

        // A postscript tail prevents terminal extraction from duplicating a closing.
        XCTAssertEqual(
            formatted("Hi Sarah. Kind regards and have a great holiday season, Thomas. P.S. See you soon."),
            "Hi Sarah,\n\nKind regards and have a great holiday season, Thomas. P.S. See you soon."
        )

        // Calendar words must not be promoted to sender names unless they match the known sender.
        XCTAssertEqual(
            formatted("Hi Sarah, see you at the conference. Have a great time Friday."),
            "Hi Sarah,\n\nSee you at the conference. Have a great time Friday."
        )
        XCTAssertFalse(
            EmailSignatureSupport.isSignoffOnlyTranscript("Have a great time Friday.", fallbackSenderName: "Thomas")
        )
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(
                "Hi Sarah. Best regards, April.",
                mode: .fullEmail,
                fallbackSenderName: "April"
            ),
            "Hi Sarah,\n\nBest regards,\nApril"
        )
        let aprilFormatted = "Hi Sarah.\n\nBest regards,\nApril"
        XCTAssertTrue(EmailSignatureSupport.hasTrailingClosing(aprilFormatted, fallbackSenderName: "April"))
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                aprilFormatted,
                policy: StylePolicy(openingCase: .sentenceCase, trailingPeriod: .require),
                autoPunctuationEnabled: true,
                preserveEmailClosing: true,
                fallbackSenderName: "April"
            ),
            aprilFormatted
        )
        XCTAssertFalse(EmailSignatureSupport.containsClosingCue("Have a look at Project Phoenix."))

        // Duplicate closing removal must not delete dictated instructions.
        let instruction = "The contract is ready.\n\nTalk to our account manager,\nAlex Smith."
        XCTAssertEqual(
            EmailSignatureSupport.removingDuplicateClosingIfNeeded(
                from: instruction,
                appName: "Brave Browser",
                bundleId: "com.brave.Browser",
                windowTitle: "Proton Mail",
                browserURL: "https://mail.proton.me/u/0/inbox",
                existingFieldContent: "Best regards,\nThomas",
                fallbackSenderName: "Thomas"
            ),
            instruction
        )
        XCTAssertEqual(
            formatted("Hi Sarah, the slides are attached. Happy holidays and best wishes, Thomas."),
            "Hi Sarah,\n\nThe slides are attached.\n\nHappy holidays and best wishes,\nThomas"
        )
        XCTAssertEqual(
            CloudProcessingSupport.emailDictationMode(
                transcript: "The contract is ready. Best regards, April.",
                focusedFieldContent: "Existing draft body",
                appName: "Brave Browser",
                bundleId: "com.brave.Browser",
                windowTitle: "Proton Mail",
                browserURL: "https://mail.proton.me/u/0/inbox",
                fallbackSenderName: "April"
            ),
            .fullEmail
        )
    }

    func testFragmentNormalizationDoesNotDeleteWishProse() {
        let input = "The date is confirmed.\n\nSee you soon at the office."
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(
                input,
                mode: .fragment,
                fallbackSenderName: "Thomas"
            ),
            input
        )
        let fridayProse = "The date is confirmed.\n\nHave a great time Friday."
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(
                fridayProse,
                mode: .fragment,
                fallbackSenderName: "Thomas"
            ),
            fridayProse
        )
        let directions = "The route is confirmed.\n\nTake the next exit,\nMain Street."
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(
                directions,
                mode: .fragment,
                fallbackSenderName: "Thomas"
            ),
            directions
        )
        XCTAssertEqual(
            EmailSignatureSupport.normalizeDictatedEmailText(
                "The date is confirmed.\n\nKind regards, Thomas.",
                mode: .fragment,
                fallbackSenderName: "Thomas"
            ),
            "The date is confirmed."
        )
    }

    func testGermanGreetingsDoNotCollideWithWishClosings() {
        XCTAssertTrue(EmailSignatureSupport.isStandaloneGreeting("Guten Morgen, Thomas."))
        XCTAssertFalse(EmailSignatureSupport.isSignoffOnlyTranscript("Guten Morgen, Thomas.", fallbackSenderName: "Thomas"))
        XCTAssertEqual(formatted("Guten Morgen, Thomas."), "Guten Morgen Thomas,")
        XCTAssertEqual(
            formatted("Hi Renate, bis morgen. Schönen Tag, Thomas."),
            "Hi Renate,\n\nBis morgen.\n\nSchönen Tag\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Renate, ich schaue rein. Bis morgen, Thomas."),
            "Hi Renate,\n\nIch schaue rein.\n\nBis morgen\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Sarah, the slides are attached. Have a great rest of your day, Thomas."),
            "Hi Sarah,\n\nThe slides are attached.\n\nHave a great rest of your day,\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Renate, einen schönen Rest der Woche, Thomas."),
            "Hi Renate,\n\nEinen schönen Rest der Woche\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Renate, alles Gute, Thomas."),
            "Hi Renate,\n\nAlles Gute\nThomas"
        )
        XCTAssertEqual(
            formatted("Liebe Anna,\nVielen Dank!"),
            "Liebe Anna,\n\nVielen Dank!"
        )
        XCTAssertEqual(
            formatted("Hi Renate, liebe Grüße aus Berlin, Thomas."),
            "Hi Renate,\n\nLiebe Grüße aus Berlin\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Renate, liebe Grüße, Thomas."),
            "Hi Renate,\n\nLiebe Grüße\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Sarah. Wishing you a great trip to Zurich, Thomas."),
            "Hi Sarah,\n\nWishing you a great trip to Zurich,\nThomas"
        )
        XCTAssertEqual(
            formatted("Hi Sarah. Have a great Rest of your day, Thomas."),
            "Hi Sarah,\n\nHave a great rest of your day,\nThomas"
        )
    }

    func testParticleAndTypographicApostropheSenderNamesPreserveClosingWithoutPeriod() {
        let policy = StylePolicy(openingCase: .sentenceCase, trailingPeriod: .require)
        for sample in [
            "Hi Sarah.\n\nBest regards,\nThomas van Dijk",
            "Hi Sarah.\n\nBest regards,\nSean O’Connor",
            "Hi Sarah.\n\nBest regards,\nÉlodie van der Meer",
        ] {
            XCTAssertTrue(EmailSignatureSupport.hasTrailingClosing(sample), sample)
            XCTAssertEqual(
                WritingStyleRuleEngine.applyDeterministicFormatting(
                    sample,
                    policy: policy,
                    autoPunctuationEnabled: true,
                    preserveEmailClosing: true
                ),
                sample,
                sample
            )
        }
    }

    func testPreservesAlreadyFormattedCreativeClosingBlock() {
        let llmFormatted = """
        Hey Elona,

        Everything worked out just fine.

        Kind regards and wishing you a bright 2027,
        Thomas
        """
        XCTAssertEqual(formatted(llmFormatted), llmFormatted)
    }

    func testCompoundSignoffOnlyIntoExistingDraft() {
        let draft = "Hey Elona,\n\nEverything worked out."
        XCTAssertEqual(
            formatted("Kind regards and have a great holiday season", draft: draft),
            "Kind regards and have a great holiday season,\nThomas"
        )
        XCTAssertEqual(
            formatted("Kind regards and wishing you a bright 2027, Thomas.", draft: draft),
            "Kind regards and wishing you a bright 2027,\nThomas"
        )
        XCTAssertEqual(
            formatted("Wishing you a bright 2027, Thomas.", draft: draft),
            "Wishing you a bright 2027,\nThomas"
        )
    }
}
