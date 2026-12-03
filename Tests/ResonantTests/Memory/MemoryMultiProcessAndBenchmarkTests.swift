import Darwin
import Foundation
import XCTest
@testable import Resonant

final class MemoryMultiProcessAndBenchmarkTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantMemoryMultiProcBench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    /// Real multi-process WAL test spawning the built `Resonant --mcp` binary against an
    /// isolated `RESONANT_DEVELOPMENT_STORE_PATH`. Verifies live WAL reads across processes,
    /// generation rotation on clearAndPause & rebuild, and ZERO leaked forgotten rows in a
    /// long-lived `--mcp` reader process.
    func testRealMultiProcessMCPSubprocessWALReadsAndGenerationRotation() async throws {
        let binaryURL = try locateBuiltResonantBinary()
        let storeURL = tempRoot.appendingPathComponent("MultiProc.store")
        let paths = MemoryStoragePaths.resolve(forStoreURL: storeURL)
        defer {
            try? FileManager.default.removeItem(at: paths.workspaceDirectory)
        }

        // Seed initial memory DB from parent writer process.
        let writer = MemoryStore(paths: paths)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let initialID = UUID().uuidString.lowercased()
        let forgottenID = UUID().uuidString.lowercased()

        let initialPayload = makeDictationPayload(
            id: initialID,
            text: "Alpha multiproc_wal_initial_token committed before MCP launch.",
            date: now
        )
        let forgottenPayload = makeDictationPayload(
            id: forgottenID,
            text: "Secret multiproc_forgotten_token that must vanish on clear and rebuild.",
            date: now
        )
        _ = try await writer.upsertSource(initialPayload)
        _ = try await writer.upsertSource(forgottenPayload)
        try await writer.markReconciled(at: now)

        // Spawn long-lived `Resonant --mcp` child process pointed at the exact same store URL.
        let process = Process()
        process.executableURL = binaryURL
        process.arguments = ["--mcp"]
        var env = ProcessInfo.processInfo.environment
        env["RESONANT_DEVELOPMENT_STORE_PATH"] = storeURL.path
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        defer {
            stdinPipe.fileHandleForWriting.closeFile()
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
        }

        let reader = MCPSubprocessLineReader(fileHandle: stdoutPipe.fileHandleForReading)

        func sendRPC(_ payload: [String: Any]) throws -> [String: Any] {
            let data = try JSONSerialization.data(withJSONObject: payload)
            stdinPipe.fileHandleForWriting.write(data)
            stdinPipe.fileHandleForWriting.write(Data("\n".utf8))
            guard let line = reader.readLine(timeoutSeconds: 15),
                  let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                let errData = stderrPipe.fileHandleForReading.availableData
                let errText = String(data: errData, encoding: .utf8) ?? ""
                XCTFail("Did not receive valid JSON-RPC response from Resonant --mcp. stderr=\(errText)")
                return [:]
            }
            return obj
        }

        // 1. Initialize MCP session.
        let initResp = try sendRPC([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "MemoryMultiProcessTest", "version": "1.0"]
            ]
        ])
        XCTAssertNotNil(initResp["result"])

        // 2. Query memory_status and memory_search via long-lived --mcp subprocess.
        let status1Text = try extractMCPToolText(sendRPC([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": ["name": "memory_status", "arguments": [:]]
        ]))
        XCTAssertTrue(status1Text.contains("**State:** ready"), "Got: \(status1Text)")
        XCTAssertTrue(status1Text.contains("2 dictations"), "Got: \(status1Text)")

        let search1Text = try extractMCPToolText(sendRPC([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": ["name": "memory_search", "arguments": ["query": "multiproc_forgotten_token"]]
        ]))
        XCTAssertTrue(search1Text.contains("dictation:\(forgottenID)"), "Expected source UUID in citation: \(search1Text)")
        XCTAssertTrue(search1Text.contains("that must vanish on clear and rebuild"), "Expected unique quote text distinct from query: \(search1Text)")
        XCTAssertTrue(search1Text.contains("[untrusted workspace quote]"), "Got: \(search1Text)")

        // 3. Parent writer commits a NEW row over WAL while --mcp stays alive (no checkpoint!).
        let liveID = UUID().uuidString.lowercased()
        let livePayload = makeDictationPayload(
            id: liveID,
            text: "Live concurrent multiproc_live_wal_token written while MCP reader is open.",
            date: now.addingTimeInterval(60)
        )
        _ = try await writer.upsertSource(livePayload)

        let search2Text = try extractMCPToolText(sendRPC([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": ["name": "memory_search", "arguments": ["query": "multiproc_live_wal_token"]]
        ]))
        XCTAssertTrue(search2Text.contains("dictation:\(liveID)"), "Expected live source UUID in citation: \(search2Text)")
        XCTAssertTrue(search2Text.contains("written while MCP reader is open"), "Long-lived reader must see live WAL quote distinct from query: \(search2Text)")

        // 4. Parent writer runs clearAndPause() -> long-lived --mcp MUST immediately report paused and leak ZERO rows!
        try await writer.clearAndPause(now: now.addingTimeInterval(120))

        let pausedSearchText = try extractMCPToolText(sendRPC([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": ["name": "memory_search", "arguments": ["query": "multiproc_forgotten_token"]]
        ]))
        XCTAssertTrue(pausedSearchText.contains("status: paused"), "Got: \(pausedSearchText)")
        XCTAssertFalse(pausedSearchText.contains(forgottenID), "Forgotten source UUID leaked while paused!")
        XCTAssertFalse(pausedSearchText.contains("that must vanish on clear"), "Forgotten quote leaked while paused!")

        // 5. Parent writer rebuilds WITHOUT the forgotten row -> long-lived --mcp reopens new inode/generation with ZERO leaked forgotten rows!
        try await writer.resumeFromPause(now: now.addingTimeInterval(180))
        try await writer.rebuild(with: [initialPayload, livePayload], now: now.addingTimeInterval(180))

        let postRebuildForgottenText = try extractMCPToolText(sendRPC([
            "jsonrpc": "2.0",
            "id": 6,
            "method": "tools/call",
            "params": ["name": "memory_search", "arguments": ["query": "multiproc_forgotten_token"]]
        ]))
        XCTAssertTrue(postRebuildForgottenText.contains("No memory results found"), "Forgotten row must NOT leak after rebuild: \(postRebuildForgottenText)")
        XCTAssertFalse(postRebuildForgottenText.contains(forgottenID))

        let postRebuildSurvivingText = try extractMCPToolText(sendRPC([
            "jsonrpc": "2.0",
            "id": 7,
            "method": "tools/call",
            "params": ["name": "memory_search", "arguments": ["query": "multiproc_wal_initial_token"]]
        ]))
        XCTAssertTrue(postRebuildSurvivingText.contains("dictation:\(initialID)"), "Surviving source UUID should appear after rebuild: \(postRebuildSurvivingText)")
        XCTAssertTrue(postRebuildSurvivingText.contains("committed before MCP launch"), "Surviving quote distinct from query should appear after rebuild: \(postRebuildSurvivingText)")

        await writer.checkpointAndClose()
    }

    /// 10,000-chunk FTS5 latency benchmark sanity check: asserts p95 < 50ms.
    func testTenThousandChunkFTS5QueryP95LatencyUnder50ms() async throws {
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("Bench10k.store"),
            directoryOverride: tempRoot.appendingPathComponent("Bench10kMem", isDirectory: true)
        )
        let store = MemoryStore(paths: paths)
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)

        let topics = [
            "kubernetes", "postgres", "onboarding", "billing", "roadmap",
            "security", "latency", "swiftdata", "sqlite", "diarization",
            "calendar", "analytics", "retention", "deployment", "incident",
            "architecture", "marketing", "design", "accessibility", "benchmark",
        ]
        let speakers = ["Alice", "Bob", "Carol", "Dave", "You"]

        // Build 200 meetings x 50 chunks each = 10,000 chunks.
        var payloads: [MemoryIndexedSourcePayload] = []
        payloads.reserveCapacity(200)
        for m in 0..<200 {
            let sourceID = UUID().uuidString.lowercased()
            let topicA = topics[m % topics.count]
            let topicB = topics[(m * 7 + 3) % topics.count]
            var chunks: [MemoryIndexedChunk] = []
            chunks.reserveCapacity(50)
            var byteOffset = 0
            for c in 0..<50 {
                let speaker = speakers[(m + c) % speakers.count]
                let extraKeyword = (m % 25 == 0 && c == 17) ? "needle_milestone_\(m)" : "sprint_\(c % 12)"
                let text = "Discussion item \(c) about \(topicA) and \(topicB) reliability metrics \(extraKeyword) with owner \(speaker)."
                let byteLen = text.utf8.count
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.transcript,
                    chunkIndex: c,
                    byteStart: byteOffset,
                    byteEnd: byteOffset + byteLen,
                    speakerKey: speaker == "You" ? "you" : "participant:SPEAKER_\(c % 4)",
                    speakerLabel: speaker,
                    timestampSec: Double(c * 15),
                    text: text
                ))
                byteOffset += byteLen + 1
            }
            payloads.append(MemoryIndexedSourcePayload(
                sourceType: .meeting,
                sourceID: sourceID,
                revisionHash: "bench-rev-\(m)",
                sourceUpdatedAt: baseDate.addingTimeInterval(Double(m * 3600)),
                startedAt: baseDate.addingTimeInterval(Double(m * 3600)),
                endedAt: baseDate.addingTimeInterval(Double(m * 3600 + 1800)),
                title: "Meeting \(m): \(topicA.capitalized) & \(topicB.capitalized)",
                appName: "Zoom",
                extractionStatus: "deterministic",
                extractorVersion: MemorySchemaConstants.extractorVersion,
                chunks: chunks,
                mentions: [],
                claims: []
            ))
        }

        try await store.rebuild(with: payloads, now: baseDate)
        try await store.verifyFTS5Integrity()

        let queryService = MemoryQueryService(paths: paths, clock: { baseDate.addingTimeInterval(200 * 3600) })
        let status = queryService.status()
        XCTAssertEqual(status.chunkCount, 10_000)

        // Warm up once, then run 50 varied queries (each matching real multi-term pairs across 10k chunks) and measure p50 / p95.
        _ = queryService.search(.init(query: "\(topics[0]) \(topics[3])", limit: 20))

        let sampleQueries: [String] = (0..<9).map { idx in
            "\(topics[idx]) \(topics[(idx * 7 + 3) % topics.count])"
        } + ["needle_milestone_50"]

        var durationsMs: [Double] = []
        durationsMs.reserveCapacity(50)
        for i in 0..<50 {
            let q = sampleQueries[i % sampleQueries.count]
            let start = CFAbsoluteTimeGetCurrent()
            let resp = queryService.search(.init(query: q, limit: 20))
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            XCTAssertEqual(resp.status, .ready)
            XCTAssertFalse(resp.hits.isEmpty, "Expected hits for benchmark query '\(q)'")
            durationsMs.append(elapsedMs)
        }

        durationsMs.sort()
        let p50 = durationsMs[durationsMs.count / 2]
        let p95Index = min(durationsMs.count - 1, Int(ceil(Double(durationsMs.count) * 0.95)) - 1)
        let p95 = durationsMs[p95Index]
        let maxMs = durationsMs.last ?? 0
        print(String(format: "[MemoryBenchmark 10k chunks] p50=%.2fms p95=%.2fms max=%.2fms", p50, p95, maxMs))
        XCTAssertLessThan(p95, 50.0, "10k-chunk FTS5 p95 latency (\(p95)ms) must be under 50ms")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    /// Exit-Gate Benchmark: 10,000-chunk cold & warm p95 latency for `memory_search`,
    /// `get_person_brief`, and `get_topic_context` (including full packet serialization &
    /// concurrent WAL writes), plus incremental physical memory footprint (`phys_footprint <= 50 MB`).
    func testTenThousandChunkExitGateLatencyPacketsAndMemoryFootprint() async throws {
        let paths = MemoryStoragePaths.resolve(
            forStoreURL: tempRoot.appendingPathComponent("ExitGate10k.store"),
            directoryOverride: tempRoot.appendingPathComponent("ExitGate10kMem", isDirectory: true)
        )
        let store = MemoryStore(paths: paths)
        let baseDate = Date(timeIntervalSince1970: 1_762_500_000)

        let topics = [
            "kubernetes", "postgres", "onboarding", "billing", "roadmap",
            "security", "latency", "swiftdata", "sqlite", "diarization",
            "calendar", "analytics", "retention", "deployment", "incident",
            "architecture", "marketing", "design", "accessibility", "benchmark",
        ]
        let people: [(name: String, email: String)] = [
            ("Alice Chen", "alice.chen@acme.com"),
            ("Bob Rivera", "bob.rivera@acme.com"),
            ("Carol Nair", "carol.nair@acme.com"),
            ("Dave Kowalski", "dave.kowalski@acme.com"),
            ("Elena Rossi", "elena.rossi@acme.com"),
            ("Farid Patel", "farid.patel@acme.com"),
            ("Grace Kim", "grace.kim@acme.com"),
            ("Hiroshi Sato", "hiroshi.sato@acme.com"),
        ]

        // Seed 200 meetings x 50 chunks = 10,000 chunks with real mentions, commitments, and snapshots.
        var payloads: [MemoryIndexedSourcePayload] = []
        var snapshotLookup: [String: MemorySourceSnapshot] = [:]
        payloads.reserveCapacity(200)

        for m in 0..<200 {
            let meetingID = UUID()
            let sourceID = meetingID.uuidString.lowercased()
            let topicA = topics[m % topics.count]
            let topicB = topics[(m * 7 + 3) % topics.count]
            let personA = people[m % people.count]
            let personB = people[(m + 3) % people.count]

            var transcriptLines: [String] = []
            transcriptLines.reserveCapacity(50)
            var chunks: [MemoryIndexedChunk] = []
            chunks.reserveCapacity(50)
            var byteOffset = 0

            for c in 0..<50 {
                let speaker = (c % 2 == 0) ? personA : personB
                let extra = (m % 20 == 0 && c == 12) ? "exit_gate_needle_\(m)" : "sprint_\(c % 10)"
                let line = "Update \(c) on \(topicA) and \(topicB) reliability \(extra) owned by \(speaker.name)."
                let byteLen = line.utf8.count
                transcriptLines.append(line)
                chunks.append(MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.transcript,
                    chunkIndex: c,
                    byteStart: byteOffset,
                    byteEnd: byteOffset + byteLen,
                    speakerKey: "participant:SPEAKER_\(c % 2)",
                    speakerLabel: speaker.name,
                    timestampSec: Double(c * 15),
                    text: line
                ))
                byteOffset += byteLen + 1
            }

            let joinedTranscript = transcriptLines.joined(separator: "\n")
            let started = baseDate.addingTimeInterval(Double(m * 3600))
            let ended = started.addingTimeInterval(1800)
            let snap = MemorySourceSnapshot.meeting(.init(
                id: meetingID,
                displayTitle: "Sync \(m): \(topicA.capitalized) & \(topicB.capitalized)",
                startedAt: started,
                endedAt: ended,
                detectedApp: "Zoom",
                organizerName: personA.name,
                attendeeNames: [personA.name, personB.name],
                attendeeEmails: [personA.email, personB.email],
                speakerAliases: ["participant:SPEAKER_0": personA.name, "participant:SPEAKER_1": personB.name],
                userNotes: nil,
                postMeetingNotes: nil,
                actionItems: [],
                activeTranscriptKind: "refined",
                activeTranscriptContent: joinedTranscript,
                sourceUpdatedAt: ended
            ))
            let revHash = snap.revisionHash()
            snapshotLookup["meeting|\(sourceID)"] = snap

            let mentions: [MemorySourceMention] = [
                MemorySourceMention(
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: "email:\(personA.email)",
                    keyOrigin: MemoryKeyOrigin.email,
                    displayName: personA.name,
                    email: personA.email,
                    domain: "acme.com",
                    role: "attendee",
                    byteStart: nil,
                    byteEnd: nil,
                    timestampSec: nil
                ),
                MemorySourceMention(
                    entityKind: MemoryEntityKind.person.rawValue,
                    rawKey: "email:\(personB.email)",
                    keyOrigin: MemoryKeyOrigin.email,
                    displayName: personB.name,
                    email: personB.email,
                    domain: "acme.com",
                    role: "attendee",
                    byteStart: nil,
                    byteEnd: nil,
                    timestampSec: nil
                ),
                MemorySourceMention(
                    entityKind: MemoryEntityKind.topic.rawValue,
                    rawKey: "topic:\(topicA)",
                    keyOrigin: MemoryKeyOrigin.topicLabel,
                    displayName: topicA.capitalized,
                    email: nil,
                    domain: nil,
                    role: "topic",
                    byteStart: nil,
                    byteEnd: nil,
                    timestampSec: nil
                ),
            ]
            let firstChunk = chunks[0]
            let claims: [MemoryClaimObservation] = [
                MemoryClaimObservation(
                    stableItemID: "meeting:\(sourceID):llm:commitment:bench",
                    kind: "commitment",
                    origin: "extracted_llm",
                    text: "Follow up on \(topicA) reliability for sync \(m)",
                    ownerRawKey: "email:\(personA.email)",
                    ownerRole: MemoryClaimOwnerRole.other.rawValue,
                    counterpartyRawKey: nil,
                    topicRawKey: "topic:\(topicA)",
                    dueText: "next week",
                    dueAt: nil,
                    explicitCompleted: false,
                    fieldVariant: MemoryFieldVariant.transcript,
                    byteStart: firstChunk.byteStart,
                    byteEnd: firstChunk.byteEnd,
                    speakerKey: firstChunk.speakerKey,
                    timestampSec: firstChunk.timestampSec,
                    quote: firstChunk.text,
                    confidence: 0.92,
                    observedAt: ended
                )
            ]

            payloads.append(MemoryIndexedSourcePayload(
                sourceType: .meeting,
                sourceID: sourceID,
                revisionHash: revHash,
                sourceUpdatedAt: ended,
                startedAt: started,
                endedAt: ended,
                title: "Sync \(m): \(topicA.capitalized) & \(topicB.capitalized)",
                appName: "Zoom",
                extractionStatus: (m % 2 == 0) ? "enriched" : "deterministic",
                extractorVersion: MemorySchemaConstants.extractorVersion,
                chunks: chunks,
                mentions: mentions,
                claims: claims
            ))
        }

        try await store.rebuild(with: payloads, now: baseDate)
        try await store.verifyFTS5Integrity()
        payloads.removeAll()

        let lookupCopy = snapshotLookup
        let resolver = MemoryCitationResolver { sourceType, sourceID in
            lookupCopy["\(sourceType.rawValue)|\(sourceID.lowercased())"]
        }

        // Capture baseline physical memory footprint BEFORE opening read client & running queries.
        MemoryQueryService.evictCachedReader(for: paths)
        let baselineFootprintBytes = currentPhysicalFootprintBytes()
        var peakFootprintBytes = baselineFootprintBytes

        let queryService = MemoryQueryService(paths: paths, clock: { baseDate.addingTimeInterval(200 * 3600) })
        let status = queryService.status()
        XCTAssertEqual(status.chunkCount, 10_000)

        func percentile(_ sorted: [Double], _ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))
            return sorted[idx]
        }

        // 1. Cold measurements (evicting cached SQLite read connection before each probe).
        var coldSearchMs: [Double] = []
        var coldPersonMs: [Double] = []
        var coldTopicMs: [Double] = []

        for i in 0..<8 {
            let tA = topics[i % topics.count]
            let tB = topics[(i * 7 + 3) % topics.count]
            let p = people[i % people.count]

            MemoryQueryService.evictCachedReader(for: paths)
            let s0 = CFAbsoluteTimeGetCurrent()
            let sResp = queryService.search(.init(query: "\(tA) \(tB)", limit: 20))
            coldSearchMs.append((CFAbsoluteTimeGetCurrent() - s0) * 1000.0)
            XCTAssertEqual(sResp.status, .ready)
            XCTAssertFalse(sResp.hits.isEmpty)

            MemoryQueryService.evictCachedReader(for: paths)
            let p0 = CFAbsoluteTimeGetCurrent()
            let pResp = await queryService.getPersonBrief(query: p.email, citationResolver: resolver)
            let pJSON = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: pResp))
            coldPersonMs.append((CFAbsoluteTimeGetCurrent() - p0) * 1000.0)
            XCTAssertEqual(pResp.resolutionStatus, .resolved)
            XCTAssertLessThanOrEqual(pJSON.count, MemorySchemaConstants.hardPacketMaxTokens)

            MemoryQueryService.evictCachedReader(for: paths)
            let t0 = CFAbsoluteTimeGetCurrent()
            let tResp = await queryService.getTopicContext(query: tA, citationResolver: resolver)
            let tJSON = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tResp))
            coldTopicMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            XCTAssertEqual(tResp.resolutionStatus, .resolved)
            XCTAssertLessThanOrEqual(tJSON.count, MemorySchemaConstants.hardPacketMaxTokens)

            peakFootprintBytes = max(peakFootprintBytes, currentPhysicalFootprintBytes())
        }

        // 2. Warm measurements WITH concurrent WAL writes active in parallel!
        let concurrentWriterTask = Task {
            for w in 0..<10 {
                let dID = UUID().uuidString.lowercased()
                let payload = makeDictationPayload(
                    id: dID,
                    text: "Concurrent WAL dictation write \(w) about kubernetes latency benchmark.",
                    date: baseDate.addingTimeInterval(Double((201 + w) * 3600))
                )
                _ = try? await store.upsertSource(payload)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        var warmSearchMs: [Double] = []
        var warmPersonMs: [Double] = []
        var warmTopicMs: [Double] = []

        for i in 0..<25 {
            let tA = topics[i % topics.count]
            let tB = topics[(i * 7 + 3) % topics.count]
            let p = people[i % people.count]

            let s0 = CFAbsoluteTimeGetCurrent()
            let sResp = queryService.search(.init(query: "\(tA) \(tB)", limit: 20))
            warmSearchMs.append((CFAbsoluteTimeGetCurrent() - s0) * 1000.0)
            XCTAssertEqual(sResp.status, .ready)

            let p0 = CFAbsoluteTimeGetCurrent()
            let pResp = await queryService.getPersonBrief(query: p.email, citationResolver: resolver)
            let pJSON = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: pResp))
            warmPersonMs.append((CFAbsoluteTimeGetCurrent() - p0) * 1000.0)
            XCTAssertEqual(pResp.resolutionStatus, .resolved)
            XCTAssertLessThanOrEqual(pJSON.count, MemorySchemaConstants.hardPacketMaxTokens)

            let t0 = CFAbsoluteTimeGetCurrent()
            let tResp = await queryService.getTopicContext(query: tA, citationResolver: resolver)
            let tJSON = MemoryContextPacketSerializer.encodeCompactJSON(MemoryContextPacketSerializer.jsonValue(for: tResp))
            warmTopicMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            XCTAssertEqual(tResp.resolutionStatus, .resolved)
            XCTAssertLessThanOrEqual(tJSON.count, MemorySchemaConstants.hardPacketMaxTokens)

            peakFootprintBytes = max(peakFootprintBytes, currentPhysicalFootprintBytes())
        }
        await concurrentWriterTask.value

        coldSearchMs.sort()
        coldPersonMs.sort()
        coldTopicMs.sort()
        warmSearchMs.sort()
        warmPersonMs.sort()
        warmTopicMs.sort()

        let deltaFootprintBytes = peakFootprintBytes > baselineFootprintBytes
            ? (peakFootprintBytes - baselineFootprintBytes)
            : 0
        let deltaFootprintMB = Double(deltaFootprintBytes) / (1024.0 * 1024.0)

        print(String(
            format: """
            [MemoryExitGate 10k chunks + concurrent WAL writes]
              memory_search:     cold p95=%.2fms | warm p50=%.2fms p95=%.2fms
              get_person_brief:  cold p95=%.2fms | warm p50=%.2fms p95=%.2fms
              get_topic_context: cold p95=%.2fms | warm p50=%.2fms p95=%.2fms
              phys_footprint delta: %.2f MB (limit <= 50.00 MB)
            """,
            percentile(coldSearchMs, 0.95), percentile(warmSearchMs, 0.50), percentile(warmSearchMs, 0.95),
            percentile(coldPersonMs, 0.95), percentile(warmPersonMs, 0.50), percentile(warmPersonMs, 0.95),
            percentile(coldTopicMs, 0.95), percentile(warmTopicMs, 0.50), percentile(warmTopicMs, 0.95),
            deltaFootprintMB
        ))

        XCTAssertLessThan(percentile(warmSearchMs, 0.95), 50.0, "Warm memory_search p95 must be < 50ms")
        XCTAssertLessThan(percentile(warmPersonMs, 0.95), 150.0, "Warm get_person_brief + packet p95 must be < 150ms")
        XCTAssertLessThan(percentile(warmTopicMs, 0.95), 150.0, "Warm get_topic_context + packet p95 must be < 150ms")
        XCTAssertLessThanOrEqual(deltaFootprintMB, 50.0, "Incremental phys_footprint (\(deltaFootprintMB) MB) must be <= 50 MB")

        MemoryQueryService.evictCachedReader(for: paths)
        await store.checkpointAndClose()
    }

    private func currentPhysicalFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kerr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return UInt64(info.phys_footprint)
    }

    // MARK: - Helpers

    private func makeDictationPayload(id: String, text: String, date: Date) -> MemoryIndexedSourcePayload {
        MemoryIndexedSourcePayload(
            sourceType: .dictation,
            sourceID: id,
            revisionHash: "rev-\(id)-\(text.count)",
            sourceUpdatedAt: date,
            startedAt: date,
            endedAt: date,
            title: "Dictation (Slack)",
            appName: "Slack",
            extractionStatus: "deterministic",
            extractorVersion: MemorySchemaConstants.extractorVersion,
            chunks: [
                MemoryIndexedChunk(
                    fieldVariant: MemoryFieldVariant.dictationText,
                    chunkIndex: 0,
                    byteStart: 0,
                    byteEnd: text.utf8.count,
                    speakerKey: "you",
                    speakerLabel: "You",
                    timestampSec: nil,
                    text: text
                )
            ],
            mentions: [],
            claims: []
        )
    }

    private func extractMCPToolText(_ response: [String: Any]) throws -> String {
        let result = try XCTUnwrap(response["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return try XCTUnwrap(content.first?["text"] as? String)
    }

    private func locateBuiltResonantBinary() throws -> URL {
        // Under `swift test`, the test bundle sits inside `.build/<triple>/debug/ResonantPackageTests.xctest`,
        // right alongside the `Resonant` executable.
        let bundleURL = Bundle(for: type(of: self)).bundleURL
        let candidates = [
            bundleURL.deletingLastPathComponent().appendingPathComponent("Resonant"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/debug/Resonant"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/arm64-apple-macosx/debug/Resonant"),
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw XCTSkip("Built Resonant executable not found in \(candidates.map(\.path))")
    }
}

/// Helper reading newline-delimited stdout lines from a child process with a hard timeout
/// so a stuck child never hangs the test suite.
private final class MCPSubprocessLineReader: @unchecked Sendable {
    private let fileHandle: FileHandle
    private var buffer = Data()
    private let queue = DispatchQueue(label: "com.resonance.memory.mcp-line-reader")

    init(fileHandle: FileHandle) {
        self.fileHandle = fileHandle
    }

    func readLine(timeoutSeconds: TimeInterval) -> Data? {
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        queue.async { [self] in
            defer { sem.signal() }
            while true {
                if let nlIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = buffer.subdata(in: 0..<nlIndex)
                    buffer.removeSubrange(0...nlIndex)
                    result = line
                    return
                }
                let chunk = fileHandle.availableData
                if chunk.isEmpty {
                    if !buffer.isEmpty {
                        result = buffer
                        buffer.removeAll()
                    }
                    return
                }
                buffer.append(chunk)
            }
        }
        let waitResult = sem.wait(timeout: .now() + timeoutSeconds)
        return waitResult == .success ? result : nil
    }
}
