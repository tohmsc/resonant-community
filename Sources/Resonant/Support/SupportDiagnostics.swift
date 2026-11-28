import AppKit
import AVFoundation
import ApplicationServices
import Darwin
import Foundation
import OSLog
import UniformTypeIdentifiers

/// Non-content facts attached to a support report so it can be matched to the
/// reporter's Sentry issues and PostHog events. Never includes dictated text,
/// device names, or app content.
@MainActor
enum SupportDiagnostics {
    static let disclosure = "Reports include app version, Mac model, selected model, permission status and diagnostic IDs. Never your dictations."

    static let exportDisclosure = "Exports system metadata and recent sanitized app logs to a local text file you can inspect before sharing. Never includes your dictations."

    struct LogEntry: Sendable, Equatable {
        let timestamp: Date
        let category: String
        let level: String
        let message: String
    }

    struct DiagnosticReport: Sendable, Equatable {
        let generatedAt: Date
        let summary: String
        let entries: [LogEntry]
        let logCollectionError: String?
        let windowMinutes: Int
        let redactedForHIPAA: Bool

        nonisolated func formattedText() -> String {
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

            var lines: [String] = [
                "Resonant Diagnostic Report",
                "Generated: \(isoFormatter.string(from: generatedAt))",
                "Log window: last \(windowMinutes) minutes",
                "",
                "=== System & App Summary ===",
                summary,
                "",
                "=== Recent App Logs (subsystem: \(Logger.resonantSubsystem)) ===",
            ]

            if redactedForHIPAA {
                lines.append("(Detailed process logs omitted because HIPAA mode is enabled.)")
            } else if let logCollectionError {
                lines.append("(Unable to collect process logs: \(logCollectionError))")
            } else if entries.isEmpty {
                lines.append("(No log entries recorded in the last \(windowMinutes) minutes.)")
            } else {
                for entry in entries {
                    let timestamp = isoFormatter.string(from: entry.timestamp)
                    lines.append("[\(timestamp)] [\(entry.level)] [\(entry.category)] \(entry.message)")
                }
            }

            lines.append("")
            return lines.joined(separator: "\n")
        }
    }

    enum ExportOutcome: Equatable {
        case saved(URL)
        case cancelled
        case failed(String)
    }

    static func summary() -> String {
        let settings = SettingsManager.shared
        let memoryGB = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
        let updateChannel = settings.betaTesterEnabled ? "beta" : "stable"
        let dockMode = settings.showInDock ? "dock+menubar" : "menubar-only"
        return """
        App: \(AppRuntime.appVersion) (\(AppRuntime.buildNumber)), channel \(updateChannel), mode \(dockMode)
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Mac: \(hardwareModel() ?? "unknown"), \(memoryGB) GB
        Model: \(settings.selectedModelId)
        Microphone: \(microphoneSelectionLabel(settings.microphoneSelection))
        Permissions: mic \(mark(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)), accessibility \(mark(AXIsProcessTrusted())), input monitoring \(mark(CGPreflightListenEventAccess()))
        Sentry user: \(SentryManager.shared.diagnosticsUserID ?? "off")
        PostHog id: \(AnalyticsManager.shared.distinctId ?? "off")
        """
    }

    nonisolated static func defaultExportFilename(at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "Resonant-Diagnostics-\(formatter.string(from: date)).txt"
    }

    /// Collects sanitized recent `OSLogStore` entries for the current Resonant
    /// process off the main thread.
    static func collectReport(
        windowMinutes: Int = 30,
        maxEntries: Int = 1_500,
        now: Date = Date()
    ) async -> DiagnosticReport {
        let summaryText = summary()
        let hipaaMode = SettingsManager.shared.hipaaMode
        guard !hipaaMode else {
            return DiagnosticReport(
                generatedAt: now,
                summary: summaryText,
                entries: [],
                logCollectionError: nil,
                windowMinutes: windowMinutes,
                redactedForHIPAA: true
            )
        }

        let (entries, errorMessage) = await Task.detached(priority: .userInitiated) {
            Self.fetchSanitizedProcessLogs(
                subsystem: Logger.resonantSubsystem,
                windowMinutes: windowMinutes,
                maxEntries: maxEntries,
                now: now
            )
        }.value

        return DiagnosticReport(
            generatedAt: now,
            summary: summaryText,
            entries: entries,
            logCollectionError: errorMessage,
            windowMinutes: windowMinutes,
            redactedForHIPAA: false
        )
    }

