import AppKit
import WebKit
import XCTest
@testable import Resonant

/// The bridge's lifecycle wiring, its RPC registry and typed params, and the
/// weak message-handler proxy against a real WKWebView.
@MainActor
final class WebUIBridgeLifecycleTests: XCTestCase {

    typealias RPCMethod = WebUIBridge.RPCMethod

    // MARK: RPC registry

    func testRPCMethodRawValuesAreUniqueAndNamespaced() {
        let raw = RPCMethod.allCases.map(\.rawValue)
        XCTAssertEqual(Set(raw).count, raw.count)
        for method in raw {
            let parts = method.split(separator: ".", omittingEmptySubsequences: false)
            if method.hasPrefix("commands.webhooks.") || method.hasPrefix("commands.pairing.") {
                XCTAssertEqual(parts.count, 3, method)
            } else {
                XCTAssertEqual(parts.count, 2, method)
            }
            XCTAssertTrue(parts.allSatisfy { !$0.isEmpty }, method)
            XCTAssertEqual(RPCMethod(rawValue: method)?.rawValue, method)
        }
    }

    /// The rule `Surface.allows` used before the typed registry, kept here to
    /// prove the permissions did not change.
    private func legacyAllows(_ surface: WebUIBridge.Surface, _ method: String) -> Bool {
        if ["app.ready", "window.drag", "window.zoom", "icons.native"].contains(method) { return true }
        switch surface {
        case .main:
            return !method.hasPrefix("auth.")
                && method != "companion.mode"
                && (!method.hasPrefix("onboarding.") || method == "onboarding.reopen")
        case .companion:
            return method.hasPrefix("meetings.") || method == "companion.mode"
        case .auth:
            return method.hasPrefix("auth.")
        case .onboarding:
            return (method.hasPrefix("onboarding.") && method != "onboarding.reopen")
                || method == "models.list"
                || method == "models.downloadDictation"
                || method == "mic.refresh"
        }
    }

    func testSurfacePermissionsMatchTheLegacyRuleForEveryMethod() {
        for surface in [WebUIBridge.Surface.main, .companion, .auth, .onboarding] {
            for rpc in RPCMethod.allCases {
                XCTAssertEqual(surface.allows(rpc), legacyAllows(surface, rpc.rawValue), "\(surface) \(rpc.rawValue)")
                XCTAssertEqual(surface.allows(rpc.rawValue), surface.allows(rpc), "\(surface) \(rpc.rawValue)")
            }
        }
    }

    func testUnknownMethodsAreAnsweredByNoSurface() {
        for surface in [WebUIBridge.Surface.main, .companion, .auth, .onboarding] {
            for method in ["", "home", "home.snapshot ", "HOME.SNAPSHOT", "meetings.unknown", "auth.unknown", "org.", "__proto__", "constructor"] {
                XCTAssertFalse(surface.allows(method), "\(surface) \(method.debugDescription)")
            }
        }
    }

    func testEachSurfaceKeepsItsBoundaries() {
        let companionExtras: Set<RPCMethod> = [.companionMode, .appReady, .windowDrag, .windowZoom, .iconsNative]
        let companion = RPCMethod.allCases.filter { WebUIBridge.Surface.companion.allows($0) }
        XCTAssertTrue(companion.allSatisfy { $0.rawValue.hasPrefix("meetings.") || companionExtras.contains($0) })
        let auth = RPCMethod.allCases.filter { WebUIBridge.Surface.auth.allows($0) }
        XCTAssertTrue(auth.allSatisfy { $0.rawValue.hasPrefix("auth.") || WebUIBridge.Surface.sharedMethods.contains($0) })
        XCTAssertFalse(RPCMethod.allCases.contains { $0.rawValue.hasPrefix("auth.") && WebUIBridge.Surface.main.allows($0) })
        XCTAssertFalse(WebUIBridge.Surface.onboarding.allows(.onboardingReopen))
        XCTAssertTrue(WebUIBridge.Surface.onboarding.allows(.onboardingState))
        XCTAssertFalse(WebUIBridge.Surface.onboarding.allows(.settingsFull))
    }

