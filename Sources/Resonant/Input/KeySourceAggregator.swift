import Foundation

/// Input channels through which a logical key press or release can arrive.
struct KeyInputSource: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    static let hid = KeyInputSource(rawValue: 1 << 0)
    static let cg = KeyInputSource(rawValue: 1 << 1)
    static let appKit = KeyInputSource(rawValue: 1 << 2)
    static let poll = KeyInputSource(rawValue: 1 << 3)
    static let flags = KeyInputSource(rawValue: 1 << 4)
    static let keyEvent = KeyInputSource(rawValue: 1 << 5)
    static let system = KeyInputSource(rawValue: 1 << 6)
    static let customKey = KeyInputSource(rawValue: 1 << 7)

    /// Flags snapshots and periodic polling report current level state rather
    /// than hardware press edges.
    var isLevelSampled: Bool {
        self == .flags || self == .poll
    }
}

/// Logical key lanes tracked independently by `KeySourceAggregator`.
enum LogicalKey: Hashable, CaseIterable, Sendable {
    case trigger
    case space
    case control
}

/// Aggregate edge transition emitted when a logical key changes state.
enum KeyTransition: Equatable, Sendable {
    case down(key: LogicalKey, timestamp: TimeInterval)
    case up(key: LogicalKey, timestamp: TimeInterval)
}

/// Deduplicates overlapping input channels (HID, CG, AppKit, polling, flags,
/// key events, system events) into single aggregate press/release transitions
/// per logical key while enforcing consumed gap-Space copy dedupe.
struct KeySourceAggregator: Equatable, Sendable {
    static let timestampDedupeEpsilon: TimeInterval = 0.01
    static let exactCopyTolerance: TimeInterval = 0.002

    private struct ConsumedGapPress: Equatable, Sendable {
        var downTimestamp: TimeInterval
        var upTimestamp: TimeInterval?
        var awaitingUp: Bool
    }

    private struct KeyState: Equatable, Sendable {
        var activeSources: KeyInputSource = []
        var activeDownTimestamp: TimeInterval?
        var consumedGapPress: ConsumedGapPress?
        var lastReleasedUpTimestamp: TimeInterval?
        var subKeys: [KeyInputSource: Set<UInt16>] = [:]
    }

    private var states: [LogicalKey: KeyState] = [:]

    init() {}

    mutating func recordDown(
        _ key: LogicalKey,
        source: KeyInputSource,
        timestamp: TimeInterval,
        isAutorepeat: Bool = false,
        consumeInGap: Bool = false
    ) -> [KeyTransition] {
        guard !source.isEmpty else {
            return []
        }

        var state = states[key] ?? KeyState()

        if !source.isLevelSampled,
           let consumed = state.consumedGapPress,
           isDuplicateOfConsumedGapPressDown(consumed, at: timestamp, isAutorepeat: isAutorepeat) {
            return []
        }

        // Reject delayed non-level copies of an already-released Space press whose source
        // timestamp predates that press's release, while allowing rapid consecutive presses
        // stamped at or after the release edge (`>= lastReleasedUpTimestamp`).
        if key == .space,
           !source.isLevelSampled,
           let lastReleasedUpTimestamp = state.lastReleasedUpTimestamp,
           timestamp < lastReleasedUpTimestamp {
            return []
        }

        guard !isAutorepeat else {
            return []
        }

        if !source.isLevelSampled, state.consumedGapPress?.awaitingUp == true {
            state.consumedGapPress?.awaitingUp = false
        }

        if consumeInGap {
            state.consumedGapPress = ConsumedGapPress(
                downTimestamp: timestamp,
                upTimestamp: nil,
                awaitingUp: true
            )
            storeState(state, for: key)
            return [.down(key: key, timestamp: timestamp)]
        }

        if !state.activeSources.isEmpty {
            if key != .space || source.isLevelSampled {
                state.activeSources.insert(source)
                storeState(state, for: key)
            }
            return []
        }

        state.activeSources = [source]
        state.activeDownTimestamp = timestamp
        storeState(state, for: key)
        return [.down(key: key, timestamp: timestamp)]
    }

    mutating func recordUp(
        _ key: LogicalKey,
        source: KeyInputSource,
        timestamp: TimeInterval
    ) -> [KeyTransition] {
        guard !source.isEmpty,
              var state = states[key] else {
            return []
        }

        if !source.isLevelSampled,
           let consumed = state.consumedGapPress,
           consumed.awaitingUp,
           timestamp >= consumed.downTimestamp {
            state.consumedGapPress?.upTimestamp = timestamp
            state.consumedGapPress?.awaitingUp = false
            state.activeSources = []
            state.activeDownTimestamp = nil
            state.subKeys.removeAll()
            storeState(state, for: key)
            return []
        }

        if key == .space, !source.isLevelSampled {
            guard !state.activeSources.isEmpty else {
                return []
            }
            if let downTs = state.activeDownTimestamp, timestamp < downTs {
                return []
            }
            state.lastReleasedUpTimestamp = max(state.lastReleasedUpTimestamp ?? timestamp, timestamp)
            state.activeSources = []
            state.activeDownTimestamp = nil
            state.subKeys.removeAll()
            storeState(state, for: key)
            return [.up(key: key, timestamp: timestamp)]
        }

        guard state.activeSources.contains(source) else {
            return []
        }

        state.activeSources.remove(source)
        state.subKeys.removeValue(forKey: source)

        guard state.activeSources.isEmpty else {
            storeState(state, for: key)
            return []
        }

        state.activeDownTimestamp = nil
        storeState(state, for: key)
        return [.up(key: key, timestamp: timestamp)]
    }

