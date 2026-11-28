import Foundation
import XCTest
@testable import Resonant

final class MeetingRichExportBuilderTests: XCTestCase {

    func testRichExportFormatsMarkdownSlackPlainHTMLRTFAndArchiveExporter() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let action = MeetingActionItem(text: "Publish release notes", owner: "Maya", dueDate: "Friday")
        let bookmark = MeetingBookmark(timestampSeconds: 95, label: "Decision Lock")

        let payload = MeetingRichExportBuilder.Payload(
            title: "Release Sync <v2> & Notes",
            startedAt: start,
            durationSeconds: 300,
            attendees: ["You", "Maya"],
            organizerName: "Maya",
            enhancedNotes: "## Summary\n- **Shipping v2** ready [1:35]\n- *Maya* noted 2 * 3 and `2*3*4` and `` `x` * y * z `` checks for `snake_case_id` / `foo_bar_baz` at [Docs](https://example.com)",
            actionItems: [action],
            bookmarks: [bookmark],
            transcript: "**Maya (1:35)**\nLet's lock the v2 release."
        )

        let cleanNoTranscript = MeetingRichExportBuilder.cleanNotesMarkdown(payload, includeTranscript: false)
        XCTAssertTrue(cleanNoTranscript.contains("# Release Sync <v2> & Notes"))
        XCTAssertTrue(cleanNoTranscript.contains("- [ ] Publish release notes"))
        XCTAssertFalse(cleanNoTranscript.contains("Let's lock the v2 release."))

        let cleanWithTranscript = MeetingRichExportBuilder.cleanNotesMarkdown(payload, includeTranscript: true)
        XCTAssertTrue(cleanWithTranscript.contains("## Transcript"))
        XCTAssertTrue(cleanWithTranscript.contains("Let's lock the v2 release."))

        let slack = MeetingRichExportBuilder.slackFormatted(payload)
        XCTAssertTrue(slack.contains("*Summary*"))
        XCTAssertTrue(slack.contains("☐ Publish release notes"))

        let plain = MeetingRichExportBuilder.plainText(payload)
        XCTAssertFalse(plain.contains("## "))
        XCTAssertFalse(plain.contains("**"))
        XCTAssertFalse(plain.contains("*Maya*"))
        XCTAssertFalse(plain.contains("*(Maya"))
        XCTAssertTrue(plain.contains("(Maya · Friday)"))
        XCTAssertTrue(plain.contains("Attendees: You, Maya"))
        XCTAssertTrue(plain.contains("2 * 3"))
        XCTAssertTrue(plain.contains("2*3*4"))
        XCTAssertFalse(plain.contains("`2*3*4`"))
        XCTAssertTrue(plain.contains("`x` * y * z"))
        XCTAssertFalse(plain.contains("``"))
        XCTAssertTrue(plain.contains("snake_case_id"))
        XCTAssertTrue(plain.contains("foo_bar_baz"))
        XCTAssertFalse(plain.contains("`foo_bar_baz`"))
        XCTAssertTrue(plain.contains("Docs (https://example.com)"))
        XCTAssertFalse(plain.contains("`snake_case_id`"))

        let html = MeetingRichExportBuilder.htmlDocument(payload)
        XCTAssertTrue(html.contains("Release Sync &lt;v2&gt; &amp; Notes"))
        XCTAssertTrue(html.contains("<strong>Shipping v2</strong>"))
        XCTAssertTrue(html.contains("<em>Maya</em>"))
        XCTAssertTrue(html.contains("<code>2*3*4</code>"))
        XCTAssertTrue(html.contains("<code>`x` * y * z</code>"))
        XCTAssertTrue(html.contains("<code>foo_bar_baz</code>"))
        XCTAssertFalse(html.contains("<em>3</em>"))
        XCTAssertFalse(html.contains("<em>y</em>"))

        let rtf = MeetingRichExportBuilder.rtfData(payload)
        XCTAssertNotNil(rtf)
        if let rtf, let rtfPrefix = String(data: rtf.prefix(16), encoding: .ascii) {
            XCTAssertTrue(rtfPrefix.hasPrefix("{\\rtf"))
        }