    // MARK: Typed params

    private struct Sample: Decodable, Equatable {
        let id: String
        var count: Int?
        var flag: Bool?
        var tags: [String]?
    }

    private func bridgeErrorMessage(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch let error as WebUIBridge.BridgeError {
            return error.errorDescription
        } catch {
            return "unexpected \(type(of: error))"
        }
    }

    func testBridgeParamsDecodeValidInput() throws {
        let sample = try BridgeParams.decode(Sample.self, from: ["id": "a1", "count": 3, "flag": true, "tags": ["x", "y"]])
        XCTAssertEqual(sample, Sample(id: "a1", count: 3, flag: true, tags: ["x", "y"]))
        let sparse = try BridgeParams.decode(Sample.self, from: ["id": "a2", "count": NSNull(), "extra": ["ignored": 1]])
        XCTAssertEqual(sparse, Sample(id: "a2", count: nil, flag: nil, tags: nil), "NSNull is nil; unknown keys are ignored")
    }

    func testBridgeParamsRejectMalformedInputWithABridgeError() {
        let malformed: [[String: Any]] = [
            [:],                                  // missing required id
            ["id": NSNull()],                     // null for a required key
            ["id": 42],                           // wrong type
            ["id": "a", "count": "three"],        // wrong optional type
            ["id": "a", "count": 1.5],            // not an integer
            ["id": "a", "tags": "x"],             // not an array
            ["id": "a", "date": Date()],          // not JSON at all
            ["id": "a", "n": Double.nan],         // NaN isn't JSON
            ["id": "a", "n": Double.infinity],
            ["id": "a", "nested": ["n": Double.nan]],
            ["id": "a", "list": [1.0, -Double.infinity]],
            ["id": "a", "data": Data([1, 2, 3])],
            ["id": "a", "object": NSObject()],
        ]
        for params in malformed {
            XCTAssertEqual(bridgeErrorMessage { _ = try BridgeParams.decode(Sample.self, from: params) }, BridgeParams.malformedMessage, "\(params)")
        }
        XCTAssertEqual(
            bridgeErrorMessage { _ = try BridgeParams.decode(Sample.self, from: [:], errorDescription: "sample needs an id") },
            "sample needs an id"
        )
    }

    func testNonFiniteNumbersAreFoundAnywhereInTheTree() {
        let finite: [String: Any] = ["id": "a", "n": 1.5, "flag": true, "list": [1, 2], "none": NSNull()]
        XCTAssertFalse(BridgeParams.containsNonFiniteNumber(finite))
        XCTAssertTrue(BridgeParams.containsNonFiniteNumber(["n": Double.nan]))
        XCTAssertTrue(BridgeParams.containsNonFiniteNumber(["outer": ["inner": [0.0, Double.infinity]]]))
        XCTAssertTrue(BridgeParams.containsNonFiniteNumber([["n": -Double.infinity]]))
    }

    func testBridgeParamsNeverTrapOnFuzzedInput() {
        var rng = LCG(seed: 0xB1D6E)
        let values: [Any] = [
            "a1", "", 0, -1, Int.max, 3.25, true, false, NSNull(), Double.nan, -Double.infinity,
            Date(), Data(), NSObject(), ["x"], [1, "mixed"] as [Any], ["nested": ["id": "a1"]], [NSNull()], URL(string: "https://x.test")!,
        ]
        let keys = ["id", "count", "flag", "tags", "other", ""]
        var decoded = 0
        for _ in 0..<2_000 {
            var params: [String: Any] = [:]
            for _ in 0..<Int(rng.next() % 5) {
                params[keys[Int(rng.next() % UInt64(keys.count))]] = values[Int(rng.next() % UInt64(values.count))]
            }
            do {
                _ = try BridgeParams.decode(Sample.self, from: params)
                decoded += 1
            } catch {
                XCTAssertTrue(error is WebUIBridge.BridgeError, "\(error)")
            }
        }
        XCTAssertGreaterThan(decoded, 0, "some fuzzed inputs are valid")
    }

