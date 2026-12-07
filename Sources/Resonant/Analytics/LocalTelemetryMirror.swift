import CoreFoundation
import Darwin
import Foundation

/// Writes a machine-local, privacy-scrubbed JSONL mirror of telemetry events
/// (PostHog, Sentry errors/messages/breadcrumbs, and main-thread stalls) to
/// `~/Library/Logs/Resonant/telemetry/`.
///
/// Privacy & isolation rules:
/// - Defaults ON only in `.development` (outside XCTest).
/// - Defaults OFF in `.production` so regular shipping users never accumulate
///   local telemetry mirrors unless explicitly enabled on this Mac via the
///   unsynced `localTelemetryMirrorEnabled` default.
/// - Always hard-disabled when HIPAA Mode is enabled.
final class LocalTelemetryMirror: @unchecked Sendable {
    static let shared = LocalTelemetryMirror()
    static let defaultsKey = "localTelemetryMirrorEnabled"
    static let retentionDays = 7

    private static let hipaaModeDefaultsKey = "hipaaMode"

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    let directoryURL: URL
    private let fileManager: FileManager
    private let queue = DispatchQueue(label: "com.resonance.resonant.local-telemetry-mirror", qos: .utility)
    private let nowProvider: @Sendable () -> Date
    private let isRunningTests: Bool
    private var lastPrunedDayString: String?

    init(
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        isRunningTests: Bool? = nil
    ) {
        self.fileManager = fileManager
        self.nowProvider = nowProvider
        self.isRunningTests = isRunningTests ?? Self.detectRunningTests()
        self.directoryURL = baseDirectory ?? Self.defaultDirectoryURL(fileManager: fileManager)
    }

