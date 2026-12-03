import AppKit
import Carbon
import Foundation
import os

final class BoundedSerialExecutor: @unchecked Sendable {
    enum BusyPolicy: Sendable {
        case dropWhenBusy
        case waitWhenBusy
    }

    private let queue: DispatchQueue
    private let condition = NSCondition()
    private let defaultBusyPolicy: BusyPolicy
    private let onIdleBeforePriorityWakeForTesting: (@Sendable () -> Void)?
    private var isInFlight = false
    private var waitingPriorityCount = 0

    init(
        label: String,
        dropsWhenBusy: Bool = true,
        onIdleBeforePriorityWakeForTesting: (@Sendable () -> Void)? = nil
    ) {
        self.queue = DispatchQueue(label: label, qos: .utility, autoreleaseFrequency: .workItem)
        self.defaultBusyPolicy = dropsWhenBusy ? .dropWhenBusy : .waitWhenBusy
        self.onIdleBeforePriorityWakeForTesting = onIdleBeforePriorityWakeForTesting
    }

    func run(
        timeout: TimeInterval,
        busyPolicy: BusyPolicy? = nil,
        operation: @escaping @Sendable () -> String?
    ) -> String? {
        execute(
            timeout: timeout,
            busyPolicy: busyPolicy ?? defaultBusyPolicy,
            waitForCompletionAfterAdmission: false,
            operation: operation
        )
    }

    func runAfterAdmitting(
        admissionTimeout: TimeInterval,
        busyPolicy: BusyPolicy = .waitWhenBusy,
        operation: @escaping @Sendable () -> String?
    ) -> String? {
        execute(
            timeout: admissionTimeout,
            busyPolicy: busyPolicy,
            waitForCompletionAfterAdmission: true,
            operation: operation
        )
    }

    private func execute(
        timeout: TimeInterval,
        busyPolicy: BusyPolicy,
        waitForCompletionAfterAdmission: Bool,
        operation: @escaping @Sendable () -> String?
    ) -> String? {
        let clampedTimeout = max(0, timeout)
        let deadlineDate = Date(timeIntervalSinceNow: clampedTimeout)
        condition.lock()
        switch busyPolicy {
        case .dropWhenBusy:
            guard !isInFlight && waitingPriorityCount == 0 else {
                condition.unlock()
                return nil
            }
        case .waitWhenBusy:
            waitingPriorityCount += 1
            while isInFlight {
                if !condition.wait(until: deadlineDate) {
                    waitingPriorityCount -= 1
                    condition.unlock()
                    return nil
                }
            }
            waitingPriorityCount -= 1
        }
        isInFlight = true
        condition.unlock()

        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        queue.async { [condition] in
            let output = operation()
            resultBox.withLock { $0 = output }
            condition.lock()
            self.isInFlight = false
            let hook = self.onIdleBeforePriorityWakeForTesting
            if hook == nil {
                condition.broadcast()
            }
            condition.unlock()
            if let hook {
                hook()
                condition.lock()
                condition.broadcast()
                condition.unlock()
            }
            semaphore.signal()
        }

        if waitForCompletionAfterAdmission {
            semaphore.wait()
        } else {
            let remaining = max(0, deadlineDate.timeIntervalSinceNow)
            guard semaphore.wait(timeout: .now() + remaining) == .success else {
                return nil
            }
        }
        return resultBox.withLock { $0 }
    }

    var waitingPriorityCountForTesting: Int {
        condition.lock()
        defer { condition.unlock() }
        return waitingPriorityCount
    }

    func waitForIdleForTesting() {
        queue.sync {}
    }
}

enum BrowserAutomationSupport {
    struct TabContext: Equatable {
        let windowTitle: String?
        let browserURL: String?
    }

    struct AllTabSnapshot: Equatable {
        let tabs: [TabContext]
        let readableTabCount: Int
        let hadUnreadableTabs: Bool

        init(tabs: [TabContext], readableTabCount: Int? = nil, hadUnreadableTabs: Bool) {
            self.tabs = tabs
            self.readableTabCount = readableTabCount ?? tabs.count
            self.hadUnreadableTabs = hadUnreadableTabs
        }
    }