    // MARK: Bridge without AppState

    func testHandlersFailCleanlyOnceAppStateIsGone() async {
        let bridge = WebUIBridge(appState: nil, surface: .main)
        XCTAssertEqual(bridgeErrorMessage { _ = try bridge.requireAppState() }, "App state unavailable")

        for method in ["home.snapshot", "meetings.today", "settings.full", "org.setTags", "auth.state", "calendar.state", "meetings.detail"] {
            do {
                _ = try await bridge.handle(method: method, params: ["id": UUID().uuidString])
                XCTFail("\(method) answered without AppState")
            } catch {
                XCTAssertEqual(error.localizedDescription, "App state unavailable", method)
            }
        }
        do {
            _ = try await bridge.handle(method: "nope.nothing", params: [:])
            XCTFail("unknown method answered")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Unknown method nope.nothing")
        }
    }

    func testVisibilityDrivesTheLifecycleEvenWithoutAppState() {
        let bridge = WebUIBridge(appState: nil, surface: .main)
        XCTAssertEqual(bridge.lifecycle.phase, .idle)

        bridge.setVisible(true)
        XCTAssertEqual(bridge.lifecycle.phase, .visible)
        XCTAssertEqual(bridge.lifecycle.activeTopics, WebSurfaceLifecycleStateMachine.requiredTopics(for: .main))
        XCTAssertEqual(bridge.lifecycle.observationGeneration, 1)

        bridge.setVisible(true)
        XCTAssertEqual(bridge.lifecycle.observationGeneration, 1, "re-showing only refreshes")

        bridge.setVisible(false)
        XCTAssertEqual(bridge.lifecycle.phase, .hidden)
        XCTAssertTrue(bridge.lifecycle.activeTopics.isEmpty)
        bridge.setVisible(false)
        XCTAssertEqual(bridge.lifecycle.observationGeneration, 2)

        bridge.refreshAll() // hidden: a no-op, not a crash
    }

    /// The companion page reports `app.ready` once its push listener is
    /// installed; the host replays its current mode then, so a mode change
    /// pushed before the page was listening is not lost.
    func testAppReadyReplaysTheCurrentCompanionMode() async throws {
        let appState = makeAppState()
        let bridge = WebUIBridge(appState: appState, surface: .companion)
        var nativeMode = "dock"
        var replayed: [String] = []
        bridge.onReady = { replayed.append(nativeMode) }

        nativeMode = "panel" // changed natively before the page listened
        _ = try await bridge.handle(method: "app.ready", params: [:])

        XCTAssertEqual(replayed, ["panel"])
        bridge.tearDown()
        XCTAssertNil(bridge.onReady)
    }

    func testTearDownIsTerminalAndDropsCallbacks() {
        let bridge = WebUIBridge(appState: nil, surface: .companion)
        var modes: [String] = []
        bridge.onCompanionMode = { modes.append($0) }
        bridge.streamsMeetingLevels = true
        bridge.setVisible(true)

        bridge.tearDown()
        XCTAssertTrue(bridge.lifecycle.isTornDown)
        XCTAssertNil(bridge.onCompanionMode)
        XCTAssertFalse(bridge.lifecycle.isMeetingLevelTimerRunning)

        bridge.setVisible(true)
        bridge.streamsMeetingLevels = false
        bridge.tearDown()
        XCTAssertTrue(bridge.lifecycle.isTornDown, "nothing leaves the torn-down state")
        XCTAssertTrue(bridge.lifecycle.activeTopics.isEmpty)
        XCTAssertTrue(modes.isEmpty)
    }

