import XCTest
@testable import Resonant

@MainActor
final class DictationManagerTests: XCTestCase {

    func testResolvedSelectionFallsBackToEarlySnapshotWhenLiveSelectionDisappears() {
        let fallbackRange = SelectionRange(location: 12, length: 5)

        let resolved = DictationManager.resolvedSelection(
            liveText: nil,
            liveRange: nil,
            fallbackText: "hello",
            fallbackRange: fallbackRange
        )

        XCTAssertEqual(resolved.selectedText, "hello")
        XCTAssertEqual(resolved.selectedRange, fallbackRange)
    }

    func testResolvedSelectionReusesFallbackRangeWhenLiveTextMatchesButRangeIsMissing() {
        let fallbackRange = SelectionRange(location: 4, length: 6)

        let resolved = DictationManager.resolvedSelection(
            liveText: "selected text",
            liveRange: nil,
            fallbackText: "selected text",
            fallbackRange: fallbackRange
        )

        XCTAssertEqual(resolved.selectedText, "selected text")
        XCTAssertEqual(resolved.selectedRange, fallbackRange)
    }

    func testResolvedSelectionDoesNotReuseFallbackRangeForDifferentLiveSelection() {
        let fallbackRange = SelectionRange(location: 4, length: 6)

        let resolved = DictationManager.resolvedSelection(
            liveText: "new selection",
            liveRange: nil,
            fallbackText: "old selection",
            fallbackRange: fallbackRange
        )

        XCTAssertEqual(resolved.selectedText, "new selection")
        XCTAssertNil(resolved.selectedRange)
    }

    func testResolvedSelectionPreservesRawSelectionWithTrailingNewlineForDeliveryAndCopyOriginal() {
        let liveRange = SelectionRange(location: 0, length: 18)
        let liveResolved = DictationManager.resolvedSelection(
            liveText: "Quarterly results\n",
            liveRange: liveRange,
            fallbackText: nil,
            fallbackRange: nil
        )
        XCTAssertEqual(liveResolved.selectedText, "Quarterly results")
        XCTAssertEqual(liveResolved.rawSelectedText, "Quarterly results\n")
        XCTAssertEqual(liveResolved.selectedRange, liveRange)

        let fallbackResolved = DictationManager.resolvedSelection(
            liveText: nil,
            liveRange: nil,
            fallbackText: "Quarterly results\n",
            fallbackRange: liveRange
        )
        XCTAssertEqual(fallbackResolved.selectedText, "Quarterly results")
        XCTAssertEqual(fallbackResolved.rawSelectedText, "Quarterly results\n")
        XCTAssertEqual(fallbackResolved.selectedRange, liveRange)

        let result = TranscriptionResult(
            text: "Q3 results",
            rawTranscript: "rewrite as Q3 results",
            duration: 1.0,
            captureDiagnostics: nil,
            recordingURL: nil,
            selectedText: liveResolved.selectedText,
            rawSelectedText: liveResolved.rawSelectedText,
            selectedRange: liveResolved.selectedRange,
            targetApp: "Microsoft Word",
            targetBundleId: "com.microsoft.Word",
            windowTitle: "Report.docx",
            browserURL: nil,
            codeFileName: nil,
            slackRecipient: nil,
            focusedFieldContent: nil,
            visibleTextSnippets: nil
        )
        XCTAssertEqual(result.selectedText, "Quarterly results")
        XCTAssertEqual(result.exactSelectedText, "Quarterly results\n")
    }
}
