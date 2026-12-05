import AppKit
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
        let orgStore = OrganizationStore(fileURL: nil)
        let sidebarOrder = SidebarOrderStore(fileURL: nil)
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
                    WebUIBridge.autoFile(&snapshot, folders: folders.folders, userEmail: "ada@resonant.test", orgStore: orgStore, ledger: ledger) { itemID, folderID in
                        (try? assigner.assign(folderID: folderID, toMeeting: itemID)) != nil
                    }
                    WebUIBridge.organize(&snapshot, folders: folders.folders, tags: tags, userEmail: "ada@resonant.test", orgStore: orgStore, sidebarOrder: sidebarOrder.snapshot)
                    result = snapshot
                case "meetings.today":
                    result = WebUIBridge.MeetingsToday(calendarAccess: true, events: [], live: nil)
                case "settings.get":
                    result = WebUIBridge.QuickSettings(showInDock: true, launchAtLogin: false, betaUpdates: false, dictationAtBottom: false)
                case "icons.native":
                    result = [String: String]()
                default:
                    if method.hasPrefix("org.") {
                        result = try WebUIBridge.applyOrganization(method: method, params: params, folders: folders, assigner: assigner, tags: tags, orgStore: orgStore, sidebarOrder: sidebarOrder, ledger: ledger)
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
        // Base UI's useUnmountAfterClose waits on requestAnimationFrame unless disabled,
        // and WebKit suspends rAF in offscreen (-4000, -4000) NSWindows.
        // Collect JS errors too so a broken render fails loudly.
        config.userContentController.addUserScript(WKUserScript(
            source: "window.BASE_UI_ANIMATIONS_DISABLED=true;window.__errors=[];addEventListener('error',e=>window.__errors.push(String(e.message)));addEventListener('unhandledrejection',e=>window.__errors.push(String(e.reason)));",
            injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "resonant")
        let webView = ResonantWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760), configuration: config)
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
        XCTAssertFalse(heading?.contains("words today") == true, "Home heading is the greeting only")

        // Opens a row's ⋯ menu the way a pointer does (Base UI listens for pointer and mouse events).
        func openRowMenu(_ title: String) async throws {
            _ = try await js(webView, """
              (() => { const t = [...document.querySelectorAll('.row')].find(r=>r.textContent.includes('\(title)')).querySelector('[aria-label="Organize"]');
                for (const type of ['pointerdown','mousedown','pointerup','mouseup','click']) t.dispatchEvent(new (type.startsWith('pointer') ? PointerEvent : MouseEvent)(type, { bubbles: true, cancelable: true, button: 0, pointerType: 'mouse' }));
                return true; })()
            """) as Bool?
            try await waitFor(webView, "document.querySelectorAll('.menu .mi').length > 0")
        }

        // 2. People computed in Swift show up. No "New folder <Company>" suggestion:
        // Companies in the sidebar already groups each company's meetings.
        let side: String = try await js(webView, "document.querySelector('.side').textContent") ?? ""
        XCTAssertTrue(side.contains("Gus Globex") && side.contains("Hal Globex"), side)
        XCTAssertFalse(side.contains("Ada2"), "you are not listed as a person")
        // The hover rail is fixed: nothing wide is ever added to it.
        let railPill: Bool? = try await js(webView, "!!document.querySelector('.row-act.wide')")
        XCTAssertEqual(railPill, false)
        try await openRowMenu("Pricing call")
        let suggested: Bool? = try await js(webView, "[...document.querySelectorAll('.menu .mi')].some(m=>m.textContent.includes('Suggested'))")
        XCTAssertEqual(suggested, false, "no new-folder suggestion in ⋯")

        // 3. Tags and folders › New folder… names a project for this meeting through Swift's org.createFolder,
        // and the result comes back via the push.
        _ = try await js(webView, "document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })), true") as Bool?
        try await waitFor(webView, "document.querySelectorAll('.menu .mi').length === 0")
        _ = try await js(webView, "[...document.querySelectorAll('.row')].find(r=>r.textContent.includes('Pricing call')).querySelector('[aria-label=\"Tags and folders\"]').click(), true") as Bool?
        try await waitFor(webView, "!!document.querySelector('.org-pop .org-pill.ghost')")
        _ = try await js(webView, "document.querySelector('.org-pop .org-pill.ghost').click(), true") as Bool?
        try await waitFor(webView, "!!document.querySelector('.mini-dialog input')")
        _ = try await js(webView, """
          (() => { const input = document.querySelector('.mini-dialog input');
            Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, 'Globex');
            input.dispatchEvent(new Event('input', { bubbles: true }));
            return true; })()
        """) as Bool?
        try await waitFor(webView, "document.querySelector('.mini-dialog input').value === 'Globex'")
        _ = try await js(webView, "document.querySelector('.mini-dialog button[type=submit]').click(), true") as Bool?
        try await waitFor(webView, "[...document.querySelectorAll('.nav-folder')].some(f=>f.textContent.includes('Globex'))")
        let globex = try XCTUnwrap(bridge.folders.folders.first { $0.name == "Globex" })
        XCTAssertEqual(bridge.assigner.folderByMeeting["m1"], globex.id, "the meeting's folder was set through Swift")
        // Strict auto-filing: m2 stays unfiled until a rule exists for Globex.
        XCTAssertNil(bridge.assigner.folderByMeeting["m2"] ?? nil)

        // Adding a company filing rule auto-files m2 on the resulting push.
        _ = try await js(webView, "void window.webkit.messageHandlers.resonant.postMessage({ method: 'org.addRule', params: { folderId: '\(globex.id)', kind: 'company', value: 'co_dom_globex.com' } }), true") as Bool?
        try await waitFor(webView, "[...document.querySelectorAll('.row')].find(r=>r.textContent.includes('Globex follow-up'))?.querySelector('.sub-folder')?.textContent === 'Globex'")
        XCTAssertEqual(bridge.assigner.folderByMeeting["m2"], globex.id, "auto-filed through Swift once a rule exists")
        XCTAssertTrue(bridge.ledger.handled.contains("m2"))

        // 4. Tags set in Swift render on the row and in the sidebar.
        bridge.tags.setTags(["deal"], for: "m2")
        _ = try await js(webView, "window.__resonantPush('feed.changed', null), true") as Bool?
        try await waitFor(webView, "[...document.querySelectorAll('.sub-tags')].some(t=>t.textContent==='#deal')")

        // 5. Opening the Projects + template menu renders without Base UI Menu.GroupLabel errors.
        _ = try await js(webView, """
          (() => { const t = document.querySelector('[aria-label="New project or template"]');
            for (const type of ['pointerdown','mousedown','pointerup','mouseup','click']) t.dispatchEvent(new (type.startsWith('pointer') ? PointerEvent : MouseEvent)(type, { bubbles: true, cancelable: true, button: 0, pointerType: 'mouse' }));
            return true; })()
        """) as Bool?
        try await waitFor(webView, "[...document.querySelectorAll('.menu .mi')].some(m=>m.textContent.includes('Sales Calls'))")

        // 6. The calls the UI made, and no JS errors.
        XCTAssertTrue(bridge.calls.contains("home.snapshot"))
        XCTAssertTrue(bridge.calls.contains("meetings.today"))
        XCTAssertTrue(bridge.calls.contains("org.createFolder"))
        XCTAssertTrue(bridge.calls.contains("org.addRule"))
        let errors: String? = try await js(webView, "JSON.stringify(window.__errors)")
        XCTAssertEqual(errors, "[]")
    }
}