    func testAuthAttemptIsCancelledOnTearDown() async {
        let bridge = WebUIBridge(appState: nil, surface: .auth)
        let attempt = Task<WebUIBridge.AuthResult, Error> {
            try await Task.sleep(for: .seconds(30))
            return WebUIBridge.AuthResult(status: "signedIn")
        }
        bridge.authAttempt = attempt
        bridge.tearDown()
        XCTAssertNil(bridge.authAttempt)
        XCTAssertTrue(attempt.isCancelled)
    }

    func testAuthCancelWorksWithoutAppState() async throws {
        let bridge = WebUIBridge(appState: nil, surface: .auth)
        let attempt = Task<WebUIBridge.AuthResult, Error> {
            try await Task.sleep(for: .seconds(30))
            return WebUIBridge.AuthResult(status: "signedIn")
        }
        bridge.authAttempt = attempt
        let result = try await bridge.handle(method: "auth.cancel", params: [:])
        XCTAssertEqual((result as? WebUIBridge.OK)?.ok, true)
        XCTAssertTrue(attempt.isCancelled)
        XCTAssertNil(bridge.authAttempt)
    }

    func testReleasedBridgeCancelsItsAuthAttempt() {
        var attempt: Task<WebUIBridge.AuthResult, Error>?
        weak var weakBridge: WebUIBridge?
        autoreleasepool {
            let bridge = WebUIBridge(appState: nil, surface: .auth)
            weakBridge = bridge
            let task = Task<WebUIBridge.AuthResult, Error> {
                try await Task.sleep(for: .seconds(30))
                return WebUIBridge.AuthResult(status: "signedIn")
            }
            bridge.authAttempt = task
            bridge.setVisible(true)
            attempt = task
        }
        XCTAssertNil(weakBridge, "nothing else holds the bridge")
        XCTAssertEqual(attempt?.isCancelled, true, "deinit cancels the in-flight sign-in")
    }

    // MARK: Queued requests

    /// What a request was answered with, and how many times.
    @MainActor
    private final class ReplyBox {
        var result: String?
        var error: String?
        var count = 0
    }

    /// Hands `submit` a reply handler that records the reply and fulfils the
    /// returned expectation.
    private func recordReply(
        _ submit: (@escaping @MainActor @Sendable (Any?, String?) -> Void) -> Void
    ) -> (ReplyBox, XCTestExpectation) {
        let box = ReplyBox()
        let replied = expectation(description: "replied")
        submit { result, error in
            box.result = result as? String
            box.error = error
            box.count += 1
            replied.fulfill()
        }
        return (box, replied)
    }

    private var unavailable: String { WeakScriptMessageHandlerProxy.unavailableMessage }

    func testRequestQueuedBeforeTearDownIsAnsweredButNeverRuns() async {
        let bridge = WebUIBridge(appState: nil, surface: .main)
        bridge.setVisible(true)
        let (reply, replied) = recordReply { bridge.enqueueScriptRPC(.homeSnapshot, params: [:], replyHandler: $0) }

        bridge.tearDown()
        await fulfillment(of: [replied], timeout: 5)

        // Had it run, the handler would have answered "App state unavailable".
        XCTAssertEqual(reply.error, unavailable)
        XCTAssertNil(reply.result)
        XCTAssertEqual(reply.count, 1)

        let (late, lateReplied) = recordReply { bridge.enqueueScriptRPC(.appReady, params: [:], replyHandler: $0) }
        await fulfillment(of: [lateReplied], timeout: 5)
        XCTAssertEqual(late.error, unavailable, "after tear-down: refused on receipt")
    }

