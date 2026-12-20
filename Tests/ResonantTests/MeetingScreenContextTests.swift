import CoreGraphics
import Defaults
import Foundation
import os
import Security
import XCTest
@testable import Resonant

private final class ScreenContextSecretStore: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    var keychainAccess: SettingsManager.KeychainAccess {
        SettingsManager.KeychainAccess(
            readAuthSessionOutcome: { .notFound },
            saveAuthSession: { _ in true },
            readValueOutcome: { [self] key in
                lock.withLock { $0[key].map { .found($0) } ?? .notFound }
            },
            saveValue: { [self] key, value in
                lock.withLock { $0[key] = value }
                return true
            },
            deleteValue: { [self] key in
                lock.withLock { _ = $0.removeValue(forKey: key) }
                return true
            }
        )
    }
}

private final class ScreenContextTestURLProtocol: URLProtocol {
    private static let handlerState = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> (Int, Data))?>(initialState: nil)

    static var handler: (@Sendable (URLRequest) -> (Int, Data))? {
        get { handlerState.withLock { $0 } }
        set { handlerState.withLock { $0 = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client, let url = request.url else { return }
        let (status, body) = Self.handler?(request) ?? (404, Data())
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class MeetingScreenContextTests: XCTestCase {

    func testParsesRemoteAndLocalShareCues() {
        let zoomCue = MeetingScreenContextAnalyzer.parseShareCue(
            appName: "Zoom",
            windowTitle: "Zoom Meeting",
            uiTexts: ["Mute", "You are viewing Alice Chen's screen", "Participants (6)"]
        )
        XCTAssertTrue(zoomCue.isSharing)
        XCTAssertFalse(zoomCue.isLocalShare)
        XCTAssertEqual(zoomCue.presenter, "Alice Chen")

        let localCue = MeetingScreenContextAnalyzer.parseShareCue(
            appName: "Google Meet",
            windowTitle: "Meet - abc-defg-hij",
            uiTexts: ["You are presenting to everyone", "Stop presenting"]
        )
        XCTAssertTrue(localCue.isSharing)
        XCTAssertTrue(localCue.isLocalShare)
        XCTAssertEqual(localCue.presenter, "You")

        let idleCue = MeetingScreenContextAnalyzer.parseShareCue(
            appName: "Zoom",
            windowTitle: "Zoom Workplace",
            uiTexts: ["Mute", "Share Screen"]
        )
        XCTAssertFalse(idleCue.isSharing)
    }

    func testScrubsChromeClassifiesKindAndExtractsEntities() {
        let lines: [OcrTextLine] = [
            OcrTextLine(text: "You are viewing Alice Chen's screen", xNorm: 0.3, yNorm: 0.02, heightNorm: 0.03),
            OcrTextLine(text: "Q3 Revenue Forecast", xNorm: 0.1, yNorm: 0.16, heightNorm: 0.06),
            OcrTextLine(text: "ARR grew +34% to $4.2M, €120K, £50 on ENG-412", xNorm: 0.1, yNorm: 0.28, heightNorm: 0.03),
            OcrTextLine(text: "Track at https://acme.example.com/q3-forecast", xNorm: 0.1, yNorm: 0.36, heightNorm: 0.025),
            OcrTextLine(text: "Leave", xNorm: 0.9, yNorm: 0.95, heightNorm: 0.02),
        ]
        let analysis = MeetingScreenContextAnalyzer.analyzeScreenLines(lines, windowTitle: "Zoom Meeting", visualComplexity: 0.1)
        XCTAssertEqual(analysis.title, "Q3 Revenue Forecast")
        XCTAssertFalse(analysis.ocrText.contains("You are viewing"))
        XCTAssertFalse(analysis.ocrText.contains("\nLeave"))
        XCTAssertEqual(analysis.entities.urls, ["https://acme.example.com/q3-forecast"])
        XCTAssertEqual(analysis.entities.filesAndTickets, ["ENG-412"])
        XCTAssertTrue(analysis.entities.metrics.contains("+34%"))
        XCTAssertTrue(analysis.entities.metrics.contains("$4.2M"))
        XCTAssertTrue(analysis.entities.metrics.contains("€120K"))
        XCTAssertTrue(analysis.entities.metrics.contains("£50"))

        let codeLines: [OcrTextLine] = [
            OcrTextLine(text: "MeetingScreenContextAnalyzer.swift", xNorm: 0.05, yNorm: 0.12, heightNorm: 0.03),
            OcrTextLine(text: "func analyzeScreen() -> ScreenFrameAnalysis {", xNorm: 0.05, yNorm: 0.22, heightNorm: 0.025),
            OcrTextLine(text: "let maxScenes = 60; return result }", xNorm: 0.05, yNorm: 0.28, heightNorm: 0.025),
        ]
        let codeAnalysis = MeetingScreenContextAnalyzer.analyzeScreenLines(codeLines, windowTitle: "Xcode", visualComplexity: 0.08)
        XCTAssertEqual(codeAnalysis.kind, .code)
    }

    func testTrackerDebouncesTracksDwellAndCoalescesScrolls() {
        var tracker = ScreenSceneTracker()
        let cue = ScreenShareCue(isSharing: true, presenter: "Alice", isLocalShare: false, appName: "Zoom")
        let fpA = FrameFingerprint(dhash: 0x00FF_00FF_00FF_00FF, blockLuma: [Float](repeating: 40, count: 144), visualComplexity: 0.2)
        let fpB = FrameFingerprint(dhash: 0xFFFF_FFFF_0000_0000, blockLuma: [Float](repeating: 200, count: 144), visualComplexity: 0.3)

        let first = tracker.observeFrame(fingerprint: fpA, offsetSeconds: 10, cue: cue, captureSource: .remoteShare, windowTitle: "Zoom", immediate: false)
        if case .pendingStabilize = first {} else { XCTFail("Expected pendingStabilize") }

        let settled = tracker.observeFrame(fingerprint: fpA, offsetSeconds: 11.2, cue: cue, captureSource: .remoteShare, windowTitle: "Zoom", immediate: false)
        guard case .readyToAnalyze(let candidate) = settled else {
            return XCTFail("Expected readyToAnalyze after settle")
        }

        let baseAnalysis = ScreenFrameAnalysis(
            kind: .document,
            title: "Architecture Spec",
            ocrText: "Gateway handles authentication\nService Layer retries cleanly\nMetrics tracked in ENG-101\nAudit log stays local",
            keyPoints: [],
            entities: MeetingScreenContextAnalyzer.extractEntities(from: "ENG-101"),
            visualComplexity: 0.15
        )
        let (scene1, isNew1) = tracker.commitAnalyzed(
            offsetSeconds: candidate.capturedAtSeconds,
            cue: cue,
            captureSource: .remoteShare,
            analysis: baseAnalysis,
            changeScore: candidate.changeScore,
            hasThumbnail: false
        )
        XCTAssertTrue(isNew1)

        // Extended dwell on unchanged screen
        _ = tracker.observeFrame(fingerprint: fpA, offsetSeconds: 25, cue: cue, captureSource: .remoteShare, windowTitle: "Zoom", immediate: false)
        XCTAssertEqual(tracker.scenes.last?.dwellSeconds ?? 0, 15, accuracy: 0.1)

        // High-overlap scroll coalesces into the active scene
        let scrolled = ScreenFrameAnalysis(
            kind: .document,
            title: "Architecture Spec",
            ocrText: "Gateway handles authentication\nService Layer retries cleanly\nMetrics tracked in ENG-101\nAudit log stays local\nRollout starts Monday",
            keyPoints: [],
            entities: MeetingScreenContextAnalyzer.extractEntities(from: "ENG-101"),
            visualComplexity: 0.15
        )
        let (scene2, isNew2) = tracker.commitAnalyzed(
            offsetSeconds: 30,
            cue: cue,
            captureSource: .remoteShare,
            analysis: scrolled,
            changeScore: 0.25,
            hasThumbnail: false
        )
        XCTAssertFalse(isNew2)
        XCTAssertEqual(scene2.id, scene1.id)
        XCTAssertEqual(scene2.frameCount, 2)
        XCTAssertTrue(scene2.ocrText.contains("Rollout starts Monday"))

        // Distinct slide transition starts pending stabilize
        let nextSlide = tracker.observeFrame(fingerprint: fpB, offsetSeconds: 35, cue: cue, captureSource: .remoteShare, windowTitle: "Zoom", immediate: false)
        if case .pendingStabilize = nextSlide {} else { XCTFail("Expected transition to pendingStabilize") }
    }

    func testParsesVisionJsonAndFormatsInterleavedTimelineAndQAGrounding() {
        let parsed = MeetingScreenContextAnalyzer.parseVisionAIResponse("""
        ```json
        {"visualSummary":"Architecture diagram connecting client to OCR pipeline.","kind":"diagram","keyPoints":["Client sends frame","OCR extracts text"]}
        ```
        """)
        XCTAssertEqual(parsed?.visualSummary, "Architecture diagram connecting client to OCR pipeline.")
        XCTAssertEqual(parsed?.kind, .diagram)
        XCTAssertEqual(parsed?.keyPoints.count, 2)

        let scene = MeetingScreenScene(
            id: "scene-1",
            startedAtSeconds: 90,
            endedAtSeconds: 120,
            dwellSeconds: 30,
            presenter: "Maya",
            captureSource: .remoteShare,
            appName: "Zoom",
            kind: .dashboard,
            title: "Checkout Latency Dashboard",
            ocrText: "p99 latency spiked to 420ms on ENG-777",
            visualSummary: "Latency chart showing spike after deploy.",
            keyPoints: ["ENG-777 tracks rollback"],
            entities: ScreenSceneEntities(urls: [], filesAndTickets: ["ENG-777"], metrics: ["420ms"], terms: []),
            changeScore: 0.5,
            frameCount: 1,
            hasThumbnail: false
        )

        let context = MeetingIntelligenceContext(
            title: "Incident Review",
            startedAt: Date(),
            durationSeconds: 180,
            appName: "Zoom",
            attendees: ["Maya"],
            humanNotes: "",
            enhancedNotes: nil,
            transcriptLines: [],
            bookmarks: [],
            screenScenes: [scene]
        )
        XCTAssertTrue(context.plainTranscriptText.contains("[SCREEN · Dashboard · Maya]"))

        let qaContext = LocalMeetingQAEngine.Context(
            title: "Incident Review",
            startedAt: Date(),
            durationSeconds: 180,
            attendees: ["Maya"],
            humanNotes: "",
            enhancedNotes: nil,
            transcriptLines: [],
            bookmarks: [],
            screenScenes: [scene]
        )
        let answer = LocalMeetingQAEngine.answer(question: "What happened on ENG-777 latency?", context: qaContext)
        XCTAssertTrue(answer.answer.contains("Checkout Latency Dashboard"))
        XCTAssertEqual(answer.citations.first?.speakerLabel, "Screen · Maya")
    }

    func testThumbnailStoreRejectsTraversalAndSavesPNG() {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenContextTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        XCTAssertNil(MeetingScreenThumbnailStore.thumbnailURL(meetingID: "../bad", sceneID: "scene-1", appSupportRoot: tempRoot))
        XCTAssertNil(MeetingScreenThumbnailStore.thumbnailURL(meetingID: "m-1", sceneID: "a/b", appSupportRoot: tempRoot))

        let saved = MeetingScreenThumbnailStore.savePNG(Data([0x89, 0x50, 0x4E, 0x47]), meetingID: "meeting-1", sceneID: "scene-1", appSupportRoot: tempRoot)
        XCTAssertTrue(saved)
        let dataUrl = MeetingScreenThumbnailStore.readDataURL(meetingID: "meeting-1", sceneID: "scene-1", appSupportRoot: tempRoot)
        XCTAssertTrue(dataUrl?.hasPrefix("data:image/png;base64,") == true)

        MeetingScreenThumbnailStore.deleteSessionDirectory(meetingID: "meeting-1", appSupportRoot: tempRoot)
        XCTAssertNil(MeetingScreenThumbnailStore.readDataURL(meetingID: "meeting-1", sceneID: "scene-1", appSupportRoot: tempRoot))
    }

    @MainActor
    func testStopRecordingPersistsScenesForDetailAskAndContinuationSeed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenContextStopFlow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sharedSettings = SettingsManager.shared
        let prevMode = sharedSettings.aiProcessingMode
        let prevSummarize = sharedSettings.meetingSummarizationEnabled
        let prevAutoOpen = sharedSettings.meetingAutoOpenEnhancedNotes
        let prevAutoOpenLive = sharedSettings.meetingAutoOpenLiveNotes
        let prevWebhook = sharedSettings.meetingWebhookEnabled
        defer {
            sharedSettings.aiProcessingMode = prevMode
            sharedSettings.meetingSummarizationEnabled = prevSummarize
            sharedSettings.meetingAutoOpenEnhancedNotes = prevAutoOpen
            sharedSettings.meetingAutoOpenLiveNotes = prevAutoOpenLive
            sharedSettings.meetingWebhookEnabled = prevWebhook
        }
        sharedSettings.aiProcessingMode = AIProcessingMode.offline.rawValue
        sharedSettings.meetingSummarizationEnabled = false
        sharedSettings.meetingAutoOpenEnhancedNotes = false
        sharedSettings.meetingAutoOpenLiveNotes = false
        sharedSettings.meetingWebhookEnabled = false

        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: RecoveryStore(rootURL: root)
        )
        appState.authManager.onActiveSessionChanged = nil
        let bridge = WebUIBridge(appState: appState, surface: .main)
        defer {
            bridge.tearDown()
            appState.shutdown()
        }

        appState.wireMeetingRecorderForTesting()
        let manager = try XCTUnwrap(appState.meetingRecorderManager)

        let meetingID = UUID()
        let startedAt = Date().addingTimeInterval(-180)
        let scene = MeetingScreenScene(
            id: "scene-persisted-1",
            startedAtSeconds: 45,
            endedAtSeconds: 95,
            dwellSeconds: 50,
            presenter: "Maya",
            captureSource: .remoteShare,
            appName: "Zoom",
            kind: .diagram,
            title: "Gateway Rollout Plan",
            ocrText: "Canary cluster handles ENG-912 traffic spike",
            visualSummary: "Gateway routing traffic to canary cluster.",
            keyPoints: ["ENG-912 targets 20% canary"],
            entities: ScreenSceneEntities(urls: [], filesAndTickets: ["ENG-912"], metrics: ["20%"], terms: []),
            changeScore: 0.42,
            frameCount: 1,
            hasThumbnail: false
        )

        let completed = CompletedMeetingSession(
            id: meetingID,
            startedAt: startedAt,
            endedAt: Date(),
            detectedApp: MeetingApp(bundleID: "us.zoom.xos", name: "Zoom"),
            suggestedTitle: "Architecture Sync",
            captureContext: nil,
            speakerAliases: [:],
            utterances: [
                MeetingUtterance(
                    text: "Let us review the deployment layout.",
                    speaker: .you,
                    timestamp: startedAt.addingTimeInterval(10),
                    mediaOffsetSeconds: 10
                )
            ],
            liveNotes: "",
            postMeetingNotes: "",
            recordingURL: nil,
            shouldDeleteRecordingAfterSave: false,
            bookmarks: [],
            screenScenes: [scene]
        )
        let saved = await manager.onSessionEndedDidPersist?(completed) ?? false
        XCTAssertTrue(saved)

        let detail = try await bridge.meetingDetail(params: ["id": meetingID.uuidString])
        XCTAssertEqual(detail.screenScenes, [scene])

        let askAnswer = try await bridge.handleAsk(params: [
            "meetingId": meetingID.uuidString,
            "question": "What did ENG-912 target?",
        ])
        XCTAssertTrue(askAnswer.answer.contains("Gateway Rollout Plan"))
        XCTAssertEqual(askAnswer.citations.first?.speaker, "Screen · Maya")

        let seed = await appState.loadContinuationSeed(for: meetingID)
        XCTAssertEqual(seed?.priorScreenScenes, [scene])
    }

    @MainActor
    func testLiveDetailMergesActiveSessionScenesAndAskPromptIncludesScreens() {
        let activeID = UUID()
        let otherID = UUID()
        let priorScene = MeetingScreenScene(
            id: "scene-1",
            startedAtSeconds: 15,
            endedAtSeconds: 40,
            dwellSeconds: 25,
            presenter: "Alice",
            captureSource: .remoteShare,
            appName: "Zoom",
            kind: .slide,
            title: "Part 1 Slide",
            ocrText: "Initial scope on ENG-101",
            changeScore: 0.3,
            frameCount: 1,
            hasThumbnail: false
        )
        let liveScene = MeetingScreenScene(
            id: "scene-2",
            startedAtSeconds: 120,
            endedAtSeconds: 150,
            dwellSeconds: 30,
            presenter: "Bob",
            captureSource: .remoteShare,
            appName: "Zoom",
            kind: .dashboard,
            title: "Part 2 Metrics",
            ocrText: "Throughput reached 99.9%",
            visualSummary: "Latency dropped after index rebuild.",
            changeScore: 0.4,
            frameCount: 1,
            hasThumbnail: false
        )

        let mergedForActive = WebUIBridge.resolvedDetailScreenScenes(
            rowID: activeID,
            rowScenes: [priorScene],
            activeSessionID: activeID,
            liveScenes: [liveScene]
        )
        XCTAssertEqual(mergedForActive.map(\.id), ["scene-1", "scene-2"])

        let storedOnlyForOther = WebUIBridge.resolvedDetailScreenScenes(
            rowID: otherID,
            rowScenes: [priorScene],
            activeSessionID: activeID,
            liveScenes: [liveScene]
        )
        XCTAssertEqual(storedOnlyForOther.map(\.id), ["scene-1"])

        let updatedPrior = MeetingScreenScene(
            id: "scene-1",
            startedAtSeconds: 15,
            endedAtSeconds: 40,
            dwellSeconds: 25,
            presenter: "Alice",
            captureSource: .remoteShare,
            appName: "Zoom",
            kind: .slide,
            title: "Part 1 Slide",
            ocrText: "Initial scope on ENG-101",
            visualSummary: "Enriched diagram summary",
            changeScore: 0.3,
            frameCount: 1,
            hasThumbnail: false
        )
        let deduped = MeetingScreenContextAnalyzer.mergeScenes(
            prior: [priorScene],
            incoming: [updatedPrior, liveScene]
        )
        XCTAssertEqual(deduped.count, 2)
        XCTAssertEqual(deduped.first?.visualSummary, "Enriched diagram summary")
        XCTAssertEqual(MeetingScreenContextAnalyzer.mergeScenes(prior: [priorScene], incoming: []), [priorScene])

        let qaContext = LocalMeetingQAEngine.Context(
            title: "Rollout Review",
            startedAt: Date(),
            durationSeconds: 180,
            attendees: ["Bob"],
            humanNotes: "",
            enhancedNotes: nil,
            transcriptLines: [],
            bookmarks: [],
            screenScenes: [liveScene]
        )
        let prompt = WebUIBridge.buildAskPrompt(
            question: "What happened to throughput?",
            context: qaContext,
            citationsText: ""
        )
        XCTAssertTrue(prompt.contains("Transcript and shared screens:"))
        XCTAssertTrue(prompt.contains("[SCREEN · Dashboard · Bob] \"Part 2 Metrics\""))
        XCTAssertTrue(prompt.contains("Latency dropped after index rebuild."))
    }

    @MainActor
    func testVerifiedCallWindowSelectionRejectsPrivateBrowserAndChatWindows() {
        let chromeApp = MeetingApp(bundleID: "com.google.Chrome", name: "Google Chrome")
        let privateBrowser = MeetingScreenContextObserver.CandidateWindow(
            id: 1,
            pid: 100,
            bundleID: "com.google.Chrome",
            appName: "Google Chrome",
            title: "Checking Account - Bank Portal",
            frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
            isOnScreen: true
        )
        let privateSafari = MeetingScreenContextObserver.CandidateWindow(
            id: 2,
            pid: 101,
            bundleID: "com.apple.Safari",
            appName: "Safari",
            title: "Private Notes",
            frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
            isOnScreen: true
        )
        let teamsChat = MeetingScreenContextObserver.CandidateWindow(
            id: 3,
            pid: 102,
            bundleID: "com.microsoft.teams2",
            appName: "Microsoft Teams",
            title: "Chat | Alice Chen | Microsoft Teams",
            frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
            isOnScreen: true
        )
        let zoomWorkplace = MeetingScreenContextObserver.CandidateWindow(
            id: 4,
            pid: 103,
            bundleID: "us.zoom.xos",
            appName: "zoom.us",
            title: "Zoom Workplace",
            frame: CGRect(x: 0, y: 0, width: 1000, height: 700),
            isOnScreen: true
        )

        XCTAssertNil(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [privateBrowser, privateSafari, teamsChat, zoomWorkplace],
                ownBundleID: "com.resonance.resonant",
                detectedApp: nil,
                browserURL: nil
            )
        )
        XCTAssertNil(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [privateBrowser],
                ownBundleID: "com.resonance.resonant",
                detectedApp: chromeApp,
                browserURL: "https://meet.google.com/abc-defg-hij"
            )
        )

        let meetWindow = MeetingScreenContextObserver.CandidateWindow(
            id: 5,
            pid: 100,
            bundleID: "com.google.Chrome",
            appName: "Google Chrome",
            title: "Meet - abc-defg-hij - Google Chrome",
            frame: CGRect(x: 20, y: 20, width: 1280, height: 720),
            isOnScreen: true
        )
        XCTAssertEqual(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [privateBrowser, meetWindow],
                ownBundleID: "com.resonance.resonant",
                detectedApp: chromeApp,
                browserURL: "https://meet.google.com/abc-defg-hij"
            )?.id,
            5
        )

        let zoomShare = MeetingScreenContextObserver.CandidateWindow(
            id: 6,
            pid: 103,
            bundleID: "us.zoom.xos",
            appName: "zoom.us",
            title: "Zoom Sharing",
            frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            isOnScreen: true
        )
        XCTAssertEqual(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [zoomWorkplace, zoomShare],
                ownBundleID: "com.resonance.resonant",
                detectedApp: nil,
                browserURL: nil
            )?.id,
            6
        )

        let teamsMeeting = MeetingScreenContextObserver.CandidateWindow(
            id: 7,
            pid: 102,
            bundleID: "com.microsoft.teams2",
            appName: "Microsoft Teams",
            title: "Weekly Sync | Meeting",
            frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            isOnScreen: true
        )
        XCTAssertEqual(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [teamsChat, teamsMeeting],
                ownBundleID: "com.resonance.resonant",
                detectedApp: nil,
                browserURL: nil
            )?.id,
            7
        )

        let slackHuddle = MeetingScreenContextObserver.CandidateWindow(
            id: 8,
            pid: 104,
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack",
            title: "Huddle - #eng",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            isOnScreen: true
        )
        XCTAssertEqual(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [slackHuddle],
                ownBundleID: "com.resonance.resonant",
                detectedApp: nil,
                browserURL: nil
            )?.id,
            8
        )

        // When the session identifies Chrome, a minimized/missing Chrome window must NOT fall back to a separate Zoom call.
        let zoomMeeting = MeetingScreenContextObserver.CandidateWindow(
            id: 9,
            pid: 103,
            bundleID: "us.zoom.xos",
            appName: "zoom.us",
            title: "Zoom Meeting",
            frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            isOnScreen: true
        )
        XCTAssertNil(
            MeetingScreenContextObserver.selectVerifiedCallWindow(
                candidates: [privateBrowser, zoomMeeting],
                ownBundleID: "com.resonance.resonant",
                detectedApp: chromeApp,
                browserURL: "https://meet.google.com/abc-defg-hij"
            )
        )
    }

    @MainActor
    func testCompleteWithImageRespectsHipaaAndLiveModeSwitchToOffline() async {
        let prevMode = Defaults[.aiProcessingMode]
        let prevEndpoint = Defaults[.localAIEndpointURL]
        let prevHipaa = Defaults[.hipaaMode]
        let prevBYOKProvider = Defaults[.aiBYOKProvider]
        let prevBYOKModel = Defaults[.aiBYOKModel]
        let prevBYOKBaseURL = Defaults[.aiBYOKBaseURL]
        let store = ScreenContextSecretStore()
        let settings = SettingsManager(keychainAccess: store.keychainAccess)
        defer {
            ScreenContextTestURLProtocol.handler = nil
            AIEngineService.invalidateProbeCache()
            Defaults[.aiProcessingMode] = prevMode
            Defaults[.localAIEndpointURL] = prevEndpoint
            Defaults[.hipaaMode] = prevHipaa
            Defaults[.aiBYOKProvider] = prevBYOKProvider
            Defaults[.aiBYOKModel] = prevBYOKModel
            Defaults[.aiBYOKBaseURL] = prevBYOKBaseURL
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScreenContextTestURLProtocol.self]
        let session = URLSession(configuration: config)
        let visionPostCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        // 1. HIPAA mode blocks Vision AI even when a loopback Local AI model is reachable.
        settings.hipaaMode = true
        settings.aiProcessingMode = AIProcessingMode.localAI.rawValue
        settings.localAIEndpointURL = "http://127.0.0.1:11434/v1"
        AIEngineService.invalidateProbeCache()
        ScreenContextTestURLProtocol.handler = { req in
            if req.url?.path == "/v1/models" {
                return (200, Data("{\"data\":[{\"id\":\"llava\"}]}".utf8))
            }
            if req.url?.path.contains("/chat/completions") == true || req.url?.host == "api.anthropic.com" {
                visionPostCount.withLock { $0 += 1 }
            }
            return (200, Data("{\"choices\":[{\"message\":{\"content\":\"{}\"}}]}".utf8))
        }
        let hipaaResult = await AIEngineService.completeWithImage(
            system: "sys",
            user: "user",
            imageBase64: "AAAA",
            task: .meetingNotes,
            settings: settings,
            session: session
        )
        XCTAssertNil(hipaaResult)
        XCTAssertEqual(visionPostCount.withLock { $0 }, 0)

        // 2. Switching to Offline during capability probing prevents issuing a vision request.
        settings.hipaaMode = false
        settings.aiProcessingMode = AIProcessingMode.auto.rawValue
        AIEngineService.invalidateProbeCache()
        ScreenContextTestURLProtocol.handler = { req in
            if req.url?.path == "/v1/models" {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        settings.aiProcessingMode = AIProcessingMode.offline.rawValue
                    }
                }
                return (200, Data("{\"data\":[{\"id\":\"llava\"}]}".utf8))
            }
            if req.url?.path.contains("/chat/completions") == true {
                visionPostCount.withLock { $0 += 1 }
            }
            return (200, Data())
        }
        let switchedDuringProbe = await AIEngineService.completeWithImage(
            system: "sys",
            user: "user",
            imageBase64: "AAAA",
            task: .meetingNotes,
            settings: settings,
            session: session
        )
        XCTAssertNil(switchedDuringProbe)
        XCTAssertEqual(visionPostCount.withLock { $0 }, 0)

        // 3. In Auto mode, switching to Offline during failed BYOK blocks Local AI fallback.
        settings.aiProcessingMode = AIProcessingMode.auto.rawValue
        settings.aiBYOKProvider = AIBYOKProvider.anthropic.rawValue
        settings.aiBYOKModel = "claude-3-5-sonnet-latest"
        settings.setBYOKAPIKey("test-key", for: .anthropic, customBaseURL: "")
        AIEngineService.invalidateProbeCache()
        let localFallbackHits = OSAllocatedUnfairLock<Int>(initialState: 0)
        ScreenContextTestURLProtocol.handler = { req in
            if req.url?.path == "/v1/models" {
                return (200, Data("{\"data\":[{\"id\":\"llava\"}]}".utf8))
            }
            if req.url?.host == "api.anthropic.com" {
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated {
                        settings.aiProcessingMode = AIProcessingMode.offline.rawValue
                    }
                }
                return (500, Data("{\"error\":\"fail\"}".utf8))
            }
            if req.url?.path.contains("/chat/completions") == true {
                localFallbackHits.withLock { $0 += 1 }
            }
            return (200, Data())
        }
        let switchedBeforeFallback = await AIEngineService.completeWithImage(
            system: "sys",
            user: "user",
            imageBase64: "AAAA",
            task: .meetingNotes,
            settings: settings,
            session: session
        )
        XCTAssertNil(switchedBeforeFallback)
        XCTAssertEqual(localFallbackHits.withLock { $0 }, 0)
    }

    func testEmptyOcrDiagramsManualCapturesAndShareEndedDwell() {
        var tracker = ScreenSceneTracker()
        let cue = ScreenShareCue(isSharing: true, presenter: "Alice", isLocalShare: false, appName: "Zoom")

        let diagramA = ScreenFrameAnalysis(
            kind: .diagram,
            title: "Diagram A",
            ocrText: "",
            keyPoints: [],
            entities: ScreenSceneEntities(),
            visualComplexity: 0.45
        )
        let diagramB = ScreenFrameAnalysis(
            kind: .diagram,
            title: "Diagram B",
            ocrText: "",
            keyPoints: [],
            entities: ScreenSceneEntities(),
            visualComplexity: 0.52
        )
        let (scene1, isNew1) = tracker.commitAnalyzed(
            offsetSeconds: 60,
            cue: cue,
            captureSource: .remoteShare,
            analysis: diagramA,
            changeScore: 0.4,
            hasThumbnail: false
        )
        let (scene2, isNew2) = tracker.commitAnalyzed(
            offsetSeconds: 90,
            cue: cue,
            captureSource: .remoteShare,
            analysis: diagramB,
            changeScore: 0.5,
            hasThumbnail: false
        )
        XCTAssertTrue(isNew1)
        XCTAssertTrue(isNew2)
        XCTAssertNotEqual(scene1.id, scene2.id)

        let textAnalysis = ScreenFrameAnalysis(
            kind: .document,
            title: "Design Doc",
            ocrText: "System architecture overview service layer gateway",
            keyPoints: [],
            entities: ScreenSceneEntities(),
            visualComplexity: 0.15
        )
        let (docScene, isNewDoc) = tracker.commitAnalyzed(
            offsetSeconds: 100,
            cue: cue,
            captureSource: .remoteShare,
            analysis: textAnalysis,
            changeScore: 0.2,
            hasThumbnail: false
        )
        XCTAssertTrue(isNewDoc)

        let (manualScene, isNewManual) = tracker.commitAnalyzed(
            offsetSeconds: 110,
            cue: cue,
            captureSource: .manual,
            analysis: textAnalysis,
            changeScore: 0.0,
            hasThumbnail: false
        )
        XCTAssertTrue(isNewManual)
        XCTAssertNotEqual(manualScene.id, docScene.id)

        // End share at 120s; later scene at 1200s must not include the 120s..1200s gap in dwell.
        tracker.endActiveInterval(atOffset: 120)
        _ = tracker.commitAnalyzed(
            offsetSeconds: 1200,
            cue: cue,
            captureSource: .remoteShare,
            analysis: diagramA,
            changeScore: 0.6,
            hasThumbnail: false
        )
        let closedScene = tracker.scenes[tracker.scenes.count - 2]
        XCTAssertEqual(closedScene.id, manualScene.id)
        XCTAssertEqual(closedScene.endedAtSeconds, 120, accuracy: 0.001)
        XCTAssertEqual(closedScene.dwellSeconds, 10, accuracy: 0.001)

        // Single-thumbnail delete leaves sibling scenes intact.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenThumbDelete-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        XCTAssertTrue(MeetingScreenThumbnailStore.savePNG(Data([0x89, 0x50, 0x4E, 0x47]), meetingID: "m-1", sceneID: "keep", appSupportRoot: tempRoot))
        XCTAssertTrue(MeetingScreenThumbnailStore.savePNG(Data([0x89, 0x50, 0x4E, 0x47]), meetingID: "m-1", sceneID: "drop", appSupportRoot: tempRoot))
        MeetingScreenThumbnailStore.deleteThumbnail(meetingID: "m-1", sceneID: "drop", appSupportRoot: tempRoot)
        XCTAssertNotNil(MeetingScreenThumbnailStore.readDataURL(meetingID: "m-1", sceneID: "keep", appSupportRoot: tempRoot))
        XCTAssertNil(MeetingScreenThumbnailStore.readDataURL(meetingID: "m-1", sceneID: "drop", appSupportRoot: tempRoot))
    }

    @MainActor
    func testUserPauseDuringInFlightOCRDiscardsAutomaticCommitAndThumbnail() async throws {
        actor OCRGate {
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var releaseContinuation: CheckedContinuation<[OcrTextLine], Never>?
            private var didEnter = false

            func waitUntilEntered() async {
                if didEnter { return }
                await withCheckedContinuation { enteredContinuation = $0 }
            }

            func waitForRelease() async -> [OcrTextLine] {
                didEnter = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                return await withCheckedContinuation { releaseContinuation = $0 }
            }

            func release(lines: [OcrTextLine]) {
                releaseContinuation?.resume(returning: lines)
                releaseContinuation = nil
            }
        }

        let prevSaveThumb = Defaults[.meetingScreenContextSaveThumbnails]
        let prevHipaa = Defaults[.hipaaMode]
        let prevMode = Defaults[.aiProcessingMode]
        let store = ScreenContextSecretStore()
        let settings = SettingsManager(keychainAccess: store.keychainAccess)
        defer {
            Defaults[.meetingScreenContextSaveThumbnails] = prevSaveThumb
            Defaults[.hipaaMode] = prevHipaa
            Defaults[.aiProcessingMode] = prevMode
        }
        settings.meetingScreenContextSaveThumbnails = true
        settings.hipaaMode = false
        settings.aiProcessingMode = AIProcessingMode.offline.rawValue

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenPauseRace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let sessionID = UUID()
        let gate = OCRGate()
        var publishedScenes: [[MeetingScreenScene]] = []
        let observer = MeetingScreenContextObserver(
            sessionID: sessionID,
            settingsManager: settings,
            appSupportRoot: tempRoot,
            elapsedProvider: { 45 },
            detectedAppProvider: { nil },
            ocrProvider: { _ in
                await gate.waitForRelease()
            },
            onScenesUpdated: { scenes, _, _ in
                publishedScenes.append(scenes)
            }
        )

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: 32,
                height: 32,
                bitsPerComponent: 8,
                bytesPerRow: 128,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let fp = FrameFingerprint(dhash: 0x1234, blockLuma: [Float](repeating: 80, count: 144), visualComplexity: 0.2)
        let candidate = PendingSceneCandidate(
            fingerprint: fp,
            capturedAtSeconds: 45,
            cue: ScreenShareCue(isSharing: true, presenter: "Alice", isLocalShare: false, appName: "Zoom"),
            captureSource: .remoteShare,
            windowTitle: "Zoom Meeting",
            changeScore: 0.4
        )

        let commitTask = Task {
            await observer.processAutomaticCandidate(candidate, cgImage: cgImage)
        }
        await gate.waitUntilEntered()
        observer.setUserPaused(true)
        await gate.release(lines: [
            OcrTextLine(text: "Slide that arrived while paused", xNorm: 0.1, yNorm: 0.2, heightNorm: 0.05)
        ])

        let committed = await commitTask.value
        XCTAssertNil(committed)
        XCTAssertTrue(observer.stopAndSnapshot(finalElapsedSeconds: 600).isEmpty)
        XCTAssertTrue(publishedScenes.isEmpty)
        let sessionDir = MeetingScreenThumbnailStore.sessionDirectory(
            meetingID: sessionID.uuidString.lowercased(),
            appSupportRoot: tempRoot
        )
        XCTAssertFalse(sessionDir.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)
    }

    func testContinuationMergeEnforcesMaxScenesCap() {
        let cap = MeetingScreenContextAnalyzer.maxScenesPerMeeting
        let prior: [MeetingScreenScene] = (0..<cap).map { idx in
            MeetingScreenScene(
                id: "prior-\(idx)",
                startedAtSeconds: Double(idx * 10),
                endedAtSeconds: Double(idx * 10 + 5),
                dwellSeconds: 5,
                presenter: "Alice",
                captureSource: .remoteShare,
                appName: "Zoom",
                kind: .slide,
                title: "Prior Slide \(idx)",
                ocrText: "Prior slide content \(idx)",
                changeScore: 0.2,
                frameCount: 1,
                hasThumbnail: false
            )
        }
        let incoming: [MeetingScreenScene] = (0..<5).map { idx in
            let offset = Double((cap + idx) * 10)
            return MeetingScreenScene(
                id: "cont-\(idx)",
                startedAtSeconds: offset,
                endedAtSeconds: offset + 5,
                dwellSeconds: 5,
                presenter: "Alice",
                captureSource: .remoteShare,
                appName: "Zoom",
                kind: .slide,
                title: "Continued Slide \(idx)",
                ocrText: "Continued slide content \(idx)",
                changeScore: 0.3,
                frameCount: 1,
                hasThumbnail: false
            )
        }

        let merged = MeetingScreenContextAnalyzer.mergeScenes(prior: prior, incoming: incoming)
        XCTAssertLessThanOrEqual(merged.count, cap)
        XCTAssertEqual(merged.last?.id, "cont-4")
        for idx in 1..<merged.count {
            XCTAssertLessThanOrEqual(merged[idx - 1].startedAtSeconds, merged[idx].startedAtSeconds)
        }
    }
}
