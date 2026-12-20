import AppKit
import ApplicationServices
import Foundation
import os

private final class BrowserURLObserverPidContext: @unchecked Sendable {
    let pid: pid_t
    @MainActor weak var owner: BrowserURLChangeObserver?

    @MainActor
    init(pid: pid_t, owner: BrowserURLChangeObserver) {
        self.pid = pid
        self.owner = owner
    }
}

private struct BrowserURLObserverRegistration: @unchecked Sendable {
    let pid: pid_t
    let observer: AXObserver
    let appElement: AXUIElement
    let context: BrowserURLObserverPidContext
    let focusedWindowElement: AXUIElement?
}

private enum BrowserURLObserverRegistrationResult: @unchecked Sendable {
    case success(BrowserURLObserverRegistration)
    case failure(pid: pid_t, bundleIdentifier: String?, status: AXError)
}

/// A focused-window refresh, carried off the main thread and back.
private struct BrowserURLObserverFocusedWindowRefresh: @unchecked Sendable {
    let pid: pid_t
    let observer: AXObserver
    let appElement: AXUIElement
    let context: BrowserURLObserverPidContext
    /// The window whose title changes are observed: the entry's before the
    /// refresh, the focused window after it.
    var observedWindow: AXUIElement?
}

private struct BrowserURLObserverCleanup: @unchecked Sendable {
    let observer: AXObserver
    let appElement: AXUIElement
    let focusedWindow: AXUIElement?
    let context: BrowserURLObserverPidContext
}

/// At most one refresh in flight; requests that arrive meanwhile collapse
/// into a single follow-up, which starts when the running one finishes.
struct CoalescedRefresh {
    private(set) var isRunning = false
    private var isRequestedAgain = false

    /// Returns whether the caller should start a refresh now.
    mutating func request() -> Bool {
        guard !isRunning else {
            isRequestedAgain = true
            return false
        }
        isRunning = true
        return true
    }

    /// Returns whether the caller should start the follow-up now.
    mutating func finish() -> Bool {
        guard isRequestedAgain else {
            isRunning = false
            return false
        }
        isRequestedAgain = false
        return true
    }
}

/// Push-based browser URL-change detection. Subscribes to AXObserver notifications
/// on every running browser process so navigation fires an event instantly instead
/// of waiting for a polling timer or an app activation.
@MainActor
final class BrowserURLChangeObserver {

    var onBrowserEvent: ((NSRunningApplication) -> Void)?

    private let log = Logger.resonant("BrowserURLObserver")

    private struct Entry {
        let pid: pid_t
        let observer: AXObserver
        let appElement: AXUIElement
        let context: BrowserURLObserverPidContext
        var focusedWindowElement: AXUIElement?
        var debounceTask: Task<Void, Never>?
        var focusedWindowRefresh = CoalescedRefresh()
    }

    private var entries: [pid_t: Entry] = [:]
    private var pendingRegistrations: Set<pid_t> = []
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?
    private var registrationGeneration = 0

    private static let debounceNanos: UInt64 = 200_000_000
    /// All AX work for the observers: registration and focused-window
    /// refreshes. Serial, so observer mutations never interleave.
    private static let registrationQueue = DispatchQueue(
        label: "com.resonance.resonant.browser-url-observer.registration",
        qos: .utility
    )

