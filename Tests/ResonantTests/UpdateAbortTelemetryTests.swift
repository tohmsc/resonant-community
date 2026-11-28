import Foundation
import Sparkle
import XCTest
@testable import Resonant

/// Sparkle reports a failed appcast fetch and a failed archive download with
/// the same error (SUDownloadError, 2001). Only the second is an aborted
/// update.
@MainActor
final class UpdateAbortTelemetryTests: XCTestCase {
    private func sparkleError(_ code: SUError, message: String = "failed", underlying: NSError? = nil) -> NSError {
        var userInfo: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let underlying { userInfo[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: SUSparkleErrorDomain, code: Int(code.rawValue), userInfo: userInfo)
    }

    /// The error SUAppcastDriver builds when the feed cannot be fetched.
    private func feedFailure(root: NSError) -> NSError {
        sparkleError(
            .downloadError,
            message: "An error occurred in retrieving update information. Please try again later.",
            underlying: sparkleError(.downloadError, message: "Failed to download temporary data.", underlying: root)
        )
    }

    func testDownloadErrorCodeIs2001() {
        XCTAssertEqual(SUError.downloadError.rawValue, 2001)
    }

    func testNoUpdateFoundIsNotReported() {
        let telemetry = UpdateAbortTelemetry()
        XCTAssertNil(telemetry.report(forAbort: sparkleError(.noUpdateError)))
    }

    func testFeedFetchFailureIsAFailedCheckNotAnAbort() throws {
        let telemetry = UpdateAbortTelemetry()
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

        let report = try XCTUnwrap(telemetry.report(forAbort: feedFailure(root: offline)))

        XCTAssertEqual(report.event, "update_check_failed")
        XCTAssertEqual(report.phase, .feed)
        XCTAssertEqual(report.errorDomain, SUSparkleErrorDomain)
        XCTAssertEqual(report.errorCode, 2001)
        XCTAssertEqual(report.underlyingDomain, NSURLErrorDomain)
        XCTAssertEqual(report.underlyingCode, NSURLErrorNotConnectedToInternet)
        XCTAssertNil(report.httpStatus)
        XCTAssertEqual(report.properties["phase"] as? String, "feed")
        XCTAssertEqual(report.properties["underlying_error_code"] as? Int, NSURLErrorNotConnectedToInternet)
    }

    func testArchiveDownloadFailureStaysAnAbort() throws {
        let telemetry = UpdateAbortTelemetry()
        let timedOut = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        let error = sparkleError(
            .downloadError,
            message: "An error occurred while downloading the update. Please try again later.",
            underlying: timedOut
        )

        telemetry.noteArchiveDownloadFailed()
        let report = try XCTUnwrap(telemetry.report(forAbort: error))

        XCTAssertEqual(report.event, "update_aborted")
        XCTAssertEqual(report.phase, .download)
        XCTAssertEqual(report.underlyingDomain, NSURLErrorDomain)
        XCTAssertEqual(report.underlyingCode, NSURLErrorTimedOut)
    }

    func testArchiveFailureDoesNotLeakIntoTheNextCheck() throws {
        let telemetry = UpdateAbortTelemetry()
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)

        telemetry.noteArchiveDownloadFailed()
        _ = telemetry.report(forAbort: sparkleError(.downloadError))
        let next = try XCTUnwrap(telemetry.report(forAbort: feedFailure(root: offline)))

        XCTAssertEqual(next.event, "update_check_failed")
    }

    func testOtherErrorsStayAbortsWithoutAPhase() throws {
        let telemetry = UpdateAbortTelemetry()

        let report = try XCTUnwrap(telemetry.report(forAbort: sparkleError(.signatureError)))

        XCTAssertEqual(report.event, "update_aborted")
        XCTAssertNil(report.phase)
        XCTAssertNil(report.underlyingDomain)
        XCTAssertNil(report.properties["phase"])
        XCTAssertEqual(report.properties["error_code"] as? Int, Int(SUError.signatureError.rawValue))
    }

    func testHTTPStatusIsReadFromSparklesMessage() throws {
        let telemetry = UpdateAbortTelemetry()
        let notFound = sparkleError(
            .downloadError,
            message: "A network error occurred while downloading https://example.com/appcast.xml. not found (404)"
        )
        let error = sparkleError(.downloadError, message: "An error occurred in retrieving update information.", underlying: notFound)

        let report = try XCTUnwrap(telemetry.report(forAbort: error))

        XCTAssertEqual(report.event, "update_check_failed")
        XCTAssertEqual(report.httpStatus, 404)
        XCTAssertEqual(report.properties["http_status"] as? Int, 404)
    }
}