    /// Presents a native `NSSavePanel` and writes the diagnostic report to the
    /// user-chosen path with `0o600` permissions.
    static func exportReportInteractively(windowMinutes: Int = 30) async -> ExportOutcome {
        let report = await collectReport(windowMinutes: windowMinutes)
        let panel = NSSavePanel()
        panel.title = "Export Diagnostic Report"
        panel.message = "Save sanitized Resonant diagnostics and recent logs to attach to a support request."
        panel.prompt = "Export"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = defaultExportFilename(at: report.generatedAt)

        NSApp.activate()
        let response = panel.runModal()
        guard response == .OK, let destinationURL = panel.url else {
            return .cancelled
        }

        do {
            try writeReport(report, to: destinationURL)
            return .saved(destinationURL)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private nonisolated static let urlPattern = try! NSRegularExpression(
        pattern: #"(?i)\bhttps?://[^\s"'<>]+"#
    )

    nonisolated static func writeReport(
        _ report: DiagnosticReport,
        to url: URL,
        fileManager: FileManager = .default
    ) throws {
        let data = Data(report.formattedText().utf8)
        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(".resonant-diag-\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
            )
        }

        var closed = false
        defer {
            if !closed {
                Darwin.close(fd)
            }
            if fileManager.fileExists(atPath: tempURL.path) {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
                    )
                }
                offset += written
                remaining -= written
            }
        }

