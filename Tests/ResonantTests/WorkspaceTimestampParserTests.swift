import XCTest
@testable import Resonant

final class WorkspaceTimestampParserTests: XCTestCase {
    func testMatchesLegacyWorkspaceTimestampsAndTimezones() {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        for value in [
            "2026-10-02T12:34:56.123Z", "2026-10-02T12:34:56Z",
            "2026-10-02T12:34:56.000+02:00", "2026-10-02T12:34:56-07:00",
            "2024-02-29T23:59:59.999Z", "1970-01-01T00:00:00Z",
            "2026-10-02T12:34:56.1Z", "2026-10-02T12:34:56.12Z",
            "2026-10-02T12:34:56.123456Z", "2026-10-02T12:34:56.9999Z",
            "2026-10-02T12:34:56.999999999Z", "1969-12-31T23:59:59.999999999Z",
            "1969-12-31T23:59:59.123Z", "2000-01-01T00:00:00.999Z",
            "2026-10-02T12:34:56+0230", "not a date", "", "2026-10-02",
        ] {
            let expected = fractional.date(from: value) ?? standard.date(from: value)
            XCTAssertEqual(WorkspaceTimestampParser.parse(value), expected, value)
        }
    }

    func testConcurrentParsingHasNoSharedFormatterRace() async {
        let values = ["2026-10-02T12:34:56.123Z", "2026-10-02T12:34:56+02:00", "invalid"]
        let expected = values.map(WorkspaceTimestampParser.parse)
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    (0..<100).allSatisfy { _ in values.map(WorkspaceTimestampParser.parse) == expected }
                }
            }
            var allMatch = true
            for await matches in group { allMatch = allMatch && matches }
            return allMatch
        }
        XCTAssertTrue(results)
    }
}
