import XCTest
@testable import Resonant

@MainActor
final class WebUIBridgeTests: XCTestCase {

    private func item(
        _ kind: FeedItemKind,
        text: String = "hello there",
        date: Date = Date(),
        metadata: [String: String] = [:]
    ) -> FeedItem {
        FeedItem(
            id: UUID(), kind: kind, text: text, date: date, appName: "Slack", bundleId: nil,
            contextLabel: nil, windowTitle: nil, browserURL: nil, audioPath: nil, metadata: metadata
        )
    }

    func testItemsDropAchievementsAndJournalAndKeepOrder() {
        let feed = [
            item(.dictation, metadata: ["wordCount": "2", "durationSeconds": "4"]),
            item(.achievement),
            item(.meeting, text: "Weekly", metadata: ["title": "Weekly", "wordCount": "900", "durationSeconds": "1800"]),
            item(.journal),
            item(.memo, text: "one two three", metadata: ["title": "Walk"]),
        ]
        let mapped = WebUIBridge.items(from: feed)
        XCTAssertEqual(mapped.map(\.kind), ["dictation", "meeting", "memo"])
        XCTAssertEqual(mapped[0].wordCount, 2)
        XCTAssertEqual(mapped[0].durationSeconds, 4)
        XCTAssertEqual(mapped[1].title, "Weekly")
        XCTAssertEqual(mapped[2].wordCount, 3, "memos have no stored word count, so it is counted from the text")
    }

    func testItemsRespectLimit() {
        let feed = (0..<10).map { _ in item(.dictation) }
        XCTAssertEqual(WebUIBridge.items(from: feed, limit: 4).count, 4)
    }

    /// Imported meeting history is older than recent dictations, but folders,
    /// people and the Meetings filter still need every meeting.
    func testItemsKeepOlderMeetingsPastTheLimit() {
        let feed = (0..<10).map { _ in item(.dictation) } + [item(.meeting, text: "Old Granola call")]
        let mapped = WebUIBridge.items(from: feed, limit: 4)
        XCTAssertEqual(mapped.map(\.kind), ["dictation", "dictation", "dictation", "dictation", "meeting"])
    }

    func testItemsKeepOlderMemosAndCommandsPastTheLimit() {
        let feed = (0..<10).map { _ in item(.dictation) } + [
            item(.memo, text: "Older voice memo", metadata: ["title": "Memo"]),
            item(.command, text: "Older command"),
        ]
        let mapped = WebUIBridge.items(from: feed, limit: 4)
        XCTAssertEqual(
            mapped.map(\.kind),
            ["dictation", "dictation", "dictation", "dictation", "memo", "command"]
        )
    }

    func testWordsTodayCountsOnlyTodaysDictations() {
        let now = Date()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let feed = [
            item(.dictation, date: now, metadata: ["wordCount": "10"]),
            item(.dictation, date: now, metadata: ["wordCount": "5"]),
            item(.dictation, date: yesterday, metadata: ["wordCount": "100"]),
            item(.meeting, date: now, metadata: ["wordCount": "1000"]),
        ]
        XCTAssertEqual(WebUIBridge.wordsToday(in: feed, now: now), 15)
    }

    func testSettingsTabWebRoutes() {
        XCTAssertEqual(SettingsTab.dictionary.webRoute, WebNavigationRoute(screen: "vocabulary"))
        XCTAssertEqual(SettingsTab.space.webRoute, WebNavigationRoute(screen: "vault"))
        XCTAssertEqual(SettingsTab.support.webRoute, WebNavigationRoute(screen: "settings", section: "backup"))
        XCTAssertEqual(SettingsTab.insights.webRoute, WebNavigationRoute(screen: "insights"))
        XCTAssertEqual(SettingsTab.meetingSettings.webRoute, WebNavigationRoute(screen: "settings", section: "meetings"))
        XCTAssertEqual(SettingsTab.smartLinks.webRoute, WebNavigationRoute(screen: "settings", section: "writing", anchor: "smart-links"))
        XCTAssertEqual(SettingsTab.personalization.webRoute, WebNavigationRoute(screen: "settings", section: "writing", anchor: "personalization"))
        XCTAssertEqual(SettingsTab.space.displayName, "Vault")
    }

    func testDevServerURLOnlyAllowsLocalhost() {
        XCTAssertEqual(
            WebMainWindow.devServerURL(environment: ["RESONANT_WEBUI_DEV_URL": "http://localhost:5178"])?.absoluteString,
            "http://localhost:5178"
        )
        XCTAssertNil(WebMainWindow.devServerURL(environment: ["RESONANT_WEBUI_DEV_URL": "https://example.com"]))
        XCTAssertNil(WebMainWindow.devServerURL(environment: [:]))
    }

    func testItemsCarryBundleIdAndURLForLogos() {
        let dictation = FeedItem(
            id: UUID(), kind: .dictation, text: "hi", date: Date(), appName: "Google Chrome",
            bundleId: "com.google.Chrome", contextLabel: nil, windowTitle: nil,
            browserURL: "https://mail.proton.me/u/0/inbox", audioPath: nil, metadata: [:]
        )
        let mapped = WebUIBridge.items(from: [dictation])[0]
        XCTAssertEqual(mapped.bundleId, "com.google.Chrome")
        XCTAssertEqual(mapped.url, "https://mail.proton.me/u/0/inbox")
    }

    func testIconDataURLForInstalledSystemApp() throws {
        let url = try XCTUnwrap(WebUIBridge.iconDataURL(bundleId: "com.apple.finder"))
        XCTAssertTrue(url.hasPrefix("data:image/png;base64,"))
        XCTAssertNil(WebUIBridge.iconDataURL(bundleId: "com.example.not-installed-\(UUID().uuidString)"))
    }

