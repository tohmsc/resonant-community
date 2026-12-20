import XCTest
@testable import Resonant

final class ScreenNameSpellingRepairTests: XCTestCase {
    func testAlignsSoundAlikeNameWithWindowTitleSpelling() {
        let packet = slackPacket(windowTitle: "Nik Patel (DM) - Acme - Slack")

        let cases = [
            ("I'll sync with Nick tomorrow.", "I'll sync with Nik tomorrow."),
            ("Can you loop in Nick Patel?", "Can you loop in Nik Patel?"),
            ("That was Nick's idea.", "That was Nik's idea."),
            ("Hey Nick, quick question.", "Hey Nik, quick question."),
            ("Nick, can you review this?", "Nik, can you review this?"),
            ("Nick Patel will join.", "Nik Patel will join."),
            ("Thanks Nick", "Thanks Nik"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(
                ContextualEntityRepair.repair(input, using: packet).text,
                expected,
                input
            )
        }
    }

    func testCoversCommonSameSoundSpellingVariants() {
        let pairs = [
            ("John", "Jon"), ("Sara", "Sarah"), ("Katy", "Katie"),
            ("Stephen", "Steven"), ("Catherine", "Katherine"), ("Eric", "Erik"),
            ("Bryan", "Brian"), ("Mark", "Marc"), ("Matthew", "Mathew"),
        ]
        for (spoken, screen) in pairs {
            let packet = slackPacket(windowTitle: "\(screen) Lindqvist (DM) - Acme - Slack")
            XCTAssertEqual(
                ContextualEntityRepair.repair("I talked to \(spoken) today", using: packet).text,
                "I talked to \(screen) today",
                "\(spoken) → \(screen)"
            )
        }
    }

    func testLeavesDifferentSoundingNamesAlone() {
        for (spoken, screen) in [("Dan", "Don"), ("Tim", "Tom"), ("Jan", "Jen"), ("Kristen", "Kirsten"), ("Hanri", "Henri")] {
            let packet = slackPacket(windowTitle: "\(screen) Lindqvist (DM) - Acme - Slack")
            let text = "I talked to \(spoken) today"
            XCTAssertEqual(
                ContextualEntityRepair.repair(text, using: packet).text,
                text,
                "\(spoken) vs \(screen)"
            )
        }
        let nickPacket = slackPacket(windowTitle: "Nick Lindqvist (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("I saw Neck today", using: nickPacket).text,
            "I saw Neck today"
        )
    }

    func testRepairsFrontVowelNameSpellingVariants() {
        for (spoken, screen) in [("Ilona", "Elona"), ("Elina", "Elena"), ("Ilina", "Elena"), ("Erwin", "Irwin"), ("Lina", "Lena")] {
            let packet = slackPacket(windowTitle: "\(screen) Nessim (DM) - Acme - Slack")
            XCTAssertEqual(
                ContextualEntityRepair.repair("Hey \(spoken), quick update.", using: packet).text,
                "Hey \(screen), quick update.",
                "\(spoken) → \(screen)"
            )
        }

        let elonaPacket = slackPacket(windowTitle: "Elona Nessim (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("I talked to Ilona Nessim yesterday.", using: elonaPacket).text,
            "I talked to Elona Nessim yesterday."
        )

        let ivanPacket = slackPacket(windowTitle: "Ivan Smith (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("I talked to Evan yesterday.", using: ivanPacket).text,
            "I talked to Evan yesterday."
        )

        let appositivePacket = slackPacket(windowTitle: "Elona Nessim (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("Ilona, the account manager, will join.", using: appositivePacket).text,
            "Ilona, the account manager, will join."
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair("Ilona, can you review this?", using: appositivePacket).text,
            "Elona, can you review this?"
        )
    }

    func testLeavesLowercaseCommonWordAndSentenceInitialWordAlone() {
        let packet = slackPacket(windowTitle: "Nik Patel (DM) - Acme - Slack")
        for text in [
            "There's a nick in the paint.",
            "Nick said he would send it.",
            "NICK is in the subject line.",
        ] {
            XCTAssertEqual(ContextualEntityRepair.repair(text, using: packet).text, text)
        }
    }

    func testDoesNotRewriteADifferentPersonsFullName() {
        let packet = slackPacket(windowTitle: "Nik Patel (DM) - Acme - Slack")
        let text = "I met Nick Johnson yesterday."

        XCTAssertEqual(ContextualEntityRepair.repair(text, using: packet).text, text)
    }

    func testSurnameMustBelongToTheSameVisiblePerson() {
        let packet = slackPacket(windowTitle: "Nik Patel, Sam Johnson - Acme - Slack")
        for text in ["I met Nick Johnson yesterday.", "I met Nick\tJohnson yesterday."] {
            XCTAssertEqual(ContextualEntityRepair.repair(text, using: packet).text, text)
        }
        XCTAssertEqual(
            ContextualEntityRepair.repair("I met Nick Patel yesterday.", using: packet).text,
            "I met Nik Patel yesterday."
        )
    }

    func testAllFollowingNamePartsMustBelongToTheSameVisiblePerson() {
        let packet = slackPacket(windowTitle: "Nik Sam Patel, Alex Johnson - Acme - Slack")
        let text = "I met Nick Sam Johnson yesterday."
        XCTAssertEqual(ContextualEntityRepair.repair(text, using: packet).text, text)
        XCTAssertEqual(
            ContextualEntityRepair.repair("I met Nick Sam Patel yesterday.", using: packet).text,
            "I met Nik Sam Patel yesterday."
        )
    }

    func testDictionaryCorrectionSurvivesTheFullLocalPipeline() throws {
        let packet = slackPacket(windowTitle: "Nik Patel, Jon Smith - Acme - Slack")
        let correction = DictionaryCorrectionSnapshot(
            spoken: "Nic", written: "Nick",
            regex: try NSRegularExpression(pattern: #"\bNic\b"#, options: [.caseInsensitive])
        )
        let result = PostProcessingPipeline.run(
            "I talked to Nic today and John yesterday.",
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: false, removeFalseStartsEnabled: false,
                itnEnabled: false, autoPunctuationEnabled: false, bulletPointsEnabled: false
            ),
            corrections: [correction], contextPacket: packet
        )

        XCTAssertEqual(result.text, "I talked to Nick today and Jon yesterday.")
    }

    func testMultiwordDictionaryEntryProtectsOnlyItsCompleteWrittenForm() throws {
        let packet = slackPacket(windowTitle: "Nik Patel, Sam Johnson - Acme - Slack")
        let correction = DictionaryCorrectionSnapshot(
            spoken: "Nic Johnson", written: "Nick Johnson",
            regex: try NSRegularExpression(pattern: #"\bNic Johnson\b"#, options: [.caseInsensitive])
        )
        let result = PostProcessingPipeline.run(
            "I met Nic Johnson and Nick Patel yesterday.",
            configuration: PostProcessingConfiguration(
                removeFillersEnabled: false, removeFalseStartsEnabled: false,
                itnEnabled: false, autoPunctuationEnabled: false, bulletPointsEnabled: false
            ),
            corrections: [correction], contextPacket: packet
        )

        XCTAssertEqual(result.text, "I met Nick Johnson and Nik Patel yesterday.")
    }

    func testDictionaryEntityVetoesTheSwapWithoutBecomingAScreenCandidate() throws {
        var packet = slackPacket(windowTitle: "Nik Patel - Acme - Slack")
        var dictionaryEntity = try XCTUnwrap(packet.entities.first { $0.type == .personName })
        dictionaryEntity.type = .customTerm
        dictionaryEntity.value = "Nick"
        dictionaryEntity.normalizedValue = "nick"
        dictionaryEntity.spokenForms = ["nic"]
        dictionaryEntity.source = .dictionary
        packet.entities.append(dictionaryEntity)

        XCTAssertFalse(ScreenNameSpellingRepair.screenNameParts(from: packet).contains("Nick"))
        XCTAssertEqual(
            ContextualEntityRepair.repair("I talked to Nick today.", using: packet).text,
            "I talked to Nick today."
        )
    }

    func testAmbiguousScreenSpellingsLeaveTranscriptUntouched() {
        var context = ContextExtractor.Context()
        context.appName = "Slack"
        context.bundleId = "com.tinyspeck.slackmacgap"
        context.windowTitle = "Nik Patel, Nick Moore - Acme - Slack"
        let packet = ContextPacketBuilder.build(transcript: "ask Nick", context: context)

        XCTAssertEqual(ContextualEntityRepair.repair("ask Nick", using: packet).text, "ask Nick")
    }

    func testUsesFocusedFieldAndSelectedTextNames() {
        let focused = ContextPacketBuilder.build(
            transcript: "thanks again John",
            hot: ContextExtractor.HotContext(
                appName: "Mail",
                bundleId: "com.apple.mail",
                focusedFieldContent: "Hi Jon Ramirez,\n\n"
            )
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair("Thanks again John", using: focused).text,
            "Thanks again Jon"
        )

        let selected = ContextPacketBuilder.build(
            transcript: "reply to Sara",
            hot: ContextExtractor.HotContext(
                appName: "Notes",
                bundleId: "com.apple.Notes",
                selectedText: "Sarah Okafor owns the launch checklist."
            )
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair("Reply to Sara about it", using: selected).text,
            "Reply to Sarah about it"
        )
    }

    func testActiveRecipientIsLeftToDirectAddressRepair() {
        let packet = ContextPacketBuilder.build(
            transcript: "I spoke with Henry yesterday",
            hot: ContextExtractor.HotContext(
                appName: "Notes",
                bundleId: "com.apple.Notes",
                activeRecipient: ActiveRecipientContext(
                    fullName: "Henri Enguerran Badoux",
                    firstName: "Henri",
                    confidence: 0.96
                )
            )
        )

        XCTAssertEqual(ScreenNameSpellingRepair.screenNameParts(from: packet), [])
        XCTAssertEqual(
            ContextualEntityRepair.repair("I spoke with Henry yesterday", using: packet).text,
            "I spoke with Henry yesterday"
        )
    }

    func testRecipientMentionInDraftCannotRewriteThirdPersonReferences() {
        let packet = ContextPacketBuilder.build(
            transcript: "I spoke with Henry yesterday",
            hot: ContextExtractor.HotContext(
                appName: "Brave Browser", bundleId: "com.brave.browser",
                windowTitle: "Henri Badoux | LinkedIn",
                browserURL: "https://www.linkedin.com/messaging/",
                focusedFieldContent: "Hi Henri,\n\n",
                targetFingerprint: ContextTargetFingerprint(role: "AXTextArea"),
                activeRecipient: ActiveRecipientContext(fullName: "Henri Badoux", firstName: "Henri", confidence: 0.96)
            )
        )

        XCTAssertTrue(packet.entities.contains { $0.value == "Hi Henri" })
        XCTAssertFalse(ScreenNameSpellingRepair.screenNameParts(from: packet).contains("Henri"))
        XCTAssertEqual(
            ContextualEntityRepair.repair("I spoke with Henry yesterday", using: packet).text,
            "I spoke with Henry yesterday"
        )
        XCTAssertEqual(ContextualEntityRepair.repair("Hey Henry", using: packet).text, "Hey Henri")
    }

    func testCrowdedScreenOnlyWritesNamesFromWhatTheUserIsWorkingOn() {
        let packet = inboxPacket(
            focusedField: "Hi Nik Patel,\n\n",
            visibleSnippets: [
                "Jon Smith", "Sarah Lee", "Marc Dubois", "Katie Wong", "Steven Park",
                "Erik Larsen", "Bryan Cole", "Marc Jacobs Fall Sale", "Grace Kim",
            ]
        )

        XCTAssertEqual(ScreenNameSpellingRepair.screenNameParts(from: packet), ["Nik", "Patel"])
        XCTAssertEqual(
            ContextualEntityRepair.repair(
                "Hey Nick, I'll ask Mark from accounting and John.",
                using: packet
            ).text,
            "Hey Nik, I'll ask Mark from accounting and John."
        )
    }

    func testFewVisibleNamesStayWritable() {
        let packet = inboxPacket(
            focusedField: "",
            visibleSnippets: ["Jon Smith", "Sarah Lee"]
        )

        XCTAssertEqual(
            ContextualEntityRepair.repair("Loop in John and Sara.", using: packet).text,
            "Loop in Jon and Sarah."
        )
    }

    func testCrowdedBackgroundStillBlocksAmbiguousSwap() {
        let packet = inboxPacket(
            focusedField: "Hi Nik Patel,\n\n",
            visibleSnippets: [
                "Nick Moore", "Sarah Lee", "Marc Dubois", "Katie Wong",
                "Steven Park", "Erik Larsen", "Bryan Cole", "Grace Kim",
            ]
        )

        XCTAssertEqual(
            ContextualEntityRepair.repair("Ask Nick about it", using: packet).text,
            "Ask Nick about it"
        )
    }

    func testLearnedNamesThatAreNotOnScreenNeverParticipate() {
        let surface = SurfaceClassifier.classify(
            appName: "Notes",
            bundleId: "com.apple.Notes",
            windowTitle: nil,
            browserURL: nil
        )
        let learned = ContextEntity(
            type: .personName,
            value: "Jon Smith",
            normalizedValue: "jon smith",
            spokenForms: ["jon smith"],
            source: .correctionMemory,
            confidence: 1,
            recencyScore: 1,
            proximityScore: 1,
            trustTier: .biasTerm,
            isSensitive: false,
            evidence: "learned",
            surfaceScope: surface.kind.rawValue,
            appScope: surface.bundleId,
            siteScope: nil,
            projectScope: nil
        )
        let profile = PersonalizationProfileBuilder.build(
            surface: surface,
            snapshot: PersonalizationMemorySnapshot(
                entities: [learned],
                biasTerms: [learned.value],
                styleHint: nil
            ),
            styleSampleCount: 0,
            seed: "screen-name-spelling",
            holdoutRate: 0
        )
        let packet = ContextPacketBuilder.build(
            transcript: "ask John",
            hot: ContextExtractor.HotContext(appName: "Notes", bundleId: "com.apple.Notes"),
            personalizationProfile: profile
        )

        XCTAssertTrue(packet.entities.contains { $0.value == "Jon Smith" })
        XCTAssertEqual(ScreenNameSpellingRepair.screenNameParts(from: packet), [])
        XCTAssertEqual(ContextualEntityRepair.repair("ask John", using: packet).text, "ask John")
    }

    func testSoundKeyKeepsVowelsButCollapsesSpellingVariants() {
        XCTAssertEqual(ScreenNameSpellingRepair.soundKey("Nick"), ScreenNameSpellingRepair.soundKey("Nik"))
        XCTAssertEqual(ScreenNameSpellingRepair.soundKey("John"), ScreenNameSpellingRepair.soundKey("Jon"))
        XCTAssertEqual(ScreenNameSpellingRepair.soundKey("Zoë"), ScreenNameSpellingRepair.soundKey("Zoe"))
        XCTAssertNotEqual(ScreenNameSpellingRepair.soundKey("Dan"), ScreenNameSpellingRepair.soundKey("Don"))
    }

    func testActivePaneSurvivesCrowdedSidebarForThirdPersonAndDirectMentions() {
        var context = ContextExtractor.Context()
        context.appName = "WhatsApp"
        context.bundleId = "net.whatsapp.whatsapp"
        context.windowTitle = "WhatsApp"
        context.activePaneSnippets = ["Nik"]
        context.visibleTextSnippets = [
            "Jon Smith", "Sarah Lee", "Marc Dubois", "Katie Wong",
            "Steven Park", "Erik Larsen", "Bryan Cole", "Grace Kim",
            "Claire Nova", "Lucas Meyer",
        ]
        let packet = ContextPacketBuilder.build(transcript: "I'll ask Nick tomorrow.", context: context)

        XCTAssertEqual(
            ContextualEntityRepair.repair("I'll ask Nick tomorrow.", using: packet).text,
            "I'll ask Nik tomorrow."
        )
    }

    func testExtendedPhoneticVariantsAndTwoTokenSplitNames() {
        let pairs = [
            ("Shawn", "Sean"),
            ("Katelyn", "Caitlin"),
            ("Jeff", "Geoff"),
        ]
        for (spoken, screen) in pairs {
            let packet = slackPacket(windowTitle: "\(screen) Lindqvist (DM) - Acme - Slack")
            XCTAssertEqual(
                ContextualEntityRepair.repair("I talked to \(spoken) today", using: packet).text,
                "I talked to \(screen) today",
                "\(spoken) -> \(screen)"
            )
        }

        let kyliePacket = slackPacket(windowTitle: "Kylie Morgan (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("I asked Kai Lee about the rollout.", using: kyliePacket).text,
            "I asked Kylie about the rollout."
        )

        let joannePacket = slackPacket(windowTitle: "Joanne Morgan (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("I asked Jo Anne about the rollout.", using: joannePacket).text,
            "I asked Joanne about the rollout."
        )

        let rileyPacket = slackPacket(windowTitle: "Riley Morgan (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("Really, I think we should ship tomorrow.", using: rileyPacket).text,
            "Really, I think we should ship tomorrow."
        )

        let williamPacket = slackPacket(windowTitle: "William Morgan (DM) - Acme - Slack")
        XCTAssertEqual(
            ContextualEntityRepair.repair("Will Liam come to the meeting?", using: williamPacket).text,
            "Will Liam come to the meeting?"
        )
    }

    func testEmailClosingAndStandaloneSenderAreProtectedFromVisibleScreenNames() {
        let packet = inboxPacket(
            focusedField: "",
            visibleSnippets: ["Henri Smith"]
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair("Henry", using: packet, fallbackSenderName: "Henry").text,
            "Henry"
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair("Henry.", using: packet, fallbackSenderName: "Henry").text,
            "Henry."
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair(
                "Hi team. Let's ship Friday. Best regards, Henry.",
                using: packet,
                fallbackSenderName: "Henry"
            ).text,
            "Hi team. Let's ship Friday. Best regards, Henry."
        )
        XCTAssertEqual(
            ContextualEntityRepair.repair(
                "Hi Henry, let's ship Friday.",
                using: packet,
                fallbackSenderName: "Henry"
            ).text,
            "Hi Henri, let's ship Friday."
        )
    }

    private func inboxPacket(focusedField: String, visibleSnippets: [String]) -> ContextPacket {
        var context = ContextExtractor.Context()
        context.appName = "Google Chrome"
        context.bundleId = "com.google.Chrome"
        context.windowTitle = "Inbox (214) - Gmail"
        context.browserURL = "https://mail.google.com/mail/u/0/#inbox"
        context.focusedFieldContent = focusedField
        context.visibleTextSnippets = visibleSnippets
        return ContextPacketBuilder.build(transcript: "", context: context)
    }

    private func slackPacket(windowTitle: String) -> ContextPacket {
        var context = ContextExtractor.Context()
        context.appName = "Slack"
        context.bundleId = "com.tinyspeck.slackmacgap"
        context.windowTitle = windowTitle
        return ContextPacketBuilder.build(transcript: "", context: context)
    }
}
