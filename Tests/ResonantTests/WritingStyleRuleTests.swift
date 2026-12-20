import Foundation
import XCTest
@testable import Resonant

final class WritingStyleRuleTests: XCTestCase {
    func testNormalizeEnforcesCapsAndDeduplicatesSurfaces() {
        let input = [
            WritingStyleRule(
                id: "  surface-chat  ",
                scope: .chat,
                appMatch: "ignored-for-surface",
                label: "   ",
                polishLevel: "verbatim",
                openingCase: .lowercase,
                trailingPeriod: .omit,
                autoBullets: .off,
                instruction: "  Keep   it \n casual  ",
                enabled: true
            ),
            WritingStyleRule(
                id: "duplicate-chat",
                scope: .chat,
                label: "Second Chat",
                enabled: true
            ),
            WritingStyleRule(
                id: "empty-app",
                scope: .app,
                appMatch: "   ",
                label: "Missing Match",
                enabled: true
            ),
            WritingStyleRule(
                id: "slack",
                scope: .app,
                appMatch: "  Slack ",
                label: "",
                polishLevel: "VERBATIM",
                openingCase: .lowercase,
                trailingPeriod: .omit,
                autoBullets: .defaultRule,
                instruction: "line one\n\tline two",
                enabled: true
            ),
            WritingStyleRule(
                id: "slack",
                scope: .app,
                appMatch: "Discord",
                label: "Duplicate ID",
                enabled: true
            ),
        ]

        let normalized = WritingStyleRuleEngine.normalize(input)
        XCTAssertEqual(normalized.count, 2)

        XCTAssertEqual(normalized[0].id, "surface-chat")
        XCTAssertEqual(normalized[0].scope, .chat)
        XCTAssertNil(normalized[0].appMatch)
        XCTAssertNil(normalized[0].polishLevel)
        XCTAssertEqual(normalized[0].label, "Messages")
        XCTAssertEqual(normalized[0].instruction, "Keep it casual")

        XCTAssertEqual(normalized[1].id, "slack")
        XCTAssertEqual(normalized[1].scope, .app)
        XCTAssertEqual(normalized[1].appMatch, "Slack")
        XCTAssertEqual(normalized[1].label, "Slack")
        XCTAssertEqual(normalized[1].polishLevel, "verbatim")
        XCTAssertEqual(normalized[1].resolvedPolishLevel, .verbatim)
        XCTAssertEqual(normalized[1].instruction, "line one line two")
    }

    func testDecodeEncodeAndDecodeJSONObjectRoundTrip() throws {
        let json = """
        [
          {
            "id": "rule-gmail",
            "scope": "app",
            "appMatch": "mail.google.com",
            "label": "Gmail",
            "polishLevel": "polished",
            "openingCase": "sentence_case",
            "trailingPeriod": "always",
            "autoBullets": "default",
            "instruction": "Warm signoff",
            "enabled": true
          }
        ]
        """

        let decodedFromString = WritingStyleRuleEngine.decode(json: json)
        XCTAssertEqual(decodedFromString.count, 1)
        XCTAssertEqual(decodedFromString[0].resolvedPolishLevel, .polished)
        XCTAssertEqual(decodedFromString[0].stylePolicy.openingCase, .sentenceCase)
        XCTAssertEqual(decodedFromString[0].stylePolicy.trailingPeriod, .require)
        XCTAssertEqual(decodedFromString[0].stylePolicy.listMarkers, .inherit)
        XCTAssertEqual(
            decodedFromString[0].aiStyleInstruction(autoPunctuationEnabled: true),
            "use sentence-case capitalization; end sentences with a period. Warm signoff"
        )
        XCTAssertEqual(
            decodedFromString[0].aiStyleInstruction(autoPunctuationEnabled: false),
            "use sentence-case capitalization. Warm signoff"
        )

        let jsonObject = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let decodedFromObject = try XCTUnwrap(WritingStyleRuleEngine.decode(jsonObject: jsonObject))
        XCTAssertEqual(decodedFromObject, decodedFromString)

        let reEncoded = WritingStyleRuleEngine.encode(decodedFromString)
        XCTAssertEqual(WritingStyleRuleEngine.decode(json: reEncoded), decodedFromString)

        // Resilient decoding keeps valid siblings when an array contains bad items or unknown enums.
        let resilientJSON = """
        [
          42,
          { "scope": "future_scope", "openingCase": "lowercase" },
          {
            "id": "surface-chat",
            "scope": "chat",
            "openingCase": "unknown_case",
            "trailingPeriod": "omit",
            "autoBullets": "future_mode",
            "instruction": "Keep short"
          }
        ]
        """
        let resilient = WritingStyleRuleEngine.decode(json: resilientJSON)
        XCTAssertEqual(resilient.count, 1)
        XCTAssertEqual(resilient[0].id, "surface-chat")
        XCTAssertEqual(resilient[0].openingCase, .defaultRule)
        XCTAssertEqual(resilient[0].trailingPeriod, .omit)
        XCTAssertEqual(resilient[0].autoBullets, .defaultRule)
        XCTAssertEqual(resilient[0].instruction, "Keep short")
    }

    func testResolvePrecedenceAppSpecificOverSurfaceAndDisabledSkipped() {
        let surfaceChat = WritingStyleRule(
            id: "surface-chat",
            scope: .chat,
            openingCase: .lowercase,
            trailingPeriod: .omit,
            enabled: true
        )
        let domainRule = WritingStyleRule(
            id: "app-mail-domain",
            scope: .app,
            appMatch: "google.com",
            label: "Google",
            polishLevel: "clean",
            enabled: true
        )
        let exactHostRule = WritingStyleRule(
            id: "app-gmail-exact",
            scope: .app,
            appMatch: "mail.google.com",
            label: "Gmail",
            polishLevel: "polished",
            enabled: true
        )
        let disabledSlack = WritingStyleRule(
            id: "app-slack",
            scope: .app,
            appMatch: "Slack",
            label: "Slack",
            enabled: false
        )

        let rules = [surfaceChat, domainRule, exactHostRule, disabledSlack]

        let resolvedGmail = WritingStyleRuleEngine.resolve(
            rules: rules,
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            browserURL: "https://mail.google.com/mail/u/0/#inbox",
            siteHost: "mail.google.com",
            surfaceKind: .email
        )
        XCTAssertEqual(resolvedGmail?.id, "app-gmail-exact")

        let resolvedSubdomain = WritingStyleRuleEngine.resolve(
            rules: rules,
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            browserURL: "https://docs.google.com/document/d/1",
            siteHost: "docs.google.com",
            surfaceKind: .docs
        )
        XCTAssertEqual(resolvedSubdomain?.id, "app-mail-domain")

        let resolvedSlackFallback = WritingStyleRuleEngine.resolve(
            rules: rules,
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            browserURL: nil,
            surfaceKind: .chat
        )
        XCTAssertEqual(resolvedSlackFallback?.id, "surface-chat")

        let resolvedMissingEmail = WritingStyleRuleEngine.resolve(
            rules: rules,
            appName: "Mail",
            bundleId: "com.apple.mail",
            browserURL: nil,
            surfaceKind: .email
        )
        XCTAssertNil(resolvedMissingEmail)

        // URL paths/queries must not falsely activate domain or app rules.
        let spoofedURL = WritingStyleRuleEngine.resolve(
            rules: [exactHostRule, WritingStyleRule(id: "slack-app", scope: .app, appMatch: "Slack", label: "Slack")],
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            browserURL: "https://evil.example.com/mail.google.com?ref=slack",
            siteHost: "evil.example.com",
            surfaceKind: .browser
        )
        XCTAssertNil(spoofedURL)

        // Unified surfaceScopeOverride beats surfaceKind when cleanup profile says .chat.
        let unified = WritingStyleRuleEngine.resolve(
            rules: [surfaceChat],
            appName: "Unknown App",
            bundleId: "com.example.app",
            browserURL: nil,
            surfaceKind: .other,
            surfaceScopeOverride: .chat
        )
        XCTAssertEqual(unified?.id, "surface-chat")
    }