@MainActor
final class ResonantWebViewContextMenuTests: XCTestCase {

    private func makeMenu(items: [(title: String, id: String?, isSeparator: Bool)]) -> NSMenu {
        let menu = NSMenu(title: "Context")
        for spec in items {
            if spec.isSeparator {
                menu.addItem(.separator())
            } else {
                let item = NSMenuItem(title: spec.title, action: nil, keyEquivalent: "")
                if let id = spec.id {
                    item.identifier = NSUserInterfaceItemIdentifier(id)
                }
                menu.addItem(item)
            }
        }
        return menu
    }

    func testFilterContextMenuDropsBrowserChromeAndInspectInReleaseMode() {
        let menu = makeMenu(items: [
            ("Back", "WKMenuItemIdentifierGoBack", false),
            ("Forward", "WKMenuItemIdentifierGoForward", false),
            ("Reload", "WKMenuItemIdentifierReload", false),
            ("", nil, true),
            ("Copy Link", "WKMenuItemIdentifierCopyLink", false),
            ("Download Image", "WKMenuItemIdentifierDownloadImage", false),
            ("Share", "WKMenuItemIdentifierShareMenu", false),
            ("", nil, true),
            ("Cut", nil, false),
            ("Copy", nil, false),
            ("Paste", nil, false),
            ("", nil, true),
            ("Look Up", nil, false),
            ("", nil, true),
            ("Inspect Element", "WKMenuItemIdentifierInspectElement", false),
            ("", nil, true),
        ])

        ResonantWebView.filterContextMenu(menu, allowInspector: false)

        let titles = menu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        XCTAssertEqual(titles, ["Cut", "Copy", "Paste", "---", "Look Up"])
    }

