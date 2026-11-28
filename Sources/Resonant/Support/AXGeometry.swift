import ApplicationServices
import CoreGraphics

/// Accessibility geometry read from other processes. Some apps publish NaN,
/// infinite or absurdly large positions and sizes, and `Int(_:)` traps on
/// those (APPLE-IOS-HA in `ContextExtractor`, APPLE-IOS-TH in `PasteManager`).
/// Every AX position/size read goes through here, so a bad value reads as
/// "no geometry" instead of crashing the app.
enum AXGeometry {
    static func point(_ element: AXUIElement, _ attribute: CFString) -> CGPoint? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return point(from: value)
    }

    static func size(_ element: AXUIElement, _ attribute: CFString) -> CGSize? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return size(from: value)
    }

    static func point(from value: AnyObject?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var point = CGPoint.zero
        guard AXValueGetType(axValue) == .cgPoint,
              AXValueGetValue(axValue, .cgPoint, &point),
              point.x.isFinite,
              point.y.isFinite else {
            return nil
        }
        return point
    }

    static func size(from value: AnyObject?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var size = CGSize.zero
        guard AXValueGetType(axValue) == .cgSize,
              AXValueGetValue(axValue, .cgSize, &size),
              size.width.isFinite,
              size.height.isFinite else {
            return nil
        }
        return size
    }

    /// Coarse "x:y:w:h" bucket for target fingerprints. Delivery
    /// (`PasteManager`) and context capture (`ContextExtractor`) must produce
    /// the same string for the same element, so both call this.
    static func frameBucket(position: CGPoint, size: CGSize) -> String? {
        guard let x = roundedInt(position.x / 80),
              let y = roundedInt(position.y / 80),
              let width = roundedInt(size.width / 80),
              let height = roundedInt(size.height / 40) else {
            return nil
        }
        return "\(x):\(y):\(width):\(height)"
    }

    /// `Int(exactly:)` is nil for NaN, infinity and values outside `Int`,
    /// where `Int(_:)` would trap.
    static func roundedInt(_ value: CGFloat) -> Int? {
        Int(exactly: value.rounded())
    }
}