        let session = CompletedMeetingSession(
            id: UUID(),
            startedAt: start,
            endedAt: start.addingTimeInterval(300),
            detectedApp: nil,
            suggestedTitle: "Release Sync",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [MeetingUtterance(text: "Ship it today", speaker: .you, timestamp: start.addingTimeInterval(15))],
            liveNotes: "ship checklist",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: [bookmark],
            selectedTemplateID: "weekly_team_sync"
        )
        let exported = MeetingMarkdownExporter.markdown(
            for: session,
            title: "Release Sync",
            enhancedNotes: "## Summary\n- **ship checklist** [0:15]",
            actionItems: [action],
            bookmarks: [bookmark],
            templateID: "weekly_team_sync",
            folderID: "engineering"
        )
        XCTAssertTrue(exported.contains("template_id: weekly_team_sync"))
        XCTAssertTrue(exported.contains("folder_id: engineering"))
        XCTAssertTrue(exported.contains("## Enhanced Notes"))
        XCTAssertTrue(exported.contains("## Bookmarked Moments"))
    }

    func testPlainTextAndHTMLPreserveMultilineCodeSpansAndRespectEscapedBackticks() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let payload = MeetingRichExportBuilder.Payload(
            title: "Markdown Edge Cases",
            startedAt: start,
            durationSeconds: 60,
            attendees: ["You"],
            organizerName: "You",
            enhancedNotes: """
            ## Summary
            - Verify `2*3
            *4` math formatting
            - Check \\`not *code*\\` and \\\\`code*x` and \\\\\\`not *code*\\` and `foo\\`
            """,
            actionItems: [],
            bookmarks: []
        )

        let plain = MeetingRichExportBuilder.plainText(payload)
        XCTAssertTrue(plain.contains("Verify 2*3 *4 math formatting"))
        XCTAssertTrue(plain.contains("`not code`"))
        XCTAssertTrue(plain.contains("\\code*x"))
        XCTAssertFalse(plain.contains("\\\\code*x"))
        XCTAssertTrue(plain.contains("\\`not code`"))
        XCTAssertTrue(plain.contains("foo\\"))

        let html = MeetingRichExportBuilder.htmlDocument(payload)
        XCTAssertTrue(html.contains("<code>2*3 *4</code>"))
        XCTAssertTrue(html.contains("`not <em>code</em>`"))
        XCTAssertTrue(html.contains("\\<code>code*x</code>"))
        XCTAssertFalse(html.contains("\\\\<code>code*x</code>"))
        XCTAssertTrue(html.contains("\\`not <em>code</em>`"))
        XCTAssertTrue(html.contains("<code>foo\\</code>"))
        XCTAssertFalse(html.contains("<em>x</em>"))

        // Tab-delimited `+` list items and `##\t` headings must format cleanly without duplicating actions.
        let tabListPayload = MeetingRichExportBuilder.Payload(
            title: "Tab List Isolation",
            startedAt: start,
            durationSeconds: 60,
            attendees: ["You"],
            organizerName: "You",
            enhancedNotes: "##\tStatus & Updates\n+\t[ ] Send the plan\n+\tFirst `unclosed\n+\tSecond `code*x` item",
            actionItems: [MeetingActionItem(text: "Send the plan", owner: nil, dueDate: nil)],
            bookmarks: []
        )
        XCTAssertTrue(MeetingMarkdownExporter.containsChecklistItems(tabListPayload.enhancedNotes))

        let tabPlain = MeetingRichExportBuilder.plainText(tabListPayload)
        XCTAssertTrue(tabPlain.contains("- [ ] Send the plan"))
        XCTAssertEqual(tabPlain.components(separatedBy: "Send the plan").count - 1, 1)
        XCTAssertTrue(tabPlain.contains("- First `unclosed"))
        XCTAssertTrue(tabPlain.contains("- Second code*x item"))
        let tabHTML = MeetingRichExportBuilder.htmlDocument(tabListPayload)
        XCTAssertTrue(tabHTML.contains("<h2>Status &amp; Updates</h2>"))
        XCTAssertEqual(tabHTML.components(separatedBy: "Send the plan").count - 1, 1)
        XCTAssertTrue(tabHTML.contains("<ul>"))
        XCTAssertTrue(tabHTML.contains("<li>&#9744; Send the plan</li>"))
        XCTAssertTrue(tabHTML.contains("<li>First `unclosed</li>"))
        XCTAssertTrue(tabHTML.contains("<li>Second <code>code*x</code> item</li>"))
        XCTAssertTrue(tabHTML.contains("<code>code*x</code>"))
        XCTAssertFalse(tabHTML.contains("<p>##\t"))
        XCTAssertFalse(tabHTML.contains("<p>+\t"))
        XCTAssertFalse(tabHTML.contains("<code>unclosed"))

        let tabSlack = MeetingRichExportBuilder.slackFormatted(tabListPayload)
        XCTAssertTrue(tabSlack.contains("*Status & Updates*"))
        XCTAssertTrue(tabSlack.contains("☐ Send the plan"))
        XCTAssertEqual(tabSlack.components(separatedBy: "Send the plan").count - 1, 1)

        // Empty checkbox placeholders must not suppress structured Action Items.
        let emptyCheckboxPayload = MeetingRichExportBuilder.Payload(
            title: "Empty Checkbox Placeholder",
            startedAt: start,
            durationSeconds: 60,
            attendees: ["You"],
            organizerName: "You",
            enhancedNotes: "## Summary\n+\t[ ]",
            actionItems: [MeetingActionItem(text: "Send the plan", owner: nil, dueDate: nil)],
            bookmarks: []
        )
        XCTAssertFalse(MeetingMarkdownExporter.containsChecklistItems(emptyCheckboxPayload.enhancedNotes))
        XCTAssertTrue(MeetingRichExportBuilder.plainText(emptyCheckboxPayload).contains("Send the plan"))
        XCTAssertTrue(MeetingRichExportBuilder.htmlDocument(emptyCheckboxPayload).contains("Send the plan"))
    }
}