    func testSignInQueuedBeforeTheWindowClosesNeverStarts() async {
        let bridge = WebUIBridge(appState: nil, surface: .auth)
        bridge.setVisible(true)
        let (password, passwordReplied) = recordReply {
            bridge.enqueueScriptRPC(.authPassword, params: ["email": "ada@resonant.test", "password": "pw"], replyHandler: $0)
        }
        let (oauth, oauthReplied) = recordReply {
            bridge.enqueueScriptRPC(.authOAuth, params: ["provider": "google"], replyHandler: $0)
        }

        // Before the queued requests run: the window closes unauthenticated,
        // and is even reopened straight away.
        NotificationCenter.default.post(name: .authWindowClosedWhileUnauthenticated, object: nil)
        bridge.setVisible(false)
        bridge.setVisible(true)
        XCTAssertEqual(bridge.lifecycle.observationGeneration, 3)

        await fulfillment(of: [passwordReplied, oauthReplied], timeout: 5)
        // Had they run, the handler would have answered "App state unavailable".
        XCTAssertEqual(password.error, unavailable)
        XCTAssertEqual(oauth.error, unavailable)
        XCTAssertEqual(password.count, 1)
        XCTAssertEqual(oauth.count, 1)
        XCTAssertNil(bridge.authAttempt, "no attempt was started")
    }

    func testSignInRequestsAreRefusedWhileHiddenButOtherRequestsStillRun() async {
        let bridge = WebUIBridge(appState: nil, surface: .auth)
        bridge.setVisible(true)
        bridge.setVisible(false)

        let (signIn, signInReplied) = recordReply {
            bridge.enqueueScriptRPC(.authSendCode, params: ["email": "ada@resonant.test"], replyHandler: $0)
        }
        let (state, stateReplied) = recordReply { bridge.enqueueScriptRPC(.authState, params: [:], replyHandler: $0) }
        await fulfillment(of: [signInReplied, stateReplied], timeout: 5)

        XCTAssertEqual(signIn.error, unavailable)
        XCTAssertEqual(state.error, "App state unavailable", "not a sign-in attempt: it ran")
    }

    func testSignInAndWindowCommandsNeedTheCurrentWindow() {
        let gated: Set<RPCMethod> = [
            .authOAuth, .authPassword, .authVerifyEmail, .authResendVerification, .authSendCode, .authVerifyCode,
            .authClose, .authCancel, .companionMode, .windowZoom, .windowDrag,
            .appExportDiagnostics, .meetingsImportAudio, .backupExportLocal, .backupImportLocal, .commandsPickFolder,
        ]
        XCTAssertEqual(gated.count, 16)
        XCTAssertEqual(Set(RPCMethod.allCases.filter(\.requiresCurrentVisibleGeneration)), gated)
    }

    /// Zoom and drag act on whichever window the bridge is attached to now,
    /// so one sent before a close must not move or zoom the reopened window.
    func testWindowChromeFromAClosedWindowNeverReachesTheReopenedOne() async {
        for rpc in [RPCMethod.windowZoom, .windowDrag] {
            let bridge = WebUIBridge(appState: nil, surface: .main)
            bridge.setVisible(true)

            let (reply, replied) = recordReply { bridge.enqueueScriptRPC(rpc, params: [:], replyHandler: $0) }
            bridge.setVisible(false)
            bridge.setVisible(true)
            await fulfillment(of: [replied], timeout: 5)

            // Had it run, the handler would have answered "App state
            // unavailable" (no AppState here) before touching the window.
            XCTAssertEqual(reply.error, unavailable, rpc.rawValue)
            XCTAssertEqual(reply.count, 1, rpc.rawValue)
            bridge.tearDown()
        }
    }

    func testCompanionModeFromAClosedPanelNeverReachesTheReopenedOne() async {
        let bridge = WebUIBridge(appState: nil, surface: .companion)
        var modes: [String] = []
        bridge.onCompanionMode = { modes.append($0) }
        bridge.setVisible(true)
        defer { bridge.tearDown() }

        let (reply, replied) = recordReply {
            bridge.enqueueScriptRPC(.companionMode, params: ["mode": "panel"], replyHandler: $0)
        }
        bridge.setVisible(false)
        bridge.setVisible(true)
        await fulfillment(of: [replied], timeout: 5)

        XCTAssertEqual(reply.error, unavailable)
        XCTAssertEqual(reply.count, 1)
        XCTAssertTrue(modes.isEmpty, "the reopened panel kept its layout")
    }

