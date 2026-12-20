import CoreGraphics
import XCTest
@testable import Resonant

final class ActiveRecipientContextTests: XCTestCase {
    private let scope = CGRect(x: 500, y: 100, width: 420, height: 620)
    private let composer = CGRect(x: 520, y: 650, width: 380, height: 44)

    func testLinkedInFeedMessageComposerIsEligible() {
        let hot = linkedInHot()

        XCTAssertEqual(SurfaceClassifier.classify(hot: hot).kind, .social)
        XCTAssertEqual(SurfaceClassifier.classify(hot: hot).fieldKind, .comment)
        XCTAssertTrue(ActiveRecipientEligibility.allows(hot: hot))
        XCTAssertTrue(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextArea", "Write a message…"]
            )
        )
    }

    func testEligibilityRejectsNonBrowserSearchFormAndSensitiveTargets() {
        XCTAssertFalse(ActiveRecipientEligibility.allows(hot: ContextExtractor.HotContext(
            appName: "Notes",
            bundleId: "com.apple.Notes",
            targetFingerprint: ContextTargetFingerprint(role: "AXTextArea")
        )))

        var search = linkedInHot()
        search.browserURL = "https://www.linkedin.com/search/results/people/"
        XCTAssertFalse(ActiveRecipientEligibility.allows(hot: search))

        var secure = linkedInHot()
        secure.targetFingerprint = ContextTargetFingerprint(
            role: "AXTextField",
            isSensitiveInput: true
        )
        XCTAssertFalse(ActiveRecipientEligibility.allows(hot: secure))

        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXSearchField", "Search messages"]
            )
        )
        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextArea", "Add a comment"]
            )
        )
        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextArea", "Post your reply"]
            )
        )
        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextArea", "Write a reply"]
            )
        )
        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextField", "First name"]
            )
        )
    }

    func testResolverFindsHeaderRecipientAndIgnoresAdjacentInboxName() throws {
        let recipient = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("Henri Enguerran Badoux", .heading, x: 530, y: 125),
                evidence("Thanks Henri", .button, x: 540, y: 590),
                evidence("Ada Lovelace", .link, x: 120, y: 160),
            ]
        ))

        XCTAssertEqual(recipient.fullName, "Henri Enguerran Badoux")
        XCTAssertEqual(recipient.firstName, "Henri")
        XCTAssertEqual(recipient.confidence, 0.96)
    }

    func testResolverIgnoresAdjacentInboxInsideSharedAncestor() throws {
        let sharedScope = CGRect(x: 100, y: 100, width: 820, height: 620)
        let recipient = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: sharedScope,
            composerFrame: composer,
            evidence: [
                evidence("Henri Enguerran Badoux", .heading, x: 530, y: 125),
                evidence("Ada Lovelace", .link, x: 130, y: 125),
            ]
        ))
        XCTAssertEqual(recipient.fullName, "Henri Enguerran Badoux")

        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: sharedScope,
            composerFrame: composer,
            evidence: [
                evidence("Ada Lovelace", .link, x: 130, y: 125),
            ]
        ))
    }

    func testEvidenceFactoryKeepsDescriptionsAsCorroboration() throws {
        let batch = ActiveRecipientEvidenceFactory.make(
            role: "AXLink",
            title: nil,
            value: "Henri Enguerran Badoux",
            description: "View Henri Enguerran Badoux’s profile",
            help: "Open Henri Enguerran Badoux",
            frame: CGRect(x: 530, y: 125, width: 250, height: 30),
            inheritedPrimaryKind: nil
        )

        XCTAssertEqual(batch.evidence.filter(\.kind.isPrimaryHeaderEvidence).count, 1)
        XCTAssertEqual(
            batch.evidence.filter { !$0.kind.isPrimaryHeaderEvidence }.count,
            2
        )
        XCTAssertEqual(batch.descendantPrimaryKind, .link)

        let recipient = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: batch.evidence
        ))
        XCTAssertEqual(recipient.fullName, "Henri Enguerran Badoux")
        XCTAssertEqual(recipient.firstName, "Henri")
    }

    func testNestedHeadingLabelRetainsPrimaryRoleAndNavigationWrapperNormalizes() throws {
        let nestedLabel = ActiveRecipientEvidenceFactory.make(
            role: "AXStaticText",
            title: nil,
            value: "View Henri Enguerran Badoux’s profile",
            description: nil,
            help: nil,
            frame: CGRect(x: 530, y: 125, width: 250, height: 30),
            inheritedPrimaryKind: .heading
        )
        XCTAssertEqual(nestedLabel.evidence.first?.kind, .heading)

        let recipient = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: nestedLabel.evidence
        ))
        XCTAssertEqual(recipient.fullName, "Henri Enguerran Badoux")
        XCTAssertEqual(recipient.firstName, "Henri")
    }

    func testResolverFailsClosedForAmbiguousHeader() {
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("Henri Enguerran Badoux", .heading, x: 530, y: 125),
                evidence("Ada Lovelace", .link, x: 540, y: 160),
            ]
        ))
    }

    func testResolverRejectsLoneHistoryOrQuotedName() {
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("Ada Lovelace", .staticText, x: 540, y: 300),
                evidence("From Grace Hopper", .staticText, x: 540, y: 360),
            ]
        ))
    }

    func testResolverClipsPartiallyOffScopePrimaryFrames() {
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                ActiveRecipientEvidence(
                    text: "Ada Lovelace",
                    kind: .heading,
                    frame: CGRect(x: 530, y: -200, width: 220, height: 700)
                ),
            ]
        ))
    }

    func testResolverRejectsGroupThreadAndMinimizedStaticHeader() {
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("Ada Lovelace", .heading, x: 530, y: 125),
                evidence("Grace Hopper", .link, x: 690, y: 125),
            ]
        ))
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("Henri Enguerran Badoux", .staticText, x: 530, y: 125),
            ]
        ))
    }

    func testResolverRejectsUILabelAndSupportsUnicodeName() throws {
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("New Message", .heading, x: 530, y: 125),
            ]
        ))

        let recipient = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: scope,
            composerFrame: composer,
            evidence: [
                evidence("Élodie van der Meer", .heading, x: 530, y: 125),
            ]
        ))
        XCTAssertEqual(recipient.fullName, "Élodie van der Meer")
        XCTAssertEqual(recipient.firstName, "Élodie")
    }

    func testNativeWhatsAppAndMessagesComposersAreEligibleWhileSearchIsRejected() {
        let whatsappHot = ContextExtractor.HotContext(
            appName: "WhatsApp",
            bundleId: "net.whatsapp.whatsapp",
            windowTitle: "WhatsApp",
            targetFingerprint: ContextTargetFingerprint(role: "AXTextArea", isSensitiveInput: false)
        )
        XCTAssertEqual(ActiveRecipientEligibility.resolutionMode(for: whatsappHot), .conversationPane)
        XCTAssertTrue(ActiveRecipientEligibility.allows(hot: whatsappHot))

        let messagesHot = ContextExtractor.HotContext(
            appName: "Messages",
            bundleId: "com.apple.MobileSMS",
            windowTitle: "Nik",
            targetFingerprint: ContextTargetFingerprint(role: "AXTextField", isSensitiveInput: false)
        )
        XCTAssertEqual(ActiveRecipientEligibility.resolutionMode(for: messagesHot), .conversationPane)
        XCTAssertTrue(ActiveRecipientEligibility.allows(hot: messagesHot))

        XCTAssertTrue(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextArea"],
                mode: .conversationPane
            )
        )
        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXSearchField", "Search chats"],
                mode: .conversationPane
            )
        )
        XCTAssertFalse(
            ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
                attributes: ["AXTextField", "Suchen"],
                mode: .conversationPane
            )
        )
    }

    func testConversationPaneResolvesSingleWordNativeHeaderAndIgnoresSidebarAndChrome() throws {
        let sharedScope = CGRect(x: 100, y: 100, width: 820, height: 620)
        let resolved = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: sharedScope,
            composerFrame: composer,
            evidence: [
                ActiveRecipientEvidence(text: "Nik", kind: .staticText, frame: CGRect(x: 540, y: 112, width: 80, height: 24)),
                ActiveRecipientEvidence(text: "Online", kind: .staticText, frame: CGRect(x: 540, y: 136, width: 90, height: 18)),
                ActiveRecipientEvidence(text: "Last seen today", kind: .staticText, frame: CGRect(x: 540, y: 156, width: 140, height: 18)),
                ActiveRecipientEvidence(text: "14:32", kind: .staticText, frame: CGRect(x: 820, y: 112, width: 50, height: 18)),
                ActiveRecipientEvidence(text: "WhatsApp", kind: .staticText, frame: CGRect(x: 540, y: 112, width: 90, height: 22)),
                ActiveRecipientEvidence(text: "Ada Lovelace", kind: .button, frame: CGRect(x: 130, y: 120, width: 160, height: 30)),
                ActiveRecipientEvidence(text: "Nick Moore", kind: .button, frame: CGRect(x: 130, y: 180, width: 160, height: 30)),
            ],
            mode: .conversationPane,
            knownFirstNames: ["nik"]
        ))

        XCTAssertEqual(resolved.fullName, "Nik")
        XCTAssertEqual(resolved.firstName, "Nik")
        XCTAssertEqual(resolved.confidence, 0.96, accuracy: 0.001)

        // Multi-word header name wins over stray single-word header labels ("Friday").
        let withStrayHeading = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: sharedScope,
            composerFrame: composer,
            evidence: [
                ActiveRecipientEvidence(text: "Nik Patel", kind: .heading, frame: CGRect(x: 540, y: 112, width: 160, height: 24)),
                ActiveRecipientEvidence(text: "Friday", kind: .heading, frame: CGRect(x: 540, y: 144, width: 80, height: 20)),
            ],
            mode: .conversationPane
        ))
        XCTAssertEqual(withStrayHeading.fullName, "Nik Patel")

        // Lone UI labels in top-strip fallback must return nil, never become recipient.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: sharedScope,
            composerFrame: composer,
            evidence: [
                ActiveRecipientEvidence(text: "FaceTime", kind: .button, frame: CGRect(x: 540, y: 112, width: 90, height: 24)),
                ActiveRecipientEvidence(text: "Cc", kind: .staticText, frame: CGRect(x: 540, y: 138, width: 40, height: 20)),
            ],
            mode: .conversationPane
        ))

        // Uncorroborated lone single-word name stays below the 0.90 repair threshold.
        let uncorroborated = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: sharedScope,
            composerFrame: composer,
            evidence: [
                ActiveRecipientEvidence(text: "Nik", kind: .staticText, frame: CGRect(x: 540, y: 112, width: 80, height: 24)),
            ],
            mode: .conversationPane
        ))
        XCTAssertLessThan(uncorroborated.confidence, 0.9)
    }

    func testProtonMailComposeExtractsToRecipientAndIgnoresSubjectAndFrom() throws {
        let hot = ContextExtractor.HotContext(
            appName: "Brave Browser",
            bundleId: "com.brave.browser",
            windowTitle: "Proton Mail",
            browserURL: "https://mail.proton.me/u/0/inbox",
            targetFingerprint: ContextTargetFingerprint(role: "AXWebArea", isSensitiveInput: false)
        )
        XCTAssertEqual(ActiveRecipientEligibility.resolutionMode(for: hot), .emailComposer)
        XCTAssertTrue(ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
            attributes: ["AXWebArea", "Email body"],
            mode: .emailComposer
        ))
        XCTAssertFalse(ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
            attributes: ["AXTextField", "Subject"],
            mode: .emailComposer
        ))
        XCTAssertFalse(ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
            attributes: ["AXTextField", "To"],
            mode: .emailComposer
        ))
        XCTAssertFalse(ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
            attributes: ["AXTextField", "From"],
            mode: .emailComposer
        ))

        let modalScope = CGRect(x: 400, y: 180, width: 520, height: 480)
        let bodyComposer = CGRect(x: 416, y: 380, width: 488, height: 240)
        let recipient = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "Re: Thomas x Navan Edge - Partnership", kind: .heading, frame: CGRect(x: 416, y: 192, width: 380, height: 24)),
                ActiveRecipientEvidence(text: "From", kind: .staticText, frame: CGRect(x: 416, y: 230, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "mail@sourcetms.com", kind: .button, frame: CGRect(x: 468, y: 230, width: 160, height: 24)),
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "CC", kind: .button, frame: CGRect(x: 820, y: 266, width: 32, height: 24)),
                ActiveRecipientEvidence(text: "BCC", kind: .button, frame: CGRect(x: 860, y: 266, width: 36, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(recipient.fullName, "Elona Nessim")
        XCTAssertEqual(recipient.firstName, "Elona")
        XCTAssertEqual(recipient.confidence, 0.96, accuracy: 0.001)
    }

    func testEmailComposeSupportsAngleBracketChipAndFailsClosedOnMultipleRecipients() throws {
        let modalScope = CGRect(x: 400, y: 180, width: 520, height: 480)
        let bodyComposer = CGRect(x: 416, y: 380, width: 488, height: 240)
        let single = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To: Elona Nessim <enessim@navan.com>", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 300, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(single.fullName, "Elona Nessim")

        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "Bob Smith", kind: .button, frame: CGRect(x: 600, y: 266, width: 100, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Subject line alone must never resolve as a recipient.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "Re: Thomas x Navan Edge - Partnership", kind: .heading, frame: CGRect(x: 416, y: 192, width: 380, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Heading without Re: prefix or From-row sender alone must never resolve as a recipient.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "Quarterly Planning", kind: .heading, frame: CGRect(x: 416, y: 192, width: 260, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "From", kind: .staticText, frame: CGRect(x: 416, y: 230, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Thomas Müller", kind: .button, frame: CGRect(x: 468, y: 230, width: 140, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Inline To + sibling chip must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To: Elona Nessim", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 150, height: 24)),
                ActiveRecipientEvidence(text: "Bob Smith", kind: .button, frame: CGRect(x: 580, y: 266, width: 110, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Collapsed recipient indicator (+2) must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "+2", kind: .staticText, frame: CGRect(x: 600, y: 266, width: 32, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Multiple angle-bracket addresses in one inline string must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To: Alice Smith <a@example.com> Bob Jones <b@example.com>", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 420, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Empty To row must not scan past CC into a CC chip.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "CC", kind: .staticText, frame: CGRect(x: 520, y: 266, width: 36, height: 24)),
                ActiveRecipientEvidence(text: "Bob Smith", kind: .button, frame: CGRect(x: 568, y: 266, width: 110, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Wrapped second recipient chip 28pt below the To row must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "CC", kind: .button, frame: CGRect(x: 820, y: 266, width: 32, height: 24)),
                ActiveRecipientEvidence(text: "Bob Smith", kind: .button, frame: CGRect(x: 468, y: 294, width: 110, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Wrapped collapsed indicator (+2) below the To row must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "+2", kind: .staticText, frame: CGRect(x: 468, y: 294, width: 32, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Single To recipient with unlabelled full-width Subject below still resolves.
        let withSubjectBelow = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "Quarterly Planning", kind: .staticText, frame: CGRect(x: 416, y: 304, width: 488, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(withSubjectBelow.fullName, "Elona Nessim")

        // Single To recipient with a separate CC row directly below still resolves.
        let withCCRowBelow = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "CC", kind: .staticText, frame: CGRect(x: 416, y: 294, width: 36, height: 24)),
                ActiveRecipientEvidence(text: "Bob Smith", kind: .button, frame: CGRect(x: 468, y: 294, width: 110, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(withCCRowBelow.fullName, "Elona Nessim")

        // Separate chip with lowercase display name + email address must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "bob smith <bob@example.com>", kind: .button, frame: CGRect(x: 600, y: 266, width: 200, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Distinct email addresses sharing the same display name must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Alex Smith <alex@company-a.com>", kind: .button, frame: CGRect(x: 468, y: 266, width: 210, height: 24)),
                ActiveRecipientEvidence(text: "Alex Smith <alex@company-b.com>", kind: .button, frame: CGRect(x: 690, y: 266, width: 210, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Overlapping AX duplicate for the same recipient and address still resolves.
        let overlappingSingle = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 140, height: 24)),
                ActiveRecipientEvidence(text: "<enessim@navan.com>", kind: .staticText, frame: CGRect(x: 480, y: 266, width: 120, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(overlappingSingle.fullName, "Elona Nessim")

        // Separate addressless lowercase recipient button must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "bob smith", kind: .button, frame: CGRect(x: 600, y: 266, width: 100, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Overlapping lowercase duplicate button on the same frame still resolves.
        let overlappingLower = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "elona nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(overlappingLower.fullName, "Elona Nessim")

        // Known control button beside single recipient still resolves.
        let withControlButton = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "Add contacts", kind: .button, frame: CGRect(x: 600, y: 266, width: 100, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(withControlButton.fullName, "Elona Nessim")

        // Title-cased control labels must be filtered before person-name extraction.
        let withTitleCasedControls = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "Add Contacts", kind: .button, frame: CGRect(x: 600, y: 266, width: 100, height: 24)),
                ActiveRecipientEvidence(text: "Address Book", kind: .staticText, frame: CGRect(x: 710, y: 266, width: 100, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(withTitleCasedControls.fullName, "Elona Nessim")
        XCTAssertEqual(withTitleCasedControls.confidence, 0.96, accuracy: 0.001)

        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Address Book", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Add Contacts", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Mixed inline recipient representations must fail closed before suffix stripping.
        for mixed in [
            "To: Elona Nessim, <bob@example.com>",
            "To: Elona Nessim, bob@example.com",
            "To: Elona Nessim <enessim@navan.com> Bob Smith",
        ] {
            XCTAssertNil(ActiveRecipientResolver.resolve(
                scopeFrame: modalScope,
                composerFrame: bodyComposer,
                evidence: [
                    ActiveRecipientEvidence(text: mixed, kind: .staticText, frame: CGRect(x: 416, y: 266, width: 380, height: 24)),
                ],
                mode: .emailComposer
            ), mixed)
        }

        let singleWithTrailingSemicolon = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To: Elona Nessim <enessim@navan.com>;", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 340, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(singleWithTrailingSemicolon.fullName, "Elona Nessim")

        // Separate lowercase staticText recipient must fail closed.
        XCTAssertNil(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "bob smith", kind: .staticText, frame: CGRect(x: 600, y: 266, width: 100, height: 24)),
            ],
            mode: .emailComposer
        ))

        // Overlapping lowercase staticText duplicate on the same frame still resolves.
        let overlappingStatic = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "elona nessim", kind: .staticText, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(overlappingStatic.fullName, "Elona Nessim")

        // Field placeholder text beside single recipient still resolves.
        let withPlaceholder = try XCTUnwrap(ActiveRecipientResolver.resolve(
            scopeFrame: modalScope,
            composerFrame: bodyComposer,
            evidence: [
                ActiveRecipientEvidence(text: "To", kind: .staticText, frame: CGRect(x: 416, y: 266, width: 44, height: 24)),
                ActiveRecipientEvidence(text: "Elona Nessim", kind: .button, frame: CGRect(x: 468, y: 266, width: 120, height: 24)),
                ActiveRecipientEvidence(text: "Enter email address", kind: .staticText, frame: CGRect(x: 600, y: 266, width: 160, height: 24)),
            ],
            mode: .emailComposer
        ))
        XCTAssertEqual(withPlaceholder.fullName, "Elona Nessim")
    }

    private func linkedInHot() -> ContextExtractor.HotContext {
        ContextExtractor.HotContext(
            appName: "Brave Browser",
            bundleId: "com.brave.browser",
            windowTitle: "Feed | LinkedIn",
            browserURL: "https://www.linkedin.com/feed/",
            targetFingerprint: ContextTargetFingerprint(
                role: "AXTextArea",
                isSensitiveInput: false
            )
        )
    }

    private func evidence(
        _ text: String,
        _ kind: ActiveRecipientEvidenceKind,
        x: CGFloat,
        y: CGFloat
    ) -> ActiveRecipientEvidence {
        ActiveRecipientEvidence(
            text: text,
            kind: kind,
            frame: CGRect(x: x, y: y, width: 220, height: 30)
        )
    }
}