    mutating func setLevel(
        _ key: LogicalKey,
        source: KeyInputSource,
        isDown: Bool,
        timestamp: TimeInterval
    ) -> [KeyTransition] {
        if isDown {
            return recordDown(key, source: source, timestamp: timestamp, isAutorepeat: false)
        }
        return recordUp(key, source: source, timestamp: timestamp)
    }

    mutating func setSubKey(
        _ key: LogicalKey,
        source: KeyInputSource,
        subKey: UInt16,
        isDown: Bool,
        timestamp: TimeInterval,
        isAutorepeat: Bool = false
    ) -> [KeyTransition] {
        guard !isAutorepeat, !source.isEmpty else {
            return []
        }

        return updateSubKeys(
            key,
            source: source,
            updates: [(subKey: subKey, isDown: isDown)],
            timestamp: timestamp
        )
    }

    mutating func updateSubKeys(
        _ key: LogicalKey,
        source: KeyInputSource,
        updates: [(subKey: UInt16, isDown: Bool)],
        timestamp: TimeInterval
    ) -> [KeyTransition] {
        guard !source.isEmpty else {
            return []
        }

        var state = states[key] ?? KeyState()
        let previousSubKeys = state.subKeys[source] ?? []
        var updatedSubKeys = previousSubKeys
        for update in updates {
            if update.isDown {
                updatedSubKeys.insert(update.subKey)
            } else {
                updatedSubKeys.remove(update.subKey)
            }
        }

        let wasEmpty = previousSubKeys.isEmpty
        let isEmpty = updatedSubKeys.isEmpty

        if isEmpty {
            state.subKeys.removeValue(forKey: source)
        } else {
            state.subKeys[source] = updatedSubKeys
        }

        storeState(state, for: key)

        if wasEmpty && !isEmpty {
            let transitions = recordDown(key, source: source, timestamp: timestamp, isAutorepeat: false)
            if !(states[key]?.activeSources.contains(source) ?? false) {
                restoreSubKeys(previousSubKeys, for: key, source: source)
            }
            return transitions
        }

        if !wasEmpty && isEmpty {
            let transitions = recordUp(key, source: source, timestamp: timestamp)
            if states[key]?.activeSources.contains(source) == true {
                restoreSubKeys(previousSubKeys, for: key, source: source)
            }
            return transitions
        }

        return []
    }

    func isDown(_ key: LogicalKey) -> Bool {
        !(states[key]?.activeSources.isEmpty ?? true)
    }

    func activeSources(for key: LogicalKey) -> KeyInputSource {
        states[key]?.activeSources ?? []
    }

    func isSubKeyDown(_ key: LogicalKey, source: KeyInputSource, subKey: UInt16) -> Bool {
        states[key]?.subKeys[source]?.contains(subKey) ?? false
    }

    mutating func clear(_ key: LogicalKey, clearHistory: Bool = false) {
        if clearHistory {
            states.removeValue(forKey: key)
            return
        }
        guard var state = states[key] else { return }
        state.activeSources = []
        state.activeDownTimestamp = nil
        state.subKeys.removeAll()
        storeState(state, for: key)
    }

    mutating func reset(clearHistory: Bool = true) {
        if clearHistory {
            states.removeAll()
            return
        }
        for key in Array(states.keys) {
            clear(key, clearHistory: false)
        }
    }

    private func isDuplicateOfConsumedGapPressDown(
        _ consumed: ConsumedGapPress,
        at timestamp: TimeInterval,
        isAutorepeat: Bool
    ) -> Bool {
        // Any down within exactCopyTolerance of the consumed down's source time
        // is a copy of that press, regardless of source.
        if abs(timestamp - consumed.downTimestamp) <= Self.exactCopyTolerance {
            return true
        }
        if let upTimestamp = consumed.upTimestamp {
            return timestamp < upTimestamp
        }
        if consumed.awaitingUp, isAutorepeat {
            return true
        }
        return timestamp <= consumed.downTimestamp + Self.timestampDedupeEpsilon
    }

    private mutating func storeState(_ state: KeyState, for key: LogicalKey) {
        if state.activeSources.isEmpty
            && state.consumedGapPress == nil
            && state.lastReleasedUpTimestamp == nil
            && state.subKeys.isEmpty {
            states.removeValue(forKey: key)
        } else {
            states[key] = state
        }
    }

    private mutating func restoreSubKeys(
        _ previousSubKeys: Set<UInt16>,
        for key: LogicalKey,
        source: KeyInputSource
    ) {
        guard var state = states[key] else { return }
        if previousSubKeys.isEmpty {
            state.subKeys.removeValue(forKey: source)
        } else {
            state.subKeys[source] = previousSubKeys
        }
        storeState(state, for: key)
    }
}
