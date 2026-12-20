import AppKit
import Foundation

/// Extracts context from the frontmost app via AX API for post-processing.
/// Per-app specialization: code editors, Slack, browsers.
final class ContextExtractor {

    struct Context: Sendable {
        var appName: String = ""
        var bundleId: String = ""
        var windowTitle: String = ""
        var selectedText: String = ""
        var selectedRange: SelectionRange?
        var browserURL: String = ""
        var codeFiles: [String] = []
        var slackMembers: [String] = []
        var focusedFieldContent: String = ""
        var targetFingerprint: ContextTargetFingerprint? = nil
        var visibleTextSnippets: [String] = []
        var activePaneSnippets: [String] = []

        var primaryCodeFile: String? {
            codeFiles.first(where: { !$0.isEmpty })
        }

        var primarySlackRecipient: String? {
            slackMembers.first(where: { !$0.isEmpty })
        }
    }

    /// Fields the delivery path needs before a paste can land.
    struct HotContext: Sendable {
        var appName: String = ""
        var bundleId: String = ""
        var windowTitle: String = ""
        var browserURL: String = ""
        var selectedText: String = ""
        var selectedRange: SelectionRange?
        var focusedFieldContent: String = ""
        var targetFingerprint: ContextTargetFingerprint? = nil
        var activeRecipient: ActiveRecipientContext? = nil
    }

    /// Fields used only by feed/analytics/ambient/journal — not by delivery.
    struct ColdContext: Sendable {
        var codeFiles: [String] = []
        var slackMembers: [String] = []
        var visibleTextSnippets: [String] = []
        var activePaneSnippets: [String] = []

        init(
            codeFiles: [String] = [],
            slackMembers: [String] = [],
            visibleTextSnippets: [String] = [],
            activePaneSnippets: [String] = []
        ) {
            self.codeFiles = codeFiles
            self.slackMembers = slackMembers
            self.visibleTextSnippets = visibleTextSnippets
            self.activePaneSnippets = activePaneSnippets
        }

        var primaryCodeFile: String? {
            codeFiles.first(where: { !$0.isEmpty })
        }

        var primarySlackRecipient: String? {
            slackMembers.first(where: { !$0.isEmpty })
        }
    }

    private struct ExtractionRequest: Sendable {
        let processIdentifier: pid_t
        let appName: String
        let bundleId: String
        let captureRichContext: Bool
    }

    private struct ColdExtractionRequest: Sendable {
        let processIdentifier: pid_t
        let bundleId: String
        let windowTitle: String
        let browserURL: String
    }

    private struct CorrectionExtractionRequest: Sendable {
        let processIdentifier: pid_t
        let bundleIdentifier: String?
    }

    private struct ActiveRecipientExtractionRequest: Sendable {
        let processIdentifier: pid_t
        let bundleId: String
        let expectedTargetFingerprint: ContextTargetFingerprint
        let resolutionMode: ActiveRecipientResolutionMode
        let knownFirstNames: Set<String>
    }

    // MARK: - Extract

    func extract() async -> Context {
        await extract(from: NSWorkspace.shared.frontmostApplication)
    }

    func extract(
        from app: NSRunningApplication?,
        captureRichContext: Bool = true,
        allowBrowserAutomationFallback: Bool = true
    ) async -> Context {
        let hot = await extractHot(
            from: app,
            allowBrowserAutomationFallback: allowBrowserAutomationFallback
        )
        guard captureRichContext else {
            return Self.composeContext(app: app, hot: hot, cold: ColdContext())
        }
        let cold = await extractCold(
            from: app,
            bundleId: hot.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: hot.browserURL
        )
        return Self.composeContext(app: app, hot: hot, cold: cold)
    }

    /// Hot path: only the fields the delivery pipeline reads before paste lands.
    /// Runs the AX queries needed for delivery on a `userInitiated` detached task,
    /// then optionally falls back to browser automation for window/URL.
    func extractHot(
        from app: NSRunningApplication?,
        allowBrowserAutomationFallback: Bool = true
    ) async -> HotContext {
        guard let app else { return HotContext() }

        let request = ExtractionRequest(
            processIdentifier: app.processIdentifier,
            appName: app.localizedName ?? "",
            bundleId: app.bundleIdentifier ?? "",
            captureRichContext: true
        )

        if Self.isOwnProcess(request.processIdentifier) {
            return await MainActor.run { Self.extractHotContext(from: request) }
        }

        var hot = await Task.detached(priority: .userInitiated) {
            Self.extractHotContext(from: request)
        }.value

        if BrowserCatalog.isBrowser(request.bundleId) {
            let bundleId = request.bundleId
            let windowTitle = hot.windowTitle
            let browserURL = hot.browserURL
            let browserContext = await Task.detached(priority: .utility) {
                BrowserAutomationSupport.fallbackContext(
                    bundleId: bundleId,
                    currentWindowTitle: windowTitle,
                    currentURL: browserURL,
                    allowUserPrompt: allowBrowserAutomationFallback
                )
            }.value
            if let browserContext {
                if hot.windowTitle.isEmpty, let title = browserContext.windowTitle {
                    hot.windowTitle = title
                }
                if hot.browserURL.isEmpty, let url = browserContext.browserURL {
                    hot.browserURL = url
                }
            }
        }

        return hot
    }

    /// Correction-only AX path. It captures the complete focused-field value,
    /// target identity, and sensitivity from one focused element on a detached
    /// task. Unlike the delivery hot context, the field value is not truncated
    /// and no browser automation or ambient persistence is involved.
    func extractCorrectionHotSnapshot(
        from app: NSRunningApplication?
    ) async -> CorrectionHotSnapshot? {
        guard let app, !Self.isOwnProcess(app.processIdentifier) else { return nil }
        let request = CorrectionExtractionRequest(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier
        )
        return await Task.detached(priority: .userInitiated) {
            Self.extractCorrectionHotSnapshot(from: request)
        }.value
    }

