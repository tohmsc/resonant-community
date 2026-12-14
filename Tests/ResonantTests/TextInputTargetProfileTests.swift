import Foundation
import XCTest
@testable import Resonant

final class TextInputTargetProfileTests: XCTestCase {

    func testClaudeWebDisablesAXInsertionAndComposerContext() {
        let profile = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Claude",
            browserURL: "https://claude.ai/chat/abc"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.capturesFocusedFieldValue)
        XCTAssertFalse(profile.collectsVisibleTextSnippets)
        XCTAssertFalse(profile.requiresVerifiedKeyboardDelivery)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(220))
    }

    func testCodexUsesKeyboardPasteWithoutAXInsertion() {
        let profile = TextInputTargetProfile(
            bundleID: "com.openai.codex",
            windowTitle: "Codex"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.prefersDirectTyping)
        XCTAssertFalse(profile.requiresVerifiedKeyboardDelivery)
        XCTAssertFalse(profile.capturesFocusedFieldValue)
        XCTAssertFalse(profile.collectsVisibleTextSnippets)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(180))
    }

    func testConductorAppUsesAXInsertionFirst() {
        let profile = TextInputTargetProfile(
            bundleID: "com.conductor.app",
            windowTitle: "CMUX"
        )

        XCTAssertEqual(profile.kind, .cmuxApp)
        // Conductor is a Tauri/WKWebView (WebKit) app, not Chromium/Electron.
        // WebKit honors AX value writes (they fire DOM input events) and that
        // path is immune to Secure Event Input from Conductor's terminal panes,
        // so it must NOT bypass AX insertion. (Cmd+V remains the fallback.)
        XCTAssertFalse(profile.bypassesAXValueInsertion)
        XCTAssertTrue(profile.bypassesCorrectionReadback)
        XCTAssertFalse(profile.prefersDirectTyping)
        XCTAssertFalse(profile.requiresVerifiedKeyboardDelivery)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(180))
    }

    func testGoogleDocsWebDisablesAXInsertionButKeepsContextCapture() {
        let profile = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Quarterly Plan - Google Docs",
            browserURL: "https://docs.google.com/document/d/123/edit"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.bypassesCorrectionReadback)
        XCTAssertFalse(profile.prefersDirectTyping)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(80))
    }

    func testGmailWebBypassesAXInsertionButAllowsCorrectionReadback() {
        let profile = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Follow up - Gmail",
            browserURL: "https://mail.google.com/mail/u/0/#inbox"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.bypassesCorrectionReadback)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
    }

    func testGoogleDocsWindowTitleFallbackDisablesAXInsertion() {
        let profile = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Meeting Notes - Google Docs"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.isChatComposerSurface)
    }

    func testBraveWindowTitleFallbackUsesBrowserClassification() {
        let profile = TextInputTargetProfile(
            bundleID: "com.brave.Browser",
            windowTitle: "Meeting Notes - Google Docs"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.isChatComposerSurface)
    }

    func testLinkedInWebDisablesAXInsertionWithoutSuppressingContextCapture() {
        let profile = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Messaging | LinkedIn",
            browserURL: "https://www.linkedin.com/messaging/thread/123"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertFalse(profile.bypassesCorrectionReadback)
        XCTAssertFalse(profile.prefersDirectTyping)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
        XCTAssertFalse(profile.isChatComposerSurface)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(220))
    }

    func testDiscordDesktopDisablesAXInsertionAndComposerContext() {
        let profile = TextInputTargetProfile(
            bundleID: "com.hnc.discord",
            windowTitle: "Discord"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertTrue(profile.bypassesCorrectionReadback)
        XCTAssertFalse(profile.capturesFocusedFieldValue)
        XCTAssertFalse(profile.collectsVisibleTextSnippets)
    }

    func testGhosttyPrefersDirectTypingWithoutSuppressingContextCapture() {
        let profile = TextInputTargetProfile(
            bundleID: "com.mitchellh.ghostty",
            windowTitle: "Ghostty"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertTrue(profile.bypassesCorrectionReadback)
        XCTAssertTrue(profile.prefersDirectTyping)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(80))
    }

    func testVSCodeBypassesAXAndUsesKeyboardPaste() {
        let profile = TextInputTargetProfile(
            bundleID: "com.microsoft.VSCode",
            windowTitle: "my-project — Visual Studio Code"
        )

        XCTAssertTrue(profile.bypassesAXValueInsertion)
        XCTAssertTrue(profile.bypassesCorrectionReadback)
        XCTAssertFalse(profile.prefersDirectTyping)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
        XCTAssertFalse(profile.isChatComposerSurface)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(80))
    }

    func testFirefoxEngineBypassesAXInsertionButKeepsContextCapture() {
        let firefox = TextInputTargetProfile(
            bundleID: "org.mozilla.firefox",
            windowTitle: "GitHub - Firefox"
        )
        XCTAssertTrue(firefox.bypassesAXValueInsertion)
        XCTAssertFalse(firefox.prefersDirectTyping)
        XCTAssertTrue(firefox.capturesFocusedFieldValue)
        XCTAssertTrue(firefox.collectsVisibleTextSnippets)

        let zen = TextInputTargetProfile(
            bundleID: "app.zen-browser.desktop",
            windowTitle: "GitHub - Zen"
        )
        XCTAssertTrue(zen.bypassesAXValueInsertion)
        XCTAssertFalse(zen.prefersDirectTyping)
        XCTAssertTrue(zen.capturesFocusedFieldValue)

        // Firefox's other channels share its engine and its insertion quirk.
        for bundleID in ["org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"] {
            let channel = TextInputTargetProfile(bundleID: bundleID, windowTitle: "GitHub")
            XCTAssertTrue(channel.bypassesAXValueInsertion, bundleID)
            XCTAssertFalse(channel.prefersDirectTyping, bundleID)
            XCTAssertTrue(channel.capturesFocusedFieldValue, bundleID)
        }
    }

    func testUnknownSurfaceKeepsRichContextAndAXInsertion() {
        let profile = TextInputTargetProfile(
            bundleID: "com.apple.TextEdit",
            windowTitle: "Notes"
        )

        XCTAssertFalse(profile.bypassesAXValueInsertion)
        XCTAssertTrue(profile.capturesFocusedFieldValue)
        XCTAssertTrue(profile.collectsVisibleTextSnippets)
        XCTAssertEqual(profile.autoSendDelay, .milliseconds(80))
    }

    func testTerminalBundleMatchingIsCaseInsensitive() {
        for bundleID in ["com.apple.Terminal", "dev.warp.Warp-Stable"] {
            let profile = TextInputTargetProfile(bundleID: bundleID, windowTitle: "Shell")
            XCTAssertEqual(profile.kind, .terminalApp, bundleID)
            XCTAssertTrue(profile.bypassesAXValueInsertion, bundleID)
            XCTAssertTrue(profile.prefersDirectTyping, bundleID)
        }
    }

    func testHeyMailTitleMatchesWithoutSubstringFalsePositives() {
        let falsePositive = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "They shipped a new architecture"
        )
        XCTAssertEqual(falsePositive.kind, .unknown)

        let heyMail = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Imbox - HEY"
        )
        XCTAssertEqual(heyMail.kind, .webMailClient)
    }

    func testT3CodeDesktopBypassesAXAndResolvesToUnverifiableDelivery() {
        for bundleID in ["com.t3tools.t3code", "com.t3tools.t3code.beta", "com.t3tools.t3code.dev"] {
            let profile = TextInputTargetProfile(bundleID: bundleID, windowTitle: "parakeet-swift")
            XCTAssertEqual(profile.kind, .electronEditorApp, bundleID)
            XCTAssertTrue(profile.bypassesAXValueInsertion, bundleID)
            XCTAssertTrue(profile.bypassesCorrectionReadback, bundleID)
            XCTAssertFalse(profile.prefersDirectTyping, bundleID)
            XCTAssertFalse(profile.requiresVerifiedKeyboardDelivery, bundleID)
            XCTAssertTrue(profile.capturesFocusedFieldValue, bundleID)
            XCTAssertTrue(profile.collectsVisibleTextSnippets, bundleID)
            XCTAssertEqual(profile.autoSendDelay, .milliseconds(80), bundleID)

            XCTAssertFalse(
                PasteManager.shouldCaptureVerificationSnapshot(
                    bypassesAXValueInsertion: profile.bypassesAXValueInsertion,
                    requiresVerifiedKeyboardDelivery: profile.requiresVerifiedKeyboardDelivery,
                    isSelfTargeting: false
                ),
                bundleID
            )
            XCTAssertFalse(
                PasteManager.shouldCaptureCorrectionReceiptSnapshot(
                    bypassesCorrectionReadback: profile.bypassesCorrectionReadback,
                    isSelfTargeting: false
                ),
                bundleID
            )
        }

        let reason = PasteManager.missingReadbackReason(
            readbackExpected: false,
            hadAdvisorySnapshot: false,
            isSelfTargeting: false
        )
        XCTAssertEqual(reason, .targetBypassesReadback)
        let outcome = PasteManager.DeliveryOutcome(delivered: true, receipt: nil, unconfirmedReason: reason)
        XCTAssertEqual(outcome.verification, .unverifiable)
        XCTAssertFalse(outcome.verification.needsRecovery)
        XCTAssertTrue(outcome.verification.holdsRecoveryCopy)
    }

    func testT3WebHostAndBrowserTitleBypassAXAndCorrectionReadback() {
        let chatURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "T3 Chat",
            browserURL: "https://t3.chat/chat/123"
        )
        let codesURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "T3",
            browserURL: "https://t3.codes/"
        )
        let t3CodeTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "parakeet-swift — T3 Code"
        )
        let t3ChatTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "New chat - T3 Chat"
        )

        for profile in [chatURL, codesURL, t3CodeTitle, t3ChatTitle] {
            XCTAssertEqual(profile.kind, .t3Web)
            XCTAssertTrue(profile.bypassesAXValueInsertion)
            XCTAssertTrue(profile.bypassesCorrectionReadback)
            XCTAssertEqual(profile.autoSendDelay, .milliseconds(220))
        }
    }

    func testGrokBotDesktopBundleIDsBypassAXAndCorrectionReadback() {
        for bundleID in [
            "ai.x.Grok",
            "com.xai.grok",
            "ai.x.GrokBot",
            "com.xai.grokbot",
            "com.x.grokbot",
            "com.electron.grokbot",
        ] {
            let profile = TextInputTargetProfile(bundleID: bundleID, windowTitle: "GrokBot")
            XCTAssertEqual(profile.kind, .grokBotApp, bundleID)
            XCTAssertTrue(profile.bypassesAXValueInsertion, bundleID)
            XCTAssertTrue(profile.bypassesCorrectionReadback, bundleID)
            XCTAssertFalse(profile.prefersDirectTyping, bundleID)
            XCTAssertFalse(profile.requiresVerifiedKeyboardDelivery, bundleID)
            XCTAssertEqual(profile.autoSendDelay, .milliseconds(180), bundleID)
        }
    }

    func testGrokWebHostXPathAndBrowserTitleBypassAXWithoutFalsePositives() {
        let grokDotCom = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Grok",
            browserURL: "https://grok.com/chat/123"
        )
        let xGrok = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "X",
            browserURL: "https://x.com/i/grok"
        )
        let xTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Grok / X - Google Chrome"
        )
        let summaryTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Summary - Grok"
        )
        let grokBotTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "GrokBot - Google Chrome"
        )

        for profile in [grokDotCom, xGrok, xTitle, summaryTitle, grokBotTitle] {
            XCTAssertEqual(profile.kind, .grokWeb)
            XCTAssertTrue(profile.bypassesAXValueInsertion)
            XCTAssertTrue(profile.bypassesCorrectionReadback)
            XCTAssertEqual(profile.autoSendDelay, .milliseconds(220))
        }

        let falsePositive = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Understanding grokking in neural networks - Google Chrome"
        )
        XCTAssertEqual(falsePositive.kind, .unknown)
    }

    func testBundleURLDetectsElectronCEFAndNamedAppsWithoutAffectingNativeOrBrowsers() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(
            "TextInputTargetProfileTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func makeAppBundle(named name: String, framework: String? = nil) throws -> URL {
            let appURL = root.appendingPathComponent("\(name).app", isDirectory: true)
            let frameworksURL = appURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
            try fm.createDirectory(at: frameworksURL, withIntermediateDirectories: true)
            if let framework {
                try fm.createDirectory(
                    at: frameworksURL.appendingPathComponent(framework, isDirectory: true),
                    withIntermediateDirectories: true
                )
            }
            return appURL
        }

        let electronApp = try makeAppBundle(
            named: "CustomElectron",
            framework: "Electron Framework.framework"
        )
        let cefApp = try makeAppBundle(
            named: "CustomCEF",
            framework: "Chromium Embedded Framework.framework"
        )
        let grokBotApp = try makeAppBundle(named: "GrokBot")
        let grokSpaceApp = try makeAppBundle(named: "Grok Bot")
        let t3BetaApp = try makeAppBundle(named: "T3 Code (Beta)")
        let nativeNotesApp = try makeAppBundle(named: "Notes")

        let electronProfile = TextInputTargetProfile(bundleID: "com.example.unknown-electron", bundleURL: electronApp)
        XCTAssertEqual(electronProfile.kind, .electronEditorApp)
        XCTAssertTrue(electronProfile.bypassesAXValueInsertion)
        XCTAssertTrue(electronProfile.bypassesCorrectionReadback)

        let cefProfile = TextInputTargetProfile(bundleID: "com.example.unknown-cef", bundleURL: cefApp)
        XCTAssertEqual(cefProfile.kind, .electronEditorApp)
        XCTAssertTrue(cefProfile.bypassesAXValueInsertion)
        XCTAssertTrue(cefProfile.bypassesCorrectionReadback)

        for url in [grokBotApp, grokSpaceApp] {
            let profile = TextInputTargetProfile(bundleID: "com.example.unknown-grok", bundleURL: url)
            XCTAssertEqual(profile.kind, .grokBotApp)
            XCTAssertTrue(profile.bypassesAXValueInsertion)
            XCTAssertTrue(profile.bypassesCorrectionReadback)
        }

        let t3BetaProfile = TextInputTargetProfile(bundleID: "com.example.unknown-t3", bundleURL: t3BetaApp)
        XCTAssertEqual(t3BetaProfile.kind, .electronEditorApp)
        XCTAssertTrue(t3BetaProfile.bypassesAXValueInsertion)
        XCTAssertTrue(t3BetaProfile.bypassesCorrectionReadback)

        let nativeProfile = TextInputTargetProfile(bundleID: "com.example.notes", bundleURL: nativeNotesApp)
        XCTAssertEqual(nativeProfile.kind, .unknown)
        XCTAssertFalse(nativeProfile.bypassesAXValueInsertion)
        XCTAssertFalse(nativeProfile.bypassesCorrectionReadback)

        let chromeWithBundleURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "New Tab",
            bundleURL: electronApp
        )
        XCTAssertEqual(chromeWithBundleURL.kind, .unknown)

        let conductorWithBundleURL = TextInputTargetProfile(
            bundleID: "com.conductor.app",
            windowTitle: "Conductor",
            bundleURL: electronApp
        )
        XCTAssertEqual(conductorWithBundleURL.kind, .cmuxApp)
        XCTAssertFalse(conductorWithBundleURL.bypassesAXValueInsertion)
    }

    func testMicrosoftWordAndOfficeAppsBypassAXAndCorrectionReadback() {
        for bundleID in [
            "com.microsoft.Word",
            "com.microsoft.word",
            "com.microsoft.Powerpoint",
            "com.microsoft.Excel",
            "com.microsoft.onenote.mac",
        ] {
            let profile = TextInputTargetProfile(bundleID: bundleID, windowTitle: "Document.docx")
            XCTAssertEqual(profile.kind, .microsoftOfficeApp, bundleID)
            XCTAssertTrue(profile.bypassesAXValueInsertion, bundleID)
            XCTAssertTrue(profile.bypassesCorrectionReadback, bundleID)
            XCTAssertFalse(profile.prefersDirectTyping, bundleID)
            XCTAssertFalse(profile.requiresVerifiedKeyboardDelivery, bundleID)
            XCTAssertTrue(profile.capturesFocusedFieldValue, bundleID)
            XCTAssertTrue(profile.collectsVisibleTextSnippets, bundleID)
            XCTAssertFalse(profile.isChatComposerSurface, bundleID)
            XCTAssertEqual(profile.autoSendDelay, .milliseconds(80), bundleID)
            XCTAssertFalse(
                PasteManager.shouldAttemptAccessibilityDelivery(
                    deliveryMode: .automatic,
                    bypassesAXValueInsertion: profile.bypassesAXValueInsertion,
                    containsMarkdownLinks: false
                ),
                bundleID
            )
            XCTAssertFalse(
                PasteManager.shouldRestoreSelectionRangeForKeyboardDelivery(
                    containsMarkdownLinks: true,
                    bypassesAXValueInsertion: profile.bypassesAXValueInsertion,
                    selectedRange: SelectionRange(location: 4, length: 5)
                ),
                bundleID
            )
            XCTAssertFalse(
                PasteManager.shouldRestoreSelectionRangeForKeyboardDelivery(
                    containsMarkdownLinks: false,
                    bypassesAXValueInsertion: profile.bypassesAXValueInsertion,
                    selectedRange: SelectionRange(location: 4, length: 0)
                ),
                bundleID
            )
            XCTAssertFalse(
                PasteManager.shouldCaptureVerificationSnapshot(
                    bypassesAXValueInsertion: profile.bypassesAXValueInsertion,
                    requiresVerifiedKeyboardDelivery: profile.requiresVerifiedKeyboardDelivery,
                    isSelfTargeting: false
                ),
                bundleID
            )
            XCTAssertFalse(
                PasteManager.shouldCaptureCorrectionReceiptSnapshot(
                    bypassesCorrectionReadback: profile.bypassesCorrectionReadback,
                    isSelfTargeting: false
                ),
                bundleID
            )
        }
    }

    func testMicrosoftWordWebBypassesAXWithoutFalsePositives() {
        let wordCloudURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Proposal.docx",
            browserURL: "https://word.cloud.microsoft/"
        )
        let wordEditLiveURL = TextInputTargetProfile(
            bundleID: "com.apple.Safari",
            windowTitle: "Report.docx",
            browserURL: "https://word-edit.officeapps.live.com/we/wordeditorframe.aspx"
        )
        let wordBrowserTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Quarterly Report.docx - Microsoft Word"
        )
        let wordChromeTabTitle = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Quarterly Report.docx - Microsoft Word - Google Chrome"
        )

        for profile in [wordCloudURL, wordEditLiveURL, wordBrowserTitle, wordChromeTabTitle] {
            XCTAssertEqual(profile.kind, .microsoftOfficeApp)
            XCTAssertTrue(profile.bypassesAXValueInsertion)
            XCTAssertTrue(profile.bypassesCorrectionReadback)
            XCTAssertFalse(profile.isChatComposerSurface)
            XCTAssertEqual(profile.autoSendDelay, .milliseconds(80))
        }

        let outlook = TextInputTargetProfile(bundleID: "com.microsoft.Outlook", windowTitle: "Inbox")
        XCTAssertEqual(outlook.kind, .unknown)
        XCTAssertFalse(outlook.bypassesAXValueInsertion)

        let vscode = TextInputTargetProfile(bundleID: "com.microsoft.VSCode", windowTitle: "Code")
        XCTAssertEqual(vscode.kind, .electronEditorApp)

        let googleSearchWordEnDash = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "How to use Microsoft Word \u{2013} Google Search",
            browserURL: "https://www.google.com/search?q=how+to+use+microsoft+word"
        )
        let googleSearchWordHyphen = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "How to use Microsoft Word - Google Search"
        )
        let exactSearchWithURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Microsoft Word - Google Search",
            browserURL: "https://www.google.com/search?q=Microsoft+Word"
        )
        let exactSearchWithoutURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Microsoft Word - Google Search"
        )
        let bareSearchWithURL = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Microsoft Word",
            browserURL: "https://www.google.com/search?q=Microsoft+Word"
        )
        for nonWordProfile in [
            googleSearchWordEnDash, googleSearchWordHyphen,
            exactSearchWithURL, exactSearchWithoutURL, bareSearchWithURL,
        ] {
            XCTAssertEqual(nonWordProfile.kind, .unknown)
            XCTAssertFalse(nonWordProfile.bypassesAXValueInsertion)
            XCTAssertFalse(nonWordProfile.bypassesCorrectionReadback)
        }

        for title in ["Wordle - Google Chrome", "WordPress Dashboard - Google Chrome"] {
            let nonWord = TextInputTargetProfile(bundleID: "com.google.Chrome", windowTitle: title)
            XCTAssertEqual(nonWord.kind, .unknown, title)
        }

        let firefoxWordOnline = TextInputTargetProfile(
            bundleID: "org.mozilla.firefox",
            windowTitle: "Proposal.docx",
            browserURL: "https://word.cloud.microsoft/"
        )
        XCTAssertEqual(firefoxWordOnline.kind, .microsoftOfficeApp)
        XCTAssertTrue(firefoxWordOnline.bypassesAXValueInsertion)
        XCTAssertTrue(firefoxWordOnline.bypassesCorrectionReadback)

        let zenWordTitle = TextInputTargetProfile(
            bundleID: "app.zen-browser.desktop",
            windowTitle: "Report.docx - Microsoft Word",
            browserURL: nil
        )
        XCTAssertEqual(zenWordTitle.kind, .microsoftOfficeApp)
        XCTAssertTrue(zenWordTitle.bypassesAXValueInsertion)
        XCTAssertTrue(zenWordTitle.bypassesCorrectionReadback)

        let firefoxSearchTitle = TextInputTargetProfile(
            bundleID: "org.mozilla.firefox",
            windowTitle: "Microsoft Word - Google Search",
            browserURL: "https://www.google.com/search?q=Microsoft+Word"
        )
        XCTAssertEqual(firefoxSearchTitle.kind, .firefoxEngineBrowser)

        let firefoxGitHub = TextInputTargetProfile(
            bundleID: "org.mozilla.firefox",
            windowTitle: "GitHub - Mozilla Firefox",
            browserURL: "https://github.com/org/repo"
        )
        XCTAssertEqual(firefoxGitHub.kind, .firefoxEngineBrowser)

        let outlookDocInWordChrome = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Outlook migration.docx - Microsoft Word"
        )
        let outlookDocInWordChromeFull = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Outlook migration.docx - Microsoft Word - Google Chrome"
        )
        for profile in [outlookDocInWordChrome, outlookDocInWordChromeFull] {
            XCTAssertEqual(profile.kind, .microsoftOfficeApp)
            XCTAssertTrue(profile.bypassesAXValueInsertion)
            XCTAssertTrue(profile.bypassesCorrectionReadback)
        }

        let mixedSeparatorChrome = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Outlook migration.docx | Microsoft Word - Google Chrome"
        )
        let firefoxWordFull = TextInputTargetProfile(
            bundleID: "org.mozilla.firefox",
            windowTitle: "Outlook migration.docx - Microsoft Word — Mozilla Firefox"
        )
        for profile in [mixedSeparatorChrome, firefoxWordFull] {
            XCTAssertEqual(profile.kind, .microsoftOfficeApp)
            XCTAssertTrue(profile.bypassesAXValueInsertion)
            XCTAssertTrue(profile.bypassesCorrectionReadback)
        }

        for nonWordTitle in [
            "Microsoft Word - Google Search - Google Chrome",
            "Tutorial - Microsoft Word - Google Search - Google Chrome",
        ] {
            let nonWordProfile = TextInputTargetProfile(
                bundleID: "com.google.Chrome",
                windowTitle: nonWordTitle
            )
            XCTAssertEqual(nonWordProfile.kind, .unknown, nonWordTitle)
        }

        let nestedOutlookWebmail = TextInputTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "Report.docx - Microsoft Word - Outlook - Google Chrome"
        )
        XCTAssertEqual(nestedOutlookWebmail.kind, .webMailClient)
    }

    func testMicrosoftOfficeSelectionReplacementSafetyPolicy() {
        XCTAssertTrue(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                isSelectionTransform: true,
                expectedSelectedText: "Paragraph A"
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .unknown,
                bypassesAXValueInsertion: true,
                isSelectionTransform: true,
                expectedSelectedText: "Paragraph A"
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: false,
                isSelectionTransform: true,
                expectedSelectedText: "Paragraph A"
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                isSelectionTransform: false,
                expectedSelectedText: "Paragraph A"
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                isSelectionTransform: true,
                expectedSelectedText: nil
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                isSelectionTransform: true,
                expectedSelectedText: ""
            )
        )

        XCTAssertTrue(
            SelectionReplacementSafety.liveSelectionMatches(
                liveSelectedText: "Paragraph A",
                expectedSelectedText: "Paragraph A",
                selectionIdentityMatches: true
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.liveSelectionMatches(
                liveSelectedText: "Approved",
                expectedSelectedText: "Approved",
                selectionIdentityMatches: false
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.liveSelectionMatches(
                liveSelectedText: "Paragraph B",
                expectedSelectedText: "Paragraph A",
                selectionIdentityMatches: true
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.liveSelectionMatches(
                liveSelectedText: nil,
                expectedSelectedText: "Paragraph A",
                selectionIdentityMatches: true
            )
        )

        XCTAssertFalse(
            SelectionReplacementSafety.allowsAXRangeMutationForSelectionAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true
            )
        )
        XCTAssertTrue(
            SelectionReplacementSafety.allowsAXRangeMutationForSelectionAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: false
            )
        )
        XCTAssertTrue(
            SelectionReplacementSafety.allowsAXRangeMutationForSelectionAction(
                targetKind: .unknown,
                bypassesAXValueInsertion: false
            )
        )

        XCTAssertFalse(
            SelectionReplacementSafety.allowsRangeSliceFallbackForLiveSelection(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true
            )
        )
        XCTAssertTrue(
            SelectionReplacementSafety.allowsRangeSliceFallbackForLiveSelection(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: false
            )
        )
        XCTAssertTrue(
            SelectionReplacementSafety.allowsRangeSliceFallbackForLiveSelection(
                targetKind: .unknown,
                bypassesAXValueInsertion: false
            )
        )

        XCTAssertFalse(
            SelectionReplacementSafety.allowsUnverifiedKeyboardUndo(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true
            )
        )
        XCTAssertTrue(
            SelectionReplacementSafety.allowsUnverifiedKeyboardUndo(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: false
            )
        )
        XCTAssertTrue(
            SelectionReplacementSafety.allowsUnverifiedKeyboardUndo(
                targetKind: .unknown,
                bypassesAXValueInsertion: false
            )
        )

        XCTAssertTrue(
            SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                hasCurrentField: true,
                hasCapturedField: true,
                fieldsEqual: true
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                hasCurrentField: false,
                hasCapturedField: true,
                fieldsEqual: false
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                hasCurrentField: true,
                hasCapturedField: true,
                fieldsEqual: false
            )
        )
        XCTAssertFalse(
            SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                hasCurrentField: true,
                hasCapturedField: false,
                fieldsEqual: false
            )
        )

        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .unknown,
                bypassesAXValueInsertion: false,
                liveFocusedFieldMatchesTarget: false,
                liveSelectedText: nil,
                originalText: "draft",
                replacedText: "final"
            ),
            .undo
        )
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: false,
                liveFocusedFieldMatchesTarget: false,
                liveSelectedText: nil,
                originalText: "draft",
                replacedText: "final"
            ),
            .undo
        )
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                liveFocusedFieldMatchesTarget: true,
                liveSelectedText: nil,
                originalText: "draft",
                replacedText: "final"
            ),
            .copyOriginal
        )
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                liveFocusedFieldMatchesTarget: true,
                liveSelectedText: "draft",
                originalText: "draft",
                replacedText: "final"
            ),
            .copyOriginal
        )
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                liveFocusedFieldMatchesTarget: true,
                liveSelectedText: "same",
                originalText: "same",
                replacedText: "same"
            ),
            .copyOriginal
        )
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                liveFocusedFieldMatchesTarget: false,
                liveSelectedText: "final",
                originalText: "draft",
                replacedText: "final"
            ),
            .copyOriginal
        )
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                liveFocusedFieldMatchesTarget: true,
                liveSelectedText: "final",
                originalText: "draft",
                replacedText: "final"
            ),
            .undo
        )
    }
}