    func testMeetingEventsUseOccurrenceKeyAndTrimURL() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let event = MeetingCalendarEvent(
            id: "evt", title: "  ", startDate: start, endDate: start.addingTimeInterval(1800),
            organizerName: nil, attendeeNames: ["A", "B"], attendeeEmails: [],
            conferencingURL: "  https://meet.google.com/abc  ", calendarName: nil, calendarColor: nil, isRecurring: true
        )
        let mapped = WebUIBridge.meetingEvents(from: [event])[0]
        XCTAssertEqual(mapped.id, event.occurrenceKey)
        XCTAssertEqual(mapped.title, "Untitled meeting")
        XCTAssertEqual(mapped.url, "https://meet.google.com/abc")
        XCTAssertEqual(mapped.attendees, 2)
    }

    func testLiveMeetingHiddenWhenIdleAndShownWhileRecording() {
        let companion = MeetingCompanionState()
        XCTAssertNil(WebUIBridge.liveMeeting(from: companion))
        companion.beginStarting(origin: .app, title: "Weekly", detectedAppName: "Zoom", subtitle: nil)
        let live = WebUIBridge.liveMeeting(from: companion)
        XCTAssertEqual(live?.phase, "starting")
        XCTAssertEqual(live?.title, "Weekly")
        XCTAssertEqual(live?.appName, "Zoom")
        XCTAssertNotNil(live?.startedAt)
    }

    func testFirstName() {
        XCTAssertEqual(WebUIBridge.firstName(fullName: "Ada Lovelace"), "Ada")
        XCTAssertNil(WebUIBridge.firstName(fullName: ""))
    }

    /// Push payloads match bridge.ts: `startedAt` and `total` are `null`, not
    /// missing, when unknown; optional fields are left out.
    func testPushPayloadsCarryExplicitNulls() throws {
        func object(_ value: any Encodable) throws -> [String: Any] {
            let json = try WebUIBridge.json(value)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }

        let idle = try object(WebUIBridge.RecordingState(isRecording: false, startedAt: nil))
        XCTAssertEqual(idle["isRecording"] as? Bool, false)
        XCTAssertTrue(idle["startedAt"] is NSNull, "startedAt: null")
        XCTAssertNil(idle["source"])
        XCTAssertNil(idle["micName"])

        let recording = try object(WebUIBridge.RecordingState(isRecording: true, startedAt: "2026-11-28T09:00:00Z", source: "memo", micName: "Studio Mic"))
        XCTAssertEqual(recording["startedAt"] as? String, "2026-11-28T09:00:00Z")
        XCTAssertEqual(recording["source"] as? String, "memo")
        XCTAssertEqual(recording["micName"] as? String, "Studio Mic")

        let listing = try object(WebUIBridge.ImportProgressPayload(ExternalImportProgress(source: "granola", phase: "listing", done: 16, total: nil)))
        XCTAssertEqual(listing["source"] as? String, "granola")
        XCTAssertEqual(listing["phase"] as? String, "listing")
        XCTAssertEqual(listing["done"] as? Int, 16)
        XCTAssertTrue(listing["total"] is NSNull, "total: null")

        let fetching = try object(WebUIBridge.ImportProgressPayload(ExternalImportProgress(source: "granola", phase: "fetching", done: 3, total: 48)))
        XCTAssertEqual(fetching["total"] as? Int, 48)
    }

    func testJSStringEscapes() {
        XCTAssertEqual(WebUIBridge.jsString("feed.changed"), "\"feed.changed\"")
        XCTAssertEqual(WebUIBridge.jsString("a\"b"), "\"a\\\"b\"")
    }

    /// The app ships the committed build; a missing or stale-looking bundle means
    /// someone changed WebUI/ without running `npm run build`.
    func testCommittedWebUIBundleIsSelfContained() throws {
        let index = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resonant/WebUIBundle/index.html")
        let html = try String(contentsOf: index, encoding: .utf8)
        XCTAssertTrue(html.contains("<script type=\"module\""), "scripts should be inlined")
        XCTAssertFalse(html.contains("src=\"/src/"), "index.html must be the built file, not the dev entry")
        XCTAssertFalse(html.contains("<link rel=\"stylesheet\" href="), "styles should be inlined")
        // The dev-only mock bridge (WebUI/src/mockBridge.ts) must not ship.
        for fixture in ["nik@speedinvest.com", "lena@oldendorff.com", "MOCK_SNAPSHOT", "thomas@supercenter.app"] {
            XCTAssertFalse(html.contains(fixture), "index.html ships mock fixture \(fixture)")
        }
        XCTAssertTrue(html.contains("Resonant native bridge unavailable"), "built from the bridge without the mock fallback")
    }

    func testContinueBridgeContractsMetadataDetailAndRPC() async throws {
        InterruptedMeetingMarkerStore.clear()
        defer { InterruptedMeetingMarkerStore.clear() }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("WebUIBridgeContinue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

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
        defer { bridge.tearDown() }

        let continuableID = UUID()
        let prepID = UUID()
        let remotePendingID = UUID()
        let now = Date()
        _ = await dataStore.performBackgroundWrite { context in
            context.insert(MeetingEntry(
                id: continuableID,
                startedAt: now.addingTimeInterval(-600),
                endedAt: now.addingTimeInterval(-120),
                detectedApp: "Zoom",
                customTitle: "Design Review",
                durationSeconds: 480,
                wordCount: 40,
                calendarEventID: "cal-bridge-1",
                scheduledStartAt: now.addingTimeInterval(-600),
                scheduledEndAt: now.addingTimeInterval(600),
                recordingOriginRaw: MeetingRecordingOrigin.manual.rawValue
            ))
            context.insert(MeetingEntry(
                id: prepID,
                startedAt: now.addingTimeInterval(-300),
                endedAt: nil,
                customTitle: "Prep Note",
                durationSeconds: 0,
                wordCount: 0,
                userNotes: "Agenda bullets",
                recordingOriginRaw: MeetingRecordingOrigin.manualNotes.rawValue
            ))
            context.insert(MeetingEntry(
                id: remotePendingID,
                startedAt: now.addingTimeInterval(-200),
                endedAt: now.addingTimeInterval(-100),
                customTitle: "Pending iPhone Sync",
                durationSeconds: 100,
                wordCount: 0,
                recordingOriginRaw: MeetingRecordingOrigin.manual.rawValue,
                needsRemoteTranscription: true
            ))
        }

        // FeedManager + WebUIBridge.items propagates canContinue per row.
        let feedManager = FeedManager()
        await feedManager.load(from: dataStore)
        let bridgedItems = WebUIBridge.items(from: feedManager.items)
        let contItem = try XCTUnwrap(bridgedItems.first(where: { $0.id == continuableID.uuidString }))
        let prepItem = try XCTUnwrap(bridgedItems.first(where: { $0.id == prepID.uuidString }))
        let remoteItem = try XCTUnwrap(bridgedItems.first(where: { $0.id == remotePendingID.uuidString }))
        XCTAssertEqual(contItem.canContinue, true)
        XCTAssertEqual(prepItem.canContinue, false)
        XCTAssertEqual(remoteItem.canContinue, false)

        // meetings.detail reports canContinue accurately for all three states.
        let contDetail = try await bridge.meetingDetail(params: ["id": continuableID.uuidString])
        let prepDetail = try await bridge.meetingDetail(params: ["id": prepID.uuidString])
        let remoteDetail = try await bridge.meetingDetail(params: ["id": remotePendingID.uuidString])
        XCTAssertTrue(contDetail.canContinue)
        XCTAssertFalse(prepDetail.canContinue)
        XCTAssertFalse(remoteDetail.canContinue)

        // meetings.today populates recentContinuable and maps recordedMeetingId onto events.
        InterruptedMeetingMarkerStore.save(meetingID: continuableID, endedAt: now.addingTimeInterval(-120))
        let rawToday = try await bridge.handleMeetings(.meetingsToday, params: [:])
        let today = try XCTUnwrap(rawToday as? WebUIBridge.MeetingsToday)
        XCTAssertEqual(today.recentContinuable?.id, continuableID.uuidString)
        XCTAssertEqual(today.recentContinuable?.interrupted, true)

        let eventDTOs = WebUIBridge.meetingEvents(
            from: [
                MeetingCalendarEvent(
                    id: "cal-bridge-1",
                    title: "Design Review",
                    startDate: now.addingTimeInterval(-600),
                    endDate: now.addingTimeInterval(600),
                    organizerName: nil,
                    attendeeNames: [],
                    attendeeEmails: [],
                    conferencingURL: nil,
                    calendarName: nil,
                    calendarColor: nil,
                    isRecurring: false
                ),
            ],
            candidates: await appState.recentMeetingContinuationCandidates()
        )
        XCTAssertEqual(eventDTOs.first?.recordedMeetingId, continuableID.uuidString)

        // meetings.continue rejects invalid UUIDs and non-continuable prep entries.
        do {
            _ = try await bridge.handleMeetings(.meetingsContinue, params: ["meetingId": "not-a-uuid"])
            XCTFail("Expected invalid UUID to throw")
        } catch {}

        do {
            _ = try await bridge.handleMeetings(.meetingsContinue, params: ["meetingId": prepID.uuidString])
            XCTFail("Expected prep-only entry to fail meetings.continue")
        } catch {}
    }

    func testMissedPushWhileWindowHiddenFlagTracksHiddenPushes() {
        let bridge = WebUIBridge(appState: nil, surface: .main)
        bridge.setVisible(true)
        XCTAssertFalse(bridge.missedPushWhileWindowHidden)

        bridge.push("models.changed", payload: ["ok": true])
        XCTAssertTrue(bridge.missedPushWhileWindowHidden)

        bridge.tearDown()
        XCTAssertFalse(bridge.missedPushWhileWindowHidden)
    }

    func testEnsureActivePreparationStartedSynchronouslyMarksDownloadingInSnapshot() async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let nano = StubBridgeTranscriber(id: "cohere-transcribe-2-nano-q8", isDownloaded: false, isLoaded: false)
        nano.holdDownloadStream = stream
        let registry = ModelRegistry(
            adapters: [nano],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        registry.select(id: nano.id, persistSelection: false)

        let started = registry.ensureActivePreparationStarted(source: .settings)
        XCTAssertTrue(started)

        let snap = WebUIBridge.makeModelsSnapshot(
            registry: registry,
            activeMeetingBackend: .parakeet,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { $0 == .parakeet }
        )
        XCTAssertTrue(snap.isDictationBusy)
        let nanoRow = try XCTUnwrap(snap.dictation.first(where: { $0.id == nano.id }))
        XCTAssertTrue(nanoRow.isDownloading)

        continuation.finish()
        while registry.isDownloading {
            await Task.yield()
        }
    }
}

@MainActor
final class WebUIAskTests: XCTestCase {

    private func context() -> LocalMeetingQAEngine.Context {
        LocalMeetingQAEngine.Context(
            title: "Weekly with Nik", startedAt: Date(timeIntervalSince1970: 0), durationSeconds: 600,
            attendees: ["Nik", "Sara"], humanNotes: "", enhancedNotes: nil,
            transcriptLines: [
                MeetingTranscriptLine(speakerLabel: "Nik", text: "We decided to ship the level meter before the first dictation.", offsetSeconds: 30),
                MeetingTranscriptLine(speakerLabel: "You", text: "I will send the onboarding draft to Sara by Friday.", offsetSeconds: 95),
                MeetingTranscriptLine(speakerLabel: "Sara", text: "The risk is people quitting at the microphone step.", offsetSeconds: 140),
            ],
            bookmarks: []
        )
    }

    func testRecipesMatchTheSwiftUIDrawer() {
        XCTAssertEqual(WebUIBridge.askRecipes, [.whatDidIMiss, .summarizeKeyDecisions, .extractActionItems, .objectionsAndRisks])
    }

    func testRecipeAnswersComeFromTheLocalEngine() {
        let answer = WebUIBridge.answer(question: "", recipeID: MeetingAskRecipe.extractActionItems.rawValue, context: context())
        let direct = LocalMeetingQAEngine.answer(question: MeetingAskRecipe.extractActionItems.prompt, recipe: .extractActionItems, context: context())
        XCTAssertEqual(answer.question, MeetingAskRecipe.extractActionItems.title)
        XCTAssertEqual(answer.answer, direct.answer, "same engine, same answer as the SwiftUI drawer")
        XCTAssertEqual(answer.citations.count, direct.citations.count)
        XCTAssertFalse(answer.answer.isEmpty)
    }

    func testFreeTextQuestion() {
        let answer = WebUIBridge.answer(question: "What did Sara say?", recipeID: nil, context: context())
        XCTAssertEqual(answer.question, "What did Sara say?")
        XCTAssertFalse(answer.answer.isEmpty)
    }
}

@MainActor
final class WebUIBridgeTrustTests: XCTestCase {
    private let index = URL(fileURLWithPath: "/Applications/Resonant.app/Contents/Resources/Resonant_Resonant.bundle/WebUIBundle/index.html")

