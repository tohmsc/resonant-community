import AppKit
@preconcurrency import ApplicationServices
import Foundation
import os

/// Pure parser extracting active-speaker display names from Accessibility text
/// attributes of video-conferencing windows (Zoom, Microsoft Teams, Google Meet,
/// Slack Huddles).
enum MeetingActiveSpeakerParser {

    enum CallSurfaceState: String, Sendable, Equatable {
        case lobby
        case inCall
        case aloneInCall
        case postCall
        case unknown
    }

    enum Platform: String, Sendable, Equatable {
        case zoom
        case teams
        case googleMeet
        case slack
        case generic
    }

    struct AXTextCandidate: Sendable, Equatable {
        let role: String
        let title: String?
        let value: String?
        let description: String?
        let help: String?
    }

    static func platform(bundleID: String, windowTitle: String?, browserURL: String?) -> Platform? {
        let normalizedBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerURL = browserURL?.lowercased() ?? ""
        let lowerTitle = windowTitle?.lowercased() ?? ""

        if normalizedBundle == "us.zoom.xos" || lowerURL.contains("zoom.us") || lowerTitle.contains("zoom meeting") {
            return .zoom
        }
        if normalizedBundle == "com.microsoft.teams"
            || normalizedBundle == "com.microsoft.teams2"
            || lowerURL.contains("teams.microsoft.com")
            || lowerURL.contains("teams.live.com") {
            return .teams
        }
        if lowerURL.contains("meet.google.com") || lowerTitle.contains("meet - ") || lowerTitle.hasPrefix("google meet") {
            return .googleMeet
        }
        if normalizedBundle == "com.tinyspeck.slackmacgap" || lowerTitle.contains("huddle") {
            return .slack
        }
        if lowerURL.contains("whereby.com") || lowerURL.contains("around.co") || lowerURL.contains("webex.com") {
            return .generic
        }
        return nil
    }