    struct MediaTabSession: Equatable, Hashable {
        let browserURL: String
    }

    enum MediaPlaybackState: String, Equatable {
        case playing
        case paused
        case stopped
        case unsupported
        case unknown
    }

    private enum BrowserFamily {
        case chromium
        case safari
    }

    private struct ScriptableBrowser {
        let bundleId: String
        let family: BrowserFamily
    }

    private static let fieldSeparator = "\u{1F}"
    static let unreadableTabSentinel = "__RESONANT_UNREADABLE_TAB__"
    private static let chromiumBundleIDs: Set<String> = [
        "com.aircbrowser.airc",
        "com.brave.browser",
        "com.brave.browser.beta",
        "com.duckduckgo.macos.browser",
        "com.google.chrome",
        "com.google.chrome.canary",
        "com.microsoft.edgemac",
        "com.operasoftware.opera",
        "com.operasoftware.operagx",
        "com.vivaldi.vivaldi",
        "company.thebrowser.browser",
    ]
    private static let safariBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
    ]
    private static let scriptExecutor = BoundedSerialExecutor(
        label: "com.resonance.resonant.browser-automation.script",
        dropsWhenBusy: true
    )
    private static let activeTabScriptTimeoutSeconds = 2
    private static let multiTabScriptTimeoutSeconds = 3
    private static let callerTimeoutSeconds: TimeInterval = 3.5

    static func fallbackContext(
        bundleId: String?,
        currentWindowTitle: String,
        currentURL: String,
        allowUserPrompt: Bool = true
    ) -> TabContext? {
        guard currentWindowTitle.isEmpty || currentURL.isEmpty else { return nil }
        return activeTabContext(bundleId: bundleId, allowUserPrompt: allowUserPrompt)
    }

    static func fallbackContext(
        bundleId: String?,
        currentWindowTitle: String,
        currentURL: String,
        allowUserPrompt: Bool,
        runner: (String) -> String?
    ) -> TabContext? {
        guard currentWindowTitle.isEmpty || currentURL.isEmpty else { return nil }
        return activeTabContext(
            bundleId: bundleId,
            allowUserPrompt: allowUserPrompt,
            runner: runner
        )
    }

    static func activeTabContext(bundleId: String?) -> TabContext? {
        activeTabContext(bundleId: bundleId, allowUserPrompt: true, runner: runInteractiveAppleScript)
    }

    static func activeTabContext(bundleId: String?, allowUserPrompt: Bool) -> TabContext? {
        activeTabContext(
            bundleId: bundleId,
            allowUserPrompt: allowUserPrompt,
            runner: allowUserPrompt ? runInteractiveAppleScript : runBackgroundAppleScript
        )
    }

    static func activeTabContext(
        bundleId: String?,
        allowUserPrompt: Bool = true,
        runner: (String) -> String?
    ) -> TabContext? {
        guard let browser = scriptableBrowser(for: bundleId) else {
            return nil
        }
        guard allowUserPrompt || hasAutomationConsent(for: browser) else {
            return nil
        }

        let source = scriptSource(for: browser)
        guard let output = runner(source),
              let tabContext = parseTabContext(output)
        else {
            return nil
        }

        return TabContext(
            windowTitle: synthesizedWindowTitle(
                from: tabContext.windowTitle,
                bundleId: browser.bundleId
            ),
            browserURL: tabContext.browserURL
        )
    }

    static func allTabContexts(bundleId: String?, allowUserPrompt: Bool = true) -> [TabContext] {
        allTabContexts(
            bundleId: bundleId,
            allowUserPrompt: allowUserPrompt,
            runner: allowUserPrompt ? runInteractiveAppleScript : runBackgroundAppleScript
        )
    }

    static func allTabContexts(
        bundleId: String?,
        allowUserPrompt: Bool = true,
        runner: (String) -> String?
    ) -> [TabContext] {
        allTabSnapshot(bundleId: bundleId, allowUserPrompt: allowUserPrompt, runner: runner).tabs
    }

    static func allTabSnapshot(bundleId: String?, allowUserPrompt: Bool = true) -> AllTabSnapshot {
        allTabSnapshot(
            bundleId: bundleId,
            allowUserPrompt: allowUserPrompt,
            runner: allowUserPrompt ? runInteractiveAppleScript : runBackgroundAppleScript
        )
    }

    static func allTabSnapshot(
        bundleId: String?,
        allowUserPrompt: Bool = true,
        runner: (String) -> String?
    ) -> AllTabSnapshot {
        guard let browser = scriptableBrowser(for: bundleId) else {
            return AllTabSnapshot(tabs: [], hadUnreadableTabs: true)
        }
        guard allowUserPrompt || hasAutomationConsent(for: browser) else {
            return AllTabSnapshot(tabs: [], hadUnreadableTabs: true)
        }

        guard let output = runner(allTabsScriptSource(for: browser)) else {
            return AllTabSnapshot(tabs: [], hadUnreadableTabs: true)
        }

        return parseAllTabSnapshot(output)
    }

    static func mediaPlaybackState(bundleId: String?) -> MediaPlaybackState {
        mediaPlaybackState(bundleId: bundleId, runner: runInteractiveAppleScript)
    }

    static func mediaPlaybackState(
        bundleId: String?,
        runner: (String) -> String?
    ) -> MediaPlaybackState {
        guard let browser = scriptableBrowser(for: bundleId),
              let rawState = runner(mediaStateScript(for: browser))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        else {
            return .unknown
        }

        return MediaPlaybackState(rawValue: rawState) ?? .unknown
    }

    static func pauseMedia(bundleId: String?) -> Bool {
        pauseMedia(bundleId: bundleId, runner: runInteractiveMutationAppleScript)
    }

    static func pauseMedia(
        bundleId: String?,
        runner: (String) -> String?
    ) -> Bool {
        guard let browser = scriptableBrowser(for: bundleId) else { return false }
        return runner(mediaPauseScript(for: browser)) == "ok"
    }

    static func resumeMedia(bundleId: String?) -> Bool {
        resumeMedia(bundleId: bundleId, runner: runInteractiveMutationAppleScript)
    }

    static func resumeMedia(
        bundleId: String?,
        runner: (String) -> String?
    ) -> Bool {
        guard let browser = scriptableBrowser(for: bundleId) else { return false }
        return runner(mediaResumeScript(for: browser)) == "ok"
    }

    static func pauseSupportedMediaTabs(bundleId: String?) -> [MediaTabSession] {
        pauseSupportedMediaTabs(bundleId: bundleId, runner: runInteractiveMutationAppleScript)
    }

    static func pauseSupportedMediaTabs(
        bundleId: String?,
        runner: (String) -> String?
    ) -> [MediaTabSession] {
        guard let browser = scriptableBrowser(for: bundleId),
              let output = runner(mediaPauseAllTabsScript(for: browser))
        else {
            return []
        }

        return output
            .split(whereSeparator: \.isNewline)
            .compactMap { normalizedURL(String($0)) }
            .map(MediaTabSession.init(browserURL:))
    }

    static func resumeMediaTab(bundleId: String?, browserURL: String) -> Bool {
        resumeMediaTab(bundleId: bundleId, browserURL: browserURL, runner: runInteractiveMutationAppleScript)
    }

    static func resumeMediaTab(
        bundleId: String?,
        browserURL: String,
        runner: (String) -> String?
    ) -> Bool {
        guard let browser = scriptableBrowser(for: bundleId),
              let normalizedURL = normalizedURL(browserURL)
        else {
            return false
        }

        return runner(mediaResumeTabScript(for: browser, browserURL: normalizedURL)) == "ok"
    }

    static func allScriptableBrowserBundleIDs() -> [String] {
        Array(chromiumBundleIDs.union(safariBundleIDs)).sorted()
    }

    static func scriptSource(for bundleId: String?) -> String? {
        guard let browser = scriptableBrowser(for: bundleId) else { return nil }
        return scriptSource(for: browser)
    }

    static func parseTabContext(_ output: String) -> TabContext? {
        guard let (rawTitle, rawURL) = splitTabRow(output) else { return nil }

        let title = normalizedField(rawTitle)
        let browserURL = normalizedURL(rawURL)
        guard title != nil || browserURL != nil else { return nil }

        return TabContext(windowTitle: title, browserURL: browserURL)
    }

    static func parseTabContexts(_ output: String) -> [TabContext] {
        parseAllTabSnapshot(output).tabs
    }

    static func parseAllTabSnapshot(_ output: String) -> AllTabSnapshot {
        var tabs: [TabContext] = []
        var readableTabCount = 0
        var hadUnreadableTabs = false
        var pendingTitleLines: [String] = []

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if line == unreadableTabSentinel {
                if !pendingTitleLines.isEmpty {
                    pendingTitleLines.removeAll(keepingCapacity: true)
                }
                hadUnreadableTabs = true
                continue
            }

            guard let (rawTitlePart, rawURLField) = splitTabRow(line) else {
                // A tab title containing an embedded LF splits across lines before the field separator.
                pendingTitleLines.append(line)
                continue
            }

            let rawTitle: String
            if pendingTitleLines.isEmpty {
                rawTitle = rawTitlePart
            } else {
                pendingTitleLines.append(rawTitlePart)
                rawTitle = pendingTitleLines.joined(separator: "\n")
                pendingTitleLines.removeAll(keepingCapacity: true)
            }

            let title = normalizedField(rawTitle)
            if let rawURL = normalizedField(rawURLField),
               isReadableNonWebTabURL(rawURL) {
                // Readable internal/local browser pages (chrome://newtab/, about:blank, file://, etc.)
                // cannot host a web meeting and must not mark the snapshot unreadable.
                readableTabCount += 1
            } else if let webURL = normalizedURL(rawURLField) {
                readableTabCount += 1
                tabs.append(TabContext(windowTitle: title, browserURL: webURL))
            } else {
                hadUnreadableTabs = true
                if let title {
                    tabs.append(TabContext(windowTitle: title, browserURL: nil))
                }
            }
        }

        if !pendingTitleLines.isEmpty {
            hadUnreadableTabs = true
        }

        return AllTabSnapshot(
            tabs: tabs,
            readableTabCount: readableTabCount,
            hadUnreadableTabs: hadUnreadableTabs
        )
    }

    private static func splitTabRow(_ row: String) -> (title: String, url: String)? {
        guard let separatorRange = row.range(of: fieldSeparator, options: .backwards) else {
            return nil
        }
        return (
            String(row[..<separatorRange.lowerBound]),
            String(row[separatorRange.upperBound...])
        )
    }

    private static func isReadableNonWebTabURL(_ rawURL: String) -> Bool {
        guard let scheme = URL(string: rawURL)?.scheme?.lowercased(),
              !scheme.isEmpty,
              !scheme.contains(".")
        else {
            return false
        }
        return scheme != "http" && scheme != "https"
    }

    private static func scriptableBrowser(for bundleId: String?) -> ScriptableBrowser? {
        guard let normalizedBundleId = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalizedBundleId.isEmpty
        else {
            return nil
        }

        if chromiumBundleIDs.contains(normalizedBundleId) {
            return ScriptableBrowser(bundleId: normalizedBundleId, family: .chromium)
        }
        if safariBundleIDs.contains(normalizedBundleId) {
            return ScriptableBrowser(bundleId: normalizedBundleId, family: .safari)
        }

        return nil
    }

    private static func scriptSource(for browser: ScriptableBrowser) -> String {
        let body: String = switch browser.family {
        case .chromium:
            """
            if (count of windows) > 0 then
                try
                    set tabTitle to title of active tab of front window
                end try
                try
                    set tabURL to URL of active tab of front window
                end try
            end if
            """
        case .safari:
            """
            if (count of windows) > 0 then
                try
                    set tabTitle to name of front document
                end try
                try
                    set tabURL to URL of front document
                end try
            end if
            """
        }

        return """
        with timeout of \(activeTabScriptTimeoutSeconds) seconds
            tell application id "\(browser.bundleId)"
                set tabTitle to ""
                set tabURL to ""
        \(body)
                return tabTitle & (ASCII character 31) & tabURL
            end tell
        end timeout
        """
    }

    private static func allTabsScriptSource(for browser: ScriptableBrowser) -> String {
        let titleProperty = browser.family == .safari ? "name" : "title"
        let loopBody = """
                    try
                        repeat with tabRef in tabs of browserWindow
                            if (current date) >= deadlineDate then
                                set end of tabContexts to "\(unreadableTabSentinel)"
                                exit repeat
                            end if
                            set tabTitle to ""
                            set tabURL to ""
                            set tabReadError to false
                            try
                                set rawTitle to \(titleProperty) of tabRef
                                if rawTitle is not missing value then
                                    set tabTitle to rawTitle as text
                                else
                                    set tabReadError to true
                                end if
                            on error
                                set tabReadError to true
                            end try
                            try
                                set rawURL to URL of tabRef
                                if rawURL is not missing value then
                                    set tabURL to rawURL as text
                                else
                                    set tabReadError to true
                                end if
                            on error
                                set tabReadError to true
                            end try
                            if (not tabReadError) and (tabTitle is not "" or tabURL is not "") then
                                set AppleScript's text item delimiters to linefeed
                                set titleParts to text items of tabTitle
                                set AppleScript's text item delimiters to " "
                                set tabTitle to titleParts as text
                                set AppleScript's text item delimiters to ""
                                set end of tabContexts to (tabTitle & fieldSeparator & tabURL)
                            else
                                set end of tabContexts to "\(unreadableTabSentinel)"
                            end if
                        end repeat
                    on error
                        set end of tabContexts to "\(unreadableTabSentinel)"
                    end try
            """

        return """
        -- resonant_all_browser_tabs
        with timeout of \(multiTabScriptTimeoutSeconds) seconds
            tell application id "\(browser.bundleId)"
                set deadlineDate to (current date) + \(multiTabScriptTimeoutSeconds)
                set fieldSeparator to (ASCII character 31)
                set tabContexts to {}
                if (count of windows) > 0 then
                    repeat with browserWindow in windows
                        if (current date) >= deadlineDate then
                            set end of tabContexts to "\(unreadableTabSentinel)"
                            exit repeat
                        end if
        \(loopBody)
                    end repeat
                end if
                if (count of tabContexts) > 0 then
                    set AppleScript's text item delimiters to linefeed
                    set joinedContexts to tabContexts as text
                    set AppleScript's text item delimiters to ""
                    return joinedContexts
                end if
                return ""
            end tell
        end timeout
        """
    }

    private static func mediaStateScript(for browser: ScriptableBrowser) -> String {
        let script = mediaJavaScript(mode: .state)
        return javaScriptExecutionAppleScript(for: browser, javaScript: script)
    }

    private static func mediaPauseScript(for browser: ScriptableBrowser) -> String {
        let script = mediaJavaScript(mode: .pause)
        return javaScriptExecutionAppleScript(for: browser, javaScript: script)
    }

    private static func mediaResumeScript(for browser: ScriptableBrowser) -> String {
        let script = mediaJavaScript(mode: .resume)
        return javaScriptExecutionAppleScript(for: browser, javaScript: script)
    }

    private static func mediaPauseAllTabsScript(for browser: ScriptableBrowser) -> String {
        let stateScript = appleScriptQuoted(mediaJavaScript(mode: .state))
        let pauseScript = appleScriptQuoted(mediaJavaScript(mode: .pause))
        let loopBody: String = switch browser.family {
        case .chromium:
            """
                        set playbackState to execute tabRef javascript "\(stateScript)"
                        if playbackState is "playing" then
                            set pauseResult to execute tabRef javascript "\(pauseScript)"
                            if pauseResult is "ok" then
                                set end of pausedURLs to (URL of tabRef as text)
                            end if
                        end if
            """
        case .safari:
            """
                        set playbackState to do JavaScript "\(stateScript)" in tabRef
                        if playbackState is "playing" then
                            set pauseResult to do JavaScript "\(pauseScript)" in tabRef
                            if pauseResult is "ok" then
                                set end of pausedURLs to (URL of tabRef as text)
                            end if
                        end if
            """
        }

        return """
        -- resonant_media_pause_supported_tabs
        with timeout of \(multiTabScriptTimeoutSeconds) seconds
            tell application id "\(browser.bundleId)"
                set deadlineDate to (current date) + \(multiTabScriptTimeoutSeconds)
                set pausedURLs to {}
                if (count of windows) > 0 then
                    repeat with browserWindow in windows
                        if (current date) >= deadlineDate then exit repeat
                        repeat with tabRef in tabs of browserWindow
                            if (current date) >= deadlineDate then exit repeat
                            try
        \(loopBody)
                            end try
                        end repeat
                    end repeat
                end if
                if (count of pausedURLs) > 0 then
                    set AppleScript's text item delimiters to linefeed
                    set joinedURLs to pausedURLs as text
                    set AppleScript's text item delimiters to ""
                    return joinedURLs
                end if
                return ""
            end tell
        end timeout
        """
    }

    private static func mediaResumeTabScript(for browser: ScriptableBrowser, browserURL: String) -> String {
        let resumeScript = appleScriptQuoted(mediaJavaScript(mode: .resume))
        let loopBody: String = switch browser.family {
        case .chromium:
            """
                        if (URL of tabRef as text) is targetURL then
                            set resumeResult to execute tabRef javascript "\(resumeScript)"
                            if resumeResult is "ok" then return "ok"
                        end if
            """
        case .safari:
            """
                        if (URL of tabRef as text) is targetURL then
                            set resumeResult to do JavaScript "\(resumeScript)" in tabRef
                            if resumeResult is "ok" then return "ok"
                        end if
            """
        }

        return """
        -- resonant_media_resume_matching_url
        with timeout of \(multiTabScriptTimeoutSeconds) seconds
            tell application id "\(browser.bundleId)"
                set deadlineDate to (current date) + \(multiTabScriptTimeoutSeconds)
                set targetURL to "\(appleScriptQuoted(browserURL))"
                if (count of windows) > 0 then
                    repeat with browserWindow in windows
                        if (current date) >= deadlineDate then exit repeat
                        repeat with tabRef in tabs of browserWindow
                            if (current date) >= deadlineDate then exit repeat
                            try
        \(loopBody)
                            end try
                        end repeat
                    end repeat
                end if
                return "noop"
            end tell
        end timeout
        """
    }

    private enum MediaControlMode {
        case state
        case pause
        case resume
    }

    private static func mediaJavaScript(mode: MediaControlMode) -> String {
        let action: String = switch mode {
        case .state:
            """
            if (media.some(element => !element.paused && !element.ended)) return 'playing';
            if (media.some(element => element.paused && !element.ended)) return 'paused';
            return 'stopped';
            """
        case .pause:
            """
            let changed = false;
            for (const element of media) {
              if (!element.paused && !element.ended) {
                element.pause();
                changed = true;
              }
            }
            return changed ? 'ok' : 'noop';
            """
        case .resume:
            """
            let changed = false;
            for (const element of media) {
              if (element.paused && !element.ended) {
                const playResult = element.play();
                if (playResult && typeof playResult.catch === 'function') {
                  playResult.catch(() => {});
                }
                changed = true;
              }
            }
            return changed ? 'ok' : 'noop';
            """
        }

        return """
        (function() {
          const host = (window.location.host || '').toLowerCase();
          const meetingHosts = ['meet.google.com', 'zoom.us', 'teams.microsoft.com', 'teams.live.com', 'webex.com', 'meet.proton.me', 'v.ringcentral.com', 'meetings.ringcentral.com', 'app.ringcentral.com', 'global.gotomeeting.com', 'app.gotomeeting.com', 'meet.goto.com', 'gotomeet.me', 'meet.jit.si', '8x8.vc', 'whereby.com', 'app.chime.aws', 'chime.aws', 'meeting.zoho.com', 'meet.zoho.com', 'meetings.dialpad.com'];
          const isMeetingHost = meetingHosts.some(candidate => host === candidate || host.endsWith('.' + candidate));
          if (isMeetingHost) return 'unsupported';
          const media = Array.from(document.querySelectorAll('audio, video'));
          if (!media.length) return 'stopped';
          \(action)
        })()
        """
    }

    private static func javaScriptExecutionAppleScript(
        for browser: ScriptableBrowser,
        javaScript: String
    ) -> String {
        let escapedScript = appleScriptQuoted(javaScript)
        let body: String = switch browser.family {
        case .chromium:
            """
            if (count of windows) > 0 then
                try
                    return execute active tab of front window javascript "\(escapedScript)"
                end try
            end if
            """
        case .safari:
            """
            if (count of windows) > 0 then
                try
                    return do JavaScript "\(escapedScript)" in current tab of front window
                end try
            end if
            """
        }

        return """
        with timeout of \(activeTabScriptTimeoutSeconds) seconds
            tell application id "\(browser.bundleId)"
        \(body)
                return "unknown"
            end tell
        end timeout
        """
    }

    private static func runInteractiveAppleScript(_ source: String) -> String? {
        runAppleScript(source, busyPolicy: .waitWhenBusy)
    }

    private static func runInteractiveMutationAppleScript(_ source: String) -> String? {
        runAppleScript(source, busyPolicy: .waitWhenBusy, waitForCompletionAfterAdmission: true)
    }

    private static func runBackgroundAppleScript(_ source: String) -> String? {
        runAppleScript(source, busyPolicy: .dropWhenBusy)
    }

    private static func runAppleScript(
        _ source: String,
        busyPolicy: BoundedSerialExecutor.BusyPolicy,
        waitForCompletionAfterAdmission: Bool = false
    ) -> String? {
        let operation: @Sendable () -> String? = {
            var error: NSDictionary?
            guard let script = NSAppleScript(source: source) else { return nil }
            let descriptor = script.executeAndReturnError(&error)
            guard error == nil else { return nil }
            return descriptor.stringValue
        }
        if waitForCompletionAfterAdmission {
            return scriptExecutor.runAfterAdmitting(
                admissionTimeout: callerTimeoutSeconds,
                busyPolicy: busyPolicy,
                operation: operation
            )
        }
        return scriptExecutor.run(
            timeout: callerTimeoutSeconds,
            busyPolicy: busyPolicy,
            operation: operation
        )
    }

    private static func hasAutomationConsent(for browser: ScriptableBrowser) -> Bool {
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleId).isEmpty else {
            return false
        }

        var addressDesc = AEAddressDesc()
        let bundleIDData = Data(browser.bundleId.utf8)
        let createStatus: OSStatus = bundleIDData.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return OSStatus(paramErr) }
            return OSStatus(
                AECreateDesc(
                    DescType(typeApplicationBundleID),
                    baseAddress,
                    bundleIDData.count,
                    &addressDesc
                )
            )
        }
        guard createStatus == noErr else {
            return false
        }
        defer { AEDisposeDesc(&addressDesc) }

        let status = AEDeterminePermissionToAutomateTarget(
            &addressDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            false
        )
        return status == noErr
    }

    private static func normalizedField(_ field: String) -> String? {
        let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "missing value" else { return nil }
        return trimmed
    }

    private static func normalizedURL(_ field: String) -> String? {
        guard let normalizedField = normalizedField(field),
              !isReadableNonWebTabURL(normalizedField),
              ContextExtractor.looksLikeURL(normalizedField)
        else {
            return nil
        }

        if normalizedField.hasPrefix("http://") || normalizedField.hasPrefix("https://") {
            return normalizedField
        }
        return "https://\(normalizedField)"
    }

    private static func synthesizedWindowTitle(from title: String?, bundleId: String) -> String? {
        guard let title else { return nil }
        guard let browserName = BrowserCatalog.displayName(for: bundleId) else { return title }

        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTitle.isEmpty else { return nil }

        let knownSuffixes = [
            " - \(browserName)",
            " \u{2014} \(browserName)",
            " \u{2013} \(browserName)"
        ]
        if knownSuffixes.contains(where: { normalizedTitle.hasSuffix($0) }) {
            return normalizedTitle
        }

        return "\(normalizedTitle) - \(browserName)"
    }

    private static func appleScriptQuoted(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