    /// Creates a separately cancellable, opportunistic AX traversal. This task
    /// is never joined to `extractHot`, which is awaited by the stop pipeline.
    /// Key-up cancels this exact handle and snapshots only a result that was
    /// already published by the capture session.
    func makeActiveRecipientExtractionTask(
        from app: NSRunningApplication?,
        hot: HotContext,
        knownFirstNames: Set<String> = []
    ) -> Task<ActiveRecipientContext?, Never>? {
        guard let app,
              !Self.isOwnProcess(app.processIdentifier),
              let resolutionMode = ActiveRecipientEligibility.resolutionMode(for: hot),
              let expectedTargetFingerprint = hot.targetFingerprint else {
            return nil
        }
        let request = ActiveRecipientExtractionRequest(
            processIdentifier: app.processIdentifier,
            bundleId: hot.bundleId,
            expectedTargetFingerprint: expectedTargetFingerprint,
            resolutionMode: resolutionMode,
            knownFirstNames: knownFirstNames
        )
        return Task.detached(priority: .utility) {
            Self.extractActiveRecipientContext(from: request)
        }
    }

    /// Cold path: rich metadata used by the feed and analytics. Runs at
    /// `.utility` priority so it doesn't compete with the delivery hot path.
    func extractCold(
        from app: NSRunningApplication?,
        bundleId: String,
        windowTitle: String,
        browserURL: String
    ) async -> ColdContext {
        guard let app, !Self.isOwnProcess(app.processIdentifier), !Task.isCancelled else {
            return ColdContext()
        }
        let request = ColdExtractionRequest(
            processIdentifier: app.processIdentifier,
            bundleId: bundleId,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        let inner = Task.detached(priority: .utility) {
            Self.extractColdContext(from: request)
        }
        return await withTaskCancellationHandler {
            await inner.value
        } onCancel: {
            inner.cancel()
        }
    }

    private static func composeContext(
        app: NSRunningApplication?,
        hot: HotContext,
        cold: ColdContext
    ) -> Context {
        var context = Context()
        context.appName = hot.appName.isEmpty ? (app?.localizedName ?? "") : hot.appName
        context.bundleId = hot.bundleId.isEmpty ? (app?.bundleIdentifier ?? "") : hot.bundleId
        context.windowTitle = hot.windowTitle
        context.browserURL = hot.browserURL
        context.selectedText = hot.selectedText
        context.selectedRange = hot.selectedRange
        context.focusedFieldContent = hot.focusedFieldContent
        context.targetFingerprint = hot.targetFingerprint
        context.codeFiles = cold.codeFiles
        context.slackMembers = cold.slackMembers
        context.visibleTextSnippets = cold.visibleTextSnippets
        context.activePaneSnippets = cold.activePaneSnippets
        return context
    }

    // MARK: - Extraction internals

    /// AX requests aimed at our own process never leave it: AppKit answers
    /// them on the calling thread. From a detached task that runs AppKit off
    /// the main thread, and walking our app's children opens the status menu,
    /// whose rebuild then trips a main-queue assertion (APPLE-IOS-YN, Y9).
    /// Our own windows carry no dictation context worth a tree walk, so the
    /// detached extractors skip them and the hot path reads them on main.
    static func isOwnProcess(_ processIdentifier: pid_t) -> Bool {
        processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    private static func isOwnProcess(_ element: AXUIElement) -> Bool {
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success else { return false }
        return isOwnProcess(processIdentifier)
    }

    private static func extractHotContext(from request: ExtractionRequest) -> HotContext {
        var hot = HotContext()
        hot.appName = request.appName
        hot.bundleId = request.bundleId

        let axApp = AXUIElementCreateApplication(request.processIdentifier)
        let focused = focusedElement(axApp: axApp)

        hot.windowTitle = windowTitle(axApp: axApp)
        let (selText, selRange) = focused.map { selectedTextAndRange(from: $0) } ?? ("", nil)
        hot.selectedText = selText
        hot.selectedRange = selRange
        hot.targetFingerprint = focusedTargetFingerprint(
            focusedElement: focused,
            selectedRange: selRange
        )

        if shouldCaptureBrowserURL(appName: request.appName, bundleId: request.bundleId) {
            hot.browserURL = browserURL(axApp: axApp, focusedElement: focused)
        }

        let targetProfile = TextInputTargetProfile(
            bundleID: request.bundleId,
            windowTitle: hot.windowTitle,
            browserURL: hot.browserURL
        )

        if targetProfile.capturesFocusedFieldValue {
            hot.focusedFieldContent = focusedFieldContent(
                focusedElement: focused,
                bundleId: request.bundleId,
                windowTitle: hot.windowTitle,
                browserURL: hot.browserURL
            )
        }
        return hot
    }

    private static func extractColdContext(from request: ColdExtractionRequest) -> ColdContext {
        var cold = ColdContext()
        let axApp = AXUIElementCreateApplication(request.processIdentifier)

        switch request.bundleId {
        case let id where isCodeEditor(id):
            cold.codeFiles = extractCodeFiles(axApp: axApp)
        case "com.tinyspeck.slackmacgap":
            cold.slackMembers = extractSlackMembers(axApp: axApp)
        default:
            break
        }

        let targetProfile = TextInputTargetProfile(
            bundleID: request.bundleId,
            windowTitle: request.windowTitle,
            browserURL: request.browserURL
        )

        if targetProfile.collectsVisibleTextSnippets {
            let focused = focusedElement(axApp: axApp)
            let surface = SurfaceClassifier.classify(
                appName: nil,
                bundleId: request.bundleId,
                windowTitle: request.windowTitle,
                browserURL: request.browserURL
            )
            let composerFrame: CGRect? = ([.chat, .email].contains(surface.kind))
                ? focused.flatMap { frame(for: $0) }
                : nil
            let rootElement = focusedWindow(axApp: axApp) ?? firstWindow(axApp: axApp) ?? axApp
            let partitioned = visibleTextSnippetsPartitioned(
                rootElement: rootElement,
                bundleId: request.bundleId,
                windowTitle: request.windowTitle,
                browserURL: request.browserURL,
                excludedSubtreeRoot: focused,
                composerFrame: composerFrame
            )
            cold.activePaneSnippets = partitioned.activePane
            cold.visibleTextSnippets = partitioned.background
        }

        return cold
    }

    private static func extractCorrectionHotSnapshot(
        from request: CorrectionExtractionRequest
    ) -> CorrectionHotSnapshot? {
        let axApp = AXUIElementCreateApplication(request.processIdentifier)
        guard let focused = focusedElement(axApp: axApp) else { return nil }

        let selectedRange = selectedRange(from: focused)
        let fingerprint = focusedTargetFingerprint(
            focusedElement: focused,
            selectedRange: selectedRange
        )
        let fullFieldContent = correctionFocusedFieldContent(
            focusedElement: focused,
            bundleIdentifier: request.bundleIdentifier
        )
        return CorrectionHotSnapshot(
            fullFieldContent: fullFieldContent,
            processIdentifier: request.processIdentifier,
            bundleIdentifier: request.bundleIdentifier,
            isSensitiveInput: fingerprint?.isSensitiveInput,
            targetFingerprint: fingerprint,
            elementIdentity: CorrectionElementIdentity.capture(for: focused)
        )
    }

    private static let electronChatBundles: Set<String> = [
        "com.tinyspeck.slackmacgap",
        "com.hnc.discord",
        "ru.keepcoder.telegram",
        "org.whispersystems.signal-desktop",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "net.whatsapp.whatsapp",
    ]

    private static func extractActiveRecipientContext(
        from request: ActiveRecipientExtractionRequest
    ) -> ActiveRecipientContext? {
        guard !Task.isCancelled else { return nil }
        let deadline = DispatchTime.now().uptimeNanoseconds + 450_000_000
        let axApp = AXUIElementCreateApplication(request.processIdentifier)
        var maybeFocused = focusedElement(axApp: axApp)
        if maybeFocused == nil, electronChatBundles.contains(request.bundleId.lowercased()) {
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            maybeFocused = focusedElement(axApp: axApp)
        }
        guard let focused = maybeFocused,
              activeRecipientFingerprint(
                for: focused,
                expected: request.expectedTargetFingerprint
              ) == request.expectedTargetFingerprint,
              let composerFrame = frame(for: focused) else {
            return nil
        }

        let focusedSemantics = [
            copyStringAttribute(focused, kAXRoleAttribute as CFString),
            copyStringAttribute(focused, kAXSubroleAttribute as CFString),
            copyStringAttribute(focused, kAXIdentifierAttribute as CFString),
            copyStringAttribute(focused, kAXTitleAttribute as CFString),
            copyStringAttribute(focused, kAXDescriptionAttribute as CFString),
            copyStringAttribute(focused, kAXPlaceholderValueAttribute as CFString),
            copyStringAttribute(focused, kAXHelpAttribute as CFString),
        ].compactMap { $0 }
        guard ActiveRecipientEligibility.focusedElementLooksLikeConversationComposer(
            attributes: focusedSemantics,
            mode: request.resolutionMode
        ) else {
            return nil
        }

        var current = focused
        var seenFrames = Set<String>()
        var remainingNodes = 640
        for _ in 0..<15 {
            guard !Task.isCancelled,
                  DispatchTime.now().uptimeNanoseconds <= deadline,
                  remainingNodes > 0,
                  let parent = copyElementAttribute(
                      current,
                      kAXParentAttribute as CFString
                  ) else {
                return nil
            }
            current = parent
            guard let scopeFrame = frame(for: parent),
                  plausibleRecipientScope(
                      scopeFrame,
                      composerFrame: composerFrame
                  ) else {
                continue
            }
            let frameValues = [
                scopeFrame.minX,
                scopeFrame.minY,
                scopeFrame.width,
                scopeFrame.height,
            ].compactMap(AXGeometry.roundedInt)
            guard frameValues.count == 4 else { continue }
            let frameKey = frameValues.map(String.init).joined(separator: ":")
            guard seenFrames.insert(frameKey).inserted else { continue }

            let evidence = activeRecipientEvidence(
                in: parent,
                excluding: focused,
                scopeFrame: scopeFrame,
                deadline: deadline,
                remainingNodes: &remainingNodes
            )
            guard let recipient = ActiveRecipientResolver.resolve(
                scopeFrame: scopeFrame,
                composerFrame: composerFrame,
                evidence: evidence,
                mode: request.resolutionMode,
                knownFirstNames: request.knownFirstNames
            ) else {
                continue
            }
            guard !Task.isCancelled,
                  let focusedAfterTraversal = focusedElement(axApp: axApp),
                  CFEqual(focusedAfterTraversal, focused),
                  activeRecipientFingerprint(
                      for: focusedAfterTraversal,
                      expected: request.expectedTargetFingerprint
                  ) == request.expectedTargetFingerprint else {
                return nil
            }
            return recipient
        }
        return nil
    }

    private static func activeRecipientFingerprint(
        for focused: AXUIElement,
        expected: ContextTargetFingerprint
    ) -> ContextTargetFingerprint? {
        let selectedRange = expected.selectedRangeBucket == nil
            ? nil
            : selectedRange(from: focused)
        return focusedTargetFingerprint(
            focusedElement: focused,
            selectedRange: selectedRange
        )
    }

    private static func plausibleRecipientScope(
        _ scopeFrame: CGRect,
        composerFrame: CGRect
    ) -> Bool {
        guard scopeFrame.width >= 220,
              scopeFrame.height >= 180,
              scopeFrame.width <= 2_800,
              scopeFrame.height <= 2_800,
              scopeFrame.width >= composerFrame.width * 0.85,
              scopeFrame.width <= max(composerFrame.width * 3.0, 720),
              scopeFrame.contains(CGPoint(x: composerFrame.midX, y: composerFrame.midY))
        else {
            return false
        }
        return true
    }

    private static func activeRecipientEvidence(
        in root: AXUIElement,
        excluding focused: AXUIElement,
        scopeFrame: CGRect,
        deadline: UInt64,
        remainingNodes: inout Int
    ) -> [ActiveRecipientEvidence] {
        var evidence: [ActiveRecipientEvidence] = []
        var queue: [(
            element: AXUIElement,
            depth: Int,
            inheritedPrimaryKind: ActiveRecipientEvidenceKind?
        )] = [(root, 0, nil)]
        var index = 0

        while index < queue.count, remainingNodes > 0 {
            guard !Task.isCancelled,
                  DispatchTime.now().uptimeNanoseconds <= deadline else {
                break
            }
            let item = queue[index]
            index += 1
            remainingNodes -= 1
            guard item.depth <= 12 else { continue }
            if CFEqual(item.element, focused) {
                continue
            }
            if copyBooleanAttribute(
                item.element,
                "AXHidden" as CFString
            ) == true {
                continue
            }

            let role = copyStringAttribute(
                item.element,
                kAXRoleAttribute as CFString
            ) ?? ""
            let itemFrame = frame(for: item.element) ?? .null
            let clippedFrame = itemFrame.intersection(scopeFrame)
            let batch = ActiveRecipientEvidenceFactory.make(
                role: role,
                title: copyStringAttribute(
                    item.element,
                    kAXTitleAttribute as CFString
                ),
                value: copyStringAttribute(
                    item.element,
                    kAXValueAttribute as CFString
                ),
                description: copyStringAttribute(
                    item.element,
                    kAXDescriptionAttribute as CFString
                ),
                help: copyStringAttribute(
                    item.element,
                    kAXHelpAttribute as CFString
                ),
                frame: clippedFrame,
                inheritedPrimaryKind: item.inheritedPrimaryKind
            )
            if !clippedFrame.isNull, !clippedFrame.isEmpty {
                evidence.append(contentsOf: batch.evidence)
            }

            guard item.depth < 12,
                  !Task.isCancelled,
                  let children = copyElementArrayAttribute(
                      item.element,
                      "AXVisibleChildren" as CFString
                  ) ?? copyElementArrayAttribute(
                      item.element,
                      kAXChildrenAttribute as CFString
                  ) else {
                continue
            }
            queue.append(contentsOf: children.prefix(40).map {
                (
                    element: $0,
                    depth: item.depth + 1,
                    inheritedPrimaryKind: batch.descendantPrimaryKind
                )
            })
        }
        return evidence
    }

    // MARK: - Window title

    static func windowTitle(axApp: AXUIElement) -> String {
        var windows: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windows) == .success,
              let windowList = windows as? [AXUIElement],
              let first = windowList.first else { return "" }

        var title: AnyObject?
        guard AXUIElementCopyAttributeValue(first, kAXTitleAttribute as CFString, &title) == .success else { return "" }
        return title as? String ?? ""
    }

    // MARK: - Selected text

    private static func selectedTextAndRange(axApp: AXUIElement) -> (text: String, range: SelectionRange?) {
        guard let focused = focusedElement(axApp: axApp) else { return ("", nil) }
        return selectedTextAndRange(from: focused)
    }

    private static func selectedTextAndRange(from element: AXUIElement) -> (text: String, range: SelectionRange?) {
        let selRange = selectedRange(from: element)

        var selected: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected) == .success,
           let text = selected as? String,
           SelectionTransformSupport.hasTransformableSelectedText(text) {
            return (text, selRange)
        }

        // Fallback 1: WebKit / Chromium / Electron text marker ranges expose
        // selected text even when kAXSelectedTextAttribute is empty.
        var markerRangeRef: AnyObject?
        if AXUIElementCopyAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, &markerRangeRef) == .success,
           let markerRange = markerRangeRef {
            var markerTextRef: AnyObject?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                "AXStringForTextMarkerRange" as CFString,
                markerRange,
                &markerTextRef
            ) == .success,
               let markerText = markerTextRef as? String,
               SelectionTransformSupport.hasTransformableSelectedText(markerText) {
                return (markerText, selRange)
            }
        }

        // Fallback 2: slice kAXValueAttribute with kAXSelectedTextRangeAttribute.
        if let selRange,
           selRange.location >= 0,
           selRange.length > 0,
           let value = copyStringAttribute(element, kAXValueAttribute as CFString),
           !value.isEmpty {
            let placeholder = copyStringAttribute(element, kAXPlaceholderValueAttribute as CFString)
            if placeholder != value {
                let nsValue = value as NSString
                if selRange.location + selRange.length <= nsValue.length {
                    let sliced = nsValue.substring(with: NSRange(location: selRange.location, length: selRange.length))
                    if SelectionTransformSupport.hasTransformableSelectedText(sliced) {
                        return (sliced, selRange)
                    }
                }
            }
        }

        return ("", nil)
    }

    private static func selectedRange(from element: AXUIElement) -> SelectionRange? {
        var rangeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeRef
        ) == .success,
        let rangeRef,
        CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = rangeRef as! AXValue
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return SelectionRange(location: range.location, length: range.length)
    }

    // MARK: - Code editor files

    private static let codeEditorBundles: Set<String> = [
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed",
        "com.barebones.bbedit",
    ]

    private static func isCodeEditor(_ bundleId: String) -> Bool {
        codeEditorBundles.contains(bundleId)
    }

    private static func extractCodeFiles(axApp: AXUIElement) -> [String] {
        var result: [String] = []
        walkTree(element: axApp, depth: 0, maxDepth: 6) { element in
            var role: AnyObject?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard role as? String == kAXStaticTextRole || role as? String == "AXButton" else { return true }

            var value: AnyObject?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success ||
               AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value) == .success {
                if let text = value as? String, isCodeFileName(text) {
                    result.append(text)
                }
            }
            return true
        }
        return Array(Set(result)).sorted()
    }

    private static let codeExtensions = Set([
        "swift", "ts", "tsx", "js", "jsx", "py", "go", "rs",
        "java", "kt", "cpp", "c", "h", "cs", "vue", "rb"
    ])

    private static func isCodeFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return codeExtensions.contains(ext)
    }

    // MARK: - Slack members

    private static func extractSlackMembers(axApp: AXUIElement) -> [String] {
        var result: [String] = []
        walkTree(element: axApp, depth: 0, maxDepth: 8) { element in
            var role: AnyObject?
            AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
            guard role as? String == kAXStaticTextRole else { return true }

            var value: AnyObject?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
               let text = value as? String,
               looksLikePersonName(text) {
                result.append(text)
            }
            return true
        }
        return Array(Set(result))
    }

    private static func looksLikePersonName(_ text: String) -> Bool {
        let words = text.split(separator: " ")
        guard words.count >= 2, words.count <= 4 else { return false }
        return words.allSatisfy { $0.first?.isUppercase == true }
    }

    // MARK: - Browser URL

    static func shouldCaptureBrowserURL(appName: String?, bundleId: String?) -> Bool {
        EmailContextSupport.isBrowserApp(appName: appName, bundleId: bundleId)
    }

    enum ChromeFocusState: Equatable {
        case focused
        case unfocused
        case unknown
    }

    struct BrowserChromeFieldSample: Equatable {
        let role: String?
        let identifier: String?
        let domIdentifier: String?
        let description: String?
        let title: String?
        let placeholder: String?
        let focusState: ChromeFocusState
        let matchesFocusedElement: Bool
        let value: String?
    }

    static func chromeWalkAction(forRole role: String?) -> TreeWalkAction {
        // Fail closed: skip unidentified subtrees and web page DOM trees so chrome
        // fallback can never read page content or an iframe input as the URL bar.
        guard let role, role != "AXWebArea" else {
            return .skipChildren
        }
        return .continueTraversal
    }

    private static let exactAddressBarIdentifiers: Set<String> = [
        "web_browser_address_and_search_field",
        "urlbar-input",
        "omniboxviewviews",
        "addresseditbox",
    ]

    private static let addressBarIdentifierFragments: [String] = [
        "omnibox",
        "urlbar",
        "address_and_search",
        "addressbar",
        "address-bar",
        "locationbar",
        "location-bar",
    ]

    private static let addressBarLabelFragments: [String] = [
        "address and search",
        "address bar",
        "search or enter website name",
        "enter website name",
        "enter web address",
        "search or enter address",
        "enter address",
        "website address",
        "omnibox",
        "url bar",
        "location bar",
    ]

    static func isBrowserAddressBarSample(_ sample: BrowserChromeFieldSample) -> Bool {
        guard sample.role == kAXTextFieldRole || sample.role == "AXComboBox" else {
            return false
        }
        let ids = [sample.identifier, sample.domIdentifier]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        if ids.contains(where: { id in
            exactAddressBarIdentifiers.contains(id)
                || addressBarIdentifierFragments.contains(where: { id.contains($0) })
        }) {
            return true
        }
        let labels = [sample.description, sample.title, sample.placeholder]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        return labels.contains(where: { label in
            addressBarLabelFragments.contains(where: { label.contains($0) })
        })
    }

    static func chromeAddressBarURL(from sample: BrowserChromeFieldSample) -> String? {
        guard !sample.matchesFocusedElement,
              sample.focusState == .unfocused,
              isBrowserAddressBarSample(sample),
              let rawValue = sample.value else {
            return nil
        }
        return normalizedURLString(from: rawValue)
    }

    /// Prefers the focused page's own URL and only then reads an unfocused address bar in the focused window.
    static func browserURL(axApp: AXUIElement, focusedElement: AXUIElement?) -> String {
        let pageURL = webAreaURL(containing: focusedElement)
        if !pageURL.isEmpty {
            return pageURL
        }
        return browserChromeAddressBarURL(axApp: axApp, focusedElement: focusedElement)
    }

    static func browserURL(axApp: AXUIElement) -> String {
        browserChromeAddressBarURL(axApp: axApp, focusedElement: focusedElement(axApp: axApp))
    }

    private static func browserChromeAddressBarURL(
        axApp: AXUIElement,
        focusedElement: AXUIElement?
    ) -> String {
        guard let focusedWindow = copyElementAttribute(axApp, kAXFocusedWindowAttribute as CFString) else {
            return ""
        }
        if let focusedElement,
           let elementWindow = copyElementAttribute(focusedElement, kAXWindowAttribute as CFString),
           !CFEqual(elementWindow, focusedWindow) {
            return ""
        }
        var result = ""
        walkTree(element: focusedWindow, depth: 0, maxDepth: 8) { element -> TreeWalkAction in
            let role = copyStringAttribute(element, kAXRoleAttribute as CFString)
            let walkAction = chromeWalkAction(forRole: role)
            guard walkAction == .continueTraversal else {
                return walkAction
            }
            guard role == kAXTextFieldRole || role == "AXComboBox" else {
                return .continueTraversal
            }
            let matchesFocused = focusedElement.map { CFEqual(element, $0) } ?? false
            let focusState: ChromeFocusState
            switch copyBooleanAttribute(element, "AXFocused" as CFString) {
            case .some(false):
                focusState = .unfocused
            case .some(true):
                focusState = .focused
            case .none:
                focusState = .unknown
            }
            let sample = BrowserChromeFieldSample(
                role: role,
                identifier: copyStringAttribute(element, kAXIdentifierAttribute as CFString),
                domIdentifier: copyStringAttribute(element, "AXDOMIdentifier" as CFString),
                description: copyStringAttribute(element, kAXDescriptionAttribute as CFString),
                title: copyStringAttribute(element, kAXTitleAttribute as CFString),
                placeholder: copyStringAttribute(element, kAXPlaceholderValueAttribute as CFString),
                focusState: focusState,
                matchesFocusedElement: matchesFocused,
                value: copyStringAttribute(element, kAXValueAttribute as CFString)
            )
            if let normalized = chromeAddressBarURL(from: sample) {
                result = normalized
                return .stop
            }
            return .continueTraversal
        }
        return result
    }

    struct WebAreaAncestorSample: Equatable {
        let role: String?
        let url: String?
    }

    static func resolveOutermostWebAreaURL(
        ancestors: [WebAreaAncestorSample],
        reachedRoot: Bool
    ) -> String {
        guard reachedRoot else { return "" }
        var candidate = ""
        for sample in ancestors {
            guard let role = sample.role else { return "" }
            if role == "AXWebArea" {
                if let url = sample.url,
                   url.hasPrefix("http://") || url.hasPrefix("https://") {
                    candidate = url
                } else {
                    candidate = ""
                }
            }
        }
        return candidate
    }

    /// Reads the page URL from the outermost `AXWebArea` that encloses the focused
    /// element. Chromium browsers (Brave, Chrome, Arc) nest the omnibox deeper
    /// than `browserURL(axApp:)` walks, and the AppleScript fallback is skipped
    /// during dictation, so without this the URL was empty for every Brave
    /// dictation and URL-only surfaces (Workspace Gmail) went undetected.
    /// Walking all the way to the enclosing window/application ensures an inner
    /// cross-origin iframe cannot override a top-level site's host, and discards
    /// any inner candidate if the outer document's URL cannot be verified.
    static func webAreaURL(containing element: AXUIElement?) -> String {
        guard var current = element else { return "" }
        var ancestors: [WebAreaAncestorSample] = []
        var reachedRoot = false
        for _ in 0..<64 {
            let role = copyStringAttribute(current, kAXRoleAttribute as CFString)
            if role == kAXWindowRole || role == kAXApplicationRole {
                reachedRoot = true
                break
            }
            let url = role == "AXWebArea" ? webAreaURLString(current) : nil
            ancestors.append(WebAreaAncestorSample(role: role, url: url))
            guard let parent = copyElementAttribute(current, kAXParentAttribute as CFString) else {
                break
            }
            current = parent
        }
        return resolveOutermostWebAreaURL(ancestors: ancestors, reachedRoot: reachedRoot)
    }

    private static func webAreaURLString(_ element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success,
              let value else {
            return nil
        }
        if let url = value as? URL { return url.absoluteString }
        return value as? String
    }

    private static let nonURLFileExtensions: Set<String> = [
        "swift", "tsx", "jsx", "ts", "js", "py", "kt", "cpp", "hpp", "c", "h",
        "cs", "java", "rb", "json", "yaml", "yml", "toml", "txt", "pdf", "png",
        "jpg", "jpeg", "gif", "webp", "svg", "mp3", "mp4", "wav", "caf", "mov",
        "zip", "tar", "gz", "dmg", "pkg", "docx", "xlsx", "pptx", "md", "css",
        "html", "sql", "log", "csv", "xml",
    ]

    /// Matches full URLs (`https://…`) and bare domains (`threads.net`, `mail.google.com`, `linear.app/…`).
    static func looksLikeURL(_ text: String) -> Bool {
        normalizedURLString(from: text) != nil
    }

    private static func isValidIPv4Host(_ labels: [Substring]) -> Bool {
        guard labels.count == 4 else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty,
                  label.count <= 3,
                  !(label.count > 1 && label.hasPrefix("0")),
                  label.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(label)
            else {
                return false
            }
            return (0...255).contains(value)
        }
    }

    private static func asciiEncodedHost(from rawHost: Substring) -> String? {
        guard !rawHost.isEmpty else { return nil }
        if rawHost.allSatisfy(\.isASCII) {
            return String(rawHost)
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = String(rawHost)
        guard let encoded = components.encodedHost,
              !encoded.isEmpty,
              !encoded.contains("%"),
              encoded.allSatisfy(\.isASCII)
        else {
            return nil
        }
        return encoded
    }

    static func normalizedURLString(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace) else {
            return nil
        }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            let components = URLComponents(string: trimmed, encodingInvalidCharacters: true)
            guard let rawHost = components?.encodedHost,
                  !rawHost.isEmpty,
                  !rawHost.contains("%")
            else {
                return nil
            }
            let canonicalHost = rawHost.hasSuffix(".") ? rawHost.dropLast() : Substring(rawHost)
            guard !canonicalHost.isEmpty,
                  !canonicalHost.hasPrefix("."),
                  !canonicalHost.hasSuffix("."),
                  !canonicalHost.contains("..")
            else {
                return nil
            }
            if trimmed.allSatisfy(\.isASCII) {
                return trimmed
            }
            if let normalized = components?.url?.absoluteString {
                return normalized
            }
            return trimmed
        }

        let hostWithOptionalPort = trimmed.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
        let remainder = trimmed[hostWithOptionalPort.endIndex...]
        let hostPart: Substring
        let portSuffix: Substring
        if let colonIndex = hostWithOptionalPort.firstIndex(of: ":") {
            let portPart = hostWithOptionalPort[hostWithOptionalPort.index(after: colonIndex)...]
            guard !portPart.isEmpty,
                  portPart.count <= 5,
                  portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portPart),
                  (1...65535).contains(port)
            else {
                return nil
            }
            hostPart = hostWithOptionalPort[..<colonIndex]
            portSuffix = hostWithOptionalPort[colonIndex...]
        } else {
            hostPart = hostWithOptionalPort
            portSuffix = ""
        }

        let hasTrailingDot = hostPart.hasSuffix(".")
        let canonicalHostPart = hasTrailingDot ? hostPart.dropLast() : hostPart
        guard !canonicalHostPart.isEmpty,
              !canonicalHostPart.hasPrefix("."),
              !canonicalHostPart.hasSuffix("."),
              !canonicalHostPart.contains("..")
        else {
            return nil
        }

        if canonicalHostPart.lowercased() == "localhost" {
            return "http://localhost\(portSuffix)\(remainder)"
        }

        let rawLabels = canonicalHostPart.split(separator: ".", omittingEmptySubsequences: false)
        if !hasTrailingDot, isValidIPv4Host(rawLabels) {
            return "http://\(trimmed)"
        }

        guard let asciiHost = asciiEncodedHost(from: canonicalHostPart) else { return nil }
        let labels = asciiHost.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty,
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return nil
            }
        }

        guard let tld = labels.last else { return nil }
        let tldLower = tld.lowercased()
        let isAlphaTLD = tldLower.count >= 2 && tldLower.count <= 24 && tldLower.allSatisfy(\.isLetter)
        let isPunycodeTLD = tldLower.hasPrefix("xn--") && tldLower.count >= 6 && tldLower.count <= 63
        guard isAlphaTLD || isPunycodeTLD else {
            return nil
        }

        // Bare two-label names with no path separator (e.g. `README.md`, `ContextExtractor.swift`, `café.swift`)
        // are local filenames unless they have a real URL path.
        if !trimmed.contains("/"),
           labels.count == 2,
           nonURLFileExtensions.contains(tldLower) {
            return nil
        }

        return "https://\(asciiHost)\(portSuffix)\(remainder)"
    }

    // MARK: - Focused field content

    private static let textInputRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, "AXComboBox"
    ]

    private static func focusedFieldContent(
        focusedElement: AXUIElement?,
        bundleId: String,
        windowTitle: String,
        browserURL: String
    ) -> String {
        guard let ax = focusedElement else { return "" }
        var role: AnyObject?
        AXUIElementCopyAttributeValue(ax, kAXRoleAttribute as CFString, &role)
        guard let roleStr = role as? String, textInputRoles.contains(roleStr) else { return "" }

        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(ax, kAXValueAttribute as CFString, &value) == .success,
              let text = value as? String, !text.isEmpty else { return "" }
        let placeholderValue = copyStringAttribute(ax, kAXPlaceholderValueAttribute as CFString)

        let sanitized = AccessibilityPlaceholderFilter.sanitizeFocusedFieldValue(
            text,
            bundleID: bundleId,
            windowTitle: windowTitle,
            browserURL: browserURL,
            placeholderValue: placeholderValue
        )
        guard !sanitized.isEmpty else { return "" }
        return String(sanitized.prefix(2000))
    }

    private static func correctionFocusedFieldContent(
        focusedElement: AXUIElement,
        bundleIdentifier: String?
    ) -> String {
        let role = copyStringAttribute(
            focusedElement,
            kAXRoleAttribute as CFString
        )
        guard let role, textInputRoles.contains(role),
              let value = copyStringAttribute(
                focusedElement,
                kAXValueAttribute as CFString
              ) else {
            return ""
        }
        return AccessibilityPlaceholderFilter.sanitizeFocusedFieldValue(
            value,
            bundleID: bundleIdentifier,
            placeholderValue: copyStringAttribute(
                focusedElement,
                kAXPlaceholderValueAttribute as CFString
            )
        )
    }

    private static func focusedTargetFingerprint(
        focusedElement: AXUIElement?,
        selectedRange: SelectionRange?
    ) -> ContextTargetFingerprint? {
        guard let ax = focusedElement else { return nil }

        let role = copyStringAttribute(ax, kAXRoleAttribute as CFString)
        let subrole = copyStringAttribute(ax, kAXSubroleAttribute as CFString)
        guard role != nil || subrole != nil else { return nil }

        return ContextTargetFingerprint(
            role: role,
            subrole: subrole,
            isSensitiveInput: isSensitiveTextInput(role: role, subrole: subrole),
            identifierToken: stableToken(copyStringAttribute(ax, kAXIdentifierAttribute as CFString)),
            titleToken: stableToken(copyStringAttribute(ax, kAXTitleAttribute as CFString)),
            descriptionToken: stableToken(copyStringAttribute(ax, kAXDescriptionAttribute as CFString)),
            placeholderToken: stableToken(copyStringAttribute(ax, kAXPlaceholderValueAttribute as CFString)),
            helpToken: stableToken(copyStringAttribute(ax, kAXHelpAttribute as CFString)),
            frameBucket: frameBucket(for: ax),
            selectedRangeBucket: selectedRange.map(selectedRangeBucket)
        )
    }

    private static func isSensitiveTextInput(role: String?, subrole: String?) -> Bool {
        [role, subrole]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains("secure") && $0.contains("text") }
    }

    // MARK: - Visible text snippets

    private static let snippetRoles: Set<String> = [
        kAXStaticTextRole, "AXButton", "AXHeading", "AXLink", "AXCell", "AXMenuItem"
    ]

    private static func focusedWindow(axApp: AXUIElement) -> AXUIElement? {
        copyElementAttribute(axApp, kAXFocusedWindowAttribute as CFString)
            ?? copyElementAttribute(axApp, kAXMainWindowAttribute as CFString)
    }

    private static func firstWindow(axApp: AXUIElement) -> AXUIElement? {
        var windows: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windows) == .success,
              let windowList = windows as? [AXUIElement] else {
            return nil
        }
        return windowList.first
    }

    private static func conversationPaneRoot(
        from focused: AXUIElement?,
        composerFrame: CGRect?
    ) -> AXUIElement? {
        guard let focused, let composerFrame else { return nil }
        let maxPaneWidth = max(composerFrame.width * 1.6, 800)
        let center = CGPoint(x: composerFrame.midX, y: composerFrame.midY)
        var current = focused
        var bestPane: AXUIElement?
        for _ in 0..<6 {
            guard !Task.isCancelled,
                  let parent = copyElementAttribute(current, kAXParentAttribute as CFString) else {
                break
            }
            current = parent
            if let f = frame(for: parent),
               f.width >= 220,
               f.height >= 180,
               f.width <= maxPaneWidth,
               f.contains(center) {
                bestPane = parent
            }
        }
        return bestPane
    }

    private static func snippetText(
        for element: AXUIElement,
        bundleId: String,
        windowTitle: String,
        browserURL: String
    ) -> String? {
        var role: AnyObject?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard let roleStr = role as? String, snippetRoles.contains(roleStr) else {
            return nil
        }

        let text: String? = {
            var value: AnyObject?
            if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
               let str = value as? String, !str.isEmpty {
                return str
            }
            var title: AnyObject?
            if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &title) == .success,
               let str = title as? String, !str.isEmpty {
                return str
            }
            return nil
        }()

        guard let text,
              text.count >= 2,
              AccessibilityPlaceholderFilter.shouldKeepVisibleSnippet(
                text,
                bundleID: bundleId,
                windowTitle: windowTitle,
                browserURL: browserURL
              ) else {
            return nil
        }
        return String(text.prefix(500))
    }

    private static func visibleTextSnippetsPartitioned(
        rootElement: AXUIElement,
        bundleId: String,
        windowTitle: String,
        browserURL: String,
        excludedSubtreeRoot: AXUIElement?,
        composerFrame: CGRect?
    ) -> (activePane: [String], background: [String]) {
        let deadline = DispatchTime.now().uptimeNanoseconds + 350_000_000
        var activePane: [String] = []
        var background: [String] = []
        var seenActive = Set<String>()
        var seenBackground = Set<String>()

        let paneRoot = conversationPaneRoot(from: excludedSubtreeRoot, composerFrame: composerFrame)
        if let paneRoot, let composerFrame {
            var queue: [(element: AXUIElement, depth: Int)] = [(paneRoot, 0)]
            var index = 0
            var remainingPaneNodes = 200
            while index < queue.count,
                  remainingPaneNodes > 0,
                  activePane.count < 30,
                  !Task.isCancelled,
                  DispatchTime.now().uptimeNanoseconds <= deadline {
                let item = queue[index]
                index += 1
                remainingPaneNodes -= 1
                if item.depth == 0, isOwnProcess(item.element) { break }
                if let excludedSubtreeRoot, CFEqual(item.element, excludedSubtreeRoot) { continue }

                if let snippet = snippetText(
                    for: item.element,
                    bundleId: bundleId,
                    windowTitle: windowTitle,
                    browserURL: browserURL
                ) {
                    if let elemFrame = frame(for: item.element) {
                        if elemFrame.midX >= composerFrame.minX - 48,
                           elemFrame.midX <= composerFrame.maxX + 48,
                           elemFrame.width <= max(composerFrame.width * 1.4, 720),
                           seenActive.insert(snippet).inserted {
                            activePane.append(snippet)
                        }
                    } else if seenActive.insert(snippet).inserted {
                        activePane.append(snippet)
                    }
                }

                if item.depth < 12,
                   let children = copyElementArrayAttribute(item.element, kAXChildrenAttribute as CFString) {
                    for child in children.prefix(64) {
                        queue.append((child, item.depth + 1))
                    }
                }
            }
        }

        var rootQueue: [(element: AXUIElement, depth: Int)] = [(rootElement, 0)]
        var rootIndex = 0
        var remainingRootNodes = paneRoot == nil ? 450 : 250
        let rootMaxDepth = 10
        while rootIndex < rootQueue.count,
              remainingRootNodes > 0,
              !Task.isCancelled,
              DispatchTime.now().uptimeNanoseconds <= deadline {
            if let _ = composerFrame {
                guard activePane.count < 30 || background.count < 50 else { break }
            } else {
                guard background.count < 50 else { break }
            }
            let item = rootQueue[rootIndex]
            rootIndex += 1
            remainingRootNodes -= 1
            if item.depth == 0, isOwnProcess(item.element) { break }
            if let excludedSubtreeRoot, CFEqual(item.element, excludedSubtreeRoot) { continue }
            if let paneRoot, CFEqual(item.element, paneRoot) { continue }

            if let snippet = snippetText(
                for: item.element,
                bundleId: bundleId,
                windowTitle: windowTitle,
                browserURL: browserURL
            ) {
                if let composerFrame,
                   let elemFrame = frame(for: item.element),
                   elemFrame.midX >= composerFrame.minX - 48,
                   elemFrame.midX <= composerFrame.maxX + 48,
                   elemFrame.width <= max(composerFrame.width * 1.4, 720) {
                    if activePane.count < 30, seenActive.insert(snippet).inserted {
                        activePane.append(snippet)
                    }
                } else if background.count < 50,
                          snippet.count >= 3,
                          seenBackground.insert(snippet).inserted {
                    background.append(snippet)
                }
            }

            if item.depth < rootMaxDepth,
               let children = copyElementArrayAttribute(item.element, kAXChildrenAttribute as CFString) {
                for child in children.prefix(64) {
                    rootQueue.append((child, item.depth + 1))
                }
            }
        }

        return (activePane, background)
    }

    static func focusedElement(axApp: AXUIElement) -> AXUIElement? {
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused,
              CFGetTypeID(element) == AXUIElementGetTypeID() else {
            return nil
        }

        return unsafeBitCast(element, to: AXUIElement.self)
    }

    private static func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func copyBooleanAttribute(
        _ element: AXUIElement,
        _ attribute: CFString
    ) -> Bool? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        if let bool = value as? Bool {
            return bool
        }
        return (value as? NSNumber)?.boolValue
    }

    private static func copyElementAttribute(
        _ element: AXUIElement,
        _ attribute: CFString
    ) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func copyElementArrayAttribute(
        _ element: AXUIElement,
        _ attribute: CFString
    ) -> [AXUIElement]? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? [AXUIElement]
    }

    private static func frame(for element: AXUIElement) -> CGRect? {
        guard let position = AXGeometry.point(element, kAXPositionAttribute as CFString),
              let size = AXGeometry.size(element, kAXSizeAttribute as CFString),
              size.width > 0,
              size.height > 0 else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private static func frameBucket(for element: AXUIElement) -> String? {
        guard let position = AXGeometry.point(element, kAXPositionAttribute as CFString),
              let size = AXGeometry.size(element, kAXSizeAttribute as CFString) else {
            return nil
        }
        return AXGeometry.frameBucket(position: position, size: size)
    }

    private static func selectedRangeBucket(_ range: SelectionRange) -> String {
        let location = max(0, range.location / 80)
        let length = max(0, range.length / 20)
        return "\(location):\(length)"
    }

    private static func stableToken(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
        guard !normalized.isEmpty else { return nil }
        return String(fnv1a64(normalized), radix: 16)
    }

    private static func fnv1a64(_ value: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    // MARK: - AX tree traversal

    enum TreeWalkAction {
        case continueTraversal
        case skipChildren
        case stop
    }

    @discardableResult
    static func walkTree(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        visitor: (AXUIElement) -> Bool
    ) -> Bool {
        walkTree(element: element, depth: depth, maxDepth: maxDepth) { node in
            visitor(node) ? .continueTraversal : .stop
        }
    }

    @discardableResult
    static func walkTree(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        visitor: (AXUIElement) -> TreeWalkAction
    ) -> Bool {
        var remainingNodes = 250
        return walkTree(
            element: element,
            depth: depth,
            maxDepth: maxDepth,
            remainingNodes: &remainingNodes,
            visitor: visitor
        )
    }

    private static func walkTree(
        element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        remainingNodes: inout Int,
        visitor: (AXUIElement) -> TreeWalkAction
    ) -> Bool {
        guard depth <= maxDepth, remainingNodes > 0 else { return remainingNodes > 0 }
        if depth == 0, isOwnProcess(element) { return true }
        remainingNodes -= 1
        switch visitor(element) {
        case .stop:
            return false
        case .skipChildren:
            return true
        case .continueTraversal:
            break
        }
        guard remainingNodes > 0 else { return false }

        var children: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
              let childList = children as? [AXUIElement] else { return true }

        for child in childList.prefix(50) {
            if !walkTree(
                element: child,
                depth: depth + 1,
                maxDepth: maxDepth,
                remainingNodes: &remainingNodes,
                visitor: visitor
            ) {
                return false
            }
        }

        return true
    }
}