    func testRestoreCanonicalCasingsAndPolishLevelScopeMapping() {
        let formatted = WritingStyleRuleEngine.applyDeterministicFormatting(
            "figma and acme inc work well.",
            policy: StylePolicy(openingCase: .lowercase, listMarkers: .inherit, trailingPeriod: .omit),
            autoPunctuationEnabled: true
        )
        let restored = WritingStyleRuleEngine.restoreCanonicalCasings(
            formatted,
            writtenForms: ["Figma", "Acme Inc"],
            learnedCasings: ["postgresql": "PostgreSQL"]
        )
        XCTAssertEqual(restored, "Figma and Acme Inc work well")

        let alreadyExpanded = WritingStyleRuleEngine.restoreCanonicalCasings(
            "Acme Inc works well with postgresql",
            writtenForms: ["Acme Inc"],
            learnedCasings: [:]
        )
        XCTAssertEqual(alreadyExpanded, "Acme Inc works well with postgresql")

        let urlLearned = ["jane@acme.com": "Jane@Acme.com"]
        let urlProtected = WritingStyleRuleEngine.restoreCanonicalCasings(
            "Check https://example.com/acme?org=acme#acme and example.com/acme and example.com#acme and https://example.com/users/jane@acme.com/profile and [Docs](https://example.com/acme) and [Read docs](example.com/acme) and [Anchor](example.com#acme) and [Profile](https://example.com/users/jane@acme.com/profile) and url=https://example.com/acme for acme and acme inc and jane@acme.com today.",
            writtenForms: ["Acme", "Acme Inc"],
            learnedCasings: urlLearned
        )
        XCTAssertEqual(
            urlProtected,
            "Check https://example.com/acme?org=acme#acme and example.com/acme and example.com#acme and https://example.com/users/jane@acme.com/profile and [Docs](https://example.com/acme) and [Read docs](example.com/acme) and [Anchor](example.com#acme) and [Profile](https://example.com/users/jane@acme.com/profile) and url=https://example.com/acme for Acme and Acme Inc and Jane@Acme.com today."
        )

        let mixedCaseBrand = WritingStyleRuleEngine.restoreCanonicalCasings(
            "Iphone works well. iphone is fast. Vim is here too.",
            writtenForms: ["iPhone"],
            learnedCasings: ["vim": "vim"]
        )
        XCTAssertEqual(mixedCaseBrand, "iPhone works well. iPhone is fast. Vim is here too.")

        let polish = DictationPolishSettings(chat: .verbatim, email: .polished, other: .clean)
        XCTAssertEqual(polish.level(for: .chat), .verbatim)
        XCTAssertEqual(polish.level(for: .email), .polished)
        XCTAssertEqual(polish.level(for: .other), .clean)
    }

