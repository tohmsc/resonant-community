import WebKit
import XCTest
@testable import Resonant

/// Loads the shipped `WebUIBundle/index.html` in a real WKWebView (WebKit, as
/// in the app, not Chromium) and answers its bridge calls with the real Swift
/// payloads and org.* handlers. This checks the Swift ⇄ React contract end to
/// end: JSON shapes decode, the UI renders them, and UI actions round-trip
/// through Swift and back via a push.
@MainActor
final class WebUIWebKitContractTests: XCTestCase {

    final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        let folders = MeetingFolderStore(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("folders-\(UUID().uuidString).json"))
        let tags = TagStore(fileURL: nil)
        let ledger = MeetingAutoFileLedger(storageURL: FileManager.default.temporaryDirectory.appendingPathComponent("autofile-\(UUID().uuidString).json"))
        lazy var assigner = FakeFolderAssigner(meetings: Set(items.filter { $0.kind == "meeting" }.map(\.id)))
        var items: [WebUIBridge.Item] = []
        var calls: [String] = []
        weak var webView: WKWebView?

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
        ) {
            guard let body = message.body as? [String: Any], let method = body["method"] as? String else {
                return replyHandler(nil, "bad request")
            }
            let params = body["params"] as? [String: Any] ?? [:]
            calls.append(method)
            do {
                let result: any Encodable
                switch method {
                case "home.snapshot":
                    var current = items
                    for i in current.indices { current[i].folderIds = assigner.folderByMeeting[current[i].id].map { [$0] } ?? [] }
                    var snapshot = WebUIBridge.HomeSnapshot(
                        firstName: "Ada", wordsToday: 42,
                        counts: .init(dictation: 1, meeting: 2, memo: 0),
                        items: current, isRecording: false, recordingStartedAt: nil
                    )
                    WebUIBridge.autoFile(&snapshot, folders: folders.folders, userEmail: "ada@resonant.test", ledger: ledger) { itemID, folderID in
                        (try? assigner.assign(folderID: folderID, toMeeting: itemID)) != nil
                    }
                    WebUIBridge.organize(&snapshot, folders: folders.folders, tags: tags, userEmail: "ada@resonant.test")
                    result = snapshot
                case "meetings.today":
                    result = WebUIBridge.MeetingsToday(calendarAccess: true, events: [], live: nil)
                case "settings.get":
                    result = WebUIBridge.QuickSettings(showInDock: true, launchAtLogin: false, betaUpdates: false, dictationAtBottom: false)
                case "icons.native":
                    result = [String: String]()
                default:
                    if method.hasPrefix("org.") {
                        result = try WebUIBridge.applyOrganization(method: method, params: params, folders: folders, assigner: assigner, tags: tags)
                        // What the app does on organizationChanged.
                        webView?.evaluateJavaScript("window.__resonantPush('feed.changed', null)")
                    } else {
                        result = WebUIBridge.OK(ok: true)
                    }
                }
                replyHandler(try WebUIBridge.json(result), nil)
            } catch {
                replyHandler(nil, error.localizedDescription)
            }
        }
    }

    private func bundledIndexURL() throws -> URL {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resonant/WebUIBundle/index.html")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "run npm run build in WebUI/")
        return url
    }

    private func js<T>(_ webView: WKWebView, _ script: String) async throws -> T? {
        try await webView.evaluateJavaScript(script) as? T
    }

    /// Polls a JS boolean until true or the timeout passes.
    private func waitFor(_ webView: WKWebView, _ condition: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? await js(webView, "Boolean(\(condition))") as Bool?) == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        let errors: String = (try? await js(webView, "JSON.stringify(window.__errors || [])")) ?? "?"
        XCTFail("Timed out waiting for: \(condition). JS errors: \(errors)", file: file, line: line)
    }

    func testShippedBundleRendersSwiftPayloadsAndRoundTripsOrganization() async throws {
        let index = try bundledIndexURL()
        let bridge = Bridge()
        bridge.items = [
            WebUIBridge.Item(id: "m1", kind: "meeting", title: "Pricing call", text: "", date: "2026-11-26T10:00:00Z",
                             appName: "Zoom", bundleId: nil, url: nil, durationSeconds: 1800, wordCount: 3000,
                             people: [MeetingPerson(name: "Gus Globex", email: "gus@globex.com"),
                                      MeetingPerson(name: "Ada", email: "ada@resonant.test")]),
            WebUIBridge.Item(id: "m2", kind: "meeting", title: "Globex follow-up", text: "", date: "2026-11-26T12:00:00Z",
                             appName: "Google Meet", bundleId: nil, url: nil, durationSeconds: 900, wordCount: 1200,
                             people: [MeetingPerson(name: "Hal Globex", email: "hal@globex.com")]),
            WebUIBridge.Item(id: "d1", kind: "dictation", title: "", text: "Send the deck to Gus", date: "2026-11-26T13:00:00Z",
                             appName: "Mail", bundleId: "com.apple.mail", url: nil, durationSeconds: 4, wordCount: 5),
        ]

        let config = WKWebViewConfiguration()
        // Collect JS errors so a broken render fails loudly.
        config.userContentController.addUserScript(WKUserScript(
            source: "window.__errors=[];addEventListener('error',e=>window.__errors.push(String(e.message)));addEventListener('unhandledrejection',e=>window.__errors.push(String(e.reason)));",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "resonant")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760), configuration: config)
        bridge.webView = webView
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1100, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        // Not released on close: we own it (a released-on-close window is
        // over-released under ARC and crashes a later test).
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.stopLoading()
            config.userContentController.removeAllScriptMessageHandlers()
            config.userContentController.removeAllUserScripts()
            window.contentView = nil
            window.close()
        }

        webView.loadFileURL(index, allowingReadAccessTo: index.deletingLastPathComponent())

        // 1. Swift's snapshot decodes and renders.
        try await waitFor(webView, "document.querySelectorAll('.row').length === 3")
        let heading: String? = try await js(webView, "document.querySelector('h1').textContent")
        XCTAssertTrue(heading?.contains("Ada") == true, "greeting uses firstName: \(heading ?? "nil")")
        XCTAssertTrue(heading?.contains("42 words today") == true)

        // Opens a row's ⋯ menu the way a pointer does (Base UI listens for pointer and mouse events).
        func openRowMenu(_ title: String) async throws {
            _ = try await js(webView, """
              (() => { const t = [...document.querySelectorAll('.row')].find(r=>r.textContent.includes('\(title)')).querySelector('[aria-label="Organize"]');
                for (const type of ['pointerdown','mousedown','pointerup','mouseup','click']) t.dispatchEvent(new (type.startsWith('pointer') ? PointerEvent : MouseEvent)(type, { bubbles: true, cancelable: true, button: 0, pointerType: 'mouse' }));
                return true; })()
            """) as Bool?
            try await waitFor(webView, "document.querySelectorAll('.menu .mi').length > 0")
        }

        // 2. People and suggestions computed in Swift show up.
        let side: String = try await js(webView, "document.querySelector('.side').textContent") ?? ""
        XCTAssertTrue(side.contains("Gus Globex") && side.contains("Hal Globex"), side)
        XCTAssertFalse(side.contains("Ada2"), "you are not listed as a person")
        // The hover rail is fixed: no suggestion there; it is the first item in ⋯.
        let railPill: Bool? = try await js(webView, "!!document.querySelector('.row-act.wide')")
        XCTAssertEqual(railPill, false)
        try await openRowMenu("Pricing call")
        let suggestion: String? = try await js(webView, "[...document.querySelectorAll('.menu .mi')].find(m=>m.textContent.includes('Suggested'))?.textContent")
        XCTAssertEqual(suggestion, "New folder “Globex”Suggested")

        // 3. Accepting it goes through Swift's org.createFolder and comes back via the push.
        _ = try await js(webView, "[...document.querySelectorAll('.menu .mi')].find(m=>m.textContent.includes('Suggested')).click(), true") as Bool?
        try await waitFor(webView, "[...document.querySelectorAll('.nav-folder')].some(f=>f.textContent.includes('Globex'))")
        let globex = try XCTUnwrap(bridge.folders.folders.first { $0.name == "Globex" })
        XCTAssertEqual(bridge.assigner.folderByMeeting["m1"], globex.id, "the meeting's folder was set through Swift")
        // The other Globex meeting is filed automatically: its company now has a folder.
        try await waitFor(webView, "[...document.querySelectorAll('.row')].find(r=>r.textContent.includes('Globex follow-up'))?.querySelector('.sub-folder')?.textContent === 'Globex'")
        XCTAssertEqual(bridge.assigner.folderByMeeting["m2"], globex.id, "auto-filed through Swift")
        XCTAssertTrue(bridge.ledger.handled.contains("m2"))

        // 4. Tags set in Swift render on the row and in the sidebar.
        bridge.tags.setTags(["deal"], for: "m2")
        _ = try await js(webView, "window.__resonantPush('feed.changed', null), true") as Bool?
        try await waitFor(webView, "[...document.querySelectorAll('.sub-tags')].some(t=>t.textContent==='#deal')")

        // 5. The calls the UI made, and no JS errors.
        XCTAssertTrue(bridge.calls.contains("home.snapshot"))
        XCTAssertTrue(bridge.calls.contains("meetings.today"))
        XCTAssertTrue(bridge.calls.contains("org.createFolder"))
        let errors: String? = try await js(webView, "JSON.stringify(window.__errors)")
        XCTAssertEqual(errors, "[]")
    }
}