    func testCancelFromAClosedSignInWindowLeavesTheReopenedAttemptAlone() async {
        let bridge = WebUIBridge(appState: nil, surface: .auth)
        bridge.setVisible(true)
        defer { bridge.tearDown() }

        let (reply, replied) = recordReply { bridge.enqueueScriptRPC(.authCancel, params: [:], replyHandler: $0) }
        bridge.setVisible(false)
        bridge.setVisible(true)
        // The reopened window starts its own attempt before the stale cancel runs.
        let attempt = Task<WebUIBridge.AuthResult, Error> {
            try await Task.sleep(for: .seconds(30))
            return WebUIBridge.AuthResult(status: "signedIn")
        }
        defer { attempt.cancel() }
        bridge.authAttempt = attempt
        await fulfillment(of: [replied], timeout: 5)

        XCTAssertEqual(reply.error, unavailable)
        XCTAssertEqual(reply.count, 1)
        XCTAssertFalse(attempt.isCancelled)
        XCTAssertNotNil(bridge.authAttempt)
    }

    func testCloseFromAClosedSignInWindowNeverRuns() async {
        let bridge = WebUIBridge(appState: nil, surface: .auth)
        bridge.setVisible(true)
        defer { bridge.tearDown() }

        let (reply, replied) = recordReply { bridge.enqueueScriptRPC(.authClose, params: [:], replyHandler: $0) }
        bridge.setVisible(false)
        bridge.setVisible(true)
        await fulfillment(of: [replied], timeout: 5)

        // Had it run, the handler would have answered "App state unavailable"
        // (it needs AppState to dismiss the window).
        XCTAssertEqual(reply.error, unavailable)
        XCTAssertEqual(reply.count, 1)
    }

    // MARK: Params envelope

    func testExtractParamsAcceptsAnObjectOrNoParams() throws {
        XCTAssertTrue(try BridgeParams.extractParams(from: ["method": "app.ready"]).isEmpty)
        XCTAssertTrue(try BridgeParams.extractParams(from: ["params": NSNull()]).isEmpty)
        let params = try BridgeParams.extractParams(from: ["params": ["id": "a1"]])
        XCTAssertEqual(params["id"] as? String, "a1")
    }

    func testExtractParamsRejectsEverythingElse() {
        for bad in ["dock", ["dock"], 1, true, 1.5, Date()] as [Any] {
            XCTAssertEqual(
                bridgeErrorMessage { _ = try BridgeParams.extractParams(from: ["params": bad]) },
                BridgeParams.malformedMessage,
                "\(bad)"
            )
        }
    }

    func testMalformedEnvelopesAndModesNeverReachTheCompanion() async {
        let bridge = WebUIBridge(appState: nil, surface: .companion)
        var modes: [String] = []
        bridge.onCompanionMode = { modes.append($0) }
        bridge.setVisible(true)
        defer { bridge.tearDown() }

        @MainActor
        func send(_ body: [String: Any]) async -> ReplyBox {
            let (reply, replied) = recordReply { bridge.receiveScriptMessage(body: body, replyHandler: $0) }
            await fulfillment(of: [replied], timeout: 5)
            return reply
        }

        for method in ["meetings.record", "companion.mode"] {
            for bad in ["dock", ["dock"], 1, true, Date()] as [Any] {
                let reply = await send(["method": method, "params": bad])
                XCTAssertEqual(reply.error, BridgeParams.malformedMessage, "\(method) \(bad)")
            }
        }
        let badModes: [[String: Any]] = [[:], ["mode": NSNull()], ["mode": 3], ["mode": ["dock"]], ["other": "dock"]]
        for params in badModes {
            let reply = await send(["method": "companion.mode", "params": params])
            XCTAssertEqual(reply.error, BridgeParams.malformedMessage, "\(params)")
        }
        let missingParams = await send(["method": "companion.mode"])
        XCTAssertEqual(missingParams.error, BridgeParams.malformedMessage, "no params means no mode")
        XCTAssertTrue(modes.isEmpty, "the host never saw a malformed mode")

        let valid = await send(["method": "companion.mode", "params": ["mode": "panel"]])
        XCTAssertNil(valid.error)
        XCTAssertEqual(valid.result, "{\"ok\":true}")
        XCTAssertEqual(modes, ["panel"])

        let nullEnvelope = await send(["method": "meetings.today", "params": NSNull()])
        XCTAssertEqual(nullEnvelope.error, "App state unavailable", "a null envelope is no params, and the request runs")
    }