    func testDeterministicFormattingPreservesFirstPersonAcronymsBrandsAndAbbreviations() {
        let lowercaseOmitPolicy = StylePolicy(
            openingCase: .lowercase,
            listMarkers: .omit,
            trailingPeriod: .omit
        )

        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "Sounds good.",
                policy: lowercaseOmitPolicy,
                autoPunctuationEnabled: true
            ),
            "sounds good"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "I'll check right now.",
                policy: lowercaseOmitPolicy,
                autoPunctuationEnabled: true
            ),
            "I'll check right now"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "NASA launched it...",
                policy: lowercaseOmitPolicy,
                autoPunctuationEnabled: true
            ),
            "NASA launched it..."
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "See e.g.",
                policy: lowercaseOmitPolicy,
                autoPunctuationEnabled: true
            ),
            "see e.g."
        )

        let sentenceAlwaysPolicy = StylePolicy(
            openingCase: .sentenceCase,
            listMarkers: .inherit,
            trailingPeriod: .require
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "iPhone works well",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: true
            ),
            "iPhone works well."
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "please confirm",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: false
            ),
            "Please confirm"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "Thanks,",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: true
            ),
            "Thanks,"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "Wait —",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: true
            ),
            "Wait —"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "- Buy milk",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: true
            ),
            "- Buy milk"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "We need to",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: true
            ),
            "We need to"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "Hi Sam,\n\nSee you tomorrow.\n\nBest,\nAlex",
                policy: sentenceAlwaysPolicy,
                autoPunctuationEnabled: true,
                preserveEmailClosing: true
            ),
            "Hi Sam,\n\nSee you tomorrow.\n\nBest,\nAlex"
        )
    }

    func testAuthoritativeSurfaceClassifierAndMalformedEnabledAndPolishedPrompt() {
        let docsSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Slack migration - Google Docs",
            browserURL: "https://docs.google.com/document/d/1"
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: docsSurface), .other)
        XCTAssertEqual(
            CloudProcessingSupport.cleanupPromptProfile(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Slack migration - Google Docs",
                browserURL: "https://docs.google.com/document/d/1",
                emailMode: .nonEmail,
                surface: docsSurface
            ),
            .default
        )
        XCTAssertFalse(
            CloudProcessingSupport.isChatLikeContext(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Slack migration - Google Docs",
                browserURL: "https://docs.google.com/document/d/1"
            )
        )

        let badEnabledJSON = """
        [
          { "id": "bad-str", "scope": "other", "enabled": "false", "instruction": "skip" },
          { "id": "bad-num", "scope": "chat", "enabled": 0, "instruction": "skip" },
          { "id": "good-off", "scope": "email", "enabled": false, "instruction": "keep" },
          { "id": "good-default", "scope": "other", "instruction": "keep" }
        ]
        """
        let decoded = WritingStyleRuleEngine.decode(json: badEnabledJSON)
        XCTAssertEqual(decoded.map(\.id), ["good-off", "good-default"])
        XCTAssertFalse(decoded[0].enabled)
        XCTAssertTrue(decoded[1].enabled)

        XCTAssertEqual(
            CloudProcessingSupport.directAICleanupPrompt(for: .polished),
            CloudProcessingSupport.directAIPolishedCleanupInstruction
        )
        XCTAssertEqual(
            CloudProcessingSupport.directAICleanupPrompt(for: .clean),
            CloudProcessingSupport.directAICleanupInstruction
        )
    }

    @MainActor
    func testPipelineThreadsPolishedAndRespectsEligibilityAndContextGate() async {
        let slackRule = WritingStyleRule(
            id: "app-slack",
            scope: .app,
            appMatch: "Slack",
            label: "Slack",
            polishLevel: "polished",
            openingCase: .lowercase,
            trailingPeriod: .omit,
            instruction: "Keep it brief",
            enabled: true
        )
        let otherRule = WritingStyleRule(
            id: "surface-other",
            scope: .other,
            openingCase: .lowercase,
            trailingPeriod: .omit,
            instruction: "Surface note",
            enabled: true
        )

        var seenPolish: DictationPolishLevel?
        var seenInstruction: String?
        let raw = "send the acme report to the finance team tomorrow morning"
        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: false,
            lowLatencyMode: true,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.writingStyleRules = [slackRule, otherRule]
        pipeline.dictionaryTerms = ["Acme"]
        pipeline.eligibleDictionaryWrittenForms = []
        pipeline.directAICleanupWithStyleProvider = { _, _, _, styleInstruction, polishLevel in
            seenPolish = polishLevel
            seenInstruction = styleInstruction
            let reply = polishLevel == .polished
                ? "Send the acme finance report tomorrow."
                : "Send the acme report to the finance team tomorrow morning."
            return (text: reply, engineLabel: "OpenAI (gpt-4o-mini)")
        }

        let slackResult = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Slack",
            targetBundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "#general",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(
                transcript: raw,
                hot: ContextExtractor.HotContext(
                    appName: "Slack",
                    bundleId: "com.tinyspeck.slackmacgap",
                    windowTitle: "#general"
                )
            )
        )
        let slackOutcome = await pipeline.resolve(
            transcript: raw,
            result: slackResult,
            emailMode: .nonEmail
        )
        XCTAssertEqual(seenPolish, .polished)
        XCTAssertTrue(seenInstruction?.contains("Keep it brief") == true)
        XCTAssertEqual(slackOutcome.text, "send the acme finance report tomorrow")

        // Without window/app context, the "Everything else" rule must not fire.
        seenPolish = nil
        seenInstruction = nil
        let contextlessResult = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: nil
        )
        let noCtxOutcome = await pipeline.resolve(
            transcript: raw,
            result: contextlessResult,
            emailMode: .nonEmail
        )
        XCTAssertEqual(seenPolish, .clean)
        XCTAssertNil(seenInstruction)
        XCTAssertEqual(noCtxOutcome.text, "Send the acme report to the finance team tomorrow morning")

        // Non-nil packet built from empty HotContext() must also NOT activate "Everything else".
        let emptyHotPacket = ContextPacketBuilder.build(
            transcript: raw,
            hot: ContextExtractor.HotContext()
        )
        XCTAssertNil(WritingStyleRuleEngine.resolve(rules: [slackRule, otherRule], surface: emptyHotPacket.surface))
        seenPolish = nil
        seenInstruction = nil
        let emptyPacketResult = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: nil,
            targetBundleId: nil,
            windowTitle: nil,
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: emptyHotPacket
        )
        let emptyPacketOutcome = await pipeline.resolve(
            transcript: raw,
            result: emptyPacketResult,
            emailMode: .nonEmail
        )
        XCTAssertEqual(seenPolish, .clean)
        XCTAssertNil(seenInstruction)
        XCTAssertEqual(emptyPacketOutcome.text, "Send the acme report to the finance team tomorrow morning")
    }

    @MainActor
    func testPostProcessorSkipsWritingStyleRulesWhenDisabledForMemosOrCommands() async {
        let settings = SettingsManager.shared
        let originalRulesJSON = settings.writingStyleRulesJSON
        let originalAutoPunctuation = settings.autoPunctuationEnabled
        defer {
            settings.writingStyleRulesJSON = originalRulesJSON
            settings.autoPunctuationEnabled = originalAutoPunctuation
        }

        settings.autoPunctuationEnabled = true
        settings.writingStyleRules = [
            WritingStyleRule(
                id: "app-slack",
                scope: .app,
                appMatch: "Slack",
                label: "Slack",
                openingCase: .lowercase,
                trailingPeriod: .omit,
                enabled: true
            )
        ]

        let slackPacket = ContextPacketBuilder.build(
            transcript: "we shipped the build",
            hot: ContextExtractor.HotContext(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                windowTitle: "#general"
            )
        )
        let processor = PostProcessor(dictionaryStore: DictionaryStore())
        let shortMemoText = await processor.process(
            "we shipped the build",
            contextPacket: slackPacket,
            allowLocalDisfluencyClassifier: false,
            applyWritingStyleRules: false
        )
        XCTAssertEqual(shortMemoText, "We shipped the build")

        let shortDictationText = await processor.process(
            "we shipped the build",
            contextPacket: slackPacket,
            allowLocalDisfluencyClassifier: false,
            applyWritingStyleRules: true
        )
        XCTAssertEqual(shortDictationText, "we shipped the build")

        let longSentence = "we finished reviewing the quarterly roadmap with the team this morning and everything looks ready to ship"
        let longSlackPacket = ContextPacketBuilder.build(
            transcript: longSentence,
            hot: ContextExtractor.HotContext(
                appName: "Slack",
                bundleId: "com.tinyspeck.slackmacgap",
                windowTitle: "#general"
            )
        )
        let longMemoText = await processor.process(
            longSentence,
            contextPacket: longSlackPacket,
            allowLocalDisfluencyClassifier: false,
            applyWritingStyleRules: false
        )
        XCTAssertEqual(
            longMemoText,
            "We finished reviewing the quarterly roadmap with the team this morning and everything looks ready to ship."
        )

        let longDictationText = await processor.process(
            longSentence,
            contextPacket: longSlackPacket,
            allowLocalDisfluencyClassifier: false,
            applyWritingStyleRules: true
        )
        XCTAssertEqual(longDictationText, longSentence)
    }

    func testAuthoritativeEmailClassificationRejectsNonWebmailBrowserPages() {
        let negativeBrowserCases: [(appName: String, bundleId: String, title: String, url: String?)] = [
            ("Google Chrome", "com.google.Chrome", "How to export Proton Mail - ChatGPT", "https://chatgpt.com/c/123"),
            ("Brave Browser", "com.brave.Browser", "How to export Proton Mail - ChatGPT - Brave", nil),
            ("Google Chrome", "com.google.Chrome", "gmail - Google Search", "https://www.google.com/search?q=gmail"),
            ("Google Chrome", "com.google.Chrome", "Proton Mail - Wikipedia - Google Chrome", nil),
            ("Safari", "com.apple.Safari", "Phishing lookalike", "https://mail.google.com.evil.example/inbox"),
            ("Arc", "company.thebrowser.Browser", "Restore Gmail email formatting · Pull Request #80", "https://github.com/resonantcom/parakeet-swift/pull/80"),
            ("Safari", "com.apple.Safari", "Contact - bob@acme.com - Acme Mail Order", "https://acme.example/contact"),
        ]

        let polishSettings = DictationPolishSettings(chat: .clean, email: .polished, other: .verbatim)
        for sample in negativeBrowserCases {
            let surface = SurfaceClassifier.classify(
                appName: sample.appName,
                bundleId: sample.bundleId,
                windowTitle: sample.title,
                browserURL: sample.url
            )
            let scope = WritingStyleRuleEngine.effectiveSurfaceScope(for: surface)
            XCTAssertNotEqual(scope, .email, "Unexpected email scope for \(sample.title)")
            XCTAssertEqual(polishSettings.level(for: scope), .verbatim, "Expected Verbatim fallback for \(sample.title)")
            XCTAssertEqual(
                CloudProcessingSupport.cleanupPromptProfile(
                    appName: sample.appName,
                    bundleId: sample.bundleId,
                    windowTitle: sample.title,
                    browserURL: sample.url,
                    emailMode: .nonEmail,
                    surface: surface
                ),
                .default,
                "Unexpected email cleanup profile for \(sample.title)"
            )
        }

        let gmailSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Inbox - user@example.com - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox"
        )
        let gmailScope = WritingStyleRuleEngine.effectiveSurfaceScope(for: gmailSurface)
        XCTAssertEqual(gmailScope, .email)
        XCTAssertEqual(polishSettings.level(for: gmailScope), .polished)
    }

    func testDropboxAndLookalikeHostsPreserveOtherVerbatim() {
        let polishSettings = DictationPolishSettings(chat: .clean, email: .clean, other: .verbatim)
        let cases: [(String, String)] = [
            ("https://www.dropbox.com/home", "Home - Dropbox"),
            ("https://app.box.com/folder/0", "Files - Box"),
            ("https://www.slackware.org/", "Slackware Linux"),
            ("https://x.com.evil.example/thread", "Notes"),
        ]
        for (url, title) in cases {
            let surface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: title,
                browserURL: url
            )
            let scope = WritingStyleRuleEngine.effectiveSurfaceScope(for: surface)
            XCTAssertEqual(scope, .other, "Expected .other scope for \(url)")
            XCTAssertEqual(polishSettings.level(for: scope), .verbatim, "Expected .verbatim for \(url)")
        }
    }

    @MainActor
    func testNoBulletsRuleRejectsIntroducedListsAcrossInstructionAndPipeline() async {
        XCTAssertTrue(
            WritingStyleRuleEngine.introducedBulletList(
                original: "first item and second item",
                candidate: "- First item\n- Second item"
            )
        )
        XCTAssertTrue(
            WritingStyleRuleEngine.introducedBulletList(
                original: "first item and second item",
                candidate: "* First item\n* Second item"
            )
        )
        XCTAssertTrue(
            WritingStyleRuleEngine.introducedBulletList(
                original: "first item and second item",
                candidate: "+ First item\n+ Second item"
            )
        )
        XCTAssertTrue(
            WritingStyleRuleEngine.introducedBulletList(
                original: "first item and second item",
                candidate: "+\tFirst item"
            )
        )
        XCTAssertTrue(
            WritingStyleRuleEngine.introducedBulletList(
                original: "first item and second item",
                candidate: "• First item\n• Second item"
            )
        )
        XCTAssertTrue(
            WritingStyleRuleEngine.introducedBulletList(
                original: "first item and second item",
                candidate: "1. First item\n2. Second item"
            )
        )
        XCTAssertFalse(
            WritingStyleRuleEngine.introducedBulletList(
                original: "- First item\n- Second item",
                candidate: "- First item\n- Second item"
            )
        )
        XCTAssertFalse(
            WritingStyleRuleEngine.introducedBulletList(
                original: "we need two things today",
                candidate: "We need two things today."
            )
        )

        let explicitInstruction = CloudProcessingSupport.cleanupInstruction(
            for: .default,
            listIntent: .explicit,
            forbidLists: true
        )
        XCTAssertTrue(explicitInstruction.contains("NEVER format the output as bullet points or a numbered list"))
        XCTAssertFalse(explicitInstruction.contains("return them as markdown bullets"))

        let likelyInstruction = CloudProcessingSupport.cleanupInstruction(
            for: .default,
            listIntent: .likely,
            forbidLists: true
        )
        XCTAssertTrue(likelyInstruction.contains("NEVER format the output as bullet points or a numbered list"))
        XCTAssertFalse(likelyInstruction.contains("Use markdown bullets"))

        let slackNoBulletsRule = WritingStyleRule(
            id: "app-slack-no-bullets",
            scope: .app,
            appMatch: "Slack",
            label: "Slack",
            autoBullets: .off,
            enabled: true
        )
        var seenInstruction: String?
        let raw = "we need to ship the first item the second item and the third item tomorrow morning"
        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: false,
            lowLatencyMode: true,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.writingStyleRules = [slackNoBulletsRule]
        pipeline.directAICleanupWithStyleProvider = { _, _, _, styleInstruction, _ in
            seenInstruction = styleInstruction
            return (
                text: "- We need to ship the first item\n- The second item\n- The third item tomorrow morning",
                engineLabel: "OpenAI (gpt-4o-mini)"
            )
        }

        let slackResult = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Slack",
            targetBundleId: "com.tinyspeck.slackmacgap",
            windowTitle: "#general",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(
                transcript: raw,
                hot: ContextExtractor.HotContext(
                    appName: "Slack",
                    bundleId: "com.tinyspeck.slackmacgap",
                    windowTitle: "#general"
                )
            )
        )
        let outcome = await pipeline.resolve(
            transcript: raw,
            result: slackResult,
            emailMode: .nonEmail
        )
        XCTAssertTrue(seenInstruction?.contains("do not format as bullet points") == true)
        XCTAssertEqual(outcome.cleanup.accepted, false)
        XCTAssertEqual(outcome.cleanup.fallbackReason, "disallowed_bullet_list")
        XCTAssertEqual(outcome.cleanup.sanitizerRejectReason, "disallowed_bullet_list")
        XCTAssertFalse(outcome.text.contains("- We need"))
    }

    func testSiteRulesRankAboveBrowserWideRulesForExactAndSubdomainHosts() {
        let chromePolished = WritingStyleRule(
            id: "app-chrome",
            scope: .app,
            appMatch: "Google Chrome",
            label: "Chrome",
            polishLevel: "polished",
            enabled: true
        )
        let xVerbatim = WritingStyleRule(
            id: "app-x",
            scope: .app,
            appMatch: "x.com",
            label: "X",
            polishLevel: "verbatim",
            enabled: true
        )
        let exampleClean = WritingStyleRule(
            id: "app-example",
            scope: .app,
            appMatch: "example.com",
            label: "Example",
            polishLevel: "clean",
            enabled: true
        )
        let portalVerbatim = WritingStyleRule(
            id: "app-portal",
            scope: .app,
            appMatch: "portal.example.com",
            label: "Portal",
            polishLevel: "verbatim",
            enabled: true
        )

        let xSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Home / X",
            browserURL: "https://x.com/home"
        )
        let resolvedX = WritingStyleRuleEngine.resolve(
            rules: [chromePolished, xVerbatim],
            surface: xSurface
        )
        XCTAssertEqual(resolvedX?.id, "app-x")
        XCTAssertEqual(resolvedX?.resolvedPolishLevel, .verbatim)

        let portalSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Portal",
            browserURL: "https://portal.example.com/app"
        )
        let resolvedSubdomainOverBrowser = WritingStyleRuleEngine.resolve(
            rules: [chromePolished, exampleClean],
            surface: portalSurface
        )
        XCTAssertEqual(resolvedSubdomainOverBrowser?.id, "app-example")
        XCTAssertEqual(resolvedSubdomainOverBrowser?.resolvedPolishLevel, .clean)

        let resolvedExactSiteOverSubdomain = WritingStyleRuleEngine.resolve(
            rules: [chromePolished, exampleClean, portalVerbatim],
            surface: portalSurface
        )
        XCTAssertEqual(resolvedExactSiteOverSubdomain?.id, "app-portal")
        XCTAssertEqual(resolvedExactSiteOverSubdomain?.resolvedPolishLevel, .verbatim)
    }

    @MainActor
    func testLocalPipelineProtectsMixedCaseBrandsAndSharesPlusBulletRecognition() async throws {
        XCTAssertEqual(TextFormatter.ensuredTrailingPunctuation("+ Buy milk"), "+ Buy milk")
        XCTAssertEqual(TextFormatter.ensuredTrailingPunctuation("· Buy milk"), "· Buy milk")
        XCTAssertEqual(
            TextFormatter.flattenedLineBreaks("Items\n+ Milk\n+ Eggs"),
            "Items; Milk; Eggs"
        )

        let settings = SettingsManager.shared
        let originalRulesJSON = settings.writingStyleRulesJSON
        let originalAutoPunctuation = settings.autoPunctuationEnabled
        defer {
            settings.writingStyleRulesJSON = originalRulesJSON
            settings.autoPunctuationEnabled = originalAutoPunctuation
        }
        settings.autoPunctuationEnabled = true
        settings.writingStyleRules = []

        let casingProvider = StubFormattingPreferenceProvider(
            preferences: DictationFormattingPreferences(learnedWordCasings: ["iphone": "iPhone"])
        )
        let processor = PostProcessor(dictionaryStore: DictionaryStore())
        processor.formattingPreferenceProvider = casingProvider
        let neutralPacket = ContextPacketBuilder.build(
            transcript: "iphone works well",
            hot: ContextExtractor.HotContext(
                appName: "Notes",
                bundleId: "com.apple.Notes",
                windowTitle: "Quick Note"
            )
        )
        let out = await processor.process(
            "iphone works well",
            contextPacket: neutralPacket,
            allowLocalDisfluencyClassifier: false,
            applyWritingStyleRules: true
        )
        XCTAssertEqual(out, "iPhone works well.")
        XCTAssertEqual(casingProvider.preferences.learnedWordCasings["iphone"], "iPhone")

        let iphoneRegex = try NSRegularExpression(pattern: #"\biphone\b"#, options: [.caseInsensitive])
        let iphoneCorrection = DictionaryCorrectionSnapshot(
            spoken: "iphone",
            written: "iPhone",
            regex: iphoneRegex
        )
        let defaultConfig = PostProcessingConfiguration(
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true,
            localDisfluencyClassifierEnabled: false,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: true
        )
        let directBrand = PostProcessingPipeline.run(
            "iphone works well",
            configuration: defaultConfig,
            corrections: [iphoneCorrection],
            contextPacket: neutralPacket
        )
        XCTAssertEqual(directBrand.text, "iPhone works well.")

        let defaultList = PostProcessingPipeline.run(
            "plan: first check tests, second review diff, third ship it",
            configuration: defaultConfig,
            corrections: [],
            contextPacket: neutralPacket
        )
        XCTAssertEqual(defaultList.text, "Plan:\n1. Check tests,\n2. Review diff,\n3. Ship it")

        let lowercaseConfig = PostProcessingConfiguration(
            removeFillersEnabled: true,
            removeFalseStartsEnabled: true,
            localDisfluencyClassifierEnabled: false,
            itnEnabled: true,
            autoPunctuationEnabled: true,
            bulletPointsEnabled: true,
            learnedStylePolicy: StylePolicy(openingCase: .lowercase)
        )
        let lowercaseList = PostProcessingPipeline.run(
            "Plan: first check tests, second review diff, third ship it",
            configuration: lowercaseConfig,
            corrections: [],
            contextPacket: neutralPacket
        )
        XCTAssertEqual(lowercaseList.text, "plan:\n1. check tests,\n2. review diff,\n3. ship it")
    }

    func testBrowserSurfaceRoutingRequiresAuthoritativeHostEvidence() {
        let docsSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Slack migration guide",
            browserURL: "https://example.org/guide"
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: docsSurface), .other)

        let noURLBrowserSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Slack migration guide",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: noURLBrowserSurface), .other)

        let noURLChromeBetaSurface = SurfaceClassifier.classify(
            appName: "Google Chrome Beta",
            bundleId: "com.google.Chrome.beta",
            windowTitle: "Slack migration guide",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: noURLChromeBetaSurface), .other)

        let noURLChromeBetaNameOnly = SurfaceClassifier.classify(
            appName: "Google Chrome Beta",
            bundleId: nil,
            windowTitle: "Slack migration guide",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: noURLChromeBetaNameOnly), .other)

        let slackWebSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "General - Acme",
            browserURL: "https://app.slack.com/client/T1"
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: slackWebSurface), .chat)

        let xSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Home",
            browserURL: "https://x.com/home"
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: xSurface), .chat)

        for emailURL in [
            "https://app.tuta.com/mail",
            "https://app.hey.com/topics/inbox",
            "https://outlook.cloud.microsoft/mail/inbox",
            "https://www.icloud.com/mail",
            "https://www.fastmail.com/mail",
            "https://mail.zoho.eu/zm/",
            "https://mail.acme.com/owa/mail",
        ] {
            let emailSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Inbox",
                browserURL: emailURL
            )
            XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: emailSurface), .email, "Expected email scope for \(emailURL)")
        }

        for nonEmailURL in [
            "https://www.icloud.com/notes",
            "https://www.icloud.com/mailroom",
            "https://proton.me/mail",
        ] {
            let nonEmailSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Mail",
                browserURL: nonEmailURL
            )
            XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: nonEmailSurface), .other, "Expected other scope for \(nonEmailURL)")
        }

        let icloudTitleOnlySurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Mail - iCloud - Google Chrome",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: icloudTitleOnlySurface), .other)
    }

    @MainActor
    func testVerifiedWebmailURLRespectsEmailVerbatimWithoutAICall() async {
        let raw = "please review the updated quarterly launch plan before friday"
        let icloudMailURL = "https://www.icloud.com/mail"
        let hot = ContextExtractor.HotContext(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Mail - iCloud",
            browserURL: icloudMailURL
        )
        let result = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Google Chrome",
            targetBundleId: "com.google.Chrome",
            windowTitle: "Mail - iCloud",
            browserURL: icloudMailURL,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(transcript: raw, hot: hot)
        )

        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: false,
            lowLatencyMode: true,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.polishSettings = DictationPolishSettings(chat: .polished, email: .verbatim, other: .polished)
        pipeline.directAICleanupWithStyleProvider = { _, _, _, _, _ in
            XCTFail("Verified webmail Email Verbatim must not call AI cleanup")
            return (text: "Please review the updated quarterly launch plan before Friday.", engineLabel: "OpenAI")
        }

        let outcome = await pipeline.resolve(
            transcript: raw,
            result: result,
            emailMode: .fullEmail
        )
        XCTAssertEqual(outcome.cleanup.fallbackReason, "polish_verbatim")
    }

    @MainActor
    func testEmailNormalizationStillEnforcesLocalAndFallbackStylePolicy() async {
        let emailLowerRule = WritingStyleRule(
            id: "surface-email",
            scope: .email,
            openingCase: .lowercase,
            trailingPeriod: .omit,
            enabled: true
        )
        let raw = "please review the updated quarterly launch plan before friday"
        let mailResult = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Mail",
            targetBundleId: "com.apple.mail",
            windowTitle: "New Message",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(
                transcript: raw,
                hot: ContextExtractor.HotContext(
                    appName: "Mail",
                    bundleId: "com.apple.mail",
                    windowTitle: "New Message"
                )
            )
        )

        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: false,
            lowLatencyMode: true,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.writingStyleRules = [emailLowerRule]
        pipeline.autoPunctuationEnabled = true
        pipeline.polishSettings = DictationPolishSettings(chat: .clean, email: .verbatim, other: .clean)

        let verbatimOutcome = await pipeline.resolve(
            transcript: raw,
            result: mailResult,
            emailMode: .fullEmail
        )
        XCTAssertEqual(verbatimOutcome.cleanup.fallbackReason, "polish_verbatim")
        XCTAssertEqual(verbatimOutcome.text, raw)

        // Offline/disabled cleanup path under Clean still preserves lowercase and omit-period rules.
        pipeline.polishSettings = DictationPolishSettings(chat: .clean, email: .clean, other: .clean)
        let offlineOutcome = await pipeline.resolve(
            transcript: raw,
            result: mailResult,
            emailMode: .fullEmail
        )
        XCTAssertEqual(offlineOutcome.cleanup.fallbackReason, "cloud_disabled")
        XCTAssertEqual(offlineOutcome.text, raw)

        // Direct AI fallback (e.g. empty output) must also preserve the Email style policy after normalization.
        pipeline.directAICleanupWithStyleProvider = { _, _, _, _, _ in
            (text: "   ", engineLabel: "OpenAI (gpt-4o-mini)")
        }
        let fallbackOutcome = await pipeline.resolve(
            transcript: raw,
            result: mailResult,
            emailMode: .fullEmail
        )
        XCTAssertEqual(fallbackOutcome.cleanup.fallbackReason, "empty-output")
        XCTAssertEqual(fallbackOutcome.text, raw)
    }

    func testFuzzyAppMatchRequiresTokenBoundariesAndOutermostWebAreaURL() {
        let edgePolished = WritingStyleRule(
            id: "app-edge",
            scope: .app,
            appMatch: "Edge",
            label: "Edge",
            polishLevel: "polished",
            enabled: true
        )
        let slackRule = WritingStyleRule(
            id: "app-slack-tok",
            scope: .app,
            appMatch: "Slack",
            label: "Slack",
            enabled: true
        )

        let ledger = SurfaceClassifier.classify(
            appName: "Ledger Live",
            bundleId: "com.ledger.live",
            windowTitle: "Accounts",
            browserURL: nil
        )
        XCTAssertNil(WritingStyleRuleEngine.resolve(rules: [edgePolished], surface: ledger))

        let edge = SurfaceClassifier.classify(
            appName: "Microsoft Edge",
            bundleId: "com.microsoft.edgemac",
            windowTitle: "New Tab",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.resolve(rules: [edgePolished], surface: edge)?.id, "app-edge")

        let slackware = SurfaceClassifier.classify(
            appName: "Slackware",
            bundleId: "org.slackware.client",
            windowTitle: "Installer",
            browserURL: nil
        )
        XCTAssertNil(WritingStyleRuleEngine.resolve(rules: [slackRule], surface: slackware))

        // Outermost AXWebArea resolution prevents cross-origin iframes from overriding the outer host.
        XCTAssertEqual(
            ContextExtractor.resolveOutermostWebAreaURL(
                ancestors: [
                    .init(role: "AXTextField", url: nil),
                    .init(role: "AXWebArea", url: "https://ads.example.com/frame"),
                    .init(role: "AXGroup", url: nil),
                    .init(role: "AXWebArea", url: "https://portal.example.com/app"),
                ],
                reachedRoot: true
            ),
            "https://portal.example.com/app"
        )
        XCTAssertEqual(
            ContextExtractor.resolveOutermostWebAreaURL(
                ancestors: [
                    .init(role: "AXWebArea", url: "https://ads.example.com/frame"),
                    .init(role: "AXWebArea", url: nil),
                ],
                reachedRoot: true
            ),
            ""
        )
        XCTAssertEqual(
            ContextExtractor.resolveOutermostWebAreaURL(
                ancestors: [
                    .init(role: "AXWebArea", url: "about:srcdoc"),
                    .init(role: "AXWebArea", url: "https://mail.google.com/mail/u/0/#inbox"),
                ],
                reachedRoot: true
            ),
            "https://mail.google.com/mail/u/0/#inbox"
        )
        XCTAssertEqual(
            ContextExtractor.resolveOutermostWebAreaURL(
                ancestors: [
                    .init(role: "AXWebArea", url: "https://ads.example.com/frame"),
                ],
                reachedRoot: false
            ),
            ""
        )
        XCTAssertEqual(
            ContextExtractor.resolveOutermostWebAreaURL(
                ancestors: [
                    .init(role: "AXWebArea", url: "https://ads.example.com/frame"),
                    .init(role: nil, url: nil),
                ],
                reachedRoot: true
            ),
            ""
        )

        // Chrome fallback skips AXWebArea/unidentified subtrees and accepts only unfocused address-bar chrome.
        XCTAssertEqual(ContextExtractor.chromeWalkAction(forRole: nil), .skipChildren)
        XCTAssertEqual(ContextExtractor.chromeWalkAction(forRole: "AXWebArea"), .skipChildren)
        XCTAssertEqual(ContextExtractor.chromeWalkAction(forRole: "AXToolbar"), .continueTraversal)

        XCTAssertEqual(
            ContextExtractor.chromeAddressBarURL(
                from: .init(
                    role: "AXTextField",
                    identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD",
                    domIdentifier: nil,
                    description: "Address and Search",
                    title: nil,
                    placeholder: nil,
                    focusState: .unfocused,
                    matchesFocusedElement: false,
                    value: "https://mail.google.com/mail/u/0/#inbox"
                )
            ),
            "https://mail.google.com/mail/u/0/#inbox"
        )
        XCTAssertEqual(
            ContextExtractor.chromeAddressBarURL(
                from: .init(
                    role: "AXComboBox",
                    identifier: "urlbar-input",
                    domIdentifier: nil,
                    description: "Search or enter address",
                    title: nil,
                    placeholder: nil,
                    focusState: .unfocused,
                    matchesFocusedElement: false,
                    value: "portal.example.com/dashboard"
                )
            ),
            "https://portal.example.com/dashboard"
        )
        XCTAssertNil(
            ContextExtractor.chromeAddressBarURL(
                from: .init(
                    role: "AXTextField",
                    identifier: nil,
                    domIdentifier: nil,
                    description: "Address and search bar",
                    title: nil,
                    placeholder: nil,
                    focusState: .focused,
                    matchesFocusedElement: false,
                    value: "slack.com"
                )
            )
        )
        XCTAssertNil(
            ContextExtractor.chromeAddressBarURL(
                from: .init(
                    role: "AXTextField",
                    identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD",
                    domIdentifier: nil,
                    description: "Address and Search",
                    title: nil,
                    placeholder: nil,
                    focusState: .unknown,
                    matchesFocusedElement: false,
                    value: "https://portal.example.com"
                )
            )
        )
        XCTAssertNil(
            ContextExtractor.chromeAddressBarURL(
                from: .init(
                    role: "AXTextField",
                    identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD",
                    domIdentifier: nil,
                    description: "Address and Search",
                    title: nil,
                    placeholder: nil,
                    focusState: .unfocused,
                    matchesFocusedElement: true,
                    value: "https://portal.example.com"
                )
            )
        )
        XCTAssertNil(
            ContextExtractor.chromeAddressBarURL(
                from: .init(
                    role: "AXTextField",
                    identifier: "find-in-page-input",
                    domIdentifier: nil,
                    description: "Find in page",
                    title: nil,
                    placeholder: nil,
                    focusState: .unfocused,
                    matchesFocusedElement: false,
                    value: "https://ads.example.com/frame"
                )
            )
        )
    }

    func testBrowserURLCaptureSupportsChromeAndBraveVariants() {
        XCTAssertTrue(
            ContextExtractor.shouldCaptureBrowserURL(
                appName: "Google Chrome Beta",
                bundleId: "com.google.Chrome.beta"
            )
        )
        XCTAssertTrue(
            ContextExtractor.shouldCaptureBrowserURL(
                appName: "Brave Beta",
                bundleId: "com.brave.browser.beta"
            )
        )
        XCTAssertFalse(
            ContextExtractor.shouldCaptureBrowserURL(
                appName: "Slack",
                bundleId: "com.google.Chrome.app.slack"
            )
        )
        XCTAssertFalse(
            ContextExtractor.shouldCaptureBrowserURL(
                appName: "Notes",
                bundleId: "com.apple.Notes"
            )
        )
    }

    @MainActor
    func testNativeDocumentTitlesDoNotBypassEverythingElseVerbatim() async {
        let textEditSurface = SurfaceClassifier.classify(
            appName: "TextEdit",
            bundleId: "com.apple.TextEdit",
            windowTitle: "Reddit research.txt",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: textEditSurface), .other)

        let notesSurface = SurfaceClassifier.classify(
            appName: "Notes",
            bundleId: "com.apple.Notes",
            windowTitle: "Slack migration plan",
            browserURL: nil
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: notesSurface), .other)

        let chatCases: [(String, String?, String)] = [
            ("Slack", "com.tinyspeck.slackmacgap", "General"),
            ("Messages", "com.apple.MobileSMS", "Alice"),
            ("Signal", nil, "Alice"),
            ("Microsoft Teams", "com.microsoft.teams2", "Standup"),
        ]
        for (appName, bundleId, title) in chatCases {
            let nativeChat = SurfaceClassifier.classify(
                appName: appName,
                bundleId: bundleId,
                windowTitle: title,
                browserURL: nil
            )
            XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: nativeChat), .chat, "Expected .chat for \(appName)")
        }

        let chatPolishedRule = WritingStyleRule(
            id: "surface-chat",
            scope: .chat,
            openingCase: .lowercase,
            instruction: "Use casual chat tone",
            enabled: true
        )
        XCTAssertNil(
            WritingStyleRuleEngine.resolve(
                rules: [chatPolishedRule],
                surface: textEditSurface
            )
        )

        let raw = "please review the updated quarterly launch plan before friday"
        let textEditResult = TranscriptionResult(
            text: raw,
            rawTranscript: raw,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "TextEdit",
            targetBundleId: "com.apple.TextEdit",
            windowTitle: "Reddit research.txt",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(
                transcript: raw,
                hot: ContextExtractor.HotContext(
                    appName: "TextEdit",
                    bundleId: "com.apple.TextEdit",
                    windowTitle: "Reddit research.txt"
                )
            )
        )

        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: false,
            lowLatencyMode: true,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.writingStyleRules = [chatPolishedRule]
        pipeline.polishSettings = DictationPolishSettings(chat: .polished, email: .polished, other: .verbatim)
        pipeline.directAICleanupWithStyleProvider = { _, _, _, _, _ in
            XCTFail("Native document title under Everything else Verbatim must not call AI cleanup")
            return (text: "Please review the updated quarterly launch plan before Friday.", engineLabel: "OpenAI")
        }

        let outcome = await pipeline.resolve(
            transcript: raw,
            result: textEditResult,
            emailMode: .nonEmail
        )
        XCTAssertEqual(outcome.cleanup.fallbackReason, "polish_verbatim")
    }

    func testSingleWordAppRulesDoNotMatchTLDSuffixesOverBrowserVerbatim() {
        let chromeVerbatim = WritingStyleRule(
            id: "app-chrome",
            scope: .app,
            appMatch: "Google Chrome",
            label: "Google Chrome",
            polishLevel: "verbatim",
            enabled: true
        )
        let aiPolished = WritingStyleRule(
            id: "app-ai",
            scope: .app,
            appMatch: "AI",
            label: "AI",
            polishLevel: "polished",
            enabled: true
        )
        let malformedTld = WritingStyleRule(
            id: "app-dot-ai",
            scope: .app,
            appMatch: ".ai",
            label: ".ai",
            polishLevel: "polished",
            enabled: true
        )
        let exampleClean = WritingStyleRule(
            id: "app-example",
            scope: .app,
            appMatch: "example.com",
            label: "Example",
            polishLevel: "clean",
            enabled: true
        )
        let localhostClean = WritingStyleRule(
            id: "app-localhost",
            scope: .app,
            appMatch: "localhost",
            label: "Localhost",
            polishLevel: "clean",
            enabled: true
        )

        let perplexitySurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Perplexity",
            browserURL: "https://perplexity.ai/search"
        )
        let matchedPerplexity = WritingStyleRuleEngine.resolve(
            rules: [chromeVerbatim, aiPolished, malformedTld],
            surface: perplexitySurface
        )
        XCTAssertEqual(matchedPerplexity?.id, "app-chrome")
        XCTAssertEqual(matchedPerplexity?.resolvedPolishLevel, .verbatim)
        XCTAssertNil(
            WritingStyleRuleEngine.resolve(
                rules: [aiPolished, malformedTld],
                surface: perplexitySurface
            )
        )

        let subdomainSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Portal",
            browserURL: "https://portal.example.com/app"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.resolve(
                rules: [chromeVerbatim, exampleClean],
                surface: subdomainSurface
            )?.id,
            "app-example"
        )

        let localhostSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Dev",
            browserURL: "http://localhost:3000"
        )
        XCTAssertEqual(
            WritingStyleRuleEngine.resolve(
                rules: [chromeVerbatim, localhostClean],
                surface: localhostSurface
            )?.id,
            "app-localhost"
        )

        // Domains starting with com./org./win. also match exact hosts and subdomains over browser rules.
        let chromePolished = WritingStyleRule(
            id: "app-chrome-polished",
            scope: .app,
            appMatch: "Google Chrome",
            label: "Google Chrome",
            polishLevel: "polished",
            enabled: true
        )
        for prefixHost in ["org.example.com", "com.example.com", "win.example.com"] {
            let siteRule = WritingStyleRule(
                id: "site-\(prefixHost)",
                scope: .app,
                appMatch: prefixHost,
                label: prefixHost,
                polishLevel: "verbatim",
                enabled: true
            )
            let exactSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Portal",
                browserURL: "https://\(prefixHost)/app"
            )
            XCTAssertEqual(
                WritingStyleRuleEngine.resolve(rules: [chromePolished, siteRule], surface: exactSurface)?.id,
                "site-\(prefixHost)"
            )
            let subSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Sub",
                browserURL: "https://sub.\(prefixHost)/app"
            )
            XCTAssertEqual(
                WritingStyleRuleEngine.resolve(rules: [chromePolished, siteRule], surface: subSurface)?.id,
                "site-\(prefixHost)"
            )
        }

        // Canonical phrase casing restoration handles bridged non-ASCII strings with multiple matches safely.
        let bridgedInput = ("Café’s acme inc — we love ACME INC at https://example.com/acme and acme." as NSString) as String
        XCTAssertEqual(
            WritingStyleRuleEngine.restoreCanonicalCasings(
                bridgedInput,
                writtenForms: ["Acme", "Acme Inc"],
                learnedCasings: [:]
            ),
            "Café’s Acme Inc — we love Acme Inc at https://example.com/acme and Acme."
        )
    }

    func testChromeAddressBarSchemelessLocalhostAndIPv4PreserveVerbatimRules() {
        func makeAddressSample(_ value: String) -> ContextExtractor.BrowserChromeFieldSample {
            .init(
                role: "AXTextField",
                identifier: "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD",
                domIdentifier: nil,
                description: "Address and Search",
                title: nil,
                placeholder: nil,
                focusState: .unfocused,
                matchesFocusedElement: false,
                value: value
            )
        }

        let chromePolished = WritingStyleRule(
            id: "app-chrome-polished",
            scope: .app,
            appMatch: "Google Chrome",
            label: "Google Chrome",
            polishLevel: "polished",
            enabled: true
        )

        let localhostExtracted = ContextExtractor.chromeAddressBarURL(from: makeAddressSample("localhost:3000/app"))
        XCTAssertEqual(localhostExtracted, "http://localhost:3000/app")
        let localhostVerbatim = WritingStyleRule(
            id: "app-localhost-verbatim",
            scope: .app,
            appMatch: "localhost",
            label: "localhost",
            polishLevel: "verbatim",
            enabled: true
        )
        let localhostSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Local App",
            browserURL: localhostExtracted
        )
        let localhostMatched = WritingStyleRuleEngine.resolve(
            rules: [chromePolished, localhostVerbatim],
            surface: localhostSurface
        )
        XCTAssertEqual(localhostMatched?.id, "app-localhost-verbatim")
        XCTAssertEqual(localhostMatched?.resolvedPolishLevel, .verbatim)

        let ipv4Extracted = ContextExtractor.chromeAddressBarURL(from: makeAddressSample("127.0.0.1:8080/dashboard"))
        XCTAssertEqual(ipv4Extracted, "http://127.0.0.1:8080/dashboard")
        let ipv4Verbatim = WritingStyleRule(
            id: "app-ipv4-verbatim",
            scope: .app,
            appMatch: "127.0.0.1",
            label: "127.0.0.1",
            polishLevel: "verbatim",
            enabled: true
        )
        let ipv4Surface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Local Dashboard",
            browserURL: ipv4Extracted
        )
        let ipv4Matched = WritingStyleRuleEngine.resolve(
            rules: [chromePolished, ipv4Verbatim],
            surface: ipv4Surface
        )
        XCTAssertEqual(ipv4Matched?.id, "app-ipv4-verbatim")
        XCTAssertEqual(ipv4Matched?.resolvedPolishLevel, .verbatim)

        for invalid in ["localhost:99999", "localhost:0", "256.0.0.1", "01.02.03.04", "1.2.3.4.5", "café.swift"] {
            XCTAssertNil(
                ContextExtractor.chromeAddressBarURL(from: makeAddressSample(invalid)),
                "Expected nil for invalid address-bar value \(invalid)"
            )
        }

        // Internationalized domain names normalize to Punycode and match Punycode site rules end-to-end.
        let idnVerbatim = WritingStyleRule(
            id: "app-idn-verbatim",
            scope: .app,
            appMatch: "xn--bcher-kva.de",
            label: "Bücher",
            polishLevel: "verbatim",
            enabled: true
        )
        let idnExtracted = ContextExtractor.chromeAddressBarURL(from: makeAddressSample("bücher.de/shop"))
        XCTAssertEqual(idnExtracted, "https://xn--bcher-kva.de/shop")
        let idnPortExtracted = ContextExtractor.chromeAddressBarURL(from: makeAddressSample("bücher.de:8443/shop"))
        XCTAssertEqual(idnPortExtracted, "https://xn--bcher-kva.de:8443/shop")

        for url in [idnExtracted, idnPortExtracted, "https://bücher.de/shop"] {
            let idnSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Bücher",
                browserURL: url
            )
            let idnMatched = WritingStyleRuleEngine.resolve(
                rules: [chromePolished, idnVerbatim],
                surface: idnSurface
            )
            XCTAssertEqual(idnMatched?.id, "app-idn-verbatim")
            XCTAssertEqual(idnMatched?.resolvedPolishLevel, .verbatim)
        }

        // Single trailing DNS root dot matches canonical site rules and webmail detection; double trailing dot fails.
        let exampleVerbatim = WritingStyleRule(
            id: "app-example-verbatim",
            scope: .app,
            appMatch: "example.com",
            label: "example.com",
            polishLevel: "verbatim",
            enabled: true
        )
        let trailingDotSchemeless = ContextExtractor.chromeAddressBarURL(from: makeAddressSample("example.com./dashboard"))
        XCTAssertEqual(trailingDotSchemeless, "https://example.com/dashboard")
        let trailingDotIDNSchemeless = ContextExtractor.chromeAddressBarURL(from: makeAddressSample("bücher.de./shop"))
        XCTAssertEqual(trailingDotIDNSchemeless, "https://xn--bcher-kva.de/shop")

        let dotCases: [(String?, String)] = [
            ("https://example.com./", "app-example-verbatim"),
            (trailingDotSchemeless, "app-example-verbatim"),
            ("https://bücher.de./shop", "app-idn-verbatim"),
            (trailingDotIDNSchemeless, "app-idn-verbatim"),
        ]
        for (url, expectedRuleID) in dotCases {
            let dotSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Site",
                browserURL: url
            )
            let dotMatched = WritingStyleRuleEngine.resolve(
                rules: [chromePolished, exampleVerbatim, idnVerbatim],
                surface: dotSurface
            )
            XCTAssertEqual(dotMatched?.id, expectedRuleID, "Expected \(expectedRuleID) for \(url ?? "nil")")
            XCTAssertEqual(dotMatched?.resolvedPolishLevel, .verbatim)
        }

        XCTAssertTrue(EmailContextSupport.isVerifiedWebmailURL("https://mail.google.com./mail/u/0/"))
        let dotWebmailSurface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Inbox",
            browserURL: "https://mail.google.com./mail/u/0/"
        )
        XCTAssertEqual(dotWebmailSurface.kind, .email)
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: dotWebmailSurface), .email)

        for malformed in ["https://example.com../", "example.com../dashboard", "https://bücher.de../shop"] {
            XCTAssertNil(SurfaceClassifier.hostName(from: malformed))
            let badSurface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: "Tab",
                browserURL: malformed
            )
            let badMatched = WritingStyleRuleEngine.resolve(
                rules: [chromePolished, exampleVerbatim, idnVerbatim],
                surface: badSurface
            )
            XCTAssertEqual(badMatched?.id, "app-chrome-polished")
        }
        XCTAssertNil(ContextExtractor.chromeAddressBarURL(from: makeAddressSample("example.com../dashboard")))
        XCTAssertFalse(EmailContextSupport.isVerifiedWebmailURL("https://mail.google.com../mail/u/0/"))
    }

    func testOpeningCasePoliciesProtectNumericAndSchemelessURLPaths() {
        let protected = [
            "127.0.0.1:8080/Reports",
            "127.0.0.1:8080/reports",
            "192.168.1.5/Admin/Panel",
            "localhost:3000/Admin",
            "example.com/Reports",
        ]
        let lowerPolicy = StylePolicy(openingCase: .lowercase, listMarkers: .inherit, trailingPeriod: .inherit)
        let sentencePolicy = StylePolicy(openingCase: .sentenceCase, listMarkers: .inherit, trailingPeriod: .inherit)

        for sample in protected {
            XCTAssertEqual(WritingStyleRuleEngine.lowercasedOpening(in: sample), sample)
            XCTAssertEqual(
                WritingStyleRuleEngine.applyDeterministicFormatting(
                    sample,
                    policy: lowerPolicy,
                    autoPunctuationEnabled: false
                ),
                sample
            )
            XCTAssertTrue(WritingStyleRuleEngine.shouldSkipSentenceCaseOpening(in: sample))
            XCTAssertEqual(
                WritingStyleRuleEngine.applyDeterministicFormatting(
                    sample,
                    policy: sentencePolicy,
                    autoPunctuationEnabled: false
                ),
                sample
            )
        }
        XCTAssertEqual(
            WritingStyleRuleEngine.applyDeterministicFormatting(
                "Check 127.0.0.1:8080/Reports",
                policy: lowerPolicy,
                autoPunctuationEnabled: false
            ),
            "check 127.0.0.1:8080/Reports"
        )
    }

    @MainActor
    func testPolishedDirectCleanupRejectsInsertedAndDroppedNegation() async {
        func runPolished(transcript: String, candidate: String) async -> DictationCleanupPipeline.Outcome {
            let slackPolishedRule = WritingStyleRule(
                id: "app-slack-polished",
                scope: .app,
                appMatch: "Slack",
                label: "Slack",
                polishLevel: "polished",
                enabled: true
            )
            var pipeline = DictationCleanupPipeline(
                convexClient: ConvexClient(authManager: AuthManager()),
                cloudProcessingEnabled: false,
                lowLatencyMode: true,
                isLoggedIn: false,
                hasUnlimitedAccess: false,
                isProEntitlement: false,
                fallbackSenderName: nil,
                recentTexts: []
            )
            pipeline.writingStyleRules = [slackPolishedRule]
            pipeline.directAICleanupWithStyleProvider = { _, _, _, _, _ in
                (text: candidate, engineLabel: "OpenAI (gpt-4o-mini)")
            }
            let slackResult = TranscriptionResult(
                text: transcript,
                rawTranscript: transcript,
                duration: 1,
                captureDiagnostics: nil,
                recordingURL: nil,
                selectedText: nil,
                selectedRange: nil,
                targetApp: "Slack",
                targetBundleId: "com.tinyspeck.slackmacgap",
                windowTitle: "#general",
                browserURL: nil,
                codeFileName: nil,
                slackRecipient: nil,
                focusedFieldContent: nil,
                visibleTextSnippets: nil,
                contextPacket: ContextPacketBuilder.build(
                    transcript: transcript,
                    hot: ContextExtractor.HotContext(
                        appName: "Slack",
                        bundleId: "com.tinyspeck.slackmacgap",
                        windowTitle: "#general"
                    )
                )
            )
            return await pipeline.resolve(
                transcript: transcript,
                result: slackResult,
                emailMode: .nonEmail
            )
        }

        let affirmativeOutcome = await runPolished(
            transcript: "please make sure to send the report to the whole team before the end of the day",
            candidate: "Do not send the report."
        )
        XCTAssertEqual(affirmativeOutcome.cleanup.accepted, false)
        XCTAssertEqual(affirmativeOutcome.cleanup.fallbackReason, "negation-inserted")
        XCTAssertEqual(affirmativeOutcome.cleanup.sanitizerRejectReason, "negation-inserted")
        XCTAssertFalse(affirmativeOutcome.text.lowercased().contains("do not"))

        let negativeOutcome = await runPolished(
            transcript: "please make sure not to send the report to the whole team before the end of the day",
            candidate: "Send the report."
        )
        XCTAssertEqual(negativeOutcome.cleanup.accepted, false)
        XCTAssertEqual(negativeOutcome.cleanup.fallbackReason, "negation-dropped")
        XCTAssertEqual(negativeOutcome.cleanup.sanitizerRejectReason, "negation-dropped")
        XCTAssertTrue(negativeOutcome.text.lowercased().contains("not to send"))

        let noRefundsOutcome = await runPolished(
            transcript: "No refunds are allowed after the deadline.",
            candidate: "Refunds are allowed after the deadline."
        )
        XCTAssertEqual(noRefundsOutcome.cleanup.accepted, false)
        XCTAssertEqual(noRefundsOutcome.cleanup.fallbackReason, "negation-dropped")
        XCTAssertEqual(noRefundsOutcome.cleanup.sanitizerRejectReason, "negation-dropped")
        XCTAssertTrue(noRefundsOutcome.text.lowercased().contains("no refunds"))

        let againstInvoiceOutcome = await runPolished(
            transcript: "Please check the invoice against the contract.",
            candidate: "Please do not check the invoice against the contract."
        )
        XCTAssertEqual(againstInvoiceOutcome.cleanup.accepted, false)
        XCTAssertEqual(againstInvoiceOutcome.cleanup.fallbackReason, "negation-inserted")
        XCTAssertEqual(againstInvoiceOutcome.cleanup.sanitizerRejectReason, "negation-inserted")
        XCTAssertFalse(againstInvoiceOutcome.text.lowercased().contains("do not"))

        let multiNegationDroppedOutcome = await runPolished(
            transcript: "Please do not ship the order without a final review.",
            candidate: "Please ship the order without a final review."
        )
        XCTAssertEqual(multiNegationDroppedOutcome.cleanup.accepted, false)
        XCTAssertEqual(multiNegationDroppedOutcome.cleanup.fallbackReason, "negation-dropped")
        XCTAssertEqual(multiNegationDroppedOutcome.cleanup.sanitizerRejectReason, "negation-dropped")
        XCTAssertTrue(multiNegationDroppedOutcome.text.lowercased().contains("do not ship"))

        let multiNegationInsertedOutcome = await runPolished(
            transcript: "Please ship the order without a final review.",
            candidate: "Please do not ship the order without a final review."
        )
        XCTAssertEqual(multiNegationInsertedOutcome.cleanup.accepted, false)
        XCTAssertEqual(multiNegationInsertedOutcome.cleanup.fallbackReason, "negation-inserted")
        XCTAssertEqual(multiNegationInsertedOutcome.cleanup.sanitizerRejectReason, "negation-inserted")
        XCTAssertFalse(multiNegationInsertedOutcome.text.lowercased().contains("do not"))

        let storeExchangesOutcome = await runPolished(
            transcript: "The store offers exchanges, but sorry, no refunds.",
            candidate: "The store offers exchanges and refunds."
        )
        XCTAssertEqual(storeExchangesOutcome.cleanup.accepted, false)
        XCTAssertEqual(storeExchangesOutcome.cleanup.fallbackReason, "negation-dropped")
        XCTAssertEqual(storeExchangesOutcome.cleanup.sanitizerRejectReason, "negation-dropped")
        XCTAssertTrue(storeExchangesOutcome.text.lowercased().contains("no refunds"))
    }

    @MainActor
    func testMailspringClassifiesAsEmailInheritsEmailPolishAndSkipsEditExemplars() async {
        let mailspringSurface = SurfaceClassifier.classify(
            appName: "Mailspring",
            bundleId: "com.mailspring.mailspring",
            windowTitle: "Inbox - Mailspring",
            browserURL: nil
        )
        XCTAssertTrue(
            EmailContextSupport.isEmailContext(
                appName: "Mailspring",
                bundleId: "com.mailspring.mailspring",
                windowTitle: "Inbox - Mailspring",
                browserURL: nil
            )
        )
        XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: mailspringSurface), .email)
        XCTAssertFalse(PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(mailspringSurface))

        let emailSurfaceRule = WritingStyleRule(
            id: "surface-email",
            scope: .email,
            label: "Email",
            openingCase: .sentenceCase,
            trailingPeriod: .always,
            instruction: "Keep email tone warm",
            enabled: true
        )
        let otherSurfaceRule = WritingStyleRule(
            id: "surface-other",
            scope: .other,
            label: "Everything else",
            enabled: true
        )
        let resolvedSurfaceRule = WritingStyleRuleEngine.resolve(
            rules: [otherSurfaceRule, emailSurfaceRule],
            surface: mailspringSurface
        )
        XCTAssertEqual(resolvedSurfaceRule?.id, "surface-email")

        let mailspringAppRule = WritingStyleRule(
            id: "app-mailspring",
            scope: .app,
            appMatch: "Mailspring",
            label: "Mailspring",
            polishLevel: nil,
            openingCase: .lowercase,
            enabled: true
        )
        let resolvedAppRule = WritingStyleRuleEngine.resolve(
            rules: [emailSurfaceRule, mailspringAppRule],
            surface: mailspringSurface
        )
        XCTAssertEqual(resolvedAppRule?.id, "app-mailspring")
        XCTAssertNil(resolvedAppRule?.resolvedPolishLevel)

        var cleanupCalled = false
        var pipeline = DictationCleanupPipeline(
            convexClient: ConvexClient(authManager: AuthManager()),
            cloudProcessingEnabled: false,
            lowLatencyMode: true,
            isLoggedIn: false,
            hasUnlimitedAccess: false,
            isProEntitlement: false,
            fallbackSenderName: nil,
            recentTexts: []
        )
        pipeline.writingStyleRules = [emailSurfaceRule, otherSurfaceRule, mailspringAppRule]
        pipeline.polishSettings = DictationPolishSettings(chat: .clean, email: .verbatim, other: .clean)
        pipeline.directAICleanupWithStyleProvider = { _, _, _, _, _ in
            cleanupCalled = true
            return (text: "Should not run", engineLabel: "OpenAI (gpt-4o-mini)")
        }

        let transcript = "Please check the quarterly draft before noon so we can send it out to the whole team."
        let result = TranscriptionResult(
            text: transcript,
            rawTranscript: transcript,
            duration: 1,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: nil,
            selectedRange: nil,
            targetApp: "Mailspring",
            targetBundleId: "com.mailspring.mailspring",
            windowTitle: "Inbox - Mailspring",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil,
            contextPacket: ContextPacketBuilder.build(
                transcript: transcript,
                hot: ContextExtractor.HotContext(
                    appName: "Mailspring",
                    bundleId: "com.mailspring.mailspring",
                    windowTitle: "Inbox - Mailspring"
                )
            )
        )
        let outcome = await pipeline.resolve(
            transcript: transcript,
            result: result,
            emailMode: .fragment
        )
        XCTAssertFalse(cleanupCalled)
        XCTAssertEqual(outcome.cleanup.fallbackReason, "polish_verbatim")

        pipeline.polishSettings = DictationPolishSettings(chat: .clean, email: .clean, other: .verbatim)
        let cleanEmailOutcome = await pipeline.resolve(
            transcript: transcript,
            result: result,
            emailMode: .fragment
        )
        XCTAssertTrue(cleanupCalled)
        XCTAssertNotEqual(cleanEmailOutcome.cleanup.fallbackReason, "polish_verbatim")

        for (appName, bundleId) in [
            ("Mailbird", "com.mailbird.mailbird"),
            ("eM Client", "com.emclient.mail.client"),
        ] {
            let clientSurface = SurfaceClassifier.classify(
                appName: appName,
                bundleId: bundleId,
                windowTitle: "Inbox - \(appName)",
                browserURL: nil
            )
            XCTAssertEqual(WritingStyleRuleEngine.effectiveSurfaceScope(for: clientSurface), .email)
            XCTAssertFalse(PersonalizationMemoryStore.isSurfaceEligibleForEditExemplar(clientSurface))
        }
    }
}

@MainActor
private final class StubFormattingPreferenceProvider: FormattingPreferenceProviding {
    let preferences: DictationFormattingPreferences

    init(preferences: DictationFormattingPreferences) {
        self.preferences = preferences
    }

    func formattingPreferences(for surface: SurfaceDescriptor) -> DictationFormattingPreferences {
        preferences
    }
}