    private static let editableControlRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXDocument",
    ]

    private static let ignoredTextRoles: Set<String> = editableControlRoles.union(["AXWebArea"])

    static func isEditableControlRole(_ role: String) -> Bool {
        editableControlRoles.contains(role)
    }

    static func extractParticipantCount(from candidates: [AXTextCandidate]) -> Int? {
        for candidate in candidates where !ignoredTextRoles.contains(candidate.role) {
            let texts = [candidate.title, candidate.description, candidate.value, candidate.help]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.count <= 48 }

            for text in texts {
                if let count = parseParticipantCount(from: text) {
                    return count
                }
            }
        }
        return nil
    }

    private static func parseParticipantCount(from text: String) -> Int? {
        let lower = text.lowercased()
        let cleaned = lower.map { char -> Character in
            switch char {
            case "(", ")", ":", ",", "-":
                return " "
            default:
                return char
            }
        }
        let tokens = String(cleaned).split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count == 2 || tokens.count == 3 else { return nil }

        let countKeywords: Set<String> = ["participant", "participants", "person", "people"]
        if (tokens[0] == "participants" || tokens[0] == "people"),
           let value = Int(tokens[1]),
           value >= 0, value <= 9999 {
            return value
        }
        if tokens.count == 2,
           countKeywords.contains(tokens[1]),
           let value = Int(tokens[0]),
           value >= 0, value <= 9999 {
            return value
        }
        return nil
    }

    static func classifyCallSurface(
        from candidates: [AXTextCandidate],
        participantCount: Int?
    ) -> CallSurfaceState {
        let activeControlPhrases: [String] = [
            "leave call",
            "end call",
            "leave huddle",
            "turn off microphone",
            "turn on microphone",
            "share screen",
            "screen share",
            "present now",
            "raise hand",
        ]
        let activeControlWords: Set<String> = ["mute", "unmute"]
        let postCallPhrases: [String] = [
            "you left the meeting",
            "you left the call",
            "call ended",
            "meeting ended",
            "huddle ended",
            "return to home screen",
        ]
        let lobbyPhrases: [String] = [
            "ready to join",
            "ask to join",
            "join now",
            "waiting for the host",
            "waiting for host",
            "choose your audio and video",
        ]
        let alonePhrases: [String] = [
            "no one else is here",
            "waiting for others to join",
        ]

        var hasActiveCallControls = false
        var sawPostCallCue = false
        var sawLobbyCue = false
        var sawAloneCue = false

        for candidate in candidates where !ignoredTextRoles.contains(candidate.role) {
            let texts = [candidate.title, candidate.description, candidate.value, candidate.help]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.count <= 96 }

            for text in texts {
                let lower = text.lowercased()
                if activeControlWords.contains(lower) || activeControlPhrases.contains(where: lower.contains) {
                    hasActiveCallControls = true
                }
                if postCallPhrases.contains(where: lower.contains) || lower == "rejoin" {
                    sawPostCallCue = true
                }
                if lobbyPhrases.contains(where: lower.contains) {
                    sawLobbyCue = true
                }
                if alonePhrases.contains(where: lower.contains) {
                    sawAloneCue = true
                }
            }
        }

        if !hasActiveCallControls && sawPostCallCue {
            return .postCall
        }
        if !hasActiveCallControls && sawLobbyCue {
            return .lobby
        }
        if participantCount == 1 || sawAloneCue {
            return .aloneInCall
        }
        if hasActiveCallControls || (participantCount ?? 0) >= 2 {
            return .inCall
        }
        return .unknown
    }

    static func extractSpeakingNames(
        from candidates: [AXTextCandidate],
        platform: Platform,
        excludedLocalNames: Set<String> = []
    ) -> [String] {
        var excluded = Set(
            excludedLocalNames
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        excluded.formUnion(["you", "me", "yourself", "your microphone", "unknown"])

        var seenLower = Set<String>()
        var names: [String] = []

        for candidate in candidates {
            if ignoredTextRoles.contains(candidate.role) {
                continue
            }
            let texts = [candidate.description, candidate.title, candidate.value, candidate.help]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            for text in texts {
                guard let extracted = parseSpeakingName(from: text, platform: platform),
                      !excluded.contains(extracted.lowercased()) else {
                    continue
                }
                let key = extracted.lowercased()
                if seenLower.insert(key).inserted {
                    names.append(extracted)
                }
            }
        }

        return names
    }

    static func isVerifiedCallWindow(
        title: String?,
        bundleID: String,
        platform: Platform,
        browserURL: String?
    ) -> Bool {
        let lowerTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerURL = (browserURL ?? "").lowercased()

        switch platform {
        case .zoom:
            if lowerBundle == "us.zoom.xos" {
                return lowerTitle.contains("zoom meeting") || lowerTitle.contains("zoom webinar")
            }
            return lowerURL.contains("zoom.us")
                && (lowerTitle.contains("zoom meeting") || lowerTitle.contains("zoom webinar"))
        case .teams:
            let rejectedTeamsPrefix = lowerTitle.hasPrefix("chat |")
                || lowerTitle.hasPrefix("calendar |")
                || lowerTitle.hasPrefix("activity |")
            let hasCallCue = lowerTitle.contains("meeting") || lowerTitle.contains("call")
            if lowerBundle == "com.microsoft.teams" || lowerBundle == "com.microsoft.teams2" {
                return hasCallCue && !rejectedTeamsPrefix
            }
            return (lowerURL.contains("teams.microsoft.com") || lowerURL.contains("teams.live.com"))
                && hasCallCue
                && !rejectedTeamsPrefix
        case .googleMeet:
            return lowerTitle.contains("meet - ") || lowerTitle.hasPrefix("google meet")
        case .slack:
            return lowerTitle.contains("huddle")
        case .generic:
            return lowerTitle.contains("whereby")
                || lowerTitle.contains("around")
                || lowerTitle.contains("webex")
        }
    }

    static func parseSpeakingName(from rawText: String, platform: Platform) -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 90 else { return nil }

        let lower = trimmed.lowercased()
        // Reject presentation / device / chrome status labels immediately.
        let rejectedSubstrings = [
            "is presenting", "presenting now", "sharing screen", "screen share",
            "meeting details", "more options", "audio settings", "video settings",
            "leave call", "end call", "turn on", "turn off", "chat with everyone",
            "http://", "https://", "participants (", "people ("
        ]
        if rejectedSubstrings.contains(where: { lower.contains($0) }) {
            return nil
        }

        var extracted: String?

        // Prefix patterns: "Talking: Alice", "Speaking: Alice", "Speaking, Alice"
        let prefixes = ["talking:", "speaking:", "active speaker:", "now speaking:", "speaking,"]
        for prefix in prefixes where lower.hasPrefix(prefix) {
            extracted = String(trimmed.dropFirst(prefix.count))
            break
        }

        // Suffix patterns: "Alice is speaking", "Alice is talking", "Alice (speaking)", "Alice, active speaker"
        if extracted == nil {
            let suffixes = [
                " is speaking now",
                " is currently speaking",
                " is speaking",
                " is talking",
                " (speaking)",
                " (talking)",
                ", speaking",
                ", active speaker",
            ]
            for suffix in suffixes where lower.hasSuffix(suffix) {
                extracted = String(trimmed.dropLast(suffix.count))
                break
            }
        }

        // Platform-specific secondary phrasing in AX labels.
        if extracted == nil {
            switch platform {
            case .zoom:
                if lower.hasPrefix("speaking "), !lower.hasPrefix("speaking to") {
                    extracted = String(trimmed.dropFirst("speaking ".count))
                }
            case .teams, .googleMeet, .slack, .generic:
                break
            }
        }

        guard let candidate = extracted else { return nil }
        return sanitizedPersonName(candidate)
    }

    private static func sanitizedPersonName(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        let trailingQualifiers = [
            " (host)", " (co-host)", " (guest)", " (external)",
            " (unverified)", " (unmuted)", ", unmuted", " - unmuted"
        ]
        var changed = true
        while changed {
            changed = false
            let lower = cleaned.lowercased()
            for suffix in trailingQualifiers where lower.hasSuffix(suffix) {
                cleaned = String(cleaned.dropLast(suffix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
        }

        guard cleaned.count >= 2,
              cleaned.count <= 60,
              cleaned.rangeOfCharacter(from: .letters) != nil else {
            return nil
        }
        return cleaned
    }
}

/// Passive, non-prompting macOS Accessibility active-speaker observer for
/// online calls (Zoom, Microsoft Teams, Google Meet, Slack Huddles).
///
/// Never calls `AXIsProcessTrustedWithOptions` with prompt flags and never
/// assigns speaker labels directly; observations act purely as weak labels for
/// `MeetingSpeakerIdentityFusion` to correlate against acoustic speaker clusters.
final class MeetingActiveSpeakerObserver: @unchecked Sendable {

    struct Observation: Sendable, Equatable {
        let speakerName: String
        let mediaOffsetSeconds: TimeInterval
        let platform: MeetingActiveSpeakerParser.Platform
    }

    struct LifecycleHint: Sendable, Equatable {
        let windowVerified: Bool
        let participantCount: Int?
        let surfaceState: MeetingActiveSpeakerParser.CallSurfaceState
    }

    var onLifecycleHint: (@Sendable (LifecycleHint) -> Void)?

    private static let pollInterval: Duration = .milliseconds(750)
    private static let maxNodesPerPoll = 120
    private static let maxDepthPerPoll = 8
    private static let pollDeadlineNs: UInt64 = 40_000_000 // 40 ms hard cap
    private static let axMessagingTimeoutSeconds: Float = 0.05 // 50 ms XPC timeout per app/window
    private static let maxStoredObservations = 12_000
    private static let duplicateDedupeInterval: TimeInterval = 1.5

    private struct TargetApp: Sendable {
        let pid: pid_t
        let bundleID: String
        let platform: MeetingActiveSpeakerParser.Platform
    }

    private struct State: Sendable {
        var isPaused = false
        var pauseStartedUptime: TimeInterval?
        var completedPauses: [(start: TimeInterval, end: TimeInterval)] = []
        var observations: [Observation] = []
        var lastOffsetByLowerName: [String: TimeInterval] = [:]
    }

    private let startedUptime: TimeInterval
    private let excludedLocalNames: Set<String>
    private let state: OSAllocatedUnfairLock<State>
    private var pollingTask: Task<Void, Never>?

    init(
        startedUptime: TimeInterval,
        excludedLocalNames: [String?] = [],
        initiallyPaused: Bool = false,
        initialPauseStartedUptime: TimeInterval? = nil,
        completedInitialPauseIntervals: [(start: TimeInterval, end: TimeInterval)] = []
    ) {
        self.startedUptime = startedUptime
        self.excludedLocalNames = Set(
            excludedLocalNames
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        self.state = OSAllocatedUnfairLock(initialState: State(
            isPaused: initiallyPaused,
            pauseStartedUptime: initiallyPaused ? initialPauseStartedUptime : nil,
            completedPauses: completedInitialPauseIntervals
        ))
    }

    func start(detectedApp: MeetingApp?, browserURL: String?) {
        stop()
        guard AXIsProcessTrusted() else { return }

        let initialApp = detectedApp
        let excluded = excludedLocalNames
        let startUptime = startedUptime
        let lifecycleHintCallback = onLifecycleHint

        pollingTask = Task.detached(priority: .utility) { [weak self] in
            var cachedTarget: TargetApp?
            var cachedCallWindow: AXUIElement?
            var lastEmittedHint: LifecycleHint?
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, !Task.isCancelled else { break }
                guard AXIsProcessTrusted() else { break }

                let isPaused = self.state.withLock { $0.isPaused }
                if isPaused { continue }

                if cachedTarget == nil {
                    cachedCallWindow = nil
                    cachedTarget = Self.resolveTargetApp(
                        detectedApp: initialApp,
                        browserURL: browserURL
                    )
                }
                guard let resolved = cachedTarget else {
                    if lastEmittedHint?.windowVerified == true {
                        let lostHint = LifecycleHint(
                            windowVerified: false,
                            participantCount: nil,
                            surfaceState: .unknown
                        )
                        lastEmittedHint = lostHint
                        lifecycleHintCallback?(lostHint)
                    }
                    continue
                }

                let pollOutcome = Self.pollActiveSpeakers(
                    target: resolved,
                    browserURL: browserURL,
                    excludedLocalNames: excluded,
                    cachedCallWindow: &cachedCallWindow
                )
                let hint = LifecycleHint(
                    windowVerified: pollOutcome.windowVerified,
                    participantCount: pollOutcome.participantCount,
                    surfaceState: pollOutcome.surfaceState
                )
                if (hint.windowVerified || lastEmittedHint?.windowVerified == true),
                   hint != lastEmittedHint {
                    lastEmittedHint = hint
                    lifecycleHintCallback?(hint)
                }
                guard pollOutcome.windowVerified else {
                    // Window closed or user switched away from the call window/tab;
                    // drop cached target so next tick re-discovers a verified call window.
                    cachedTarget = nil
                    cachedCallWindow = nil
                    continue
                }
                guard !pollOutcome.names.isEmpty else { continue }

                let nowUptime = ProcessInfo.processInfo.systemUptime
                self.state.withLock { s in
                    guard !s.isPaused else { return }
                    let offset = MeetingChannelTimelineTracker.activeElapsed(
                        at: nowUptime,
                        startedUptime: startUptime,
                        completedPauses: s.completedPauses,
                        activePauseStart: nil
                    )
                    Self.recordObservations(
                        names: pollOutcome.names,
                        atOffset: offset,
                        platform: resolved.platform,
                        into: &s
                    )
                }
            }
        }
    }

    /// Appends observations while deduplicating closely spaced repeats for the same
    /// speaker and thinning history evenly if a multi-hour meeting hits the cap.
    static func recordObservations(
        names: [String],
        atOffset offset: TimeInterval,
        platform: MeetingActiveSpeakerParser.Platform,
        into observations: inout [Observation],
        lastOffsetByLowerName: inout [String: TimeInterval]
    ) {
        for name in names {
            let key = name.lowercased()
            if let prev = lastOffsetByLowerName[key],
               abs(offset - prev) < duplicateDedupeInterval {
                continue
            }
            if observations.count >= maxStoredObservations {
                observations = stride(from: 0, to: observations.count, by: 2).map { observations[$0] }
            }
            observations.append(Observation(
                speakerName: name,
                mediaOffsetSeconds: offset,
                platform: platform
            ))
            lastOffsetByLowerName[key] = offset
        }
    }

    private static func recordObservations(
        names: [String],
        atOffset offset: TimeInterval,
        platform: MeetingActiveSpeakerParser.Platform,
        into state: inout State
    ) {
        var obs = state.observations
        var lastOffsets = state.lastOffsetByLowerName
        recordObservations(
            names: names,
            atOffset: offset,
            platform: platform,
            into: &obs,
            lastOffsetByLowerName: &lastOffsets
        )
        state.observations = obs
        state.lastOffsetByLowerName = lastOffsets
    }

    func setPaused(_ paused: Bool, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        state.withLock { s in
            guard s.isPaused != paused else { return }
            s.isPaused = paused
            if paused {
                s.pauseStartedUptime = uptime
            } else {
                if let start = s.pauseStartedUptime {
                    s.completedPauses.append((start: start, end: max(start, uptime)))
                }
                s.pauseStartedUptime = nil
            }
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    func stopAndSnapshot() -> [Observation] {
        stop()
        return state.withLock { $0.observations }
    }

    // MARK: - Accessibility Polling

    private static func resolveTargetApp(
        detectedApp: MeetingApp?,
        browserURL: String?
    ) -> TargetApp? {
        let deadline = DispatchTime.now().uptimeNanoseconds + pollDeadlineNs
        let running = NSWorkspace.shared.runningApplications
        let ownPID = ProcessInfo.processInfo.processIdentifier

        if let detectedApp {
            let targetBundle = detectedApp.bundleID.lowercased()
            if let app = running.first(where: {
                $0.processIdentifier != ownPID
                    && $0.bundleIdentifier?.lowercased() == targetBundle
            }) {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                AXUIElementSetMessagingTimeout(axApp, axMessagingTimeoutSeconds)
                let windowTitles = readWindowTitles(axApp: axApp, deadline: deadline)
                for title in windowTitles {
                    if let platform = MeetingActiveSpeakerParser.platform(
                        bundleID: targetBundle,
                        windowTitle: title,
                        browserURL: browserURL
                    ), MeetingActiveSpeakerParser.isVerifiedCallWindow(
                        title: title,
                        bundleID: targetBundle,
                        platform: platform,
                        browserURL: browserURL
                    ) {
                        return TargetApp(pid: app.processIdentifier, bundleID: targetBundle, platform: platform)
                    }
                }
            }
        }

        // Fallback: find a running known native meeting app with an active verified call window.
        for app in running where app.processIdentifier != ownPID {
            guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds <= deadline else { break }
            guard let bundleID = app.bundleIdentifier?.lowercased(),
                  MeetingContextDetector.nativeMeetingBundleIDs.contains(bundleID) else {
                continue
            }
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, axMessagingTimeoutSeconds)
            let windowTitles = readWindowTitles(axApp: axApp, deadline: deadline)
            for title in windowTitles {
                if let platform = MeetingActiveSpeakerParser.platform(
                    bundleID: bundleID,
                    windowTitle: title,
                    browserURL: browserURL
                ), MeetingActiveSpeakerParser.isVerifiedCallWindow(
                    title: title,
                    bundleID: bundleID,
                    platform: platform,
                    browserURL: browserURL
                ) {
                    return TargetApp(pid: app.processIdentifier, bundleID: bundleID, platform: platform)
                }
            }
        }
        return nil
    }

    private static func readWindowTitles(axApp: AXUIElement, deadline: UInt64) -> [String] {
        guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds <= deadline else { return [] }
        var windowsRef: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else {
            return []
        }
        var titles: [String] = []
        for window in windows.prefix(8) {
            guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds <= deadline else { break }
            AXUIElementSetMessagingTimeout(window, axMessagingTimeoutSeconds)
            if let title = copyStringAttribute(window, kAXTitleAttribute as CFString) {
                titles.append(title)
            }
        }
        return titles
    }

    private static func pollActiveSpeakers(
        target: TargetApp,
        browserURL: String?,
        excludedLocalNames: Set<String>,
        cachedCallWindow: inout AXUIElement?
    ) -> (
        names: [String],
        windowVerified: Bool,
        participantCount: Int?,
        surfaceState: MeetingActiveSpeakerParser.CallSurfaceState
    ) {
        let deadline = DispatchTime.now().uptimeNanoseconds + pollDeadlineNs

        // Fast path: probe the previously verified call window directly without
        // fetching `kAXWindowsAttribute` or iterating every app window on each tick.
        var matchedWindow: AXUIElement?
        if let candidate = cachedCallWindow {
            AXUIElementSetMessagingTimeout(candidate, axMessagingTimeoutSeconds)
            let title = copyStringAttribute(candidate, kAXTitleAttribute as CFString)
            if MeetingActiveSpeakerParser.isVerifiedCallWindow(
                title: title,
                bundleID: target.bundleID,
                platform: target.platform,
                browserURL: browserURL
            ) {
                matchedWindow = candidate
            }
        }

        if matchedWindow == nil {
            cachedCallWindow = nil
            let axApp = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(axApp, axMessagingTimeoutSeconds)

            var windowsRef: AnyObject?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else {
                return ([], false, nil, .unknown)
            }

            // Pin strictly to the verified call window instead of blindly polling windows.first.
            for window in windows.prefix(8) {
                guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds <= deadline else {
                    return ([], true, nil, .unknown)
                }
                AXUIElementSetMessagingTimeout(window, axMessagingTimeoutSeconds)
                let title = copyStringAttribute(window, kAXTitleAttribute as CFString)
                if MeetingActiveSpeakerParser.isVerifiedCallWindow(
                    title: title,
                    bundleID: target.bundleID,
                    platform: target.platform,
                    browserURL: browserURL
                ) {
                    matchedWindow = window
                    cachedCallWindow = window
                    break
                }
            }
        }
        guard let callWindow = matchedWindow else {
            return ([], false, nil, .unknown)
        }

        var queue: [(element: AXUIElement, depth: Int)] = [(callWindow, 0)]
        var index = 0
        var remaining = maxNodesPerPoll
        var candidates: [MeetingActiveSpeakerParser.AXTextCandidate] = []

        while index < queue.count, remaining > 0 {
            guard !Task.isCancelled,
                  DispatchTime.now().uptimeNanoseconds <= deadline else {
                break
            }
            let item = queue[index]
            index += 1
            remaining -= 1

            guard item.depth <= maxDepthPerPoll else { continue }
            AXUIElementSetMessagingTimeout(item.element, axMessagingTimeoutSeconds)
            if copyBoolAttribute(item.element, "AXHidden" as CFString) == true {
                continue
            }

            // Read role BEFORE text attributes so editable fields and documents never
            // have their `AXValue` read or their child subtrees traversed.
            let role = copyStringAttribute(item.element, kAXRoleAttribute as CFString) ?? ""
            if MeetingActiveSpeakerParser.isEditableControlRole(role) {
                continue
            }

            if role != "AXWebArea" {
                let title = copyStringAttribute(item.element, kAXTitleAttribute as CFString)
                let value = copyStringAttribute(item.element, kAXValueAttribute as CFString)
                let description = copyStringAttribute(item.element, kAXDescriptionAttribute as CFString)
                let help = copyStringAttribute(item.element, kAXHelpAttribute as CFString)

                if title != nil || value != nil || description != nil || help != nil {
                    candidates.append(MeetingActiveSpeakerParser.AXTextCandidate(
                        role: role,
                        title: title,
                        value: value,
                        description: description,
                        help: help
                    ))
                }
            }

            guard item.depth < maxDepthPerPoll else { continue }
            if let children = copyElementArrayAttribute(item.element, "AXVisibleChildren" as CFString)
                ?? copyElementArrayAttribute(item.element, kAXChildrenAttribute as CFString) {
                for child in children.prefix(32) {
                    queue.append((child, item.depth + 1))
                }
            }
        }

        let names = MeetingActiveSpeakerParser.extractSpeakingNames(
            from: candidates,
            platform: target.platform,
            excludedLocalNames: excludedLocalNames
        )
        let participantCount = MeetingActiveSpeakerParser.extractParticipantCount(from: candidates)
        let surfaceState = MeetingActiveSpeakerParser.classifyCallSurface(
            from: candidates,
            participantCount: participantCount
        )
        return (names, true, participantCount, surfaceState)
    }

    private static func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private static func copyBoolAttribute(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }

    private static func copyElementArrayAttribute(_ element: AXUIElement, _ attribute: CFString) -> [AXUIElement]? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? [AXUIElement]
    }
}