    private nonisolated static let appLevelNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXFocusedUIElementChangedNotification,
        kAXMainWindowChangedNotification,
        kAXTitleChangedNotification,
    ]

    deinit {
        if let launchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(launchObserver)
        }
        if let terminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminateObserver)
        }
        for entry in entries.values {
            entry.debounceTask?.cancel()
            Self.detachAndCleanUp(BrowserURLObserverCleanup(
                observer: entry.observer,
                appElement: entry.appElement,
                focusedWindow: entry.focusedWindowElement,
                context: entry.context
            ))
        }
    }

    func start() {
        guard launchObserver == nil else { return }
        log.info("start()")
        registrationGeneration += 1

        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.enqueueRegisterIfBrowser(app)
            }
        }

        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                self?.unregister(pid: app.processIdentifier)
            }
        }

        for app in NSWorkspace.shared.runningApplications {
            enqueueRegisterIfBrowser(app)
        }
    }

    func stop() {
        registrationGeneration += 1
        if let launchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(launchObserver)
            self.launchObserver = nil
        }
        if let terminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminateObserver)
            self.terminateObserver = nil
        }
        pendingRegistrations.removeAll()
        for pid in Array(entries.keys) {
            unregister(pid: pid)
        }
    }

    private func enqueueRegisterIfBrowser(_ app: NSRunningApplication) {
        guard BrowserCatalog.isBrowser(app.bundleIdentifier) else { return }
        let pid = app.processIdentifier
        guard pid > 0, entries[pid] == nil, !pendingRegistrations.contains(pid) else { return }

        pendingRegistrations.insert(pid)
        let generation = registrationGeneration
        let bundleIdentifier = app.bundleIdentifier
        let context = BrowserURLObserverPidContext(pid: pid, owner: self)
        Self.registrationQueue.async { [weak self] in
            let result = Self.makeRegistration(
                pid: pid,
                bundleIdentifier: bundleIdentifier,
                context: context
            )
            Task { @MainActor [weak self] in
                self?.completeRegistration(result, generation: generation)
            }
        }
    }

    private nonisolated static func makeRegistration(
        pid: pid_t,
        bundleIdentifier: String?,
        context: BrowserURLObserverPidContext
    ) -> BrowserURLObserverRegistrationResult {
        let appElement = AXUIElementCreateApplication(pid)
        var axObserver: AXObserver?
        let createStatus = AXObserverCreate(pid, Self.axCallback, &axObserver)
        guard createStatus == .success, let observer = axObserver else {
            return .failure(pid: pid, bundleIdentifier: bundleIdentifier, status: createStatus)
        }

        let refcon = Unmanaged.passUnretained(context).toOpaque()

        for name in appLevelNotifications {
            _ = AXObserverAddNotification(observer, appElement, name as CFString, refcon)
        }

        var focusedWindowElement: AXUIElement?
        if let window = focusedWindow(of: appElement) {
            _ = AXObserverAddNotification(
                observer,
                window,
                kAXTitleChangedNotification as CFString,
                refcon
            )
            focusedWindowElement = window
        }

        return .success(BrowserURLObserverRegistration(
            pid: pid,
            observer: observer,
            appElement: appElement,
            context: context,
            focusedWindowElement: focusedWindowElement
        ))
    }

    private func completeRegistration(
        _ result: BrowserURLObserverRegistrationResult,
        generation: Int
    ) {
        switch result {
        case .success(let registration):
            guard generation == registrationGeneration,
                  pendingRegistrations.remove(registration.pid) != nil,
                  entries[registration.pid] == nil else {
                Self.registrationQueue.async {
                    Self.removeNotifications(
                        observer: registration.observer,
                        appElement: registration.appElement,
                        focusedWindow: registration.focusedWindowElement,
                        context: registration.context
                    )
                }
                return
            }

            CFRunLoopAddSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(registration.observer),
                .defaultMode
            )

            entries[registration.pid] = Entry(
                pid: registration.pid,
                observer: registration.observer,
                appElement: registration.appElement,
                context: registration.context,
                focusedWindowElement: registration.focusedWindowElement,
                debounceTask: nil
            )
            log.info("registered pid=\(registration.pid)")
        case .failure(let pid, let bundleIdentifier, let status):
            pendingRegistrations.remove(pid)
            guard generation == registrationGeneration else { return }
            log.error("AXObserverCreate failed for pid=\(pid) bundle=\(bundleIdentifier ?? "nil", privacy: .public) status=\(status.rawValue)")
        }
    }

    private func unregister(pid: pid_t) {
        pendingRegistrations.remove(pid)
        guard let entry = entries.removeValue(forKey: pid) else { return }
        entry.debounceTask?.cancel()
        Self.detachAndCleanUp(BrowserURLObserverCleanup(
            observer: entry.observer,
            appElement: entry.appElement,
            focusedWindow: entry.focusedWindowElement,
            context: entry.context
        ))
    }

    struct InstalledTestEntry {
        let source: CFRunLoopSource
        weak var context: AnyObject?
    }

    func installEntryForTesting(pid: pid_t) -> InstalledTestEntry? {
        var axObserver: AXObserver?
        guard AXObserverCreate(pid, Self.axCallback, &axObserver) == .success,
              let observer = axObserver else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        let context = BrowserURLObserverPidContext(pid: pid, owner: self)
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        entries[pid] = Entry(
            pid: pid,
            observer: observer,
            appElement: appElement,
            context: context,
            focusedWindowElement: nil,
            debounceTask: nil
        )
        return InstalledTestEntry(source: source, context: context)
    }

    nonisolated static func drainRegistrationQueueForTesting() {
        registrationQueue.sync {}
    }

    private nonisolated static func detachAndCleanUp(_ cleanup: BrowserURLObserverCleanup) {
        let scheduleNotificationRemoval: @Sendable () -> Void = {
            Self.registrationQueue.async {
                Self.removeNotifications(
                    observer: cleanup.observer,
                    appElement: cleanup.appElement,
                    focusedWindow: cleanup.focusedWindow,
                    context: cleanup.context
                )
            }
        }

        if Thread.isMainThread {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(cleanup.observer),
                .defaultMode
            )
            scheduleNotificationRemoval()
        } else {
            DispatchQueue.main.async {
                CFRunLoopRemoveSource(
                    CFRunLoopGetMain(),
                    AXObserverGetRunLoopSource(cleanup.observer),
                    .defaultMode
                )
                scheduleNotificationRemoval()
            }
        }
    }

    private nonisolated static func removeNotifications(
        observer: AXObserver,
        appElement: AXUIElement,
        focusedWindow: AXUIElement?,
        context: BrowserURLObserverPidContext
    ) {
        for name in appLevelNotifications {
            _ = AXObserverRemoveNotification(observer, appElement, name as CFString)
        }
        if let focusedWindow {
            _ = AXObserverRemoveNotification(
                observer,
                focusedWindow,
                kAXTitleChangedNotification as CFString
            )
        }
        _ = context
    }

    private nonisolated static func focusedWindow(of appElement: AXUIElement) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &value
        ) == .success, let raw = value,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(raw, to: AXUIElement.self)
    }

    fileprivate func handleAXEvent(pid: pid_t, notification: String) {
        log.debug("ax event pid=\(pid) notif=\(notification, privacy: .public)")
        guard var entry = entries[pid] else { return }

        // Reading the focused window is a synchronous AX round trip into the
        // browser, and on the main thread a busy browser stalled the app
        // (APPLE-IOS-BM). Only re-bind the focused window title observer on
        // window focus transitions, not on every UI element or title event.
        if notification == kAXFocusedWindowChangedNotification
            || notification == kAXMainWindowChangedNotification,
           entry.focusedWindowRefresh.request() {
            startFocusedWindowRefresh(for: entry)
        }

        entry.debounceTask?.cancel()
        entry.debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.debounceNanos)
            guard !Task.isCancelled else { return }
            await self?.fireCallback(pid: pid)
        }
        entries[pid] = entry
    }

    private func startFocusedWindowRefresh(for entry: Entry) {
        let refresh = BrowserURLObserverFocusedWindowRefresh(
            pid: entry.pid,
            observer: entry.observer,
            appElement: entry.appElement,
            context: entry.context,
            observedWindow: entry.focusedWindowElement
        )
        Self.registrationQueue.async { [weak self] in
            let refreshed = Self.observeTitleOfFocusedWindow(refresh)
            Task { @MainActor in
                self?.finishFocusedWindowRefresh(refreshed)
            }
        }
    }

    /// Moves the title-change subscription to the app's focused window. Keeps
    /// the current one when the focused window is unchanged or unreadable.
    private nonisolated static func observeTitleOfFocusedWindow(
        _ refresh: BrowserURLObserverFocusedWindowRefresh
    ) -> BrowserURLObserverFocusedWindowRefresh {
        guard let newWindow = focusedWindow(of: refresh.appElement) else { return refresh }
        if let current = refresh.observedWindow, CFEqual(current, newWindow) { return refresh }
        if let old = refresh.observedWindow {
            AXObserverRemoveNotification(
                refresh.observer,
                old,
                kAXTitleChangedNotification as CFString
            )
        }
        let refcon = Unmanaged.passUnretained(refresh.context).toOpaque()
        _ = AXObserverAddNotification(
            refresh.observer,
            newWindow,
            kAXTitleChangedNotification as CFString,
            refcon
        )
        var refreshed = refresh
        refreshed.observedWindow = newWindow
        return refreshed
    }

    private func finishFocusedWindowRefresh(_ refresh: BrowserURLObserverFocusedWindowRefresh) {
        // The browser may have quit, or been registered again, meanwhile.
        guard var entry = entries[refresh.pid], entry.context === refresh.context else { return }
        entry.focusedWindowElement = refresh.observedWindow
        let refreshesAgain = entry.focusedWindowRefresh.finish()
        entries[refresh.pid] = entry
        if refreshesAgain {
            startFocusedWindowRefresh(for: entry)
        }
    }

    private func fireCallback(pid: pid_t) async {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        log.info("fireCallback pid=\(pid)")
        onBrowserEvent?(app)
    }

    nonisolated private static let axCallback: AXObserverCallback = { _, _, notification, refconPointer in
        guard let refconPointer else { return }
        let ctx = Unmanaged<BrowserURLObserverPidContext>.fromOpaque(refconPointer).takeUnretainedValue()
        let pid = ctx.pid
        let notificationName = notification as String
        Task { @MainActor in
            ctx.owner?.handleAXEvent(pid: pid, notification: notificationName)
        }
    }
}
