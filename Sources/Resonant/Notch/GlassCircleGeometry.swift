import AppKit

// MARK: - Geometry & Snapping

/// Pure geometry and snapping math for the floating Glass Circle (AppKit bottom-left screen coordinates).
enum GlassCircleGeometry {
    enum SnapTarget: String, CaseIterable, Equatable, Sendable {
        case bottomCenter
        case bottomLeft
        case bottomRight
        case topLeft
        case topRight
        case topCenter
        case leftCenter
        case rightCenter
        case center
        case free
    }

    static let defaultNormalizedPosition = GlassOrbGeometry.defaultPosition // (0.5, 0)
    static let dragSlop: CGFloat = 4
    static let edgeSnapDistance: CGFloat = 34
    static let centerSnapDistance: CGFloat = 21
    static let throwTimeHorizon: Double = 0.18
    static let maxThrowDistance: CGFloat = 240

    /// Allowed travel rect for the circle's center inside `visibleFrame`
    /// so the circle's edge stays `edgeInset` (21 pt) clear of screen bounds.
    static func travelRect(in visibleFrame: CGRect) -> CGRect {
        let margin = GlassCircleMetrics.edgeInset + GlassCircleMetrics.radius // 38
        let minX = min(visibleFrame.minX + margin, visibleFrame.midX)
        let maxX = max(visibleFrame.maxX - margin, visibleFrame.midX)
        let minY = min(visibleFrame.minY + margin, visibleFrame.midY)
        let maxY = max(visibleFrame.maxY - margin, visibleFrame.midY)
        return CGRect(
            x: minX,
            y: minY,
            width: max(0, maxX - minX),
            height: max(0, maxY - minY)
        )
    }

    static func center(normalized: CGPoint, visibleFrame: CGRect) -> CGPoint {
        let p = GlassOrbGeometry.clampedNormalized(normalized)
        let travel = travelRect(in: visibleFrame)
        return CGPoint(
            x: travel.minX + p.x * travel.width,
            y: travel.minY + p.y * travel.height
        )
    }

    static func normalized(center: CGPoint, visibleFrame: CGRect) -> CGPoint {
        let travel = travelRect(in: visibleFrame)
        let x = travel.width > 0 ? (center.x - travel.minX) / travel.width : 0.5
        let y = travel.height > 0 ? (center.y - travel.minY) / travel.height : 0
        return GlassOrbGeometry.clampedNormalized(CGPoint(x: x, y: y))
    }

    static func clampedCenter(_ point: CGPoint, visibleFrame: CGRect) -> CGPoint {
        let travel = travelRect(in: visibleFrame)
        return CGPoint(
            x: min(max(point.x, travel.minX), travel.maxX),
            y: min(max(point.y, travel.minY), travel.maxY)
        )
    }

    static func snappedNormalized(
        _ normalized: CGPoint,
        visibleFrame: CGRect
    ) -> (point: CGPoint, target: SnapTarget) {
        let travel = travelRect(in: visibleFrame)
        let snapped = GlassOrbGeometry.snapped(
            normalized,
            travelSize: travel.size,
            snapDistance: edgeSnapDistance,
            centerSnapDistance: centerSnapDistance
        )
        return (snapped, snapTarget(for: snapped))
    }

    static func snapTarget(for normalized: CGPoint) -> SnapTarget {
        let p = GlassOrbGeometry.clampedNormalized(normalized)
        enum AxisSlot { case min, mid, max, free }
        func classify(_ value: CGFloat) -> AxisSlot {
            if abs(value) < 0.0001 { return .min }
            if abs(value - 0.5) < 0.0001 { return .mid }
            if abs(value - 1) < 0.0001 { return .max }
            return .free
        }
        switch (classify(p.x), classify(p.y)) {
        case (.mid, .min): return .bottomCenter
        case (.min, .min): return .bottomLeft
        case (.max, .min): return .bottomRight
        case (.min, .max): return .topLeft
        case (.max, .max): return .topRight
        case (.mid, .max): return .topCenter
        case (.min, .mid): return .leftCenter
        case (.max, .mid): return .rightCenter
        case (.mid, .mid): return .center
        default: return .free
        }
    }

    static func normalized(for snapTarget: SnapTarget) -> CGPoint {
        switch snapTarget {
        case .bottomCenter: return CGPoint(x: 0.5, y: 0)
        case .bottomLeft: return CGPoint(x: 0, y: 0)
        case .bottomRight: return CGPoint(x: 1, y: 0)
        case .topLeft: return CGPoint(x: 0, y: 1)
        case .topRight: return CGPoint(x: 1, y: 1)
        case .topCenter: return CGPoint(x: 0.5, y: 1)
        case .leftCenter: return CGPoint(x: 0, y: 0.5)
        case .rightCenter: return CGPoint(x: 1, y: 0.5)
        case .center, .free: return CGPoint(x: 0.5, y: 0.5)
        }
    }

    static func projectedReleaseTarget(
        center: CGPoint,
        velocity: CGPoint,
        visibleFrame: CGRect
    ) -> (center: CGPoint, normalized: CGPoint, target: SnapTarget) {
        var throwOffset = CGPoint(
            x: velocity.x * throwTimeHorizon,
            y: velocity.y * throwTimeHorizon
        )
        let mag = hypot(throwOffset.x, throwOffset.y)
        if mag > maxThrowDistance, mag > 0 {
            let scale = maxThrowDistance / mag
            throwOffset.x *= scale
            throwOffset.y *= scale
        }
        let projectedCenter = clampedCenter(
            CGPoint(x: center.x + throwOffset.x, y: center.y + throwOffset.y),
            visibleFrame: visibleFrame
        )
        let rawNormalized = normalized(center: projectedCenter, visibleFrame: visibleFrame)
        let snapped = snappedNormalized(rawNormalized, visibleFrame: visibleFrame)
        let finalCenter = self.center(normalized: snapped.point, visibleFrame: visibleFrame)
        return (finalCenter, snapped.point, snapped.target)
    }

    static func panelOrigin(forCircleCenter center: CGPoint) -> CGPoint {
        CGPoint(
            x: round(center.x - GlassCircleMetrics.circleCenterInPanel.x),
            y: round(center.y - GlassCircleMetrics.circleCenterInPanel.y)
        )
    }

    static func circleFrameOnScreen(panelOrigin: CGPoint) -> CGRect {
        CGRect(
            x: panelOrigin.x + GlassCircleMetrics.circleFrameInPanel.minX,
            y: panelOrigin.y + (GlassCircleMetrics.panelSize.height - GlassCircleMetrics.circleFrameInPanel.maxY),
            width: GlassCircleMetrics.diameter,
            height: GlassCircleMetrics.diameter
        )
    }
}
