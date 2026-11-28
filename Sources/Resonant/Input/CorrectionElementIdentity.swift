import ApplicationServices

/// Ephemeral references to the exact field and its owning window. These never
/// enter ContextPacket, persistence, logs or analytics. AX references are
/// immutable handles; equality uses CFEqual, not wrapper pointer identity.
struct CorrectionElementIdentity: @unchecked Sendable, Equatable {
    enum DeliveryEvidence: Equatable {
        case exact(CorrectionElementIdentity)
        case metadataOnly
        case conflicting
    }

    private let element: AXUIElement
    private let window: AXUIElement

    init(element: AXUIElement, window: AXUIElement) {
        self.element = element
        self.window = window
    }

    static func capture(for element: AXUIElement) -> Self? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Self(element: element, window: unsafeBitCast(value, to: AXUIElement.self))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        CFEqual(lhs.element, rhs.element) && CFEqual(lhs.window, rhs.window)
    }

    /// A transient window lookup must not discard otherwise valid insertion
    /// evidence. Only two matching captures establish the extra exact proof;
    /// incomplete captures retain the existing strict metadata requirements.
    static func deliveryEvidence(baseline: Self?, settled: Self?) -> DeliveryEvidence {
        guard let baseline, let settled else { return .metadataOnly }
        return baseline == settled ? .exact(baseline) : .conflicting
    }
}
