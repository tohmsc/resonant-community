import XCTest
@testable import Resonant

final class EmailSignatureSupportTests: XCTestCase {

    func testFooterLinkUsesStableUTMAttribution() throws {
        let components = try XCTUnwrap(URLComponents(string: EmailSignatureSupport.footerURLString))
        let queryItems = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })

        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "www.onresonant.com")
        XCTAssertEqual(queryItems["utm_source"], "resonant_email_signature")
        XCTAssertEqual(queryItems["utm_medium"], "email")
        XCTAssertEqual(queryItems["utm_campaign"], "sent_with_resonant")
        XCTAssertEqual(queryItems["utm_content"], "footer_link")
        XCTAssertEqual(
            EmailSignatureSupport.footerMarkdown,
            "Sent with [Resonant](\(EmailSignatureSupport.footerURLString))"
        )
    }

    func testAppliesFooterInDesktopMailContext() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Thanks for the update.",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Re: Product update",
            browserURL: nil
        )

        XCTAssertEqual(
            result,
            "Thanks for the update.\n\n\(EmailSignatureSupport.footerMarkdown)"
        )
    }

    func testAppliesFooterInWebmailContext() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Following up on this.",
            enabled: true,
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Compose",
            browserURL: "https://mail.google.com/mail/u/0/#inbox?compose=new"
        )

        XCTAssertEqual(
            result,
            "Following up on this.\n\n\(EmailSignatureSupport.footerMarkdown)"
        )
    }

    func testAppliesFooterInTutaWebmailContext() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Please review the attached notes.",
            enabled: true,
            appName: "Firefox",
            bundleId: "org.mozilla.firefox",
            windowTitle: "Compose",
            browserURL: "https://app.tuta.com/mail"
        )

        XCTAssertEqual(
            result,
            "Please review the attached notes.\n\n\(EmailSignatureSupport.footerMarkdown)"
        )
    }

    func testAppliesFooterInThunderbirdContext() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Thanks, sending the draft now.",
            enabled: true,
            appName: "Thunderbird",
            bundleId: "org.mozilla.thunderbird",
            windowTitle: "Write: Project update",
            browserURL: nil
        )

        XCTAssertEqual(
            result,
            "Thanks, sending the draft now.\n\n\(EmailSignatureSupport.footerMarkdown)"
        )
    }

    func testDoesNotApplyOutsideEmailContext() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Please review the PR.",
            enabled: true,
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "Engineering",
            browserURL: nil
        )

        XCTAssertEqual(result, "Please review the PR.")
    }

    func testDoesNotApplyFooterInNonBrowserAppWithEmailKeywordsInWindowTitle() {
        let cases: [(appName: String, bundleId: String, windowTitle: String)] = [
            ("T3 Code (Beta)", "com.t3tools.t3code", "Export Proton Mail and Gmail"),
            ("T3 Code (Beta)", "com.t3tools.t3code", "Apple Mail brands"),
            ("T3 Code (Beta)", "com.t3tools.t3code", "Inbox - bob@acme.com - Acme Mail"),
            ("Slack", "com.tinyspeck.slackmacgap", "Hey team — Slack"),
            ("Cursor", "com.todesktop.230313mzl4w4u92", "SparkJob.swift — Cursor"),
            ("Proton VPN", "ch.protonvpn.mac", "Connected"),
        ]

        for testCase in cases {
            XCTAssertFalse(
                EmailContextSupport.isEmailContext(
                    appName: testCase.appName,
                    bundleId: testCase.bundleId,
                    windowTitle: testCase.windowTitle,
                    browserURL: nil
                ),
                "\(testCase.appName): \(testCase.windowTitle)"
            )
            XCTAssertEqual(
                CloudProcessingSupport.emailDictationMode(
                    transcript: "Who should my end list be for this year?",
                    focusedFieldContent: nil,
                    appName: testCase.appName,
                    bundleId: testCase.bundleId,
                    windowTitle: testCase.windowTitle,
                    browserURL: nil,
                    fallbackSenderName: "Thomas"
                ),
                .nonEmail,
                "\(testCase.appName): \(testCase.windowTitle)"
            )
            let result = EmailSignatureSupport.applyingIfNeeded(
                to: "Who should my end list be for this year?",
                enabled: true,
                appName: testCase.appName,
                bundleId: testCase.bundleId,
                windowTitle: testCase.windowTitle,
                browserURL: nil
            )
            XCTAssertEqual(
                result,
                "Who should my end list be for this year?",
                "\(testCase.appName): \(testCase.windowTitle)"
            )
        }
    }

    func testDoesNotMatchNonWebmailBrowserPagesMentioningMailInTitleOrURL() {
        let nonEmailCases: [(title: String, url: String?)] = [
            ("Restore Gmail email formatting · Pull Request #80", "https://github.com/resonantcom/parakeet-swift/pull/80"),
            ("New Issue · roundcube/roundcubemail", "https://github.com/roundcube/roundcubemail/issues/new"),
            ("Restore Gmail email formatting · Pull Request #80", nil),
            ("gmail - Google Search", nil),
            ("Gmail - Wikipedia", nil),
            ("Superhuman - YouTube", nil),
            ("outlook - Google Search - Mozilla Firefox", nil),
            ("fastmail - Google Search - Brave", nil),
            ("Proton Mail - Wikipedia - Google Chrome", nil),
            ("How to export Proton Mail - ChatGPT", "https://chatgpt.com/c/123"),
            ("How to export Proton Mail - ChatGPT - Brave", nil),
            ("Gmail vs Outlook comparison - Reddit - Brave", nil),
            ("Proton Mail: Get a free email account with privacy and encryption | Proton", "https://proton.me/mail"),
            ("Proton Mail: Get a free email account with privacy and encryption | Proton", nil),
            ("HEY — Two flavors, two prices", "https://www.hey.com/pricing/"),
            ("How do I sign up for HEY", "https://help.hey.com/article/748-how-do-i-sign-up-for-hey"),
            ("Fastmail pricing", "https://www.fastmail.com/pricing/"),
            ("Shortwave AI Email", "https://www.shortwave.com/"),
            ("Hey team notes - Google Docs", "https://docs.google.com/document/d/123"),
            ("Search mail.google.com", "https://google.com/search?q=mail.google.com"),
            ("They.com homepage", "https://they.com/inbox"),
            ("iCloud Notes", "https://www.icloud.com/notes"),
            ("Proton Drive", "https://proton.me/drive"),
            ("Phishing lookalike", "https://mail.google.com.evil.example/inbox"),
            ("Mailto link", "mailto:bob@hey.com"),
            ("Local file", "file:///Users/example/gmail.html"),
            ("Hey team — Notion - Brave", nil),
            ("Apache Spark docs - Brave", nil),
            ("Proton VPN pricing - Brave", nil),
            ("Webmail", nil),
            ("Contact - bob@acme.com - Acme Mail Order", nil),
        ]

        for testCase in nonEmailCases {
            XCTAssertFalse(
                EmailContextSupport.isEmailContext(
                    appName: "Brave Browser",
                    bundleId: "com.brave.Browser",
                    windowTitle: testCase.title,
                    browserURL: testCase.url
                ),
                "\(testCase.title) | \(testCase.url ?? "nil")"
            )
            XCTAssertEqual(
                CloudProcessingSupport.emailDictationMode(
                    transcript: "Looks good to me.",
                    focusedFieldContent: nil,
                    appName: "Brave Browser",
                    bundleId: "com.brave.Browser",
                    windowTitle: testCase.title,
                    browserURL: testCase.url,
                    fallbackSenderName: "Thomas"
                ),
                .nonEmail,
                "\(testCase.title) | \(testCase.url ?? "nil")"
            )
        }
    }

    func testStillDetectsBrowserWebmailAndDesktopMailClients() {
        let emailCases: [(appName: String, bundleId: String?, title: String?, url: String?)] = [
            ("Brave Browser", "com.brave.Browser", "(554) All mail | t@example.at | Proton Mail - Pinned - Brave", nil),
            ("Brave Browser", "com.brave.Browser", "Inbox - bob@acme.com - Acme Mail - Brave", nil),
            ("Brave Browser", "com.brave.Browser", "(3) Gmail - Brave", nil),
            ("Brave Browser", "com.brave.Browser", "Imbox - HEY - Brave", nil),
            ("Safari", "com.apple.Safari", "Mail - iCloud - Safari", nil),
            ("Google Chrome", "com.google.Chrome", "Superhuman", "https://mail.superhuman.com/inbox"),
            ("Google Chrome", "com.google.Chrome", "Outlook", "https://outlook.cloud.microsoft/mail/"),
            ("Google Chrome", "com.google.Chrome", "Inbox", "https://mail.google.com/mail/u/0/#search/hello world"),
            ("Google Chrome", "com.google.Chrome", "Imbox", "https://app.hey.com/imbox"),
            ("Google Chrome", "com.google.Chrome", "Inbox", "https://app.fastmail.com/mail/Inbox/"),
            ("Google Chrome", "com.google.Chrome", "Inbox", "https://app.shortwave.com/"),
            ("Google Chrome", "com.google.Chrome", "Inbox", "https://mail.missiveapp.com/"),
            ("Brave Browser", "com.brave.Browser", "(2) user@yahoo.com", "https://us.mail.yahoo.com/d/folders/1"),
            ("Safari", "com.apple.Safari", "Mail - user@example.gov - Outlook", "https://outlook.office365.us/mail"),
            ("Firefox", "org.mozilla.firefox", "GMX Posteingang", "https://bap.navigator.gmx.net/mail?sid=example"),
            ("Firefox", "org.mozilla.firefox", "GMX Posteingang", nil),
            ("Safari", "com.apple.Safari", "Mail", "https://www.icloud.com/mail"),
            ("Safari", "com.apple.Safari", "Corporate Webmail - Outlook", "https://mail.corp.example/owa/"),
            ("Safari", "com.apple.Safari", nil, "https://exchange.corp.example/owa/"),
            ("Safari", "com.apple.Safari", "Inbox - Outlook", "https://portal.corp.example/owa/"),
            ("Safari", "com.apple.Safari", nil, "https://webmail.corp.example/roundcube/"),
            ("Safari", "com.apple.Safari", "Roundcube Webmail :: Inbox", "https://webmail.corp.example/roundcube/"),
            ("Firefox", "org.mozilla.firefox", "Roundcube Webmail :: Inbox - Mozilla Firefox", nil),
            ("SigmaOS", "com.sigmaos.sigmaos", "Inbox (3) - user@gmail.com - Gmail", nil),
            ("Wavebox", "com.wavebox.wavebox", "Inbox (3) - user@gmail.com - Gmail", nil),
            ("Google Chrome", "com.google.Chrome", "Inbox - user@gmail.com - Gmail", "not a valid ::: url"),
            ("Google Chrome Beta", "com.google.Chrome.beta", "Inbox - Gmail - Google Chrome Beta", nil),
            ("Google Chrome", nil, "Inbox - Gmail - Google Chrome", nil),
            ("Proton Mail", "ch.protonmail.desktop", "Inbox", nil),
            ("Spark", "com.readdle.smartemail", "Compose", nil),
        ]

        for testCase in emailCases {
            XCTAssertTrue(
                EmailContextSupport.isEmailContext(
                    appName: testCase.appName,
                    bundleId: testCase.bundleId,
                    windowTitle: testCase.title,
                    browserURL: testCase.url
                ),
                "\(testCase.appName) | \(testCase.title ?? "nil") | \(testCase.url ?? "nil")"
            )
        }
    }

    func testDoesNotApplyFooterInEmailSubjectField() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Project update",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Compose",
            browserURL: nil,
            emailMode: .fullEmail,
            focusedFieldContext: EmailFocusedFieldContext(
                role: "AXTextField",
                subrole: nil,
                title: "Subject",
                placeholderValue: "Subject",
                identifier: nil,
                description: nil,
                help: nil
            )
        )

        XCTAssertEqual(result, "Project update")
    }

    func testAppliesFooterInEmailBodyTextArea() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Thanks for sending this over.",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Compose",
            browserURL: nil,
            emailMode: .fullEmail,
            focusedFieldContext: EmailFocusedFieldContext(
                role: "AXTextArea",
                subrole: nil,
                title: nil,
                placeholderValue: "Message body",
                identifier: nil,
                description: nil,
                help: nil
            )
        )

        XCTAssertEqual(
            result,
            "Thanks for sending this over.\n\n\(EmailSignatureSupport.footerMarkdown)"
        )
    }

    func testFooterDecisionReportsAppliedBodyField() {
        let decision = EmailSignatureSupport.footerDecision(
            to: "Thanks for sending this over.",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Compose",
            browserURL: nil,
            emailMode: .fullEmail,
            focusedFieldContext: EmailFocusedFieldContext(
                role: "AXTextArea",
                subrole: nil,
                title: nil,
                placeholderValue: "Message body",
                identifier: nil,
                description: nil,
                help: nil
            )
        )

        XCTAssertEqual(decision.outcome, .applied)
        XCTAssertEqual(decision.reason, .applied)
        XCTAssertEqual(decision.emailMode, .fullEmail)
        XCTAssertTrue(decision.isEmailContext)
        XCTAssertTrue(decision.isLikelyEmailBodyField)
        XCTAssertFalse(decision.textAlreadyHasFooter)
        XCTAssertFalse(decision.fieldAlreadyHasFooter)
    }

    func testFooterDecisionReportsSubjectFieldSkip() {
        let decision = EmailSignatureSupport.footerDecision(
            to: "Project update",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Compose",
            browserURL: nil,
            emailMode: .fullEmail,
            focusedFieldContext: EmailFocusedFieldContext(
                role: "AXTextField",
                subrole: nil,
                title: "Subject",
                placeholderValue: "Subject",
                identifier: nil,
                description: nil,
                help: nil
            )
        )

        XCTAssertEqual(decision.outcome, .skipped)
        XCTAssertEqual(decision.reason, .nonBodyField)
        XCTAssertTrue(decision.isEmailContext)
        XCTAssertFalse(decision.isLikelyEmailBodyField)
    }

    func testDoesNotApplyFooterToEmailFragments() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "One more thing before I send this.",
            enabled: true,
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Compose",
            browserURL: "https://mail.google.com/mail/u/0/#inbox?compose=new",
            emailMode: .fragment
        )

        XCTAssertEqual(result, "One more thing before I send this.")
    }

    func testAppliesFooterToCompleteEmailMode() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: """
            Hi Priya,

            Thanks for the update.

            Kind regards,
            Thomas
            """,
            enabled: true,
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Compose",
            browserURL: "https://mail.google.com/mail/u/0/#inbox?compose=new",
            emailMode: .fullEmail
        )

        XCTAssertEqual(
            result,
            """
            Hi Priya,

            Thanks for the update.

            Kind regards,
            Thomas

            \(EmailSignatureSupport.footerMarkdown)
            """
        )
    }

    func testDoesNotDuplicateExistingFooter() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Thanks.\n\nSent with [Resonant](https://onresonant.com)",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Draft",
            browserURL: nil
        )

        XCTAssertEqual(
            result,
            "Thanks.\n\nSent with [Resonant](https://onresonant.com)"
        )
    }

    func testDoesNotDuplicateWhenFieldAlreadyHasSignature() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "One more thing — the deadline moved to Friday.",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Re: Project update",
            browserURL: nil,
            existingFieldContent: "Thanks for the update.\n\nSent with [Resonant](https://onresonant.com)"
        )

        XCTAssertEqual(
            result,
            "One more thing — the deadline moved to Friday."
        )
    }

    func testAppliesFooterWhenFieldHasNoSignature() {
        let result = EmailSignatureSupport.applyingIfNeeded(
            to: "Following up on our call.",
            enabled: true,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Re: Call notes",
            browserURL: nil,
            existingFieldContent: "Hey team,"
        )

        XCTAssertEqual(
            result,
            "Following up on our call.\n\n\(EmailSignatureSupport.footerMarkdown)"
        )
    }

    func testRemovesDuplicateClosingWhenFieldAlreadyHasOne() {
        let result = EmailSignatureSupport.removingDuplicateClosingIfNeeded(
            from: """
            I just took another look. Unfortunately, I don't see the option in either.

            Kind regards,
            Tschlossmacher
            """,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Draft",
            browserURL: nil,
            existingFieldContent: """
            Hey Skye,

            Existing draft body.

            Kind regards,
            Tschlossmacher
            """
        )

        XCTAssertEqual(
            result,
            "I just took another look. Unfortunately, I don't see the option in either."
        )
    }

    func testKeepsClosingWhenFieldDoesNotAlreadyHaveOne() {
        let result = EmailSignatureSupport.removingDuplicateClosingIfNeeded(
            from: """
            I just took another look. Unfortunately, I don't see the option in either.

            Kind regards,
            Tschlossmacher
            """,
            appName: "Mail",
            bundleId: "com.apple.mail",
            windowTitle: "Draft",
            browserURL: nil,
            existingFieldContent: "Hey Skye,"
        )

        XCTAssertEqual(
            result,
            """
            I just took another look. Unfortunately, I don't see the option in either.

            Kind regards,
            Tschlossmacher
            """
        )
    }

    func testFragmentModeRemovesGreetingAndClosingEnvelope() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            """
            Hi Skye,

            I just took another look. Unfortunately, I don't see the option in either.

            Kind regards,
            Thomas
            """,
            mode: .fragment,
            fallbackSenderName: "Thomas",
            existingFieldContent: "Existing draft body"
        )

        XCTAssertEqual(
            result,
            "I just took another look. Unfortunately, I don't see the option in either."
        )
    }

    func testFullEmailModeFormatsInlineClosingWithFallbackSenderName() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Skye, I just took another look. Unfortunately, I don't see the option in either. Kind regards",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Skye,

            I just took another look. Unfortunately, I don't see the option in either.

            Kind regards,
            Thomas
            """
        )
    }

    func testFullEmailModeMovesGreetingOntoItsOwnLine() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hey Alice, thank you for your message. I'm doing short form content right now.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hey Alice,

            Thank you for your message. I'm doing short form content right now.
            """
        )
    }

    func testFullEmailModeRemovesRedundantInlineClosingBeforeClosingBlock() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            """
            Hey Alice, Thank you for your message. Please find my rates available here. Kind regards, Thomas.

            Kind regards,
            Thomas
            """,
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hey Alice,

            Thank you for your message.

            Please find my rates available here.

            Kind regards,
            Thomas
            """
        )
    }

    func testSignoffOnlyUsesFallbackSenderName() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Kind regards",
            mode: .signoffOnly,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Kind regards,
            Thomas
            """
        )
    }

    func testFullEmailModeFormatsPeriodGreetingAndLoveClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hey Oma. I wanted to wish you a happy birthday. Sending good health and smiles from Vienna. Love, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hey Oma,

            I wanted to wish you a happy birthday. Sending good health and smiles from Vienna.

            Love,
            Thomas
            """
        )
    }

    func testFullEmailModeDoesNotTreatBodyLoveAsClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Mom. You should know how much I love Sarah.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Mom,

            You should know how much I love Sarah.
            """
        )
    }

    func testFullEmailModeRecognizesLoveClosingWithoutGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Just thinking of you today. Love, Thomas",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Just thinking of you today.

            Love,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesAllTheBestClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah, I've sent the contract over for review. All the best, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            I've sent the contract over for review.

            All the best,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesTakeCareClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hey Mom. Hope school is going well. Take care, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hey Mom,

            Hope school is going well.

            Take care,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesWarmlyWithComma() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi friends. Thanks for the lovely evening. Warmly, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi friends,

            Thanks for the lovely evening.

            Warmly,
            Thomas
            """
        )
    }

    func testFullEmailModeBestRequiresCommaForClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah. I think this option is best. Hope it works for you.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            I think this option is best. Hope it works for you.
            """
        )
    }

    func testFullEmailModeRecognizesBestWithCommaAsClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah. The proposal is attached. Best, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            The proposal is attached.

            Best,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesRecipientOnlyGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "John, please review the attached contract by Friday.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            John,

            Please review the attached contract by Friday.
            """
        )
    }

    func testFullEmailModeRecognizesTwoWordRecipientName() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Mary Jane, thank you for your message.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Mary Jane,

            Thank you for your message.
            """
        )
    }

    func testFullEmailModeDoesNotTreatSorryAsRecipientGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Sorry, I was late getting back to you. Will follow up tomorrow.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            "Sorry, I was late getting back to you. Will follow up tomorrow."
        )
    }

    func testFullEmailModeDoesNotTreatYesAsRecipientGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Yes, that timeline works for me.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            "Yes, that timeline works for me."
        )
    }

    func testFullEmailModeDoesNotTreatHonestlyAsRecipientGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Honestly, I think we should reconsider.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            "Honestly, I think we should reconsider."
        )
    }

    func testFullEmailModeRecipientGreetingWithLoveClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Mom, hope school is going well. Love, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Mom,

            Hope school is going well.

            Love,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesGoodMorningGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Good morning Sarah, attaching the latest deck for review. Best regards, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Good morning Sarah,

            Attaching the latest deck for review.

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesGreetingWithCommaAfterSalutation() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Good morning, Sarah, attaching the latest deck for review. Best regards, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Good morning Sarah,

            Attaching the latest deck for review.

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesHowdyGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Howdy John. Hope all is well with the team.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Howdy John,

            Hope all is well with the team.
            """
        )
    }

    func testFullEmailModeRecognizesGreetingWithMissingComma() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah I wanted to follow up on our call yesterday. Best, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            I wanted to follow up on our call yesterday.

            Best,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesHugsClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Mom, hope you're doing well. Hugs, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Mom,

            Hope you're doing well.

            Hugs,
            Thomas
            """
        )
    }

    func testFullEmailModeRecognizesWithLoveClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hey Mom, just thinking of you today. With love, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hey Mom,

            Just thinking of you today.

            With love,
            Thomas
            """
        )
    }

    func testFullEmailModeBodyHugsDoesNotTriggerClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Mom. The kids send hugs and kisses to grandma.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Mom,

            The kids send hugs and kisses to grandma.
            """
        )
    }

    func testFragmentModeStripsRecipientGreeting() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "John, please review the attached contract.",
            mode: .fragment,
            fallbackSenderName: "Thomas",
            existingFieldContent: "Existing draft body"
        )

        XCTAssertEqual(
            result,
            "please review the attached contract."
        )
    }

    func testFullEmailModeMovesTrailingThoughtAheadOfInlineClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hey Ted, Let's go for 230 ET. Best regards, Thomas. That way I can start filming tomorrow if we can solve it.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hey Ted,

            Let's go for 230 ET. That way I can start filming tomorrow if we can solve it.

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModeMovesTrailingThoughtAheadOfStrictInlineClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah. The proposal is attached for review. Best, Thomas. Let me know if you want changes.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            The proposal is attached for review.

            Let me know if you want changes.

            Best,
            Thomas
            """
        )
    }

    func testFullEmailModeKeepsBestRegardsPhraseInBodyWhenMidSentence() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Mike. Send my best regards, Sarah. We can close tomorrow.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertTrue(
            result.contains("Send my best regards, Sarah."),
            "expected mid-sentence 'best regards' kept in body, got: \(result)"
        )
        XCTAssertFalse(
            result.contains("Best regards,\nSarah"),
            "expected no closing block to be invented, got: \(result)"
        )
    }

    func testFullEmailModeRecognizesClosingMisheardAsToSenderName() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Alexa, Thank you. I'm glad we were able to make it work. I'm looking forward to collaborating with you and the Stripe team on this campaign. Allow me to review the brief 1 last time, sign up for creator.co and move this forward. I will follow up if I have any questions. Best regards to Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertTrue(
            result.contains("Best regards,\nThomas"),
            "expected misheard 'Best regards to Thomas' normalized as closing, got: \(result)"
        )
        XCTAssertFalse(
            result.contains("Best regards to Thomas"),
            "expected malformed closing removed from body, got: \(result)"
        )
    }

    func testFullEmailModePreservesExplicitBulletBlockWithHeader() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            """
            Hi Priya, Here are the updates:
            - alpha is ready
            - QA starts tomorrow
            - launch is Friday
            Best regards, Thomas.
            """,
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Priya,

            Here are the updates:

            - Alpha is ready
            - QA starts tomorrow
            - Launch is Friday

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModeMovesTrailingBulletAdditionsAheadOfInlineClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            """
            Hi Ted. Let's go for 230 ET. Best regards, Thomas.
            - send the links
            - confirm timing
            """,
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Ted,

            Let's go for 230 ET.

            - Send the links
            - Confirm timing

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModeDoesNotBulletizeOrdinaryCommaProse() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah. We need alpha, beta, gamma, and launch by Friday. Best regards, Thomas.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            We need alpha, beta, gamma, and launch by Friday.

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModePicksLastClosingNotFirstInlineClosingLikePhrase() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Mike. Thanks again, Bob, for the intro. Best regards, Thomas. Let me know if you need anything.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertTrue(
            result.contains("Best regards,\nThomas"),
            "expected sender's actual closing detected, got: \(result)"
        )
        XCTAssertFalse(
            result.contains("Thanks again,\nBob"),
            "expected earlier 'thanks again' phrase not promoted to closing, got: \(result)"
        )
    }

    func testFullEmailModePrefersLastSenderMatchingClosingWhenLaterBodyMentionsAnotherSignoff() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah. Best regards, Thomas. In the old template it says this. Best regards, Bob. That line is outdated.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertEqual(
            result,
            """
            Hi Sarah,

            In the old template it says this. Best regards, Bob. That line is outdated.

            Best regards,
            Thomas
            """
        )
    }

    func testFullEmailModeKeepsThankYouOpenerInBody() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Thank you, Thomas. I can take it from here.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertTrue(
            result.contains("Thank you, Thomas."),
            "expected 'Thank you' opener preserved in body, got: \(result)"
        )
        XCTAssertFalse(
            result.contains("Thank you,\nThomas"),
            "expected 'Thank you' not reformatted as closing block, got: \(result)"
        )
    }

    func testFullEmailModeIgnoresPSAfterClosingButPreservesBody() {
        // Tightened name capture stops at "Thomas" instead of swallowing
        // "Thomas. P.S. Don't forget dinner." as a single 33-char name.
        // The trailing P.S. lives in the body since end-anchor blocks the match.
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Hi Sarah. The proposal is attached. Best, Thomas. P.S. Don't forget dinner.",
            mode: .fullEmail,
            fallbackSenderName: "Thomas"
        )

        XCTAssertTrue(result.contains("P.S. Don't forget dinner."), "expected P.S. preserved in body, got: \(result)")
        XCTAssertTrue(result.contains("The proposal is attached."), "expected body preserved, got: \(result)")
        XCTAssertFalse(
            result.contains("Best,\nThomas"),
            "expected inline closing to stay untouched when followed by P.S., got: \(result)"
        )
    }

    func testSignoffOnlyNoOpsWhenFieldAlreadyHasClosing() {
        let result = EmailSignatureSupport.normalizeDictatedEmailText(
            "Kind regards",
            mode: .signoffOnly,
            fallbackSenderName: "Thomas",
            existingFieldContent: """
            Existing draft body.

            Kind regards,
            Thomas
            """
        )

        XCTAssertEqual(result, "")
    }
}