    func testOnlyTheBundledPageOrExactDevOriginIsTrusted() {
        let dev = URL(string: "http://localhost:5178/")!
        XCTAssertTrue(WebMainWindow.isTrustedPage(index, bundledIndex: index, devServer: nil))
        XCTAssertTrue(WebMainWindow.isTrustedPage(URL(string: index.absoluteString + "?view=companion")!, bundledIndex: index, devServer: nil))
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(fileURLWithPath: "/tmp/evil.html"), bundledIndex: index, devServer: nil))
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(fileURLWithPath: "/Applications/Resonant.app/Contents/Resources/Resonant_Resonant.bundle/WebUIBundle/../../x.html"), bundledIndex: index, devServer: nil),
                       "no escaping the bundle folder")
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(fileURLWithPath: "/Applications/Resonant.app/Contents/Resources/Resonant_Resonant.bundle/WebUIBundleX/index.html"), bundledIndex: index, devServer: nil))
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(string: "data:text/html,<script>1</script>")!, bundledIndex: index, devServer: nil))
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(string: "about:blank")!, bundledIndex: index, devServer: nil))
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(string: "http://localhost:5178/")!, bundledIndex: index, devServer: nil),
                       "loopback is untrusted unless it's the configured dev server")
        XCTAssertTrue(WebMainWindow.isTrustedPage(URL(string: "http://localhost:5178/?view=auth")!, bundledIndex: index, devServer: dev))
        XCTAssertFalse(WebMainWindow.isTrustedPage(URL(string: "http://localhost:9999/")!, bundledIndex: index, devServer: dev))
        XCTAssertFalse(WebMainWindow.isTrustedPage(nil, bundledIndex: index, devServer: dev))
    }

    func testEachSurfaceOnlyAnswersItsOwnMethods() {
        typealias S = WebUIBridge.Surface
        XCTAssertTrue(S.main.allows("home.snapshot"))
        XCTAssertTrue(S.main.allows("org.createFolder"))
        XCTAssertTrue(S.main.allows("org.autoTag"))
        XCTAssertTrue(S.main.allows("item.delete"))
        XCTAssertTrue(S.main.allows("clipboard.write"))
        XCTAssertTrue(S.main.allows("clipboard.read"))
        XCTAssertTrue(S.main.allows("mcp.status"))
        XCTAssertTrue(S.main.allows("mcp.setEnabled"))
        XCTAssertTrue(S.main.allows("settings.full"))
        XCTAssertTrue(S.main.allows("settings.update"))
        XCTAssertTrue(S.main.allows("dictionary.list"))
        XCTAssertTrue(S.main.allows("dictionary.add"))
        XCTAssertTrue(S.main.allows("dictionary.delete"))
        XCTAssertTrue(S.main.allows("vault.info"))
        XCTAssertTrue(S.main.allows("vault.reveal"))
        XCTAssertTrue(S.main.allows("meetings.joinAndRecord"))
        XCTAssertFalse(S.main.allows("auth.password"))
        XCTAssertTrue(S.companion.allows("meetings.notes"))
        XCTAssertTrue(S.companion.allows("meetings.joinAndRecord"))
        XCTAssertTrue(S.companion.allows("companion.mode"))
        XCTAssertFalse(S.companion.allows("org.deleteFolder"))
        XCTAssertFalse(S.companion.allows("item.copy"))
        XCTAssertFalse(S.companion.allows("item.delete"))
        XCTAssertFalse(S.companion.allows("mcp.status"))
        XCTAssertFalse(S.companion.allows("settings.full"))
        XCTAssertFalse(S.companion.allows("vault.info"))
        XCTAssertTrue(S.auth.allows("auth.verifyCode"))
        XCTAssertFalse(S.auth.allows("meetings.stop"))
        XCTAssertFalse(S.auth.allows("meetings.joinAndRecord"))
        XCTAssertFalse(S.auth.allows("home.snapshot"))
        for s in [S.main, .companion, .auth] { XCTAssertTrue(s.allows("window.drag")) }
    }

    func testLateNotesWriteFromAnEarlierRecordingIsDropped() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let second = first.addingTimeInterval(3600)
        let firstISO = ISO8601DateFormatter().string(from: first)
        XCTAssertTrue(WebUIBridge.notesWriteTargetsCurrentRecording(session: firstISO, startTimes: [first, nil]))
        XCTAssertFalse(WebUIBridge.notesWriteTargetsCurrentRecording(session: firstISO, startTimes: [second, second]))
        XCTAssertTrue(WebUIBridge.notesWriteTargetsCurrentRecording(session: nil, startTimes: [second]))
    }

    func testWindowRadiusUserScriptInjectsAtDocumentStart() {
        let script = WebMainWindowController.windowRadiusUserScript()
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertTrue(script.isForMainFrameOnly)
        XCTAssertTrue(script.source.contains("--win-radius"))
        XCTAssertTrue(script.source.contains("\(WebMainWindowController.windowCornerRadiusPx)px"))
        XCTAssertEqual(script.source, WebMainWindowController.windowRadiusScriptSource(radiusPx: WebMainWindowController.windowCornerRadiusPx))
        XCTAssertTrue(WebMainWindowController.windowRadiusScriptSource(radiusPx: 0).contains("'0px'"))
    }

    func testPerceptualMicLevelAppliesCurveAndClamps() {
        XCTAssertEqual(WebUIBridge.perceptualMicLevel(-0.2), 0)
        XCTAssertEqual(WebUIBridge.perceptualMicLevel(0), 0)
        XCTAssertEqual(WebUIBridge.perceptualMicLevel(1.5), 1)
        let mid = WebUIBridge.perceptualMicLevel(0.25)
        XCTAssertGreaterThan(mid, 0.4)
        XCTAssertLessThan(mid, 0.55)
    }

    func testValidatedMeetingURLAndDetectURLResolution() {
        XCTAssertNotNil(WebUIBridge.validatedMeetingURL("https://meet.google.com/abc"))
        XCTAssertNotNil(WebUIBridge.validatedMeetingURL("zoommtg://zoom.us/join?confno=123"))
        XCTAssertNotNil(WebUIBridge.validatedMeetingURL("msteams://teams.microsoft.com/l/meetup-join/1"))
        XCTAssertNil(WebUIBridge.validatedMeetingURL("javascript:alert(1)"))
        XCTAssertNil(WebUIBridge.validatedMeetingURL("file:///etc/passwd"))
        XCTAssertNil(WebUIBridge.validatedMeetingURL("   "))

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let activeMeet = MeetingCalendarEvent(
            id: "e2", title: "Weekly with Nik", startDate: now.addingTimeInterval(-300), endDate: now.addingTimeInterval(1500),
            organizerName: nil, attendeeNames: [], attendeeEmails: [],
            conferencingURL: "https://meet.google.com/abc-def", calendarName: nil, calendarColor: nil, isRecurring: false
        )

        // Matched calendar occurrence on the detection resolves to its own URL.
        XCTAssertEqual(
            WebUIBridge.resolveDetectedMeetingURL(
                detectedURL: nil,
                detectedEventID: activeMeet.occurrenceKey,
                events: [activeMeet]
            ),
            "https://meet.google.com/abc-def"
        )

        // Direct browser URL on the detection takes precedence over any calendar URL.
        XCTAssertEqual(
            WebUIBridge.resolveDetectedMeetingURL(
                detectedURL: "https://meet.google.com/xyz-adhoc",
                detectedEventID: activeMeet.occurrenceKey,
                events: [activeMeet]
            ),
            "https://meet.google.com/xyz-adhoc"
        )

        // Ad-hoc call on the same provider without a matching URL or occurrence never steals another event's URL.
        XCTAssertNil(
            WebUIBridge.resolveDetectedMeetingURL(
                detectedURL: nil,
                detectedEventID: nil,
                events: [activeMeet]
            )
        )

        // Unsafe scheme is rejected.
        XCTAssertNil(
            WebUIBridge.resolveDetectedMeetingURL(
                detectedURL: "javascript:alert(1)",
                detectedEventID: nil,
                events: [activeMeet]
            )
        )

        // MeetingCompanionState captures detectedURL/detectedEventID from DetectedMeeting and clears them on transition.
        let companion = MeetingCompanionState()
        let hint = MeetingCalendarHint(
            id: "e2", title: "Weekly with Nik", startDate: activeMeet.startDate, endDate: activeMeet.endDate,
            conferencingURL: "https://meet.google.com/abc-def", searchableText: "Weekly with Nik"
        )
        let detected = MeetingContextDetector.DetectedMeeting(
            app: MeetingApp(bundleID: "com.google.Chrome", name: "Google Meet"),
            windowTitle: "Meet", browserURL: "https://meet.google.com/direct-tab", calendarHint: hint, autoStartEligible: false
        )
        companion.showDetected(detected)
        XCTAssertEqual(companion.detectedURL, "https://meet.google.com/direct-tab")
        XCTAssertEqual(companion.detectedEventID, "e2#\(Int(activeMeet.startDate.timeIntervalSince1970))")
        companion.hide()
        XCTAssertNil(companion.detectedURL)
        XCTAssertNil(companion.detectedEventID)
    }

    func testCanDeleteMeetingRejectsActiveOrFinalizingMeetings() {
        let id = UUID()
        let otherID = UUID()
        XCTAssertTrue(WebUIBridge.canDeleteMeeting(id: id, activeJSONLPath: nil, activeSessionID: nil))
        XCTAssertTrue(WebUIBridge.canDeleteMeeting(id: id, activeJSONLPath: nil, activeSessionID: otherID))
        XCTAssertFalse(WebUIBridge.canDeleteMeeting(id: id, activeJSONLPath: "/tmp/live.jsonl", activeSessionID: nil))
        XCTAssertFalse(WebUIBridge.canDeleteMeeting(id: id, activeJSONLPath: nil, activeSessionID: id))
    }

    func testMCPStatusPayloadAndClaudeCommand() throws {
        let status = WebUIBridge.makeMCPStatus(
            enabled: true,
            active: true,
            scriptPath: "/Users/example/.local/bin/resonant-mcp",
            registeredClients: ["Claude Code", "Cursor"],
            configJson: "{\"mcpServers\":{}}",
            codexToml: "[mcp_servers.resonant]",
            scriptURLPath: "/Users/example/.local/bin/resonant-mcp"
        )
        XCTAssertEqual(status.claudeCliCommand, "claude mcp add -s user resonant -- /Users/example/.local/bin/resonant-mcp")
        let encoded = try WebUIBridge.json(status)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        XCTAssertEqual(dict["enabled"] as? Bool, true)
        XCTAssertEqual(dict["active"] as? Bool, true)
        XCTAssertEqual(dict["scriptPath"] as? String, "/Users/example/.local/bin/resonant-mcp")
        XCTAssertEqual(dict["registeredClients"] as? [String], ["Claude Code", "Cursor"])
        XCTAssertEqual(dict["configJson"] as? String, "{\"mcpServers\":{}}")
        XCTAssertEqual(dict["codexToml"] as? String, "[mcp_servers.resonant]")
        XCTAssertEqual(dict["claudeCliCommand"] as? String, "claude mcp add -s user resonant -- /Users/example/.local/bin/resonant-mcp")
    }

    func testClearGlassPillSettingRoundTripsThroughTheBridge() throws {
        let suite = AppDefaults.suite
        let key = "glassPillClearGlass"
        let extendedKey = "extendedTelemetryEnabled"
        let savedObject = suite.persistentDomain(forName: AppRuntime.defaultsSuiteName)?[key]
        let savedExtended = suite.persistentDomain(forName: AppRuntime.defaultsSuiteName)?[extendedKey]
        defer {
            if let savedObject {
                suite.set(savedObject, forKey: key)
            } else {
                suite.removeObject(forKey: key)
            }
            if let savedExtended {
                suite.set(savedExtended, forKey: extendedKey)
            } else {
                suite.removeObject(forKey: extendedKey)
            }
        }
        suite.removeObject(forKey: key)
        suite.removeObject(forKey: extendedKey)
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        func full() -> WebUIBridge.FullSettings {
            WebUIBridge.makeFullSettings(
                settings: settings,
                mics: [],
                templates: [],
                calendarAuthorized: false,
                isLoggedIn: false,
                hasHardwareNotch: true
            )
        }
        // Off by default, and sent as a plain boolean.
        XCTAssertFalse(settings.glassPillClearGlass)
        XCTAssertFalse(settings.hasExplicitGlassPillClearGlassPreference)
        XCTAssertFalse(full().glassPillClearGlass)
        let offDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try WebUIBridge.json(full()).utf8)) as? [String: Any])
        XCTAssertEqual(offDict[key] as? Bool, false)

        WebUIBridge.applySettingsPatch([key: true], to: settings)
        XCTAssertTrue(settings.glassPillClearGlass)
        XCTAssertTrue(full().glassPillClearGlass)
        XCTAssertEqual(suite.object(forKey: key) as? Bool, true)
        let onDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try WebUIBridge.json(full()).utf8)) as? [String: Any])
        XCTAssertEqual(onDict[key] as? Bool, true)

        // Anything but a boolean leaves the choice alone.
        WebUIBridge.applySettingsPatch([key: "yes"], to: settings)
        XCTAssertTrue(settings.glassPillClearGlass)

        WebUIBridge.applySettingsPatch([key: false], to: settings)
        XCTAssertFalse(settings.glassPillClearGlass)
        XCTAssertFalse(full().glassPillClearGlass)
        XCTAssertEqual(suite.object(forKey: key) as? Bool, false)
        XCTAssertTrue(settings.hasExplicitGlassPillClearGlassPreference, "turned off is a choice too")
    }

    func testLabsFlagsAndExtendedTelemetryRoundTripAndCoupleThroughBridge() throws {
        let suite = AppDefaults.suite
        let trackedKeys = [
            "labsAllIndicatorsEnabled",
            "glassPillClearGlass",
            "glassCircleEnabled",
            "glassCircleHideWhenIdle",
            "glassCirclePositionPinned",
            "glassCirclePositionX",
            "glassCirclePositionY",
            "glassCircleDisplayID",
            "liveFieldStreamingEnabled",
            "labsMeetingTagsEnabled",
            "labsSmartAutoStopEnabled",
            "extendedTelemetryEnabled",
            "analyticsEnabled",
            "hipaaMode",
            "dictationIndicatorStyle",
            "dictationIndicatorAtBottom",
            "bottomPillLayout",
            "meetingIndicatorStyle",
        ]
        let domain = suite.persistentDomain(forName: AppRuntime.defaultsSuiteName) ?? [:]
        let wasGlassOnly = IndicatorOffering.glassOnly
        defer {
            IndicatorOffering.glassOnly = wasGlassOnly
            for k in trackedKeys {
                if let val = domain[k] {
                    suite.set(val, forKey: k)
                } else {
                    suite.removeObject(forKey: k)
                }
            }
        }
        for k in trackedKeys {
            suite.removeObject(forKey: k)
        }
        IndicatorOffering.glassOnly = true

        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )

        func fullDict() throws -> [String: Any] {
            let full = WebUIBridge.makeFullSettings(
                settings: settings,
                mics: [],
                templates: [],
                calendarAuthorized: false,
                isLoggedIn: false,
                hasHardwareNotch: true
            )
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try WebUIBridge.json(full).utf8)) as? [String: Any])
        }

        let initial = try fullDict()
        XCTAssertEqual(initial["labsAllIndicatorsEnabled"] as? Bool, false)
        XCTAssertEqual(initial["labsMeetingTagsEnabled"] as? Bool, false)
        XCTAssertEqual(initial["labsSmartAutoStopEnabled"] as? Bool, false)
        XCTAssertEqual(initial["glassOnlyIndicators"] as? Bool, true)
        XCTAssertEqual(initial["extendedTelemetryEnabled"] as? Bool, false)

        // Enabling a Labs flag unlocks indicators and auto-enables extended telemetry.
        WebUIBridge.applySettingsPatch([
            "labsAllIndicatorsEnabled": true,
            "dictationIndicatorStyle": "caretDot",
        ], to: settings)
        XCTAssertTrue(settings.labsAllIndicatorsEnabled)
        XCTAssertFalse(settings.isGlassOnlyIndicators)
        XCTAssertEqual(settings.dictationIndicatorStyle, .caretDot)
        XCTAssertTrue(settings.extendedTelemetryEnabled)
        let unlocked = try fullDict()
        XCTAssertEqual(unlocked["labsAllIndicatorsEnabled"] as? Bool, true)
        XCTAssertEqual(unlocked["glassOnlyIndicators"] as? Bool, false)
        XCTAssertEqual(unlocked["extendedTelemetryEnabled"] as? Bool, true)

        // Turning off extendedTelemetryEnabled in Privacy leaves Labs flags enabled.
        WebUIBridge.applySettingsPatch(["extendedTelemetryEnabled": false], to: settings)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
        XCTAssertTrue(settings.labsAllIndicatorsEnabled)

        // Enabling Meeting tags updates settings, JSON serialization, and couples extended telemetry.
        WebUIBridge.applySettingsPatch(["labsMeetingTagsEnabled": true], to: settings)
        XCTAssertTrue(settings.labsMeetingTagsEnabled)
        XCTAssertTrue(settings.extendedTelemetryEnabled)
        let withMeetingTags = try fullDict()
        XCTAssertEqual(withMeetingTags["labsMeetingTagsEnabled"] as? Bool, true)
        WebUIBridge.applySettingsPatch(["labsMeetingTagsEnabled": false, "extendedTelemetryEnabled": false], to: settings)
        XCTAssertFalse(settings.labsMeetingTagsEnabled)

        // Turning on Glass Circle updates settings, JSON serialization, couples extended telemetry, and reset restores home.
        WebUIBridge.applySettingsPatch(["analyticsEnabled": true], to: settings)
        settings.hipaaMode = false
        WebUIBridge.applySettingsPatch(["extendedTelemetryEnabled": false], to: settings)
        WebUIBridge.applySettingsPatch([
            "glassCircleEnabled": true,
            "glassCircleHideWhenIdle": true,
            "glassCirclePositionPinned": true,
        ], to: settings)
        XCTAssertTrue(settings.glassCircleEnabled)
        XCTAssertTrue(settings.glassCircleHideWhenIdle)
        XCTAssertTrue(settings.glassCirclePositionPinned)
        XCTAssertTrue(settings.extendedTelemetryEnabled)
        let withCircle = try fullDict()
        XCTAssertEqual(withCircle["glassCircleEnabled"] as? Bool, true)
        XCTAssertEqual(withCircle["glassCircleHideWhenIdle"] as? Bool, true)
        XCTAssertEqual(withCircle["glassCirclePositionPinned"] as? Bool, true)
        WebUIBridge.applySettingsPatch(["glassCirclePositionPinned": false], to: settings)
        XCTAssertFalse(settings.glassCirclePositionPinned)
        XCTAssertEqual(try fullDict()["glassCirclePositionPinned"] as? Bool, false)
        settings.glassCirclePosition = CGPoint(x: 0.85, y: 0.72)
        settings.glassCircleDisplayID = 42
        XCTAssertFalse(settings.isGlassCircleAtHome)
        WebUIBridge.applySettingsPatch(["resetGlassCirclePosition": true], to: settings)
        XCTAssertTrue(settings.isGlassCircleAtHome)
        XCTAssertNil(settings.glassCircleDisplayID)

        // Enabling Smart meeting auto-stop updates settings, JSON serialization, and couples extended telemetry.
        WebUIBridge.applySettingsPatch(["extendedTelemetryEnabled": false], to: settings)
        WebUIBridge.applySettingsPatch(["labsSmartAutoStopEnabled": true], to: settings)
        XCTAssertTrue(settings.labsSmartAutoStopEnabled)
        XCTAssertTrue(settings.extendedTelemetryEnabled)
        let withSmartAutoStop = try fullDict()
        XCTAssertEqual(withSmartAutoStop["labsSmartAutoStopEnabled"] as? Bool, true)
        WebUIBridge.applySettingsPatch(["labsSmartAutoStopEnabled": false, "extendedTelemetryEnabled": false], to: settings)
        XCTAssertFalse(settings.labsSmartAutoStopEnabled)

        // Turning off Additional indicators reverts indicator choices back to Glass Pill / Glass Tab.
        WebUIBridge.applySettingsPatch(["labsAllIndicatorsEnabled": false], to: settings)
        XCTAssertTrue(settings.isGlassOnlyIndicators)
        XCTAssertEqual(settings.dictationIndicatorStyle, .bottomPill)
        XCTAssertEqual(settings.bottomPillLayout, .glass)
        XCTAssertEqual(settings.meetingIndicatorStyle, .screenEdge)

        // Turning analyticsEnabled off revokes extended telemetry and blocks Labs auto-enable.
        WebUIBridge.applySettingsPatch(["extendedTelemetryEnabled": true], to: settings)
        XCTAssertTrue(settings.extendedTelemetryEnabled)
        WebUIBridge.applySettingsPatch(["analyticsEnabled": false], to: settings)
        XCTAssertFalse(settings.analyticsEnabled)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
        WebUIBridge.applySettingsPatch(["glassPillClearGlass": true], to: settings)
        XCTAssertTrue(settings.glassPillClearGlass)
        XCTAssertFalse(settings.extendedTelemetryEnabled)

        // Turning analytics back on + HIPAA Mode active keeps extended telemetry off.
        WebUIBridge.applySettingsPatch(["analyticsEnabled": true], to: settings)
        settings.hipaaMode = true
        WebUIBridge.applySettingsPatch(["liveFieldStreamingEnabled": true], to: settings)
        XCTAssertTrue(settings.liveFieldStreamingEnabled)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
    }

    func testFullSettingsBuildAndPatch() throws {
        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        let prevMemoPreview = settings.memoLiveTranscriptPreviewEnabled
        let prevLang = settings.transcriptionLanguage
        let prevMic = settings.inputDeviceUID
        let prevFollowSystem = settings.followSystemMicrophone
        let prevTemplate = settings.meetingDefaultTemplateID
        let prevDoubleTapLock = settings.hotkeyDoubleTapLockEnabled
        let prevDictationAtBottom = settings.dictationIndicatorAtBottom
        defer {
            settings.memoLiveTranscriptPreviewEnabled = prevMemoPreview
            settings.transcriptionLanguage = prevLang
            settings.inputDeviceUID = prevMic
            settings.followSystemMicrophone = prevFollowSystem
            settings.meetingDefaultTemplateID = prevTemplate
            settings.hotkeyDoubleTapLockEnabled = prevDoubleTapLock
            settings.dictationIndicatorAtBottom = prevDictationAtBottom
        }

        WebUIBridge.applySettingsPatch([
            "hotkeyDoubleTapLockEnabled": true,
            "dictationAtBottom": true,
            "memoLiveTranscriptPreviewEnabled": false,
            "transcriptionLanguage": "en",
            "inputDeviceUID": "mic-1",
            "meetingDefaultTemplateID": "standup",
        ], to: settings)

        let full = WebUIBridge.makeFullSettings(
            settings: settings,
            mics: [.init(uid: "mic-1", name: "Studio Mic")],
            templates: [.init(id: "topics", name: "Topics"), .init(id: "standup", name: "Daily Standup")],
            calendarAuthorized: true,
            isLoggedIn: false,
            hasHardwareNotch: true
        )
        XCTAssertTrue(settings.hotkeyDoubleTapLockEnabled)
        XCTAssertTrue(settings.dictationIndicatorAtBottom)
        XCTAssertEqual(full.hotkeyDoubleTapLockEnabled, true)
        XCTAssertEqual(full.commandShortcutEnabled, settings.aiCommandsEnabled)
        XCTAssertEqual(full.dictationAtBottom, true)
        XCTAssertEqual(full.hasHardwareNotch, true)
        XCTAssertEqual(full.memoLiveTranscriptPreviewEnabled, false)
        XCTAssertEqual(full.transcriptionLanguage, "en")
        XCTAssertEqual(full.inputDeviceUID, "mic-1")
        XCTAssertEqual(full.meetingDefaultTemplateID, "standup")
        XCTAssertEqual(full.availableMics, [.init(uid: "mic-1", name: "Studio Mic")])
        XCTAssertEqual(full.templates.count, 2)
        XCTAssertEqual(full.calendarAuthorized, true)

        let encoded = try WebUIBridge.json(full)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        XCTAssertEqual(dict["hotkeyDoubleTapLockEnabled"] as? Bool, true)
        XCTAssertEqual(dict["commandShortcutEnabled"] as? Bool, settings.aiCommandsEnabled)
        XCTAssertEqual(dict["dictationAtBottom"] as? Bool, true)
        XCTAssertEqual(dict["hasHardwareNotch"] as? Bool, true)
        XCTAssertEqual(dict["memoLiveTranscriptPreviewEnabled"] as? Bool, false)
        XCTAssertEqual(dict["followSystemMicrophone"] as? Bool, settings.followSystemMicrophone)
        XCTAssertEqual(dict["hotkeyTrigger"] as? String, settings.hotkeyTrigger.rawValue)
        XCTAssertEqual(dict["hotkeyTriggerLabel"] as? String, settings.hotkeyTrigger.displayName)

        let commandEnabledFull = WebUIBridge.makeFullSettings(
            settings: settings,
            mics: [.init(uid: "mic-1", name: "Studio Mic")],
            templates: [.init(id: "topics", name: "Topics")],
            calendarAuthorized: true,
            isLoggedIn: false,
            hasHardwareNotch: true,
            commandShortcutEnabled: true
        )
        XCTAssertEqual(commandEnabledFull.commandShortcutEnabled, true)
        let commandEncoded = try WebUIBridge.json(commandEnabledFull)
        let commandDict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(commandEncoded.utf8)) as? [String: Any])
        XCTAssertEqual(commandDict["commandShortcutEnabled"] as? Bool, true)

        WebUIBridge.applySettingsPatch(["inputDeviceUID": NSNull()], to: settings)
        XCTAssertNil(settings.inputDeviceUID)
        XCTAssertTrue(settings.followSystemMicrophone)
        XCTAssertEqual(settings.microphoneSelection, .systemDefault)

        WebUIBridge.applySettingsPatch(["microphoneSelection": "automatic"], to: settings)
        XCTAssertNil(settings.inputDeviceUID)
        XCTAssertFalse(settings.followSystemMicrophone)
        XCTAssertEqual(settings.microphoneSelection, .automatic)

        WebUIBridge.applySettingsPatch(["microphoneSelection": "systemDefault"], to: settings)
        XCTAssertNil(settings.inputDeviceUID)
        XCTAssertTrue(settings.followSystemMicrophone)
        XCTAssertEqual(settings.microphoneSelection, .systemDefault)
    }

    func testHipaaModeRoundTripsThroughSettingsPatch() async throws {
        let suite = AppDefaults.suite
        let trackedKeys = [
            "hipaaMode",
            "extendedTelemetryEnabled",
            "cloudPersonalizationExamplesEnabled",
            "analyticsEnabled",
        ]
        let domain = suite.persistentDomain(forName: AppRuntime.defaultsSuiteName) ?? [:]
        defer {
            for k in trackedKeys {
                if let val = domain[k] {
                    suite.set(val, forKey: k)
                } else {
                    suite.removeObject(forKey: k)
                }
            }
        }
        for k in trackedKeys {
            suite.removeObject(forKey: k)
        }

        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        settings.analyticsEnabled = true
        settings.extendedTelemetryEnabled = true
        settings.cloudPersonalizationExamplesEnabled = true

        var diagnosticsNotifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .sentryDiagnosticsConfigurationChanged,
            object: nil,
            queue: nil
        ) { _ in
            diagnosticsNotifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        WebUIBridge.applySettingsPatch(["hipaaMode": true], to: settings)
        XCTAssertTrue(settings.hipaaMode)
        XCTAssertEqual(suite.object(forKey: "hipaaMode") as? Bool, true)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
        XCTAssertFalse(settings.cloudPersonalizationExamplesEnabled)
        XCTAssertEqual(diagnosticsNotifications, 1, "hipaaMode=true notifies once even while clearing extendedTelemetryEnabled")
        let enabledFull = WebUIBridge.makeFullSettings(
            settings: settings,
            mics: [],
            templates: [],
            calendarAuthorized: false,
            isLoggedIn: false,
            hasHardwareNotch: true
        )
        XCTAssertEqual(enabledFull.hipaaMode, true)

        // Co-patching extendedTelemetryEnabled while hipaaMode is on keeps extendedTelemetryEnabled off.
        let countBeforeCoPatch = diagnosticsNotifications
        WebUIBridge.applySettingsPatch(["hipaaMode": true, "extendedTelemetryEnabled": true], to: settings)
        XCTAssertTrue(settings.hipaaMode)
        XCTAssertFalse(settings.extendedTelemetryEnabled)
        XCTAssertEqual(diagnosticsNotifications, countBeforeCoPatch, "no-op hipaaMode=true does not re-notify")

        // Non-boolean values leave hipaaMode unchanged.
        WebUIBridge.applySettingsPatch(["hipaaMode": "invalid"], to: settings)
        XCTAssertTrue(settings.hipaaMode)

        let countBeforeDisable = diagnosticsNotifications
        WebUIBridge.applySettingsPatch(["hipaaMode": false], to: settings)
        XCTAssertFalse(settings.hipaaMode)
        XCTAssertEqual(suite.object(forKey: "hipaaMode") as? Bool, false)
        XCTAssertEqual(diagnosticsNotifications, countBeforeDisable + 1)
        let disabledFull = WebUIBridge.makeFullSettings(
            settings: settings,
            mics: [],
            templates: [],
            calendarAuthorized: false,
            isLoggedIn: false,
            hasHardwareNotch: true
        )
        XCTAssertEqual(disabledFull.hipaaMode, false)

        // RemoteMCPManager transitions between HIPAA-blocked and active when hipaaMode toggles.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResonantHIPAARemoteTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let store = DataStore(storeURLOverride: tempDir.appendingPathComponent("test.store"))
        let manager = RemoteMCPManager(dataStore: store, directoryURL: tempDir)
        defer {
            manager.stop()
            try? FileManager.default.removeItem(at: tempDir)
        }

        manager.sync(
            enabled: true,
            mode: "local",
            customPublicURL: "https://proxy.example.com/mcp",
            secretPathEnabled: true,
            hipaaMode: true
        )
        let blockedSnap = manager.snapshot(
            enabled: true,
            mode: "local",
            customPublicURL: "https://proxy.example.com/mcp",
            secretPathEnabled: true,
            hipaaMode: true
        )
        XCTAssertTrue(blockedSnap.hipaaBlocked)
        XCTAssertFalse(blockedSnap.running)
        XCTAssertEqual(blockedSnap.tunnelState, "blocked_hipaa")
        XCTAssertNil(blockedSnap.publicUrl)
        XCTAssertNil(blockedSnap.secretPathUrl)

        manager.sync(
            enabled: true,
            mode: "local",
            customPublicURL: "https://proxy.example.com/mcp",
            secretPathEnabled: true,
            hipaaMode: false
        )
        for _ in 0..<40 {
            let snap = manager.snapshot(
                enabled: true,
                mode: "local",
                customPublicURL: "https://proxy.example.com/mcp",
                secretPathEnabled: true,
                hipaaMode: false
            )
            if snap.running && snap.tunnelState == "ready" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let resumedSnap = manager.snapshot(
            enabled: true,
            mode: "local",
            customPublicURL: "https://proxy.example.com/mcp",
            secretPathEnabled: true,
            hipaaMode: false
        )
        XCTAssertFalse(resumedSnap.hipaaBlocked)
        XCTAssertTrue(resumedSnap.running)
        XCTAssertEqual(resumedSnap.tunnelState, "ready")
        XCTAssertEqual(resumedSnap.publicUrl, "https://proxy.example.com/mcp")
        XCTAssertEqual(resumedSnap.secretPathUrl, "https://proxy.example.com/mcp/t/\(resumedSnap.bearerToken)")

        manager.sync(
            enabled: true,
            mode: "local",
            customPublicURL: "https://proxy.example.com/mcp",
            secretPathEnabled: true,
            hipaaMode: true
        )
        let reblockedSnap = manager.snapshot(
            enabled: true,
            mode: "local",
            customPublicURL: "https://proxy.example.com/mcp",
            secretPathEnabled: true,
            hipaaMode: true
        )
        XCTAssertTrue(reblockedSnap.hipaaBlocked)
        XCTAssertFalse(reblockedSnap.running)
        XCTAssertEqual(reblockedSnap.tunnelState, "blocked_hipaa")
        XCTAssertNil(reblockedSnap.publicUrl)
        XCTAssertNil(reblockedSnap.secretPathUrl)
    }

    func testDictionaryAddRejectsIdenticalLowercasePair() throws {
        XCTAssertThrowsError(try WebUIBridge.validatedDictionaryAddPair(spoken: nil, written: "postgresql"))
        XCTAssertThrowsError(try WebUIBridge.validatedDictionaryAddPair(spoken: "postgresql", written: "postgresql"))
        XCTAssertThrowsError(try WebUIBridge.validatedDictionaryAddPair(spoken: nil, written: "   "))

        let mixedCase = try WebUIBridge.validatedDictionaryAddPair(spoken: nil, written: "PostgreSQL")
        XCTAssertEqual(mixedCase.spoken, "postgresql")
        XCTAssertEqual(mixedCase.written, "PostgreSQL")

        let customSpoken = try WebUIBridge.validatedDictionaryAddPair(spoken: "postgres", written: "postgresql")
        XCTAssertEqual(customSpoken.spoken, "postgres")
        XCTAssertEqual(customSpoken.written, "postgresql")
    }

    func testVaultInfoAndDictionaryDTOsAndDeleteTagCleanup() throws {
        let vault = WebUIBridge.makeVaultInfo(
            workspacePath: "/tmp/Resonant",
            dictationCount: 42,
            meetingCount: 7,
            memoCount: 3,
            historyRetentionDays: 90,
            mcpEnabled: true,
            mcpActive: false
        )
        let encoded = try WebUIBridge.json(vault)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        XCTAssertEqual(dict["workspacePath"] as? String, "/tmp/Resonant")
        XCTAssertEqual(dict["dictationCount"] as? Int, 42)
        XCTAssertEqual(dict["meetingCount"] as? Int, 7)
        XCTAssertEqual(dict["memoCount"] as? Int, 3)
        XCTAssertEqual(dict["historyRetentionDays"] as? Int, 90)
        XCTAssertEqual(dict["mcpEnabled"] as? Bool, true)
        XCTAssertEqual(dict["mcpActive"] as? Bool, false)

        let activeWord = DictionaryWord(spoken: "resonate", written: "Resonant", isAutoLearned: false)
        let suppressedWord = DictionaryWord(spoken: "foo", written: "bar", isAutoLearned: true, isSuppressed: true)
        let entries = WebUIBridge.makeDictionaryEntries(from: [activeWord, suppressedWord])
        XCTAssertEqual(entries, [.init(id: activeWord.id.uuidString, spoken: "resonate", written: "Resonant", autoLearned: false)])

        let tags = TagStore(fileURL: nil)
        tags.setTags(["bug", "code"], for: "ABC-123")
        WebUIBridge.clearTags(for: "ABC-123", in: tags)
        XCTAssertTrue(tags.tags(for: "ABC-123").isEmpty)
    }

    func testCompanionDetectFrameSitsAboveDockAndClampsOnScreen() {
        let controller = WebMeetingCompanionController()
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)

        let dock = controller.frame(for: .dock, visibleFrame: screen, dockFraction: 0.62)
        let detect = controller.frame(for: .detect, visibleFrame: screen, dockFraction: 0.62)
        XCTAssertEqual(detect.maxX, screen.maxX - WebCompanionModeStateMachine.Layout.panelInset)
        XCTAssertEqual(detect.minY, dock.minY, "detect container anchors to the docked tab baseline")
        XCTAssertGreaterThan(detect.maxY, dock.maxY, "detect tooltip extends above the docked tab")
        XCTAssertEqual(detect.height, WebCompanionModeStateMachine.Layout.detect.height)
        XCTAssertTrue(screen.contains(detect))

        // When the dock is near the top of the screen, detect clamps downward so the tooltip stays on screen.
        let topDock = controller.frame(for: .dock, visibleFrame: screen, dockFraction: 0.98)
        let topDetect = controller.frame(for: .detect, visibleFrame: screen, dockFraction: 0.98)
        XCTAssertEqual(topDetect.maxX, screen.maxX - WebCompanionModeStateMachine.Layout.panelInset)
        XCTAssertLessThanOrEqual(topDetect.maxY, screen.maxY - WebCompanionModeStateMachine.Layout.panelInset)
        XCTAssertLessThan(topDetect.minY, topDock.minY, "clamps downward when near the top edge")
        XCTAssertTrue(screen.contains(topDetect))
    }

    func testShortcutsLegendGatingMatchesMode() {
        let holdWithoutCommand = HotkeyShortcutsLegend.shortcutRows(
            mode: .hold,
            triggerKeycap: "fn",
            holdLockEnabled: true,
            doubleTapLockEnabled: true,
            commandShortcutEnabled: false
        )
        XCTAssertEqual(
            holdWithoutCommand.map(\.id),
            ["dictate", "lock-space", "lock-double-tap", "memo", "memo-lock"]
        )

        let holdWithCommand = HotkeyShortcutsLegend.shortcutRows(
            mode: .hold,
            triggerKeycap: "fn",
            holdLockEnabled: true,
            doubleTapLockEnabled: true,
            commandShortcutEnabled: true
        )
        XCTAssertEqual(
            holdWithCommand.map(\.id),
            ["dictate", "lock-space", "lock-double-tap", "memo", "memo-lock", "command"]
        )
        XCTAssertEqual(holdWithCommand.last?.keys, ["fn", "⇧ Shift"])

        let toggleWithMemoLock = HotkeyShortcutsLegend.shortcutRows(
            mode: .toggle,
            triggerKeycap: "fn",
            holdLockEnabled: true,
            doubleTapLockEnabled: true,
            commandShortcutEnabled: false
        )
        XCTAssertEqual(toggleWithMemoLock.map(\.id), ["dictate", "memo", "memo-lock"])
        XCTAssertEqual(toggleWithMemoLock.last?.keys, ["fn", "⌃ Control", "Space"])

        let toggleWithoutMemoLock = HotkeyShortcutsLegend.shortcutRows(
            mode: .toggle,
            triggerKeycap: "fn",
            holdLockEnabled: false,
            doubleTapLockEnabled: true,
            commandShortcutEnabled: false
        )
        XCTAssertEqual(toggleWithoutMemoLock.map(\.id), ["dictate", "memo"])
    }

    func testLocalSpeechAndMeetingModelsAreFreeAndListedInModelsSnapshot() {
        XCTAssertFalse(ProGating.isProOnlyModel(id: ProGating.cohereDictationModelID))
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.cohere))
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.parakeetUltra))
        XCTAssertFalse(ProGating.isProOnlyMeetingBackend(.nemotron35Lite))

        let registry = ModelRegistry()
        let snap = WebUIBridge.makeModelsSnapshot(
            registry: registry,
            activeMeetingBackend: .parakeetUltra,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: true,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 1,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { $0 == .parakeet || $0 == .parakeetUltra }
        )

        XCTAssertGreaterThanOrEqual(snap.dictation.count, 2)
        XCTAssertEqual(snap.activeDictationModelId, registry.active?.id)
        XCTAssertTrue(snap.dictation.contains(where: { $0.id == "parakeet-tdt-0.6b-v3" }))
        XCTAssertEqual(snap.activeMeetingBackendId, MeetingBackendKind.parakeetUltra.rawValue)
        XCTAssertTrue(snap.meeting.contains(where: { $0.id == "parakeetUltra" && $0.isActive && $0.isDownloaded }))
        XCTAssertFalse(snap.meeting.contains(where: { $0.id == "deepgram" }))
        XCTAssertEqual(snap.speakers.map(\.id), ["room", "recording", "offline"])
        XCTAssertEqual(snap.speakers[0].isDownloaded, true)
        XCTAssertEqual(snap.speakers[1].isDownloaded, false)
    }

    func testHotkeyTriggerOptionsAlwaysIncludePresetsAndCurrentCustomTrigger() {
        let defaults = WebUIBridge.hotkeyTriggerOptions(current: .fn)
        XCTAssertTrue(defaults.contains(where: { $0.id == "fn" && $0.label == "FN / Globe" }))
        XCTAssertTrue(defaults.contains(where: { $0.id == "rightOption" && $0.label == "Right Option" }))

        let withCustom = WebUIBridge.hotkeyTriggerOptions(current: .custom(keyCode: 106)) // F16
        XCTAssertEqual(withCustom.first?.id, "custom:106")
        XCTAssertEqual(withCustom.first?.label, "F16")
    }

    func testDeleteDownloadedModelRefusesWhilePinnedInUseAndSucceedsAfterRelease() throws {
        let model = StubBridgeTranscriber(id: "parakeet-tdt-0.6b-v3")
        let registry = ModelRegistry(adapters: [model])

        registry.retainForUse(model)
        XCTAssertThrowsError(try registry.deleteDownloadedModel(id: model.id)) { error in
            XCTAssertEqual(error as? ModelRegistryDeleteError, .modelInUse)
        }
        XCTAssertEqual(model.purgeCalls, 0)
        XCTAssertEqual(model.unloadCalls, 0)

        registry.releaseAfterUse(model)
        try registry.deleteDownloadedModel(id: model.id)
        XCTAssertEqual(model.unloadCalls, 1)
        XCTAssertEqual(model.purgeCalls, 1)
    }

    func testMakeModelsSnapshotCoordinatesSharedDownloadingAndAssignsErrorToFailedRow() throws {
        let qwen = StubBridgeTranscriber(id: "qwen3-asr-0.6b", isDownloaded: false, isLoaded: false)
        let parakeet = StubBridgeTranscriber(id: "parakeet-tdt-0.6b-v3", isDownloaded: true, isLoaded: true)

        // 1. Meeting download of Qwen3 propagates active download progress to Dictation Qwen3 row.
        let sharedRegistry = ModelRegistry(adapters: [parakeet, qwen])
        let whileMeetingDownloading = WebUIBridge.makeModelsSnapshot(
            registry: sharedRegistry,
            activeMeetingBackend: .parakeet,
            isMeetingRecording: false,
            meetingDownloadingKind: .qwen3,
            meetingDownloadProgress: 0.42,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { $0 == .parakeet }
        )
        XCTAssertTrue(whileMeetingDownloading.isDictationBusy)
        XCTAssertTrue(whileMeetingDownloading.isMeetingDownloading)
        let dictationQwen = try XCTUnwrap(whileMeetingDownloading.dictation.first(where: { $0.id == "qwen3-asr-0.6b" }))
        XCTAssertTrue(dictationQwen.isDownloading)
        XCTAssertEqual(dictationQwen.downloadProgress, 0.42, accuracy: 0.001)

        // 2. Dictation download of Qwen3 propagates active download progress to Meeting Qwen3 row.
        sharedRegistry.select(id: "qwen3-asr-0.6b", persistSelection: false)
        sharedRegistry.isDownloading = true
        sharedRegistry.downloadProgress = 0.65
        let whileDictationDownloading = WebUIBridge.makeModelsSnapshot(
            registry: sharedRegistry,
            activeMeetingBackend: .parakeet,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { $0 == .parakeet }
        )
        XCTAssertTrue(whileDictationDownloading.isMeetingDownloading)
        let meetingQwenBusy = try XCTUnwrap(whileDictationDownloading.meeting.first(where: { $0.id == "qwen3" }))
        XCTAssertTrue(meetingQwenBusy.isDownloading)
        XCTAssertEqual(meetingQwenBusy.downloadProgress, 0.65, accuracy: 0.001)

        // 3. A failed meeting download attributes lastError to the failed backend, not active Parakeet.
        sharedRegistry.isDownloading = false
        let withError = WebUIBridge.makeModelsSnapshot(
            registry: sharedRegistry,
            activeMeetingBackend: .parakeet,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: "Network timed out",
            meetingDownloadErrorKind: .qwen3,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { $0 == .parakeet }
        )
        let activeParakeetRow = try XCTUnwrap(withError.meeting.first(where: { $0.id == "parakeet" }))
        let failedQwenRow = try XCTUnwrap(withError.meeting.first(where: { $0.id == "qwen3" }))
        XCTAssertNil(activeParakeetRow.error)
        XCTAssertEqual(failedQwenRow.error, "Network timed out")
    }

    func testMakeModelsSnapshotAllowsSwitchingWhileActiveModelIsOnlyLoading() throws {
        let parakeet = StubBridgeTranscriber(id: "parakeet-tdt-0.6b-v3", isDownloaded: true, isLoaded: true)
        let bark = StubBridgeTranscriber(id: "bark-3.0-clean", isDownloaded: true, isLoaded: false)
        let registry = ModelRegistry(adapters: [parakeet, bark])
        registry.select(id: bark.id, persistSelection: false)
        registry.isDownloading = true
        registry.preparationState = .loading
        registry.downloadProgress = 1

        let snap = WebUIBridge.makeModelsSnapshot(
            registry: registry,
            activeMeetingBackend: .parakeet,
            isMeetingRecording: false,
            meetingDownloadingKind: nil,
            meetingDownloadProgress: 0,
            meetingDownloadError: nil,
            roomSpeakerDownloaded: false,
            roomSpeakerDownloading: false,
            roomSpeakerProgress: 0,
            roomSpeakerError: nil,
            recordingSpeakerDownloaded: false,
            recordingSpeakerDownloading: false,
            recordingSpeakerProgress: 0,
            recordingSpeakerError: nil,
            meetingDownloadedLookup: { $0 == .parakeet }
        )
        XCTAssertFalse(snap.isDictationBusy)
        XCTAssertFalse(snap.isMeetingDownloading)
        let barkRow = try XCTUnwrap(snap.dictation.first(where: { $0.id == bark.id }))
        XCTAssertTrue(barkRow.isDownloading)
        XCTAssertEqual(barkRow.statusText, "Loading local model…")
        let parakeetRow = try XCTUnwrap(snap.dictation.first(where: { $0.id == parakeet.id }))
        XCTAssertFalse(parakeetRow.isDownloading)
    }

    func testFeatureUsageDescriptorCoversUserActionsAndExcludesPolledReads() {
        let expectedActions: [(WebUIBridge.RPCMethod, String, String)] = [
            (.vaultReveal, "vault", "reveal"),
            (.mcpRegister, "mcp", "register_client"),
            (.localSyncStartPairing, "local_sync", "start_pairing"),
            (.memoRecord, "memo", "record"),
            (.insightsSnapshot, "insights", "view"),
        ]
        for (rpc, feature, action) in expectedActions {
            let descriptor = WebUIBridge.featureUsageDescriptor(for: rpc)
            XCTAssertEqual(descriptor?.feature, feature, rpc.rawValue)
            XCTAssertEqual(descriptor?.action, action, rpc.rawValue)
        }

        let excludedReads: [WebUIBridge.RPCMethod] = [
            .homeSnapshot,
            .vaultInfo,
            .settingsFull,
            .iconsDomains,
            .authState,
        ]
        for rpc in excludedReads {
            XCTAssertNil(WebUIBridge.featureUsageDescriptor(for: rpc), rpc.rawValue)
        }
    }

    func testCalendarEventIsHiddenMatchesOccurrenceKeyAndLegacyID() {
        let day1 = Date(timeIntervalSince1970: 1_797_200_000)
        let day2 = day1.addingTimeInterval(86_400)
        let occ1 = MeetingCalendarEvent(
            id: "series-1",
            title: "Daily Standup",
            startDate: day1,
            endDate: day1.addingTimeInterval(1800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )
        let occ2 = MeetingCalendarEvent(
            id: "series-1",
            title: "Daily Standup",
            startDate: day2,
            endDate: day2.addingTimeInterval(1800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: nil,
            calendarName: "Work",
            calendarColor: nil,
            isRecurring: true
        )

        XCTAssertTrue(occ1.isHidden(in: [occ1.occurrenceKey]))
        XCTAssertFalse(occ2.isHidden(in: [occ1.occurrenceKey]))
        XCTAssertTrue(occ1.isHidden(in: ["series-1"]))
        XCTAssertTrue(occ2.isHidden(in: ["series-1"]))
    }

    func testApplyCalendarEventHiddenAddsRemovesDeduplicatesAndPrunesStaleOccurrences() throws {
        let suite = AppDefaults.suite
        let key = "meetingTimelineHiddenEventIDs"
        let prior = suite.object(forKey: key)
        defer {
            if let prior {
                suite.set(prior, forKey: key)
            } else {
                suite.removeObject(forKey: key)
            }
        }
        suite.removeObject(forKey: key)

        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        let now = Date(timeIntervalSince1970: 1_797_246_000)
        let nowEpoch = Int(now.timeIntervalSince1970)
        let staleOcc = "stale-series#\(nowEpoch - 35 * 86_400)"
        let recentOcc = "recent-series#\(nowEpoch - 5 * 86_400)"
        let targetOcc = "today-series#\(nowEpoch + 3600)"
        settings.meetingTimelineHiddenEventIDs = ["legacy-id", staleOcc, recentOcc, recentOcc]

        XCTAssertThrowsError(
            try WebUIBridge.applyCalendarEventHidden(eventID: "   ", hidden: true, to: settings, now: now)
        ) { error in
            XCTAssertEqual(
                (error as? WebUIBridge.BridgeError)?.errorDescription,
                "meetings.setEventHidden needs an eventId"
            )
        }

        try WebUIBridge.applyCalendarEventHidden(
            eventID: "  \(targetOcc)  ",
            hidden: true,
            to: settings,
            now: now
        )
        XCTAssertEqual(settings.meetingTimelineHiddenEventIDs, ["legacy-id", recentOcc, targetOcc].sorted())

        try WebUIBridge.applyCalendarEventHidden(
            eventID: targetOcc,
            hidden: false,
            to: settings,
            now: now
        )
        XCTAssertEqual(settings.meetingTimelineHiddenEventIDs, ["legacy-id", recentOcc].sorted())
    }

    func testApplyCalendarEventHiddenRejectsActiveRecordingOrProcessingEvent() throws {
        let suite = AppDefaults.suite
        let key = "meetingTimelineHiddenEventIDs"
        let prior = suite.object(forKey: key)
        defer {
            if let prior {
                suite.set(prior, forKey: key)
            } else {
                suite.removeObject(forKey: key)
            }
        }
        suite.removeObject(forKey: key)

        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        let now = Date(timeIntervalSince1970: 1_797_246_000)
        let activeOcc = "series-1#1797246000"
        let laterOcc = "series-1#1797332400"

        XCTAssertThrowsError(
            try WebUIBridge.applyCalendarEventHidden(
                eventID: activeOcc,
                hidden: true,
                to: settings,
                now: now,
                activeEventID: activeOcc
            )
        )
        XCTAssertThrowsError(
            try WebUIBridge.applyCalendarEventHidden(
                eventID: "series-1",
                hidden: true,
                to: settings,
                now: now,
                activeEventID: activeOcc
            )
        )
        XCTAssertTrue(settings.meetingTimelineHiddenEventIDs.isEmpty)

        // Different occurrence or explicit unhide succeeds even while activeOcc is recording/saving.
        try WebUIBridge.applyCalendarEventHidden(
            eventID: laterOcc,
            hidden: true,
            to: settings,
            now: now,
            activeEventID: activeOcc
        )
        XCTAssertEqual(settings.meetingTimelineHiddenEventIDs, [laterOcc])

        try WebUIBridge.applyCalendarEventHidden(
            eventID: laterOcc,
            hidden: false,
            to: settings,
            now: now,
            activeEventID: activeOcc
        )
        XCTAssertTrue(settings.meetingTimelineHiddenEventIDs.isEmpty)
    }

    func testActiveLiveCalendarEventIDPreservesOccurrenceWhileStartupIsSuspendedAndClearsOnAbort() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("webp-cal-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: root)
            } catch {}
        }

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
        let manager = try XCTUnwrap(appState.meetingRecorderManager)
        appState.wireMeetingRecorderForTesting()

        let gate = StartupGate()
        manager.debugOnStartSessionEntered = {
            await gate.markEnteredAndWaitForRelease()
        }
        defer { manager.debugOnStartSessionEntered = nil }

        let startAt = Date(timeIntervalSince1970: 1_797_246_000)
        let captureContext = MeetingCaptureContext(
            calendarEventID: "cal-startup-1",
            scheduledStartAt: startAt,
            scheduledEndAt: startAt.addingTimeInterval(1800),
            organizerName: nil,
            attendeeNames: [],
            attendeeEmails: [],
            conferencingURL: "https://meet.google.com/abc-defg-hij",
            calendarName: "Work",
            title: "Startup Guard Meeting",
            recordingOrigin: .manual
        )
        let expectedOccurrence = "cal-startup-1#\(Int(startAt.timeIntervalSince1970))"

        let startTask = Task { @MainActor in
            await appState.startMeetingRecording(
                suggestedTitle: "Startup Guard Meeting",
                captureContext: captureContext,
                recordingOriginOverride: .manual,
                startOrigin: .app,
                allowAutoContinuation: false
            )
        }

        await gate.waitUntilEntered()

        XCTAssertEqual(appState.meetingCompanionState.phase, .starting)
        XCTAssertNil(manager.activeSession)
        XCTAssertEqual(appState.activeStartingCalendarOccurrenceKey, expectedOccurrence)
        XCTAssertEqual(WebUIBridge.activeLiveCalendarEventID(for: appState), expectedOccurrence)

        let priorSavedMeetingID = UUID()
        XCTAssertNil(WebUIBridge.activeLiveMeetingID(for: appState))
        XCTAssertNil(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: manager.activeSession?.id,
                processingMeetingID: appState.activeProcessingMeetingID,
                lastSavedMeetingID: priorSavedMeetingID,
                companionPhase: appState.meetingCompanionState.phase
            )
        )

        let settings = SettingsManager(
            launchAtLoginAccess: .init(read: { false }, write: { _ in }),
            keychainAccess: .init(
                readAuthSession: { nil },
                saveAuthSession: { _ in true },
                readValue: { _ in nil },
                saveValue: { _, _ in true },
                deleteValue: { _ in true }
            )
        )
        XCTAssertThrowsError(
            try WebUIBridge.applyCalendarEventHidden(
                eventID: expectedOccurrence,
                hidden: true,
                to: settings,
                now: startAt,
                activeEventID: WebUIBridge.activeLiveCalendarEventID(for: appState)
            )
        )

        startTask.cancel()
        await gate.release()
        await startTask.value

        XCTAssertNil(appState.activeStartingCalendarOccurrenceKey)
        XCTAssertNil(WebUIBridge.activeLiveCalendarEventID(for: appState))
    }

    func testActiveLiveMeetingIDRestrictsLastSavedFallbackToSavedPhase() {
        let activeSessionID = UUID()
        let processingID = UUID()
        let lastSavedID = UUID()

        XCTAssertNil(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: nil,
                processingMeetingID: processingID,
                lastSavedMeetingID: lastSavedID,
                companionPhase: .starting
            )
        )
        XCTAssertEqual(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: activeSessionID,
                processingMeetingID: nil,
                lastSavedMeetingID: lastSavedID,
                companionPhase: .starting
            ),
            activeSessionID
        )
        XCTAssertEqual(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: activeSessionID,
                processingMeetingID: nil,
                lastSavedMeetingID: lastSavedID,
                companionPhase: .recording
            ),
            activeSessionID
        )
        XCTAssertEqual(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: nil,
                processingMeetingID: processingID,
                lastSavedMeetingID: lastSavedID,
                companionPhase: .processing
            ),
            processingID
        )
        XCTAssertNil(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: nil,
                processingMeetingID: nil,
                lastSavedMeetingID: lastSavedID,
                companionPhase: .processing
            )
        )
        XCTAssertEqual(
            WebUIBridge.activeLiveMeetingID(
                activeSessionID: nil,
                processingMeetingID: nil,
                lastSavedMeetingID: lastSavedID,
                companionPhase: .saved
            ),
            lastSavedID
        )
        for phase in [MeetingCompanionState.Phase.detecting, .error, .hidden] {
            XCTAssertNil(
                WebUIBridge.activeLiveMeetingID(
                    activeSessionID: nil,
                    processingMeetingID: processingID,
                    lastSavedMeetingID: lastSavedID,
                    companionPhase: phase
                )
            )
        }
    }

    func testMeetingsSetEventHiddenSurfaceAllowanceAndFeatureUsage() {
        XCTAssertTrue(WebSurfaceLifecycleStateMachine.Surface.main.allows(.meetingsSetEventHidden))
        XCTAssertTrue(WebSurfaceLifecycleStateMachine.Surface.companion.allows(.meetingsSetEventHidden))
        XCTAssertFalse(WebSurfaceLifecycleStateMachine.Surface.auth.allows(.meetingsSetEventHidden))
        XCTAssertFalse(WebSurfaceLifecycleStateMachine.Surface.onboarding.allows(.meetingsSetEventHidden))

        let descriptor = WebUIBridge.featureUsageDescriptor(for: .meetingsSetEventHidden)
        XCTAssertEqual(descriptor?.feature, "meetings")
        XCTAssertEqual(descriptor?.action, "hide_calendar_event")
    }
}