    // MARK: Timers after a hidden spell

    private func makeAppState() -> AppState {
        AppState(audioInputDeviceManager: AudioInputDeviceManager(
            deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
        ))
    }

    func testMicTimerStaysOffWhenDictationStoppedWhileHidden() {
        let appState = makeAppState()
        let bridge = WebUIBridge(appState: appState, surface: .main)
        defer {
            bridge.tearDown()
            appState.isRecording = false
        }

        appState.isRecording = true
        bridge.setVisible(true)
        XCTAssertTrue(bridge.lifecycle.isMicLevelTimerRunning)
        XCTAssertNotNil(bridge.micLevelTimer)

        bridge.setVisible(false)
        XCTAssertNil(bridge.micLevelTimer)
        appState.isRecording = false // nothing observes while hidden

        bridge.setVisible(true)
        XCTAssertFalse(bridge.lifecycle.dictationAudioActive)
        XCTAssertFalse(bridge.lifecycle.isMicLevelTimerRunning)
        XCTAssertNil(bridge.micLevelTimer)
    }

    func testMeetingTimerStaysOffWhenRecordingStoppedWhileHidden() {
        let appState = makeAppState()
        let bridge = WebUIBridge(appState: appState, surface: .companion)
        defer {
            bridge.tearDown()
            appState.meetingCompanionState.phase = .hidden
        }

        bridge.streamsMeetingLevels = true
        appState.meetingCompanionState.phase = .recording
        bridge.setVisible(true)
        XCTAssertTrue(bridge.lifecycle.isMeetingLevelTimerRunning)
        XCTAssertNotNil(bridge.meetingLevelTimer)

        bridge.setVisible(false)
        XCTAssertNil(bridge.meetingLevelTimer)
        appState.meetingCompanionState.phase = .hidden // the meeting ended while hidden

        bridge.setVisible(true)
        XCTAssertFalse(bridge.lifecycle.meetingRecording)
        XCTAssertFalse(bridge.lifecycle.isMeetingLevelTimerRunning)
        XCTAssertNil(bridge.meetingLevelTimer)
    }

    // MARK: Hosts before they are built

    func testHostsAreSafeToCloseAndTearDownBeforeShowing() {
        let main = WebMainWindowController()
        main.close()
        main.tearDown()

        let companion = WebMeetingCompanionController()
        XCTAssertEqual(companion.mode, .dock)
        XCTAssertFalse(companion.isVisible)
        companion.setMode(.panel, animated: false)
        XCTAssertEqual(companion.mode, .panel)
        companion.close()
        companion.tearDown()
        companion.tearDown()
        XCTAssertFalse(companion.isVisible)
    }

    // MARK: WebKit: weak proxy

    @MainActor
    private struct Host {
        let window: NSWindow
        let webView: WKWebView
        let contentController: WKUserContentController

        func close() {
            webView.stopLoading()
            contentController.removeAllScriptMessageHandlers()
            window.contentView = nil
            window.close()
        }
    }

