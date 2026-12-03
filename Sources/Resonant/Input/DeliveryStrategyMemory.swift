import Foundation

/// What each delivery target has shown about itself since launch, so the
/// next delivery does not pay again for a step that target never honours.
///
/// Kept in memory only and keyed by bundle identifier plus web host: no
/// field text, window title or full URL is retained.
struct DeliveryStrategyMemory {
    struct Key: Hashable, Sendable {
        let bundleID: String
        let host: String?

        init?(bundleID: String?, browserURL: String? = nil) {
            guard let bundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !bundleID.isEmpty else { return nil }
            self.bundleID = bundleID
            let host = browserURL
                .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }?
                .host?.lowercased()
            self.host = host?.isEmpty == false ? host : nil
        }
    }

    enum Observation: Equatable, Sendable {
        /// An AX write read back as landed.
        case accessibilityWriteLanded
        /// An AX write reported success but the field never changed, and the
        /// keyboard input that followed read back as landed: the AX settle
        /// budget bought nothing.
        case accessibilityWriteIgnored
        /// Keyboard input after an ignored or skipped AX write left a
        /// readable field unchanged, or failed outright, so nothing shows
        /// the keyboard path works here without the AX write.
        case keyboardInsertionNotConfirmed
    }

    /// Two ignored writes in a row is a pattern, not a slow frame.
    static let ignoredWritesBeforeSkipping = 2
    /// The target is asked again after this many skipped writes, so an app
    /// update or a different field can win the faster path back.
    static let skippedWritesBeforeReprobe = 20
    static let capacity = 64

    private struct Record {
        var consecutiveIgnoredWrites = 0
        var skippedWritesSinceProbe = 0
        var lastUsed = 0
    }

    private var records: [Key: Record] = [:]
    private var clock = 0

    mutating func record(_ observation: Observation, for key: Key?) {
        guard let key else { return }
        update(key) { record in
            switch observation {
            case .accessibilityWriteLanded, .keyboardInsertionNotConfirmed:
                record.consecutiveIgnoredWrites = 0
                record.skippedWritesSinceProbe = 0
            case .accessibilityWriteIgnored:
                record.consecutiveIgnoredWrites += 1
                record.skippedWritesSinceProbe = 0
            }
        }
    }

    /// Non-mutating check of whether `shouldAttemptAccessibilityWrite` would
    /// currently permit an AX write, without incrementing skip counters.
    func allowsAccessibilityWrite(for key: Key?) -> Bool {
        guard let key, let record = records[key],
              record.consecutiveIgnoredWrites >= Self.ignoredWritesBeforeSkipping else {
            return true
        }
        return record.skippedWritesSinceProbe >= Self.skippedWritesBeforeReprobe
    }

    /// Whether this delivery should try an AX write before the keyboard
    /// path. Counts the skip, so call it once per delivery.
    mutating func shouldAttemptAccessibilityWrite(for key: Key?) -> Bool {
        guard let key, let record = records[key],
              record.consecutiveIgnoredWrites >= Self.ignoredWritesBeforeSkipping else {
            return true
        }
        guard record.skippedWritesSinceProbe < Self.skippedWritesBeforeReprobe else {
            // Probe once. An ignored probe restarts the skip window; a landed
            // one clears the record.
            return true
        }
        update(key) { $0.skippedWritesSinceProbe += 1 }
        return false
    }

    private mutating func update(_ key: Key, _ body: (inout Record) -> Void) {
        clock += 1
        var record = records[key] ?? Record()
        body(&record)
        record.lastUsed = clock
        records[key] = record
        if records.count > Self.capacity,
           let oldest = records.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            records[oldest] = nil
        }
    }
}
