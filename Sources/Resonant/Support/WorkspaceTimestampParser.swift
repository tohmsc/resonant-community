import Foundation

/// The workspace's common ISO timestamps use Foundation's value-type parser,
/// avoiding ICU formatter work for every history row. Keep the legacy parser
/// for older mirrors with less conventional ISO representations.
enum WorkspaceTimestampParser {
    private static let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
    private static let fallback = LegacyParser()

    static func parse(_ value: String) -> Date? {
        if let dot = value.firstIndex(of: ".") {
            let fraction = value[value.index(after: dot)...]
                .prefix(while: { $0.isASCII && $0.isNumber })
            if !fraction.isEmpty {
                let suffix = value.index(value.index(after: dot), offsetBy: fraction.count)
                let wholeSeconds = String(value[..<dot]) + value[suffix...]
                if let date = try? standard.parse(wholeSeconds) {
                    // The old formatter truncates to milliseconds and builds
                    // Date from Unix time. Parse the whole second separately:
                    // a .999999999 fraction can otherwise round into the next
                    // second before truncation, changing sync comparisons.
                    let digits = fraction.prefix(3)
                    var milliseconds = Int(digits) ?? 0
                    for _ in digits.count..<3 { milliseconds *= 10 }
                    return Date(timeIntervalSince1970: date.timeIntervalSince1970 + Double(milliseconds) / 1_000)
                }
            }
        } else if let date = try? standard.parse(value) {
            return date
        }
        return fallback.parse(value)
    }

    private final class LegacyParser: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let standard = ISO8601DateFormatter()

        func parse(_ value: String) -> Date? {
            lock.withLock {
                fractional.date(from: value) ?? standard.date(from: value)
            }
        }
    }
}