    static func defaultDirectoryURL(fileManager: FileManager = .default) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Resonant/telemetry", isDirectory: true)
    }

    static func detectRunningTests(
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        processEnvironment["XCTestConfigurationFilePath"] != nil
            || processEnvironment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    static func isEnabled(
        environment: AppEnvironment,
        defaults: UserDefaults,
        hipaaMode: Bool,
        isRunningTests: Bool
    ) -> Bool {
        guard !hipaaMode, !isRunningTests else {
            return false
        }
        if let explicit = defaults.object(forKey: defaultsKey) as? Bool {
            return explicit
        }
        return environment == .development
    }

    func isEnabledForCurrentRuntime(hipaaMode: Bool? = nil) -> Bool {
        let defaults = UserDefaults(suiteName: AppRuntime.defaultsSuiteName) ?? .standard
        let resolvedHIPAA = hipaaMode ?? ((defaults.object(forKey: Self.hipaaModeDefaultsKey) as? Bool) ?? false)
        return Self.isEnabled(
            environment: AppRuntime.appEnvironment,
            defaults: defaults,
            hipaaMode: resolvedHIPAA,
            isRunningTests: isRunningTests
        )
    }

    func currentLogFileURL(
        environment: AppEnvironment = AppRuntime.appEnvironment,
        now: Date? = nil
    ) -> URL {
        let timestamp = now ?? nowProvider()
        let dayString = Self.dayFormatter.string(from: timestamp)
        return directoryURL.appendingPathComponent("telemetry-\(environment.rawValue)-\(dayString).jsonl")
    }

    func record(
        channel: String,
        name: String,
        environment: AppEnvironment = AppRuntime.appEnvironment,
        deliveredRemotely: Bool,
        properties: [String: Any] = [:]
    ) {
        let timestamp = nowProvider()
        let bundleID = AppRuntime.bundleIdentifier
        let appVersion = AppRuntime.appVersion
        let buildNumber = AppRuntime.buildNumber
        let sanitizedProps = Self.jsonCompatibleDictionary(properties)

        let payload: [String: Any] = [
            "timestamp": Self.isoFormatter.string(from: timestamp),
            "channel": channel,
            "environment": environment.rawValue,
            "bundle_id": bundleID,
            "app_version": appVersion,
            "build_number": buildNumber,
            "name": name,
            "delivered_remotely": deliveredRemotely,
            "properties": sanitizedProps,
        ]

        guard JSONSerialization.isValidJSONObject(payload),
              let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        else {
            return
        }

        var lineData = jsonData
        lineData.append(0x0A) // '\n'

        queue.async { [weak self] in
            self?.appendLine(lineData, environment: environment, timestamp: timestamp)
        }
    }

    func recordStall(
        milliseconds: Int64,
        environment: AppEnvironment = AppRuntime.appEnvironment
    ) {
        record(
            channel: "stall",
            name: "main_actor_stall",
            environment: environment,
            deliveredRemotely: false,
            properties: [
                "stall_ms": milliseconds,
                "app_environment": environment.rawValue,
            ]
        )
    }

    func flush() {
        queue.sync {}
    }

    func flushForTesting() {
        flush()
    }

    // MARK: - File I/O (serial queue)

    private func appendLine(_ lineData: Data, environment: AppEnvironment, timestamp: Date) {
        do {
            try ensureSecureDirectory()
        } catch {
            return
        }

        let dayString = Self.dayFormatter.string(from: timestamp)
        if lastPrunedDayString != dayString {
            pruneExpiredFiles(relativeTo: timestamp)
            lastPrunedDayString = dayString
        }

        let fileURL = directoryURL.appendingPathComponent("telemetry-\(environment.rawValue)-\(dayString).jsonl")
        let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }

        _ = Darwin.fchmod(fd, mode_t(0o600))
        lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += written
                remaining -= written
            }
        }
    }

    private func ensureSecureDirectory() throws {
        if !fileManager.fileExists(atPath: directoryURL.path) {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        _ = Darwin.chmod(directoryURL.path, mode_t(0o700))
    }

    private func pruneExpiredFiles(relativeTo now: Date) {
        let calendar = Calendar(identifier: .gregorian)
        guard let cutoffDayStart = calendar.date(
            byAdding: .day,
            value: -(Self.retentionDays - 1),
            to: calendar.startOfDay(for: now)
        ) else {
            return
        }

        guard let contents = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for url in contents where url.pathExtension == "jsonl" {
            guard let fileDate = Self.dateFromTelemetryFilename(url.lastPathComponent) else {
                continue
            }
            if fileDate < cutoffDayStart {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    static func dateFromTelemetryFilename(_ filename: String) -> Date? {
        guard filename.hasPrefix("telemetry-"), filename.hasSuffix(".jsonl") else {
            return nil
        }
        let stem = String(filename.dropLast(".jsonl".count))
        guard stem.count >= 10 else { return nil }
        let dateSuffix = String(stem.suffix(10))
        return dayFormatter.date(from: dateSuffix)
    }

    // MARK: - JSON normalization

    private static func jsonCompatibleDictionary(_ dict: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        result.reserveCapacity(dict.count)
        for (key, value) in dict {
            result[key] = jsonCompatibleValue(value)
        }
        return result
    }

    private static func jsonCompatibleValue(_ value: Any) -> Any {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            return number.boolValue
        case let number as NSNumber:
            let doubleValue = number.doubleValue
            return doubleValue.isFinite ? number : String(describing: number)
        case let bool as Bool:
            return bool
        case let int as Int:
            return int
        case let int64 as Int64:
            return int64
        case let double as Double:
            return double.isFinite ? double : String(describing: double)
        case let float as Float:
            return float.isFinite ? float : String(describing: float)
        case let url as URL:
            return url.absoluteString
        case let date as Date:
            return isoFormatter.string(from: date)
        case let array as [Any]:
            return array.map { jsonCompatibleValue($0) }
        case let dict as [String: Any]:
            return jsonCompatibleDictionary(dict)
        case _ as NSNull:
            return NSNull()
        default:
            return String(describing: value)
        }
    }
}