    /// An off-screen window with a web view on about:blank, with `handler`
    /// registered as "resonant".
    private func makeHost(handler: WeakScriptMessageHandlerProxy) async throws -> Host {
        let config = WKWebViewConfiguration()
        config.userContentController.addScriptMessageHandler(handler, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 320, height: 240), styleMask: [.borderless], backing: .buffered, defer: false)
        // Not released on close: we own it (a released-on-close window is
        // over-released under ARC and crashes a later test).
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.orderFrontRegardless()
        webView.loadHTMLString("<!doctype html><html><body>bridge test</body></html>", baseURL: nil)
        let deadline = Date().addingTimeInterval(10)
        while webView.isLoading || webView.url == nil {
            guard Date() < deadline else { throw XCTSkip("about:blank did not load") }
            try await Task.sleep(for: .milliseconds(20))
        }
        return Host(window: window, webView: webView, contentController: config.userContentController)
    }

    /// Posts a request from the page and returns how its promise settled.
    private func post(_ method: String, in webView: WKWebView) async throws -> String? {
        let script = """
        try {
          await window.webkit.messageHandlers.resonant.postMessage({ method: m, params: null });
          return "resolved";
        } catch (e) {
          return String((e && e.message) || e);
        }
        """
        return try await webView.callAsyncJavaScript(script, arguments: ["m": method], contentWorld: .page) as? String
    }

    func testProxyDoesNotRetainTheBridge() {
        weak var weakBridge: WebUIBridge?
        let config = WKWebViewConfiguration()
        var proxy: WeakScriptMessageHandlerProxy?
        autoreleasepool {
            let bridge = WebUIBridge(appState: nil, surface: .main)
            weakBridge = bridge
            let handler = WeakScriptMessageHandlerProxy(target: bridge)
            config.userContentController.addScriptMessageHandler(handler, contentWorld: .page, name: WebMainWindow.scriptMessageHandlerName)
            proxy = handler
        }
        XCTAssertNil(weakBridge, "WebKit holds the proxy, not the bridge")
        XCTAssertEqual(proxy?.hasTarget, false)
        config.userContentController.removeAllScriptMessageHandlers()
    }

    func testRequestsAreAnsweredBeforeAndAfterTheBridgeGoesAway() async throws {
        var bridge: WebUIBridge? = WebUIBridge(appState: nil, surface: .main)
        weak let weakBridge = bridge
        let proxy = WeakScriptMessageHandlerProxy(target: bridge!)
        let host = try await makeHost(handler: proxy)
        defer { host.close() }
        bridge?.webView = host.webView

        // Live bridge: about:blank isn't the app's page, so it is refused.
        let refused = try await post("app.ready", in: host.webView)
        XCTAssertEqual(refused, "Untrusted page")

        // Torn down but still alive: answered, not left hanging.
        bridge?.tearDown()
        let afterTearDown = try await post("app.ready", in: host.webView)
        XCTAssertEqual(afterTearDown, WeakScriptMessageHandlerProxy.unavailableMessage)

        // Released while the web view lives on: the proxy answers.
        bridge = nil
        XCTAssertNil(weakBridge)
        XCTAssertFalse(proxy.hasTarget)
        let afterRelease = try await post("home.snapshot", in: host.webView)
        XCTAssertEqual(afterRelease, WeakScriptMessageHandlerProxy.unavailableMessage)
    }

    func testRemovingTheHandlerUnregistersItFromThePage() async throws {
        let bridge = WebUIBridge(appState: nil, surface: .main)
        let proxy = WeakScriptMessageHandlerProxy(target: bridge)
        let host = try await makeHost(handler: proxy)
        defer { host.close() }

        WebHostTeardown.removeScriptMessageHandler(named: WebMainWindow.scriptMessageHandlerName, from: host.contentController)
        var present: Bool? = true
        let deadline = Date().addingTimeInterval(5)
        while present != false, Date() < deadline {
            present = try await host.webView.callAsyncJavaScript(
                "return Boolean(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.resonant);",
                arguments: [:],
                contentWorld: .page
            ) as? Bool
            if present != false { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertEqual(present, false)
        withExtendedLifetime(bridge) {}
    }
}

/// A small deterministic generator for the fuzz test.
private struct LCG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }
}