    func testFilterContextMenuKeepsInspectElementWhenAllowed() {
        let menu = makeMenu(items: [
            ("Reload Page", "WKMenuItemIdentifierReload", false),
            ("", nil, true),
            ("Copy", nil, false),
            ("", nil, true),
            ("Inspect Element", "WKMenuItemIdentifierInspectElement", false),
        ])

        ResonantWebView.filterContextMenu(menu, allowInspector: true)

        let titles = menu.items.map { $0.isSeparatorItem ? "---" : $0.title }
        XCTAssertEqual(titles, ["Copy", "---", "Inspect Element"])
    }
}

@MainActor
final class SettingsManagerSidebarPrefsTests: XCTestCase {

    func testSidebarPrefsDefaultsPatchAndFullSettingsRoundTrip() throws {
        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("sidebarCollapsedSections"))
        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("sidebarHiddenShortcuts"))
        XCTAssertTrue(AppDefaults.managedKeys.contains("sidebarCollapsedSections"))
        XCTAssertTrue(AppDefaults.managedKeys.contains("sidebarHiddenShortcuts"))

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
        let prevCollapsed = settings.sidebarCollapsedSections
        let prevHidden = settings.sidebarHiddenShortcuts
        defer {
            settings.sidebarCollapsedSections = prevCollapsed
            settings.sidebarHiddenShortcuts = prevHidden
        }

        WebUIBridge.applySettingsPatch([
            "sidebarCollapsedSections": ["companies", "tags"],
            "sidebarHiddenShortcuts": ["home", "vault", "insights"],
        ], to: settings)

        XCTAssertEqual(settings.sidebarCollapsedSections, ["companies", "tags"])
        XCTAssertEqual(settings.sidebarHiddenShortcuts, ["vault", "insights"], "home cannot be hidden")

        let full = WebUIBridge.makeFullSettings(
            settings: settings,
            mics: [],
            templates: [],
            calendarAuthorized: false,
            isLoggedIn: false,
            selfEmails: ["me@resonant.test", "personal@gmail.com"],
            detectedSelfEmails: ["me@resonant.test"]
        )
        XCTAssertEqual(full.sidebarHiddenShortcuts, ["vault", "insights"])
        XCTAssertEqual(full.selfEmails, ["me@resonant.test", "personal@gmail.com"])
        XCTAssertEqual(full.detectedSelfEmails, ["me@resonant.test"])

        let json = try WebUIBridge.json(full)
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(dict["sidebarHiddenShortcuts"] as? [String], ["vault", "insights"])
        XCTAssertEqual(dict["selfEmails"] as? [String], ["me@resonant.test", "personal@gmail.com"])
    }
}
