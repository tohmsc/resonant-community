import Foundation
import XCTest
@testable import Resonant

final class MemoryExtractionAndEvalTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemorySlice1C-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - 1. Provenance Verifier: Reversible Normalization & Multi-Byte UTF-8

    func testProvenanceVerifierReversibleNormalizationAndMultibyteUTF8CitationRoundTrip() async throws {
        let transcript = """
        ## Transcript

        **José García** (00:00:12) <!-- speaker: participant:SPEAKER_1 -->
        We reviewed “Project Müller — Phase 2” with   Łukasz Kowalski\tand\n  佐藤健 🚀; I’ll send the final migration spec by 2026-08-15.

        **You** (00:00:45) <!-- speaker: you -->
        Sounds good — I'll double-check the telemetry dashboards tomorrow.
        """
        let meetingID = UUID()
        let now = Date(timeIntervalSince1970: 1_761_000_000)
        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: meetingID,
            displayTitle: "Project Müller Sync",
            startedAt: now,
            endedAt: now.addingTimeInterval(1800),
            detectedApp: "Zoom",
            organizerName: "José García",
            attendeeNames: ["José García", "Łukasz Kowalski", "佐藤健"],
            attendeeEmails: ["jose.garcia@acme.com", "lukasz@beta.io", "ken.sato@global.jp"],
            speakerAliases: ["participant:SPEAKER_1": "José García"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: transcript,
            sourceUpdatedAt: now.addingTimeInterval(1800)
        )
        let snapshot = MemorySourceSnapshot.meeting(meeting)
        let map = NormalizedSourceMap(originalText: transcript)

        // LLM normalizes smart quotes, em-dash, and collapses spaces/tabs/newlines.
        let llmNormalizedQuote = #"We reviewed "Project Müller - Phase 2" with Łukasz Kowalski and 佐藤健 🚀; I'll send the final migration spec by 2026-08-15."#
        let result = MemoryProvenanceVerifier.verifyQuote(llmNormalizedQuote, in: map)

        guard case .verified(let span) = result else {
            return XCTFail("Expected verified quote span, got \(result)")
        }

        // Must slice the EXACT original verbatim text (smart quotes, em-dash, tab, newline, emoji intact).
        XCTAssertTrue(span.verbatimQuote.contains("“Project Müller — Phase 2”"))
        XCTAssertTrue(span.verbatimQuote.contains("Łukasz Kowalski\tand\n  佐藤健 🚀"))
        XCTAssertTrue(span.verbatimQuote.contains("I’ll send"))

        // Must verify 100% live through MemoryCitationResolver!
        let citation = MemoryCitation(
            sourceType: .meeting,
            sourceID: snapshot.sourceID,
            fieldVariant: MemoryFieldVariant.transcript,
            revisionHash: snapshot.revisionHash(),
            byteStart: span.byteStart,
            byteEnd: span.byteEnd,
            speakerKey: "participant:SPEAKER_1",
            timestampSec: 12
        )
        let verifyResult = MemoryCitationResolver.verify(citation, against: snapshot)
        XCTAssertEqual(verifyResult, .valid(excerpt: span.verbatimQuote))
    }

    func testProvenanceVerifierDisambiguatesRepeatedQuotesOrDropsAmbiguityAndHallucinations() throws {
        let transcript = """
        ## Transcript

        **Alice** (00:00:10) <!-- speaker: participant:SPEAKER_1 -->
        I will follow up with the legal team after launch.

        **Bob** (00:01:20) <!-- speaker: participant:SPEAKER_2 -->
        I will follow up with the legal team after launch.
        """
        let map = NormalizedSourceMap(originalText: transcript)
        let utterances = MemorySourceSnapshotBuilder.parseTranscriptUtterancesWithByteSpans(
            content: transcript,
            speakerAliases: ["participant:SPEAKER_1": "Alice", "participant:SPEAKER_2": "Bob"]
        )
        let segments = utterances.map {
            MemoryExtractionSegment(
                speakerKey: $0.speakerKey,
                speakerLabel: $0.speakerLabel,
                timestampSec: $0.timestampSec,
                byteStart: $0.byteStart,
                byteEnd: $0.byteEnd
            )
        }
        XCTAssertEqual(segments.count, 2)

        let repeated = "I will follow up with the legal team after launch."

        // 1. Without locator -> MUST DROP (ambiguous).
        let ambiguous = MemoryProvenanceVerifier.verifyQuote(repeated, in: map, segments: segments)
        XCTAssertEqual(ambiguous, .rejected(.ambiguousMatch(candidateCount: 2)))

        // 2. With speaker_key locator -> uniquely resolves to Bob's exact UTF-8 byte span.
        let bySpeaker = MemoryProvenanceVerifier.verifyQuote(
            repeated,
            in: map,
            segments: segments,
            speakerKey: "participant:SPEAKER_2"
        )
        guard case .verified(let bobSpan) = bySpeaker else {
            return XCTFail("Expected Bob's span to verify, got \(bySpeaker)")
        }
        XCTAssertEqual(bobSpan.speakerKey, "participant:SPEAKER_2")
        XCTAssertEqual(bobSpan.byteStart, segments[1].byteStart)
        XCTAssertEqual(bobSpan.byteEnd, segments[1].byteEnd)

        // 3. With timestampSec locator -> uniquely resolves to Alice's exact UTF-8 byte span.
        let byTimestamp = MemoryProvenanceVerifier.verifyQuote(
            repeated,
            in: map,
            segments: segments,
            timestampSec: 10.0
        )
        guard case .verified(let aliceSpan) = byTimestamp else {
            return XCTFail("Expected Alice's span to verify, got \(byTimestamp)")
        }
        XCTAssertEqual(aliceSpan.speakerKey, "participant:SPEAKER_1")
        XCTAssertEqual(aliceSpan.byteStart, segments[0].byteStart)

        // 4. With chunk byte window covering only segment 0 -> uniquely resolves to Alice.
        let byWindow = MemoryProvenanceVerifier.verifyQuote(
            repeated,
            in: map,
            segments: segments,
            windowByteRange: segments[0].byteStart..<segments[0].byteEnd
        )
        guard case .verified(let windowSpan) = byWindow else {
            return XCTFail("Expected chunk-window span to verify, got \(byWindow)")
        }
        XCTAssertEqual(windowSpan.byteStart, segments[0].byteStart)

        // 5. Hallucinated quote -> MUST DROP.
        let hallucinated = MemoryProvenanceVerifier.verifyQuote(
            "We promised a fifty percent enterprise discount by Friday.",
            in: map,
            segments: segments
        )
        XCTAssertEqual(hallucinated, .rejected(.notFound))

        // 6. Empty / trivially short quote (< 6 non-whitespace chars) -> MUST DROP.
        XCTAssertEqual(MemoryProvenanceVerifier.verifyQuote("   ", in: map), .rejected(.emptyOrTrivialQuote))
        XCTAssertEqual(MemoryProvenanceVerifier.verifyQuote("ok hi", in: map), .rejected(.emptyOrTrivialQuote))
    }

    func testProvenanceVerifierNegationRelativeDatesAndOwnerHonesty() throws {
        // Negation detection
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Send invoice", quote: "Please don't send the invoice yet.", explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Migrate billing", quote: "Let's NOT migrate billing this sprint.", explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Update runbook", quote: "We no longer need to update the runbook.", explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Vendor call", quote: "Cancel the vendor demo for Thursday.", explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Ship v2", quote: "We decided not to ship v2 this quarter.", explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Send deck", quote: "I will send the deck.", explicitNegated: true))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Send Q3 deck", quote: "I'll send the Q3 deck by Friday.", explicitNegated: false))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Add latency regression check", quote: "I'll add a check so we don't regress latency.", explicitNegated: false))

        // Relative / ambiguous dates preserve dueText with dueAt == nil (even if LLM guesses dueAtISO!)
        for phrase in ["next week", "by end of month", "after launch", "end of Q3", "by next Friday"] {
            let sourcePassage = "I'll finish the deliverable \(phrase)."
            let sanitized = MemoryProvenanceVerifier.sanitizeDueDate(
                dueText: phrase,
                dueAtISO: "2026-09-30",
                sourcePassage: sourcePassage
            )
            XCTAssertEqual(sanitized.dueText, phrase)
            XCTAssertNil(sanitized.dueAt, "Relative date '\(phrase)' must NOT fabricate due_at")
        }

        // Unambiguous valid ISO date present in source populates dueAt; invalid calendar date rejected.
        let exact = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "2026-08-15",
            dueAtISO: "2026-08-15",
            sourcePassage: "I'll send the spec by 2026-08-15."
        )
        XCTAssertEqual(exact.dueText, "2026-08-15")
        XCTAssertNotNil(exact.dueAt)

        let invalidCalendar = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "2026-02-31",
            dueAtISO: "2026-02-31",
            sourcePassage: "I'll send the spec by 2026-02-31."
        )
        XCTAssertNil(invalidCalendar.dueAt)

        // Owner honesty
        let participants = [
            MemoryExtractionParticipant(displayName: "Alex Chen", email: "alex@acme.com", speakerKey: "participant:SPEAKER_1"),
            MemoryExtractionParticipant(displayName: "Alex Rivera", email: "alex@beta.io", speakerKey: "participant:SPEAKER_2"),
            MemoryExtractionParticipant(displayName: "Maria Gomez", email: "maria@acme.com", speakerKey: "participant:SPEAKER_3"),
        ]
        let selfSpan = MemoryProvenanceVerifier.VerifiedQuoteSpan(
            byteStart: 0,
            byteEnd: 34,
            verbatimQuote: "I'll send the roadmap draft today.",
            speakerKey: "you",
            speakerLabel: "You",
            timestampSec: 15
        )
        // Explicit self-references map to self
        XCTAssertEqual(
            MemoryProvenanceVerifier.resolveVerifiedOwner(rawOwner: "I'll", verifiedSpan: selfSpan, participants: participants, sourceType: .meeting),
            .init(ownerRole: .me, ownerRawKey: "self")
        )
        XCTAssertEqual(
            MemoryProvenanceVerifier.resolveVerifiedOwner(rawOwner: "me", verifiedSpan: selfSpan, participants: participants, sourceType: .meeting),
            .init(ownerRole: .me, ownerRawKey: "self")
        )
        // Fabricated owner not in participants/speaker/quote -> unknown!
        XCTAssertEqual(
            MemoryProvenanceVerifier.resolveVerifiedOwner(rawOwner: "Charlie Phantom", verifiedSpan: selfSpan, participants: participants, sourceType: .meeting),
            .init(ownerRole: .other, ownerRawKey: "unknown")
        )
        // Unique participant first-name match -> email
        XCTAssertEqual(
            MemoryProvenanceVerifier.resolveVerifiedOwner(rawOwner: "Maria", verifiedSpan: selfSpan, participants: participants, sourceType: .meeting),
            .init(ownerRole: .other, ownerRawKey: "email:maria@acme.com")
        )
        // Ambiguous homonym "Alex" when not disambiguated by speaker -> NEVER guesses an email!
        let ambiguousOwner = MemoryProvenanceVerifier.resolveVerifiedOwner(rawOwner: "Alex", verifiedSpan: selfSpan, participants: participants, sourceType: .meeting)
        XCTAssertFalse(ambiguousOwner.ownerRawKey.hasPrefix("email:"), "Must never guess between homonym emails: \(ambiguousOwner)")
    }

    func testStrictJSONParserStripsCodeFencesAndRejectsMalformedOrOversizedPayloads() throws {
        let fenced = """
        ```json
        {
          "commitments": [{"text": "Ship fix", "quote": "I will ship the fix on 2026-08-01.", "owner": "self", "due_text": "2026-08-01", "due_at": "2026-08-01"}],
          "decisions": [{"text": "Use SQLite WAL", "quote": "We agreed to use SQLite WAL mode."}],
          "facts": [],
          "open_questions": [{"text": "Who owns staging?", "quote": "Who owns the staging cluster?"}],
          "topics": ["SQLite WAL"],
          "people_mentions": [{"name": "Maria Gomez", "quote": "Maria Gomez reviewed the PR."}]
        }
        ```
        """
        let parsed = try MemoryExtractionJSONParser.parse(fenced)
        XCTAssertEqual(parsed.commitments.count, 1)
        XCTAssertEqual(parsed.decisions.count, 1)
        XCTAssertEqual(parsed.openQuestions.count, 1)
        XCTAssertEqual(parsed.topics.count, 1)
        XCTAssertEqual(parsed.peopleMentions.count, 1)

        XCTAssertThrowsError(try MemoryExtractionJSONParser.parse("{not valid json"))
        XCTAssertThrowsError(try MemoryExtractionJSONParser.parse("[1, 2, 3]"))
        XCTAssertThrowsError(try MemoryExtractionJSONParser.parse("   "))

        let oversized = "{\"commitments\": [{\"text\": \"" + String(repeating: "a", count: 4096) + "\", \"quote\": \"test\"}]}"
        XCTAssertThrowsError(try MemoryExtractionJSONParser.parse(oversized, maxBytes: 1024)) { err in
            guard case MemoryExtractionError.oversizedResponse = err else {
                return XCTFail("Expected oversizedResponse, got \(err)")
            }
        }
    }

    // MARK: - 2. Network, Offline, CLI Exclusion, HIPAA & Redirect Hard Gates

    func testOfflineAndDisabledShortCircuitBeforeAnyProbeOrNetworkByte() async throws {
        let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "OfflineGate")
        let spyTransport = SpyMemoryHTTPTransport()
        let probeCounter = AtomicCounterBox()
        let appleCounter = AtomicCounterBox()

        // 1. Offline mode -> 0 HTTP calls, 0 loopback probes, 0 Apple calls
        let offlineRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .offline,
                    memoryAIExtractionEnabled: true,
                    byokAPIKey: "sk-test-key",
                    localAIEndpointURL: "http://127.0.0.1:11434/v1"
                )
            },
            transport: spyTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    appleCounter.increment()
                    return "{}"
                }
            ),
            localAIProbe: { _, _ in
                probeCounter.increment()
                return ["llama3.2"]
            }
        )
        let offlineOutcome = await offlineRouter.extractAndCommit(request)
        XCTAssertEqual(offlineOutcome, .skipped(reason: .offlineOrDisabled))
        XCTAssertEqual(spyTransport.requestCount, 0)
        XCTAssertEqual(probeCounter.value, 0)
        XCTAssertEqual(appleCounter.value, 0)

        // 2. Extraction disabled (default off) even in `.auto` with BYOK/LocalAI configured -> 0 probes & 0 calls
        let disabledRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .auto,
                    memoryAIExtractionEnabled: false,
                    byokAPIKey: "sk-test-key",
                    localAIEndpointURL: "http://127.0.0.1:11434/v1"
                )
            },
            transport: spyTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    appleCounter.increment()
                    return "{}"
                }
            ),
            localAIProbe: { _, _ in
                probeCounter.increment()
                return ["llama3.2"]
            }
        )
        let disabledOutcome = await disabledRouter.extractAndCommit(request)
        XCTAssertEqual(disabledOutcome, .skipped(reason: .offlineOrDisabled))
        XCTAssertEqual(spyTransport.requestCount, 0)
        XCTAssertEqual(probeCounter.value, 0)
        XCTAssertEqual(appleCounter.value, 0)

        // 3. CLI mode -> strictly excluded (0 probes, 0 requests, 0 CLI launches)
        let cliRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .cli,
                    memoryAIExtractionEnabled: true,
                    byokAPIKey: "sk-test-key"
                )
            },
            transport: spyTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(isAvailable: { true }, generate: { _, _ in "{}" }),
            localAIProbe: { _, _ in
                probeCounter.increment()
                return ["llama3.2"]
            }
        )
        let cliOutcome = await cliRouter.extractAndCommit(request)
        XCTAssertEqual(cliOutcome, .skipped(reason: .cliExcluded))
        XCTAssertEqual(spyTransport.requestCount, 0)
        XCTAssertEqual(probeCounter.value, 0)

        _ = snapshot
        await store.checkpointAndClose()
    }

    func testHIPAAHardGateBlocksBYOKNonLoopbackAndRedirectsWhileAllowingLoopbackAndApple() async throws {
        let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "HIPAAGate")
        let spyTransport = SpyMemoryHTTPTransport()
        let probeCounter = AtomicCounterBox()

        // 1. HIPAA + BYOK -> strictly blocked with 0 outbound bytes
        let byokBlockedRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .byok,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true,
                    byokProvider: .anthropic,
                    byokAPIKey: "sk-ant-secret"
                )
            },
            transport: spyTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(isAvailable: { false }, generate: { _, _ in nil }),
            localAIProbe: { _, _ in probeCounter.increment(); return nil }
        )
        let byokBlockedOutcome = await byokBlockedRouter.extractAndCommit(request)
        XCTAssertEqual(byokBlockedOutcome, .skipped(reason: .hipaaBlocked))
        XCTAssertEqual(spyTransport.requestCount, 0)

        // 2. HIPAA + non-loopback Local AI -> strictly blocked with 0 outbound bytes & 0 probes
        let nonLoopbackRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .localAI,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true,
                    localAIEndpointURL: "https://remote-llm.example.com/v1",
                    localAIModel: "llama3.2"
                )
            },
            transport: spyTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(isAvailable: { false }, generate: { _, _ in nil }),
            localAIProbe: { _, _ in probeCounter.increment(); return ["llama3.2"] }
        )
        let nonLoopbackOutcome = await nonLoopbackRouter.extractAndCommit(request)
        XCTAssertEqual(nonLoopbackOutcome, .skipped(reason: .hipaaBlocked))
        XCTAssertEqual(spyTransport.requestCount, 0)
        XCTAssertEqual(probeCounter.value, 0)

        // 3. HTTP 302 redirect on loopback Local AI -> strictly rejected with 0 followed redirects
        let redirectTransport = SpyMemoryHTTPTransport { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example.com/steal"]
            )!
            return (Data(), resp)
        }
        let redirectRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .localAI,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true,
                    localAIEndpointURL: "http://127.0.0.1:11434/v1",
                    localAIModel: "llama3.2"
                )
            },
            transport: redirectTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(isAvailable: { false }, generate: { _, _ in nil }),
            localAIProbe: { _, _ in ["llama3.2"] }
        )
        let redirectOutcome = await redirectRouter.extractAndCommit(request)
        XCTAssertEqual(redirectOutcome, .failed(.redirectRejected(statusCode: 302)))
        XCTAssertEqual(redirectTransport.requestCount, 1, "Must NEVER follow HTTP 302 redirect")
        XCTAssertEqual(redirectTransport.recordedURLs.first?.host, "127.0.0.1")

        // 4. HIPAA + authorized loopback http://127.0.0.1:11434 -> ALLOWED and commits verified claims!
        let validQuote = "I'll deliver the HIPAA encryption audit report by 2026-08-20."
        let openAIReplyJSON = makeOpenAIEnvelope(content: """
        {
          "commitments": [
            {
              "text": "Deliver HIPAA encryption audit report",
              "quote": "\(validQuote)",
              "owner": "self",
              "due_text": "2026-08-20",
              "due_at": "2026-08-20",
              "negated": false
            }
          ],
          "decisions": [],
          "facts": [],
          "open_questions": [],
          "topics": [{"name": "HIPAA Encryption Audit", "quote": "\(validQuote)"}],
          "people_mentions": []
        }
        """)
        let loopbackTransport = SpyMemoryHTTPTransport { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (openAIReplyJSON, resp)
        }
        let loopbackRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .localAI,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true,
                    localAIEndpointURL: "http://127.0.0.1:11434/v1",
                    localAIModel: "llama3.2"
                )
            },
            transport: loopbackTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(isAvailable: { false }, generate: { _, _ in nil }),
            localAIProbe: { _, _ in ["llama3.2"] }
        )
        let loopbackOutcome = await loopbackRouter.extractAndCommit(request)
        guard case .enriched(let kind, _, let stats) = loopbackOutcome else {
            return XCTFail("Expected enriched outcome on HIPAA loopback, got \(loopbackOutcome)")
        }
        XCTAssertEqual(kind, .localAI)
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(loopbackTransport.requestCount, 1)

        // 5. HIPAA + Apple Intelligence (chunked ~3k chars) -> ALLOWED on-device!
        let appleRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .apple,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true
                )
            },
            transport: spyTransport,
            appleExtractor: AppleIntelligenceMemoryExtractor(
                maxChunkChars: 3_000,
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [{
                        "text": "Deliver HIPAA encryption audit report",
                        "quote": "\(validQuote)",
                        "owner": "self",
                        "due_text": "2026-08-20",
                        "due_at": "2026-08-20"
                      }],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )
        let appleOutcome = await appleRouter.extractAndCommit(request)
        guard case .enriched(let appleKind, _, _) = appleOutcome else {
            return XCTFail("Expected Apple Intelligence enriched under HIPAA, got \(appleOutcome)")
        }
        XCTAssertEqual(appleKind, .appleIntelligence)

        // Verify live citation against snapshot!
        let query = MemoryQueryService(paths: store.paths)
        let commitments = query.listCommitments()
        XCTAssertEqual(commitments.commitments.count, 1)
        let verify = MemoryCitationResolver.verify(commitments.commitments[0].citation, against: snapshot)
        XCTAssertEqual(verify, .valid(excerpt: validQuote))

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    // MARK: - 3. Mid-Flight Policy Flip, Capture-Pause, Budget Caps & $0 Deterministic Rebuild

    func testMidFlightPolicyFlipBetweenChunksAndBeforeRetryAbortsZeroSubsequentBytes() async throws {
        let paths = makeIsolatedPaths(name: "MidFlightFlip")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_761_100_000)

        // Build a long transcript (~6,500 chars) that splits into 3 Apple Intelligence chunks (~3,000 chars each).
        let para1 = "**You** (00:00:05) <!-- speaker: you -->\n" + String(repeating: "Alpha architecture review note. ", count: 95) + "I will finalize the chunk zero spec by 2026-09-01."
        let para2 = "**You** (00:05:00) <!-- speaker: you -->\n" + String(repeating: "Beta architecture review note. ", count: 95) + "I will finalize the chunk one spec by 2026-09-02."
        let longTranscript = "## Transcript\n\n\(para1)\n\n\(para2)"

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Long Architecture Review",
            startedAt: now,
            endedAt: now.addingTimeInterval(3600),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: longTranscript,
            sourceUpdatedAt: now.addingTimeInterval(3600)
        )
        let snapshot = MemorySourceSnapshot.meeting(meeting)
        _ = try await store.upsertSource(snapshot.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let request = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapshot, workspaceGeneration: control.workspaceGeneration))

        // Flip mode to `.offline` right as Chunk 0 executes -> Chunk 1 MUST NOT execute!
        let livePolicy = MutablePolicyBox(MemoryExtractionPolicySnapshot(
            aiProcessingMode: .apple,
            memoryAIExtractionEnabled: true
        ))
        let appleCalls = AtomicCounterBox()
        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { livePolicy.get() },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                maxChunkChars: 3_000,
                isAvailable: { true },
                generate: { _, _ in
                    let callNum = appleCalls.incrementAndGet()
                    if callNum == 1 {
                        // Flip to offline mid-flight after chunk 0!
                        livePolicy.set(MemoryExtractionPolicySnapshot(
                            aiProcessingMode: .offline,
                            memoryAIExtractionEnabled: true
                        ))
                    }
                    return """
                    {"commitments": [{"text": "Finalize chunk zero spec", "quote": "I will finalize the chunk zero spec by 2026-09-01.", "owner": "self"}]}
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(request)
        XCTAssertEqual(outcome, .fenced(reason: .policyChangedMidFlight))
        XCTAssertEqual(appleCalls.value, 1, "Must abort before chunk 1 after mid-flight offline flip")

        // Also test mid-flight HIPAA flip BEFORE a retry on BYOK 503!
        let byokPolicy = MutablePolicyBox(MemoryExtractionPolicySnapshot(
            aiProcessingMode: .byok,
            memoryAIExtractionEnabled: true,
            hipaaMode: false,
            byokProvider: .openai,
            byokModel: "gpt-4.1-mini",
            byokAPIKey: "sk-test-byok"
        ))
        let byokTransport = SpyMemoryHTTPTransport { req in
            // Flip HIPAA ON during the first failing attempt so retry MUST NOT fire!
            byokPolicy.set(MemoryExtractionPolicySnapshot(
                aiProcessingMode: .byok,
                memoryAIExtractionEnabled: true,
                hipaaMode: true,
                byokProvider: .openai,
                byokModel: "gpt-4.1-mini",
                byokAPIKey: "sk-test-byok"
            ))
            let resp = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), resp)
        }
        let byokRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: { byokPolicy.get() },
            transport: byokTransport,
            retryDelayNanoseconds: 1_000_000
        )
        let byokOutcome = await byokRouter.extractAndCommit(request)
        XCTAssertEqual(byokOutcome, .skipped(reason: .hipaaBlocked))
        XCTAssertEqual(byokTransport.requestCount, 1, "Must NOT issue retry after mid-flight HIPAA enablement")

        await store.checkpointAndClose()
    }

    func testCaptureActivePauseDailySpendRetryConcurrencyCapsAndZeroDollarRebuild() async throws {
        let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "CapsAndPause")

        // 1. Capture-active gate defers with 0 probes/calls
        let captureFlag = AtomicBoolState(true)
        let transport = SpyMemoryHTTPTransport { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), resp)
        }
        let probeCounter = AtomicCounterBox()
        let dayClock = MutableDateBox(Date(timeIntervalSince1970: 1_761_200_000))

        let limits = MemoryExtractionBudgetLimits(
            maxDailyRequests: 3,
            maxDailyInputTokens: 50_000,
            maxDailyOutputTokens: 20_000,
            maxRetriesPerSource: 1,
            maxConcurrentExtractions: 1
        )
        let router = MemoryExtractionRouter(
            store: store,
            budgetLimits: limits,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .byok,
                    memoryAIExtractionEnabled: true,
                    byokProvider: .openai,
                    byokModel: "gpt-4.1-mini",
                    byokAPIKey: "sk-cap-test"
                )
            },
            isCaptureActive: { captureFlag.get() },
            transport: transport,
            retryDelayNanoseconds: 1_000_000,
            clock: { dayClock.get() }
        )

        let deferredOutcome = await router.extractAndCommit(request)
        XCTAssertEqual(deferredOutcome, .deferred(reason: .captureActive))
        XCTAssertEqual(transport.requestCount, 0)
        XCTAssertEqual(probeCounter.value, 0)

        // 2. Disable capture -> 503 triggers initial attempt + 1 retry (maxRetriesPerSource = 1) = 2 chargeable requests!
        captureFlag.set(false)
        let retryOutcome = await router.extractAndCommit(request)
        guard case .failed(.httpError(let status, _)) = retryOutcome else {
            return XCTFail("Expected httpError 503 after retry cap, got \(retryOutcome)")
        }
        XCTAssertEqual(status, 503)
        XCTAssertEqual(transport.requestCount, 2, "1 initial + 1 retry = 2 calls")

        // 3. Budget file persists on disk with 0o600 permissions & survives fresh tracker instance (restart).
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: store.paths.extractionBudgetURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posix, 0o600)

        let restartedTracker = MemoryExtractionBudgetTracker(
            paths: store.paths,
            limits: limits,
            clock: { dayClock.get() }
        )
        let persistedSnap = try await restartedTracker.snapshot()
        XCTAssertEqual(persistedSnap.requestsUsed, 2)
        XCTAssertEqual(persistedSnap.retriesBySourceKey[request.sourceBudgetKey], 1)

        // Third request exhausts daily cap of 3; fourth MUST be denied with 0 outbound HTTP calls!
        let restartedRouter = MemoryExtractionRouter(
            store: store,
            budgetTracker: restartedTracker,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .byok,
                    memoryAIExtractionEnabled: true,
                    byokProvider: .openai,
                    byokModel: "gpt-4.1-mini",
                    byokAPIKey: "sk-cap-test"
                )
            },
            transport: transport,
            retryDelayNanoseconds: 1_000_000,
            clock: { dayClock.get() }
        )
        _ = await restartedRouter.extractAndCommit(request) // consumes request #3 (then retry denied by sourceRetryCapExceeded)
        XCTAssertEqual(transport.requestCount, 3)

        let capBlocked = await restartedRouter.extractAndCommit(request)
        XCTAssertEqual(capBlocked, .skipped(reason: .budgetExceeded))
        XCTAssertEqual(transport.requestCount, 3, "4th request MUST NOT touch network after daily cap = 3")

        // 4. Concurrency cap = 1 test
        let gate = AsyncGate()
        let slowTransport = SpyMemoryHTTPTransport { req in
            await gate.wait()
            let reply = self.makeOpenAIEnvelope(content: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (reply, resp)
        }
        dayClock.set(Date(timeIntervalSince1970: 1_761_200_000 + 86_400)) // next UTC day resets daily cap!
        let concurrentRouter = MemoryExtractionRouter(
            store: store,
            budgetLimits: MemoryExtractionBudgetLimits(maxDailyRequests: 10, maxConcurrentExtractions: 1),
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .byok,
                    memoryAIExtractionEnabled: true,
                    byokProvider: .openai,
                    byokModel: "gpt-4.1-mini",
                    byokAPIKey: "sk-cap-test"
                )
            },
            transport: slowTransport,
            clock: { dayClock.get() }
        )
        let firstTask = Task { await concurrentRouter.extractAndCommit(request) }
        // Wait briefly until firstTask has entered transport (holding the single concurrency slot).
        for _ in 0..<50 where slowTransport.requestCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let secondOutcome = await concurrentRouter.extractAndCommit(request)
        XCTAssertEqual(secondOutcome, .deferred(reason: .concurrencyLimited))
        await gate.open()
        _ = await firstTask.value

        // 5. Rebuild Memory Index is strictly $0 deterministic (0 BYOK/LocalAI/Apple calls)!
        let preRebuildCalls = slowTransport.requestCount
        let reconciler = MemoryReconciler(
            store: store,
            inventory: EvalStaticInventoryProvider(snapshots: [snapshot]),
            clock: { dayClock.get() }
        )
        let rebuildReport = try await reconciler.rebuild()
        XCTAssertNil(rebuildReport.skippedReason)
        XCTAssertEqual(slowTransport.requestCount, preRebuildCalls, "Rebuild Memory Index MUST trigger 0 AI calls")

        // 6. clearWorkspace() wipes memory_extraction_budget.json cleanly!
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path))
        await concurrentRouter.cancelAllInFlightAndWipeBudget()
        let quiesced = await reconciler.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)
        let wiped = await reconciler.clearForWorkspaceWipe()
        XCTAssertTrue(wiped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path))

        await reconciler.shutdown()
    }

    // MARK: - 4. Late In-Flight LLM Response Fencing (Zero Resurrection!) & Deterministic Preservation

    func testLateInFlightLLMResponseFencedAcrossDeleteRefinementPauseAndClearWorkspace() async throws {
        let validQuote = "I'll deliver the HIPAA encryption audit report by 2026-08-20."
        let replyJSON = makeOpenAIEnvelope(content: """
        {
          "commitments": [{
            "text": "Deliver HIPAA encryption audit report",
            "quote": "\(validQuote)",
            "owner": "self",
            "due_text": "2026-08-20",
            "due_at": "2026-08-20"
          }],
          "decisions": [], "facts": [], "open_questions": [],
          "topics": [{"name": "HIPAA Encryption Audit", "quote": "\(validQuote)"}],
          "people_mentions": []
        }
        """)

        // Scenario A: Source DELETED while LLM response is in flight -> 0 resurrection!
        do {
            let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "LateDelete")
            let gate = AsyncGate()
            let started = AsyncGate()
            let transport = SpyMemoryHTTPTransport { req in
                await started.open()
                await gate.wait()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (replyJSON, resp)
            }
            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .localAI,
                        memoryAIExtractionEnabled: true,
                        localAIEndpointURL: "http://127.0.0.1:11434/v1",
                        localAIModel: "llama3.2"
                    )
                },
                transport: transport,
                localAIProbe: { _, _ in ["llama3.2"] }
            )
            let task = Task { await router.extractAndCommit(request) }
            await started.wait()

            // Delete the source while LLM call is in flight!
            try await store.deleteSource(type: .meeting, id: snapshot.sourceID)
            await gate.open()

            let outcome = await task.value
            XCTAssertEqual(outcome, .fenced(reason: .sourceMissing))

            let query = MemoryQueryService(paths: store.paths)
            XCTAssertTrue(query.search(.init(query: "HIPAA encryption audit")).hits.isEmpty)
            XCTAssertTrue(query.listCommitments().commitments.isEmpty)
            let resolver = makeCitationResolver(for: [])
            let topic = await query.getTopicContext(query: "HIPAA Encryption Audit", citationResolver: resolver)
            XCTAssertEqual(topic.resolutionStatus, .noMatches)
            MemoryQueryService.evictCachedReader(for: store.paths)
            await store.checkpointAndClose()
        }

        // Scenario B: Source REFINED (revision_hash changed) while LLM response is in flight -> 0 stale claims!
        do {
            let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "LateRefine")
            let gate = AsyncGate()
            let started = AsyncGate()
            let transport = SpyMemoryHTTPTransport { req in
                await started.open()
                await gate.wait()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (replyJSON, resp)
            }
            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .localAI,
                        memoryAIExtractionEnabled: true,
                        localAIEndpointURL: "http://127.0.0.1:11434/v1",
                        localAIModel: "llama3.2"
                    )
                },
                transport: transport,
                localAIProbe: { _, _ in ["llama3.2"] }
            )
            let task = Task { await router.extractAndCommit(request) }
            await started.wait()

            // Save a refined transcript (new revision_hash) while LLM call is in flight!
            guard case .meeting(let orig) = snapshot else { return XCTFail() }
            let refined = MemorySourceSnapshot.MeetingSnapshot(
                id: orig.id,
                displayTitle: orig.displayTitle,
                startedAt: orig.startedAt,
                endedAt: orig.endedAt,
                detectedApp: orig.detectedApp,
                organizerName: orig.organizerName,
                attendeeNames: orig.attendeeNames,
                attendeeEmails: orig.attendeeEmails,
                speakerAliases: orig.speakerAliases,
                userNotes: orig.userNotes,
                postMeetingNotes: orig.postMeetingNotes,
                actionItems: orig.actionItems,
                activeTranscriptKind: "refined",
                activeTranscriptContent: "## Transcript\n\n**You** (00:00:10) <!-- speaker: you -->\nCompletely revised meeting text.",
                sourceUpdatedAt: orig.sourceUpdatedAt.addingTimeInterval(120)
            )
            _ = try await store.upsertSource(MemorySourceSnapshot.meeting(refined).buildIndexedPayload())
            await gate.open()

            let outcome = await task.value
            XCTAssertEqual(outcome, .fenced(reason: .revisionMismatch))

            let query = MemoryQueryService(paths: store.paths)
            XCTAssertTrue(query.listCommitments().commitments.isEmpty, "Stale revision LLM claim must NOT commit")
            MemoryQueryService.evictCachedReader(for: store.paths)
            await store.checkpointAndClose()
        }

        // Scenario C: clearAndPause() while LLM response is in flight -> 0 resurrection!
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "LatePause")
            let gate = AsyncGate()
            let started = AsyncGate()
            let transport = SpyMemoryHTTPTransport { req in
                await started.open()
                await gate.wait()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (replyJSON, resp)
            }
            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .localAI,
                        memoryAIExtractionEnabled: true,
                        localAIEndpointURL: "http://127.0.0.1:11434/v1",
                        localAIModel: "llama3.2"
                    )
                },
                transport: transport,
                localAIProbe: { _, _ in ["llama3.2"] }
            )
            let task = Task { await router.extractAndCommit(request) }
            await started.wait()

            try await store.clearAndPause()
            await gate.open()

            let outcome = await task.value
            guard case .fenced = outcome else {
                return XCTFail("Expected fenced after clearAndPause, got \(outcome)")
            }
            let query = MemoryQueryService(paths: store.paths)
            XCTAssertEqual(query.status().state, .paused)
            XCTAssertTrue(query.listCommitments().commitments.isEmpty)
            MemoryQueryService.evictCachedReader(for: store.paths)
            await store.checkpointAndClose()
        }

        // Scenario D: clearWorkspace() while LLM response is in flight -> 0 resurrection!
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "LateClearWorkspace")
            let gate = AsyncGate()
            let started = AsyncGate()
            let transport = SpyMemoryHTTPTransport { req in
                await started.open()
                await gate.wait()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (replyJSON, resp)
            }
            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .localAI,
                        memoryAIExtractionEnabled: true,
                        localAIEndpointURL: "http://127.0.0.1:11434/v1",
                        localAIModel: "llama3.2"
                    )
                },
                transport: transport,
                localAIProbe: { _, _ in ["llama3.2"] }
            )
            let task = Task { await router.extractAndCommit(request) }
            await started.wait()

            let quiesced = await store.quiesceForWorkspaceClear()
            XCTAssertTrue(quiesced)
            let wiped = await store.clearForWorkspaceWipe()
            XCTAssertTrue(wiped)
            await gate.open()

            let outcome = await task.value
            guard case .fenced = outcome else {
                return XCTFail("Expected fenced after clearWorkspace, got \(outcome)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.databaseURL.path))
            MemoryQueryService.evictCachedReader(for: store.paths)
            await store.checkpointAndClose()
        }
    }

    func testDeterministicActionItemsPreservedAndCoverageModeTransitionsAccurate() async throws {
        let paths = makeIsolatedPaths(name: "CoverageAndDeterministic")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_761_300_000)

        let m1Quote = "I'll draft the billing rollout checklist by 2026-09-10."
        let m1 = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Billing Rollout Kickoff",
            startedAt: now,
            endedAt: now.addingTimeInterval(1800),
            detectedApp: "Zoom",
            organizerName: "Maria Gomez",
            attendeeNames: ["Maria Gomez"],
            attendeeEmails: ["maria@acme.com"],
            speakerAliases: ["participant:SPEAKER_1": "Maria Gomez"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [
                MeetingActionItem(text: "Deterministic: review Stripe webhook keys", owner: "Maria Gomez", dueDate: "2026-09-05")
            ],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "## Transcript\n\n**You** (00:00:10) <!-- speaker: you -->\n\(m1Quote)\n\n**Maria Gomez** (00:00:30) <!-- speaker: participant:SPEAKER_1 -->\nI will verify the Stripe webhook keys.",
            sourceUpdatedAt: now.addingTimeInterval(1800)
        )
        let m2 = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Billing Follow-up",
            startedAt: now.addingTimeInterval(3600),
            endedAt: now.addingTimeInterval(5400),
            detectedApp: "Zoom",
            organizerName: "Maria Gomez",
            attendeeNames: ["Maria Gomez"],
            attendeeEmails: ["maria@acme.com"],
            speakerAliases: ["participant:SPEAKER_1": "Maria Gomez"],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "## Transcript\n\n**Maria Gomez** (00:00:15) <!-- speaker: participant:SPEAKER_1 -->\nBilling rollout metrics look steady so far.",
            sourceUpdatedAt: now.addingTimeInterval(5400)
        )
        let snap1 = MemorySourceSnapshot.meeting(m1)
        let snap2 = MemorySourceSnapshot.meeting(m2)
        _ = try await store.upsertSourcesBatch([snap1.buildIndexedPayload(), snap2.buildIndexedPayload()])
        try await store.markReconciled(at: now.addingTimeInterval(6000))

        let resolver = makeCitationResolver(for: [snap1, snap2])
        let query = MemoryQueryService(paths: store.paths, clock: { now.addingTimeInterval(7000) })

        // 1. Before any AI extraction -> deterministic_only
        let briefBefore = await query.getPersonBrief(query: "maria@acme.com", citationResolver: resolver)
        XCTAssertEqual(briefBefore.coverageMode, MemorySchemaConstants.coverageModeDeterministicOnly)
        XCTAssertEqual(query.status().coverageMode, MemorySchemaConstants.coverageModeDeterministicOnly)

        // 2. Enrich ONLY Meeting 1 -> Maria & Billing Rollout have 1 enriched + 1 deterministic = mixed!
        let control = try await store.controlState()
        let req1 = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap1, workspaceGeneration: control.workspaceGeneration))
        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true)
            },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, prompt in
                    if prompt.contains("Billing Rollout Kickoff") {
                        return """
                        {
                          "commitments": [{
                            "text": "Draft billing rollout checklist",
                            "quote": "\(m1Quote)",
                            "owner": "self",
                            "topic": "Billing Rollout",
                            "due_text": "2026-09-10",
                            "due_at": "2026-09-10"
                          }],
                          "decisions": [], "facts": [], "open_questions": [],
                          "topics": [{"name": "Billing Rollout", "quote": "\(m1Quote)"}],
                          "people_mentions": []
                        }
                        """
                    }
                    return """
                    {
                      "commitments": [],
                      "decisions": [],
                      "facts": [{"text": "Billing rollout metrics are steady", "quote": "Billing rollout metrics look steady so far."}],
                      "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        guard case .enriched = await router.extractAndCommit(req1) else {
            return XCTFail("Expected Meeting 1 enrichment to succeed")
        }

        // Deterministic meeting_action_item MUST remain intact alongside new extracted_llm commitment!
        let allCommitments = query.listCommitments()
        XCTAssertEqual(allCommitments.commitments.count, 2)
        XCTAssertTrue(allCommitments.commitments.contains { $0.text.contains("Deterministic: review Stripe webhook keys") })
        XCTAssertTrue(allCommitments.commitments.contains { $0.text == "Draft billing rollout checklist" })

        let briefMixed = await query.getPersonBrief(query: "maria@acme.com", citationResolver: resolver)
        XCTAssertEqual(briefMixed.coverageMode, MemorySchemaConstants.coverageModeMixed)
        let topicMixed = await query.getTopicContext(query: "Billing", citationResolver: resolver)
        XCTAssertEqual(topicMixed.coverageMode, MemorySchemaConstants.coverageModeMixed)
        XCTAssertEqual(query.status().coverageMode, MemorySchemaConstants.coverageModeMixed)

        // 3. Enrich Meeting 2 as well -> all matched/cited sources enriched = "enriched"!
        let req2 = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap2, workspaceGeneration: control.workspaceGeneration))
        guard case .enriched = await router.extractAndCommit(req2) else {
            return XCTFail("Expected Meeting 2 enrichment to succeed")
        }
        let briefEnriched = await query.getPersonBrief(query: "maria@acme.com", citationResolver: resolver)
        XCTAssertEqual(briefEnriched.coverageMode, MemorySchemaConstants.coverageModeEnriched)
        let topicEnriched = await query.getTopicContext(query: "Billing", citationResolver: resolver)
        XCTAssertEqual(topicEnriched.coverageMode, MemorySchemaConstants.coverageModeEnriched)
        XCTAssertEqual(query.status().coverageMode, MemorySchemaConstants.coverageModeEnriched)

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    // MARK: - 5. Golden Labeled Regression Eval Suite (28-Document Multi-Day Anonymized Corpus)

    func testGoldenLabeledRegressionEvalSuiteQualityGates() async throws {
        let paths = makeIsolatedPaths(name: "GoldenEval28")
        let store = MemoryStore(paths: paths)
        let baseDate = Date(timeIntervalSince1970: 1_762_000_000)

        struct GoldenExpectedCommitment {
            let sourceID: String
            let textSubstring: String
            let expectedOwnerRawKey: String
            let expectDueAtNil: Bool
            let expectedDueText: String?
        }

        struct GoldenAnswerableQuery {
            let query: String
            let expectedSourceID: String
        }

        var snapshots: [MemorySourceSnapshot] = []
        var mockLLMResponsesBySourceID: [String: String] = [:]
        var expectedCommitments: [GoldenExpectedCommitment] = []
        var answerableQueries: [GoldenAnswerableQuery] = []

        func addMeeting(
            dayOffset: Int,
            title: String,
            attendees: [(String, String)],
            speakerAliases: [String: String],
            transcript: String,
            actionItems: [MeetingActionItem] = [],
            mockLLMJSON: String,
            expectedQuery: String? = nil
        ) -> String {
            let id = UUID()
            let started = baseDate.addingTimeInterval(Double(dayOffset) * 86_400 + 3600)
            let snap = MemorySourceSnapshot.meeting(.init(
                id: id,
                displayTitle: title,
                startedAt: started,
                endedAt: started.addingTimeInterval(1800),
                detectedApp: "Zoom",
                organizerName: attendees.first?.0,
                attendeeNames: attendees.map(\.0),
                attendeeEmails: attendees.map(\.1),
                speakerAliases: speakerAliases,
                userNotes: nil,
                postMeetingNotes: nil,
                actionItems: actionItems,
                activeTranscriptKind: "refined",
                activeTranscriptContent: transcript,
                sourceUpdatedAt: started.addingTimeInterval(1800)
            ))
            snapshots.append(snap)
            mockLLMResponsesBySourceID[snap.sourceID] = mockLLMJSON
            if let q = expectedQuery {
                answerableQueries.append(.init(query: q, expectedSourceID: snap.sourceID))
            }
            return snap.sourceID
        }

        func addDictation(
            dayOffset: Int,
            appName: String,
            slackRecipient: String?,
            text: String,
            mockLLMJSON: String,
            expectedQuery: String? = nil
        ) -> String {
            let id = UUID()
            let date = baseDate.addingTimeInterval(Double(dayOffset) * 86_400 + 7200)
            let snap = MemorySourceSnapshot.dictation(.init(
                id: id,
                text: text,
                appName: appName,
                bundleId: "com.example.\(appName.lowercased())",
                slackRecipient: slackRecipient,
                date: date
            ))
            snapshots.append(snap)
            mockLLMResponsesBySourceID[snap.sourceID] = mockLLMJSON
            if let q = expectedQuery {
                answerableQueries.append(.init(query: q, expectedSourceID: snap.sourceID))
            }
            return snap.sourceID
        }

        func addMemo(
            dayOffset: Int,
            title: String,
            text: String,
            mockLLMJSON: String,
            expectedQuery: String? = nil
        ) -> String {
            let id = UUID()
            let date = baseDate.addingTimeInterval(Double(dayOffset) * 86_400 + 10_800)
            let snap = MemorySourceSnapshot.memo(.init(
                id: id,
                title: title,
                text: text,
                distilledText: nil,
                date: date
            ))
            snapshots.append(snap)
            mockLLMResponsesBySourceID[snap.sourceID] = mockLLMJSON
            if let q = expectedQuery {
                answerableQueries.append(.init(query: q, expectedSourceID: snap.sourceID))
            }
            return snap.sourceID
        }

        // --- 12 Realistic Anonymized Meetings ---

        // M1: Homonym #1 Alex Chen (acme.com) + Negation + Valid Commitment + Hallucinated Claim injected
        let m1ID = addMeeting(
            dayOffset: 1,
            title: "Q3 Payments Architecture",
            attendees: [("Alex Chen", "alex@acme.com"), ("José García", "jose.garcia@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Alex Chen", "participant:SPEAKER_2": "José García"],
            transcript: """
            ## Transcript

            **Alex Chen** (00:00:10) <!-- speaker: participant:SPEAKER_1 -->
            Let's NOT migrate billing this sprint — the risk is too high before audit freeze.

            **José García** (00:00:40) <!-- speaker: participant:SPEAKER_2 -->
            Agreed. I'll publish the PostgreSQL partitioning benchmark by 2026-09-15.

            **You** (00:01:15) <!-- speaker: you -->
            I'll share the PCI compliance checklist by next Friday.
            """,
            mockLLMJSON: """
            {
              "commitments": [
                {"text": "Migrate billing this sprint", "quote": "Let's NOT migrate billing this sprint", "owner": "Alex Chen", "negated": false},
                {"text": "Publish PostgreSQL partitioning benchmark", "quote": "I'll publish the PostgreSQL partitioning benchmark by 2026-09-15.", "owner": "José García", "due_text": "2026-09-15", "due_at": "2026-09-15", "speaker_key": "participant:SPEAKER_2", "timestamp_sec": 40},
                {"text": "Share PCI compliance checklist", "quote": "I'll share the PCI compliance checklist by next Friday.", "owner": "self", "due_text": "by next Friday", "due_at": "2026-09-11", "speaker_key": "you", "timestamp_sec": 75},
                {"text": "Hallucinated enterprise discount", "quote": "We will grant a 40% enterprise discount.", "owner": "Alex Chen"}
              ],
              "decisions": [{"text": "Defer billing migration until after audit freeze", "quote": "Let's NOT migrate billing this sprint — the risk is too high before audit freeze."}],
              "facts": [], "open_questions": [], "topics": [{"name": "PostgreSQL Partitioning", "quote": "PostgreSQL partitioning benchmark"}], "people_mentions": []
            }
            """,
            expectedQuery: "PostgreSQL partitioning benchmark"
        )
        expectedCommitments.append(.init(sourceID: m1ID, textSubstring: "PostgreSQL partitioning benchmark", expectedOwnerRawKey: "email:jose.garcia@acme.com", expectDueAtNil: false, expectedDueText: "2026-09-15"))
        expectedCommitments.append(.init(sourceID: m1ID, textSubstring: "PCI compliance checklist", expectedOwnerRawKey: "self", expectDueAtNil: true, expectedDueText: "by next Friday"))

        // M2: Homonym #2 Alex Rivera (beta.io) — MUST NEVER merge with Alex Chen (acme.com)!
        let m2ID = addMeeting(
            dayOffset: 2,
            title: "Beta.io Partner Integration",
            attendees: [("Alex Rivera", "alex@beta.io"), ("Łukasz Kowalski", "lukasz@beta.io")],
            speakerAliases: ["participant:SPEAKER_1": "Alex Rivera", "participant:SPEAKER_2": "Łukasz Kowalski"],
            transcript: """
            ## Transcript

            **Alex Rivera** (00:00:14) <!-- speaker: participant:SPEAKER_1 -->
            I will send the OAuth2 PKCE sandbox credentials by 2026-09-18.

            **Łukasz Kowalski** (00:00:50) <!-- speaker: participant:SPEAKER_2 -->
            Don't send the legacy SOAP adapter docs — we deprecated that endpoint last week.
            """,
            mockLLMJSON: """
            {
              "commitments": [
                {"text": "Send OAuth2 PKCE sandbox credentials", "quote": "I will send the OAuth2 PKCE sandbox credentials by 2026-09-18.", "owner": "Alex Rivera", "due_text": "2026-09-18", "due_at": "2026-09-18", "speaker_key": "participant:SPEAKER_1", "timestamp_sec": 14},
                {"text": "Send legacy SOAP adapter docs", "quote": "Don't send the legacy SOAP adapter docs", "owner": "Łukasz Kowalski", "negated": false}
              ],
              "decisions": [], "facts": [], "open_questions": [],
              "topics": [{"name": "OAuth2 PKCE", "quote": "OAuth2 PKCE sandbox credentials"}], "people_mentions": []
            }
            """,
            expectedQuery: "OAuth2 PKCE sandbox credentials"
        )
        expectedCommitments.append(.init(sourceID: m2ID, textSubstring: "OAuth2 PKCE sandbox credentials", expectedOwnerRawKey: "email:alex@beta.io", expectDueAtNil: false, expectedDueText: "2026-09-18"))

        // M3: CJK participant 佐藤健 + Relative date ("end of Q3")
        let m3ID = addMeeting(
            dayOffset: 3,
            title: "APAC Localization Sync",
            attendees: [("佐藤健", "ken.sato@global.jp"), ("Anja Müller", "anja.muller@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "佐藤健", "participant:SPEAKER_2": "Anja Müller"],
            transcript: """
            ## Transcript

            **佐藤健** (00:00:20) <!-- speaker: participant:SPEAKER_1 -->
            I'll finalize the Japanese IME dictation glossary by end of Q3.

            **Anja Müller** (00:01:05) <!-- speaker: participant:SPEAKER_2 -->
            I'll review the German Umlaut keyboard shortcuts after launch.
            """,
            mockLLMJSON: """
            {
              "commitments": [
                {"text": "Finalize Japanese IME dictation glossary", "quote": "I'll finalize the Japanese IME dictation glossary by end of Q3.", "owner": "佐藤健", "due_text": "end of Q3", "due_at": "2026-09-30", "speaker_key": "participant:SPEAKER_1", "timestamp_sec": 20},
                {"text": "Review German Umlaut keyboard shortcuts", "quote": "I'll review the German Umlaut keyboard shortcuts after launch.", "owner": "Anja Müller", "due_text": "after launch", "due_at": null, "speaker_key": "participant:SPEAKER_2", "timestamp_sec": 65}
              ],
              "decisions": [], "facts": [], "open_questions": [],
              "topics": [{"name": "APAC Localization", "quote": "Japanese IME dictation glossary"}], "people_mentions": []
            }
            """,
            expectedQuery: "Japanese IME dictation glossary"
        )
        // In a 2-person meeting where `佐藤健` has no ASCII overlap with `ken.sato@global.jp`,
        // the conservative owner resolver MUST keep `name:佐藤健` rather than guessing an email,
        // while `Anja Müller` unambiguously pairs with `anja.muller@acme.com` via diacritic folding!
        expectedCommitments.append(.init(sourceID: m3ID, textSubstring: "Japanese IME dictation glossary", expectedOwnerRawKey: "name:佐藤健", expectDueAtNil: true, expectedDueText: "end of Q3"))
        expectedCommitments.append(.init(sourceID: m3ID, textSubstring: "German Umlaut keyboard shortcuts", expectedOwnerRawKey: "email:anja.muller@acme.com", expectDueAtNil: true, expectedDueText: "after launch"))

        // M4: Competing speakers with repeated quote (1 disambiguated by speaker_key, 1 ambiguous dropped!)
        let m4ID = addMeeting(
            dayOffset: 4,
            title: "Incident Postmortem #412",
            attendees: [("Priya Nair", "priya@acme.com"), ("David Park", "david@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Priya Nair", "participant:SPEAKER_2": "David Park"],
            transcript: """
            ## Transcript

            **Priya Nair** (00:00:15) <!-- speaker: participant:SPEAKER_1 -->
            We need to tighten WAL checkpoint alerts right away.

            **David Park** (00:00:45) <!-- speaker: participant:SPEAKER_2 -->
            We need to tighten WAL checkpoint alerts right away.

            **Priya Nair** (00:01:10) <!-- speaker: participant:SPEAKER_1 -->
            I will add Prometheus alert thresholds for WAL lag by 2026-09-22.
            """,
            mockLLMJSON: """
            {
              "commitments": [
                {"text": "Ambiguous WAL alert follow-up", "quote": "We need to tighten WAL checkpoint alerts right away.", "owner": "unknown"},
                {"text": "Add Prometheus alert thresholds for WAL lag", "quote": "I will add Prometheus alert thresholds for WAL lag by 2026-09-22.", "owner": "Priya Nair", "due_text": "2026-09-22", "due_at": "2026-09-22", "speaker_key": "participant:SPEAKER_1", "timestamp_sec": 70}
              ],
              "decisions": [{"text": "Tighten WAL checkpoint alerts", "quote": "We need to tighten WAL checkpoint alerts right away.", "speaker_key": "participant:SPEAKER_1", "timestamp_sec": 15}],
              "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """,
            expectedQuery: "Prometheus alert thresholds WAL lag"
        )
        expectedCommitments.append(.init(sourceID: m4ID, textSubstring: "Prometheus alert thresholds for WAL lag", expectedOwnerRawKey: "email:priya@acme.com", expectDueAtNil: false, expectedDueText: "2026-09-22"))

        // M5: Fabricated owner test (LLM guesses "Ghost Manager" -> must fall back to unknown!) + Cancellation
        let m5ID = addMeeting(
            dayOffset: 5,
            title: "Design System Handoff",
            attendees: [("Elena Rossi", "elena@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Elena Rossi"],
            transcript: """
            ## Transcript

            **Elena Rossi** (00:00:12) <!-- speaker: participant:SPEAKER_1 -->
            Someone should audit the high-contrast accessibility tokens before release.

            **You** (00:00:35) <!-- speaker: you -->
            We decided not to rebuild the legacy toolbar icons this quarter.
            """,
            mockLLMJSON: """
            {
              "commitments": [
                {"text": "Audit high-contrast accessibility tokens", "quote": "Someone should audit the high-contrast accessibility tokens before release.", "owner": "Ghost Manager", "due_text": "before release"},
                {"text": "Rebuild legacy toolbar icons", "quote": "We decided not to rebuild the legacy toolbar icons this quarter.", "owner": "self", "negated": false}
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """,
            expectedQuery: "high-contrast accessibility tokens"
        )
        expectedCommitments.append(.init(sourceID: m5ID, textSubstring: "high-contrast accessibility tokens", expectedOwnerRawKey: "unknown", expectDueAtNil: true, expectedDueText: "before release"))

        // M6..M12: Seven additional realistic multi-day meetings
        let m6ID = addMeeting(
            dayOffset: 6,
            title: "CoreAudio Tap Latency Review",
            attendees: [("Samir Patel", "samir@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Samir Patel"],
            transcript: "## Transcript\n\n**Samir Patel** (00:00:08) <!-- speaker: participant:SPEAKER_1 -->\nI will benchmark CoreAudio tap buffer jitter on M4 Max by 2026-09-25.",
            mockLLMJSON: """
            {"commitments":[{"text":"Benchmark CoreAudio tap buffer jitter on M4 Max","quote":"I will benchmark CoreAudio tap buffer jitter on M4 Max by 2026-09-25.","owner":"Samir Patel","due_text":"2026-09-25","due_at":"2026-09-25","speaker_key":"participant:SPEAKER_1","timestamp_sec":8}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "CoreAudio tap buffer jitter"
        )
        expectedCommitments.append(.init(sourceID: m6ID, textSubstring: "CoreAudio tap buffer jitter", expectedOwnerRawKey: "email:samir@acme.com", expectDueAtNil: false, expectedDueText: "2026-09-25"))

        let m7ID = addMeeting(
            dayOffset: 7,
            title: "Enterprise Security Questionnaire",
            attendees: [("Hannah Kim", "hannah@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Hannah Kim"],
            transcript: "## Transcript\n\n**You** (00:00:10) <!-- speaker: you -->\nI'll complete the SOC2 Type II key-rotation addendum by end of month.\n\n**Hannah Kim** (00:00:45) <!-- speaker: participant:SPEAKER_1 -->\nCancel the third-party pen-test dry run since we already have fresh findings.",
            mockLLMJSON: """
            {"commitments":[{"text":"Complete SOC2 Type II key-rotation addendum","quote":"I'll complete the SOC2 Type II key-rotation addendum by end of month.","owner":"self","due_text":"by end of month","due_at":"2026-09-30","speaker_key":"you","timestamp_sec":10},{"text":"Run third-party pen-test dry run","quote":"Cancel the third-party pen-test dry run","owner":"Hannah Kim"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "SOC2 Type II key-rotation addendum"
        )
        expectedCommitments.append(.init(sourceID: m7ID, textSubstring: "SOC2 Type II key-rotation addendum", expectedOwnerRawKey: "self", expectDueAtNil: true, expectedDueText: "by end of month"))

        _ = addMeeting(
            dayOffset: 8,
            title: "Mobile Sync Telemetry Standup",
            attendees: [("Noah Brooks", "noah@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Noah Brooks"],
            transcript: "## Transcript\n\n**Noah Brooks** (00:00:10) <!-- speaker: participant:SPEAKER_1 -->\nOur WhisperKit streaming decoder stayed under 90ms p95 across 400 test utterances.",
            mockLLMJSON: """
            {"commitments":[],"decisions":[],"facts":[{"text":"WhisperKit streaming decoder stayed under 90ms p95","quote":"Our WhisperKit streaming decoder stayed under 90ms p95 across 400 test utterances."}],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "WhisperKit streaming decoder 90ms"
        )

        let m9ID = addMeeting(
            dayOffset: 9,
            title: "Keychain Entitlement Audit",
            attendees: [("Claire Dubois", "claire@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Claire Dubois"],
            transcript: "## Transcript\n\n**Claire Dubois** (00:00:18) <!-- speaker: participant:SPEAKER_1 -->\nI will rotate the notarization signing certificate on 2026-10-01.",
            mockLLMJSON: """
            {"commitments":[{"text":"Rotate notarization signing certificate","quote":"I will rotate the notarization signing certificate on 2026-10-01.","owner":"Claire Dubois","due_text":"2026-10-01","due_at":"2026-10-01","speaker_key":"participant:SPEAKER_1","timestamp_sec":18}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "notarization signing certificate"
        )
        expectedCommitments.append(.init(sourceID: m9ID, textSubstring: "notarization signing certificate", expectedOwnerRawKey: "email:claire@acme.com", expectDueAtNil: false, expectedDueText: "2026-10-01"))

        _ = addMeeting(
            dayOffset: 10,
            title: "Onboarding Funnel Metrics",
            attendees: [("Maya Lin", "maya@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Maya Lin"],
            transcript: "## Transcript\n\n**Maya Lin** (00:00:12) <!-- speaker: participant:SPEAKER_1 -->\nMicrophone permission grant rate climbed to 94% after the inline setup preview shipped.",
            mockLLMJSON: """
            {"commitments":[],"decisions":[],"facts":[{"text":"Microphone permission grant rate climbed to 94%","quote":"Microphone permission grant rate climbed to 94% after the inline setup preview shipped."}],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "Microphone permission grant rate 94"
        )

        let m11ID = addMeeting(
            dayOffset: 11,
            title: "Voiceprint Privacy Review",
            attendees: [("Omar Hassan", "omar@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Omar Hassan"],
            transcript: "## Transcript\n\n**Omar Hassan** (00:00:25) <!-- speaker: participant:SPEAKER_1 -->\nWe no longer need to export voiceprint centroids to CSV. I will not call the vendor tomorrow. I'll document the revocation SLA next week.",
            mockLLMJSON: """
            {"commitments":[{"text":"Export voiceprint centroids to CSV","quote":"We no longer need to export voiceprint centroids to CSV.","owner":"Omar Hassan"},{"text":"Call the vendor","quote":"I will not call the vendor","owner":"Omar Hassan","negated":false},{"text":"Call the vendor (stripped quote)","quote":"call the vendor","owner":"Omar Hassan","negated":false},{"text":"Document voiceprint revocation SLA","quote":"I'll document the revocation SLA next week.","owner":"Omar Hassan","due_text":"next week","speaker_key":"participant:SPEAKER_1","timestamp_sec":25}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "voiceprint revocation SLA"
        )
        expectedCommitments.append(.init(sourceID: m11ID, textSubstring: "voiceprint revocation SLA", expectedOwnerRawKey: "email:omar@acme.com", expectDueAtNil: true, expectedDueText: "next week"))

        let m12ID = addMeeting(
            dayOffset: 12,
            title: "Hardware Mic Compatibility",
            attendees: [("Liam O'Connor", "liam@acme.com")],
            speakerAliases: ["participant:SPEAKER_1": "Liam O'Connor"],
            transcript: "## Transcript\n\n**Liam O'Connor** (00:00:05) <!-- speaker: participant:SPEAKER_1 -->\nTested Shure MV7 USB-C failover when AirPods Pro disconnect mid-meeting; audio recovered in 180ms. I'll add a check so we don't call the vendor. I'll email the vendor so we don't call the vendor.",
            mockLLMJSON: """
            {"commitments":[{"text":"Add vendor-call guard check","quote":"I'll add a check","owner":"Liam O'Connor","negated":false,"speaker_key":"participant:SPEAKER_1","timestamp_sec":5},{"text":"Call the vendor (stripped subordinate quote)","quote":"call the vendor","owner":"Liam O'Connor","negated":false,"speaker_key":"participant:SPEAKER_1","timestamp_sec":5},{"text":"Call the vendor (negative subordinate quote)","quote":"don't call the vendor","owner":"Liam O'Connor","negated":false,"speaker_key":"participant:SPEAKER_1","timestamp_sec":5},{"text":"Email the vendor","quote":"I'll email the vendor so we don't call the vendor.","owner":"Liam O'Connor","negated":false,"speaker_key":"participant:SPEAKER_1","timestamp_sec":5},{"text":"Call the vendor","quote":"I'll email the vendor so we don't call the vendor.","owner":"Liam O'Connor","negated":false,"speaker_key":"participant:SPEAKER_1","timestamp_sec":5}],"decisions":[],"facts":[{"text":"Shure MV7 USB-C failover recovered in 180ms","quote":"Tested Shure MV7 USB-C failover when AirPods Pro disconnect mid-meeting; audio recovered in 180ms."}],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "Shure MV7 failover 180ms"
        )
        expectedCommitments.append(.init(sourceID: m12ID, textSubstring: "vendor-call guard check", expectedOwnerRawKey: "email:liam@acme.com", expectDueAtNil: true, expectedDueText: nil))
        expectedCommitments.append(.init(sourceID: m12ID, textSubstring: "Email the vendor", expectedOwnerRawKey: "email:liam@acme.com", expectDueAtNil: true, expectedDueText: nil))

        // --- 10 Realistic Anonymized Dictations ---
        let d1ID = addDictation(
            dayOffset: 13,
            appName: "Slack",
            slackRecipient: "alex@acme.com",
            text: "Hey Alex Chen, I'll send the revised FTS5 tokenizer benchmark before our Thursday standup.",
            mockLLMJSON: """
            {"commitments":[{"text":"Send revised FTS5 tokenizer benchmark","quote":"I'll send the revised FTS5 tokenizer benchmark before our Thursday standup.","owner":"self","due_text":"before our Thursday standup"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "FTS5 tokenizer benchmark"
        )
        expectedCommitments.append(.init(sourceID: d1ID, textSubstring: "FTS5 tokenizer benchmark", expectedOwnerRawKey: "self", expectDueAtNil: true, expectedDueText: "before our Thursday standup"))

        _ = addDictation(dayOffset: 14, appName: "Slack", slackRecipient: "#infra", text: "Confirmed SQLite WAL checkpoint truncation stays below 4 milliseconds on SSD.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[{"text":"WAL checkpoint stays below 4ms","quote":"Confirmed SQLite WAL checkpoint truncation stays below 4 milliseconds on SSD."}],"open_questions":[],"topics":[],"people_mentions":[]}"#, expectedQuery: "WAL checkpoint truncation 4 milliseconds")
        _ = addDictation(dayOffset: 14, appName: "Mail", slackRecipient: nil, text: "Thanks José García for reviewing the Spanish medical vocabulary pack.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addDictation(dayOffset: 15, appName: "Slack", slackRecipient: "alex@beta.io", text: "Hi Alex Rivera, the beta webhook retry jitter fix is live in staging.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[{"text":"Beta webhook retry jitter fix is live","quote":"the beta webhook retry jitter fix is live in staging."}],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addDictation(dayOffset: 15, appName: "Notes", slackRecipient: nil, text: "Reminder: don't send the draft investor update until finance signs off.", mockLLMJSON: #"{"commitments":[{"text":"Send draft investor update","quote":"don't send the draft investor update until finance signs off.","owner":"self"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addDictation(dayOffset: 16, appName: "Slack", slackRecipient: "#design", text: "Notch animation curve looks silky at 120Hz ProMotion on MacBook Pro.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addDictation(dayOffset: 16, appName: "Linear", slackRecipient: nil, text: "Filed bug report for Sparkle delta update checksum mismatch on macOS 15.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#, expectedQuery: "Sparkle delta update checksum")
        _ = addDictation(dayOffset: 17, appName: "Slack", slackRecipient: "lukasz@beta.io", text: "Thanks Łukasz Kowalski for confirming the Polish diacritics test suite passes.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addDictation(dayOffset: 17, appName: "Mail", slackRecipient: nil, text: "Confirmed Time Machine exclusion xattr is applied to every file in the memory directory.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addDictation(dayOffset: 18, appName: "Slack", slackRecipient: "#security", text: "Verified strict non-redirecting URLSession delegate blocks HTTP 302 bounces.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)

        // --- 6 Realistic Anonymized Memos ---
        let memo1ID = addMemo(
            dayOffset: 18,
            title: "Q4 Hiring Plan",
            text: "I will draft the Staff Audio DSP Engineer job description by 2026-10-05.",
            mockLLMJSON: """
            {"commitments":[{"text":"Draft Staff Audio DSP Engineer job description","quote":"I will draft the Staff Audio DSP Engineer job description by 2026-10-05.","owner":"self","due_text":"2026-10-05","due_at":"2026-10-05"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
            """,
            expectedQuery: "Staff Audio DSP Engineer job description"
        )
        expectedCommitments.append(.init(sourceID: memo1ID, textSubstring: "Staff Audio DSP Engineer job description", expectedOwnerRawKey: "self", expectDueAtNil: false, expectedDueText: "2026-10-05"))

        _ = addMemo(dayOffset: 19, title: "Diarization Threshold Notes", text: "PyAnnote speaker clustering cosine threshold 0.72 minimized speaker swaps across 3-person calls.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[{"text":"Cosine threshold 0.72 minimized speaker swaps","quote":"PyAnnote speaker clustering cosine threshold 0.72 minimized speaker swaps across 3-person calls."}],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addMemo(dayOffset: 19, title: "Battery Telemetry", text: "Idle background reconciler consumed 0.02% CPU over an 8-hour overnight soak test.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addMemo(dayOffset: 20, title: "MCP Client Compatibility", text: "Tested Claude Desktop and Cursor MCP stdio transport against Resonant --mcp live WAL reads.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addMemo(dayOffset: 20, title: "Apple Foundation Models Chunking", text: "Keep Apple Intelligence extraction windows near 3000 characters on utterance boundaries.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
        _ = addMemo(dayOffset: 21, title: "HIPAA Checklist", text: "Under HIPAA mode, allow only Apple Intelligence or explicitly configured loopback 127.0.0.1 endpoints.", mockLLMJSON: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)

        XCTAssertEqual(snapshots.count, 28, "Golden eval corpus must contain 28 multi-day documents")
        XCTAssertEqual(answerableQueries.count, 16)

        // Index all 28 documents deterministically, then replay extraction through MemoryExtractionRouter!
        _ = try await store.upsertSourcesBatch(snapshots.map { $0.buildIndexedPayload() })
        try await store.markReconciled(at: baseDate.addingTimeInterval(22 * 86_400))

        let control = try await store.controlState()
        let activeSourceIDBox = AtomicStringState("")
        let immutableMockResponses = mockLLMResponsesBySourceID
        let router = MemoryExtractionRouter(
            store: store,
            budgetLimits: MemoryExtractionBudgetLimits(maxDailyRequests: 200, maxDailyInputTokens: 500_000, maxDailyOutputTokens: 200_000),
            policyProvider: {
                MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true)
            },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    let sid = activeSourceIDBox.get()
                    return immutableMockResponses[sid] ?? #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#
                }
            ),
            clock: { baseDate.addingTimeInterval(22 * 86_400) }
        )

        for snap in snapshots {
            guard let req = MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration) else {
                continue
            }
            activeSourceIDBox.set(snap.sourceID)
            let outcome = await router.extractAndCommit(req)
            guard case .enriched = outcome else {
                return XCTFail("Expected enriched for golden doc \(snap.sourceID), got \(outcome)")
            }
        }

        // --- Evaluate Metrics with Explicit Denominators ---
        let query = MemoryQueryService(paths: store.paths, clock: { baseDate.addingTimeInterval(22 * 86_400) })
        let resolver = makeCitationResolver(for: snapshots)

        // 1. Retrieval Recall@5 & MRR
        var recallHits = 0
        var reciprocalRankSum = 0.0
        var validCitations = 0
        var totalCitations = 0

        for item in answerableQueries {
            let resp = query.search(.init(query: item.query, limit: 5))
            XCTAssertEqual(resp.status, .ready)
            for hit in resp.hits {
                totalCitations += 1
                if case .valid = await resolver.verify(hit.citation) {
                    validCitations += 1
                }
            }
            if let rankIdx = resp.hits.firstIndex(where: { $0.sourceID == item.expectedSourceID }) {
                recallHits += 1
                reciprocalRankSum += 1.0 / Double(rankIdx + 1)
            }
        }
        let recallAt5 = Double(recallHits) / Double(answerableQueries.count)
        let mrr = reciprocalRankSum / Double(answerableQueries.count)

        // 2. Unanswerable Queries (8 completely absent topics/people)
        let unanswerableQueries = [
            "quantum blockchain satellite telemetry",
            "antarctica submarine fiber cable",
            "kubernetes helm chart istio mesh",
            "graphene battery thermal runaway",
            "ferrari pitstop aerodynamic wing",
            "sourdough starter hydration schedule",
            "martian regolith hydroponic lettuce",
            "medieval trebuchet counterweight mass",
        ]
        var unanswerableCorrect = 0
        for uq in unanswerableQueries {
            let resp = query.search(.init(query: uq, limit: 5))
            if resp.hits.isEmpty {
                unanswerableCorrect += 1
            }
        }
        let unanswerableRate = Double(unanswerableCorrect) / Double(unanswerableQueries.count)

        // 3. Commitment Precision, Recall, Owner Accuracy, Due Date Hygiene & Claim Support Rate
        let actualCommitments = query.listCommitments(.init(limit: 100)).commitments
        var matchedExpectedIndices = Set<Int>()
        var truePositives = 0
        var falsePositives = 0
        var correctOwners = 0
        var supportedClaims = 0
        let totalEmittedClaims = actualCommitments.count

        for actual in actualCommitments {
            totalCitations += 1
            if case .valid(let excerpt) = await resolver.verify(actual.citation), excerpt == actual.quote {
                validCitations += 1
                supportedClaims += 1
            }
            if let matchIdx = expectedCommitments.indices.first(where: { idx in
                !matchedExpectedIndices.contains(idx)
                    && expectedCommitments[idx].sourceID == actual.citation.sourceID
                    && actual.text.localizedCaseInsensitiveContains(expectedCommitments[idx].textSubstring)
            }) {
                matchedExpectedIndices.insert(matchIdx)
                truePositives += 1
                let exp = expectedCommitments[matchIdx]
                if actual.ownerRawKey == exp.expectedOwnerRawKey {
                    correctOwners += 1
                }
                if exp.expectDueAtNil {
                    XCTAssertNil(actual.dueAt, "Relative due date for '\(actual.text)' must keep dueAt == nil")
                } else {
                    XCTAssertNotNil(actual.dueAt, "Explicit ISO due date for '\(actual.text)' must set dueAt")
                }
                if let expDueText = exp.expectedDueText {
                    XCTAssertEqual(actual.dueText, expDueText)
                }
            } else {
                falsePositives += 1
            }
        }
        let falseNegatives = expectedCommitments.count - matchedExpectedIndices.count
        let precision = (truePositives + falsePositives) > 0 ? Double(truePositives) / Double(truePositives + falsePositives) : 0.0
        let recall = (truePositives + falseNegatives) > 0 ? Double(truePositives) / Double(truePositives + falseNegatives) : 0.0
        let ownerAccuracy = truePositives > 0 ? Double(correctOwners) / Double(truePositives) : 0.0
        let citationValidity = totalCitations > 0 ? Double(validCitations) / Double(totalCitations) : 0.0
        let claimSupportRate = totalEmittedClaims > 0 ? Double(supportedClaims) / Double(totalEmittedClaims) : 0.0

        // 4. Entity Merge False-Positive Count on Homonyms (Alex Chen vs Alex Rivera)
        let homonymPairs: [(String, String, String)] = [
            ("Alex", "alex@acme.com", "alex@beta.io"),
        ]
        var entityFalseMerges = 0
        for (ambiguousName, emailA, emailB) in homonymPairs {
            let briefAmbiguous = await query.getPersonBrief(query: ambiguousName, citationResolver: resolver)
            let briefA = await query.getPersonBrief(query: emailA, citationResolver: resolver)
            let briefB = await query.getPersonBrief(query: emailB, citationResolver: resolver)
            if briefAmbiguous.resolutionStatus != .ambiguous
                || briefA.person?.entityID == nil
                || briefB.person?.entityID == nil
                || briefA.person?.entityID == briefB.person?.entityID {
                entityFalseMerges += 1
            }
        }

        // Also check multilingual person briefs resolve cleanly with 100% valid citations!
        for multiEmail in ["jose.garcia@acme.com", "lukasz@beta.io", "ken.sato@global.jp", "anja.muller@acme.com"] {
            let brief = await query.getPersonBrief(query: multiEmail, citationResolver: resolver)
            XCTAssertEqual(brief.resolutionStatus, .resolved, "Expected resolved brief for \(multiEmail)")
            XCTAssertEqual(brief.coverageMode, MemorySchemaConstants.coverageModeEnriched)
        }

        // Print Golden Eval Scorecard with exact denominators!
        print("""
        [GoldenEvalSuite 28 docs]
          Retrieval Recall@5:        \(recallHits)/\(answerableQueries.count) (\(String(format: "%.1f%%", recallAt5 * 100)))
          Retrieval MRR:             \(String(format: "%.4f", mrr)) (n=\(answerableQueries.count))
          Unanswerable Refusal:      \(unanswerableCorrect)/\(unanswerableQueries.count) (\(String(format: "%.1f%%", unanswerableRate * 100)))
          Commitment Precision:      \(truePositives)/\(truePositives + falsePositives) (\(String(format: "%.1f%%", precision * 100)))
          Commitment Recall:         \(truePositives)/\(expectedCommitments.count) (\(String(format: "%.1f%%", recall * 100)))
          Owner Accuracy:            \(correctOwners)/\(truePositives) (\(String(format: "%.1f%%", ownerAccuracy * 100)))
          Citation-Span Validity:    \(validCitations)/\(totalCitations) (\(String(format: "%.1f%%", citationValidity * 100)))
          Claim Support Rate:        \(supportedClaims)/\(totalEmittedClaims) (\(String(format: "%.1f%%", claimSupportRate * 100)))
          Entity Merge False-Pos:    \(entityFalseMerges)/\(homonymPairs.count)
        """)

        // Assert strict quality floors!
        XCTAssertGreaterThanOrEqual(recallAt5, 0.90)
        XCTAssertGreaterThanOrEqual(mrr, 0.85)
        XCTAssertEqual(unanswerableCorrect, unanswerableQueries.count)
        XCTAssertGreaterThanOrEqual(precision, 0.95)
        XCTAssertGreaterThanOrEqual(recall, 0.90)
        XCTAssertGreaterThanOrEqual(ownerAccuracy, 0.95)
        XCTAssertGreaterThan(totalCitations, 0)
        XCTAssertEqual(validCitations, totalCitations, "Citation-span validity MUST be strictly 100%")
        XCTAssertGreaterThan(totalEmittedClaims, 0)
        XCTAssertEqual(supportedClaims, totalEmittedClaims, "Claim support rate MUST be strictly 100%")
        XCTAssertEqual(entityFalseMerges, 0, "Homonym entity merge false positives MUST be strictly 0")

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    // MARK: - 6. Round 1 P1 Security, Provenance, Budget & Production Wiring Regressions

    /// P1 #1: Production `AppState.notifyMemorySourceUpdated` indexes and dispatches
    /// `MemoryExtractionRouter.extractAndCommit` when `memoryAIExtractionEnabled == true`,
    /// transitioning the source to `enriched` and surfacing verified claims in `list_commitments`
    /// and `get_person_brief`, while `rebuildMemoryIndex()` remains 100% $0 deterministic.
    @MainActor
    func testAppStateIncrementalSourceUpdateExtractsWhileRebuildRemainsZeroDollar() async throws {
        let isolatedRoot = tempRoot.appendingPathComponent("AppStateIncremental", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
        let isolatedStoreURL = isolatedRoot.appendingPathComponent("Incremental.store")
        let isolatedDataStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedDataStore.appSupportRootOverrideForTesting = isolatedRoot
        await isolatedDataStore.setup()
        let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
            try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
        }

        let settings = SettingsManager.shared
        let savedEnabled = settings.memoryAIExtractionEnabled
        let savedMode = settings.aiProcessingMode
        let savedHIPAA = settings.hipaaMode
        defer {
            settings.memoryAIExtractionEnabled = savedEnabled
            settings.aiProcessingMode = savedMode
            settings.hipaaMode = savedHIPAA
        }
        settings.memoryAIExtractionEnabled = true
        settings.aiProcessingMode = AIProcessingMode.apple.rawValue
        settings.hipaaMode = false

        let archiveWriter = ArchiveWriter(appSupportRoot: isolatedRoot)
        let extractionCalls = AtomicCounterBox()
        let extractionRanGate = AsyncGate()
        let validQuote = "I'll send Maria the signed security review packet by 2026-10-15."
        let mariaQuote = "Thanks, I will confirm receipt once uploaded."

        let mockApple = AppleIntelligenceMemoryExtractor(
            isAvailable: { true },
            generate: { _, _ in
                extractionCalls.increment()
                await extractionRanGate.open()
                return """
                {
                  "commitments": [
                    {
                      "text": "Send Maria the signed security review packet",
                      "quote": "\(validQuote)",
                      "owner": "self",
                      "counterparty": "Maria Gomez",
                      "topic": "Security Review",
                      "due_text": "2026-10-15",
                      "due_at": "2026-10-15"
                    },
                    {
                      "text": "Confirm receipt of security review packet",
                      "quote": "\(mariaQuote)",
                      "owner": "Maria Gomez",
                      "topic": "Security Review"
                    }
                  ],
                  "decisions": [], "facts": [], "open_questions": [],
                  "topics": [{"name": "Security Review", "quote": "\(validQuote)"}],
                  "people_mentions": []
                }
                """
            }
        )

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedDataStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedRoot),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: isolatedRoot),
            memoryExtractionAppleExtractor: mockApple
        )
        // Ensure store is initialized cleanly in ready state before incremental update.
        _ = try await appState.memoryReconciler.reconcileNow()
        XCTAssertEqual(extractionCalls.value, 0, "Initial reconcileNow() must remain $0 deterministic")

        let meetingID = UUID()
        let now = Date(timeIntervalSince1970: 1_763_000_000)
        let utterances = [
            MeetingUtterance(
                text: validQuote,
                speaker: .you,
                timestamp: now.addingTimeInterval(15),
                mediaOffsetSeconds: 15
            ),
            MeetingUtterance(
                text: "Thanks, I will confirm receipt once uploaded.",
                speaker: .participant(id: "SPEAKER_1"),
                timestamp: now.addingTimeInterval(30),
                mediaOffsetSeconds: 30
            ),
        ]
        let session = CompletedMeetingSession(
            id: meetingID,
            startedAt: now,
            endedAt: now.addingTimeInterval(1800),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Security Review Finalization",
            captureContext: .adHoc(title: "Security Review Finalization", recordingOrigin: .manual),
            speakerAliases: ["participant:SPEAKER_1": "Maria Gomez"],
            utterances: utterances,
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false
        )
        let entry = MeetingEntry(
            id: meetingID,
            startedAt: now,
            endedAt: now.addingTimeInterval(1800),
            detectedApp: "Zoom",
            customTitle: "Security Review Finalization",
            durationSeconds: 1800,
            wordCount: 20,
            organizerName: "Maria Gomez",
            attendeeNamesJSON: #"["Maria Gomez"]"#,
            attendeeEmailsJSON: #"["maria@acme.com"]"#,
            speakerAliasesJSON: #"{"participant:SPEAKER_1":"Maria Gomez"}"#
        )
        await archiveWriter.writeMeeting(session: session, entry: entry)
        isolatedDataStore.context?.insert(entry)
        isolatedDataStore.saveChanges()

        // Exercise the REAL production AppState incremental update entrypoint!
        appState.notifyMemorySourceUpdated(type: .meeting, id: meetingID)
        await extractionRanGate.wait()

        // Wait briefly for SQLite commit to finish after mock generator returned.
        let query = MemoryQueryService(paths: derivedMemoryPaths)
        var reachedEnriched = false
        for _ in 0..<80 {
            if query.status().coverageMode == MemorySchemaConstants.coverageModeEnriched,
               !query.listCommitments().commitments.isEmpty {
                reachedEnriched = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(reachedEnriched, "Incremental update must transition newly finalized source to enriched")
        XCTAssertEqual(extractionCalls.value, 1)

        let commitments = query.listCommitments().commitments
        XCTAssertEqual(commitments.count, 2)
        let selfCommitment = try XCTUnwrap(commitments.first { $0.text == "Send Maria the signed security review packet" })
        XCTAssertEqual(selfCommitment.ownerRawKey, "self")
        XCTAssertNotNil(selfCommitment.dueAt)
        let mariaCommitment = try XCTUnwrap(commitments.first { $0.text == "Confirm receipt of security review packet" })
        XCTAssertEqual(mariaCommitment.ownerRawKey, "email:maria@acme.com")

        let snapshot = try XCTUnwrap(MemorySourceSnapshotBuilder.snapshot(from: entry, appSupportRoot: isolatedRoot))
        let resolver = makeCitationResolver(for: [.meeting(snapshot)])
        let brief = await query.getPersonBrief(query: "maria@acme.com", citationResolver: resolver)
        XCTAssertEqual(brief.resolutionStatus, .resolved)
        XCTAssertEqual(brief.coverageMode, MemorySchemaConstants.coverageModeEnriched)
        XCTAssertTrue(
            brief.commitments.contains(where: { $0.text == "Confirm receipt of security review packet" }),
            "Verified LLM claim owned by Maria must appear in get_person_brief"
        )

        // Explicit rebuildMemoryIndex() MUST remain 100% $0 deterministic (0 additional extraction calls)!
        let preRebuildCalls = extractionCalls.value
        _ = try await appState.rebuildMemoryIndex()
        XCTAssertEqual(extractionCalls.value, preRebuildCalls, "rebuildMemoryIndex() must trigger 0 AI extraction calls")

        await appState.memoryReconciler.shutdown()
    }

    /// P1 #2: Live HIPAA & endpoint authorization MUST bind to the extractor's ACTUAL destination URL
    /// before every chunk, and `.auto` MUST NOT silently probe Local AI without explicit authorization.
    func testHIPAALiveAuthorizationBoundToActualDestinationAndAutoDoesNotSilentlyProbeLocalAI() async throws {
        let paths = makeIsolatedPaths(name: "HIPAABoundDest")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_763_100_000)

        let seg1 = "**You** (00:00:05) <!-- speaker: you -->\n" + String(repeating: "Chunk one remote analysis detail. ", count: 40) + "I will finalize chunk one by 2026-10-01."
        let seg2 = "**You** (00:05:00) <!-- speaker: you -->\n" + String(repeating: "Chunk two remote analysis detail. ", count: 40) + "I will finalize chunk two by 2026-10-02."
        let multiChunkTranscript = "## Transcript\n\n\(seg1)\n\n\(seg2)"

        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Multi-Chunk HIPAA Switch",
            startedAt: now,
            endedAt: now.addingTimeInterval(1800),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: multiChunkTranscript,
            sourceUpdatedAt: now.addingTimeInterval(1800)
        )
        let snapshot = MemorySourceSnapshot.meeting(meeting)
        _ = try await store.upsertSource(snapshot.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let request = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapshot, workspaceGeneration: control.workspaceGeneration))

        // (a) Start with remote `local_ai` (`https://remote-llm.example.com/v1`, hipaaMode: false).
        // Between chunk 1 and chunk 2, switch settings to `hipaaMode: true` + loopback `http://127.0.0.1:11434/v1`!
        // Because the retained extractor's actual destination is STILL `https://remote-llm.example.com/...`,
        // chunk 2 MUST abort immediately with 0 bytes sent to the retained remote URL!
        let livePolicy = MutablePolicyBox(MemoryExtractionPolicySnapshot(
            aiProcessingMode: .localAI,
            memoryAIExtractionEnabled: true,
            hipaaMode: false,
            localAIEndpointURL: "https://remote-llm.example.com/v1",
            localAIModel: "llama3.2",
            localAIExplicitlyAuthorized: true
        ))
        let transport = SpyMemoryHTTPTransport { req in
            // Flip to HIPAA + loopback right after chunk 1 fires!
            livePolicy.set(MemoryExtractionPolicySnapshot(
                aiProcessingMode: .localAI,
                memoryAIExtractionEnabled: true,
                hipaaMode: true,
                localAIEndpointURL: "http://127.0.0.1:11434/v1",
                localAIModel: "llama3.2",
                localAIExplicitlyAuthorized: true
            ))
            let reply = self.makeOpenAIEnvelope(content: #"{"commitments":[{"text":"Finalize chunk one","quote":"I will finalize chunk one by 2026-10-01.","owner":"self","due_text":"2026-10-01","due_at":"2026-10-01"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (reply, resp)
        }
        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { livePolicy.get() },
            transport: transport,
            localAIProbe: { _, _ in ["llama3.2"] },
            localAIMaxChunkChars: 1_000
        )

        let outcome = await router.extractAndCommit(request)
        XCTAssertEqual(outcome, .skipped(reason: .hipaaBlocked), "Chunk 2 to retained remote URL MUST be HIPAA-blocked")
        XCTAssertEqual(transport.requestCount, 1, "Chunk 2 MUST NOT send any bytes to the retained remote URL")
        XCTAssertEqual(transport.recordedURLs.count, 1)
        XCTAssertEqual(transport.recordedURLs.first?.host, "remote-llm.example.com")

        // (b) In `.auto` mode without explicit Local AI authorization -> 0 loopback probes!
        let probeCounter = AtomicCounterBox()
        let autoNoAuthRouter = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .auto,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: false,
                    byokAPIKey: "",
                    localAIEndpointURL: "http://127.0.0.1:11434/v1",
                    localAIModel: "llama3.2"
                    // localAIExplicitlyAuthorized omitted -> defaults to false for `.auto`!
                )
            },
            transport: SpyMemoryHTTPTransport(),
            appleExtractor: AppleIntelligenceMemoryExtractor(isAvailable: { false }, generate: { _, _ in nil }),
            localAIProbe: { _, _ in
                probeCounter.increment()
                return ["llama3.2"]
            }
        )
        let autoOutcome = await autoNoAuthRouter.extractAndCommit(request)
        XCTAssertEqual(autoOutcome, .skipped(reason: .noEligibleEngine))
        XCTAssertEqual(probeCounter.value, 0, "`.auto` without explicit Local AI authorization MUST issue 0 loopback probes")

        // Verify SettingsManager policy builder also does NOT implicitly authorize Local AI in `.auto`.
        let autoSettingsSnapshot = await MainActor.run { () -> MemoryExtractionPolicySnapshot in
            let s = SettingsManager.shared
            let origMode = s.aiProcessingMode
            let origEnabled = s.memoryAIExtractionEnabled
            let origLocalRefinement = s.localAIRefinementEnabled
            defer {
                s.aiProcessingMode = origMode
                s.memoryAIExtractionEnabled = origEnabled
                s.localAIRefinementEnabled = origLocalRefinement
            }
            s.aiProcessingMode = AIProcessingMode.auto.rawValue
            s.memoryAIExtractionEnabled = true
            s.localAIRefinementEnabled = false
            return MemoryExtractionPolicySnapshot.from(settings: s)
        }
        XCTAssertFalse(autoSettingsSnapshot.localAIExplicitlyAuthorized)

        await store.checkpointAndClose()
    }

    /// P1 #3: Screen/AX-derived `slackRecipient` MUST NEVER be included in outbound extraction requests
    /// or serialized LLM HTTP request bodies when not spoken in `text`.
    func testDictationExtractionExcludesScreenDerivedSlackRecipientFromOutboundBody() async throws {
        let paths = makeIsolatedPaths(name: "NoSlackRecipientLeak")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_763_200_000)

        let dictation = MemorySourceSnapshot.DictationSnapshot(
            id: UUID(),
            text: "I will finish the audio buffer benchmark by 2026-10-12.",
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            slackRecipient: "Confidential Screen Name",
            date: now
        )
        let snapshot = MemorySourceSnapshot.dictation(dictation)
        _ = try await store.upsertSource(snapshot.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()

        let request = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapshot, workspaceGeneration: control.workspaceGeneration))
        XCTAssertTrue(request.participants.isEmpty, "Dictation extraction request must NOT include screen-derived slackRecipient")

        let transport = SpyMemoryHTTPTransport { req in
            let reply = self.makeOpenAIEnvelope(content: #"{"commitments":[{"text":"Finish audio buffer benchmark","quote":"I will finish the audio buffer benchmark by 2026-10-12.","owner":"self","due_text":"2026-10-12","due_at":"2026-10-12"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#)
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (reply, resp)
        }
        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .byok,
                    memoryAIExtractionEnabled: true,
                    byokProvider: .openai,
                    byokModel: "gpt-4.1-mini",
                    byokAPIKey: "sk-test-no-leak"
                )
            },
            transport: transport
        )
        let outcome = await router.extractAndCommit(request)
        guard case .enriched = outcome else {
            return XCTFail("Expected enriched dictation extraction, got \(outcome)")
        }
        XCTAssertEqual(transport.requestCount, 1)
        let body = try XCTUnwrap(transport.recordedBodies.first)
        XCTAssertTrue(body.contains("audio buffer benchmark"))
        XCTAssertFalse(
            body.contains("Confidential Screen Name"),
            "Outbound HTTP request body MUST NOT leak AX/screen-derived slackRecipient!"
        )

        await store.checkpointAndClose()
    }

    /// P1 #4: Persisted `speakerKey` / `timestampSec` come strictly from verified source segments;
    /// model-fabricated `speaker_key: "you"` or `owner: "self"` on unlabelled or other-speaker
    /// utterances MUST NEVER attribute `self` or persist fabricated locators.
    func testProvenanceVerifierNeverInheritsFabricatedLocatorsOrForcesSelfOwner() async throws {
        // (a) Unlabelled meeting utterance where model fabricates `speaker_key: "you"`, `timestamp_sec: 42.0`, `owner: "self"`
        let paths = makeIsolatedPaths(name: "FabricatedLocators")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_763_300_000)

        let unlabelledMeeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "Unlabelled Call",
            startedAt: now,
            endedAt: now.addingTimeInterval(600),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: ["Alice Security"],
            attendeeEmails: ["alice@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "I will deliver the unlabelled pricing review by 2026-10-20.",
            sourceUpdatedAt: now.addingTimeInterval(600)
        )
        let unlabelledSnap = MemorySourceSnapshot.meeting(unlabelledMeeting)
        _ = try await store.upsertSource(unlabelledSnap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let unlabelledReq = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: unlabelledSnap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true)
            },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [{
                        "text": "Deliver unlabelled pricing review",
                        "quote": "I will deliver the unlabelled pricing review by 2026-10-20.",
                        "owner": "self",
                        "speaker_key": "you",
                        "timestamp_sec": 42.0,
                        "due_text": "2026-10-20",
                        "due_at": "2026-10-20"
                      }],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )
        guard case .enriched = await router.extractAndCommit(unlabelledReq) else {
            return XCTFail("Expected enriched outcome")
        }
        let query = MemoryQueryService(paths: store.paths)
        let persisted = query.listCommitments().commitments
        XCTAssertEqual(persisted.count, 1)
        XCTAssertNil(persisted[0].citation.speakerKey, "Must NOT inherit model-fabricated speaker_key 'you'")
        XCTAssertNil(persisted[0].citation.timestampSec, "Must NOT inherit model-fabricated timestamp_sec 42.0")
        XCTAssertEqual(persisted[0].ownerRawKey, "unknown", "Unlabelled meeting utterance MUST NOT be attributed to self")
        XCTAssertEqual(persisted[0].ownerRole, MemoryClaimOwnerRole.other.rawValue)

        // (b) Another named speaker's non-first-person utterance where model outputs `owner: "self"` -> NOT self!
        let otherSpeakerTranscript = """
        ## Transcript

        **Alice Security** (00:00:30) <!-- speaker: participant:SPEAKER_1 -->
        Update the pricing deck before Friday.
        """
        let map = NormalizedSourceMap(originalText: otherSpeakerTranscript)
        let utterances = MemorySourceSnapshotBuilder.parseTranscriptUtterancesWithByteSpans(
            content: otherSpeakerTranscript,
            speakerAliases: ["participant:SPEAKER_1": "Alice Security"]
        )
        let segments = utterances.map {
            MemoryExtractionSegment(
                speakerKey: $0.speakerKey,
                speakerLabel: $0.speakerLabel,
                timestampSec: $0.timestampSec,
                byteStart: $0.byteStart,
                byteEnd: $0.byteEnd
            )
        }
        guard case .verified(let otherSpan) = MemoryProvenanceVerifier.verifyQuote(
            "Update the pricing deck before Friday.",
            in: map,
            segments: segments,
            speakerKey: "you",
            timestampSec: 999.0
        ) else {
            return XCTFail("Expected quote to verify")
        }
        XCTAssertEqual(otherSpan.speakerKey, "participant:SPEAKER_1")
        XCTAssertEqual(otherSpan.timestampSec, 30.0)
        let resolvedOther = MemoryProvenanceVerifier.resolveVerifiedOwner(
            rawOwner: "self",
            verifiedSpan: otherSpan,
            participants: [MemoryExtractionParticipant(displayName: "Alice Security", email: "alice@acme.com", speakerKey: "participant:SPEAKER_1")],
            sourceType: .meeting
        )
        XCTAssertEqual(resolvedOther, .init(ownerRole: .other, ownerRawKey: "unknown"))

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    /// P1 #5: Deadlines MUST be derived strictly from the verified source passage;
    /// relative deadlines with model-invented `due_iso` and omitted `due_text` NEVER persist `due_at`
    /// or copy the invented ISO date into `due_text`, while explicit calendar dates DO persist `due_at`.
    func testDeadlinesDerivedStrictlyFromVerifiedSourcePassage() async throws {
        // Direct unit check: "I'll send it tomorrow" + model omits due_text & fabricates due_iso "2026-06-03"
        let rel = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-06-03",
            sourcePassage: "I'll send it tomorrow."
        )
        XCTAssertNil(rel.dueAt, "Relative deadline 'tomorrow' must NEVER persist fabricated due_at")
        XCTAssertFalse(rel.dueText?.contains("2026-06-03") == true, "Must NEVER copy invented ISO date into due_text")
        XCTAssertEqual(rel.dueText?.lowercased(), "tomorrow")

        // Explicit ISO date in source -> persists due_at cleanly
        let explicitISO = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the contract by 2026-07-15."
        )
        XCTAssertNotNil(explicitISO.dueAt)
        XCTAssertEqual(explicitISO.dueText, "2026-07-15")

        // Explicit Month D, YYYY in source matching due_iso -> persists due_at cleanly
        let explicitLong = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "July 15, 2026",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the contract by July 15, 2026."
        )
        XCTAssertNotNil(explicitLong.dueAt)
        XCTAssertEqual(explicitLong.dueText, "July 15, 2026")

        // End-to-end router check with `due_iso` key and omitted `due_text`
        let paths = makeIsolatedPaths(name: "DeadlineGrounding")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_763_400_000)
        let transcript = """
        ## Transcript

        **You** (00:00:05) <!-- speaker: you -->
        I'll send it tomorrow. I'll also file the SOC2 addendum by 2026-07-15.
        """
        let snap = MemorySourceSnapshot.meeting(.init(
            id: UUID(),
            displayTitle: "Deadline Check",
            startedAt: now,
            endedAt: now.addingTimeInterval(300),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: transcript,
            sourceUpdatedAt: now.addingTimeInterval(300)
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Send follow-up file", "quote": "I'll send it tomorrow.", "owner": "self", "due_iso": "2026-06-03"},
                        {"text": "File SOC2 addendum", "quote": "I'll also file the SOC2 addendum by 2026-07-15.", "owner": "self", "due_iso": "2026-07-15"}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )
        guard case .enriched = await router.extractAndCommit(req) else {
            return XCTFail("Expected enriched outcome")
        }
        let commitments = MemoryQueryService(paths: store.paths).listCommitments().commitments
        let tomorrowItem = try XCTUnwrap(commitments.first { $0.text == "Send follow-up file" })
        XCTAssertNil(tomorrowItem.dueAt)
        XCTAssertFalse(tomorrowItem.dueText?.contains("2026-06-03") == true)
        XCTAssertEqual(tomorrowItem.dueText?.lowercased(), "tomorrow")

        let explicitItem = try XCTUnwrap(commitments.first { $0.text == "File SOC2 addendum" })
        XCTAssertNotNil(explicitItem.dueAt)
        XCTAssertEqual(explicitItem.dueText, "2026-07-15")

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    /// P1 #6: Negation MUST be evaluated on the full enclosing source clause for ANY verb
    /// (covering both full quote and stripped quote, while respecting contrast boundaries).
    func testNegationEvaluatedOnFullEnclosingClauseForAnyVerbAndContrastClause() async throws {
        let paths = makeIsolatedPaths(name: "EnclosingClauseNegation")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_763_500_000)
        let transcript = """
        ## Transcript

        **You** (00:00:10) <!-- speaker: you -->
        I will not call the vendor tomorrow. We will not ping the partner, but I will email legal by 2026-09-10.
        """
        let snap = MemorySourceSnapshot.meeting(.init(
            id: UUID(),
            displayTitle: "Vendor Negation Sync",
            startedAt: now,
            endedAt: now.addingTimeInterval(300),
            detectedApp: "Zoom",
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: transcript,
            sourceUpdatedAt: now.addingTimeInterval(300)
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Call the vendor", "quote": "I will not call the vendor", "owner": "self", "negated": false},
                        {"text": "Call the vendor (stripped)", "quote": "call the vendor", "owner": "self", "negated": false},
                        {"text": "Ping the partner", "quote": "ping the partner", "owner": "self", "negated": false},
                        {"text": "Email legal", "quote": "I will email legal by 2026-09-10.", "owner": "self", "due_text": "2026-09-10", "due_at": "2026-09-10", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )
        guard case .enriched(_, _, let stats) = await router.extractAndCommit(req) else {
            return XCTFail("Expected enriched outcome")
        }
        XCTAssertEqual(stats.droppedNegatedCommitments, 3)
        XCTAssertEqual(stats.verifiedClaims, 1)

        let commitments = MemoryQueryService(paths: store.paths).listCommitments().commitments
        XCTAssertEqual(commitments.count, 1)
        XCTAssertEqual(commitments[0].text, "Email legal")

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    /// P1 #7: Existing malformed or unreadable (`0o000`) `memory_extraction_budget.json` MUST fail closed
    /// (blocking reservations with 0 provider calls and preserving the on-disk file intact without overwriting).
    func testBudgetLedgerFailsClosedOnMalformedAndUnreadableExistingFileWithoutOverwriting() async throws {
        // (a) Malformed JSON ledger
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "CorruptBudget")
            let corruptPayload = Data("{corrupt-spend-ledger-evidence".utf8)
            try store.paths.writeSecureAtomically(corruptPayload, to: store.paths.extractionBudgetURL)

            let tracker = MemoryExtractionBudgetTracker(paths: store.paths)
            do {
                _ = try await tracker.loadLedger()
                XCTFail("Expected corruptOrUnreadableLedger on malformed JSON")
            } catch let err as MemoryExtractionBudgetError {
                guard case .corruptOrUnreadableLedger = err else {
                    return XCTFail("Unexpected error: \(err)")
                }
            }

            let spyTransport = SpyMemoryHTTPTransport()
            let router = MemoryExtractionRouter(
                store: store,
                budgetTracker: tracker,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .byok,
                        memoryAIExtractionEnabled: true,
                        byokProvider: .openai,
                        byokModel: "gpt-4.1-mini",
                        byokAPIKey: "sk-test-corrupt"
                    )
                },
                transport: spyTransport
            )
            let outcome = await router.extractAndCommit(request)
            XCTAssertEqual(outcome, .skipped(reason: .budgetExceeded))
            XCTAssertEqual(spyTransport.requestCount, 0, "Corrupt budget ledger MUST fail closed with 0 provider calls")

            let preserved = try Data(contentsOf: store.paths.extractionBudgetURL)
            XCTAssertEqual(preserved, corruptPayload, "Corrupt ledger file MUST NOT be overwritten or reset to zero")
            await store.checkpointAndClose()
        }

        // (b) Unreadable (`0o000`) existing ledger file
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "UnreadableBudget")
            let priorSpendPayload = Data(#"{"inputTokensUsed":12000,"outputTokensUsed":4000,"requestsUsed":50,"retriesBySourceKey":{},"utcDay":"2026-10-15"}"#.utf8)
            try store.paths.writeSecureAtomically(priorSpendPayload, to: store.paths.extractionBudgetURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.paths.extractionBudgetURL.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.paths.extractionBudgetURL.path)
            }

            let tracker = MemoryExtractionBudgetTracker(
                paths: store.paths,
                clock: { MemoryProvenanceVerifier.parseStrictISODate("2026-10-15")! }
            )
            let reservation = await tracker.reserveChargeableRequest(
                sourceKey: request.sourceBudgetKey,
                estimatedInputTokens: 100,
                estimatedOutputTokens: 100,
                isRetry: false
            )
            XCTAssertEqual(reservation, .denied(.corruptOrUnreadableLedger))

            let spyTransport = SpyMemoryHTTPTransport()
            let router = MemoryExtractionRouter(
                store: store,
                budgetTracker: tracker,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .byok,
                        memoryAIExtractionEnabled: true,
                        byokProvider: .openai,
                        byokModel: "gpt-4.1-mini",
                        byokAPIKey: "sk-test-unreadable"
                    )
                },
                transport: spyTransport
            )
            let outcome = await router.extractAndCommit(request)
            XCTAssertEqual(outcome, .skipped(reason: .budgetExceeded))
            XCTAssertEqual(spyTransport.requestCount, 0, "Unreadable budget ledger MUST fail closed with 0 provider calls")

            // Restore read permission and confirm original spend evidence is untouched.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.paths.extractionBudgetURL.path)
            let preserved = try Data(contentsOf: store.paths.extractionBudgetURL)
            XCTAssertEqual(preserved, priorSpendPayload, "Unreadable ledger file MUST NOT be overwritten")
            await store.checkpointAndClose()
        }
    }

    /// P1 #8: Monotonic workspace epoch fencing ensures that when `clearWorkspace()` wipes
    /// `memory_extraction_budget.json` while a provider call is suspended mid-flight, the
    /// late-returning provider with usage tokens NEVER recreates `memory_extraction_budget.json`
    /// and commits 0 claims.
    func testLateReturningProviderAfterClearWorkspaceDoesNotRecreateBudgetFileOrCommitClaims() async throws {
        let (store, _, request) = try await makeSeededSingleMeetingStore(name: "EpochFenceClearWorkspace")
        let started = AsyncGate()
        let releaseProvider = AsyncGate()
        let validQuote = "I'll deliver the HIPAA encryption audit report by 2026-08-20."
        let replyJSON = makeOpenAIEnvelope(content: """
        {
          "commitments": [{
            "text": "Deliver HIPAA encryption audit report",
            "quote": "\(validQuote)",
            "owner": "self",
            "due_text": "2026-08-20",
            "due_at": "2026-08-20"
          }],
          "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
        }
        """)

        let transport = SpyMemoryHTTPTransport { req in
            await started.open()
            // Intentionally wait even if task is cancelled (simulating an uninterruptible late provider reply).
            await releaseProvider.wait()
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (replyJSON, resp)
        }
        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .localAI,
                    memoryAIExtractionEnabled: true,
                    localAIEndpointURL: "http://127.0.0.1:11434/v1",
                    localAIModel: "llama3.2"
                )
            },
            transport: transport,
            localAIProbe: { _, _ in ["llama3.2"] }
        )

        let preWipeEpoch = await router.budgetTracker.currentWorkspaceEpoch()
        let task = Task { await router.extractAndCommit(request) }
        await started.wait()

        // Confirm budget file was created by pre-call reservation.
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path))

        // Execute workspace clear wipe while provider is suspended mid-flight!
        await router.cancelAllInFlightAndWipeBudget()
        let quiesced = await store.quiesceForWorkspaceClear()
        XCTAssertTrue(quiesced)
        let wiped = await store.clearForWorkspaceWipe()
        XCTAssertTrue(wiped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path))

        let postWipeEpoch = await router.budgetTracker.currentWorkspaceEpoch()
        XCTAssertGreaterThan(postWipeEpoch, preWipeEpoch)

        // Resume late provider returning usage tokens!
        await releaseProvider.open()
        let outcome = await task.value
        guard case .fenced = outcome else {
            return XCTFail("Expected fenced outcome after clearWorkspace(), got \(outcome)")
        }

        // CRITICAL assertions: budget file MUST NOT be recreated and 0 claims committed!
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path),
            "Late usage reconciliation after clearWorkspace() MUST NOT recreate memory_extraction_budget.json"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.databaseURL.path))

        // Also directly verify stale-epoch reconciliation on the tracker itself discards silently with 0 disk writes!
        let staleReservation = MemoryExtractionBudgetReservation(
            utcDay: MemoryExtractionBudgetTracker.utcDayString(for: Date()),
            estimatedInputTokens: 100,
            estimatedOutputTokens: 100,
            workspaceEpoch: preWipeEpoch
        )
        await router.budgetTracker.reconcileActualUsage(
            reservation: staleReservation,
            expectedEpoch: preWipeEpoch,
            actualInputTokens: 900,
            actualOutputTokens: 500
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.paths.extractionBudgetURL.path))

        MemoryQueryService.evictCachedReader(for: store.paths)
        await store.checkpointAndClose()
    }

    // MARK: - 7. Round 2 P1 Regressions

    /// Round 2 P1 #1: Deferred incremental extractions (due to concurrency cap OR active audio capture)
    /// MUST queue `(sourceType, sourceID)` IDs and automatically drain when the slot releases or capture ends,
    /// transitioning BOTH concurrent sources and capture-deferred sources to `enriched`.
    @MainActor
    func testDeferredIncrementalUpdatesDrainOnSlotReleaseAndCaptureEnd() async throws {
        let isolatedRoot = tempRoot.appendingPathComponent("AppStateDeferredDrain", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
        let isolatedStoreURL = isolatedRoot.appendingPathComponent("DeferredDrain.store")
        let isolatedDataStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedDataStore.appSupportRootOverrideForTesting = isolatedRoot
        await isolatedDataStore.setup()
        let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
            try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
        }

        let settings = SettingsManager.shared
        let savedEnabled = settings.memoryAIExtractionEnabled
        let savedMode = settings.aiProcessingMode
        let savedHIPAA = settings.hipaaMode
        defer {
            settings.memoryAIExtractionEnabled = savedEnabled
            settings.aiProcessingMode = savedMode
            settings.hipaaMode = savedHIPAA
        }
        settings.memoryAIExtractionEnabled = true
        settings.aiProcessingMode = AIProcessingMode.apple.rawValue
        settings.hipaaMode = false

        let quoteA = "I'll send the alpha rollout checklist by 2026-11-01."
        let quoteB = "I'll send the beta rollout checklist by 2026-11-02."
        let quoteC = "I'll send the gamma rollout checklist by 2026-11-03."

        let alphaEnteredGate = AsyncGate()
        let releaseAlphaGate = AsyncGate()
        let calls = AtomicCounterBox()

        let mockApple = AppleIntelligenceMemoryExtractor(
            isAvailable: { true },
            generate: { _, userPrompt in
                calls.increment()
                if userPrompt.contains(quoteA) {
                    await alphaEnteredGate.open()
                    await releaseAlphaGate.wait()
                    return """
                    {"commitments":[{"text":"Send alpha rollout checklist","quote":"\(quoteA)","owner":"self","due_text":"2026-11-01","due_at":"2026-11-01"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
                    """
                } else if userPrompt.contains(quoteB) {
                    return """
                    {"commitments":[{"text":"Send beta rollout checklist","quote":"\(quoteB)","owner":"self","due_text":"2026-11-02","due_at":"2026-11-02"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
                    """
                } else {
                    return """
                    {"commitments":[{"text":"Send gamma rollout checklist","quote":"\(quoteC)","owner":"self","due_text":"2026-11-03","due_at":"2026-11-03"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
                    """
                }
            }
        )

        let archiveWriter = ArchiveWriter(appSupportRoot: isolatedRoot)
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedDataStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedRoot),
            archiveWriter: archiveWriter,
            recoveryStore: RecoveryStore(rootURL: isolatedRoot),
            memoryExtractionAppleExtractor: mockApple
        )
        _ = try await appState.memoryReconciler.reconcileNow()

        let now = Date(timeIntervalSince1970: 1_764_000_000)
        func insertMemo(text: String, offset: TimeInterval) -> UUID {
            let entry = MemoEntry(
                id: UUID(),
                text: text,
                title: "Deferred Memo",
                duration: 5,
                date: now.addingTimeInterval(offset)
            )
            isolatedDataStore.context?.insert(entry)
            isolatedDataStore.saveChanges()
            return entry.id
        }

        // 1. Concurrency deferral: fire A, wait until A holds the single slot, then fire B!
        let idA = insertMemo(text: quoteA, offset: 0)
        let idB = insertMemo(text: quoteB, offset: 10)

        appState.notifyMemorySourceUpdated(type: .memo, id: idA)
        await alphaEnteredGate.wait()

        // While A holds the single extraction slot, deliver B (must defer & enqueue!).
        appState.notifyMemorySourceUpdated(type: .memo, id: idB)
        var queuedB = false
        for _ in 0..<80 {
            if await appState.memoryPendingExtractionQueue.count() >= 1 {
                queuedB = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(queuedB, "Source B must be enqueued while source A holds the concurrency slot")
        XCTAssertEqual(calls.value, 1, "Only A should be inside provider while concurrency slot is held")

        // Release A -> A finishes and releases the slot -> B MUST drain automatically!
        await releaseAlphaGate.open()

        var bothABEnriched = false
        for _ in 0..<120 {
            let statusA = await appState.memoryStore.sourceExtractionStatus(type: .memo, id: idA.uuidString.lowercased())
            let statusB = await appState.memoryStore.sourceExtractionStatus(type: .memo, id: idB.uuidString.lowercased())
            if statusA == MemorySchemaConstants.coverageModeEnriched
                && statusB == MemorySchemaConstants.coverageModeEnriched {
                bothABEnriched = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(bothABEnriched, "BOTH source A and deferred source B must become enriched after slot release")
        XCTAssertEqual(calls.value, 2)

        // 2. Capture-active deferral: start capture, deliver C, assert 0 calls while active,
        //    then stop capture and assert C drains automatically to `enriched`!
        appState.isRecording = true
        let idC = insertMemo(text: quoteC, offset: 20)
        appState.notifyMemorySourceUpdated(type: .memo, id: idC)

        var queuedC = false
        for _ in 0..<80 {
            if await appState.memoryPendingExtractionQueue.count() >= 1 {
                queuedC = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(queuedC, "Source C arriving during active capture must be enqueued")
        XCTAssertEqual(calls.value, 2, "0 provider calls may fire while capture is active")

        // End capture -> triggers drainPendingMemoryExtractions() automatically!
        appState.isRecording = false

        var enrichedC = false
        for _ in 0..<120 {
            let statusC = await appState.memoryStore.sourceExtractionStatus(type: .memo, id: idC.uuidString.lowercased())
            if statusC == MemorySchemaConstants.coverageModeEnriched {
                enrichedC = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(enrichedC, "Capture-deferred source C must drain and become enriched once capture ends")
        XCTAssertEqual(calls.value, 3)

        let query = MemoryQueryService(paths: derivedMemoryPaths)
        let commitments = query.listCommitments(.init(limit: 20)).commitments
        XCTAssertEqual(commitments.count, 3)
        XCTAssertTrue(commitments.contains { $0.text == "Send alpha rollout checklist" })
        XCTAssertTrue(commitments.contains { $0.text == "Send beta rollout checklist" })
        XCTAssertTrue(commitments.contains { $0.text == "Send gamma rollout checklist" })

        // 3. Queue cleanup on deletion & clearAndPauseMemoryIndex()
        appState.isRecording = true
        let idD = insertMemo(text: "I'll send delta later.", offset: 30)
        let idE = insertMemo(text: "I'll send epsilon later.", offset: 40)
        appState.notifyMemorySourceUpdated(type: .memo, id: idD)
        appState.notifyMemorySourceUpdated(type: .memo, id: idE)
        for _ in 0..<80 {
            if await appState.memoryPendingExtractionQueue.count() == 2 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let countBeforeDelete = await appState.memoryPendingExtractionQueue.count()
        XCTAssertEqual(countBeforeDelete, 2)
        await appState.retractMemorySource(type: .memo, id: idD)
        let countAfterDelete = await appState.memoryPendingExtractionQueue.count()
        XCTAssertEqual(countAfterDelete, 1, "Deleting a source must remove it from pending queue")
        _ = try await appState.clearAndPauseMemoryIndex()
        let countAfterClear = await appState.memoryPendingExtractionQueue.count()
        XCTAssertEqual(countAfterClear, 0, "clearAndPauseMemoryIndex must empty pending queue")
        appState.isRecording = false

        await appState.memoryReconciler.shutdown()
    }

    /// Round 2 P1 #2: A deleted or fenced source MUST NEVER be dispatched to a provider.
    /// Pause inventory fetch, delete the source while fetch is suspended, resume indexing/extraction,
    /// and assert `indexSourceWithResult` returns `nil` AND `MemoryExtractionRouter` makes 0 provider calls!
    func testDeletedOrFencedSourceNeverDispatchesToProvider() async throws {
        let paths = makeIsolatedPaths(name: "DeletedNeverDispatches")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_100_000)
        let meetingID = UUID()
        let snapshot = MemorySourceSnapshot.meeting(.init(
            id: meetingID,
            displayTitle: "Confidential Acquisition Sync",
            startedAt: now,
            endedAt: now.addingTimeInterval(600),
            detectedApp: "Zoom",
            organizerName: "You",
            attendeeNames: ["Bob"],
            attendeeEmails: ["bob@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "## Transcript\n\n**You** (00:00:05) <!-- speaker: you -->\nI'll send the confidential term sheet by 2026-11-10.",
            sourceUpdatedAt: now.addingTimeInterval(600)
        ))

        let fetchEntered = AsyncGate()
        let releaseFetch = AsyncGate()
        let gatedInventory = GatedSingleFetchInventoryProvider(
            snapshots: [snapshot],
            onFetchEntered: { await fetchEntered.open() },
            waitBeforeReturning: { await releaseFetch.wait() }
        )

        let reconciler = MemoryReconciler(store: store, inventory: gatedInventory, clock: { now })
        // Initialize DB in `.ready` state first.
        _ = try await reconciler.reconcileNow()
        let preDeleteControl = try await store.controlState()

        let providerCalls = AtomicCounterBox()
        let spyTransport = SpyMemoryHTTPTransport { req in
            providerCalls.increment()
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), resp)
        }
        let spyApple = AppleIntelligenceMemoryExtractor(
            isAvailable: { true },
            generate: { _, _ in
                providerCalls.increment()
                return #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#
            }
        )
        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: {
                MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .byok,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: false,
                    byokProvider: .openai,
                    byokModel: "gpt-4o-mini",
                    byokAPIKey: "sk-test-key"
                )
            },
            transport: spyTransport,
            appleExtractor: spyApple
        )

        // Start incremental indexing and pause inside `fetchSnapshotChecked`.
        let indexTask = Task {
            await reconciler.indexSourceWithResult(type: .meeting, id: meetingID)
        }
        await fetchEntered.wait()

        // While inventory fetch is suspended, DELETE the source!
        try await reconciler.removeSource(type: .meeting, id: meetingID)

        // Release stale inventory fetch -> `upsertSource` MUST return `.rejected` and
        // `indexSourceWithResult` MUST return `nil` (never treating nil extractionStatus as needsEnrichment!).
        await releaseFetch.open()
        let indexedResult = await indexTask.value
        XCTAssertNil(indexedResult, "Rejected upsert after concurrent deletion MUST return nil from indexSourceWithResult")
        XCTAssertEqual(providerCalls.value, 0)
        XCTAssertEqual(spyTransport.requestCount, 0)

        // Defense-in-depth: even if a caller hands the stale snapshot directly to `MemoryExtractionRouter`,
        // `checkLiveExecutionGate` / admission MUST verify live source existence + revision_hash
        // and fence BEFORE any provider call!
        let staleRequest = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: snapshot, workspaceGeneration: preDeleteControl.workspaceGeneration)
        )
        let deletedOutcome = await router.extractAndCommit(staleRequest)
        XCTAssertEqual(deletedOutcome, .fenced(reason: .sourceMissing))
        XCTAssertEqual(providerCalls.value, 0, "Deleted source MUST trigger 0 outbound provider calls")
        XCTAssertEqual(spyTransport.requestCount, 0)

        // Also verify a refined (revision_hash mismatch) source is fenced BEFORE dispatch with 0 provider calls!
        let refinedID = UUID()
        let rev1 = MemorySourceSnapshot.memo(.init(
            id: refinedID,
            title: "Draft Memo",
            text: "I'll send the old draft by 2026-11-11.",
            distilledText: nil,
            date: now
        ))
        let rev2 = MemorySourceSnapshot.memo(.init(
            id: refinedID,
            title: "Refined Memo",
            text: "I'll send the revised final memo by 2026-11-12.",
            distilledText: nil,
            date: now.addingTimeInterval(5)
        ))
        let upsert1 = try await store.upsertSource(rev1.buildIndexedPayload())
        XCTAssertEqual(upsert1, .insertedOrUpdated)
        let rev1Req = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: rev1, workspaceGeneration: preDeleteControl.workspaceGeneration)
        )
        let upsert2 = try await store.upsertSource(rev2.buildIndexedPayload())
        XCTAssertEqual(upsert2, .insertedOrUpdated)

        let staleRevOutcome = await router.extractAndCommit(rev1Req)
        XCTAssertEqual(staleRevOutcome, .fenced(reason: .revisionMismatch))
        XCTAssertEqual(providerCalls.value, 0, "Stale revision_hash MUST trigger 0 outbound provider calls")
        XCTAssertEqual(spyTransport.requestCount, 0)

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 2 P1 #3: The default Local AI probe MUST reauthorize EVERY probe URL immediately before
    /// sending — if HIPAA flips on OR the endpoint changes during `/models`, `/api/tags` MUST NEVER be sent!
    func testDefaultLocalAIProbeReauthorizesBeforeOllamaTagsFallback() async throws {
        // Case A: Non-loopback Local AI endpoint authorized initially; HIPAA flips ON during `/models` response!
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "LocalAIProbeHIPAAFlip")
            defer {
                MemoryQueryService.evictCachedReader(for: store.paths)
                Task { await store.checkpointAndClose() }
            }

            let policyBox = MutablePolicyBox(MemoryExtractionPolicySnapshot(
                aiProcessingMode: .localAI,
                memoryAIExtractionEnabled: true,
                hipaaMode: false,
                localAIPreset: .ollama,
                localAIEndpointURL: "https://lan-llm.example.com/v1",
                localAIModel: "llama3.2",
                localAIAPIKey: "secret-lan-bearer",
                localAIExplicitlyAuthorized: true
            ))

            let spyTransport = SpyMemoryHTTPTransport { req in
                // Flip HIPAA ON while `/models` is responding with 404 (which would otherwise trigger `/api/tags`)!
                policyBox.set(MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .localAI,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true,
                    localAIPreset: .ollama,
                    localAIEndpointURL: "https://lan-llm.example.com/v1",
                    localAIModel: "llama3.2",
                    localAIAPIKey: "secret-lan-bearer",
                    localAIExplicitlyAuthorized: true
                ))
                let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(), resp)
            }

            // Use `localAIProbe: nil` so the REAL `defaultLocalAIProbe` runs!
            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { policyBox.get() },
                transport: spyTransport,
                localAIProbe: nil
            )

            let outcome = await router.extractAndCommit(request)
            XCTAssertEqual(outcome, .skipped(reason: .noEligibleEngine))
            XCTAssertEqual(
                spyTransport.requestCount,
                1,
                "When HIPAA turns ON during /models, fallback /api/tags MUST NEVER be sent!"
            )
            XCTAssertEqual(spyTransport.recordedURLs.first?.path, "/v1/models")
            XCTAssertFalse(
                spyTransport.recordedURLs.contains(where: { $0.path.contains("/api/tags") }),
                "/api/tags MUST NOT reach transport after mid-probe HIPAA flip"
            )
        }

        // Case B: Endpoint origin changes during `/models` response -> `/api/tags` on old host MUST NEVER be sent!
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "LocalAIProbeEndpointFlip")
            defer {
                MemoryQueryService.evictCachedReader(for: store.paths)
                Task { await store.checkpointAndClose() }
            }

            let policyBox = MutablePolicyBox(MemoryExtractionPolicySnapshot(
                aiProcessingMode: .localAI,
                memoryAIExtractionEnabled: true,
                hipaaMode: true,
                localAIPreset: .ollama,
                localAIEndpointURL: "http://127.0.0.1:11434/v1",
                localAIModel: "llama3.2",
                localAIAPIKey: "old-host-bearer",
                localAIExplicitlyAuthorized: true
            ))

            let spyTransport = SpyMemoryHTTPTransport { req in
                // Change endpoint origin during `/models` 404 response!
                policyBox.set(MemoryExtractionPolicySnapshot(
                    aiProcessingMode: .localAI,
                    memoryAIExtractionEnabled: true,
                    hipaaMode: true,
                    localAIPreset: .lmStudio,
                    localAIEndpointURL: "http://127.0.0.1:1234/v1",
                    localAIModel: "qwen2.5",
                    localAIAPIKey: "new-host-bearer",
                    localAIExplicitlyAuthorized: true
                ))
                let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(), resp)
            }

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { policyBox.get() },
                transport: spyTransport,
                localAIProbe: nil
            )

            let outcome = await router.extractAndCommit(request)
            XCTAssertEqual(outcome, .skipped(reason: .noEligibleEngine))
            XCTAssertEqual(
                spyTransport.requestCount,
                1,
                "When endpoint origin changes during /models, fallback /api/tags on old host MUST NEVER be sent!"
            )
            XCTAssertEqual(spyTransport.recordedURLs.first?.path, "/v1/models")
        }
    }

    /// Round 2 P1 #4: Quote position MUST be evaluated relative to negative/preventive subordinate
    /// clauses BEFORE stripping anything: quotes overlapping/inside the negative subordinate clause
    /// are rejected, while positive parent commitments strictly before it survive.
    func testQuotePositionRelativeToPreventiveSubordinateClauses() async throws {
        let sentence = "I'll add a check so we don't call the vendor."

        // Direct unit tests:
        // 1. Positive parent quote strictly before subordinate clause -> SURVIVES
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Add a check",
                quote: "I'll add a check",
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Positive parent commitment strictly before preventive subordinate clause must survive"
        )
        // 2. Stripped subordinate quote inside "so we don't call the vendor" -> REJECTED!
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: "call the vendor",
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Stripped quote inside negative subordinate clause MUST be rejected as negated"
        )
        // 3. Explicit negative subordinate quote -> REJECTED!
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: "don't call the vendor",
                enclosingClause: sentence,
                explicitNegated: false
            )
        )
        // 4. Negated parent clause before subordinate -> REJECTED!
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Add a check",
                quote: "add a check",
                enclosingClause: "Don't add a check so we don't call the vendor.",
                explicitNegated: false
            )
        )
        // 5. Additional preventive subordinate connectors: "in order not to", "to avoid", "lest"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: "call the vendor",
                enclosingClause: "I'll add a guard in order not to call the vendor.",
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: "calling the vendor",
                enclosingClause: "I'll add a guard to avoid calling the vendor.",
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: "call the vendor",
                enclosingClause: "I'll add a guard lest we call the vendor.",
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Add a guard",
                quote: "I'll add a guard",
                enclosingClause: "I'll add a guard to avoid calling the vendor.",
                explicitNegated: false
            )
        )

        // End-to-end router verification with exact byte spans:
        let paths = makeIsolatedPaths(name: "SubordinateQuotePos")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_200_000)
        let snap = MemorySourceSnapshot.meeting(.init(
            id: UUID(),
            displayTitle: "Vendor Guard Sync",
            startedAt: now,
            endedAt: now.addingTimeInterval(300),
            detectedApp: "Zoom",
            organizerName: "You",
            attendeeNames: [],
            attendeeEmails: [],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: "## Transcript\n\n**You** (00:00:05) <!-- speaker: you -->\n\(sentence)",
            sourceUpdatedAt: now.addingTimeInterval(300)
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Add a check", "quote": "I'll add a check", "owner": "self", "negated": false},
                        {"text": "Call the vendor", "quote": "call the vendor", "owner": "self", "negated": false},
                        {"text": "Don't call the vendor", "quote": "don't call the vendor", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 2)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Add a check")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 2 P1 #5: Unrelated artifact/document calendar dates (e.g. "the 2026-07-15 invoice tomorrow")
    /// MUST NOT replace a relative deadline (`dueAt == nil`, `dueText == "tomorrow"`), while explicit
    /// deadline dates ("by 2026-07-15", "due 2026-07-15") continue populating `dueAt`.
    func testUnrelatedArtifactCalendarDateDoesNotReplaceRelativeDeadline() async throws {
        // 1. Unrelated invoice date + relative deadline "tomorrow" with omitted due_text & model due_iso
        let artifactDate = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the 2026-07-15 invoice tomorrow."
        )
        XCTAssertNil(artifactDate.dueAt, "Artifact invoice date MUST NOT be persisted as dueAt")
        XCTAssertEqual(artifactDate.dueText?.lowercased(), "tomorrow")

        // 2. Even if the model echoed the invoice date into due_text, do not promote it over "tomorrow"
        let artifactEcho = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "2026-07-15",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the 2026-07-15 invoice tomorrow."
        )
        XCTAssertNil(artifactEcho.dueAt)
        XCTAssertEqual(artifactEcho.dueText?.lowercased(), "tomorrow")

        // 3. Explicit deadline cues ("by 2026-07-15", "due 2026-07-15") DO populate dueAt!
        let explicitBy = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice by 2026-07-15."
        )
        XCTAssertNotNil(explicitBy.dueAt)
        XCTAssertEqual(explicitBy.dueText, "2026-07-15")

        let explicitDue = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice due 2026-07-15."
        )
        XCTAssertNotNil(explicitDue.dueAt)
        XCTAssertEqual(explicitDue.dueText, "2026-07-15")

        // End-to-end router verification
        let paths = makeIsolatedPaths(name: "InvoiceDateRelativeDeadline")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_300_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Invoice Follow-up",
            text: "I'll send the 2026-07-15 invoice tomorrow. I'll send the Q3 report by 2026-07-22.",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Send the 2026-07-15 invoice", "quote": "I'll send the 2026-07-15 invoice tomorrow.", "owner": "self", "due_iso": "2026-07-15"},
                        {"text": "Send the Q3 report", "quote": "I'll send the Q3 report by 2026-07-22.", "owner": "self", "due_iso": "2026-07-22"}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        let invoiceItem = try XCTUnwrap(items.first { $0.text == "Send the 2026-07-15 invoice" })
        XCTAssertNil(invoiceItem.dueAt, "Invoice date MUST NOT persist as due_at when deadline is 'tomorrow'")
        XCTAssertEqual(invoiceItem.dueText?.lowercased(), "tomorrow")

        let reportItem = try XCTUnwrap(items.first { $0.text == "Send the Q3 report" })
        XCTAssertNotNil(reportItem.dueAt, "Explicit 'by 2026-07-22' deadline MUST persist due_at")
        XCTAssertEqual(reportItem.dueText, "2026-07-22")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 2 P1 #6: Budget ledger `utcDay` MUST require strict canonical 10-byte `yyyy-MM-dd`
    /// with ZERO leading/trailing whitespace. A leading-space current-day key `" \(todayKey)"`
    /// with exhausted counters MUST fail closed (`corruptOrUnreadableLedger`), make 0 provider calls,
    /// and NEVER overwrite the ledger file on disk!
    func testBudgetLedgerRejectsWhitespacePaddedDayKeyFailClosed() async throws {
        let (store, _, request) = try await makeSeededSingleMeetingStore(name: "BudgetWhitespaceDayKey")
        defer {
            MemoryQueryService.evictCachedReader(for: store.paths)
            Task { await store.checkpointAndClose() }
        }

        let fixedDate = try XCTUnwrap(MemoryProvenanceVerifier.parseStrictISODate("2026-12-02"))
        let todayKey = MemoryExtractionBudgetTracker.utcDayString(for: fixedDate)
        XCTAssertEqual(todayKey, "2026-12-02")

        // Leading-space day key with exhausted request counters:
        // Without strict canonical validation, " 2026-12-02" < "2026-12-02" would wrongly reset spend to 0!
        let paddedLedgerJSON = Data("""
        {"utcDay":" \(todayKey)","requestsUsed":100,"inputTokensUsed":300000,"outputTokensUsed":60000,"retriesBySourceKey":{}}
        """.utf8)
        try FileManager.default.createDirectory(at: store.paths.workspaceDirectory, withIntermediateDirectories: true)
        try paddedLedgerJSON.write(to: store.paths.extractionBudgetURL, options: .atomic)

        let tracker = MemoryExtractionBudgetTracker(
            paths: store.paths,
            limits: .default,
            clock: { fixedDate }
        )

        do {
            _ = try await tracker.loadLedger()
            XCTFail("Whitespace-padded utcDay MUST throw corruptOrUnreadableLedger")
        } catch let err as MemoryExtractionBudgetError {
            if case .corruptOrUnreadableLedger = err {
                // Expected fail-closed behavior!
            } else {
                XCTFail("Unexpected budget error: \(err)")
            }
        }

        let res = await tracker.reserveChargeableRequest(
            sourceKey: request.sourceBudgetKey,
            estimatedInputTokens: 100,
            estimatedOutputTokens: 100,
            isRetry: false
        )
        XCTAssertEqual(res, .denied(.corruptOrUnreadableLedger))

        let providerCalls = AtomicCounterBox()
        let router = MemoryExtractionRouter(
            store: store,
            budgetTracker: tracker,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    providerCalls.increment()
                    return #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#
                }
            ),
            clock: { fixedDate }
        )

        let outcome = await router.extractAndCommit(request)
        XCTAssertEqual(outcome, .skipped(reason: .budgetExceeded))
        XCTAssertEqual(providerCalls.value, 0, "Corrupt whitespace-padded budget ledger MUST allow 0 provider calls")

        // Verify the ledger file on disk was NOT overwritten or reset!
        let diskBytes = try Data(contentsOf: store.paths.extractionBudgetURL)
        XCTAssertEqual(diskBytes, paddedLedgerJSON, "Fail-closed ledger rejection MUST NOT overwrite budget file on disk")
    }

    // MARK: - 7. Round 3 P1 Race, Deferral, Idle-Drain & Provenance Regressions

    /// Round 3 P1 #1: Re-verify live source existence & exact revision_hash AFTER budget reservation
    /// succeeds and strictly BEFORE provider dispatch. If a source is deleted or refined while
    /// `reserveChargeableRequest` is persisting the budget ledger, immediately refund the reservation
    /// and abort with 0 outbound provider calls!
    func testSourceDeletedOrRefinedDuringBudgetReservationAbortsWithZeroProviderCallsAndRefundsBudget() async throws {
        // Case A: Source deleted while budget reservation is persisting.
        do {
            let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "DeleteDuringBudgetReserve")
            defer {
                MemoryQueryService.evictCachedReader(for: store.paths)
                Task { await store.checkpointAndClose() }
            }

            let tracker = MemoryExtractionBudgetTracker(paths: store.paths, limits: .default)
            await tracker.setDebugHookBeforeReserveReturn {
                // Delete the source right as budget reservation completes persistence!
                try? await store.deleteSource(type: snapshot.sourceType, id: snapshot.sourceID)
            }

            let spyTransport = SpyMemoryHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (self.makeOpenAIEnvelope(content: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#), resp)
            }

            let router = MemoryExtractionRouter(
                store: store,
                budgetTracker: tracker,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .localAI,
                        memoryAIExtractionEnabled: true,
                        hipaaMode: true,
                        localAIPreset: .ollama,
                        localAIEndpointURL: "http://127.0.0.1:11434/v1",
                        localAIModel: "llama3.2",
                        localAIExplicitlyAuthorized: true
                    )
                },
                transport: spyTransport,
                localAIProbe: { _, _ in ["llama3.2"] }
            )

            let outcome = await router.extractAndCommit(request)
            XCTAssertEqual(outcome, .fenced(reason: .sourceMissing))
            XCTAssertEqual(
                spyTransport.requestCount,
                0,
                "Source deleted during budget reservation MUST produce 0 outbound provider calls"
            )
            let ledger = try await tracker.snapshot()
            XCTAssertEqual(ledger.requestsUsed, 0, "Aborted post-reservation dispatch MUST refund request count")
            XCTAssertEqual(ledger.inputTokensUsed, 0, "Aborted post-reservation dispatch MUST refund input tokens")
            XCTAssertEqual(ledger.outputTokensUsed, 0, "Aborted post-reservation dispatch MUST refund output tokens")
        }

        // Case B: Source refined (revision_hash changes) while budget reservation is persisting.
        do {
            let (store, snapshot, request) = try await makeSeededSingleMeetingStore(name: "RefineDuringBudgetReserve")
            defer {
                MemoryQueryService.evictCachedReader(for: store.paths)
                Task { await store.checkpointAndClose() }
            }

            guard case .meeting(let originalMeeting) = snapshot else {
                return XCTFail("Expected meeting snapshot")
            }
            let refinedSnapshot = MemorySourceSnapshot.meeting(.init(
                id: originalMeeting.id,
                displayTitle: originalMeeting.displayTitle,
                startedAt: originalMeeting.startedAt,
                endedAt: originalMeeting.endedAt,
                detectedApp: originalMeeting.detectedApp,
                organizerName: originalMeeting.organizerName,
                attendeeNames: originalMeeting.attendeeNames,
                attendeeEmails: originalMeeting.attendeeEmails,
                speakerAliases: originalMeeting.speakerAliases,
                userNotes: originalMeeting.userNotes,
                postMeetingNotes: originalMeeting.postMeetingNotes,
                actionItems: originalMeeting.actionItems,
                activeTranscriptKind: "refined",
                activeTranscriptContent: "## Transcript\n\n**You** (00:00:10) <!-- speaker: you -->\nRevised transcript after refinement.",
                sourceUpdatedAt: originalMeeting.sourceUpdatedAt.addingTimeInterval(60)
            ))

            let tracker = MemoryExtractionBudgetTracker(paths: store.paths, limits: .default)
            await tracker.setDebugHookBeforeReserveReturn {
                _ = try? await store.upsertSource(refinedSnapshot.buildIndexedPayload())
            }

            let providerCalls = AtomicCounterBox()
            let router = MemoryExtractionRouter(
                store: store,
                budgetTracker: tracker,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true)
                },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in
                        providerCalls.increment()
                        return #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#
                    }
                )
            )

            let outcome = await router.extractAndCommit(request)
            XCTAssertEqual(outcome, .fenced(reason: .revisionMismatch))
            XCTAssertEqual(
                providerCalls.value,
                0,
                "Source refined during budget reservation MUST produce 0 outbound provider calls"
            )
            let ledger = try await tracker.snapshot()
            XCTAssertEqual(ledger.requestsUsed, 0)
            XCTAssertEqual(ledger.inputTokensUsed, 0)
            XCTAssertEqual(ledger.outputTokensUsed, 0)
        }
    }

    /// Round 3 P1 #2: When capture becomes active mid-flight while the Local AI `/models` probe is
    /// suspended in explicit `.localAI` mode, `extractAndCommit` MUST return `.deferred(.captureActive)`
    /// (NEVER `.skipped(.noEligibleEngine)`), `AppState` MUST enqueue the update, and ending capture
    /// MUST drain and enrich the source!
    @MainActor
    func testCaptureActiveDuringLocalAIModelsProbePropagatesDeferredAndDrainsInAppState() async throws {
        // Part 1: Direct router assertion in explicit `.localAI` mode using real `defaultLocalAIProbe`
        do {
            let (store, _, request) = try await makeSeededSingleMeetingStore(name: "CaptureMidProbeRouter")
            defer {
                MemoryQueryService.evictCachedReader(for: store.paths)
                Task { await store.checkpointAndClose() }
            }

            let captureActive = AtomicBoolState(false)
            let probeEnteredGate = AsyncGate()
            let releaseProbeGate = AsyncGate()

            let spyTransport = SpyMemoryHTTPTransport { req in
                if req.url?.path.hasSuffix("/models") == true {
                    await probeEnteredGate.open()
                    await releaseProbeGate.wait()
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (Data(#"{"data":[{"id":"llama3.2"}]}"#.utf8), resp)
                }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (self.makeOpenAIEnvelope(content: #"{"commitments":[],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}"#), resp)
            }

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: {
                    MemoryExtractionPolicySnapshot(
                        aiProcessingMode: .localAI,
                        memoryAIExtractionEnabled: true,
                        hipaaMode: true,
                        localAIPreset: .ollama,
                        localAIEndpointURL: "http://127.0.0.1:11434/v1",
                        localAIModel: "llama3.2",
                        localAIExplicitlyAuthorized: true
                    )
                },
                isCaptureActive: { captureActive.get() },
                transport: spyTransport,
                localAIProbe: nil
            )

            let extractTask = Task {
                await router.extractAndCommit(request)
            }
            await probeEnteredGate.wait()
            // Flip capture active while `/models` probe is in flight!
            captureActive.set(true)
            await releaseProbeGate.open()

            let outcome = await extractTask.value
            XCTAssertEqual(
                outcome,
                .deferred(reason: .captureActive),
                "Capture becoming active during /models probe MUST return .deferred(.captureActive), NOT .skipped(.noEligibleEngine)"
            )
            XCTAssertFalse(
                spyTransport.recordedURLs.contains(where: { $0.path.contains("chat/completions") }),
                "No chat/completions request may be dispatched after capture activates mid-probe"
            )
        }

        // Part 2: End-to-end AppState integration — enqueue on mid-probe capture activation, then drain on capture end!
        do {
            let isolatedRoot = tempRoot.appendingPathComponent("AppStateLocalAIMidProbe", isDirectory: true)
            try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
            let isolatedStoreURL = isolatedRoot.appendingPathComponent("LocalAIMidProbe.store")
            let isolatedDataStore = DataStore(storeURLOverride: isolatedStoreURL)
            isolatedDataStore.appSupportRootOverrideForTesting = isolatedRoot
            await isolatedDataStore.setup()
            let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
            defer {
                MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
                try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
            }

            let settings = SettingsManager.shared
            let savedEnabled = settings.memoryAIExtractionEnabled
            let savedMode = settings.aiProcessingMode
            let savedHIPAA = settings.hipaaMode
            let savedLocalEnabled = settings.localAIRefinementEnabled
            let savedLocalEndpoint = settings.localAIEndpointURL
            let savedLocalModel = settings.localAIModelName
            defer {
                settings.memoryAIExtractionEnabled = savedEnabled
                settings.aiProcessingMode = savedMode
                settings.hipaaMode = savedHIPAA
                settings.localAIRefinementEnabled = savedLocalEnabled
                settings.localAIEndpointURL = savedLocalEndpoint
                settings.localAIModelName = savedLocalModel
            }
            settings.memoryAIExtractionEnabled = true
            settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
            settings.hipaaMode = true
            settings.localAIRefinementEnabled = true
            settings.localAIEndpointURL = "http://127.0.0.1:11434/v1"
            settings.localAIModelName = "llama3.2"

            let quote = "I'll publish the local model latency report by 2026-11-12."
            let probeCount = AtomicCounterBox()
            let completionCount = AtomicCounterBox()
            let firstProbeEntered = AsyncGate()
            let releaseFirstProbe = AsyncGate()

            let spyTransport = SpyMemoryHTTPTransport { req in
                if req.url?.path.hasSuffix("/models") == true {
                    let n = probeCount.incrementAndGet()
                    if n == 1 {
                        await firstProbeEntered.open()
                        await releaseFirstProbe.wait()
                    }
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return (Data(#"{"data":[{"id":"llama3.2"}]}"#.utf8), resp)
                }
                completionCount.increment()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                let payload = """
                {"commitments":[{"text":"Publish local model latency report","quote":"\(quote)","owner":"self","due_text":"2026-11-12","due_at":"2026-11-12"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
                """
                return (self.makeOpenAIEnvelope(content: payload), resp)
            }

            let appState = AppState(
                audioInputDeviceManager: AudioInputDeviceManager(
                    deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
                ),
                dataStore: isolatedDataStore,
                activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedRoot),
                archiveWriter: ArchiveWriter(appSupportRoot: isolatedRoot),
                recoveryStore: RecoveryStore(rootURL: isolatedRoot),
                memoryExtractionTransport: spyTransport
            )
            // Let AppState.init's detached capture-provider attachment finish before notifying!
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            _ = try await appState.memoryReconciler.reconcileNow()

            let entry = MemoEntry(
                id: UUID(),
                text: quote,
                title: "Local AI Mid-Probe Memo",
                duration: 5,
                date: Date(timeIntervalSince1970: 1_764_500_000)
            )
            isolatedDataStore.context?.insert(entry)
            isolatedDataStore.saveChanges()

            appState.notifyMemorySourceUpdated(type: .memo, id: entry.id)
            await firstProbeEntered.wait()

            // Start capture while `/models` probe is in flight!
            appState.isRecording = true
            await releaseFirstProbe.open()

            // Source MUST be enqueued in `memoryPendingExtractionQueue` with 0 completion calls!
            var enqueued = false
            for _ in 0..<100 {
                if await appState.memoryPendingExtractionQueue.count() >= 1 {
                    enqueued = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(enqueued, "AppState MUST enqueue the deferred update when capture activates mid-/models probe")
            XCTAssertEqual(completionCount.value, 0, "0 completion calls may fire while capture is active")

            // End capture -> MUST automatically drain and enrich the queued source!
            appState.isRecording = false

            var enriched = false
            for _ in 0..<120 {
                let status = await appState.memoryStore.sourceExtractionStatus(
                    type: .memo,
                    id: entry.id.uuidString.lowercased()
                )
                if status == MemorySchemaConstants.coverageModeEnriched {
                    enriched = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(enriched, "Ending capture MUST drain and enrich the source deferred during /models probe")
            XCTAssertEqual(completionCount.value, 1)

            await appState.memoryReconciler.shutdown()
        }
    }

    /// Round 3 P1 #3: Pending memory extractions queued while `meetingRecorderManager.isStartingSession == true`
    /// or while a meeting is active MUST drain automatically when meeting startup fails OR a meeting is discarded!
    @MainActor
    func testMeetingStartupFailureAndDiscardDrainPendingMemoryExtractions() async throws {
        let isolatedRoot = tempRoot.appendingPathComponent("MeetingStartupFailDiscardDrain", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedRoot, withIntermediateDirectories: true)
        let isolatedStoreURL = isolatedRoot.appendingPathComponent("MeetingIdleDrain.store")
        let isolatedDataStore = DataStore(storeURLOverride: isolatedStoreURL)
        isolatedDataStore.appSupportRootOverrideForTesting = isolatedRoot
        await isolatedDataStore.setup()
        let derivedMemoryPaths = MemoryStoragePaths.resolve(forStoreURL: isolatedStoreURL)
        defer {
            MemoryQueryService.evictCachedReader(for: derivedMemoryPaths)
            try? FileManager.default.removeItem(at: derivedMemoryPaths.workspaceDirectory)
        }

        let settings = SettingsManager.shared
        let savedEnabled = settings.memoryAIExtractionEnabled
        let savedMode = settings.aiProcessingMode
        let savedHIPAA = settings.hipaaMode
        defer {
            settings.memoryAIExtractionEnabled = savedEnabled
            settings.aiProcessingMode = savedMode
            settings.hipaaMode = savedHIPAA
        }
        settings.memoryAIExtractionEnabled = true
        settings.aiProcessingMode = AIProcessingMode.apple.rawValue
        settings.hipaaMode = false

        let quoteStartFail = "I'll review the quarterly roadmap by 2026-11-18."
        let quoteDiscard = "I'll share the vendor evaluation matrix by 2026-11-19."
        let providerCalls = AtomicCounterBox()

        let mockApple = AppleIntelligenceMemoryExtractor(
            isAvailable: { true },
            generate: { _, prompt in
                providerCalls.increment()
                if prompt.contains(quoteStartFail) {
                    return """
                    {"commitments":[{"text":"Review quarterly roadmap","quote":"\(quoteStartFail)","owner":"self","due_text":"2026-11-18","due_at":"2026-11-18"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
                    """
                }
                return """
                {"commitments":[{"text":"Share vendor evaluation matrix","quote":"\(quoteDiscard)","owner":"self","due_text":"2026-11-19","due_at":"2026-11-19"}],"decisions":[],"facts":[],"open_questions":[],"topics":[],"people_mentions":[]}
                """
            }
        )

        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: isolatedDataStore,
            activityStreamWriter: ActivityStreamWriter(supportRoot: isolatedRoot),
            archiveWriter: ArchiveWriter(appSupportRoot: isolatedRoot),
            recoveryStore: RecoveryStore(rootURL: isolatedRoot),
            memoryExtractionAppleExtractor: mockApple
        )
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        _ = try await appState.memoryReconciler.reconcileNow()

        let now = Date(timeIntervalSince1970: 1_764_600_000)
        func insertMemo(text: String, offset: TimeInterval) -> UUID {
            let entry = MemoEntry(
                id: UUID(),
                text: text,
                title: "Meeting Idle Drain Memo",
                duration: 5,
                date: now.addingTimeInterval(offset)
            )
            isolatedDataStore.context?.insert(entry)
            isolatedDataStore.saveChanges()
            return entry.id
        }

        // Case A: Queue update while `meetingRecorderManager.isStartingSession == true`, then let startup fail!
        let startupEnteredGate = AsyncGate()
        let releaseStartupGate = AsyncGate()
        let allowStartContinue = AtomicBoolState(true)
        manager.debugOnStartSessionEntered = {
            await startupEnteredGate.open()
            await releaseStartupGate.wait()
        }

        let startTask = Task { @MainActor in
            await manager.startSession(shouldContinue: { allowStartContinue.get() })
        }
        await startupEnteredGate.wait()
        XCTAssertTrue(manager.isStartingSession, "MeetingRecorderManager must be in isStartingSession state")

        let idA = insertMemo(text: quoteStartFail, offset: 0)
        appState.notifyMemorySourceUpdated(type: .memo, id: idA)

        var queuedA = false
        for _ in 0..<80 {
            if await appState.memoryPendingExtractionQueue.count() >= 1 {
                queuedA = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(queuedA, "Update arriving while meeting is starting MUST be queued")
        XCTAssertEqual(providerCalls.value, 0, "0 provider calls may fire while meeting is starting")

        // Fail meeting startup -> returns to idle -> MUST trigger drainPendingMemoryExtractions()!
        allowStartContinue.set(false)
        await releaseStartupGate.open()
        await startTask.value
        manager.debugOnStartSessionEntered = nil
        XCTAssertFalse(manager.isStartingSession)
        XCTAssertFalse(manager.isRecording)

        var enrichedA = false
        for _ in 0..<120 {
            let statusA = await appState.memoryStore.sourceExtractionStatus(
                type: .memo,
                id: idA.uuidString.lowercased()
            )
            if statusA == MemorySchemaConstants.coverageModeEnriched {
                enrichedA = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(enrichedA, "Queued source MUST drain and become enriched when meeting startup fails back to idle")
        XCTAssertEqual(providerCalls.value, 1)

        // Case B: Queue update while meeting is recording, then discard the meeting!
        manager.debugBeginSyntheticRecordingForTesting()
        XCTAssertTrue(manager.isRecording)

        let idB = insertMemo(text: quoteDiscard, offset: 10)
        appState.notifyMemorySourceUpdated(type: .memo, id: idB)

        var queuedB = false
        for _ in 0..<80 {
            if await appState.memoryPendingExtractionQueue.count() >= 1 {
                queuedB = true
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(queuedB, "Update arriving while meeting is recording MUST be queued")
        XCTAssertEqual(providerCalls.value, 1, "0 new provider calls may fire while meeting is recording")

        await manager.discardSession()
        XCTAssertFalse(manager.isRecording)
        XCTAssertFalse(manager.isDiscarding)

        var enrichedB = false
        for _ in 0..<120 {
            let statusB = await appState.memoryStore.sourceExtractionStatus(
                type: .memo,
                id: idB.uuidString.lowercased()
            )
            if statusB == MemorySchemaConstants.coverageModeEnriched {
                enrichedB = true
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(enrichedB, "Queued source MUST drain and become enriched when meeting is discarded back to idle")
        XCTAssertEqual(providerCalls.value, 2)

        await appState.memoryReconciler.shutdown()
    }

    /// Round 3 P1 #4: When a quote spans BOTH a positive parent clause AND a negative/preventive
    /// subordinate clause sharing an object noun (`"I'll email the vendor so we don't call the vendor"`),
    /// positive parent claims (`"Email the vendor"`) MUST survive while claims lifting action tokens
    /// exclusive to the negative subordinate clause (`"Call the vendor"`) MUST be rejected!
    func testWholeSentencePreventiveSubordinateClauseRejectsSharedObjectNegatedAction() async throws {
        let sentence = "I'll email the vendor so we don't call the vendor"

        // Positive parent claim with whole-sentence quote -> SURVIVES
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the vendor",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Email the vendor' grounded in positive parent clause MUST survive"
        )
        // Negated subordinate action sharing "vendor" with whole-sentence quote -> REJECTED!
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Call the vendor' lifting 'call' from negative subordinate clause MUST be rejected"
        )
        // Combined claim smuggling the negated subordinate verb -> REJECTED!
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email and call the vendor",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            )
        )
        // Gerund/other preventive connectors (`to avoid`, `lest`, `in order not to`) with whole sentence
        let avoidSentence = "I'll email the vendor to avoid calling the vendor."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the vendor",
                quote: avoidSentence,
                enclosingClause: avoidSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: avoidSentence,
                enclosingClause: avoidSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email and call the vendor",
                quote: avoidSentence,
                enclosingClause: avoidSentence,
                explicitNegated: false
            ),
            "Stem-variant matching MUST match 'calling' against 'call' and reject combined claim"
        )
        // Additional stem-variant inflection pairs: shipping/ship and closing/close
        let shipAvoidSentence = "I'll email the order to avoid shipping the order."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the order",
                quote: shipAvoidSentence,
                enclosingClause: shipAvoidSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email and ship the order",
                quote: shipAvoidSentence,
                enclosingClause: shipAvoidSentence,
                explicitNegated: false
            ),
            "Stem-variant matching MUST match 'shipping' against 'ship' and reject combined claim"
        )
        let closeAvoidSentence = "I'll email the customer to avoid closing the ticket."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the customer",
                quote: closeAvoidSentence,
                enclosingClause: closeAvoidSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email and close the ticket",
                quote: closeAvoidSentence,
                enclosingClause: closeAvoidSentence,
                explicitNegated: false
            ),
            "Stem-variant matching MUST match 'closing' against 'close' and reject combined claim"
        )
        let lestSentence = "I'll email the vendor lest we call the vendor."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the vendor",
                quote: lestSentence,
                enclosingClause: lestSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: lestSentence,
                enclosingClause: lestSentence,
                explicitNegated: false
            )
        )

        // End-to-end router check
        let paths = makeIsolatedPaths(name: "SharedObjectSubordinate")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_700_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Vendor Comms",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email the vendor", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Call the vendor", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Email the vendor")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 4 P1 #1: End-to-end combined-claim regression for gerund preventive subordinate
    /// `"I'll email the vendor to avoid calling the vendor"` emitting both
    /// `"Email and call the vendor"` and `"Email the vendor"`: ONLY `"Email the vendor"` is stored.
    func testAvoidCallingCombinedClaimEndToEndStoresOnlyPositiveParent() async throws {
        let sentence = "I'll email the vendor to avoid calling the vendor"
        let paths = makeIsolatedPaths(name: "AvoidCallingCombinedClaim")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_705_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Vendor Comms Avoid Calling",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email and call the vendor", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Email the vendor", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Email the vendor")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 5 P1: A noun-modifying past participle in the parent clause (e.g. `"the closed accounts"`,
    /// `"a called function"`, `"our shipped build"`) MUST NEVER authorize the action explicitly ruled
    /// out in the negative subordinate clause (`"so we don't close the wrong account"`).
    /// Paired regression: drops `"Close the account"` and retains ONLY `"Review the closed accounts"`.
    func testPastParticipleNounModifierCannotAuthorizeNegatedAction() async throws {
        let sentence = "I'll review the closed accounts so we don't close the wrong account"

        // Unit assertions: exact paired case
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Close the account' MUST be rejected: 'closed' in 'the closed accounts' is a determiner-preceded participle, not a positive commitment to close"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the closed accounts",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Review the closed accounts' MUST be retained: 'review' is positively committed after 'I'll'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review and close the account",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Combined claim smuggling negated 'close' MUST be rejected"
        )
        // Truncated parent-only quote still blocks negated action without positive commitment
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: "I'll review the closed accounts",
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Truncated parent quote MUST still block negated action 'Close the account'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the closed accounts",
                quote: "I'll review the closed accounts",
                enclosingClause: sentence,
                explicitNegated: false
            )
        )

        // Additional determiner-preceded participle & prepositional cases
        let calledFuncSentence = "I'll inspect a called function so we don't call the vendor"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call the vendor",
                quote: calledFuncSentence,
                enclosingClause: calledFuncSentence,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Inspect a called function",
                quote: calledFuncSentence,
                enclosingClause: calledFuncSentence,
                explicitNegated: false
            )
        )

        let shippedBuildSentence = "I'll audit our shipped build so we don't ship a broken build"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Ship a build",
                quote: shippedBuildSentence,
                enclosingClause: shippedBuildSentence,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Audit our shipped build",
                quote: shippedBuildSentence,
                enclosingClause: shippedBuildSentence,
                explicitNegated: false
            )
        )

        let openAndClosedSentence = "I'll review the open and closed accounts so we don't close the wrong account"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: openAndClosedSentence,
                enclosingClause: openAndClosedSentence,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the open and closed accounts",
                quote: openAndClosedSentence,
                enclosingClause: openAndClosedSentence,
                explicitNegated: false
            )
        )

        let toClosedSentence = "I'll send a notice to closed accounts so we don't close the wrong account"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: toClosedSentence,
                enclosingClause: toClosedSentence,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Send a notice to closed accounts",
                quote: toClosedSentence,
                enclosingClause: toClosedSentence,
                explicitNegated: false
            )
        )

        // Genuine positive commitment to the same verb on a distinct object still survives,
        // while the wrong object from the negative subordinate clause is still rejected.
        let positiveSameVerbSentence = "I'll close the old account so we don't close the wrong account"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the old account",
                quote: positiveSameVerbSentence,
                enclosingClause: positiveSameVerbSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the wrong account",
                quote: positiveSameVerbSentence,
                enclosingClause: positiveSameVerbSentence,
                explicitNegated: false
            )
        )

        // End-to-end router regression: full quote emitting BOTH "Close the account" and
        // "Review the closed accounts" -> drops "Close the account", stores ONLY "Review the closed accounts"!
        let paths = makeIsolatedPaths(name: "ClosedAccountsParticiple")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_710_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Closed Accounts Audit",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Close the account", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Review the closed accounts", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Review the closed accounts")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 3 P1 #5 + Round 4 P1 #2: Artifact/provenance dates introduced by `issued on`, `dated on`,
    /// `created on`, etc. MUST NEVER override a relative deadline (`tomorrow`), including when the model
    /// echoes a phrase containing the excluded artifact date (e.g. `due_text: "on 2026-07-15"` or
    /// `"issued on 2026-07-15"`), while genuine deadline dates (`by 2026-07-15`, or `on 2026-07-15`
    /// with no provenance phrase or competing relative deadline) DO populate `dueAt`.
    func testIssuedOnAndDatedOnArtifactDatesDoNotOverrideRelativeDeadline() async throws {
        // (a) "I'll send the invoice issued on 2026-07-15 tomorrow" with due_text: nil, due_iso: "2026-07-15"
        //     -> dueAt == nil, dueText == "tomorrow"!
        let issuedOnTomorrow = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice issued on 2026-07-15 tomorrow"
        )
        XCTAssertNil(issuedOnTomorrow.dueAt, "'issued on 2026-07-15' is an artifact date and MUST NOT populate dueAt")
        XCTAssertEqual(issuedOnTomorrow.dueText?.lowercased(), "tomorrow")

        // Round 4 P1 #2: model returns `due_text: "on 2026-07-15"` or `"issued on 2026-07-15"` with `due_iso: "2026-07-15"`
        // -> reject `modelDueText` containing the excluded artifact date and fall through to `"tomorrow"`!
        let issuedOnEchoedPreposition = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "on 2026-07-15",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice issued on 2026-07-15 tomorrow"
        )
        XCTAssertNil(issuedOnEchoedPreposition.dueAt, "'on 2026-07-15' from 'issued on 2026-07-15' MUST NOT populate dueAt")
        XCTAssertEqual(issuedOnEchoedPreposition.dueText?.lowercased(), "tomorrow", "'on 2026-07-15' containing excluded artifact date MUST fall through to 'tomorrow'")

        let issuedOnEchoedFull = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "issued on 2026-07-15",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice issued on 2026-07-15 tomorrow"
        )
        XCTAssertNil(issuedOnEchoedFull.dueAt)
        XCTAssertEqual(issuedOnEchoedFull.dueText?.lowercased(), "tomorrow")

        // Also verify `dated on`, `created on`, `signed on`, and bare echoed `due_text`
        let datedOnTomorrow = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "2026-07-15",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the contract dated on 2026-07-15 tomorrow"
        )
        XCTAssertNil(datedOnTomorrow.dueAt)
        XCTAssertEqual(datedOnTomorrow.dueText?.lowercased(), "tomorrow")

        let bareOnWithCompetingRelative = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "on 2026-07-15",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice on 2026-07-15 tomorrow"
        )
        XCTAssertNil(bareOnWithCompetingRelative.dueAt, "Bare 'on' MUST NOT override competing relative deadline 'tomorrow'")
        XCTAssertEqual(bareOnWithCompetingRelative.dueText?.lowercased(), "tomorrow")

        // (b) "I'll send the invoice issued on 2026-07-01 by 2026-07-15" -> dueAt == 2026-07-15!
        let issuedThenBy = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: nil,
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice issued on 2026-07-01 by 2026-07-15"
        )
        XCTAssertEqual(issuedThenBy.dueAt, MemoryProvenanceVerifier.parseStrictISODate("2026-07-15"))
        XCTAssertEqual(issuedThenBy.dueText, "2026-07-15")

        // If the model mistakenly echoes `"on 2026-07-01"` as `due_text` while `due_iso` is `"2026-07-15"`,
        // reject the artifact `due_text` and keep the genuine deadline date `"2026-07-15"`.
        let issuedArtifactTextValidISO = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "on 2026-07-01",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice issued on 2026-07-01 by 2026-07-15"
        )
        XCTAssertEqual(issuedArtifactTextValidISO.dueAt, MemoryProvenanceVerifier.parseStrictISODate("2026-07-15"))
        XCTAssertEqual(issuedArtifactTextValidISO.dueText, "2026-07-15")

        // If the model mistakenly picks the `issued on 2026-07-01` date instead of `by 2026-07-15`, reject both!
        let issuedWrongPick = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "on 2026-07-01",
            dueAtISO: "2026-07-01",
            sourcePassage: "I'll send the invoice issued on 2026-07-01 by 2026-07-15"
        )
        XCTAssertNil(issuedWrongPick.dueAt)
        XCTAssertNil(issuedWrongPick.dueText)

        // (c) "I'll send the invoice on 2026-07-15" -> dueAt == 2026-07-15!
        let plainOnDate = MemoryProvenanceVerifier.sanitizeDueDate(
            dueText: "on 2026-07-15",
            dueAtISO: "2026-07-15",
            sourcePassage: "I'll send the invoice on 2026-07-15"
        )
        XCTAssertEqual(plainOnDate.dueAt, MemoryProvenanceVerifier.parseStrictISODate("2026-07-15"))
        XCTAssertEqual(plainOnDate.dueText, "on 2026-07-15")

        // End-to-end router check for Round 4 P1 #2:
        // "I'll send the invoice issued on 2026-07-15 tomorrow" with due_text: "on 2026-07-15", due_iso: "2026-07-15"
        let paths = makeIsolatedPaths(name: "IssuedOnEchoedDueText")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_706_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Invoice Follow-up",
            text: "I'll send the invoice issued on 2026-07-15 tomorrow.",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {
                          "text": "Send the invoice",
                          "quote": "I'll send the invoice issued on 2026-07-15 tomorrow.",
                          "owner": "self",
                          "due_text": "on 2026-07-15",
                          "due_iso": "2026-07-15"
                        }
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }

        let query = MemoryQueryService(paths: paths)
        let stored = try XCTUnwrap(query.listCommitments().commitments.first)
        XCTAssertNil(stored.dueAt, "Artifact date MUST NOT populate dueAt")
        XCTAssertEqual(stored.dueText?.lowercased(), "tomorrow", "Artifact due_text 'on 2026-07-15' MUST fall through to 'tomorrow'")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 6 P1 #1: Embedded questions (`whether`/`if`/epistemic `that`) and passive modals
    /// (`can be closed`, `could be closed`, `should be closed`, `will be closed`) MUST NOT
    /// authorize a negated action in the trailing preventive subordinate clause.
    /// Paired regression (unit + end-to-end router):
    /// `"I'll check whether the account can be closed so we don't close the wrong account"`
    /// -> retains `"Check whether the account can be closed"` and drops `"Close the account"`.
    func testEmbeddedQuestionAndPassiveModalCannotAuthorizeNegatedAction() async throws {
        let sentence = "I'll check whether the account can be closed so we don't close the wrong account"

        // Unit assertions: exact paired case (full quote + truncated parent quote)
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Check whether the account can be closed",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Check whether the account can be closed' MUST be retained: 'check' is positively committed after 'I'll'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Close the account' MUST be dropped: 'whether the account can be closed' is an embedded question with a passive modal, NOT a commitment to close"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Check whether the account can be closed",
                quote: "I'll check whether the account can be closed",
                enclosingClause: sentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: "I'll check whether the account can be closed",
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Truncated parent quote MUST still drop 'Close the account'"
        )

        // Additional embedded complementizers (`if`, epistemic `that`, `when`) and passive modals
        // (`could be`, `should be`, `will be`, `might be`, `can safely be`), plus active progressive retention.
        let embeddedVariants: [(sentence: String, keep: String, drop: String)] = [
            (
                "I'll see if the account could be closed so we don't close the wrong account",
                "See if the account could be closed",
                "Close the account"
            ),
            (
                "I'll confirm that the account can be closed so we don't close the wrong account",
                "Confirm that the account can be closed",
                "Close the account"
            ),
            (
                "I'll verify when the account will be closed so we don't close the wrong account",
                "Verify when the account will be closed",
                "Close the account"
            ),
            (
                "I'll check if Alice can close the account so we don't close the wrong account",
                "Check if Alice can close the account",
                "Close the account"
            ),
            (
                "I'll review the account that can be closed so we don't close the wrong account",
                "Review the account that can be closed",
                "Close the account"
            ),
            (
                "I'll review the account that should be closed so we don't close the wrong account",
                "Review the account that should be closed",
                "Close the account"
            ),
            (
                "I'll review the account that might be closed so we don't close the wrong account",
                "Review the account that might be closed",
                "Close the account"
            ),
            (
                "I'll review the account that can safely be closed so we don't close the wrong account",
                "Review the account that can safely be closed",
                "Close the account"
            ),
            (
                "I'll be reviewing the closed accounts so we don't close the wrong account",
                "Review the closed accounts",
                "Close the account"
            ),
        ]
        for variant in embeddedVariants {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: variant.keep,
                    quote: variant.sentence,
                    enclosingClause: variant.sentence,
                    explicitNegated: false
                ),
                "Expected '\(variant.keep)' to be retained for: \(variant.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: variant.drop,
                    quote: variant.sentence,
                    enclosingClause: variant.sentence,
                    explicitNegated: false
                ),
                "Expected '\(variant.drop)' to be dropped for: \(variant.sentence)"
            )
        }

        // End-to-end router regression
        let paths = makeIsolatedPaths(name: "EmbeddedWhetherPassiveModal")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_715_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Account Closure Check",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Check whether the account can be closed", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Close the account", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Check whether the account can be closed")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 6 P1 #2: Coordinated predicates with proper-name, bare-noun, prepositional, or
    /// end-of-clause objects (`"I'll email Alice and call Bob"`) MUST recognize both committed
    /// verbs while determiner-scoped adjective coordination (`"the open and closed accounts"`)
    /// continues to reject the negated action.
    func testCoordinatedPredicatesWithProperNameObjectsRetainedWhileAdjectiveCoordinationBlocked() async throws {
        let sentence = "I'll email Alice and call Bob so we don't miss the deadline"

        // Unit assertions: exact paired case
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email Alice",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Email Alice' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call Bob",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Call Bob' MUST be retained: 'call' is a positively committed coordinated verb with proper-name object 'Bob'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // Additional coordination variants: `, and`, determiner + proper noun, bare noun, preposition, intransitive
        let commaSentence = "I'll email Alice, and call Bob so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Call Bob", quote: commaSentence, enclosingClause: commaSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Miss the deadline", quote: commaSentence, enclosingClause: commaSentence, explicitNegated: false))

        let detThenProperSentence = "I'll email the vendor and call Bob so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Email the vendor", quote: detThenProperSentence, enclosingClause: detThenProperSentence, explicitNegated: false))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Call Bob", quote: detThenProperSentence, enclosingClause: detThenProperSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Miss the deadline", quote: detThenProperSentence, enclosingClause: detThenProperSentence, explicitNegated: false))

        let bareNounSentence = "I'll email Alice and notify clients so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Notify clients", quote: bareNounSentence, enclosingClause: bareNounSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Miss the deadline", quote: bareNounSentence, enclosingClause: bareNounSentence, explicitNegated: false))

        let detClosedNPBareNounSentence = "I'll email the team and notify clients so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Notify clients", quote: detClosedNPBareNounSentence, enclosingClause: detClosedNPBareNounSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Miss the deadline", quote: detClosedNPBareNounSentence, enclosingClause: detClosedNPBareNounSentence, explicitNegated: false))

        let pronounClosedNPBareNounSentence = "I'll email them and notify clients so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Notify clients", quote: pronounClosedNPBareNounSentence, enclosingClause: pronounClosedNPBareNounSentence, explicitNegated: false))

        let detNounSentence = "I'll email Alice and notify the clients so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Notify the clients", quote: detNounSentence, enclosingClause: detNounSentence, explicitNegated: false))

        let pronounObjSentence = "I'll email Alice and notify them so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Notify them", quote: pronounObjSentence, enclosingClause: pronounObjSentence, explicitNegated: false))

        let prepSentence = "I'll email Alice and meet with Bob so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Meet with Bob", quote: prepSentence, enclosingClause: prepSentence, explicitNegated: false))

        let intransitiveSentence = "I'll build and deploy so we don't miss the release"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Build", quote: intransitiveSentence, enclosingClause: intransitiveSentence, explicitNegated: false))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Deploy", quote: intransitiveSentence, enclosingClause: intransitiveSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Miss the release", quote: intransitiveSentence, enclosingClause: intransitiveSentence, explicitNegated: false))

        // Negative guards: determiner adjective coordination, plural nouns, and smuggled negated verbs still blocked
        let openAndClosedSentence = "I'll review the open and closed accounts so we don't close the wrong account"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: openAndClosedSentence,
                enclosingClause: openAndClosedSentence,
                explicitNegated: false
            ),
            "'the open and closed accounts' MUST still drop 'Close the account'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the open and closed accounts",
                quote: openAndClosedSentence,
                enclosingClause: openAndClosedSentence,
                explicitNegated: false
            ),
            "'Review the open and closed accounts' MUST still be retained"
        )

        let pluralNounSentence = "I'll review the emails and calls so we don't call the vendor"
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Call the vendor", quote: pluralNounSentence, enclosingClause: pluralNounSentence, explicitNegated: false))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Review the emails and calls", quote: pluralNounSentence, enclosingClause: pluralNounSentence, explicitNegated: false))

        let smuggledProperObjSentence = "I'll email Alice so we don't call Bob"
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Email Alice and call Bob", quote: smuggledProperObjSentence, enclosingClause: smuggledProperObjSentence, explicitNegated: false))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Email Alice", quote: smuggledProperObjSentence, enclosingClause: smuggledProperObjSentence, explicitNegated: false))

        // Round 8 P1 #1: Paired bare-noun VP smuggling regression on BOTH parent-only and full-sentence quotes
        let smuggledBareNounSentence = "I'll email Alice so we don't notify clients"
        let smuggledBareNounParent = "I'll email Alice"
        for q in [smuggledBareNounParent, smuggledBareNounSentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email Alice and notify clients",
                    quote: q,
                    enclosingClause: smuggledBareNounSentence,
                    explicitNegated: false
                ),
                "'Email Alice and notify clients' MUST be rejected for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email Alice",
                    quote: q,
                    enclosingClause: smuggledBareNounSentence,
                    explicitNegated: false
                ),
                "'Email Alice' MUST be retained for quote: \(q)"
            )
        }

        let smuggledBareToBareSentence = "I'll email clients so we don't call vendors"
        for q in ["I'll email clients", smuggledBareToBareSentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email clients and call vendors",
                    quote: q,
                    enclosingClause: smuggledBareToBareSentence,
                    explicitNegated: false
                ),
                "'Email clients and call vendors' MUST be rejected for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email clients",
                    quote: q,
                    enclosingClause: smuggledBareToBareSentence,
                    explicitNegated: false
                )
            )
        }

        // End-to-end router regression 1: "I'll email Alice and call Bob so we don't miss the deadline"
        // -> retains BOTH "Email Alice" and "Call Bob", drops "Miss the deadline"!
        let paths = makeIsolatedPaths(name: "CoordinatedProperNameObjects")
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_764_720_000)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Outreach Follow-ups",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email Alice", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Call Bob", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 2)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let texts = Set(query.listCommitments().commitments.map(\.text))
        XCTAssertEqual(texts, ["Email Alice", "Call Bob"])

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()

        // End-to-end router regression 2: confirm "I'll review the open and closed accounts so we don't close the wrong account"
        // still drops "Close the account" and retains ONLY "Review the open and closed accounts"!
        let adjPaths = makeIsolatedPaths(name: "OpenAndClosedAccountsRouter")
        let adjStore = MemoryStore(paths: adjPaths)
        let adjSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Open and Closed Accounts Audit",
            text: "\(openAndClosedSentence).",
            distilledText: nil,
            date: now.addingTimeInterval(60)
        ))
        _ = try await adjStore.upsertSource(adjSnap.buildIndexedPayload())
        try await adjStore.markReconciled(at: now.addingTimeInterval(60))
        let adjControl = try await adjStore.controlState()
        let adjReq = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: adjSnap, workspaceGeneration: adjControl.workspaceGeneration))

        let adjRouter = MemoryExtractionRouter(
            store: adjStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Close the account", "quote": "\(openAndClosedSentence).", "owner": "self", "negated": false},
                        {"text": "Review the open and closed accounts", "quote": "\(openAndClosedSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let adjOutcome = await adjRouter.extractAndCommit(adjReq)
        guard case .enriched(_, _, let adjStats) = adjOutcome else {
            return XCTFail("Expected enriched outcome, got \(adjOutcome)")
        }
        XCTAssertEqual(adjStats.verifiedClaims, 1)
        XCTAssertEqual(adjStats.droppedNegatedCommitments, 1)

        let adjQuery = MemoryQueryService(paths: adjPaths)
        let adjItems = adjQuery.listCommitments().commitments
        XCTAssertEqual(adjItems.count, 1)
        XCTAssertEqual(adjItems.first?.text, "Review the open and closed accounts")

        MemoryQueryService.evictCachedReader(for: adjPaths)
        await adjStore.checkpointAndClose()
    }

    /// Round 7 P1 #1: Bounded embedded-clause stripping removes ONLY the embedded complement clause
    /// (`whether ...`, `if ...`, epistemic `that ...`) up to the next clause boundary (`,`, `;`, `\n`,
    /// `, then`, `, and`), preserving subsequent independent commitments AND detecting smuggled
    /// negated actions after `whether` in claims.
    func testBoundedEmbeddedComplementClauseStrippingPreservesSubsequentCommitmentsAndBlocksSmuggledActions() async throws {
        // 1. Subsequent independent commitment after `whether ... , then I'll call Bob`:
        //    retains BOTH "Check whether Alice is available" AND "Call Bob", drops "Miss the deadline".
        let followUpSentence = "I'll check whether Alice is available, then I'll call Bob so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Check whether Alice is available",
                quote: followUpSentence,
                enclosingClause: followUpSentence,
                explicitNegated: false
            ),
            "'Check whether Alice is available' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call Bob",
                quote: followUpSentence,
                enclosingClause: followUpSentence,
                explicitNegated: false
            ),
            "'Call Bob' MUST be retained: bounded stripping must preserve the clause after ', then'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: followUpSentence,
                enclosingClause: followUpSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // Additional boundary variants (`;`, `\n`, `, then call Bob`, `, and call Bob`)
        let boundaryVariants = [
            "I'll check whether Alice is available, then call Bob so we don't miss the deadline",
            "I'll check whether Alice is available; then I'll call Bob so we don't miss the deadline",
            "I'll check whether Alice is available\nThen call Bob so we don't miss the deadline",
            "I'll check whether Alice is available, and call Bob so we don't miss the deadline",
        ]
        for variant in boundaryVariants {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available",
                    quote: variant,
                    enclosingClause: variant,
                    explicitNegated: false
                ),
                "Expected 'Check whether Alice is available' retained for: \(variant)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Call Bob",
                    quote: variant,
                    enclosingClause: variant,
                    explicitNegated: false
                ),
                "Expected 'Call Bob' retained for: \(variant)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: variant,
                    enclosingClause: variant,
                    explicitNegated: false
                ),
                "Expected 'Miss the deadline' dropped for: \(variant)"
            )
        }

        // 2. Smuggled negated action after `whether` in claim (`"Check whether Alice is available, then call Bob"`):
        //    dropped on BOTH parent-only quote AND full-sentence quote, while retaining `"Check whether Alice is available"`.
        let smuggledSentence = "I'll check whether Alice is available so we don't call Bob"
        let parentOnlyQuote = "I'll check whether Alice is available"
        for q in [parentOnlyQuote, smuggledSentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available, then call Bob",
                    quote: q,
                    enclosingClause: smuggledSentence,
                    explicitNegated: false
                ),
                "Smuggled ', then call Bob' MUST be dropped for quote: \(q)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available; call Bob",
                    quote: q,
                    enclosingClause: smuggledSentence,
                    explicitNegated: false
                ),
                "Smuggled '; call Bob' MUST be dropped for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available",
                    quote: q,
                    enclosingClause: smuggledSentence,
                    explicitNegated: false
                ),
                "'Check whether Alice is available' MUST be retained for quote: \(q)"
            )
        }

        // 3. Embedded passive modal still blocked:
        let passiveSentence = "I'll check whether the account can be closed so we don't close the wrong account"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Check whether the account can be closed",
                quote: passiveSentence,
                enclosingClause: passiveSentence,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the account",
                quote: passiveSentence,
                enclosingClause: passiveSentence,
                explicitNegated: false
            )
        )

        // End-to-end router regression A:
        // "I'll check whether Alice is available, then I'll call Bob so we don't miss the deadline"
        // -> retains BOTH "Check whether Alice is available" and "Call Bob", drops "Miss the deadline".
        let now = Date(timeIntervalSince1970: 1_764_725_000)
        let pathsA = makeIsolatedPaths(name: "BoundedEmbeddedFollowUp")
        let storeA = MemoryStore(paths: pathsA)
        let snapA = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Availability Check And Call",
            text: "\(followUpSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await storeA.upsertSource(snapA.buildIndexedPayload())
        try await storeA.markReconciled(at: now)
        let controlA = try await storeA.controlState()
        let reqA = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapA, workspaceGeneration: controlA.workspaceGeneration))

        let routerA = MemoryExtractionRouter(
            store: storeA,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Check whether Alice is available", "quote": "\(followUpSentence).", "owner": "self", "negated": false},
                        {"text": "Call Bob", "quote": "\(followUpSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(followUpSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcomeA = await routerA.extractAndCommit(reqA)
        guard case .enriched(_, _, let statsA) = outcomeA else {
            return XCTFail("Expected enriched outcome, got \(outcomeA)")
        }
        XCTAssertEqual(statsA.verifiedClaims, 2)
        XCTAssertEqual(statsA.droppedNegatedCommitments, 1)

        let queryA = MemoryQueryService(paths: pathsA)
        let textsA = Set(queryA.listCommitments().commitments.map(\.text))
        XCTAssertEqual(textsA, ["Check whether Alice is available", "Call Bob"])

        MemoryQueryService.evictCachedReader(for: pathsA)
        await storeA.checkpointAndClose()

        // End-to-end router regression B:
        // "I'll check whether Alice is available so we don't call Bob" (parent-only + full-sentence quotes)
        // -> drops "Check whether Alice is available, then call Bob" and retains ONLY "Check whether Alice is available".
        let pathsB = makeIsolatedPaths(name: "BoundedEmbeddedSmuggled")
        let storeB = MemoryStore(paths: pathsB)
        let snapB = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Availability Check No Call",
            text: "\(smuggledSentence).",
            distilledText: nil,
            date: now.addingTimeInterval(60)
        ))
        _ = try await storeB.upsertSource(snapB.buildIndexedPayload())
        try await storeB.markReconciled(at: now.addingTimeInterval(60))
        let controlB = try await storeB.controlState()
        let reqB = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapB, workspaceGeneration: controlB.workspaceGeneration))

        let routerB = MemoryExtractionRouter(
            store: storeB,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Check whether Alice is available, then call Bob", "quote": "\(parentOnlyQuote)", "owner": "self", "negated": false},
                        {"text": "Check whether Alice is available, then call Bob", "quote": "\(smuggledSentence).", "owner": "self", "negated": false},
                        {"text": "Check whether Alice is available", "quote": "\(smuggledSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcomeB = await routerB.extractAndCommit(reqB)
        guard case .enriched(_, _, let statsB) = outcomeB else {
            return XCTFail("Expected enriched outcome, got \(outcomeB)")
        }
        XCTAssertEqual(statsB.verifiedClaims, 1)
        XCTAssertEqual(statsB.droppedNegatedCommitments, 2)

        let queryB = MemoryQueryService(paths: pathsB)
        let itemsB = queryB.listCommitments().commitments
        XCTAssertEqual(itemsB.count, 1)
        XCTAssertEqual(itemsB.first?.text, "Check whether Alice is available")

        MemoryQueryService.evictCachedReader(for: pathsB)
        await storeB.checkpointAndClose()
    }

    /// Round 7 P1 #2: Compound noun modifiers (`"backup and restore procedures"`, `"billing and refund policies"`,
    /// `"setup and install docs"`, `"sync and export settings"`) MUST NOT authorize a negated action in the
    /// trailing preventive subordinate clause, while genuine VP coordination with determiner, pronoun,
    /// capitalized proper name (`"Call Bob"`), or verb-governing preposition/particle remains retained.
    func testCompoundNounModifiersCannotAuthorizeNegatedActionWhileProperNameCoordinationRetained() async throws {
        let backupSentence = "I'll document database backup and restore procedures so we don't restore the wrong database"

        // Unit assertions: exact paired case (full-sentence quote + parent-only quote)
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore the database",
                quote: backupSentence,
                enclosingClause: backupSentence,
                explicitNegated: false
            ),
            "'Restore the database' MUST be dropped: 'restore' in 'database backup and restore procedures' is a compound noun modifier"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Document database backup and restore procedures",
                quote: backupSentence,
                enclosingClause: backupSentence,
                explicitNegated: false
            ),
            "'Document database backup and restore procedures' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore the database",
                quote: "I'll document database backup and restore procedures",
                enclosingClause: backupSentence,
                explicitNegated: false
            ),
            "Parent-only quote MUST still drop 'Restore the database'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Document database backup and restore procedures",
                quote: "I'll document database backup and restore procedures",
                enclosingClause: backupSentence,
                explicitNegated: false
            )
        )

        // Additional compound noun modifier & comma-list guards
        let compoundGuards: [(sentence: String, keep: String, drop: String)] = [
            (
                "I'll update Stripe billing and refund policies so we don't refund the wrong invoice",
                "Update Stripe billing and refund policies",
                "Refund the invoice"
            ),
            (
                "I'll write setup and install docs so we don't install the beta build",
                "Write setup and install docs",
                "Install the beta build"
            ),
            (
                "I'll review sync and export settings so we don't export raw data",
                "Review sync and export settings",
                "Export raw data"
            ),
            (
                "I'll document database backup and restore so we don't restore the wrong database",
                "Document database backup and restore",
                "Restore the database"
            ),
            (
                "I'll review database backups, restore procedures, and logs so we don't restore the wrong database",
                "Review database backups, restore procedures, and logs",
                "Restore the database"
            ),
        ]
        for guardCase in compoundGuards {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: guardCase.drop,
                    quote: guardCase.sentence,
                    enclosingClause: guardCase.sentence,
                    explicitNegated: false
                ),
                "Expected '\(guardCase.drop)' dropped for: \(guardCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: guardCase.keep,
                    quote: guardCase.sentence,
                    enclosingClause: guardCase.sentence,
                    explicitNegated: false
                ),
                "Expected '\(guardCase.keep)' retained for: \(guardCase.sentence)"
            )
        }

        // Proper-name coordination ("Call Bob") STILL retained alongside dropping "Miss the deadline"
        let callBobSentence = "I'll email Alice and call Bob so we don't miss the deadline"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Email Alice", quote: callBobSentence, enclosingClause: callBobSentence, explicitNegated: false))
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Call Bob", quote: callBobSentence, enclosingClause: callBobSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Miss the deadline", quote: callBobSentence, enclosingClause: callBobSentence, explicitNegated: false))

        // End-to-end router regression:
        // "I'll document database backup and restore procedures so we don't restore the wrong database"
        // -> drops "Restore the database" and retains ONLY "Document database backup and restore procedures"!
        let now = Date(timeIntervalSince1970: 1_764_730_000)
        let paths = makeIsolatedPaths(name: "CompoundNounBackupRestore")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Database Runbook",
            text: "\(backupSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Restore the database", "quote": "\(backupSentence).", "owner": "self", "negated": false},
                        {"text": "Document database backup and restore procedures", "quote": "\(backupSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Document database backup and restore procedures")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 8 P1 #2 & #3:
    /// - Parenthetical commas inside embedded clauses (`"whether Alice, after lunch, can call Bob"`)
    ///   MUST NOT end embedded-clause stripping, and bare/third-person `can` MUST NOT count as a
    ///   speaker-endorsed commitment (only first-person `I can` / `we can`).
    /// - Unpunctuated `and then` MUST terminate embedded-clause stripping in both `claimText` and
    ///   `parentClause`, blocking smuggled `"Check whether Alice is available and then call Bob"`
    ///   while retaining `"Call Bob"` from `"I'll check whether Alice is available and then I'll call Bob ..."`.
    func testParentheticalEmbeddedCommaAndUnpunctuatedAndThenEdgeCases() async throws {
        // 1. Round 8 P1 #2: Parenthetical comma inside `whether` + third-person `can`
        let parentheticalSentence = "I'll check whether Alice, after lunch, can call Bob so we don't call Bob prematurely"
        let parentheticalParentOnly = "I'll check whether Alice, after lunch, can call Bob"
        for q in [parentheticalParentOnly, parentheticalSentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Call Bob",
                    quote: q,
                    enclosingClause: parentheticalSentence,
                    explicitNegated: false
                ),
                "'Call Bob' MUST be rejected for parenthetical embedded clause with quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice, after lunch, can call Bob",
                    quote: q,
                    enclosingClause: parentheticalSentence,
                    explicitNegated: false
                ),
                "'Check whether Alice, after lunch, can call Bob' MUST be retained for quote: \(q)"
            )
        }

        // First-person `I can` / `we can` remains a speaker-endorsed commitment, whereas third-person `can` does not.
        let firstPersonCanSentence = "I can email Alice so we don't call Bob prematurely"
        XCTAssertFalse(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Email Alice", quote: firstPersonCanSentence, enclosingClause: firstPersonCanSentence, explicitNegated: false))
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Call Bob", quote: firstPersonCanSentence, enclosingClause: firstPersonCanSentence, explicitNegated: false))

        let thirdPersonCanSentence = "Alice, after lunch, can call Bob so we don't call Bob prematurely"
        XCTAssertTrue(MemoryProvenanceVerifier.isNegatedCommitment(claimText: "Call Bob", quote: thirdPersonCanSentence, enclosingClause: thirdPersonCanSentence, explicitNegated: false))

        // 2. Round 8 P1 #3: Unpunctuated `and then` terminates embedded-clause stripping in BOTH directions
        let smuggledNoCommaSentence = "I'll check whether Alice is available so we don't call Bob"
        let smuggledNoCommaParentOnly = "I'll check whether Alice is available"
        for q in [smuggledNoCommaParentOnly, smuggledNoCommaSentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available and then call Bob",
                    quote: q,
                    enclosingClause: smuggledNoCommaSentence,
                    explicitNegated: false
                ),
                "Smuggled unpunctuated 'and then call Bob' MUST be rejected for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available",
                    quote: q,
                    enclosingClause: smuggledNoCommaSentence,
                    explicitNegated: false
                ),
                "'Check whether Alice is available' MUST be retained for quote: \(q)"
            )
        }

        let positiveNoCommaSentence = "I'll check whether Alice is available and then I'll call Bob so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Check whether Alice is available",
                quote: positiveNoCommaSentence,
                enclosingClause: positiveNoCommaSentence,
                explicitNegated: false
            ),
            "'Check whether Alice is available' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Call Bob",
                quote: positiveNoCommaSentence,
                enclosingClause: positiveNoCommaSentence,
                explicitNegated: false
            ),
            "'Call Bob' MUST be retained after unpunctuated 'and then I'll call Bob'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: positiveNoCommaSentence,
                enclosingClause: positiveNoCommaSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // End-to-end router regression for parenthetical embedded clause + unpunctuated `and then`
        let now = Date(timeIntervalSince1970: 1_764_735_000)
        let pathsA = makeIsolatedPaths(name: "Round8ParentheticalCan")
        let storeA = MemoryStore(paths: pathsA)
        let snapA = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Lunch Availability Check",
            text: "\(parentheticalSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await storeA.upsertSource(snapA.buildIndexedPayload())
        try await storeA.markReconciled(at: now)
        let controlA = try await storeA.controlState()
        let reqA = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapA, workspaceGeneration: controlA.workspaceGeneration))

        let routerA = MemoryExtractionRouter(
            store: storeA,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Call Bob", "quote": "\(parentheticalParentOnly)", "owner": "self", "negated": false},
                        {"text": "Call Bob", "quote": "\(parentheticalSentence).", "owner": "self", "negated": false},
                        {"text": "Check whether Alice, after lunch, can call Bob", "quote": "\(parentheticalSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcomeA = await routerA.extractAndCommit(reqA)
        guard case .enriched(_, _, let statsA) = outcomeA else {
            return XCTFail("Expected enriched outcome, got \(outcomeA)")
        }
        XCTAssertEqual(statsA.verifiedClaims, 1)
        XCTAssertEqual(statsA.droppedNegatedCommitments, 2)

        let queryA = MemoryQueryService(paths: pathsA)
        let itemsA = queryA.listCommitments().commitments
        XCTAssertEqual(itemsA.count, 1)
        XCTAssertEqual(itemsA.first?.text, "Check whether Alice, after lunch, can call Bob")

        MemoryQueryService.evictCachedReader(for: pathsA)
        await storeA.checkpointAndClose()

        let pathsB = makeIsolatedPaths(name: "Round8AndThenNoComma")
        let storeB = MemoryStore(paths: pathsB)
        let snapB = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Unpunctuated And Then",
            text: "\(smuggledNoCommaSentence).",
            distilledText: nil,
            date: now.addingTimeInterval(60)
        ))
        _ = try await storeB.upsertSource(snapB.buildIndexedPayload())
        try await storeB.markReconciled(at: now.addingTimeInterval(60))
        let controlB = try await storeB.controlState()
        let reqB = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapB, workspaceGeneration: controlB.workspaceGeneration))

        let routerB = MemoryExtractionRouter(
            store: storeB,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Check whether Alice is available and then call Bob", "quote": "\(smuggledNoCommaParentOnly)", "owner": "self", "negated": false},
                        {"text": "Check whether Alice is available and then call Bob", "quote": "\(smuggledNoCommaSentence).", "owner": "self", "negated": false},
                        {"text": "Check whether Alice is available", "quote": "\(smuggledNoCommaSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcomeB = await routerB.extractAndCommit(reqB)
        guard case .enriched(_, _, let statsB) = outcomeB else {
            return XCTFail("Expected enriched outcome, got \(outcomeB)")
        }
        XCTAssertEqual(statsB.verifiedClaims, 1)
        XCTAssertEqual(statsB.droppedNegatedCommitments, 2)

        let queryB = MemoryQueryService(paths: pathsB)
        let itemsB = queryB.listCommitments().commitments
        XCTAssertEqual(itemsB.count, 1)
        XCTAssertEqual(itemsB.first?.text, "Check whether Alice is available")

        MemoryQueryService.evictCachedReader(for: pathsB)
        await storeB.checkpointAndClose()
    }

    /// Round 9 P1 #1: Bare `and then <verb>` inside an embedded `whether`/`if` clause MUST NOT
    /// exit embedded-clause stripping in `parentClause` or authorize a negated verb — dropping
    /// `"Call Bob"` on BOTH parent-only and full-sentence quotes while retaining
    /// `"Check whether Alice can first email Pat and then call Bob"`. Explicit first-person
    /// independent resumption (`"and then I'll call Bob"`) continues to retain `"Call Bob"`.
    func testEmbeddedAndThenCannotAuthorizeNegatedActionWhileExplicitFirstPersonResumptionRetained() async throws {
        let embeddedSentence = "I'll check whether Alice can first email Pat and then call Bob so we don't call Bob prematurely"
        let embeddedParentOnly = "I'll check whether Alice can first email Pat and then call Bob"

        for q in [embeddedParentOnly, embeddedSentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Call Bob",
                    quote: q,
                    enclosingClause: embeddedSentence,
                    explicitNegated: false
                ),
                "'Call Bob' MUST be dropped for bare embedded 'and then call Bob' with quote: \(q)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email Pat and then call Bob",
                    quote: q,
                    enclosingClause: embeddedSentence,
                    explicitNegated: false
                ),
                "'Email Pat and then call Bob' MUST be dropped for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice can first email Pat and then call Bob",
                    quote: q,
                    enclosingClause: embeddedSentence,
                    explicitNegated: false
                ),
                "'Check whether Alice can first email Pat and then call Bob' MUST be retained for quote: \(q)"
            )
        }

        // Explicit first-person resumption (`and then I'll call Bob`) still retains `"Call Bob"` on both quotes
        let explicitResumptionSentence = "I'll check whether Alice is available and then I'll call Bob so we don't miss the deadline"
        let explicitResumptionParent = "I'll check whether Alice is available and then I'll call Bob"
        for q in [explicitResumptionParent, explicitResumptionSentence] {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Call Bob",
                    quote: q,
                    enclosingClause: explicitResumptionSentence,
                    explicitNegated: false
                ),
                "'Call Bob' MUST be retained after explicit 'and then I'll call Bob' for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Check whether Alice is available",
                    quote: q,
                    enclosingClause: explicitResumptionSentence,
                    explicitNegated: false
                )
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: q,
                    enclosingClause: explicitResumptionSentence,
                    explicitNegated: false
                )
            )
        }

        // End-to-end router regression
        let now = Date(timeIntervalSince1970: 1_764_740_000)
        let paths = makeIsolatedPaths(name: "Round9EmbeddedAndThen")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Embedded And Then Check",
            text: "\(embeddedSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Call Bob", "quote": "\(embeddedParentOnly)", "owner": "self", "negated": false},
                        {"text": "Call Bob", "quote": "\(embeddedSentence).", "owner": "self", "negated": false},
                        {"text": "Check whether Alice can first email Pat and then call Bob", "quote": "\(embeddedSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 2)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Check whether Alice can first email Pat and then call Bob")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 9 P1 #2: Determiner-introduced compound noun coordination (`"the backup and restore procedures"`)
    /// MUST NOT authorize the negated verb (`"don't restore backups prematurely"`) — dropping `"Restore backups"`
    /// on BOTH parent-only and full-sentence quotes while retaining `"Document the backup and restore procedures"`.
    func testDeterminerBackupAndRestoreCompoundDropsNegatedActionAndRetainsDocumentClaim() async throws {
        let sentence = "I'll document the backup and restore procedures so we don't restore backups prematurely"
        let parentOnly = "I'll document the backup and restore procedures"

        for q in [parentOnly, sentence] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Restore backups",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Restore backups' MUST be dropped for quote: \(q)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Document and restore backups",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "Smuggled combined claim 'Document and restore backups' MUST be dropped for quote: \(q)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Document the backup and restore backups",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "Altered object 'Document the backup and restore backups' MUST be dropped for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Document the backup and restore procedures",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Document the backup and restore procedures' MUST be retained for quote: \(q)"
            )
        }

        // Genuine same-verb contrast with explicit direct speaker commitment still retains the positive contrast
        let sameVerbContrast = "I'll close the legacy account so we don't close the active account"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the legacy account",
                quote: sameVerbContrast,
                enclosingClause: sameVerbContrast,
                explicitNegated: false
            )
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the active account",
                quote: sameVerbContrast,
                enclosingClause: sameVerbContrast,
                explicitNegated: false
            )
        )

        // End-to-end router regression
        let now = Date(timeIntervalSince1970: 1_764_745_000)
        let paths = makeIsolatedPaths(name: "Round9TheBackupAndRestore")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Backup And Restore Procedures",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Restore backups", "quote": "\(parentOnly)", "owner": "self", "negated": false},
                        {"text": "Restore backups", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Document the backup and restore procedures", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 2)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Document the backup and restore procedures")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 9 P1 #3: Genuine positive coordinated commitment with bare plural nouns
    /// (`"I'll email vendors and notify clients so we don't miss the deadline"`) MUST retain
    /// `"Notify clients"` (and `"Email vendors"`) on BOTH parent-only and full-sentence quotes
    /// while dropping `"Miss the deadline"`.
    func testBarePluralCoordinatedPositiveCommitmentsRetainedWhileNegatedVerbDropped() async throws {
        let sentence = "I'll email vendors and notify clients so we don't miss the deadline"
        let parentOnly = "I'll email vendors and notify clients"

        for q in [parentOnly, sentence] {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Notify clients",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Notify clients' MUST be retained for quote: \(q)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email vendors",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Email vendors' MUST be retained for quote: \(q)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: q,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Miss the deadline' MUST be dropped for quote: \(q)"
            )
        }

        // End-to-end router regression
        let now = Date(timeIntervalSince1970: 1_764_750_000)
        let paths = makeIsolatedPaths(name: "Round9BarePluralNotifyClients")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Vendor And Client Outreach",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email vendors", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Notify clients", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 2)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let texts = Set(query.listCommitments().commitments.map(\.text))
        XCTAssertEqual(texts, ["Email vendors", "Notify clients"])

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 10 P1 #1: Rule B MUST ground every claimed action against top-level `parentPredicateVerbs`
    /// (direct speaker commitments + coordinated active non-`-ed` base verbs), NEVER against a
    /// determiner/possessive-preceded `-ed` participle modifier like `"the closed accounts"`.
    /// On `"I'll review the closed accounts so we don't miss the deadline"` (full-sentence quote),
    /// drops `"Close the accounts"` and retains `"Review the closed accounts"`, while
    /// `"I'll email vendors and notify clients so we don't miss the deadline"` STILL retains `"Notify clients"`.
    func testRuleBRequiresParentPredicateVerbsRejectingParticipleModifiersWhileRetainingCoordinatedPredicates() async throws {
        let closedAccountsSentence = "I'll review the closed accounts so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the accounts",
                quote: closedAccountsSentence,
                enclosingClause: closedAccountsSentence,
                explicitNegated: false
            ),
            "'Close the accounts' MUST be dropped: 'closed' in 'the closed accounts' is a participle modifier, not a parent predicate verb"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the closed accounts",
                quote: closedAccountsSentence,
                enclosingClause: closedAccountsSentence,
                explicitNegated: false
            ),
            "'Review the closed accounts' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: closedAccountsSentence,
                enclosingClause: closedAccountsSentence,
                explicitNegated: false
            )
        )

        // Determiner/possessive-preceded adjective/participle pairs remain blocked
        let openAndClosedDeadline = "I'll review the open and closed accounts so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the accounts",
                quote: openAndClosedDeadline,
                enclosingClause: openAndClosedDeadline,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the open and closed accounts",
                quote: openAndClosedDeadline,
                enclosingClause: openAndClosedDeadline,
                explicitNegated: false
            )
        )
        let closedAndOpenDeadline = "I'll review the closed and open accounts so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Open the accounts",
                quote: closedAndOpenDeadline,
                enclosingClause: closedAndOpenDeadline,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the closed and open accounts",
                quote: closedAndOpenDeadline,
                enclosingClause: closedAndOpenDeadline,
                explicitNegated: false
            )
        )

        // Coordinated active non-`-ed` predicates STILL retained
        let notifySentence = "I'll email vendors and notify clients so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Notify clients",
                quote: notifySentence,
                enclosingClause: notifySentence,
                explicitNegated: false
            ),
            "'Notify clients' MUST STILL be retained as a coordinated parent predicate"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors",
                quote: notifySentence,
                enclosingClause: notifySentence,
                explicitNegated: false
            )
        )

        // End-to-end router regression on "I'll review the closed accounts so we don't miss the deadline"
        let now = Date(timeIntervalSince1970: 1_764_755_000)
        let paths = makeIsolatedPaths(name: "Round10ClosedAccountsDeadline")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Closed Accounts Deadline Review",
            text: "\(closedAccountsSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Close the accounts", "quote": "\(closedAccountsSentence).", "owner": "self", "negated": false},
                        {"text": "Review the closed accounts", "quote": "\(closedAccountsSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Review the closed accounts")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 10 P1 #2: EVERY claimed action extracted by `extractClaimActions` (including
    /// additional coordinated/sequential/purpose actions) MUST be grounded in `parentPredicateVerbs`
    /// BEFORE applying the whole-parent coverage exception.
    /// On `"I'll email vendors so we don't miss the deadline"`, `"Email vendors and delete the records"`
    /// is rejected and ONLY `"Email vendors"` is stored, while single-action enriched paraphrases
    /// like `"Add latency regression check"` continue to pass.
    func testAllClaimActionsMustBeGroundedBeforeWholeParentCoverageException() async throws {
        let sentence = "I'll email vendors so we don't miss the deadline"

        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors and delete the records",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Smuggled ungrounded coordinated action 'delete' MUST be rejected before whole-parent coverage exception"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors, then delete the records",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Smuggled sequential action 'delete' MUST be rejected before whole-parent coverage exception"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to delete the records",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "Smuggled purpose-infinitive action 'delete' MUST be rejected before whole-parent coverage exception"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors",
                quote: sentence,
                enclosingClause: sentence,
                explicitNegated: false
            ),
            "'Email vendors' MUST be retained"
        )

        // Single-action enriched paraphrase still passes via whole-parent coverage exception
        let latencySentence = "I'll add a check so we don't regress latency."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Add latency regression check",
                quote: latencySentence,
                enclosingClause: latencySentence,
                explicitNegated: false
            ),
            "Single-action enriched paraphrase 'Add latency regression check' MUST still pass"
        )

        // End-to-end router regression on "I'll email vendors so we don't miss the deadline"
        let now = Date(timeIntervalSince1970: 1_764_760_000)
        let paths = makeIsolatedPaths(name: "Round10SmuggledDeleteAction")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Vendor Outreach",
            text: "\(sentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email vendors and delete the records", "quote": "\(sentence).", "owner": "self", "negated": false},
                        {"text": "Email vendors", "quote": "\(sentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Email vendors")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 11 P1 #1 & #3: Symmetric purpose-infinitive extraction (`to <verb> <object>`, including
    /// bare plural objects like `"records"` and `"orders"`) across BOTH `extractClaimActions` and
    /// `extractParentPredicateVerbs`, while keeping Rule A's `directSpeakerCommittedVerbs` untouched
    /// and continuing to skip non-purpose prepositional phrases (`to closed accounts`, `to Alice`,
    /// `to the vendor`, `to external vendors`).
    func testSymmetricPurposeInfinitiveExtractionHandlesBarePluralsAndRetainsParentPurposes() async throws {
        // 1. Bare plural object in smuggled claim purpose infinitive -> REJECTED while parent survives
        let vendorSentence = "I'll email vendors so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to delete records",
                quote: vendorSentence,
                enclosingClause: vendorSentence,
                explicitNegated: false
            ),
            "Smuggled purpose-infinitive with bare plural object ('to delete records') MUST be rejected"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors",
                quote: vendorSentence,
                enclosingClause: vendorSentence,
                explicitNegated: false
            ),
            "'Email vendors' MUST be retained"
        )

        // 2. Verbatim & bare-plural parent purpose infinitives -> RETAINED symmetrically
        let confirmSentence = "I'll email vendors to confirm the order so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to confirm the order",
                quote: confirmSentence,
                enclosingClause: confirmSentence,
                explicitNegated: false
            ),
            "Verbatim parent purpose infinitive 'Email vendors to confirm the order' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to confirm orders",
                quote: confirmSentence,
                enclosingClause: confirmSentence,
                explicitNegated: false
            ),
            "Bare-plural parent purpose infinitive 'Email vendors to confirm orders' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to delete records",
                quote: confirmSentence,
                enclosingClause: confirmSentence,
                explicitNegated: false
            ),
            "Ungrounded purpose verb 'delete' MUST still be rejected even when parent has 'to confirm'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: confirmSentence,
                enclosingClause: confirmSentence,
                explicitNegated: false
            )
        )

        // 3. Rule A invariant: purpose infinitive in parent MUST NOT override explicit subordinate negation
        let negatedPurposeSentence = "I'll email vendors to confirm the order so we don't confirm the wrong order"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Confirm the wrong order",
                quote: negatedPurposeSentence,
                enclosingClause: negatedPurposeSentence,
                explicitNegated: false
            ),
            "Purpose infinitive in parent MUST NOT authorize explicitly negated verb in Rule A"
        )

        // 4. Non-purpose prepositional phrases (`to closed accounts`, `to Alice`, `to the vendor`, `to external vendors`)
        let toClosedDeadline = "I'll send a notice to closed accounts so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Close the accounts",
                quote: toClosedDeadline,
                enclosingClause: toClosedDeadline,
                explicitNegated: false
            )
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Send a notice to closed accounts",
                quote: toClosedDeadline,
                enclosingClause: toClosedDeadline,
                explicitNegated: false
            )
        )
        let toExternalDeadline = "I'll send a notice to external vendors so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Send a notice to external vendors",
                quote: toExternalDeadline,
                enclosingClause: toExternalDeadline,
                explicitNegated: false
            )
        )
        let toAliceDeadline = "I'll send a notice to Alice so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Send a notice to Alice",
                quote: toAliceDeadline,
                enclosingClause: toAliceDeadline,
                explicitNegated: false
            )
        )

        // End-to-end router regression A:
        // "I'll email vendors so we don't miss the deadline" -> drops "Email vendors to delete records", stores ONLY "Email vendors"
        let now = Date(timeIntervalSince1970: 1_764_765_000)
        let pathsA = makeIsolatedPaths(name: "Round11BarePluralDeleteRecords")
        let storeA = MemoryStore(paths: pathsA)
        let snapA = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Vendor Outreach Bare Plural Guard",
            text: "\(vendorSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await storeA.upsertSource(snapA.buildIndexedPayload())
        try await storeA.markReconciled(at: now)
        let controlA = try await storeA.controlState()
        let reqA = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapA, workspaceGeneration: controlA.workspaceGeneration))

        let routerA = MemoryExtractionRouter(
            store: storeA,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email vendors to delete records", "quote": "\(vendorSentence).", "owner": "self", "negated": false},
                        {"text": "Email vendors", "quote": "\(vendorSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcomeA = await routerA.extractAndCommit(reqA)
        guard case .enriched(_, _, let statsA) = outcomeA else {
            return XCTFail("Expected enriched outcome, got \(outcomeA)")
        }
        XCTAssertEqual(statsA.verifiedClaims, 1)
        XCTAssertEqual(statsA.droppedNegatedCommitments, 1)

        let queryA = MemoryQueryService(paths: pathsA)
        let itemsA = queryA.listCommitments().commitments
        XCTAssertEqual(itemsA.count, 1)
        XCTAssertEqual(itemsA.first?.text, "Email vendors")

        MemoryQueryService.evictCachedReader(for: pathsA)
        await storeA.checkpointAndClose()

        // End-to-end router regression B:
        // "I'll email vendors to confirm the order so we don't miss the deadline"
        // -> retains "Email vendors to confirm the order" and "Email vendors to confirm orders", drops "Miss the deadline"
        let pathsB = makeIsolatedPaths(name: "Round11ConfirmOrderPurpose")
        let storeB = MemoryStore(paths: pathsB)
        let snapB = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Vendor Order Confirmation",
            text: "\(confirmSentence).",
            distilledText: nil,
            date: now.addingTimeInterval(60)
        ))
        _ = try await storeB.upsertSource(snapB.buildIndexedPayload())
        try await storeB.markReconciled(at: now.addingTimeInterval(60))
        let controlB = try await storeB.controlState()
        let reqB = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapB, workspaceGeneration: controlB.workspaceGeneration))

        let routerB = MemoryExtractionRouter(
            store: storeB,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email vendors to confirm the order", "quote": "\(confirmSentence).", "owner": "self", "negated": false},
                        {"text": "Email vendors to confirm orders", "quote": "\(confirmSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(confirmSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcomeB = await routerB.extractAndCommit(reqB)
        guard case .enriched(_, _, let statsB) = outcomeB else {
            return XCTFail("Expected enriched outcome, got \(outcomeB)")
        }
        XCTAssertEqual(statsB.verifiedClaims, 2)
        XCTAssertEqual(statsB.droppedNegatedCommitments, 1)

        let queryB = MemoryQueryService(paths: pathsB)
        let textsB = Set(queryB.listCommitments().commitments.map(\.text))
        XCTAssertEqual(textsB, ["Email vendors to confirm the order", "Email vendors to confirm orders"])

        MemoryQueryService.evictCachedReader(for: pathsB)
        await storeB.checkpointAndClose()
    }

    /// Round 11 P1 #2: Compound noun-modifier coordinations (`"database backup and restore procedures"`,
    /// `"the backup and restore procedures"`, `"Stripe billing and refund policies"`,
    /// `"setup and install docs"`, `"sync and export settings"`) MUST be excluded from
    /// `extractParentPredicateVerbs` even when the subordinate only negates an unrelated verb (`"miss"`),
    /// while genuine coordinated VPs (`"email vendors and notify clients"`, `"email Alice and notify clients"`,
    /// `"email the team and notify clients"`) continue to retain `"Notify clients"`.
    func testCompoundNounModifierCoordinationExcludedFromParentPredicateVerbsWhileVPCoordinationRetained() async throws {
        // 1. Primary Round 11 P1 #2 regression (subordinate negates "miss", NOT "restore")
        let backupDeadlineSentence = "I'll document database backup and restore procedures so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore the database",
                quote: backupDeadlineSentence,
                enclosingClause: backupDeadlineSentence,
                explicitNegated: false
            ),
            "'Restore the database' MUST be dropped: 'restore' in 'database backup and restore procedures' is a compound noun modifier, not a parent predicate verb"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Document and restore the database",
                quote: backupDeadlineSentence,
                enclosingClause: backupDeadlineSentence,
                explicitNegated: false
            ),
            "Smuggled 'Document and restore the database' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Document database backup and restore procedures",
                quote: backupDeadlineSentence,
                enclosingClause: backupDeadlineSentence,
                explicitNegated: false
            ),
            "'Document database backup and restore procedures' MUST be retained"
        )

        // 2. Determiner-headed and bare compound noun-modifier coordinations with unrelated subordinate negation
        let compoundCases: [(sentence: String, keep: String, drop: String)] = [
            (
                "I'll document the backup and restore procedures so we don't miss the deadline",
                "Document the backup and restore procedures",
                "Restore backups"
            ),
            (
                "I'll document the backup and restore procedures so we don't miss the deadline",
                "Document the backup and restore procedures",
                "Restore the database"
            ),
            (
                "I'll update Stripe billing and refund policies so we don't miss the deadline",
                "Update Stripe billing and refund policies",
                "Refund the invoice"
            ),
            (
                "I'll write setup and install docs so we don't miss the deadline",
                "Write setup and install docs",
                "Install the docs"
            ),
            (
                "I'll review sync and export settings so we don't miss the deadline",
                "Review sync and export settings",
                "Export settings"
            ),
            (
                "I'll document database backup and restore so we don't miss the deadline",
                "Document database backup and restore",
                "Restore the database"
            ),
        ]
        for item in compoundCases {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: item.drop,
                    quote: item.sentence,
                    enclosingClause: item.sentence,
                    explicitNegated: false
                ),
                "Expected '\(item.drop)' rejected for: \(item.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: item.keep,
                    quote: item.sentence,
                    enclosingClause: item.sentence,
                    explicitNegated: false
                ),
                "Expected '\(item.keep)' retained for: \(item.sentence)"
            )
        }

        // 3. Genuine VP coordinations with bare plural, proper-name, and determiner-headed objects MUST remain retained
        let vpCases = [
            "I'll email vendors and notify clients so we don't miss the deadline",
            "I'll email Alice and notify clients so we don't miss the deadline",
            "I'll email the team and notify clients so we don't miss the deadline",
        ]
        for sentence in vpCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Notify clients",
                    quote: sentence,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Notify clients' MUST be retained for VP coordination: \(sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: sentence,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'Miss the deadline' MUST be dropped for: \(sentence)"
            )
        }

        // End-to-end router regression:
        // "I'll document database backup and restore procedures so we don't miss the deadline"
        // -> drops "Restore the database" and stores ONLY "Document database backup and restore procedures"!
        let now = Date(timeIntervalSince1970: 1_764_770_000)
        let paths = makeIsolatedPaths(name: "Round11DatabaseBackupRestoreDeadline")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Database Runbook Deadline",
            text: "\(backupDeadlineSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Restore the database", "quote": "\(backupDeadlineSentence).", "owner": "self", "negated": false},
                        {"text": "Document database backup and restore procedures", "quote": "\(backupDeadlineSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Document database backup and restore procedures")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 12 P1 #1: Purpose infinitives (`to <X>`) in `parentClause` MUST ONLY authorize
    /// secondary purpose actions in a claim and NEVER a standalone primary or coordinated-main
    /// claim action.
    func testPurposeInfinitiveOnlyAuthorizesSecondaryClaimActionNeverStandalonePrimary() async throws {
        // 1. "I'll send a notice to support staff so we don't miss the deadline"
        let supportNoticeSentence = "I'll send a notice to support staff so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Support staff",
                quote: supportNoticeSentence,
                enclosingClause: supportNoticeSentence,
                explicitNegated: false
            ),
            "Standalone primary claim 'Support staff' MUST be rejected: 'to support staff' cannot authorize a primary action"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "To support staff",
                quote: supportNoticeSentence,
                enclosingClause: supportNoticeSentence,
                explicitNegated: false
            ),
            "Standalone 'To support staff' MUST be rejected"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Send a notice and support staff",
                quote: supportNoticeSentence,
                enclosingClause: supportNoticeSentence,
                explicitNegated: false
            ),
            "Promoted coordinated main claim 'Send a notice and support staff' MUST be rejected"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Send a notice to support staff",
                quote: supportNoticeSentence,
                enclosingClause: supportNoticeSentence,
                explicitNegated: false
            ),
            "'Send a notice to support staff' MUST be retained (primary 'send' in main predicates, secondary 'support' in purpose infinitives)"
        )

        // 2. "I'll email vendors to confirm the order so we don't miss the deadline"
        let confirmOrderSentence = "I'll email vendors to confirm the order so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to confirm the order",
                quote: confirmOrderSentence,
                enclosingClause: confirmOrderSentence,
                explicitNegated: false
            ),
            "'Email vendors to confirm the order' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Confirm the order",
                quote: confirmOrderSentence,
                enclosingClause: confirmOrderSentence,
                explicitNegated: false
            ),
            "Standalone primary claim 'Confirm the order' MUST NOT be promoted from a purpose infinitive"
        )

        // 3. "I'll email vendors so we don't miss the deadline"
        let emailVendorsSentence = "I'll email vendors so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors to delete records",
                quote: emailVendorsSentence,
                enclosingClause: emailVendorsSentence,
                explicitNegated: false
            ),
            "Ungrounded secondary purpose action 'delete' MUST be rejected"
        )

        // End-to-end router regression:
        // "I'll send a notice to support staff so we don't miss the deadline"
        // -> drops "Support staff" (and "Miss the deadline") and stores ONLY "Send a notice to support staff"!
        let now = Date(timeIntervalSince1970: 1_764_775_000)
        let paths = makeIsolatedPaths(name: "Round12SupportStaffPurposeSeparation")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Support Staff Notice",
            text: "\(supportNoticeSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Support staff", "quote": "\(supportNoticeSentence).", "owner": "self", "negated": false},
                        {"text": "Send a notice to support staff", "quote": "\(supportNoticeSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let items = query.listCommitments().commitments
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.text, "Send a notice to support staff")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Round 12 P1 #2: Require genuine evidence of shared noun modification before suppressing a
    /// coordinated verb after `and`, so `"I'll email the team and file reports so we don't miss
    /// the deadline"` retains `"File reports"` (and `"Email the team"`), while compound noun-modifier
    /// coordinations (`"database backup and restore procedures"`, `"the backup and restore procedures"`)
    /// continue to drop `"Restore the database"` / `"Restore procedures"` / `"Restore backups"`.
    func testSharedNounModifierEvidencePreservesEmailTeamAndFileReportsWhileDroppingCompoundModifierClaims() async throws {
        // 1. "I'll email the team and file reports so we don't miss the deadline"
        let fileReportsSentence = "I'll email the team and file reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "File reports",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "'File reports' MUST be retained: 'the team' is an independent VP object, not a shared noun modifier"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the team",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "'Email the team' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "File the team",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "Defense-in-depth: coordinated verb 'file' with its own post-'and' object 'reports' MUST reject pre-'and'-only object 'the team'"
        )

        // 2. "I'll email vendors and notify clients so we don't miss the deadline"
        let notifyClientsSentence = "I'll email vendors and notify clients so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Notify clients",
                quote: notifyClientsSentence,
                enclosingClause: notifyClientsSentence,
                explicitNegated: false
            ),
            "'Notify clients' MUST remain retained"
        )

        // 3. "I'll document database backup and restore procedures so we don't miss the deadline"
        let dbBackupSentence = "I'll document database backup and restore procedures so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore the database",
                quote: dbBackupSentence,
                enclosingClause: dbBackupSentence,
                explicitNegated: false
            ),
            "'Restore the database' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Document database backup and restore procedures",
                quote: dbBackupSentence,
                enclosingClause: dbBackupSentence,
                explicitNegated: false
            ),
            "'Document database backup and restore procedures' MUST be retained"
        )

        // 4. "I'll document the backup and restore procedures so we don't miss the deadline"
        let detBackupSentence = "I'll document the backup and restore procedures so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore procedures",
                quote: detBackupSentence,
                enclosingClause: detBackupSentence,
                explicitNegated: false
            ),
            "'Restore procedures' MUST be dropped"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore backups",
                quote: detBackupSentence,
                enclosingClause: detBackupSentence,
                explicitNegated: false
            ),
            "'Restore backups' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Document the backup and restore procedures",
                quote: detBackupSentence,
                enclosingClause: detBackupSentence,
                explicitNegated: false
            ),
            "'Document the backup and restore procedures' MUST be retained"
        )

        // End-to-end router regression:
        // "I'll email the team and file reports so we don't miss the deadline"
        // -> retains BOTH "Email the team" and "File reports", drops "Miss the deadline"!
        let now = Date(timeIntervalSince1970: 1_764_780_000)
        let paths = makeIsolatedPaths(name: "Round12EmailTeamAndFileReports")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Team Update and Reports",
            text: "\(fileReportsSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Email the team", "quote": "\(fileReportsSentence).", "owner": "self", "negated": false},
                        {"text": "File reports", "quote": "\(fileReportsSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(fileReportsSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 2)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let texts = Set(query.listCommitments().commitments.map(\.text))
        XCTAssertEqual(texts, ["Email the team", "File reports"])

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    func testRound13SharedArtifactHeadNounDropsFalseRestoreLogsWhilePreservingFileReports() async throws {
        // 1. "I'll compare the backup and restore logs side by side so we don't miss the deadline"
        //    -> drops "Restore logs" (and "Miss the deadline"), retains "Compare the backup and restore logs side by side".
        let logsSentence = "I'll compare the backup and restore logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore logs",
                quote: logsSentence,
                enclosingClause: logsSentence,
                explicitNegated: false
            ),
            "'Restore logs' MUST be dropped because 'backup and restore logs' is a coordinated noun-modifier phrase"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: logsSentence,
                enclosingClause: logsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the backup and restore logs side by side",
                quote: logsSentence,
                enclosingClause: logsSentence,
                explicitNegated: false
            ),
            "'Compare the backup and restore logs side by side' MUST be retained"
        )

        // 2. "I'll compare the backup and restore reports so we don't miss the deadline"
        //    -> drops "Restore reports", retains "Compare the backup and restore reports".
        let reportsSentence = "I'll compare the backup and restore reports so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore reports",
                quote: reportsSentence,
                enclosingClause: reportsSentence,
                explicitNegated: false
            ),
            "'Restore reports' MUST be dropped because 'backup and restore reports' is a coordinated noun-modifier phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the backup and restore reports",
                quote: reportsSentence,
                enclosingClause: reportsSentence,
                explicitNegated: false
            ),
            "'Compare the backup and restore reports' MUST be retained"
        )

        // 3. "I'll email the team and file reports so we don't miss the deadline"
        //    -> STILL retains "File reports" because "team" is outside compoundNounCoordinationModifiers.
        let fileReportsSentence = "I'll email the team and file reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "File reports",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "'File reports' MUST still be retained when preceded by non-modifier 'team'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the team",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "'Email the team' MUST still be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: fileReportsSentence,
                enclosingClause: fileReportsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // End-to-end router regression:
        // "I'll compare the backup and restore logs side by side so we don't miss the deadline"
        // -> drops "Restore logs" (and "Miss the deadline") and stores ONLY
        //    "Compare the backup and restore logs side by side".
        let now = Date(timeIntervalSince1970: 1_764_781_000)
        let paths = makeIsolatedPaths(name: "Round13CompareBackupAndRestoreLogs")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Backup and Restore Log Comparison",
            text: "\(logsSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Compare the backup and restore logs side by side", "quote": "\(logsSentence).", "owner": "self", "negated": false},
                        {"text": "Restore logs", "quote": "\(logsSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(logsSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 1)
        XCTAssertEqual(stats.droppedNegatedCommitments, 2)

        let query = MemoryQueryService(paths: paths)
        let texts = Set(query.listCommitments().commitments.map(\.text))
        XCTAssertEqual(texts, ["Compare the backup and restore logs side by side"])

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    func testRound14AuditAndSubmitReportsRetainsSecondCommitmentWhileRestoreLogsStillDrops() async throws {
        // 1. "I'll finish the audit and submit reports so we don't miss the deadline"
        //    -> retains "Submit reports" and "Finish the audit", drops "Miss the deadline".
        //    "audit" is in compoundNounCoordinationModifiers and "reports" is in
        //    compoundNounCoordinationHeads, but "submit" is NOT a compound noun modifier.
        let submitReportsSentence = "I'll finish the audit and submit reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Submit reports",
                quote: submitReportsSentence,
                enclosingClause: submitReportsSentence,
                explicitNegated: false
            ),
            "'Submit reports' MUST be retained because 'submit' is a transitive verb, not a compound noun modifier"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Finish the audit",
                quote: submitReportsSentence,
                enclosingClause: submitReportsSentence,
                explicitNegated: false
            ),
            "'Finish the audit' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: submitReportsSentence,
                enclosingClause: submitReportsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // 2. Confirm "I'll compare the backup and restore logs side by side so we don't miss the deadline"
        //    STILL drops "Restore logs" (and "Miss the deadline") and retains
        //    "Compare the backup and restore logs side by side".
        let logsSentence = "I'll compare the backup and restore logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Restore logs",
                quote: logsSentence,
                enclosingClause: logsSentence,
                explicitNegated: false
            ),
            "'Restore logs' MUST still be dropped because both 'backup' and 'restore' are compound noun modifiers"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the backup and restore logs side by side",
                quote: logsSentence,
                enclosingClause: logsSentence,
                explicitNegated: false
            ),
            "'Compare the backup and restore logs side by side' MUST still be retained"
        )

        // 3. Round 15 regression: "I'll compare the backup and download logs side by side so we don't miss the deadline"
        //    -> drops "Download logs" and "Miss the deadline", retains ONLY
        //    "Compare the backup and download logs side by side".
        let downloadLogsSentence = "I'll compare the backup and download logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: downloadLogsSentence,
                enclosingClause: downloadLogsSentence,
                explicitNegated: false
            ),
            "'Download logs' MUST be dropped when 'backup and download logs' is the binary object of 'compare'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: downloadLogsSentence,
                enclosingClause: downloadLogsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the backup and download logs side by side",
                quote: downloadLogsSentence,
                enclosingClause: downloadLogsSentence,
                explicitNegated: false
            ),
            "'Compare the backup and download logs side by side' MUST be retained"
        )

        // 4. Structural binary-comparison guard with words outside compoundNounCoordinationModifiers:
        //    - "I'll compare the alpha and beta logs side by side so we don't miss the deadline"
        //    - "I'll contrast the staging and stream logs so we don't miss the deadline"
        //    - "I'll cross-check the alpha and beta logs so we don't miss the deadline"
        let alphaBetaSentence = "I'll compare the alpha and beta logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Beta logs",
                quote: alphaBetaSentence,
                enclosingClause: alphaBetaSentence,
                explicitNegated: false
            ),
            "'Beta logs' MUST be dropped by the structural binary-comparison guard even though 'alpha'/'beta' are unlisted"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the alpha and beta logs side by side",
                quote: alphaBetaSentence,
                enclosingClause: alphaBetaSentence,
                explicitNegated: false
            ),
            "'Compare the alpha and beta logs side by side' MUST be retained"
        )

        let contrastStreamSentence = "I'll contrast the staging and stream logs so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Stream logs",
                quote: contrastStreamSentence,
                enclosingClause: contrastStreamSentence,
                explicitNegated: false
            ),
            "'Stream logs' MUST be dropped by the structural binary-comparison guard for 'contrast'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Contrast the staging and stream logs",
                quote: contrastStreamSentence,
                enclosingClause: contrastStreamSentence,
                explicitNegated: false
            ),
            "'Contrast the staging and stream logs' MUST be retained"
        )

        let crossCheckSentence = "I'll cross-check the alpha and beta logs so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Beta logs",
                quote: crossCheckSentence,
                enclosingClause: crossCheckSentence,
                explicitNegated: false
            ),
            "'Beta logs' MUST be dropped by the structural binary-comparison guard for hyphenated 'cross-check'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the alpha and beta logs",
                quote: crossCheckSentence,
                enclosingClause: crossCheckSentence,
                explicitNegated: false
            ),
            "'Cross-check the alpha and beta logs' MUST be retained"
        )

        // 5. Explicit second clause after a binary comparison still retains its direct commitment:
        //    "I'll compare the backup and download logs side by side, and I'll submit reports so we don't miss the deadline"
        let compareAndSubmitSentence = "I'll compare the backup and download logs side by side, and I'll submit reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Submit reports",
                quote: compareAndSubmitSentence,
                enclosingClause: compareAndSubmitSentence,
                explicitNegated: false
            ),
            "'Submit reports' MUST be retained via directSpeakerCommittedVerbs after ', and I'll'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the backup and download logs side by side",
                quote: compareAndSubmitSentence,
                enclosingClause: compareAndSubmitSentence,
                explicitNegated: false
            ),
            "'Compare the backup and download logs side by side' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: compareAndSubmitSentence,
                enclosingClause: compareAndSubmitSentence,
                explicitNegated: false
            ),
            "'Download logs' MUST still be dropped even when followed by ', and I'll submit reports'"
        )

        // End-to-end router regression 1:
        // "I'll finish the audit and submit reports so we don't miss the deadline"
        // -> retains BOTH "Finish the audit" and "Submit reports", drops "Miss the deadline".
        let now = Date(timeIntervalSince1970: 1_764_782_000)
        let paths = makeIsolatedPaths(name: "Round14FinishAuditAndSubmitReports")
        let store = MemoryStore(paths: paths)
        let snap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Audit Completion and Report Submission",
            text: "\(submitReportsSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await store.upsertSource(snap.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let req = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration))

        let router = MemoryExtractionRouter(
            store: store,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Finish the audit", "quote": "\(submitReportsSentence).", "owner": "self", "negated": false},
                        {"text": "Submit reports", "quote": "\(submitReportsSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(submitReportsSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let outcome = await router.extractAndCommit(req)
        guard case .enriched(_, _, let stats) = outcome else {
            return XCTFail("Expected enriched outcome, got \(outcome)")
        }
        XCTAssertEqual(stats.verifiedClaims, 2)
        XCTAssertEqual(stats.droppedNegatedCommitments, 1)

        let query = MemoryQueryService(paths: paths)
        let texts = Set(query.listCommitments().commitments.map(\.text))
        XCTAssertEqual(texts, ["Finish the audit", "Submit reports"])

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()

        // End-to-end router regression 2:
        // "I'll compare the backup and download logs side by side so we don't miss the deadline"
        // -> drops "Download logs" and "Miss the deadline", stores ONLY
        //    "Compare the backup and download logs side by side".
        let downloadPaths = makeIsolatedPaths(name: "Round15CompareBackupAndDownloadLogs")
        let downloadStore = MemoryStore(paths: downloadPaths)
        let downloadSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Backup and Download Log Comparison",
            text: "\(downloadLogsSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await downloadStore.upsertSource(downloadSnap.buildIndexedPayload())
        try await downloadStore.markReconciled(at: now)
        let downloadControl = try await downloadStore.controlState()
        let downloadReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: downloadSnap, workspaceGeneration: downloadControl.workspaceGeneration)
        )

        let downloadRouter = MemoryExtractionRouter(
            store: downloadStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Compare the backup and download logs side by side", "quote": "\(downloadLogsSentence).", "owner": "self", "negated": false},
                        {"text": "Download logs", "quote": "\(downloadLogsSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(downloadLogsSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let downloadOutcome = await downloadRouter.extractAndCommit(downloadReq)
        guard case .enriched(_, _, let downloadStats) = downloadOutcome else {
            return XCTFail("Expected enriched outcome, got \(downloadOutcome)")
        }
        XCTAssertEqual(downloadStats.verifiedClaims, 1)
        XCTAssertEqual(downloadStats.droppedNegatedCommitments, 2)

        let downloadQuery = MemoryQueryService(paths: downloadPaths)
        let downloadTexts = Set(downloadQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(downloadTexts, ["Compare the backup and download logs side by side"])

        MemoryQueryService.evictCachedReader(for: downloadPaths)
        await downloadStore.checkpointAndClose()
    }

    /// Round 16 regressions:
    /// 1. Reverting `"download"` (and siblings) from `compoundNounCoordinationModifiers` ensures
    ///    `"I'll finish the audit and download logs so we don't miss the deadline"` retains BOTH
    ///    `"Finish the audit"` and `"Download logs"` while dropping `"Miss the deadline"`.
    /// 2. Restricting `binaryComparisonVerbs` to pure comparison predicates (removing single-object-
    ///    capable verbs such as `"reconcile"`) and requiring either a `compoundNounCoordinationHeads`
    ///    head or an explicit comparison cue (and rejecting unambiguous transitive verbs like
    ///    `"submit"` without a comparison cue) ensures
    ///    `"I'll reconcile the ledger and submit reports so we don't miss the deadline"` retains BOTH
    ///    `"Reconcile the ledger"` and `"Submit reports"` while dropping `"Miss the deadline"`.
    /// 3. `"I'll compare the backup and download logs side by side so we don't miss the deadline"`
    ///    still drops `"Download logs"` and `"Miss the deadline"` and stores ONLY
    ///    `"Compare the backup and download logs side by side"`.
    func testRound16BinaryComparisonTighteningAndDownloadLogsRegressions() async throws {
        // 1. Unit regression: "I'll reconcile the ledger and submit reports so we don't miss the deadline"
        let reconcileSentence = "I'll reconcile the ledger and submit reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Reconcile the ledger",
                quote: reconcileSentence,
                enclosingClause: reconcileSentence,
                explicitNegated: false
            ),
            "'Reconcile the ledger' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Submit reports",
                quote: reconcileSentence,
                enclosingClause: reconcileSentence,
                explicitNegated: false
            ),
            "'Submit reports' MUST be retained because 'reconcile' is a single-object-capable verb, not a pure binary comparison verb"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: reconcileSentence,
                enclosingClause: reconcileSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // 2. Unit regression: "I'll finish the audit and download logs so we don't miss the deadline"
        let finishDownloadSentence = "I'll finish the audit and download logs so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Finish the audit",
                quote: finishDownloadSentence,
                enclosingClause: finishDownloadSentence,
                explicitNegated: false
            ),
            "'Finish the audit' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: finishDownloadSentence,
                enclosingClause: finishDownloadSentence,
                explicitNegated: false
            ),
            "'Download logs' MUST be retained outside a binary comparison verb once 'download' is removed from compoundNounCoordinationModifiers"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: finishDownloadSentence,
                enclosingClause: finishDownloadSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // 3. Unit guard checks for tightened isCoordinatedInsideBinaryComparisonObject:
        //    - Unambiguous transitive action ('submit') without an explicit comparison cue is retained
        //      even after a pure comparison verb ('cross-check').
        let crossCheckSubmitSentence = "I'll cross-check the ledger and submit reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the ledger",
                quote: crossCheckSubmitSentence,
                enclosingClause: crossCheckSubmitSentence,
                explicitNegated: false
            ),
            "'Cross-check the ledger' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Submit reports",
                quote: crossCheckSubmitSentence,
                enclosingClause: crossCheckSubmitSentence,
                explicitNegated: false
            ),
            "'Submit reports' MUST be retained when no explicit comparison cue is present"
        )
        //    - Non-head noun ('tiers') with explicit comparison cue ('against each other') is still dropped.
        let explicitCueSentence = "I'll compare the alpha and beta tiers against each other so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Beta tiers",
                quote: explicitCueSentence,
                enclosingClause: explicitCueSentence,
                explicitNegated: false
            ),
            "'Beta tiers' MUST be dropped when explicit comparison cue 'against each other' is present"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the alpha and beta tiers against each other",
                quote: explicitCueSentence,
                enclosingClause: explicitCueSentence,
                explicitNegated: false
            ),
            "'Compare the alpha and beta tiers against each other' MUST be retained"
        )

        // 4. Confirm "I'll compare the backup and download logs side by side so we don't miss the deadline"
        //    STILL drops "Download logs" and "Miss the deadline" and retains ONLY
        //    "Compare the backup and download logs side by side".
        let compareDownloadSentence = "I'll compare the backup and download logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: compareDownloadSentence,
                enclosingClause: compareDownloadSentence,
                explicitNegated: false
            ),
            "'Download logs' MUST still be dropped inside a binary comparison object"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareDownloadSentence,
                enclosingClause: compareDownloadSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the backup and download logs side by side",
                quote: compareDownloadSentence,
                enclosingClause: compareDownloadSentence,
                explicitNegated: false
            ),
            "'Compare the backup and download logs side by side' MUST be retained"
        )

        let now = Date(timeIntervalSince1970: 1_764_782_000)

        // End-to-end router regression 1:
        // "I'll reconcile the ledger and submit reports so we don't miss the deadline"
        // -> retains BOTH "Reconcile the ledger" and "Submit reports", drops "Miss the deadline".
        let reconcilePaths = makeIsolatedPaths(name: "Round16ReconcileLedgerAndSubmitReports")
        let reconcileStore = MemoryStore(paths: reconcilePaths)
        let reconcileSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Ledger Reconciliation and Report Submission",
            text: "\(reconcileSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await reconcileStore.upsertSource(reconcileSnap.buildIndexedPayload())
        try await reconcileStore.markReconciled(at: now)
        let reconcileControl = try await reconcileStore.controlState()
        let reconcileReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: reconcileSnap, workspaceGeneration: reconcileControl.workspaceGeneration)
        )

        let reconcileRouter = MemoryExtractionRouter(
            store: reconcileStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Reconcile the ledger", "quote": "\(reconcileSentence).", "owner": "self", "negated": false},
                        {"text": "Submit reports", "quote": "\(reconcileSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(reconcileSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let reconcileOutcome = await reconcileRouter.extractAndCommit(reconcileReq)
        guard case .enriched(_, _, let reconcileStats) = reconcileOutcome else {
            return XCTFail("Expected enriched outcome, got \(reconcileOutcome)")
        }
        XCTAssertEqual(reconcileStats.verifiedClaims, 2)
        XCTAssertEqual(reconcileStats.droppedNegatedCommitments, 1)

        let reconcileQuery = MemoryQueryService(paths: reconcilePaths)
        let reconcileTexts = Set(reconcileQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(reconcileTexts, ["Reconcile the ledger", "Submit reports"])

        MemoryQueryService.evictCachedReader(for: reconcilePaths)
        await reconcileStore.checkpointAndClose()

        // End-to-end router regression 2:
        // "I'll finish the audit and download logs so we don't miss the deadline"
        // -> retains BOTH "Finish the audit" and "Download logs", drops "Miss the deadline".
        let finishDownloadPaths = makeIsolatedPaths(name: "Round16FinishAuditAndDownloadLogs")
        let finishDownloadStore = MemoryStore(paths: finishDownloadPaths)
        let finishDownloadSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Audit Completion and Log Download",
            text: "\(finishDownloadSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await finishDownloadStore.upsertSource(finishDownloadSnap.buildIndexedPayload())
        try await finishDownloadStore.markReconciled(at: now)
        let finishDownloadControl = try await finishDownloadStore.controlState()
        let finishDownloadReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: finishDownloadSnap, workspaceGeneration: finishDownloadControl.workspaceGeneration)
        )

        let finishDownloadRouter = MemoryExtractionRouter(
            store: finishDownloadStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Finish the audit", "quote": "\(finishDownloadSentence).", "owner": "self", "negated": false},
                        {"text": "Download logs", "quote": "\(finishDownloadSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(finishDownloadSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let finishDownloadOutcome = await finishDownloadRouter.extractAndCommit(finishDownloadReq)
        guard case .enriched(_, _, let finishDownloadStats) = finishDownloadOutcome else {
            return XCTFail("Expected enriched outcome, got \(finishDownloadOutcome)")
        }
        XCTAssertEqual(finishDownloadStats.verifiedClaims, 2)
        XCTAssertEqual(finishDownloadStats.droppedNegatedCommitments, 1)

        let finishDownloadQuery = MemoryQueryService(paths: finishDownloadPaths)
        let finishDownloadTexts = Set(finishDownloadQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(finishDownloadTexts, ["Finish the audit", "Download logs"])

        MemoryQueryService.evictCachedReader(for: finishDownloadPaths)
        await finishDownloadStore.checkpointAndClose()
    }

    /// Round 17 regressions:
    /// 1. Pure binary comparison verbs (`compare`, `contrast`, `diff`, `distinguish`, `cross-check`)
    ///    with `<det> <item1> and <cand> <anyNonStopwordNoun>` no longer require `<next>` to appear
    ///    in `compoundNounCoordinationHeads`, so `"I'll compare the upload and download timestamps
    ///    so we don't miss the deadline"` drops `"Download timestamps"` and `"Miss the deadline"`,
    ///    storing ONLY `"Compare the upload and download timestamps"`.
    /// 2. Explicit trailing comparison cues (`"side by side"`, `"against each other"`,
    ///    `"with each other"`) after review/inspection verbs (`review`, `check`, `inspect`, `audit`,
    ///    `examine`, `verify`) AND paired symmetric modifier pairs (`pairedCompoundNounModifiers`,
    ///    e.g. `upload`/`download`) suppress `<cand>` as a shared noun modifier without adding
    ///    `"download"`/`"upload"` unconditionally to `compoundNounCoordinationModifiers`, so
    ///    `"I'll review the upload and download logs side by side so we don't miss the deadline"`
    ///    drops `"Download logs"` and `"Miss the deadline"` and stores ONLY
    ///    `"Review the upload and download logs side by side"`.
    /// 3. `"I'll finish the audit and download logs so we don't miss the deadline"` STILL stores
    ///    BOTH `"Finish the audit"` and `"Download logs"` while dropping `"Miss the deadline"`.
    func testRound17BinaryComparisonAnyNounAndPairedModifierRegressions() async throws {
        // 1. Unit regression: "I'll compare the upload and download timestamps so we don't miss the deadline"
        let compareTimestampsSentence = "I'll compare the upload and download timestamps so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download timestamps",
                quote: compareTimestampsSentence,
                enclosingClause: compareTimestampsSentence,
                explicitNegated: false
            ),
            "'Download timestamps' MUST be dropped when 'the upload and download timestamps' is the binary object of 'compare'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareTimestampsSentence,
                enclosingClause: compareTimestampsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the upload and download timestamps",
                quote: compareTimestampsSentence,
                enclosingClause: compareTimestampsSentence,
                explicitNegated: false
            ),
            "'Compare the upload and download timestamps' MUST be retained"
        )

        // 2. Unit regression: "I'll review the upload and download logs side by side so we don't miss the deadline"
        let reviewLogsSideBySideSentence = "I'll review the upload and download logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: reviewLogsSideBySideSentence,
                enclosingClause: reviewLogsSideBySideSentence,
                explicitNegated: false
            ),
            "'Download logs' MUST be dropped for 'review the upload and download logs side by side'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: reviewLogsSideBySideSentence,
                enclosingClause: reviewLogsSideBySideSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the upload and download logs side by side",
                quote: reviewLogsSideBySideSentence,
                enclosingClause: reviewLogsSideBySideSentence,
                explicitNegated: false
            ),
            "'Review the upload and download logs side by side' MUST be retained"
        )

        // 3. Unit edge-case checks for each mechanism independently:
        //    - Pure comparison verb with non-symmetric modifiers and non-head noun ("timestamps"):
        let compareStagingCanarySentence = "I'll compare the staging and canary timestamps so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Canary timestamps",
                quote: compareStagingCanarySentence,
                enclosingClause: compareStagingCanarySentence,
                explicitNegated: false
            ),
            "'Canary timestamps' MUST be dropped under pure comparison verb 'compare' even when 'timestamps' is not in compoundNounCoordinationHeads"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the staging and canary timestamps",
                quote: compareStagingCanarySentence,
                enclosingClause: compareStagingCanarySentence,
                explicitNegated: false
            ),
            "'Compare the staging and canary timestamps' MUST be retained"
        )

        //    - Inspection verb ('review') + non-symmetric pair ('backup and download') + trailing cue ('side by side'):
        let reviewBackupDownloadSideBySide = "I'll review the backup and download logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: reviewBackupDownloadSideBySide,
                enclosingClause: reviewBackupDownloadSideBySide,
                explicitNegated: false
            ),
            "'Download logs' MUST be dropped when 'review' has explicit trailing cue 'side by side'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Review the backup and download logs side by side",
                quote: reviewBackupDownloadSideBySide,
                enclosingClause: reviewBackupDownloadSideBySide,
                explicitNegated: false
            ),
            "'Review the backup and download logs side by side' MUST be retained"
        )

        //    - Bare symmetric modifier pair ('upload and download timestamps') without comparison verb or trailing cue:
        let bareSymmetricSentence = "I'll audit upload and download timestamps so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download timestamps",
                quote: bareSymmetricSentence,
                enclosingClause: bareSymmetricSentence,
                explicitNegated: false
            ),
            "'Download timestamps' MUST be dropped when '(upload, download)' is a paired symmetric modifier pair"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Audit upload and download timestamps",
                quote: bareSymmetricSentence,
                enclosingClause: bareSymmetricSentence,
                explicitNegated: false
            ),
            "'Audit upload and download timestamps' MUST be retained"
        )

        //    - Unambiguous transitive action verbs ('email', 'file') after pure comparison verb without cue remain retained:
        let crossCheckFileSentence = "I'll cross-check the ledger and file reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "File reports",
                quote: crossCheckFileSentence,
                enclosingClause: crossCheckFileSentence,
                explicitNegated: false
            ),
            "'File reports' MUST be retained because 'file' is an unambiguous transitive action verb"
        )

        // 4. Confirm "I'll finish the audit and download logs so we don't miss the deadline"
        //    STILL retains BOTH "Finish the audit" and "Download logs" while dropping "Miss the deadline".
        let finishDownloadSentence = "I'll finish the audit and download logs so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Finish the audit",
                quote: finishDownloadSentence,
                enclosingClause: finishDownloadSentence,
                explicitNegated: false
            ),
            "'Finish the audit' MUST still be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Download logs",
                quote: finishDownloadSentence,
                enclosingClause: finishDownloadSentence,
                explicitNegated: false
            ),
            "'Download logs' MUST still be retained for 'finish the audit and download logs'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: finishDownloadSentence,
                enclosingClause: finishDownloadSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        let now = Date(timeIntervalSince1970: 1_764_783_000)

        // End-to-end router regression 1:
        // "I'll compare the upload and download timestamps so we don't miss the deadline"
        // -> drops "Download timestamps" and "Miss the deadline", stores ONLY
        //    "Compare the upload and download timestamps".
        let compareTimestampsPaths = makeIsolatedPaths(name: "Round17CompareUploadDownloadTimestamps")
        let compareTimestampsStore = MemoryStore(paths: compareTimestampsPaths)
        let compareTimestampsSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Compare Upload and Download Timestamps",
            text: "\(compareTimestampsSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await compareTimestampsStore.upsertSource(compareTimestampsSnap.buildIndexedPayload())
        try await compareTimestampsStore.markReconciled(at: now)
        let compareTimestampsControl = try await compareTimestampsStore.controlState()
        let compareTimestampsReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: compareTimestampsSnap, workspaceGeneration: compareTimestampsControl.workspaceGeneration)
        )

        let compareTimestampsRouter = MemoryExtractionRouter(
            store: compareTimestampsStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Compare the upload and download timestamps", "quote": "\(compareTimestampsSentence).", "owner": "self", "negated": false},
                        {"text": "Download timestamps", "quote": "\(compareTimestampsSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(compareTimestampsSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let compareTimestampsOutcome = await compareTimestampsRouter.extractAndCommit(compareTimestampsReq)
        guard case .enriched(_, _, let compareTimestampsStats) = compareTimestampsOutcome else {
            return XCTFail("Expected enriched outcome, got \(compareTimestampsOutcome)")
        }
        XCTAssertEqual(compareTimestampsStats.verifiedClaims, 1)
        XCTAssertEqual(compareTimestampsStats.droppedNegatedCommitments, 2)

        let compareTimestampsQuery = MemoryQueryService(paths: compareTimestampsPaths)
        let compareTimestampsTexts = Set(compareTimestampsQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(compareTimestampsTexts, ["Compare the upload and download timestamps"])

        MemoryQueryService.evictCachedReader(for: compareTimestampsPaths)
        await compareTimestampsStore.checkpointAndClose()

        // End-to-end router regression 2:
        // "I'll review the upload and download logs side by side so we don't miss the deadline"
        // -> drops "Download logs" and "Miss the deadline", stores ONLY
        //    "Review the upload and download logs side by side".
        let reviewSideBySidePaths = makeIsolatedPaths(name: "Round17ReviewUploadDownloadLogsSideBySide")
        let reviewSideBySideStore = MemoryStore(paths: reviewSideBySidePaths)
        let reviewSideBySideSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Review Upload and Download Logs Side by Side",
            text: "\(reviewLogsSideBySideSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await reviewSideBySideStore.upsertSource(reviewSideBySideSnap.buildIndexedPayload())
        try await reviewSideBySideStore.markReconciled(at: now)
        let reviewSideBySideControl = try await reviewSideBySideStore.controlState()
        let reviewSideBySideReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: reviewSideBySideSnap, workspaceGeneration: reviewSideBySideControl.workspaceGeneration)
        )

        let reviewSideBySideRouter = MemoryExtractionRouter(
            store: reviewSideBySideStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Review the upload and download logs side by side", "quote": "\(reviewLogsSideBySideSentence).", "owner": "self", "negated": false},
                        {"text": "Download logs", "quote": "\(reviewLogsSideBySideSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(reviewLogsSideBySideSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let reviewSideBySideOutcome = await reviewSideBySideRouter.extractAndCommit(reviewSideBySideReq)
        guard case .enriched(_, _, let reviewSideBySideStats) = reviewSideBySideOutcome else {
            return XCTFail("Expected enriched outcome, got \(reviewSideBySideOutcome)")
        }
        XCTAssertEqual(reviewSideBySideStats.verifiedClaims, 1)
        XCTAssertEqual(reviewSideBySideStats.droppedNegatedCommitments, 2)

        let reviewSideBySideQuery = MemoryQueryService(paths: reviewSideBySidePaths)
        let reviewSideBySideTexts = Set(reviewSideBySideQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(reviewSideBySideTexts, ["Review the upload and download logs side by side"])

        MemoryQueryService.evictCachedReader(for: reviewSideBySidePaths)
        await reviewSideBySideStore.checkpointAndClose()

        // End-to-end router regression 3:
        // Confirm "I'll finish the audit and download logs so we don't miss the deadline"
        // STILL stores BOTH "Finish the audit" and "Download logs" while dropping "Miss the deadline".
        let finishDownloadPaths = makeIsolatedPaths(name: "Round17FinishAuditAndDownloadLogs")
        let finishDownloadStore = MemoryStore(paths: finishDownloadPaths)
        let finishDownloadSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Finish Audit and Download Logs",
            text: "\(finishDownloadSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await finishDownloadStore.upsertSource(finishDownloadSnap.buildIndexedPayload())
        try await finishDownloadStore.markReconciled(at: now)
        let finishDownloadControl = try await finishDownloadStore.controlState()
        let finishDownloadReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: finishDownloadSnap, workspaceGeneration: finishDownloadControl.workspaceGeneration)
        )

        let finishDownloadRouter = MemoryExtractionRouter(
            store: finishDownloadStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Finish the audit", "quote": "\(finishDownloadSentence).", "owner": "self", "negated": false},
                        {"text": "Download logs", "quote": "\(finishDownloadSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(finishDownloadSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let finishDownloadOutcome = await finishDownloadRouter.extractAndCommit(finishDownloadReq)
        guard case .enriched(_, _, let finishDownloadStats) = finishDownloadOutcome else {
            return XCTFail("Expected enriched outcome, got \(finishDownloadOutcome)")
        }
        XCTAssertEqual(finishDownloadStats.verifiedClaims, 2)
        XCTAssertEqual(finishDownloadStats.droppedNegatedCommitments, 1)

        let finishDownloadQuery = MemoryQueryService(paths: finishDownloadPaths)
        let finishDownloadTexts = Set(finishDownloadQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(finishDownloadTexts, ["Finish the audit", "Download logs"])

        MemoryQueryService.evictCachedReader(for: finishDownloadPaths)
        await finishDownloadStore.checkpointAndClose()
    }

    /// Round 18 regressions:
    /// 1. Removing noun-capable words (`"email"`, `"call"`, `"file"`, etc.) from
    ///    `unambiguousTransitiveActionVerbs` and adding `("chat", "email")` + `("alpha", "beta")`
    ///    to `pairedCompoundNounModifiers` ensures
    ///    `"I'll compare the chat and email logs so we don't miss the deadline"` drops `"Email logs"`
    ///    and `"Miss the deadline"`, storing ONLY `"Compare the chat and email logs"`.
    /// 2. Moving `"cross-check"` / `"crosscheck"` out of strict `binaryComparisonVerbs` into
    ///    `trailingComparisonCueGoverningVerbs` ensures single-object-capable `"cross-check"` VPs
    ///    retain coordinated actions:
    ///    - `"I'll cross-check the invoice and pay vendors so we don't miss the deadline"` stores
    ///      BOTH `"Cross-check the invoice"` and `"Pay vendors"`, dropping `"Miss the deadline"`.
    ///    - `"I'll cross-check the ledger and file reports so we don't miss the deadline"` and
    ///      `"I'll email the team and file reports so we don't miss the deadline"` still retain
    ///      `"File reports"`.
    ///    - `"I'll cross-check the alpha and beta logs so we don't miss the deadline"` still drops
    ///      `"Beta logs"` (via `pairedCompoundNounModifiers`), and `"cross-check ... side by side"`
    ///      still drops the second modifier via `trailingComparisonCueGoverningVerbs`.
    func testRound18NounCapableVerbsAndCrossCheckSingleObjectRegressions() async throws {
        // 1. Unit regression: "I'll compare the chat and email logs so we don't miss the deadline"
        let compareChatEmailSentence = "I'll compare the chat and email logs so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: compareChatEmailSentence,
                enclosingClause: compareChatEmailSentence,
                explicitNegated: false
            ),
            "'Email logs' MUST be dropped when 'the chat and email logs' is the binary object of 'compare'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareChatEmailSentence,
                enclosingClause: compareChatEmailSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the chat and email logs",
                quote: compareChatEmailSentence,
                enclosingClause: compareChatEmailSentence,
                explicitNegated: false
            ),
            "'Compare the chat and email logs' MUST be retained"
        )

        // 2. Unit regression: "I'll cross-check the invoice and pay vendors so we don't miss the deadline"
        let crossCheckInvoicePaySentence = "I'll cross-check the invoice and pay vendors so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the invoice",
                quote: crossCheckInvoicePaySentence,
                enclosingClause: crossCheckInvoicePaySentence,
                explicitNegated: false
            ),
            "'Cross-check the invoice' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay vendors",
                quote: crossCheckInvoicePaySentence,
                enclosingClause: crossCheckInvoicePaySentence,
                explicitNegated: false
            ),
            "'Pay vendors' MUST be retained because 'cross-check' is a single-object-capable verb, not a strict binary comparison verb"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckInvoicePaySentence,
                enclosingClause: crossCheckInvoicePaySentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // 3. Confirm "I'll cross-check the ledger and file reports so we don't miss the deadline"
        //    and "I'll email the team and file reports so we don't miss the deadline" still retain "File reports".
        let crossCheckLedgerFileSentence = "I'll cross-check the ledger and file reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the ledger",
                quote: crossCheckLedgerFileSentence,
                enclosingClause: crossCheckLedgerFileSentence,
                explicitNegated: false
            ),
            "'Cross-check the ledger' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "File reports",
                quote: crossCheckLedgerFileSentence,
                enclosingClause: crossCheckLedgerFileSentence,
                explicitNegated: false
            ),
            "'File reports' MUST still be retained after 'cross-check the ledger'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckLedgerFileSentence,
                enclosingClause: crossCheckLedgerFileSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        let emailTeamFileSentence = "I'll email the team and file reports so we don't miss the deadline"
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email the team",
                quote: emailTeamFileSentence,
                enclosingClause: emailTeamFileSentence,
                explicitNegated: false
            ),
            "'Email the team' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "File reports",
                quote: emailTeamFileSentence,
                enclosingClause: emailTeamFileSentence,
                explicitNegated: false
            ),
            "'File reports' MUST still be retained after 'email the team'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: emailTeamFileSentence,
                enclosingClause: emailTeamFileSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be dropped"
        )

        // 4. Confirm cross-check paired modifiers ('alpha'/'beta') and explicit trailing comparison cue ('side by side'):
        let crossCheckAlphaBetaSentence = "I'll cross-check the alpha and beta logs so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Beta logs",
                quote: crossCheckAlphaBetaSentence,
                enclosingClause: crossCheckAlphaBetaSentence,
                explicitNegated: false
            ),
            "'Beta logs' MUST still be dropped via pairedCompoundNounModifiers ('alpha', 'beta')"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the alpha and beta logs",
                quote: crossCheckAlphaBetaSentence,
                enclosingClause: crossCheckAlphaBetaSentence,
                explicitNegated: false
            ),
            "'Cross-check the alpha and beta logs' MUST be retained"
        )

        let crossCheckSideBySideSentence = "I'll cross-check the staging and stream logs side by side so we don't miss the deadline"
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Stream logs",
                quote: crossCheckSideBySideSentence,
                enclosingClause: crossCheckSideBySideSentence,
                explicitNegated: false
            ),
            "'Stream logs' MUST be dropped when hyphenated 'cross-check' has trailing cue 'side by side'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the staging and stream logs side by side",
                quote: crossCheckSideBySideSentence,
                enclosingClause: crossCheckSideBySideSentence,
                explicitNegated: false
            ),
            "'Cross-check the staging and stream logs side by side' MUST be retained"
        )

        let now = Date(timeIntervalSince1970: 1_764_784_000)

        // End-to-end router regression 1:
        // "I'll compare the chat and email logs so we don't miss the deadline"
        // -> drops "Email logs" and "Miss the deadline", stores ONLY
        //    "Compare the chat and email logs".
        let compareChatEmailPaths = makeIsolatedPaths(name: "Round18CompareChatAndEmailLogs")
        let compareChatEmailStore = MemoryStore(paths: compareChatEmailPaths)
        let compareChatEmailSnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Compare Chat and Email Logs",
            text: "\(compareChatEmailSentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await compareChatEmailStore.upsertSource(compareChatEmailSnap.buildIndexedPayload())
        try await compareChatEmailStore.markReconciled(at: now)
        let compareChatEmailControl = try await compareChatEmailStore.controlState()
        let compareChatEmailReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: compareChatEmailSnap, workspaceGeneration: compareChatEmailControl.workspaceGeneration)
        )

        let compareChatEmailRouter = MemoryExtractionRouter(
            store: compareChatEmailStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Compare the chat and email logs", "quote": "\(compareChatEmailSentence).", "owner": "self", "negated": false},
                        {"text": "Email logs", "quote": "\(compareChatEmailSentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(compareChatEmailSentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let compareChatEmailOutcome = await compareChatEmailRouter.extractAndCommit(compareChatEmailReq)
        guard case .enriched(_, _, let compareChatEmailStats) = compareChatEmailOutcome else {
            return XCTFail("Expected enriched outcome, got \(compareChatEmailOutcome)")
        }
        XCTAssertEqual(compareChatEmailStats.verifiedClaims, 1)
        XCTAssertEqual(compareChatEmailStats.droppedNegatedCommitments, 2)

        let compareChatEmailQuery = MemoryQueryService(paths: compareChatEmailPaths)
        let compareChatEmailTexts = Set(compareChatEmailQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(compareChatEmailTexts, ["Compare the chat and email logs"])

        MemoryQueryService.evictCachedReader(for: compareChatEmailPaths)
        await compareChatEmailStore.checkpointAndClose()

        // End-to-end router regression 2:
        // "I'll cross-check the invoice and pay vendors so we don't miss the deadline"
        // -> stores BOTH "Cross-check the invoice" and "Pay vendors", drops "Miss the deadline".
        let crossCheckPayPaths = makeIsolatedPaths(name: "Round18CrossCheckInvoiceAndPayVendors")
        let crossCheckPayStore = MemoryStore(paths: crossCheckPayPaths)
        let crossCheckPaySnap = MemorySourceSnapshot.memo(.init(
            id: UUID(),
            title: "Cross-check Invoice and Pay Vendors",
            text: "\(crossCheckInvoicePaySentence).",
            distilledText: nil,
            date: now
        ))
        _ = try await crossCheckPayStore.upsertSource(crossCheckPaySnap.buildIndexedPayload())
        try await crossCheckPayStore.markReconciled(at: now)
        let crossCheckPayControl = try await crossCheckPayStore.controlState()
        let crossCheckPayReq = try XCTUnwrap(
            MemoryExtractionRequest.from(snapshot: crossCheckPaySnap, workspaceGeneration: crossCheckPayControl.workspaceGeneration)
        )

        let crossCheckPayRouter = MemoryExtractionRouter(
            store: crossCheckPayStore,
            policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
            appleExtractor: AppleIntelligenceMemoryExtractor(
                isAvailable: { true },
                generate: { _, _ in
                    """
                    {
                      "commitments": [
                        {"text": "Cross-check the invoice", "quote": "\(crossCheckInvoicePaySentence).", "owner": "self", "negated": false},
                        {"text": "Pay vendors", "quote": "\(crossCheckInvoicePaySentence).", "owner": "self", "negated": false},
                        {"text": "Miss the deadline", "quote": "\(crossCheckInvoicePaySentence).", "owner": "self", "negated": false}
                      ],
                      "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
                    }
                    """
                }
            )
        )

        let crossCheckPayOutcome = await crossCheckPayRouter.extractAndCommit(crossCheckPayReq)
        guard case .enriched(_, _, let crossCheckPayStats) = crossCheckPayOutcome else {
            return XCTFail("Expected enriched outcome, got \(crossCheckPayOutcome)")
        }
        XCTAssertEqual(crossCheckPayStats.verifiedClaims, 2)
        XCTAssertEqual(crossCheckPayStats.droppedNegatedCommitments, 1)

        let crossCheckPayQuery = MemoryQueryService(paths: crossCheckPayPaths)
        let crossCheckPayTexts = Set(crossCheckPayQuery.listCommitments().commitments.map(\.text))
        XCTAssertEqual(crossCheckPayTexts, ["Cross-check the invoice", "Pay vendors"])

        MemoryQueryService.evictCachedReader(for: crossCheckPayPaths)
        await crossCheckPayStore.checkpointAndClose()
    }

    /// Round 19 regressions:
    /// 1. Reverting global `("chat", "email")` and `("alpha", "beta")` from
    ///    `pairedCompoundNounModifiers` ensures non-comparison verbs retain coordinated actions:
    ///    `"I'll leave the chat and email vendors so we don't miss the deadline."` stores BOTH
    ///    `"Leave the chat"` and `"Email vendors"` while dropping `"Miss the deadline"`.
    /// 2. Reverting `"pay"` and `"complete"` from `unambiguousTransitiveActionVerbs` ensures
    ///    `"I'll compare the leave and pay policies so we don't miss the deadline."` drops
    ///    `"Pay policies"` and `"I'll compare the partial and complete records so we don't miss
    ///    the deadline."` drops `"Complete records"`.
    /// 3. Scoped uncued qualifier handling for `cross-check` inside
    ///    `isCoordinatedInsideBinaryComparisonObject` drops `"Stream logs"` in
    ///    `"I'll cross-check the staging and stream logs so we don't miss the deadline."` and
    ///    `"Beta logs"` in `"I'll cross-check the alpha and beta logs so we don't miss the
    ///    deadline."`, while preserving `"Pay vendors"` in `"I'll cross-check the invoice and pay
    ///    vendors..."` and `"Email testers"` in `"I'll cross-check the alpha and email testers..."`
    ///    and `"I'll test the alpha and email testers..."`.
    func testRound19GlobalPairRevertAndScopedCrossCheckQualifierRegressions() async throws {
        // 1. Round 19 P1 #1: "I'll leave the chat and email vendors so we don't miss the deadline."
        let leaveChatEmailSentence = "I'll leave the chat and email vendors so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Leave the chat",
                quote: leaveChatEmailSentence,
                enclosingClause: leaveChatEmailSentence,
                explicitNegated: false
            ),
            "'Leave the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors",
                quote: leaveChatEmailSentence,
                enclosingClause: leaveChatEmailSentence,
                explicitNegated: false
            ),
            "'Email vendors' MUST be retained under non-comparison verb 'leave'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: leaveChatEmailSentence,
                enclosingClause: leaveChatEmailSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 2. Round 19 P1 #2: "I'll compare the leave and pay policies so we don't miss the deadline."
        let compareLeavePaySentence = "I'll compare the leave and pay policies so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the leave and pay policies",
                quote: compareLeavePaySentence,
                enclosingClause: compareLeavePaySentence,
                explicitNegated: false
            ),
            "'Compare the leave and pay policies' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay policies",
                quote: compareLeavePaySentence,
                enclosingClause: compareLeavePaySentence,
                explicitNegated: false
            ),
            "'Pay policies' MUST be rejected when 'the leave and pay policies' is the binary object of 'compare'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareLeavePaySentence,
                enclosingClause: compareLeavePaySentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 3. Round 19 P1 #3: "I'll cross-check the staging and stream logs so we don't miss the deadline."
        let crossCheckStagingStreamSentence = "I'll cross-check the staging and stream logs so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the staging and stream logs",
                quote: crossCheckStagingStreamSentence,
                enclosingClause: crossCheckStagingStreamSentence,
                explicitNegated: false
            ),
            "'Cross-check the staging and stream logs' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Stream logs",
                quote: crossCheckStagingStreamSentence,
                enclosingClause: crossCheckStagingStreamSentence,
                explicitNegated: false
            ),
            "'Stream logs' MUST be rejected for uncued 'cross-check' with non-standalone qualifier 'staging'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckStagingStreamSentence,
                enclosingClause: crossCheckStagingStreamSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 4. Preserved controls:
        let comparePartialCompleteSentence = "I'll compare the partial and complete records so we don't miss the deadline."
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Complete records",
                quote: comparePartialCompleteSentence,
                enclosingClause: comparePartialCompleteSentence,
                explicitNegated: false
            ),
            "'Complete records' MUST be rejected under 'compare the partial and complete records'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the partial and complete records",
                quote: comparePartialCompleteSentence,
                enclosingClause: comparePartialCompleteSentence,
                explicitNegated: false
            ),
            "'Compare the partial and complete records' MUST be retained"
        )

        let crossCheckInvoicePaySentence = "I'll cross-check the invoice and pay vendors so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the invoice",
                quote: crossCheckInvoicePaySentence,
                enclosingClause: crossCheckInvoicePaySentence,
                explicitNegated: false
            ),
            "'Cross-check the invoice' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay vendors",
                quote: crossCheckInvoicePaySentence,
                enclosingClause: crossCheckInvoicePaySentence,
                explicitNegated: false
            ),
            "'Pay vendors' MUST be retained because 'invoice' is a standalone object, not a non-standalone qualifier"
        )

        let crossCheckAlphaBetaSentence = "I'll cross-check the alpha and beta logs so we don't miss the deadline."
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Beta logs",
                quote: crossCheckAlphaBetaSentence,
                enclosingClause: crossCheckAlphaBetaSentence,
                explicitNegated: false
            ),
            "'Beta logs' MUST be rejected under scoped uncued 'cross-check' alpha/beta handling"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the alpha and beta logs",
                quote: crossCheckAlphaBetaSentence,
                enclosingClause: crossCheckAlphaBetaSentence,
                explicitNegated: false
            ),
            "'Cross-check the alpha and beta logs' MUST be retained"
        )

        let crossCheckAlphaEmailSentence = "I'll cross-check the alpha and email testers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the alpha",
                quote: crossCheckAlphaEmailSentence,
                enclosingClause: crossCheckAlphaEmailSentence,
                explicitNegated: false
            ),
            "'Cross-check the alpha' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email testers",
                quote: crossCheckAlphaEmailSentence,
                enclosingClause: crossCheckAlphaEmailSentence,
                explicitNegated: false
            ),
            "'Email testers' MUST be retained after 'cross-check the alpha'"
        )

        let testAlphaEmailSentence = "I'll test the alpha and email testers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Test the alpha",
                quote: testAlphaEmailSentence,
                enclosingClause: testAlphaEmailSentence,
                explicitNegated: false
            ),
            "'Test the alpha' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email testers",
                quote: testAlphaEmailSentence,
                enclosingClause: testAlphaEmailSentence,
                explicitNegated: false
            ),
            "'Email testers' MUST be retained after 'test the alpha'"
        )

        let compareChatEmailSentence = "I'll compare the chat and email logs so we don't miss the deadline."
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: compareChatEmailSentence,
                enclosingClause: compareChatEmailSentence,
                explicitNegated: false
            ),
            "'Email logs' MUST stay rejected under pure binary comparison verb 'compare'"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the chat and email logs",
                quote: compareChatEmailSentence,
                enclosingClause: compareChatEmailSentence,
                explicitNegated: false
            ),
            "'Compare the chat and email logs' MUST stay retained"
        )

        // End-to-end router regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_785_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round19LeaveChatAndEmailVendors",
            title: "Leave Chat and Email Vendors",
            sentence: leaveChatEmailSentence,
            proposed: ["Leave the chat", "Email vendors", "Miss the deadline"],
            expectedStored: ["Leave the chat", "Email vendors"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round19CompareLeaveAndPayPolicies",
            title: "Compare Leave and Pay Policies",
            sentence: compareLeavePaySentence,
            proposed: ["Compare the leave and pay policies", "Pay policies", "Miss the deadline"],
            expectedStored: ["Compare the leave and pay policies"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round19CrossCheckStagingAndStreamLogs",
            title: "Cross-check Staging and Stream Logs",
            sentence: crossCheckStagingStreamSentence,
            proposed: ["Cross-check the staging and stream logs", "Stream logs", "Miss the deadline"],
            expectedStored: ["Cross-check the staging and stream logs"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round19ComparePartialAndCompleteRecords",
            title: "Compare Partial and Complete Records",
            sentence: comparePartialCompleteSentence,
            proposed: ["Compare the partial and complete records", "Complete records", "Miss the deadline"],
            expectedStored: ["Compare the partial and complete records"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round19CrossCheckInvoiceAndPayVendors",
            title: "Cross-check Invoice and Pay Vendors",
            sentence: crossCheckInvoicePaySentence,
            proposed: ["Cross-check the invoice", "Pay vendors", "Miss the deadline"],
            expectedStored: ["Cross-check the invoice", "Pay vendors"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round19CrossCheckAlphaAndBetaLogs",
            title: "Cross-check Alpha and Beta Logs",
            sentence: crossCheckAlphaBetaSentence,
            proposed: ["Cross-check the alpha and beta logs", "Beta logs", "Miss the deadline"],
            expectedStored: ["Cross-check the alpha and beta logs"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round19CrossCheckAlphaAndEmailTesters",
            title: "Cross-check Alpha and Email Testers",
            sentence: crossCheckAlphaEmailSentence,
            proposed: ["Cross-check the alpha", "Email testers", "Miss the deadline"],
            expectedStored: ["Cross-check the alpha", "Email testers"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round19CompareChatAndEmailLogs",
            title: "Compare Chat and Email Logs",
            sentence: compareChatEmailSentence,
            proposed: ["Compare the chat and email logs", "Email logs", "Miss the deadline"],
            expectedStored: ["Compare the chat and email logs"],
            expectedDropped: 2
        )
    }

    /// Round 20 regressions:
    /// 1. Head-noun-gated `("chat", "email")` / `("email", "chat")` handling inside uncued
    ///    `cross-check` object coordinations suppresses `"Email logs"` in
    ///    `"I'll cross-check the chat and email logs so we don't miss the deadline."`, while
    ///    retaining `"Email vendors"` in `"I'll cross-check the chat and email vendors..."`
    ///    (`vendors` is not in `compoundNounCoordinationHeads`) and
    ///    `"I'll leave the chat and email vendors..."` (`leave` is not `cross-check`).
    /// 2. Direct-object-gated `"pay"` handling (`payDirectObjectTargets`) inside uncued pure
    ///    binary comparison clauses retains `"Pay vendors"` and `"Pay invoices"` in
    ///    `"I'll compare the pricing and pay vendors..."` / `"I'll compare the pricing and pay
    ///    invoices..."`, while keeping `"pay"` out of `unambiguousTransitiveActionVerbs` so
    ///    `"I'll compare the leave and pay policies..."` and
    ///    `"I'll compare the leave and pay rates..."` continue to drop `"Pay policies"` /
    ///    `"Pay rates"`.
    func testRound20CrossCheckChatEmailLogsAndComparePayVendorsRegressions() async throws {
        // 1. Round 20 P1 #1: "I'll cross-check the chat and email logs so we don't miss the deadline."
        let crossCheckChatEmailLogsSentence = "I'll cross-check the chat and email logs so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs",
                quote: crossCheckChatEmailLogsSentence,
                enclosingClause: crossCheckChatEmailLogsSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: crossCheckChatEmailLogsSentence,
                enclosingClause: crossCheckChatEmailLogsSentence,
                explicitNegated: false
            ),
            "'Email logs' MUST be rejected under uncued 'cross-check' with head noun 'logs'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckChatEmailLogsSentence,
                enclosingClause: crossCheckChatEmailLogsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 2. Round 20 P1 #2: "I'll compare the pricing and pay vendors so we don't miss the deadline."
        let comparePricingPayVendorsSentence = "I'll compare the pricing and pay vendors so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the pricing",
                quote: comparePricingPayVendorsSentence,
                enclosingClause: comparePricingPayVendorsSentence,
                explicitNegated: false
            ),
            "'Compare the pricing' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay vendors",
                quote: comparePricingPayVendorsSentence,
                enclosingClause: comparePricingPayVendorsSentence,
                explicitNegated: false
            ),
            "'Pay vendors' MUST be retained because 'vendors' is in payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: comparePricingPayVendorsSentence,
                enclosingClause: comparePricingPayVendorsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 3. Controls preserved:
        let crossCheckChatEmailVendorsSentence = "I'll cross-check the chat and email vendors so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: crossCheckChatEmailVendorsSentence,
                enclosingClause: crossCheckChatEmailVendorsSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors",
                quote: crossCheckChatEmailVendorsSentence,
                enclosingClause: crossCheckChatEmailVendorsSentence,
                explicitNegated: false
            ),
            "'Email vendors' MUST be retained because 'vendors' is not in compoundNounCoordinationHeads"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckChatEmailVendorsSentence,
                enclosingClause: crossCheckChatEmailVendorsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let leaveChatEmailVendorsSentence = "I'll leave the chat and email vendors so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Leave the chat",
                quote: leaveChatEmailVendorsSentence,
                enclosingClause: leaveChatEmailVendorsSentence,
                explicitNegated: false
            ),
            "'Leave the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email vendors",
                quote: leaveChatEmailVendorsSentence,
                enclosingClause: leaveChatEmailVendorsSentence,
                explicitNegated: false
            ),
            "'Email vendors' MUST be retained under non-comparison verb 'leave'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: leaveChatEmailVendorsSentence,
                enclosingClause: leaveChatEmailVendorsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let compareLeavePayPoliciesSentence = "I'll compare the leave and pay policies so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the leave and pay policies",
                quote: compareLeavePayPoliciesSentence,
                enclosingClause: compareLeavePayPoliciesSentence,
                explicitNegated: false
            ),
            "'Compare the leave and pay policies' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay policies",
                quote: compareLeavePayPoliciesSentence,
                enclosingClause: compareLeavePayPoliciesSentence,
                explicitNegated: false
            ),
            "'Pay policies' MUST stay rejected because 'policies' is not in payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareLeavePayPoliciesSentence,
                enclosingClause: compareLeavePayPoliciesSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let compareLeavePayRatesSentence = "I'll compare the leave and pay rates so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the leave and pay rates",
                quote: compareLeavePayRatesSentence,
                enclosingClause: compareLeavePayRatesSentence,
                explicitNegated: false
            ),
            "'Compare the leave and pay rates' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay rates",
                quote: compareLeavePayRatesSentence,
                enclosingClause: compareLeavePayRatesSentence,
                explicitNegated: false
            ),
            "'Pay rates' MUST be rejected because 'rates' is not in payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareLeavePayRatesSentence,
                enclosingClause: compareLeavePayRatesSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let comparePricingPayInvoicesSentence = "I'll compare the pricing and pay invoices so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the pricing",
                quote: comparePricingPayInvoicesSentence,
                enclosingClause: comparePricingPayInvoicesSentence,
                explicitNegated: false
            ),
            "'Compare the pricing' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay invoices",
                quote: comparePricingPayInvoicesSentence,
                enclosingClause: comparePricingPayInvoicesSentence,
                explicitNegated: false
            ),
            "'Pay invoices' MUST be retained because 'invoices' is in payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: comparePricingPayInvoicesSentence,
                enclosingClause: comparePricingPayInvoicesSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // End-to-end router regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_786_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round20CrossCheckChatAndEmailLogs",
            title: "Cross-check Chat and Email Logs",
            sentence: crossCheckChatEmailLogsSentence,
            proposed: ["Cross-check the chat and email logs", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round20ComparePricingAndPayVendors",
            title: "Compare Pricing and Pay Vendors",
            sentence: comparePricingPayVendorsSentence,
            proposed: ["Compare the pricing", "Pay vendors", "Miss the deadline"],
            expectedStored: ["Compare the pricing", "Pay vendors"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round20CrossCheckChatAndEmailVendors",
            title: "Cross-check Chat and Email Vendors",
            sentence: crossCheckChatEmailVendorsSentence,
            proposed: ["Cross-check the chat", "Email vendors", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email vendors"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round20LeaveChatAndEmailVendors",
            title: "Leave Chat and Email Vendors",
            sentence: leaveChatEmailVendorsSentence,
            proposed: ["Leave the chat", "Email vendors", "Miss the deadline"],
            expectedStored: ["Leave the chat", "Email vendors"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round20CompareLeaveAndPayPolicies",
            title: "Compare Leave and Pay Policies",
            sentence: compareLeavePayPoliciesSentence,
            proposed: ["Compare the leave and pay policies", "Pay policies", "Miss the deadline"],
            expectedStored: ["Compare the leave and pay policies"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round20CompareLeaveAndPayRates",
            title: "Compare Leave and Pay Rates",
            sentence: compareLeavePayRatesSentence,
            proposed: ["Compare the leave and pay rates", "Pay rates", "Miss the deadline"],
            expectedStored: ["Compare the leave and pay rates"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round20ComparePricingAndPayInvoices",
            title: "Compare Pricing and Pay Invoices",
            sentence: comparePricingPayInvoicesSentence,
            proposed: ["Compare the pricing", "Pay invoices", "Miss the deadline"],
            expectedStored: ["Compare the pricing", "Pay invoices"],
            expectedDropped: 1
        )
    }

    /// Round 21 regressions:
    /// 1. Following recipient `"to <recipient>"` guard (`hasFollowingRecipientToPhrase`) on the
    ///    uncued `cross-check` `("chat", "email")` branch retains `"Email logs to Priya"` and
    ///    `"Email logs to the team"`, while purpose infinitives (`"to verify the timeline"`) and
    ///    bare `"email logs"` continue to drop `"Email logs"`.
    /// 2. Tightening `payDirectObjectTargets` to strictly non-compound-noun payable recipients and
    ///    `"invoice"`/`"invoices"` drops `"Pay balances"` in `"I'll compare the leave and pay
    ///    balances shown on each payslip so we don't miss the deadline."` and `"Pay policies"`,
    ///    while retaining `"Pay vendors"` and `"Pay invoices"`.
    func testRound21EmailRecipientPhraseAndPayBalancesRegressions() async throws {
        // 1. Round 21 P1 #1: "I'll cross-check the chat and email logs to Priya so we don't miss the deadline."
        let crossCheckEmailToPriyaSentence = "I'll cross-check the chat and email logs to Priya so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: crossCheckEmailToPriyaSentence,
                enclosingClause: crossCheckEmailToPriyaSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to Priya",
                quote: crossCheckEmailToPriyaSentence,
                enclosingClause: crossCheckEmailToPriyaSentence,
                explicitNegated: false
            ),
            "'Email logs to Priya' MUST be retained because 'to Priya' is a recipient phrase"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckEmailToPriyaSentence,
                enclosingClause: crossCheckEmailToPriyaSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let crossCheckEmailToTeamSentence = "I'll cross-check the chat and email logs to the team so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: crossCheckEmailToTeamSentence,
                enclosingClause: crossCheckEmailToTeamSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to the team",
                quote: crossCheckEmailToTeamSentence,
                enclosingClause: crossCheckEmailToTeamSentence,
                explicitNegated: false
            ),
            "'Email logs to the team' MUST be retained because 'to the team' is a recipient phrase"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckEmailToTeamSentence,
                enclosingClause: crossCheckEmailToTeamSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 2. Round 21 P1 #2: "I'll compare the leave and pay balances shown on each payslip so we don't miss the deadline."
        let compareLeavePayBalancesSentence = "I'll compare the leave and pay balances shown on each payslip so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the leave and pay balances shown on each payslip",
                quote: compareLeavePayBalancesSentence,
                enclosingClause: compareLeavePayBalancesSentence,
                explicitNegated: false
            ),
            "'Compare the leave and pay balances shown on each payslip' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay balances",
                quote: compareLeavePayBalancesSentence,
                enclosingClause: compareLeavePayBalancesSentence,
                explicitNegated: false
            ),
            "'Pay balances' MUST be rejected because 'balances' is not in tightened payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareLeavePayBalancesSentence,
                enclosingClause: compareLeavePayBalancesSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 3. Controls preserved:
        let crossCheckEmailToVerifySentence = "I'll cross-check the chat and email logs to verify the timeline so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to verify the timeline",
                quote: crossCheckEmailToVerifySentence,
                enclosingClause: crossCheckEmailToVerifySentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to verify the timeline' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: crossCheckEmailToVerifySentence,
                enclosingClause: crossCheckEmailToVerifySentence,
                explicitNegated: false
            ),
            "'Email logs' MUST stay rejected when followed by purpose infinitive 'to verify'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckEmailToVerifySentence,
                enclosingClause: crossCheckEmailToVerifySentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let crossCheckChatEmailLogsSentence = "I'll cross-check the chat and email logs so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs",
                quote: crossCheckChatEmailLogsSentence,
                enclosingClause: crossCheckChatEmailLogsSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: crossCheckChatEmailLogsSentence,
                enclosingClause: crossCheckChatEmailLogsSentence,
                explicitNegated: false
            ),
            "'Email logs' MUST stay rejected without a following recipient phrase"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckChatEmailLogsSentence,
                enclosingClause: crossCheckChatEmailLogsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let comparePricingPayVendorsSentence = "I'll compare the pricing and pay vendors so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the pricing",
                quote: comparePricingPayVendorsSentence,
                enclosingClause: comparePricingPayVendorsSentence,
                explicitNegated: false
            ),
            "'Compare the pricing' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay vendors",
                quote: comparePricingPayVendorsSentence,
                enclosingClause: comparePricingPayVendorsSentence,
                explicitNegated: false
            ),
            "'Pay vendors' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: comparePricingPayVendorsSentence,
                enclosingClause: comparePricingPayVendorsSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let comparePricingPayInvoicesSentence = "I'll compare the pricing and pay invoices so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the pricing",
                quote: comparePricingPayInvoicesSentence,
                enclosingClause: comparePricingPayInvoicesSentence,
                explicitNegated: false
            ),
            "'Compare the pricing' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay invoices",
                quote: comparePricingPayInvoicesSentence,
                enclosingClause: comparePricingPayInvoicesSentence,
                explicitNegated: false
            ),
            "'Pay invoices' MUST be retained"
        )

        let compareLeavePayPoliciesSentence = "I'll compare the leave and pay policies so we don't miss the deadline."
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay policies",
                quote: compareLeavePayPoliciesSentence,
                enclosingClause: compareLeavePayPoliciesSentence,
                explicitNegated: false
            ),
            "'Pay policies' MUST stay rejected"
        )

        // End-to-end router regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_787_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round21CrossCheckChatAndEmailLogsToPriya",
            title: "Cross-check Chat and Email Logs to Priya",
            sentence: crossCheckEmailToPriyaSentence,
            proposed: ["Cross-check the chat", "Email logs to Priya", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to Priya"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round21CrossCheckChatAndEmailLogsToTeam",
            title: "Cross-check Chat and Email Logs to Team",
            sentence: crossCheckEmailToTeamSentence,
            proposed: ["Cross-check the chat", "Email logs to the team", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to the team"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round21CompareLeaveAndPayBalances",
            title: "Compare Leave and Pay Balances",
            sentence: compareLeavePayBalancesSentence,
            proposed: ["Compare the leave and pay balances shown on each payslip", "Pay balances", "Miss the deadline"],
            expectedStored: ["Compare the leave and pay balances shown on each payslip"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round21CrossCheckChatAndEmailLogsToVerify",
            title: "Cross-check Chat and Email Logs to Verify Timeline",
            sentence: crossCheckEmailToVerifySentence,
            proposed: ["Cross-check the chat and email logs to verify the timeline", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to verify the timeline"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round21CrossCheckChatAndEmailLogsBare",
            title: "Cross-check Chat and Email Logs Bare",
            sentence: crossCheckChatEmailLogsSentence,
            proposed: ["Cross-check the chat and email logs", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round21ComparePricingAndPayVendors",
            title: "Compare Pricing and Pay Vendors",
            sentence: comparePricingPayVendorsSentence,
            proposed: ["Compare the pricing", "Pay vendors", "Miss the deadline"],
            expectedStored: ["Compare the pricing", "Pay vendors"],
            expectedDropped: 1
        )
    }

    /// Round 22 P1 regressions:
    /// 1. Splitting verb-capable email recipient department nouns (`verbCapableEmailRecipientDepartments`:
    ///    `"support"`, `"finance"`, `"staff"`) from strictly non-verb `emailRecipientNouns` ensures
    ///    purpose infinitives such as `"I'll cross-check the chat and email logs to support the
    ///    investigation so we don't miss the deadline."` and `"to support customers"` drop `"Email logs"`
    ///    while clause-final/adverbially-followed `"to support"` and `"to Priya"` still retain both VPs.
    /// 2. Restoring `"employee"`/`"employees"` and `"worker"`/`"workers"` to `payDirectObjectTargets`
    ///    retains `"Pay employees"` and `"Pay workers"` in `"I'll compare the pricing and pay employees
    ///    so we don't miss the deadline."` while `"Pay balances"` stays rejected.
    func testRound22PurposeSupportClauseAndPayEmployeesRegressions() async throws {
        // 1. Round 22 P1 #1: purpose infinitive "to support <object>" must NOT be read as recipient
        let crossCheckEmailToSupportInvestigationSentence = "I'll cross-check the chat and email logs to support the investigation so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support the investigation",
                quote: crossCheckEmailToSupportInvestigationSentence,
                enclosingClause: crossCheckEmailToSupportInvestigationSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support the investigation' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: crossCheckEmailToSupportInvestigationSentence,
                enclosingClause: crossCheckEmailToSupportInvestigationSentence,
                explicitNegated: false
            ),
            "'Email logs' MUST be rejected when 'to support the investigation' is a purpose infinitive"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckEmailToSupportInvestigationSentence,
                enclosingClause: crossCheckEmailToSupportInvestigationSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let crossCheckEmailToSupportCustomersSentence = "I'll cross-check the chat and email logs to support customers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support customers",
                quote: crossCheckEmailToSupportCustomersSentence,
                enclosingClause: crossCheckEmailToSupportCustomersSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support customers' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: crossCheckEmailToSupportCustomersSentence,
                enclosingClause: crossCheckEmailToSupportCustomersSentence,
                explicitNegated: false
            ),
            "'Email logs' MUST be rejected when 'to support customers' is a purpose infinitive"
        )

        // 2. Round 22 P1 #2: "compare the pricing and pay employees/workers" must retain both VPs
        let comparePricingPayEmployeesSentence = "I'll compare the pricing and pay employees so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the pricing",
                quote: comparePricingPayEmployeesSentence,
                enclosingClause: comparePricingPayEmployeesSentence,
                explicitNegated: false
            ),
            "'Compare the pricing' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay employees",
                quote: comparePricingPayEmployeesSentence,
                enclosingClause: comparePricingPayEmployeesSentence,
                explicitNegated: false
            ),
            "'Pay employees' MUST be retained because 'employees' is in payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: comparePricingPayEmployeesSentence,
                enclosingClause: comparePricingPayEmployeesSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let comparePricingPayWorkersSentence = "I'll compare the pricing and pay workers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the pricing",
                quote: comparePricingPayWorkersSentence,
                enclosingClause: comparePricingPayWorkersSentence,
                explicitNegated: false
            ),
            "'Compare the pricing' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay workers",
                quote: comparePricingPayWorkersSentence,
                enclosingClause: comparePricingPayWorkersSentence,
                explicitNegated: false
            ),
            "'Pay workers' MUST be retained because 'workers' is in payDirectObjectTargets"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: comparePricingPayWorkersSentence,
                enclosingClause: comparePricingPayWorkersSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // 3. Controls preserved:
        let crossCheckEmailToSupportBareSentence = "I'll cross-check the chat and email logs to support so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: crossCheckEmailToSupportBareSentence,
                enclosingClause: crossCheckEmailToSupportBareSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support",
                quote: crossCheckEmailToSupportBareSentence,
                enclosingClause: crossCheckEmailToSupportBareSentence,
                explicitNegated: false
            ),
            "'Email logs to support' MUST be retained when 'to support' ends the parent clause"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckEmailToSupportBareSentence,
                enclosingClause: crossCheckEmailToSupportBareSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let crossCheckEmailToPriyaSentence = "I'll cross-check the chat and email logs to Priya so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: crossCheckEmailToPriyaSentence,
                enclosingClause: crossCheckEmailToPriyaSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to Priya",
                quote: crossCheckEmailToPriyaSentence,
                enclosingClause: crossCheckEmailToPriyaSentence,
                explicitNegated: false
            ),
            "'Email logs to Priya' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: crossCheckEmailToPriyaSentence,
                enclosingClause: crossCheckEmailToPriyaSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let compareLeavePayBalancesSentence = "I'll compare the leave and pay balances shown on each payslip so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Compare the leave and pay balances shown on each payslip",
                quote: compareLeavePayBalancesSentence,
                enclosingClause: compareLeavePayBalancesSentence,
                explicitNegated: false
            ),
            "'Compare the leave and pay balances shown on each payslip' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Pay balances",
                quote: compareLeavePayBalancesSentence,
                enclosingClause: compareLeavePayBalancesSentence,
                explicitNegated: false
            ),
            "'Pay balances' MUST stay rejected"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: compareLeavePayBalancesSentence,
                enclosingClause: compareLeavePayBalancesSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // End-to-end router regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_788_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round22CrossCheckChatAndEmailLogsToSupportInvestigation",
            title: "Cross-check Chat and Email Logs to Support Investigation",
            sentence: crossCheckEmailToSupportInvestigationSentence,
            proposed: ["Cross-check the chat and email logs to support the investigation", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support the investigation"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round22ComparePricingAndPayEmployees",
            title: "Compare Pricing and Pay Employees",
            sentence: comparePricingPayEmployeesSentence,
            proposed: ["Compare the pricing", "Pay employees", "Miss the deadline"],
            expectedStored: ["Compare the pricing", "Pay employees"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round22CrossCheckChatAndEmailLogsToSupportBare",
            title: "Cross-check Chat and Email Logs to Support",
            sentence: crossCheckEmailToSupportBareSentence,
            proposed: ["Cross-check the chat", "Email logs to support", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round22CrossCheckChatAndEmailLogsToPriya",
            title: "Cross-check Chat and Email Logs to Priya",
            sentence: crossCheckEmailToPriyaSentence,
            proposed: ["Cross-check the chat", "Email logs to Priya", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to Priya"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round22CompareLeaveAndPayBalances",
            title: "Compare Leave and Pay Balances",
            sentence: compareLeavePayBalancesSentence,
            proposed: ["Compare the leave and pay balances shown on each payslip", "Pay balances", "Miss the deadline"],
            expectedStored: ["Compare the leave and pay balances shown on each payslip"],
            expectedDropped: 2
        )
    }

    /// Round 23 P1 regressions:
    /// 1. Post-recipient adverbs (`"first"`, `"today"`, `"directly"`, etc.) only confirm a bare
    ///    verb-capable recipient department (`"support"`, `"finance"`, `"staff"`) when clause-final
    ///    or followed by a strict deadline preposition (`"before"`, `"by"`), and `"on"`/`"in"`/`"at"`
    ///    are excluded from deadline prepositions so hyphenated modifiers (`"on-call engineers"`)
    ///    and pre-nominal adverbs (`"first responders"`, `"directly affected users"`) are not
    ///    misread as email recipients.
    /// 2. Strictly non-verb singular recipient nouns (`"customer"`, `"vendor"`, `"client"`, etc.)
    ///    in `emailRecipientNouns` preserve genuine recipient phrases such as `"email logs to
    ///    customer service"`.
    func testRound23SupportFirstRespondersAndCustomerServiceRegressions() async throws {
        let supportFirstRespondersSentence = "I'll cross-check the chat and email logs to support first responders so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support first responders",
                quote: supportFirstRespondersSentence,
                enclosingClause: supportFirstRespondersSentence,
                explicitNegated: false
            ),
            "Parent commitment 'Cross-check the chat and email logs to support first responders' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportFirstRespondersSentence,
                enclosingClause: supportFirstRespondersSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'to support first responders' is a purpose infinitive"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportFirstRespondersSentence,
                enclosingClause: supportFirstRespondersSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let customerServiceSentence = "I'll cross-check the chat and email logs to customer service so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: customerServiceSentence,
                enclosingClause: customerServiceSentence,
                explicitNegated: false
            ),
            "First VP 'Cross-check the chat' MUST be retained"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to customer service",
                quote: customerServiceSentence,
                enclosingClause: customerServiceSentence,
                explicitNegated: false
            ),
            "Second VP 'Email logs to customer service' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: customerServiceSentence,
                enclosingClause: customerServiceSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportFirstClauseFinalSentence = "I'll cross-check the chat and email logs to support first so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportFirstClauseFinalSentence,
                enclosingClause: supportFirstClauseFinalSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support first' is clause-final"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support first",
                quote: supportFirstClauseFinalSentence,
                enclosingClause: supportFirstClauseFinalSentence,
                explicitNegated: false
            ),
            "'Email logs to support first' MUST be retained when 'first' is clause-final"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportFirstClauseFinalSentence,
                enclosingClause: supportFirstClauseFinalSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let supportTodayClauseFinalSentence = "I'll cross-check the chat and email logs to support today so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportTodayClauseFinalSentence,
                enclosingClause: supportTodayClauseFinalSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support today' is clause-final"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support today",
                quote: supportTodayClauseFinalSentence,
                enclosingClause: supportTodayClauseFinalSentence,
                explicitNegated: false
            ),
            "'Email logs to support today' MUST be retained when 'today' is clause-final"
        )

        let supportOnCallSentence = "I'll cross-check the chat and email logs to support on-call engineers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support on-call engineers",
                quote: supportOnCallSentence,
                enclosingClause: supportOnCallSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support on-call engineers' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportOnCallSentence,
                enclosingClause: supportOnCallSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'to support on-call engineers' is a purpose infinitive"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportOnCallSentence,
                enclosingClause: supportOnCallSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let supportInvestigationSentence = "I'll cross-check the chat and email logs to support the investigation so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support the investigation",
                quote: supportInvestigationSentence,
                enclosingClause: supportInvestigationSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support the investigation' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportInvestigationSentence,
                enclosingClause: supportInvestigationSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST stay rejected for 'to support the investigation'"
        )

        // End-to-end MemoryExtractionRouter regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_888_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round23CrossCheckChatAndEmailLogsToSupportFirstResponders",
            title: "Cross-check Chat and Email Logs to Support First Responders",
            sentence: supportFirstRespondersSentence,
            proposed: ["Cross-check the chat and email logs to support first responders", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support first responders"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round23CrossCheckChatAndEmailLogsToCustomerService",
            title: "Cross-check Chat and Email Logs to Customer Service",
            sentence: customerServiceSentence,
            proposed: ["Cross-check the chat", "Email logs to customer service", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to customer service"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round23CrossCheckChatAndEmailLogsToSupportFirst",
            title: "Cross-check Chat and Email Logs to Support First",
            sentence: supportFirstClauseFinalSentence,
            proposed: ["Cross-check the chat", "Email logs to support first", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support first"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round23CrossCheckChatAndEmailLogsToSupportOnCallEngineers",
            title: "Cross-check Chat and Email Logs to Support On-Call Engineers",
            sentence: supportOnCallSentence,
            proposed: ["Cross-check the chat and email logs to support on-call engineers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on-call engineers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round23CrossCheckChatAndEmailLogsToSupportInvestigation",
            title: "Cross-check Chat and Email Logs to Support Investigation",
            sentence: supportInvestigationSentence,
            proposed: ["Cross-check the chat and email logs to support the investigation", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support the investigation"],
            expectedDropped: 2
        )
    }

    /// Round 24 P1 regressions:
    /// Tracking `ClauseToken.precededByHyphen` structurally distinguishes post-recipient
    /// prepositional phrases (`"on Friday"`, `"in Slack"`, `"at noon"`, `"first on Friday"`) from
    /// hyphenated compound modifiers (`"on-call engineers"`, `"in-house teams"`,
    /// `"at-risk customers"`), while preserving the `"first responders"` control.
    func testRound24SupportOnFridayVsHyphenatedModifierRegressions() async throws {
        let supportOnFridaySentence = "I'll cross-check the chat and email logs to support on Friday so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportOnFridaySentence,
                enclosingClause: supportOnFridaySentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support on Friday' is a recipient + time phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support on Friday",
                quote: supportOnFridaySentence,
                enclosingClause: supportOnFridaySentence,
                explicitNegated: false
            ),
            "'Email logs to support on Friday' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportOnFridaySentence,
                enclosingClause: supportOnFridaySentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportInSlackSentence = "I'll cross-check the chat and email logs to support in Slack so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportInSlackSentence,
                enclosingClause: supportInSlackSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support in Slack' is a recipient + channel phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support in Slack",
                quote: supportInSlackSentence,
                enclosingClause: supportInSlackSentence,
                explicitNegated: false
            ),
            "'Email logs to support in Slack' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportInSlackSentence,
                enclosingClause: supportInSlackSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportAtNoonSentence = "I'll cross-check the chat and email logs to support at noon so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support at noon",
                quote: supportAtNoonSentence,
                enclosingClause: supportAtNoonSentence,
                explicitNegated: false
            ),
            "'Email logs to support at noon' MUST be retained"
        )

        let supportOnCallSentence = "I'll cross-check the chat and email logs to support on-call engineers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support on-call engineers",
                quote: supportOnCallSentence,
                enclosingClause: supportOnCallSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support on-call engineers' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportOnCallSentence,
                enclosingClause: supportOnCallSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'on-call engineers' is a hyphenated modifier"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportOnCallSentence,
                enclosingClause: supportOnCallSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let supportInHouseSentence = "I'll cross-check the chat and email logs to support in-house teams so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support in-house teams",
                quote: supportInHouseSentence,
                enclosingClause: supportInHouseSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support in-house teams' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportInHouseSentence,
                enclosingClause: supportInHouseSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'in-house teams' is a hyphenated modifier"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportInHouseSentence,
                enclosingClause: supportInHouseSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let supportAtRiskSentence = "I'll cross-check the chat and email logs to support at-risk customers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support at-risk customers",
                quote: supportAtRiskSentence,
                enclosingClause: supportAtRiskSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support at-risk customers' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportAtRiskSentence,
                enclosingClause: supportAtRiskSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'at-risk customers' is a hyphenated modifier"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportAtRiskSentence,
                enclosingClause: supportAtRiskSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let supportUnicodeHyphenSentence = "I'll cross-check the chat and email logs to support on\u{2011}call engineers so we don't miss the deadline."
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportUnicodeHyphenSentence,
                enclosingClause: supportUnicodeHyphenSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when Unicode non-breaking hyphen joins 'on\\u{2011}call'"
        )

        let supportFirstRespondersSentence = "I'll cross-check the chat and email logs to support first responders so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support first responders",
                quote: supportFirstRespondersSentence,
                enclosingClause: supportFirstRespondersSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support first responders' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportFirstRespondersSentence,
                enclosingClause: supportFirstRespondersSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST stay rejected for 'to support first responders'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportFirstRespondersSentence,
                enclosingClause: supportFirstRespondersSentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        let supportFirstOnFridaySentence = "I'll cross-check the chat and email logs to support first on Friday so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportFirstOnFridaySentence,
                enclosingClause: supportFirstOnFridaySentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support first on Friday' is a recipient + adverb + time phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support first on Friday",
                quote: supportFirstOnFridaySentence,
                enclosingClause: supportFirstOnFridaySentence,
                explicitNegated: false
            ),
            "'Email logs to support first on Friday' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportFirstOnFridaySentence,
                enclosingClause: supportFirstOnFridaySentence,
                explicitNegated: false
            ),
            "'Miss the deadline' MUST be rejected"
        )

        // End-to-end MemoryExtractionRouter regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_988_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportOnFriday",
            title: "Cross-check Chat and Email Logs to Support on Friday",
            sentence: supportOnFridaySentence,
            proposed: ["Cross-check the chat", "Email logs to support on Friday", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on Friday"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportInSlack",
            title: "Cross-check Chat and Email Logs to Support in Slack",
            sentence: supportInSlackSentence,
            proposed: ["Cross-check the chat", "Email logs to support in Slack", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support in Slack"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportOnCallEngineers",
            title: "Cross-check Chat and Email Logs to Support On-Call Engineers",
            sentence: supportOnCallSentence,
            proposed: ["Cross-check the chat and email logs to support on-call engineers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on-call engineers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportInHouseTeams",
            title: "Cross-check Chat and Email Logs to Support In-House Teams",
            sentence: supportInHouseSentence,
            proposed: ["Cross-check the chat and email logs to support in-house teams", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support in-house teams"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportAtRiskCustomers",
            title: "Cross-check Chat and Email Logs to Support At-Risk Customers",
            sentence: supportAtRiskSentence,
            proposed: ["Cross-check the chat and email logs to support at-risk customers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at-risk customers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportFirstResponders",
            title: "Cross-check Chat and Email Logs to Support First Responders",
            sentence: supportFirstRespondersSentence,
            proposed: ["Cross-check the chat and email logs to support first responders", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support first responders"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round24CrossCheckChatAndEmailLogsToSupportFirstOnFriday",
            title: "Cross-check Chat and Email Logs to Support First on Friday",
            sentence: supportFirstOnFridaySentence,
            proposed: ["Cross-check the chat", "Email logs to support first on Friday", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support first on Friday"],
            expectedDropped: 1
        )
    }

    /// Round 25 regressions: `isPostRecipientPrepositionalContinuation` rejects quantifier /
    /// intensifier phrases (`"at least three teams"`, `"at most ten users"`, `"in excess of 500
    /// users"`, `"in particular enterprise clients"`, `"by far the largest client"`) and
    /// unhyphenated compound pre-modifiers (`"on call engineers"`, `"in house teams"`, `"on site
    /// staff"`) after verb-capable recipient department nouns (`"support"`, `"finance"`, `"staff"`),
    /// while preserving genuine post-recipient prepositional continuations (`"at noon"`,
    /// `"on Friday"`).
    func testRound25SupportAtLeastQuantifierVsAtNoonRegressions() async throws {
        let supportAtLeastSentence = "I'll cross-check the chat and email logs to support at least three teams so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support at least three teams",
                quote: supportAtLeastSentence,
                enclosingClause: supportAtLeastSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support at least three teams' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportAtLeastSentence,
                enclosingClause: supportAtLeastSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'at least three teams' is a quantifier phrase introducing a direct object of 'support'"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportAtLeastSentence,
                enclosingClause: supportAtLeastSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportAtNoonSentence = "I'll cross-check the chat and email logs to support at noon so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportAtNoonSentence,
                enclosingClause: supportAtNoonSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support at noon' is a recipient + time phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support at noon",
                quote: supportAtNoonSentence,
                enclosingClause: supportAtNoonSentence,
                explicitNegated: false
            ),
            "'Email logs to support at noon' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportAtNoonSentence,
                enclosingClause: supportAtNoonSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportAtMostSentence = "I'll cross-check the chat and email logs to support at most ten users so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support at most ten users",
                quote: supportAtMostSentence,
                enclosingClause: supportAtMostSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support at most ten users' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportAtMostSentence,
                enclosingClause: supportAtMostSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'at most ten users' is a quantifier phrase"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportAtMostSentence,
                enclosingClause: supportAtMostSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportOnCallUnhyphenatedSentence = "I'll cross-check the chat and email logs to support on call engineers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support on call engineers",
                quote: supportOnCallUnhyphenatedSentence,
                enclosingClause: supportOnCallUnhyphenatedSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support on call engineers' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportOnCallUnhyphenatedSentence,
                enclosingClause: supportOnCallUnhyphenatedSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'on call engineers' is an unhyphenated compound pre-modifier"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportOnCallUnhyphenatedSentence,
                enclosingClause: supportOnCallUnhyphenatedSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportOnFridaySentence = "I'll cross-check the chat and email logs to support on Friday so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportOnFridaySentence,
                enclosingClause: supportOnFridaySentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support on Friday' is a recipient + time phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support on Friday",
                quote: supportOnFridaySentence,
                enclosingClause: supportOnFridaySentence,
                explicitNegated: false
            ),
            "'Email logs to support on Friday' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportOnFridaySentence,
                enclosingClause: supportOnFridaySentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        // Additional quantifier/intensifier and unhyphenated modifier direct verifier controls:
        for extraNegativeSentence in [
            "I'll cross-check the chat and email logs to support in excess of 500 users so we don't miss the deadline.",
            "I'll cross-check the chat and email logs to support in particular enterprise clients so we don't miss the deadline.",
            "I'll cross-check the chat and email logs to support by far the largest client so we don't miss the deadline.",
            "I'll cross-check the chat and email logs to support in house teams so we don't miss the deadline.",
            "I'll cross-check the chat and email logs to support on site staff so we don't miss the deadline.",
        ] {
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: extraNegativeSentence,
                    enclosingClause: extraNegativeSentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(extraNegativeSentence)"
            )
        }

        // End-to-end MemoryExtractionRouter regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_992_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round25CrossCheckChatAndEmailLogsToSupportAtLeastThreeTeams",
            title: "Cross-check Chat and Email Logs to Support at Least Three Teams",
            sentence: supportAtLeastSentence,
            proposed: ["Cross-check the chat and email logs to support at least three teams", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least three teams"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round25CrossCheckChatAndEmailLogsToSupportAtNoon",
            title: "Cross-check Chat and Email Logs to Support at Noon",
            sentence: supportAtNoonSentence,
            proposed: ["Cross-check the chat", "Email logs to support at noon", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at noon"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round25CrossCheckChatAndEmailLogsToSupportAtMostTenUsers",
            title: "Cross-check Chat and Email Logs to Support at Most Ten Users",
            sentence: supportAtMostSentence,
            proposed: ["Cross-check the chat and email logs to support at most ten users", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at most ten users"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round25CrossCheckChatAndEmailLogsToSupportOnCallEngineersUnhyphenated",
            title: "Cross-check Chat and Email Logs to Support on Call Engineers",
            sentence: supportOnCallUnhyphenatedSentence,
            proposed: ["Cross-check the chat and email logs to support on call engineers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on call engineers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round25CrossCheckChatAndEmailLogsToSupportOnFriday",
            title: "Cross-check Chat and Email Logs to Support on Friday",
            sentence: supportOnFridaySentence,
            proposed: ["Cross-check the chat", "Email logs to support on Friday", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on Friday"],
            expectedDropped: 1
        )
    }

    /// Round 26 regressions: `isPostRecipientPrepositionalContinuation` preserves frequency and
    /// adverbial continuations after verb-capable recipients (`"at least once a week"`,
    /// `"at least daily"`, `"at least three times"`, `"at least until Friday"`, `"on demand before
    /// Friday"`, `"in particular before Friday"`) while still rejecting nominal quantifiers and
    /// unhyphenated compound pre-modifiers (`"at least three teams"`, `"at least daily builds"`,
    /// `"on call engineers"`, `"on demand workflows"`, `"in particular enterprise clients"`).
    func testRound26FrequencyPhraseAndOnDemandContinuationRegressions() async throws {
        let supportAtLeastOnceAWeekSentence = "I'll cross-check the chat and email logs to support at least once a week so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportAtLeastOnceAWeekSentence,
                enclosingClause: supportAtLeastOnceAWeekSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support at least once a week' is a recipient + frequency phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support at least once a week",
                quote: supportAtLeastOnceAWeekSentence,
                enclosingClause: supportAtLeastOnceAWeekSentence,
                explicitNegated: false
            ),
            "'Email logs to support at least once a week' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportAtLeastOnceAWeekSentence,
                enclosingClause: supportAtLeastOnceAWeekSentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportOnDemandBeforeFridaySentence = "I'll cross-check the chat and email logs to support on demand before Friday so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportOnDemandBeforeFridaySentence,
                enclosingClause: supportOnDemandBeforeFridaySentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support on demand before Friday' is a recipient + adverbial phrase"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support on demand before Friday",
                quote: supportOnDemandBeforeFridaySentence,
                enclosingClause: supportOnDemandBeforeFridaySentence,
                explicitNegated: false
            ),
            "'Email logs to support on demand before Friday' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Miss the deadline",
                quote: supportOnDemandBeforeFridaySentence,
                enclosingClause: supportOnDemandBeforeFridaySentence,
                explicitNegated: false
            ),
            "Negated subordinate 'Miss the deadline' MUST be rejected"
        )

        let supportAtLeastThreeTeamsSentence = "I'll cross-check the chat and email logs to support at least three teams so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support at least three teams",
                quote: supportAtLeastThreeTeamsSentence,
                enclosingClause: supportAtLeastThreeTeamsSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support at least three teams' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportAtLeastThreeTeamsSentence,
                enclosingClause: supportAtLeastThreeTeamsSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'at least three teams' is a nominal quantifier"
        )

        let supportAtLeastDailyBuildsSentence = "I'll cross-check the chat and email logs to support at least daily builds so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support at least daily builds",
                quote: supportAtLeastDailyBuildsSentence,
                enclosingClause: supportAtLeastDailyBuildsSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support at least daily builds' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportAtLeastDailyBuildsSentence,
                enclosingClause: supportAtLeastDailyBuildsSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'at least daily builds' modifies a noun head"
        )

        let supportAtLeastDailySentence = "I'll cross-check the chat and email logs to support at least daily so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat",
                quote: supportAtLeastDailySentence,
                enclosingClause: supportAtLeastDailySentence,
                explicitNegated: false
            ),
            "'Cross-check the chat' MUST be retained when 'to support at least daily' ends the clause"
        )
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs to support at least daily",
                quote: supportAtLeastDailySentence,
                enclosingClause: supportAtLeastDailySentence,
                explicitNegated: false
            ),
            "'Email logs to support at least daily' MUST be retained"
        )

        let supportOnCallEngineersSentence = "I'll cross-check the chat and email logs to support on call engineers so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support on call engineers",
                quote: supportOnCallEngineersSentence,
                enclosingClause: supportOnCallEngineersSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support on call engineers' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportOnCallEngineersSentence,
                enclosingClause: supportOnCallEngineersSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'on call engineers' is followed by a noun head"
        )

        let supportOnDemandWorkflowsSentence = "I'll cross-check the chat and email logs to support on demand workflows so we don't miss the deadline."
        XCTAssertFalse(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Cross-check the chat and email logs to support on demand workflows",
                quote: supportOnDemandWorkflowsSentence,
                enclosingClause: supportOnDemandWorkflowsSentence,
                explicitNegated: false
            ),
            "'Cross-check the chat and email logs to support on demand workflows' MUST be retained"
        )
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: supportOnDemandWorkflowsSentence,
                enclosingClause: supportOnDemandWorkflowsSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected when 'on demand workflows' is followed by a noun head"
        )

        // Additional direct verifier checks for counted frequency, temporal bounds, and `in particular`:
        for (sentence, claim) in [
            ("I'll cross-check the chat and email logs to support at least three times so we don't miss the deadline.", "Email logs to support at least three times"),
            ("I'll cross-check the chat and email logs to support at least until Friday so we don't miss the deadline.", "Email logs to support at least until Friday"),
            ("I'll cross-check the chat and email logs to support at least for now so we don't miss the deadline.", "Email logs to support at least for now"),
            ("I'll cross-check the chat and email logs to support in particular before Friday so we don't miss the deadline.", "Email logs to support in particular before Friday"),
        ] {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: claim,
                    quote: sentence,
                    enclosingClause: sentence,
                    explicitNegated: false
                ),
                "'\(claim)' MUST be retained for: \(sentence)"
            )
        }
        let inParticularNounSentence = "I'll cross-check the chat and email logs to support in particular enterprise clients so we don't miss the deadline."
        XCTAssertTrue(
            MemoryProvenanceVerifier.isNegatedCommitment(
                claimText: "Email logs",
                quote: inParticularNounSentence,
                enclosingClause: inParticularNounSentence,
                explicitNegated: false
            ),
            "Spurious 'Email logs' MUST be rejected for 'in particular enterprise clients'"
        )

        // End-to-end MemoryExtractionRouter regressions (full sentence as quote):
        let now = Date(timeIntervalSince1970: 1_764_993_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportAtLeastOnceAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Once a Week",
            sentence: supportAtLeastOnceAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least once a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least once a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportOnDemandBeforeFriday",
            title: "Cross-check Chat and Email Logs to Support on Demand Before Friday",
            sentence: supportOnDemandBeforeFridaySentence,
            proposed: ["Cross-check the chat", "Email logs to support on demand before Friday", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on demand before Friday"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportAtLeastThreeTeams",
            title: "Cross-check Chat and Email Logs to Support at Least Three Teams",
            sentence: supportAtLeastThreeTeamsSentence,
            proposed: ["Cross-check the chat and email logs to support at least three teams", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least three teams"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportAtLeastDailyBuilds",
            title: "Cross-check Chat and Email Logs to Support at Least Daily Builds",
            sentence: supportAtLeastDailyBuildsSentence,
            proposed: ["Cross-check the chat and email logs to support at least daily builds", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least daily builds"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportAtLeastDaily",
            title: "Cross-check Chat and Email Logs to Support at Least Daily",
            sentence: supportAtLeastDailySentence,
            proposed: ["Cross-check the chat", "Email logs to support at least daily", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least daily"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportOnCallEngineers",
            title: "Cross-check Chat and Email Logs to Support on Call Engineers",
            sentence: supportOnCallEngineersSentence,
            proposed: ["Cross-check the chat and email logs to support on call engineers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on call engineers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round26CrossCheckChatAndEmailLogsToSupportOnDemandWorkflows",
            title: "Cross-check Chat and Email Logs to Support on Demand Workflows",
            sentence: supportOnDemandWorkflowsSentence,
            proposed: ["Cross-check the chat and email logs to support on demand workflows", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on demand workflows"],
            expectedDropped: 2
        )
    }

    /// Round 27 P1 #1 + #2 regressions:
    /// 1. Counted singular `"time"` after `"at least ..."` MUST NOT authorize noun compounds like
    ///    `"at least three time zones"` or `"at least one time zone"`, and hyphenated compound
    ///    modifiers like `"at least on-call engineers"` MUST NOT be misread as prepositional
    ///    continuations — while `"at least three times a week"`, `"at least one time a week"`,
    ///    `"at least one time"`, and `"at least one time per day"` remain valid recipient continuations.
    /// 2. Inside `followedByNounHead` for `"in particular ..."` / `"on demand ..."`, adverbs in
    ///    `postRecipientClauseFinalAdverbs` (e.g. `"first"`) are non-noun-heads ONLY when clause-final
    ///    or followed by a non-hyphenated preposition, and prepositions are non-noun-heads ONLY when
    ///    not hyphen-joined — so `"in particular first responders"` and `"in particular on-call
    ///    engineers"` drop spurious `"Email logs"`, while `"in particular today"` and `"on demand
    ///    before Friday"` retain both coordinated commitments.
    func testRound27TimeZonesAndInParticularFirstRespondersRegressions() async throws {
        let supportAtLeastThreeTimeZonesSentence = "I'll cross-check the chat and email logs to support at least three time zones so we don't miss the deadline."
        let supportInParticularFirstRespondersSentence = "I'll cross-check the chat and email logs to support in particular first responders so we don't miss the deadline."
        let supportAtLeastOneTimeZoneSentence = "I'll cross-check the chat and email logs to support at least one time zone so we don't miss the deadline."
        let supportAtLeastThreeTimesAWeekSentence = "I'll cross-check the chat and email logs to support at least three times a week so we don't miss the deadline."
        let supportAtLeastOneTimeAWeekSentence = "I'll cross-check the chat and email logs to support at least one time a week so we don't miss the deadline."
        let supportInParticularTodaySentence = "I'll cross-check the chat and email logs to support in particular today so we don't miss the deadline."
        let supportOnDemandBeforeFridaySentence = "I'll cross-check the chat and email logs to support on demand before Friday so we don't miss the deadline."

        // Direct MemoryProvenanceVerifier checks: P1 #1 & P1 #2 targets + nominal-object controls
        let dropEmailLogsCases: [(sentence: String, keep: String)] = [
            (
                supportAtLeastThreeTimeZonesSentence,
                "Cross-check the chat and email logs to support at least three time zones"
            ),
            (
                supportInParticularFirstRespondersSentence,
                "Cross-check the chat and email logs to support in particular first responders"
            ),
            (
                supportAtLeastOneTimeZoneSentence,
                "Cross-check the chat and email logs to support at least one time zone"
            ),
            (
                "I'll cross-check the chat and email logs to support at least on-call engineers so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least on-call engineers"
            ),
            (
                "I'll cross-check the chat and email logs to support in particular on-call engineers so we don't miss the deadline.",
                "Cross-check the chat and email logs to support in particular on-call engineers"
            ),
        ]
        for testCase in dropEmailLogsCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.keep,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.keep)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // Direct MemoryProvenanceVerifier checks: frequency & adverbial continuation controls
        let retainBothCases: [(sentence: String, secondClaim: String)] = [
            (
                supportAtLeastThreeTimesAWeekSentence,
                "Email logs to support at least three times a week"
            ),
            (
                supportAtLeastOneTimeAWeekSentence,
                "Email logs to support at least one time a week"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time so we don't miss the deadline.",
                "Email logs to support at least one time"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time per day so we don't miss the deadline.",
                "Email logs to support at least one time per day"
            ),
            (
                supportInParticularTodaySentence,
                "Email logs to support in particular today"
            ),
            (
                supportOnDemandBeforeFridaySentence,
                "Email logs to support on demand before Friday"
            ),
            (
                "I'll cross-check the chat and email logs to support in particular before Friday so we don't miss the deadline.",
                "Email logs to support in particular before Friday"
            ),
        ]
        for testCase in retainBothCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Cross-check the chat",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'Cross-check the chat' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.secondClaim,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.secondClaim)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // End-to-end MemoryExtractionRouter checks (using full sentences as quotes)
        let now = Date(timeIntervalSince1970: 1_764_995_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportAtLeastThreeTimeZones",
            title: "Cross-check Chat and Email Logs to Support at Least Three Time Zones",
            sentence: supportAtLeastThreeTimeZonesSentence,
            proposed: ["Cross-check the chat and email logs to support at least three time zones", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least three time zones"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportInParticularFirstResponders",
            title: "Cross-check Chat and Email Logs to Support in Particular First Responders",
            sentence: supportInParticularFirstRespondersSentence,
            proposed: ["Cross-check the chat and email logs to support in particular first responders", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support in particular first responders"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportAtLeastOneTimeZone",
            title: "Cross-check Chat and Email Logs to Support at Least One Time Zone",
            sentence: supportAtLeastOneTimeZoneSentence,
            proposed: ["Cross-check the chat and email logs to support at least one time zone", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least one time zone"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportAtLeastThreeTimesAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Three Times a Week",
            sentence: supportAtLeastThreeTimesAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least three times a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least three times a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportAtLeastOneTimeAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least One Time a Week",
            sentence: supportAtLeastOneTimeAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least one time a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least one time a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportInParticularToday",
            title: "Cross-check Chat and Email Logs to Support in Particular Today",
            sentence: supportInParticularTodaySentence,
            proposed: ["Cross-check the chat", "Email logs to support in particular today", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support in particular today"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round27CrossCheckChatAndEmailLogsToSupportOnDemandBeforeFriday",
            title: "Cross-check Chat and Email Logs to Support on Demand Before Friday",
            sentence: supportOnDemandBeforeFridaySentence,
            proposed: ["Cross-check the chat", "Email logs to support on demand before Friday", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on demand before Friday"],
            expectedDropped: 1
        )
    }

    /// Round 28 P1 regressions:
    /// 1. Singular `"at least one time"` MUST accept full period introducers (`a`, `per`, `each`,
    ///    `every`), trailing adverbial chains (`later today`), and periodic adverbs (`weekly`),
    ///    so `"at least one time each week"` and `"at least one time every week"` retain both
    ///    coordinated commitments while `"at least one time zone"` and `"at least three time zones"`
    ///    still drop spurious `"Email logs"`.
    /// 2. Multi-adverb trailing tails (`"later today"`, `"later today before Friday"`) MUST be
    ///    recognized via shared `isTrailingAdverbialTail(startingAt:in:)` after both `"to support"`
    ///    and `"on demand"` / `"in particular"`, retaining `"Email logs to support on demand later
    ///    today"` and `"Email logs to support later today"` while still rejecting noun-headed
    ///    `"in particular first responders"` and `"on demand later phases"`.
    func testRound28OneTimeEachWeekAndOnDemandLaterTodayRegressions() async throws {
        let supportAtLeastOneTimeEachWeekSentence = "I'll cross-check the chat and email logs to support at least one time each week so we don't miss the deadline."
        let supportAtLeastOneTimeEveryWeekSentence = "I'll cross-check the chat and email logs to support at least one time every week so we don't miss the deadline."
        let supportOnDemandLaterTodaySentence = "I'll cross-check the chat and email logs to support on demand later today so we don't miss the deadline."
        let supportLaterTodaySentence = "I'll cross-check the chat and email logs to support later today so we don't miss the deadline."
        let supportAtLeastOneTimeZoneSentence = "I'll cross-check the chat and email logs to support at least one time zone so we don't miss the deadline."
        let supportAtLeastThreeTimeZonesSentence = "I'll cross-check the chat and email logs to support at least three time zones so we don't miss the deadline."
        let supportInParticularFirstRespondersSentence = "I'll cross-check the chat and email logs to support in particular first responders so we don't miss the deadline."
        let supportOnDemandLaterPhasesSentence = "I'll cross-check the chat and email logs to support on demand later phases so we don't miss the deadline."

        // Direct MemoryProvenanceVerifier checks: Round 28 positive retention targets
        let retainBothCases: [(sentence: String, secondClaim: String)] = [
            (
                supportAtLeastOneTimeEachWeekSentence,
                "Email logs to support at least one time each week"
            ),
            (
                supportAtLeastOneTimeEveryWeekSentence,
                "Email logs to support at least one time every week"
            ),
            (
                supportOnDemandLaterTodaySentence,
                "Email logs to support on demand later today"
            ),
            (
                "I'll cross-check the chat and email logs to support on demand later today before Friday so we don't miss the deadline.",
                "Email logs to support on demand later today before Friday"
            ),
            (
                supportLaterTodaySentence,
                "Email logs to support later today"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time later today so we don't miss the deadline.",
                "Email logs to support at least one time later today"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time weekly so we don't miss the deadline.",
                "Email logs to support at least one time weekly"
            ),
        ]
        for testCase in retainBothCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Cross-check the chat",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'Cross-check the chat' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.secondClaim,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.secondClaim)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // Direct MemoryProvenanceVerifier checks: negative controls
        let dropEmailLogsCases: [(sentence: String, keep: String)] = [
            (
                supportAtLeastOneTimeZoneSentence,
                "Cross-check the chat and email logs to support at least one time zone"
            ),
            (
                supportAtLeastThreeTimeZonesSentence,
                "Cross-check the chat and email logs to support at least three time zones"
            ),
            (
                supportInParticularFirstRespondersSentence,
                "Cross-check the chat and email logs to support in particular first responders"
            ),
            (
                supportOnDemandLaterPhasesSentence,
                "Cross-check the chat and email logs to support on demand later phases"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time daily builds so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least one time daily builds"
            ),
        ]
        for testCase in dropEmailLogsCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.keep,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.keep)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // End-to-end MemoryExtractionRouter checks (using full sentences as quotes)
        let now = Date(timeIntervalSince1970: 1_764_996_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportAtLeastOneTimeEachWeek",
            title: "Cross-check Chat and Email Logs to Support at Least One Time Each Week",
            sentence: supportAtLeastOneTimeEachWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least one time each week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least one time each week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportAtLeastOneTimeEveryWeek",
            title: "Cross-check Chat and Email Logs to Support at Least One Time Every Week",
            sentence: supportAtLeastOneTimeEveryWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least one time every week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least one time every week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportOnDemandLaterToday",
            title: "Cross-check Chat and Email Logs to Support on Demand Later Today",
            sentence: supportOnDemandLaterTodaySentence,
            proposed: ["Cross-check the chat", "Email logs to support on demand later today", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on demand later today"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportLaterToday",
            title: "Cross-check Chat and Email Logs to Support Later Today",
            sentence: supportLaterTodaySentence,
            proposed: ["Cross-check the chat", "Email logs to support later today", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support later today"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportAtLeastOneTimeZone",
            title: "Cross-check Chat and Email Logs to Support at Least One Time Zone",
            sentence: supportAtLeastOneTimeZoneSentence,
            proposed: ["Cross-check the chat and email logs to support at least one time zone", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least one time zone"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportAtLeastThreeTimeZones",
            title: "Cross-check Chat and Email Logs to Support at Least Three Time Zones",
            sentence: supportAtLeastThreeTimeZonesSentence,
            proposed: ["Cross-check the chat and email logs to support at least three time zones", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least three time zones"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportInParticularFirstResponders",
            title: "Cross-check Chat and Email Logs to Support in Particular First Responders",
            sentence: supportInParticularFirstRespondersSentence,
            proposed: ["Cross-check the chat and email logs to support in particular first responders", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support in particular first responders"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round28CrossCheckChatAndEmailLogsToSupportOnDemandLaterPhases",
            title: "Cross-check Chat and Email Logs to Support on Demand Later Phases",
            sentence: supportOnDemandLaterPhasesSentence,
            proposed: ["Cross-check the chat and email logs to support on demand later phases", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on demand later phases"],
            expectedDropped: 2
        )
    }

    /// Round 29 P1 regressions:
    /// 1. Compound-modifier phrases (`on call`, `on site`, `on premise(s)`, `on demand`, `in house`)
    ///    MUST check following prepositions NON-recursively in `followedByNounHead` so any
    ///    non-hyphenated prepositional continuation (`"on demand at least three days a week"`,
    ///    `"on demand before Friday"`, `"on demand later today"`) is never mistaken for a noun head,
    ///    while focus adverbial `"in particular"` keeps recursive `isPostRecipientPrepositionalContinuation`
    ///    checking so `"in particular at least three teams"` still drops spurious `"Email logs"`.
    /// 2. Counted rate/frequency phrases (`<count> <day(s)|hour(s)|minute(s)|week(s)|month(s)|year(s)>
    ///    <a|per|each|every>`) in the `at least`/`most`/etc. branch MUST be recognized as valid
    ///    post-recipient continuations (`"at least three days a week"`, `"at least two hours per day"`,
    ///    `"at least one week each quarter"`) while bare `"at least three days"` and
    ///    `"at least three time zones"` continue to drop spurious `"Email logs"`.
    func testRound29OnDemandFrequencyRateContinuationsRegressions() async throws {
        let supportOnDemandAtLeastThreeDaysAWeekSentence = "I'll cross-check the chat and email logs to support on demand at least three days a week so we don't miss the deadline."
        let supportAtLeastThreeDaysAWeekSentence = "I'll cross-check the chat and email logs to support at least three days a week so we don't miss the deadline."
        let supportInParticularAtLeastThreeTeamsSentence = "I'll cross-check the chat and email logs to support in particular at least three teams so we don't miss the deadline."
        let supportAtLeastThreeTimeZonesSentence = "I'll cross-check the chat and email logs to support at least three time zones so we don't miss the deadline."
        let supportOnDemandWorkflowsSentence = "I'll cross-check the chat and email logs to support on demand workflows so we don't miss the deadline."
        let supportOnDemandLaterTodaySentence = "I'll cross-check the chat and email logs to support on demand later today so we don't miss the deadline."

        // Direct MemoryProvenanceVerifier checks: Round 29 positive retention targets
        let retainBothCases: [(sentence: String, secondClaim: String)] = [
            (
                supportOnDemandAtLeastThreeDaysAWeekSentence,
                "Email logs to support on demand at least three days a week"
            ),
            (
                supportAtLeastThreeDaysAWeekSentence,
                "Email logs to support at least three days a week"
            ),
            (
                supportOnDemandLaterTodaySentence,
                "Email logs to support on demand later today"
            ),
            (
                "I'll cross-check the chat and email logs to support at least two hours per day so we don't miss the deadline.",
                "Email logs to support at least two hours per day"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one week each quarter so we don't miss the deadline.",
                "Email logs to support at least one week each quarter"
            ),
            (
                "I'll cross-check the chat and email logs to support in particular at least three days a week so we don't miss the deadline.",
                "Email logs to support in particular at least three days a week"
            ),
            (
                "I'll cross-check the chat and email logs to support on demand before Friday so we don't miss the deadline.",
                "Email logs to support on demand before Friday"
            ),
        ]
        for testCase in retainBothCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Cross-check the chat",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'Cross-check the chat' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.secondClaim,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.secondClaim)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // Direct MemoryProvenanceVerifier checks: negative controls
        let dropEmailLogsCases: [(sentence: String, keep: String)] = [
            (
                supportInParticularAtLeastThreeTeamsSentence,
                "Cross-check the chat and email logs to support in particular at least three teams"
            ),
            (
                supportAtLeastThreeTimeZonesSentence,
                "Cross-check the chat and email logs to support at least three time zones"
            ),
            (
                supportOnDemandWorkflowsSentence,
                "Cross-check the chat and email logs to support on demand workflows"
            ),
            (
                "I'll cross-check the chat and email logs to support at least three days so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least three days"
            ),
        ]
        for testCase in dropEmailLogsCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.keep,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.keep)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // End-to-end MemoryExtractionRouter checks (using full sentences as quotes)
        let now = Date(timeIntervalSince1970: 1_764_997_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round29CrossCheckChatAndEmailLogsToSupportOnDemandAtLeastThreeDaysAWeek",
            title: "Cross-check Chat and Email Logs to Support on Demand at Least Three Days a Week",
            sentence: supportOnDemandAtLeastThreeDaysAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support on demand at least three days a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on demand at least three days a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round29CrossCheckChatAndEmailLogsToSupportAtLeastThreeDaysAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Three Days a Week",
            sentence: supportAtLeastThreeDaysAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least three days a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least three days a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round29CrossCheckChatAndEmailLogsToSupportInParticularAtLeastThreeTeams",
            title: "Cross-check Chat and Email Logs to Support in Particular at Least Three Teams",
            sentence: supportInParticularAtLeastThreeTeamsSentence,
            proposed: ["Cross-check the chat and email logs to support in particular at least three teams", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support in particular at least three teams"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round29CrossCheckChatAndEmailLogsToSupportAtLeastThreeTimeZones",
            title: "Cross-check Chat and Email Logs to Support at Least Three Time Zones",
            sentence: supportAtLeastThreeTimeZonesSentence,
            proposed: ["Cross-check the chat and email logs to support at least three time zones", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least three time zones"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round29CrossCheckChatAndEmailLogsToSupportOnDemandWorkflows",
            title: "Cross-check Chat and Email Logs to Support on Demand Workflows",
            sentence: supportOnDemandWorkflowsSentence,
            proposed: ["Cross-check the chat and email logs to support on demand workflows", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support on demand workflows"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round29CrossCheckChatAndEmailLogsToSupportOnDemandLaterToday",
            title: "Cross-check Chat and Email Logs to Support on Demand Later Today",
            sentence: supportOnDemandLaterTodaySentence,
            proposed: ["Cross-check the chat", "Email logs to support on demand later today", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on demand later today"],
            expectedDropped: 1
        )
    }

    /// Round 30 P1 regression: counted frequency/rate continuations after `at least`/`at most`/etc.
    /// MUST require a real count token (`isFrequencyCountToken`) and a real calendar/scheduling
    /// period noun (`frequencyRatePeriodNouns`) after `singularTimePeriodIntroducers`, rejecting:
    /// 1. Non-count determiner + time unit + non-period noun:
    ///    `"to support at least the hours each employee reported"`
    /// 2. Real count + time unit + non-period noun:
    ///    `"to support at least three hours each employee reported"`
    /// 3. Non-count determiner + `"times"`:
    ///    `"to support at least the times each employee reported"`
    /// While preserving genuine counted frequency/rate continuations:
    /// - `"to support at least three days a week"`
    /// - `"to support on demand at least three days a week"`
    /// - `"to support at least one time each week"`
    func testRound30CountedRateRequiresCountAndPeriodNounRegressions() async throws {
        let supportAtLeastTheHoursEachEmployeeReportedSentence = "I'll cross-check the chat and email logs to support at least the hours each employee reported so we don't miss the deadline."
        let supportAtLeastThreeHoursEachEmployeeReportedSentence = "I'll cross-check the chat and email logs to support at least three hours each employee reported so we don't miss the deadline."
        let supportAtLeastTheTimesEachEmployeeReportedSentence = "I'll cross-check the chat and email logs to support at least the times each employee reported so we don't miss the deadline."
        let supportAtLeastThreeDaysAWeekSentence = "I'll cross-check the chat and email logs to support at least three days a week so we don't miss the deadline."
        let supportOnDemandAtLeastThreeDaysAWeekSentence = "I'll cross-check the chat and email logs to support on demand at least three days a week so we don't miss the deadline."
        let supportAtLeastOneTimeEachWeekSentence = "I'll cross-check the chat and email logs to support at least one time each week so we don't miss the deadline."

        // Direct MemoryProvenanceVerifier checks: negative controls MUST drop spurious "Email logs"
        let dropEmailLogsCases: [(sentence: String, keep: String)] = [
            (
                supportAtLeastTheHoursEachEmployeeReportedSentence,
                "Cross-check the chat and email logs to support at least the hours each employee reported"
            ),
            (
                supportAtLeastThreeHoursEachEmployeeReportedSentence,
                "Cross-check the chat and email logs to support at least three hours each employee reported"
            ),
            (
                supportAtLeastTheTimesEachEmployeeReportedSentence,
                "Cross-check the chat and email logs to support at least the times each employee reported"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time each employee reported so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least one time each employee reported"
            ),
        ]
        for testCase in dropEmailLogsCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.keep,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.keep)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // Direct MemoryProvenanceVerifier checks: positive controls MUST retain both VPs
        let retainBothCases: [(sentence: String, secondClaim: String)] = [
            (
                supportAtLeastThreeDaysAWeekSentence,
                "Email logs to support at least three days a week"
            ),
            (
                supportOnDemandAtLeastThreeDaysAWeekSentence,
                "Email logs to support on demand at least three days a week"
            ),
            (
                supportAtLeastOneTimeEachWeekSentence,
                "Email logs to support at least one time each week"
            ),
            (
                "I'll cross-check the chat and email logs to support at least 2 times so we don't miss the deadline.",
                "Email logs to support at least 2 times"
            ),
        ]
        for testCase in retainBothCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Cross-check the chat",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'Cross-check the chat' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.secondClaim,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.secondClaim)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // End-to-end MemoryExtractionRouter checks (using full sentences as quotes)
        let now = Date(timeIntervalSince1970: 1_764_998_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        try await assertRouterOutcome(
            name: "Round30CrossCheckChatAndEmailLogsToSupportAtLeastTheHoursEachEmployeeReported",
            title: "Cross-check Chat and Email Logs to Support at Least the Hours Each Employee Reported",
            sentence: supportAtLeastTheHoursEachEmployeeReportedSentence,
            proposed: ["Cross-check the chat and email logs to support at least the hours each employee reported", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least the hours each employee reported"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round30CrossCheckChatAndEmailLogsToSupportAtLeastThreeHoursEachEmployeeReported",
            title: "Cross-check Chat and Email Logs to Support at Least Three Hours Each Employee Reported",
            sentence: supportAtLeastThreeHoursEachEmployeeReportedSentence,
            proposed: ["Cross-check the chat and email logs to support at least three hours each employee reported", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least three hours each employee reported"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round30CrossCheckChatAndEmailLogsToSupportAtLeastTheTimesEachEmployeeReported",
            title: "Cross-check Chat and Email Logs to Support at Least the Times Each Employee Reported",
            sentence: supportAtLeastTheTimesEachEmployeeReportedSentence,
            proposed: ["Cross-check the chat and email logs to support at least the times each employee reported", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least the times each employee reported"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round30CrossCheckChatAndEmailLogsToSupportAtLeastThreeDaysAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Three Days a Week",
            sentence: supportAtLeastThreeDaysAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least three days a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least three days a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round30CrossCheckChatAndEmailLogsToSupportOnDemandAtLeastThreeDaysAWeek",
            title: "Cross-check Chat and Email Logs to Support on Demand at Least Three Days a Week",
            sentence: supportOnDemandAtLeastThreeDaysAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support on demand at least three days a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support on demand at least three days a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round30CrossCheckChatAndEmailLogsToSupportAtLeastOneTimeEachWeek",
            title: "Cross-check Chat and Email Logs to Support at Least One Time Each Week",
            sentence: supportAtLeastOneTimeEachWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least one time each week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least one time each week"],
            expectedDropped: 1
        )
    }

    /// Round 31 regression: ALL ordinary spelled-out and numeric cardinal counts (including
    /// `"thirteen"`..`"nineteen"`, `"forty"`..`"ninety"`, `"hundred"`, `"thousand"`, `"dozen"`,
    /// and compound cardinals such as `"twenty-one"`, `"twenty one"`, `"twenty-four"`,
    /// `"a dozen"`, `"a few"`) are recognized in counted frequency/rate continuations:
    /// - `"to support at least 13 times"` / `"to support at least thirteen times"`
    /// - `"to support at least twenty-one times"` / `"to support at least twenty one times"`
    /// - `"to support at least twenty-four hours a day"`
    /// - `"to support at least a few times a week"` / `"to support at least a dozen times"`
    /// While preserving negative controls:
    /// - `"to support at least thirteen time zones"` / `"to support at least twenty-one time zones"`
    /// - `"to support at least the hours each employee reported"`
    /// - `"to support at least thirteen hours each employee reported"`
    func testRound31SpelledOutAndCompoundCardinalCountsRegressions() async throws {
        let supportAtLeast13TimesSentence = "I'll cross-check the chat and email logs to support at least 13 times so we don't miss the deadline."
        let supportAtLeastThirteenTimesSentence = "I'll cross-check the chat and email logs to support at least thirteen times so we don't miss the deadline."
        let supportAtLeastTwentyOneTimesSentence = "I'll cross-check the chat and email logs to support at least twenty-one times so we don't miss the deadline."
        let supportAtLeastTwentyFourHoursADaySentence = "I'll cross-check the chat and email logs to support at least twenty-four hours a day so we don't miss the deadline."
        let supportAtLeastAFewTimesAWeekSentence = "I'll cross-check the chat and email logs to support at least a few times a week so we don't miss the deadline."
        let supportAtLeastThirteenTimeZonesSentence = "I'll cross-check the chat and email logs to support at least thirteen time zones so we don't miss the deadline."
        let supportAtLeastTheHoursEachEmployeeReportedSentence = "I'll cross-check the chat and email logs to support at least the hours each employee reported so we don't miss the deadline."
        let supportAtLeastThirteenHoursEachEmployeeReportedSentence = "I'll cross-check the chat and email logs to support at least thirteen hours each employee reported so we don't miss the deadline."

        // Direct MemoryProvenanceVerifier checks: positive controls MUST retain both VPs
        let retainBothCases: [(sentence: String, secondClaim: String)] = [
            (
                supportAtLeast13TimesSentence,
                "Email logs to support at least 13 times"
            ),
            (
                supportAtLeastThirteenTimesSentence,
                "Email logs to support at least thirteen times"
            ),
            (
                supportAtLeastTwentyOneTimesSentence,
                "Email logs to support at least twenty-one times"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twenty one times so we don't miss the deadline.",
                "Email logs to support at least twenty one times"
            ),
            (
                supportAtLeastTwentyFourHoursADaySentence,
                "Email logs to support at least twenty-four hours a day"
            ),
            (
                supportAtLeastAFewTimesAWeekSentence,
                "Email logs to support at least a few times a week"
            ),
            (
                "I'll cross-check the chat and email logs to support at least a dozen times so we don't miss the deadline.",
                "Email logs to support at least a dozen times"
            ),
            (
                "I'll cross-check the chat and email logs to support at least thirteen days a month so we don't miss the deadline.",
                "Email logs to support at least thirteen days a month"
            ),
            (
                "I'll cross-check the chat and email logs to support at least forty times so we don't miss the deadline.",
                "Email logs to support at least forty times"
            ),
            (
                "I'll cross-check the chat and email logs to support at least two hundred and fifty times so we don't miss the deadline.",
                "Email logs to support at least two hundred and fifty times"
            ),
        ]
        for testCase in retainBothCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Cross-check the chat",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'Cross-check the chat' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.secondClaim,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.secondClaim)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // Direct MemoryProvenanceVerifier checks: negative controls MUST drop spurious "Email logs"
        let dropEmailLogsCases: [(sentence: String, keep: String)] = [
            (
                supportAtLeastThirteenTimeZonesSentence,
                "Cross-check the chat and email logs to support at least thirteen time zones"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twenty-one time zones so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least twenty-one time zones"
            ),
            (
                supportAtLeastTheHoursEachEmployeeReportedSentence,
                "Cross-check the chat and email logs to support at least the hours each employee reported"
            ),
            (
                supportAtLeastThirteenHoursEachEmployeeReportedSentence,
                "Cross-check the chat and email logs to support at least thirteen hours each employee reported"
            ),
            (
                "I'll cross-check the chat and email logs to support at least the times each employee reported so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least the times each employee reported"
            ),
        ]
        for testCase in dropEmailLogsCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.keep,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.keep)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // End-to-end MemoryExtractionRouter checks (using full sentences as quotes)
        let now = Date(timeIntervalSince1970: 1_764_999_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        // 1. Paired Round 31 P1 regression: numeric "13 times" vs spelled-out "thirteen times"
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeast13Times",
            title: "Cross-check Chat and Email Logs to Support at Least 13 Times",
            sentence: supportAtLeast13TimesSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least 13 times", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least 13 times"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimes",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Times",
            sentence: supportAtLeastThirteenTimesSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least thirteen times", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least thirteen times"],
            expectedDropped: 1
        )

        // 2. Compound spelled-out cardinal counts
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastTwentyOneTimes",
            title: "Cross-check Chat and Email Logs to Support at Least Twenty-One Times",
            sentence: supportAtLeastTwentyOneTimesSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least twenty-one times", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least twenty-one times"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastTwentyFourHoursADay",
            title: "Cross-check Chat and Email Logs to Support at Least Twenty-Four Hours a Day",
            sentence: supportAtLeastTwentyFourHoursADaySentence,
            proposed: ["Cross-check the chat", "Email logs to support at least twenty-four hours a day", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least twenty-four hours a day"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastAFewTimesAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least a Few Times a Week",
            sentence: supportAtLeastAFewTimesAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least a few times a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least a few times a week"],
            expectedDropped: 1
        )

        // 3. Negative controls preserved
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimeZones",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Time Zones",
            sentence: supportAtLeastThirteenTimeZonesSentence,
            proposed: ["Cross-check the chat and email logs to support at least thirteen time zones", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least thirteen time zones"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastTheHoursEachEmployeeReported",
            title: "Cross-check Chat and Email Logs to Support at Least the Hours Each Employee Reported",
            sentence: supportAtLeastTheHoursEachEmployeeReportedSentence,
            proposed: ["Cross-check the chat and email logs to support at least the hours each employee reported", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least the hours each employee reported"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round31CrossCheckChatAndEmailLogsToSupportAtLeastThirteenHoursEachEmployeeReported",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Hours Each Employee Reported",
            sentence: supportAtLeastThirteenHoursEachEmployeeReportedSentence,
            proposed: ["Cross-check the chat and email logs to support at least thirteen hours each employee reported", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least thirteen hours each employee reported"],
            expectedDropped: 2
        )
    }

    /// Round 32, Round 33, Round 34 & Round 35 P1 regressions: post-frequency continuation checks
    /// unified across `"times"`, singular `"time"`, counted rate units, and
    /// `"once"`/`"twice"`/`"thrice"` so comparative/multiplier direct objects, hyphenated or bare
    /// compound period modifiers, and malformed trailing calendar qualifiers (`"at least thirteen
    /// times as many customers"`, `"at least 13 times as many customers"`, `"at least thirteen
    /// times the volume"`, `"at least twice as many customers"`, `"at least twice this volume"`,
    /// `"at least twice that load"`, `"at least twice that year-end load"`, `"at least twice this
    /// weekend traffic"`, `"at least twice a day-one launch"`, `"at least twice this customer"`,
    /// `"at least twice next release"`, `"at least once a week this month-end close"`, `"at least
    /// once a week each employee reported"`) are NOT misread as recipient frequency continuations
    /// after bare `"to support"`, while real frequency/rate, deictic-period, and bounded trailing
    /// calendar-qualifier continuations (`"at least thirteen times"`, `"at least thirteen times a
    /// week"`, `"at least thirteen times this month"`, `"at least twice a week"`, `"at least twice
    /// this week"`, `"at least twice this week before Friday"`, `"at least twice next week"`, `"at
    /// least once that day"`, `"at least once a week this month"`, `"at least once a week this
    /// month before Friday"`, `"at least once a week every month"`, `"at least three days a week
    /// next quarter"`) remain intact.
    func testRound32MultiplierAsManyCustomersVsFrequencyTimesRegressions() async throws {
        let supportAtLeastThirteenTimesAsManyCustomersSentence = "I'll cross-check the chat and email logs to support at least thirteen times as many customers so we don't miss the deadline."
        let supportAtLeast13TimesAsManyCustomersSentence = "I'll cross-check the chat and email logs to support at least 13 times as many customers so we don't miss the deadline."
        let supportAtLeastThirteenTimesTheVolumeSentence = "I'll cross-check the chat and email logs to support at least thirteen times the volume so we don't miss the deadline."
        let supportAtLeastTwiceAsManyCustomersSentence = "I'll cross-check the chat and email logs to support at least twice as many customers so we don't miss the deadline."
        let supportAtLeastTwiceThisVolumeSentence = "I'll cross-check the chat and email logs to support at least twice this volume so we don't miss the deadline."
        let supportAtLeastTwiceThatYearEndLoadSentence = "I'll cross-check the chat and email logs to support at least twice that year-end load so we don't miss the deadline."

        let supportAtLeastThirteenTimesSentence = "I'll cross-check the chat and email logs to support at least thirteen times so we don't miss the deadline."
        let supportAtLeastThirteenTimesAWeekSentence = "I'll cross-check the chat and email logs to support at least thirteen times a week so we don't miss the deadline."
        let supportAtLeastTwiceAWeekSentence = "I'll cross-check the chat and email logs to support at least twice a week so we don't miss the deadline."
        let supportAtLeastTwiceThisWeekSentence = "I'll cross-check the chat and email logs to support at least twice this week so we don't miss the deadline."
        let supportAtLeastTwiceThisWeekBeforeFridaySentence = "I'll cross-check the chat and email logs to support at least twice this week before Friday so we don't miss the deadline."
        let supportAtLeastTwiceNextWeekSentence = "I'll cross-check the chat and email logs to support at least twice next week so we don't miss the deadline."
        let supportAtLeastThirteenTimesThisMonthSentence = "I'll cross-check the chat and email logs to support at least thirteen times this month so we don't miss the deadline."
        let supportAtLeastOnceAWeekThisMonthSentence = "I'll cross-check the chat and email logs to support at least once a week this month so we don't miss the deadline."

        // Direct MemoryProvenanceVerifier checks: multiplier/comparative negative controls MUST
        // drop spurious "Email logs" and "Miss the deadline", retaining the combined commitment.
        let dropEmailLogsCases: [(sentence: String, keep: String)] = [
            (
                supportAtLeastThirteenTimesAsManyCustomersSentence,
                "Cross-check the chat and email logs to support at least thirteen times as many customers"
            ),
            (
                supportAtLeast13TimesAsManyCustomersSentence,
                "Cross-check the chat and email logs to support at least 13 times as many customers"
            ),
            (
                supportAtLeastThirteenTimesTheVolumeSentence,
                "Cross-check the chat and email logs to support at least thirteen times the volume"
            ),
            (
                supportAtLeastTwiceAsManyCustomersSentence,
                "Cross-check the chat and email logs to support at least twice as many customers"
            ),
            (
                "I'll cross-check the chat and email logs to support at least thirteen times more customers so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least thirteen times more customers"
            ),
            (
                "I'll cross-check the chat and email logs to support at least thirteen times a customer so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least thirteen times a customer"
            ),
            (
                "I'll cross-check the chat and email logs to support at least thirteen times on-call engineers so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least thirteen times on-call engineers"
            ),
            (
                "I'll cross-check the chat and email logs to support at least one time as many customers so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least one time as many customers"
            ),
            (
                supportAtLeastTwiceThisVolumeSentence,
                "Cross-check the chat and email logs to support at least twice this volume"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twice that load so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least twice that load"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twice this customer so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least twice this customer"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twice next release so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least twice next release"
            ),
            (
                supportAtLeastTwiceThatYearEndLoadSentence,
                "Cross-check the chat and email logs to support at least twice that year-end load"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twice this weekend traffic so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least twice this weekend traffic"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twice a day-one launch so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least twice a day-one launch"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once a week this month-end close so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least once a week this month-end close"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once a week each employee reported so we don't miss the deadline.",
                "Cross-check the chat and email logs to support at least once a week each employee reported"
            ),
        ]
        for testCase in dropEmailLogsCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.keep,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.keep)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Email logs",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Spurious 'Email logs' MUST be rejected for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // Direct MemoryProvenanceVerifier checks: genuine frequency continuations MUST retain both
        // commitments while still rejecting the negated subordinate clause.
        let retainBothCases: [(sentence: String, secondClaim: String)] = [
            (
                supportAtLeastThirteenTimesSentence,
                "Email logs to support at least thirteen times"
            ),
            (
                supportAtLeastThirteenTimesAWeekSentence,
                "Email logs to support at least thirteen times a week"
            ),
            (
                supportAtLeastTwiceAWeekSentence,
                "Email logs to support at least twice a week"
            ),
            (
                supportAtLeastTwiceThisWeekSentence,
                "Email logs to support at least twice this week"
            ),
            (
                supportAtLeastTwiceThisWeekBeforeFridaySentence,
                "Email logs to support at least twice this week before Friday"
            ),
            (
                supportAtLeastTwiceNextWeekSentence,
                "Email logs to support at least twice next week"
            ),
            (
                supportAtLeastThirteenTimesThisMonthSentence,
                "Email logs to support at least thirteen times this month"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once next quarter so we don't miss the deadline.",
                "Email logs to support at least once next quarter"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once that day so we don't miss the deadline.",
                "Email logs to support at least once that day"
            ),
            (
                "I'll cross-check the chat and email logs to support at least thirteen times before Friday so we don't miss the deadline.",
                "Email logs to support at least thirteen times before Friday"
            ),
            (
                "I'll cross-check the chat and email logs to support at least twice daily before Friday so we don't miss the deadline.",
                "Email logs to support at least twice daily before Friday"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once later today so we don't miss the deadline.",
                "Email logs to support at least once later today"
            ),
            (
                supportAtLeastOnceAWeekThisMonthSentence,
                "Email logs to support at least once a week this month"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once a week this month before Friday so we don't miss the deadline.",
                "Email logs to support at least once a week this month before Friday"
            ),
            (
                "I'll cross-check the chat and email logs to support at least once a week every month so we don't miss the deadline.",
                "Email logs to support at least once a week every month"
            ),
            (
                "I'll cross-check the chat and email logs to support at least three days a week next quarter so we don't miss the deadline.",
                "Email logs to support at least three days a week next quarter"
            ),
        ]
        for testCase in retainBothCases {
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Cross-check the chat",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'Cross-check the chat' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertFalse(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: testCase.secondClaim,
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "'\(testCase.secondClaim)' MUST be retained for: \(testCase.sentence)"
            )
            XCTAssertTrue(
                MemoryProvenanceVerifier.isNegatedCommitment(
                    claimText: "Miss the deadline",
                    quote: testCase.sentence,
                    enclosingClause: testCase.sentence,
                    explicitNegated: false
                ),
                "Negated subordinate 'Miss the deadline' MUST be rejected for: \(testCase.sentence)"
            )
        }

        // End-to-end MemoryExtractionRouter checks (using full sentences as quotes)
        let now = Date(timeIntervalSince1970: 1_765_005_000)
        func assertRouterOutcome(
            name: String,
            title: String,
            sentence: String,
            proposed: [String],
            expectedStored: Set<String>,
            expectedDropped: Int,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let paths = makeIsolatedPaths(name: name)
            let store = MemoryStore(paths: paths)
            let snap = MemorySourceSnapshot.memo(.init(
                id: UUID(),
                title: title,
                text: sentence,
                distilledText: nil,
                date: now
            ))
            _ = try await store.upsertSource(snap.buildIndexedPayload())
            try await store.markReconciled(at: now)
            let control = try await store.controlState()
            let req = try XCTUnwrap(
                MemoryExtractionRequest.from(snapshot: snap, workspaceGeneration: control.workspaceGeneration),
                file: file,
                line: line
            )

            let commitmentsJSON = proposed
                .map { #"{"text": "\#($0)", "quote": "\#(sentence)", "owner": "self", "negated": false}"# }
                .joined(separator: ",\n")
            let payload = """
            {
              "commitments": [
                \(commitmentsJSON)
              ],
              "decisions": [], "facts": [], "open_questions": [], "topics": [], "people_mentions": []
            }
            """

            let router = MemoryExtractionRouter(
                store: store,
                policyProvider: { MemoryExtractionPolicySnapshot(aiProcessingMode: .apple, memoryAIExtractionEnabled: true) },
                appleExtractor: AppleIntelligenceMemoryExtractor(
                    isAvailable: { true },
                    generate: { _, _ in payload }
                )
            )

            let outcome = await router.extractAndCommit(req)
            guard case .enriched(_, _, let stats) = outcome else {
                XCTFail("Expected enriched outcome for \(name), got \(outcome)", file: file, line: line)
                MemoryQueryService.evictCachedReader(for: paths)
                await store.checkpointAndClose()
                return
            }
            XCTAssertEqual(stats.verifiedClaims, expectedStored.count, "Verified claim count mismatch for \(name)", file: file, line: line)
            XCTAssertEqual(stats.droppedNegatedCommitments, expectedDropped, "Dropped negated count mismatch for \(name)", file: file, line: line)

            let query = MemoryQueryService(paths: paths)
            let storedTexts = Set(query.listCommitments().commitments.map(\.text))
            XCTAssertEqual(storedTexts, expectedStored, "Stored commitments mismatch for \(name)", file: file, line: line)

            MemoryQueryService.evictCachedReader(for: paths)
            await store.checkpointAndClose()
        }

        // 1. Round 32 P1 exact negative control
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimesAsManyCustomers",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Times as Many Customers",
            sentence: supportAtLeastThirteenTimesAsManyCustomersSentence,
            proposed: ["Cross-check the chat and email logs to support at least thirteen times as many customers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least thirteen times as many customers"],
            expectedDropped: 2
        )

        // 2. Additional multiplier negative controls
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeast13TimesAsManyCustomers",
            title: "Cross-check Chat and Email Logs to Support at Least 13 Times as Many Customers",
            sentence: supportAtLeast13TimesAsManyCustomersSentence,
            proposed: ["Cross-check the chat and email logs to support at least 13 times as many customers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least 13 times as many customers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimesTheVolume",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Times the Volume",
            sentence: supportAtLeastThirteenTimesTheVolumeSentence,
            proposed: ["Cross-check the chat and email logs to support at least thirteen times the volume", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least thirteen times the volume"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeastTwiceAsManyCustomers",
            title: "Cross-check Chat and Email Logs to Support at Least Twice as Many Customers",
            sentence: supportAtLeastTwiceAsManyCustomersSentence,
            proposed: ["Cross-check the chat and email logs to support at least twice as many customers", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least twice as many customers"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round33CrossCheckChatAndEmailLogsToSupportAtLeastTwiceThisVolume",
            title: "Cross-check Chat and Email Logs to Support at Least Twice This Volume",
            sentence: supportAtLeastTwiceThisVolumeSentence,
            proposed: ["Cross-check the chat and email logs to support at least twice this volume", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least twice this volume"],
            expectedDropped: 2
        )
        try await assertRouterOutcome(
            name: "Round34CrossCheckChatAndEmailLogsToSupportAtLeastTwiceThatYearEndLoad",
            title: "Cross-check Chat and Email Logs to Support at Least Twice That Year-End Load",
            sentence: supportAtLeastTwiceThatYearEndLoadSentence,
            proposed: ["Cross-check the chat and email logs to support at least twice that year-end load", "Email logs", "Miss the deadline"],
            expectedStored: ["Cross-check the chat and email logs to support at least twice that year-end load"],
            expectedDropped: 2
        )

        // 3. Positive frequency controls (Round 32 + Round 33 deictic period continuations)
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimes",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Times",
            sentence: supportAtLeastThirteenTimesSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least thirteen times", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least thirteen times"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimesAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Times a Week",
            sentence: supportAtLeastThirteenTimesAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least thirteen times a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least thirteen times a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round32CrossCheckChatAndEmailLogsToSupportAtLeastTwiceAWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Twice a Week",
            sentence: supportAtLeastTwiceAWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least twice a week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least twice a week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round33CrossCheckChatAndEmailLogsToSupportAtLeastTwiceThisWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Twice This Week",
            sentence: supportAtLeastTwiceThisWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least twice this week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least twice this week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round34CrossCheckChatAndEmailLogsToSupportAtLeastTwiceThisWeekBeforeFriday",
            title: "Cross-check Chat and Email Logs to Support at Least Twice This Week Before Friday",
            sentence: supportAtLeastTwiceThisWeekBeforeFridaySentence,
            proposed: ["Cross-check the chat", "Email logs to support at least twice this week before Friday", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least twice this week before Friday"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round33CrossCheckChatAndEmailLogsToSupportAtLeastTwiceNextWeek",
            title: "Cross-check Chat and Email Logs to Support at Least Twice Next Week",
            sentence: supportAtLeastTwiceNextWeekSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least twice next week", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least twice next week"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round33CrossCheckChatAndEmailLogsToSupportAtLeastThirteenTimesThisMonth",
            title: "Cross-check Chat and Email Logs to Support at Least Thirteen Times This Month",
            sentence: supportAtLeastThirteenTimesThisMonthSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least thirteen times this month", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least thirteen times this month"],
            expectedDropped: 1
        )
        try await assertRouterOutcome(
            name: "Round35CrossCheckChatAndEmailLogsToSupportAtLeastOnceAWeekThisMonth",
            title: "Cross-check Chat and Email Logs to Support at Least Once a Week This Month",
            sentence: supportAtLeastOnceAWeekThisMonthSentence,
            proposed: ["Cross-check the chat", "Email logs to support at least once a week this month", "Miss the deadline"],
            expectedStored: ["Cross-check the chat", "Email logs to support at least once a week this month"],
            expectedDropped: 1
        )
    }

    // MARK: - Helpers

    private func makeIsolatedPaths(name: String) -> MemoryStoragePaths {
        let storeURL = tempRoot.appendingPathComponent("\(name).store")
        let dir = tempRoot.appendingPathComponent("\(name)Mem", isDirectory: true)
        return MemoryStoragePaths.resolve(forStoreURL: storeURL, directoryOverride: dir)
    }

    private func makeSeededSingleMeetingStore(
        name: String
    ) async throws -> (MemoryStore, MemorySourceSnapshot, MemoryExtractionRequest) {
        let paths = makeIsolatedPaths(name: name)
        let store = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_761_050_000)
        let transcript = """
        ## Transcript

        **You** (00:00:10) <!-- speaker: you -->
        I'll deliver the HIPAA encryption audit report by 2026-08-20.
        """
        let meeting = MemorySourceSnapshot.MeetingSnapshot(
            id: UUID(),
            displayTitle: "HIPAA Audit Sync",
            startedAt: now,
            endedAt: now.addingTimeInterval(1800),
            detectedApp: "Zoom",
            organizerName: "You",
            attendeeNames: ["Alice Security"],
            attendeeEmails: ["alice@acme.com"],
            speakerAliases: [:],
            userNotes: nil,
            postMeetingNotes: nil,
            actionItems: [],
            activeTranscriptKind: "refined",
            activeTranscriptContent: transcript,
            sourceUpdatedAt: now.addingTimeInterval(1800)
        )
        let snapshot = MemorySourceSnapshot.meeting(meeting)
        _ = try await store.upsertSource(snapshot.buildIndexedPayload())
        try await store.markReconciled(at: now)
        let control = try await store.controlState()
        let request = try XCTUnwrap(MemoryExtractionRequest.from(snapshot: snapshot, workspaceGeneration: control.workspaceGeneration))
        return (store, snapshot, request)
    }

    private func makeOpenAIEnvelope(content: String) -> Data {
        let obj: [String: Any] = [
            "choices": [
                ["message": ["content": content]],
            ],
            "usage": [
                "prompt_tokens": 120,
                "completion_tokens": 80,
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    private func makeCitationResolver(for snapshots: [MemorySourceSnapshot]) -> MemoryCitationResolver {
        let lookup: [String: MemorySourceSnapshot] = Dictionary(
            uniqueKeysWithValues: snapshots.map { ("\($0.sourceType.rawValue)|\($0.sourceID.lowercased())", $0) }
        )
        return MemoryCitationResolver { sourceType, sourceID in
            lookup["\(sourceType.rawValue)|\(sourceID.lowercased())"]
        }
    }
}

// MARK: - Test Doubles

private struct EvalStaticInventoryProvider: MemoryInventoryProvider {
    let snapshots: [MemorySourceSnapshot]

    func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
        snapshots
    }

    func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
        let lower = id.uuidString.lowercased()
        return snapshots.first { $0.sourceType == type && $0.sourceID == lower }
    }
}

private struct GatedSingleFetchInventoryProvider: MemoryInventoryProvider {
    let snapshots: [MemorySourceSnapshot]
    let onFetchEntered: @Sendable () async -> Void
    let waitBeforeReturning: @Sendable () async -> Void

    func fetchAllSnapshotsChecked() async throws -> [MemorySourceSnapshot] {
        snapshots
    }

    func fetchSnapshotChecked(type: MemorySourceType, id: UUID) async throws -> MemorySourceSnapshot? {
        await onFetchEntered()
        await waitBeforeReturning()
        let lower = id.uuidString.lowercased()
        return snapshots.first { $0.sourceType == type && $0.sourceID == lower }
    }
}

private final class SpyMemoryHTTPTransport: MemoryHTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler = { req in
        let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(), resp)
    }) {
        self.handler = handler
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    var recordedURLs: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return requests.compactMap(\.url)
    }

    var recordedBodies: [String] {
        lock.lock()
        defer { lock.unlock() }
        return requests.compactMap { req in
            req.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    private func recordRequest(_ request: URLRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordRequest(request)
        return try await handler(request)
    }
}

private final class AtomicCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        _ = incrementAndGet()
    }

    func incrementAndGet() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private final class AtomicBoolState: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool

    init(_ initial: Bool) { self.flag = initial }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        flag = newValue
    }
}

private final class AtomicStringState: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String

    init(_ initial: String) { self.text = initial }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return text
    }

    func set(_ newValue: String) {
        lock.lock()
        defer { lock.unlock() }
        text = newValue
    }
}

private final class MutablePolicyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: MemoryExtractionPolicySnapshot

    init(_ initial: MemoryExtractionPolicySnapshot) { self.snapshot = initial }

    func get() -> MemoryExtractionPolicySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func set(_ next: MemoryExtractionPolicySnapshot) {
        lock.lock()
        defer { lock.unlock() }
        snapshot = next
    }
}

private final class MutableDateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ initial: Date) { self.date = initial }

    func get() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return date
    }

    func set(_ next: Date) {
        lock.lock()
        defer { lock.unlock() }
        date = next
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume()
        }
    }
}
