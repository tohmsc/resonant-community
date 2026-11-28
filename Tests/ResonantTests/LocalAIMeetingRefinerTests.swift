import Foundation
import XCTest
@testable import Resonant

@MainActor
final class LocalAIMeetingRefinerTests: XCTestCase {

    func testAllowedEndpointURLAllowsLoopbackHTTPAndRemoteHTTPSOnly() {
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("http://127.0.0.1:11434/v1"))
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("http://localhost:1234/v1"))
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("http://[::1]:8080/v1"))
        XCTAssertTrue(LocalAIMeetingRefiner.isAllowedEndpointURL("https://llm.internal.example.com/v1"))

        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("http://example.com/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("http://192.168.1.50:11434/v1"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL("file:///etc/passwd"))
        XCTAssertFalse(LocalAIMeetingRefiner.isAllowedEndpointURL(""))
    }

    func testEndpointURLNormalizationHandlesV1AndBareHosts() {
        XCTAssertEqual(
            LocalAIMeetingRefiner.chatCompletionsURL(from: "http://127.0.0.1:11434")?.absoluteString,
            "http://127.0.0.1:11434/v1/chat/completions"
        )
        XCTAssertEqual(
            LocalAIMeetingRefiner.chatCompletionsURL(from: "http://127.0.0.1:11434/v1/")?.absoluteString,
            "http://127.0.0.1:11434/v1/chat/completions"
        )
        XCTAssertEqual(
            LocalAIMeetingRefiner.modelsListURL(from: "http://127.0.0.1:1234/v1/chat/completions")?.absoluteString,
            "http://127.0.0.1:1234/v1/models"
        )
    }

    func testParseModelsResponseSupportsOpenAIAndOllamaFormats() {
        let openAIJSON = Data("""
        { "data": [ { "id": "qwen2.5:14b" }, { "id": "llama3.2" }, { "id": "llama3.2" } ] }
        """.utf8)
        XCTAssertEqual(
            LocalAIMeetingRefiner.parseModelsResponse(openAIJSON),
            ["llama3.2", "qwen2.5:14b"]
        )

        let ollamaJSON = Data("""
        { "models": [ { "name": "mistral:latest" }, { "name": "gemma3:4b" } ] }
        """.utf8)
        XCTAssertEqual(
            LocalAIMeetingRefiner.parseModelsResponse(ollamaJSON),
            ["gemma3:4b", "mistral:latest"]
        )
    }

    func testParseRefinementResponseHandlesFencedJSONAndPlainMarkdownFallback() {
        let fencedJSON = """
        ```json
        {
          "refined_transcript": "**You** (00:00:05)\\nLet's finalize the Q3 roadmap.",
          "summary": "### Key Decisions\\n- Finalize Q3 roadmap."
        }
        ```
        """
        let parsed = LocalAIMeetingRefiner.parseRefinementResponse(
            content: fencedJSON,
            modelLabel: "Ollama · llama3.2"
        )
        XCTAssertEqual(parsed?.refinedTranscript, "**You** (00:00:05)\nLet's finalize the Q3 roadmap.")
        XCTAssertEqual(parsed?.summary, "### Key Decisions\n- Finalize Q3 roadmap.")
        XCTAssertEqual(parsed?.modelLabel, "Ollama · llama3.2")

        let plain = "**You** (00:00:05)\nCleaned transcript without JSON wrapper."
        let fallback = LocalAIMeetingRefiner.parseRefinementResponse(
            content: plain,
            modelLabel: "LM Studio · local-model"
        )
        XCTAssertEqual(fallback?.refinedTranscript, plain)
        XCTAssertNil(fallback?.summary)

        // Broken JSON or JSON object missing transcript key must be rejected.
        XCTAssertNil(LocalAIMeetingRefiner.parseRefinementResponse(
            content: "{ \"error\": \"context length exceeded\" }",
            modelLabel: "Ollama · llama3.2"
        ))
        XCTAssertNil(LocalAIMeetingRefiner.parseRefinementResponse(
            content: "{ \"refined_transcript\": \"cut off mid-sentence",
            modelLabel: "Ollama · llama3.2"
        ))
    }

    func testValidateRefinedTranscriptRejectsTruncatedOrHeaderStrippedOutput() {
        let original = """
        **You** (00:00:01) <!-- speaker: you -->
        We need to review the quarterly roadmap and finalize the Q3 deliverables before Friday.

        **Speaker 1** (00:00:14) <!-- speaker: participant_1 -->
        Agreed. Engineering can ship the new archive pipeline by Wednesday if design signs off today.

        **You** (00:00:28) <!-- speaker: you -->
        Sounds great, let's lock that date and follow up with everyone after the standup.
        """

        XCTAssertTrue(LocalAIMeetingRefiner.validateRefinedTranscript(refined: original, against: original))
        XCTAssertFalse(LocalAIMeetingRefiner.validateRefinedTranscript(
            refined: "Short refusal message.",
            against: original
        ))
        XCTAssertFalse(LocalAIMeetingRefiner.validateRefinedTranscript(
            refined: "We need to review the quarterly roadmap and finalize the Q3 deliverables before Friday. Agreed. Engineering can ship the new archive pipeline by Wednesday if design signs off today. Sounds great, let's lock that date and follow up with everyone after the standup.",
            against: original
        ))
        // Headers kept but speaker comments stripped must also be rejected so alias editing keeps working.
        XCTAssertFalse(LocalAIMeetingRefiner.validateRefinedTranscript(
            refined: """
            **You** (00:00:01)
            We need to review the quarterly roadmap and finalize the Q3 deliverables before Friday.

            **Speaker 1** (00:00:14)
            Agreed. Engineering can ship the new archive pipeline by Wednesday if design signs off today.

            **You** (00:00:28)
            Sounds great, let's lock that date and follow up with everyone after the standup.
            """,
            against: original
        ))
        // Altered timestamps must also be rejected so audio jump targets stay accurate.
        XCTAssertFalse(LocalAIMeetingRefiner.validateRefinedTranscript(
            refined: """
            **You** (00:00:01) <!-- speaker: you -->
            We need to review the quarterly roadmap and finalize the Q3 deliverables before Friday.

            **Speaker 1** (00:00:41) <!-- speaker: participant_1 -->
            Agreed. Engineering can ship the new archive pipeline by Wednesday if design signs off today.

            **You** (00:00:28) <!-- speaker: you -->
            Sounds great, let's lock that date and follow up with everyone after the standup.
            """,
            against: original
        ))
    }

    func testRemovingAndReplacingSummarySectionHandlesNestedLevelTwoHeadings() {
        let markdown = """
        ---
        type: meeting
        ---

        # Sync

        ## Summary

        ## Decisions

        - Move the launch date

        ## Transcript

        **You** (00:00:01)
        Hello world.
        """
        let cleaned = ArchiveWriter.removingSummarySection(from: markdown)
        XCTAssertFalse(cleaned.contains("## Summary"))
        XCTAssertFalse(cleaned.contains("Move the launch date"))
        XCTAssertTrue(cleaned.contains("## Transcript"))
        XCTAssertTrue(cleaned.contains("Hello world."))

        let replaced = ArchiveWriter.updatedMeetingMarkdown(
            markdown: markdown,
            newSummary: "## Decisions\n\n- Keep original date"
        )
        XCTAssertFalse(replaced.contains("Move the launch date"))
        XCTAssertTrue(replaced.contains("### Decisions"))
        XCTAssertTrue(replaced.contains("Keep original date"))
        XCTAssertTrue(replaced.contains("## Transcript"))
    }

    func testNamedSpeakersWithoutExplicitKeysPreserveSeparateTurnsAndTimestamps() {
        let content = """
        ## Transcript

        **You** (00:00:01) <!-- speaker: you -->
        Welcome everyone.

        **Alice** (00:00:14)
        Thanks for having me.
        """
        let lines = MeetingTranscriptPanelView.parseUtteranceLines(from: content, speakerAliases: [:])
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].speakerLabel(using: [:]), "You")
        XCTAssertEqual(lines[1].speakerLabel(using: [:]), "Alice")
        XCTAssertEqual(lines[1].timestamp, "00:00:14")
        XCTAssertEqual(lines[1].offsetSeconds, 14)
    }

    func testChunkTranscriptSplitsOnUtteranceBoundaries() {
        let block = "**You** (00:00:01)\n" + String(repeating: "word ", count: 40)
        let transcript = [block, block, block, block].joined(separator: "\n\n")
        let chunks = LocalAIMeetingRefiner.chunkTranscript(transcript, maxCharacters: 450)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 450 })
    }

    func testImmutableOriginalTranscriptIsWriteOnceReadOnlyAndNeverOverwritten() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ImmutableVaultTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            // Restore write permissions so cleanup removes read-only .original.md files.
            if let enumerator = FileManager.default.enumerator(at: tempRoot, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    ArchiveWriter.restoreWritePermissionsIfNeeded(at: url)
                }
            }
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let writer = ArchiveWriter(appSupportRoot: tempRoot)
        let originalMarkdown = """
        ---
        type: meeting
        title: Weekly Sync
        ---

        # Weekly Sync

        ## Transcript

        **You** (00:00:01)
        Original unedited words.
        """

        let relativePath = await writer.writeImportedMeetingMarkdown(
            meetingID: UUID(),
            startedAt: Date(),
            markdown: originalMarkdown
        )
        let markdownPath = try XCTUnwrap(relativePath)
        let expectedOriginalPath = ArchiveWriter.originalTranscriptRelativePath(for: markdownPath)
        let originalURL = tempRoot.appendingPathComponent(expectedOriginalPath)

        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: originalURL.path)
        let permissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(permissions, 0o444)

        // Attempt to call ensureImmutableOriginalTranscript again with different content — must NOT overwrite.
        _ = await writer.ensureImmutableOriginalTranscript(
            markdownPath: markdownPath,
            originalMarkdown: "TAMPERED CONTENT"
        )
        let afterSecondCall = try String(contentsOf: originalURL, encoding: .utf8)
        XCTAssertEqual(afterSecondCall, originalMarkdown)

        // Write a refinement overlay — must write .refined.md while keeping .original.md intact.
        let refinedResult = await writer.writeRefinedMeetingTranscript(
            markdownPath: markdownPath,
            existingOriginalPath: expectedOriginalPath,
            refinedTranscriptBody: "**You** (00:00:01)\nRefined accurate words.",
            modelLabel: "Ollama · llama3.2"
        )
        let refinedPath = try XCTUnwrap(refinedResult.refinedRelativePath)
        XCTAssertTrue(refinedPath.hasSuffix(".refined.md"))
        XCTAssertEqual(refinedResult.originalRelativePath, expectedOriginalPath)

        let refinedURL = tempRoot.appendingPathComponent(refinedPath)
        let refinedContents = try String(contentsOf: refinedURL, encoding: .utf8)
        XCTAssertTrue(refinedContents.contains("Refined accurate words."))
        XCTAssertEqual(try String(contentsOf: originalURL, encoding: .utf8), originalMarkdown)

        // Removing refined overlay must refuse .original.md and cleanly delete .refined.md.
        let refusedOriginalDelete = await writer.removeRefinedMeetingTranscript(refinedPath: expectedOriginalPath)
        XCTAssertFalse(refusedOriginalDelete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))

        let deletedRefined = await writer.removeRefinedMeetingTranscript(refinedPath: refinedPath)
        XCTAssertTrue(deletedRefined)
        XCTAssertFalse(FileManager.default.fileExists(atPath: refinedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
    }

    func testLocalAPIServerPostHelpersParseRefinementRouteAndJSONBody() {
        let meetingID = UUID()
        XCTAssertEqual(
            LocalAPIServer.extractMeetingRefinementId(from: "/v1/meetings/\(meetingID.uuidString)/refinement"),
            meetingID
        )
        XCTAssertEqual(
            LocalAPIServer.extractMeetingRefinementId(from: "/meetings/\(meetingID.uuidString)/refinement"),
            meetingID
        )
        XCTAssertNil(LocalAPIServer.extractMeetingRefinementId(from: "/v1/meetings/\(meetingID.uuidString)"))
        XCTAssertNil(LocalAPIServer.extractMeetingRefinementId(from: "/v1/meetings/not-a-uuid/refinement"))

        let jsonBody = Data("""
        {
          "refined_transcript": "**You** (00:00:02)\\nCorrected text.",
          "model": "Ollama llama3.2"
        }
        """.utf8)
        let parsed = LocalAPIServer.parseJSONArguments(from: jsonBody)
        XCTAssertEqual(parsed?["refined_transcript"]?.stringValue, "**You** (00:00:02)\nCorrected text.")
        XCTAssertEqual(parsed?["model"]?.stringValue, "Ollama llama3.2")
        XCTAssertNil(LocalAPIServer.parseJSONArguments(from: Data("not json".utf8)))
    }
}
