import Foundation
import os

/// Holds a value resolved from window-server state until a notification says
/// that state may have changed, or the key it was resolved for changes.
///
/// The notch manager resolves its target screen and that screen's geometry
/// through this. `NSScreen.main`, `safeAreaInsets` and the auxiliary top
/// areas are each a window-server round trip, and the hover poll asked for
/// them every 80–220 ms; while the window server was busy that blocked the
/// main thread for seconds (APPLE-IOS-6Z/5W/CZ).
@MainActor
final class NotchScreenCache<Key: Equatable, Value> {
    typealias Trigger = (center: NotificationCenter, name: Notification.Name)

    private let triggers: [Trigger]
    private let resolve: (Key) -> Value
    /// Bumped by the observers on the posting thread, so an invalidation is
    /// visible to the very next read without waiting for a main-actor hop.
    private let invalidations = OSAllocatedUnfairLock(initialState: 0)
    private var entry: (key: Key, generation: Int, value: Value)?
    private var observations: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    init(invalidatingOn triggers: [Trigger], resolve: @escaping (Key) -> Value) {
        self.triggers = triggers
        self.resolve = resolve
    }

    /// The value for `key`, resolved again only after an invalidation or a
    /// key change.
    func value(for key: Key) -> Value {
        let generation = invalidations.withLock { $0 }
        if let entry, entry.key == key, entry.generation == generation {
            return entry.value
        }
        let value = resolve(key)
        entry = (key, generation, value)
        return value
    }

    /// The value resolved for any key, if nothing has invalidated it since.
    var currentValue: Value? {
        guard let entry, entry.generation == invalidations.withLock({ $0 }) else { return nil }
        return entry.value
    }

    func invalidate() {
        invalidations.withLock { $0 &+= 1 }
    }

    /// Invalidates now (the state may have changed while nothing was
    /// observing) and on every trigger until `stopObserving()`.
    func startObserving() {
        stopObserving()
        invalidate()
        let invalidations = invalidations
        observations = triggers.map { trigger in
            let token = trigger.center.addObserver(
                forName: trigger.name,
                object: nil,
                queue: nil
            ) { _ in
                invalidations.withLock { $0 &+= 1 }
            }
            return (trigger.center, token)
        }
    }

    func stopObserving() {
        for observation in observations {
            observation.center.removeObserver(observation.token)
        }
        observations.removeAll()
    }
}