        if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
            )
        }

        if Darwin.close(fd) != 0 {
            closed = true
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
            )
        }
        closed = true

        if Darwin.rename(tempURL.path, url.path) != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
            )
        }
    }

    /// Free text after a label that names spoken or typed content, to the end
    /// of the line: `Processing command: open my bank statement`.
    private nonisolated static let labelledSpokenTextPattern = try! NSRegularExpression(
        pattern: #"(?i)\b((?:spoken\s+)?command|utterance|dictation|dictated\s+text|query)\s*:\s*(.+)"#
    )

    /// `name=Jane's AirPods Pro system_default=false`: the value runs to the
    /// next `key=` token or the end of the line, since device names have spaces.
    private nonisolated static let namedDeviceValuePattern = try! NSRegularExpression(
        pattern: #"(?i)\b(name|device_name|mic_name|microphone_name|input_name|output_name|clock)=(.+?)(?=\s+[A-Za-z_][A-Za-z0-9_]*=|$)"#,
        options: [.anchorsMatchLines]
    )

    /// `clock: Jane's AirPods)` inside a parenthesised, comma-separated list.
    private nonisolated static let clockDevicePattern = try! NSRegularExpression(
        pattern: #"(?i)\bclock:\s*[^,)\n]+"#
    )

    /// The account name in a home-directory path.
    private nonisolated static let homeDirectoryPattern = try! NSRegularExpression(
        pattern: #"/Users/[^/\s"']+"#
    )

    /// Redacts content that must not leave the Mac in a support export:
    /// transcripts and prompts, spoken commands, audio device names (they
    /// usually carry the owner's name), URL paths and credentials, and the
    /// account name in file paths.
    ///
    /// This is the second line of defense. Log call sites must not write that
    /// content at `.public` privacy in the first place.
    nonisolated static func sanitizeLogMessage(_ rawMessage: String) -> String {
        // The whole-message heuristics (long free text) run first, on the raw
        // message: they are skipped once a message contains a placeholder.
        var message = SentryDiagnosticsSanitizer.sanitizeFreeformText(rawMessage)
        guard message != SentryDiagnosticsSanitizer.redactedPlaceholder else { return message }

        message = redactURLs(in: message)
        let placeholder = NSRegularExpression.escapedTemplate(for: SentryDiagnosticsSanitizer.redactedPlaceholder)
        message = replaceMatches(of: labelledSpokenTextPattern, in: message, with: "$1: \(placeholder)")
        message = replaceMatches(of: namedDeviceValuePattern, in: message, with: "$1=\(placeholder)")
        message = replaceMatches(of: clockDevicePattern, in: message, with: "clock: \(placeholder)")
        message = replaceMatches(of: homeDirectoryPattern, in: message, with: "/Users/\(placeholder)")
        return message
    }

    private nonisolated static func replaceMatches(
        of pattern: NSRegularExpression,
        in input: String,
        with template: String
    ) -> String {
        let range = NSRange(input.startIndex..., in: input)
        return pattern.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }

    /// Whether a log entry belongs in a report covering `[sinceDate, now]`.
    nonisolated static func isWithinReportWindow(_ date: Date, since sinceDate: Date, now: Date) -> Bool {
        date >= sinceDate && date <= now
    }

    /// Keeps the newest `maxEntries` entries of `source` that fall inside
    /// `[sinceDate, now]`, in order. `OSLogStore`'s start position is only a
    /// hint (the current-process store can ignore it), so every entry's own
    /// timestamp is checked, and before `makeEntry` so nothing outside the
    /// window is read or sanitized.
    nonisolated static func collectEntriesInWindow<Source: Sequence>(
        from source: Source,
        since sinceDate: Date,
        now: Date,
        maxEntries: Int,
        date: (Source.Element) -> Date?,
        makeEntry: (Source.Element) -> LogEntry?
    ) -> [LogEntry] {
        let boundedMax = max(1, maxEntries)
        var ring: [LogEntry?] = Array(repeating: nil, count: boundedMax)
        var writeIndex = 0
        var totalSeen = 0

        for element in source {
            guard let entryDate = date(element),
                  isWithinReportWindow(entryDate, since: sinceDate, now: now),
                  let entry = makeEntry(element) else { continue }
            ring[writeIndex] = entry
            writeIndex = (writeIndex + 1) % boundedMax
            totalSeen += 1
        }

        let count = min(totalSeen, boundedMax)
        var collected: [LogEntry] = []
        collected.reserveCapacity(count)
        let startIndex = totalSeen > boundedMax ? writeIndex : 0
        for offset in 0..<count {
            if let item = ring[(startIndex + offset) % boundedMax] {
                collected.append(item)
            }
        }
        return collected
    }

    private nonisolated static func redactURLs(in input: String) -> String {
        let range = NSRange(input.startIndex..., in: input)
        let matches = urlPattern.matches(in: input, range: range)
        guard !matches.isEmpty else { return input }

        var result = input
        for match in matches.reversed() {
            guard let swiftRange = Range(match.range, in: result) else { continue }
            let rawURL = String(result[swiftRange])
            let replacement: String
            if let components = URLComponents(string: rawURL),
               let scheme = components.scheme,
               let host = components.host,
               !host.isEmpty {
                let hasSensitiveParts =
                    (components.path != "" && components.path != "/")
                    || components.query != nil
                    || components.fragment != nil
                    || components.user != nil
                    || components.password != nil
                replacement = hasSensitiveParts
                    ? "\(scheme)://\(host)/[Redacted]"
                    : "\(scheme)://\(host)"
            } else {
                replacement = "[Redacted URL]"
            }
            result.replaceSubrange(swiftRange, with: replacement)
        }
        return result
    }

    nonisolated static func logLevelLabel(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .undefined: "DEFAULT"
        case .debug: "DEBUG"
        case .info: "INFO"
        case .notice: "NOTICE"
        case .error: "ERROR"
        case .fault: "FAULT"
        @unknown default: "LOG"
        }
    }

    private nonisolated static func fetchSanitizedProcessLogs(
        subsystem: String,
        windowMinutes: Int,
        maxEntries: Int,
        now: Date
    ) -> ([LogEntry], String?) {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let sinceDate = now.addingTimeInterval(-TimeInterval(max(1, windowMinutes) * 60))
            let position = store.position(date: sinceDate)
            let predicate = NSPredicate(format: "subsystem == %@", subsystem)
            let sequence = try store.getEntries(at: position, matching: predicate)

            let collected = collectEntriesInWindow(
                from: sequence,
                since: sinceDate,
                now: now,
                maxEntries: maxEntries,
                date: { ($0 as? OSLogEntryLog)?.date },
                makeEntry: { rawEntry in
                    guard let entry = rawEntry as? OSLogEntryLog else { return nil }
                    return LogEntry(
                        timestamp: entry.date,
                        category: entry.category,
                        level: logLevelLabel(entry.level),
                        message: sanitizeLogMessage(entry.composedMessage)
                    )
                }
            )
            return (collected, nil)
        } catch {
            return ([], error.localizedDescription)
        }
    }

    private static func mark(_ granted: Bool) -> String {
        granted ? "ok" : "MISSING"
    }

    private static func microphoneSelectionLabel(_ selection: MicrophoneSelection) -> String {
        switch selection {
        case .automatic: "automatic"
        case .systemDefault: "system default"
        case .device: "specific device"
        }
    }

    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}