private actor StartupGate {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func markEnteredAndWaitForRelease() async {
        entered = true
        enterWaiter?.resume()
        enterWaiter = nil
        if released { return }
        await withCheckedContinuation { cont in
            releaseWaiter = cont
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { cont in
            enterWaiter = cont
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class StubBridgeTranscriber: Transcriber, @unchecked Sendable {
    let id: String
    var displayName: String { id }
    let description = "stub"
    var isLoaded: Bool
    var isDownloaded: Bool
    let requiresDownload = true
    let downloadSizeBytes: Int64 = 500_000_000
    let modelURL: URL? = nil
    let supportedLanguageCodes: Set<String> = []
    let supportsAutoLanguageDetection = true
    var unloadCalls = 0
    var purgeCalls = 0
    var holdDownloadStream: AsyncStream<Void>?

    init(id: String, isDownloaded: Bool = true, isLoaded: Bool = true) {
        self.id = id
        self.isDownloaded = isDownloaded
        self.isLoaded = isLoaded
    }

    func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws {
        if let stream = holdDownloadStream {
            for await _ in stream {}
        }
        isDownloaded = true
    }
    func load() async throws { isLoaded = true }
    func transcribe(audioURL: URL, language: String?) async throws -> String { "stub" }
    func transcribe(audioSamples: [Float], language: String?) async throws -> String { "stub" }
    func unload() { unloadCalls += 1; isLoaded = false }
    func purgeDownloadedModel() { purgeCalls += 1; isDownloaded = false }
}
