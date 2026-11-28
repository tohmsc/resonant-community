import Foundation
import Sparkle

/// Decides how a Sparkle `didAbortWithError` is reported to analytics.
///
/// Sparkle uses `SUDownloadError` (2001) for two different failures:
///
/// - The appcast could not be fetched (`SUAppcastDriver`). No update is
///   involved; a scheduled background check ran while the Mac was offline,
///   or just after wake, and Sparkle checks again at the next interval.
/// - The update archive could not be downloaded. Sparkle then calls
///   `failedToDownloadUpdate` first and `didAbortWithError` second.
///
/// Both used to be logged as `update_aborted`, so a failed feed check looked
/// like a failed update. A feed failure is now `update_check_failed`, and
/// every report carries the error underneath Sparkle's wrapper.
@MainActor
final class UpdateAbortTelemetry {
    static let shared = UpdateAbortTelemetry()

    struct Report: Equatable {
        enum Phase: String {
            case feed
            case download
        }

        let event: String
        let errorDomain: String
        let errorCode: Int
        var phase: Phase?
        var underlyingDomain: String?
        var underlyingCode: Int?
        var httpStatus: Int?

        var properties: [String: Any] {
            var properties: [String: Any] = [
                "error_domain": errorDomain,
                "error_code": errorCode,
            ]
            if let phase { properties["phase"] = phase.rawValue }
            if let underlyingDomain { properties["underlying_error_domain"] = underlyingDomain }
            if let underlyingCode { properties["underlying_error_code"] = underlyingCode }
            if let httpStatus { properties["http_status"] = httpStatus }
            return properties
        }
    }

    private var archiveDownloadFailed = false

    /// Call from `updater(_:failedToDownloadUpdate:error:)`. Sparkle only
    /// sends it for the update archive, never for the appcast.
    func noteArchiveDownloadFailed() {
        archiveDownloadFailed = true
    }

    /// The analytics report for an abort, or nil when the abort is a normal
    /// outcome ("no update found").
    func report(forAbort error: Error) -> Report? {
        let archiveDownloadFailed = self.archiveDownloadFailed
        self.archiveDownloadFailed = false

        let nsError = error as NSError
        let isSparkleError = nsError.domain == SUSparkleErrorDomain
        if isSparkleError, nsError.code == Int(SUError.noUpdateError.rawValue) {
            return nil
        }

        let isDownloadError = isSparkleError && nsError.code == Int(SUError.downloadError.rawValue)
        let isFeedFailure = isDownloadError && !archiveDownloadFailed
        var report = Report(
            event: isFeedFailure ? "update_check_failed" : "update_aborted",
            errorDomain: nsError.domain,
            errorCode: nsError.code
        )
        if isDownloadError {
            report.phase = isFeedFailure ? .feed : .download
        }

        let chain = Self.errorChain(from: nsError)
        if let root = chain.last, chain.count > 1 {
            report.underlyingDomain = root.domain
            report.underlyingCode = root.code
        }
        report.httpStatus = chain.lazy.compactMap(Self.httpStatus(in:)).first
        return report
    }

    /// `error` followed by each `NSUnderlyingErrorKey` below it.
    private static func errorChain(from error: NSError) -> [NSError] {
        var chain = [error]
        while chain.count < 8, let next = chain[chain.count - 1].userInfo[NSUnderlyingErrorKey] as? NSError {
            chain.append(next)
        }
        return chain
    }

    /// Sparkle reports a bad HTTP status only in the message of its own
    /// error, as "… Not Found (404)".
    private static func httpStatus(in error: NSError) -> Int? {
        guard error.domain == SUSparkleErrorDomain,
              let message = error.userInfo[NSLocalizedDescriptionKey] as? String,
              let match = message.range(of: #"\((\d{3})\)$"#, options: .regularExpression)
        else { return nil }
        return Int(message[match].dropFirst().dropLast())
    }
}
