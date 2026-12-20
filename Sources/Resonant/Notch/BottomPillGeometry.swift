import AppKit

/// Placement, clamping, magnetic snapping, and menu-direction math for the
/// draggable bottom pill. Normalized coordinates `(0…1, 0…1)` survive display
/// changes; `(0.5, 0)` is the default bottom-centre spot.
enum BottomPillGeometry {
    static let defaultPosition = CGPoint(x: 0.5, y: 0)
    static let edgeInset: CGFloat = BottomDictationPillController.shadowBottomPadding
    static let snapDistance: CGFloat = 32
    static let clickSlop: CGFloat = 4
    static let upwardMenuHeadroom: CGFloat = GlassPillGooShape.topMargin
    static let menuScreenInset: CGFloat = 8
    static let defaultPositionTolerance: CGFloat = 0.001

    struct DragScreenBounds: Equatable, Sendable {
        let frame: CGRect
        let visibleFrame: CGRect
    }

    struct ResolvedPlacement: Equatable, Sendable {
        let panelOrigin: CGPoint
        let pillRect: CGRect
        let menuDirection: GlassPillGooShape.DropEdge
        let availableLeftOverhang: CGFloat
        let availableRightOverhang: CGFloat
    }

    nonisolated static func clampedNormalized(_ point: CGPoint) -> CGPoint {
        func clamp(_ value: CGFloat, fallback: CGFloat) -> CGFloat {
            value.isFinite ? min(max(value, 0), 1) : fallback
        }
        return CGPoint(
            x: clamp(point.x, fallback: defaultPosition.x),
            y: clamp(point.y, fallback: defaultPosition.y)
        )
    }

    nonisolated static func isDefaultPosition(_ point: CGPoint) -> Bool {
        let clamped = clampedNormalized(point)
        return abs(clamped.x - defaultPosition.x) <= defaultPositionTolerance
            && abs(clamped.y - defaultPosition.y) <= defaultPositionTolerance
    }

    nonisolated static func travelRect(pillSize: CGSize, visibleFrame: CGRect) -> CGRect {
        let bounds = visibleFrame.insetBy(dx: edgeInset, dy: edgeInset)
        return CGRect(
            x: bounds.minX,
            y: bounds.minY,
            width: max(0, bounds.width - pillSize.width),
            height: max(0, bounds.height - pillSize.height)
        )
    }

    nonisolated static func pillOrigin(
        normalized: CGPoint,
        pillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let position = clampedNormalized(normalized)
        let travel = travelRect(pillSize: pillSize, visibleFrame: visibleFrame)
        return CGPoint(
            x: round(travel.minX + position.x * travel.width),
            y: round(travel.minY + position.y * travel.height)
        )
    }

    nonisolated static func normalized(
        pillOrigin: CGPoint,
        pillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let travel = travelRect(pillSize: pillSize, visibleFrame: visibleFrame)
        let x = travel.width > 0 ? (pillOrigin.x - travel.minX) / travel.width : defaultPosition.x
        let y = travel.height > 0 ? (pillOrigin.y - travel.minY) / travel.height : defaultPosition.y
        return clampedNormalized(CGPoint(x: x, y: y))
    }

    /// Computes the reference-size pill origin that `resolvePlacement` maps back
    /// to `actualPillRect` (matching `midX`, and bottom edge for `.above` or top
    /// edge for `.below`), so non-reference rows and wide cards stay put on drop.
    nonisolated static func referenceOrigin(
        forActualPillRect actualPillRect: CGRect,
        referencePillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let direction = menuDirection(forPillRect: actualPillRect, visibleFrame: visibleFrame)
        let refX = actualPillRect.midX - referencePillSize.width / 2
        let refY = direction == .below
            ? (actualPillRect.maxY - referencePillSize.height)
            : actualPillRect.minY
        return CGPoint(x: refX, y: refY)
    }

    nonisolated static func clampedDragPillOrigin(
        _ pillOrigin: CGPoint,
        pillSize: CGSize,
        visibleFrame: CGRect
    ) -> CGPoint {
        let travel = travelRect(pillSize: pillSize, visibleFrame: visibleFrame)
        return CGPoint(
            x: round(min(max(pillOrigin.x, travel.minX), travel.maxX)),
            y: round(min(max(pillOrigin.y, travel.minY), travel.maxY))
        )
    }

    /// Clamps `origin` for an indicator of `size` to `screen.visibleFrame`
    /// inset by `edgeInset`, leaving edges that border another display's seam
    /// within the dragged indicator's own span unclamped so drags glide across monitors.
    nonisolated static func clampedDragOrigin(
        _ origin: CGPoint,
        size: CGSize,
        edgeInset: CGFloat = BottomPillGeometry.edgeInset,
        screen: DragScreenBounds,
        allScreens: [DragScreenBounds],
        roundCoordinates: Bool = true
    ) -> CGPoint {
        let minX = min(screen.visibleFrame.minX + edgeInset, screen.visibleFrame.midX - size.width / 2)
        let maxX = max(screen.visibleFrame.maxX - edgeInset - size.width, screen.visibleFrame.midX - size.width / 2)
        let minY = min(screen.visibleFrame.minY + edgeInset, screen.visibleFrame.midY - size.height / 2)
        let maxY = max(screen.visibleFrame.maxY - edgeInset - size.height, screen.visibleFrame.midY - size.height / 2)
        let desiredRect = CGRect(origin: origin, size: size)
        let seamTolerance: CGFloat = 2
        let others = allScreens.filter { $0.frame != screen.frame }
        let hasLeftNeighbor = others.contains {
            guard abs($0.frame.maxX - screen.frame.minX) <= seamTolerance else { return false }
            let seamMinY = max($0.frame.minY, screen.frame.minY)
            let seamMaxY = min($0.frame.maxY, screen.frame.maxY)
            return seamMaxY > seamMinY && desiredRect.maxY > seamMinY && desiredRect.minY < seamMaxY
        }
        let hasRightNeighbor = others.contains {
            guard abs($0.frame.minX - screen.frame.maxX) <= seamTolerance else { return false }
            let seamMinY = max($0.frame.minY, screen.frame.minY)
            let seamMaxY = min($0.frame.maxY, screen.frame.maxY)
            return seamMaxY > seamMinY && desiredRect.maxY > seamMinY && desiredRect.minY < seamMaxY
        }
        let hasBottomNeighbor = others.contains {
            guard abs($0.frame.maxY - screen.frame.minY) <= seamTolerance else { return false }
            let seamMinX = max($0.frame.minX, screen.frame.minX)
            let seamMaxX = min($0.frame.maxX, screen.frame.maxX)
            return seamMaxX > seamMinX && desiredRect.maxX > seamMinX && desiredRect.minX < seamMaxX
        }
        let hasTopNeighbor = others.contains {
            guard abs($0.frame.minY - screen.frame.maxY) <= seamTolerance else { return false }
            let seamMinX = max($0.frame.minX, screen.frame.minX)
            let seamMaxX = min($0.frame.maxX, screen.frame.maxX)
            return seamMaxX > seamMinX && desiredRect.maxX > seamMinX && desiredRect.minX < seamMaxX
        }
        var x = origin.x
        if !hasLeftNeighbor { x = max(x, minX) }
        if !hasRightNeighbor { x = min(x, maxX) }
        var y = origin.y
        if !hasBottomNeighbor { y = max(y, minY) }
        if !hasTopNeighbor { y = min(y, maxY) }
        return roundCoordinates ? CGPoint(x: round(x), y: round(y)) : CGPoint(x: x, y: y)
    }

    /// Clamps `pillOrigin` to `screen.visibleFrame` while leaving edges that border
    /// another display in `allScreens` unclamped so a live drag glides across monitor seams.
    nonisolated static func clampedDragPillOrigin(
        _ pillOrigin: CGPoint,
        pillSize: CGSize,
        screen: DragScreenBounds,
        allScreens: [DragScreenBounds]
    ) -> CGPoint {
        clampedDragOrigin(
            pillOrigin,
            size: pillSize,
            edgeInset: edgeInset,
            screen: screen,
            allScreens: allScreens,
            roundCoordinates: true
        )
    }

    /// Snaps each axis to `0`, `0.5`, or `1` when the drop lands within
    /// `snapDistance` points of an edge, corner, or centre line.
    nonisolated static func snapped(
        _ normalized: CGPoint,
        travelSize: CGSize,
        snapDistance: CGFloat = BottomPillGeometry.snapDistance
    ) -> CGPoint {
        func snap(_ value: CGFloat, length: CGFloat, fallback: CGFloat) -> CGFloat {
            guard length > 0 else { return fallback }
            for target: CGFloat in [0, 0.5, 1] where abs(value - target) * length <= snapDistance {
                return target
            }
            return value
        }
        let position = clampedNormalized(normalized)
        return CGPoint(
            x: snap(position.x, length: travelSize.width, fallback: defaultPosition.x),
            y: snap(position.y, length: travelSize.height, fallback: defaultPosition.y)
        )
    }

    nonisolated static func menuDirection(
        forPillRect pillRect: CGRect,
        visibleFrame: CGRect
    ) -> GlassPillGooShape.DropEdge {
        let roomAbove = visibleFrame.maxY - pillRect.maxY
        let roomBelow = pillRect.minY - visibleFrame.minY
        if roomAbove < upwardMenuHeadroom && roomBelow > roomAbove {
            return .below
        }
        return .above
    }

    nonisolated static func panelOrigin(
        forPillRect pillRect: CGRect,
        panelSize: CGSize = BottomDictationPillController.panelSize,
        menuDirection: GlassPillGooShape.DropEdge
    ) -> CGPoint {
        let x = round(pillRect.midX - panelSize.width / 2)
        let y: CGFloat = menuDirection == .below
            ? round(pillRect.maxY + BottomDictationPillController.shadowBottomPadding - panelSize.height)
            : round(pillRect.minY - BottomDictationPillController.shadowBottomPadding)
        return CGPoint(x: x, y: y)
    }

    nonisolated static func resolvePlacement(
        normalized: CGPoint,
        referencePillSize: CGSize,
        actualPillSize: CGSize? = nil,
        panelSize: CGSize = BottomDictationPillController.panelSize,
        visibleFrame: CGRect
    ) -> ResolvedPlacement {
        let baseOrigin = pillOrigin(
            normalized: normalized,
            pillSize: referencePillSize,
            visibleFrame: visibleFrame
        )
        let baseRect = CGRect(origin: baseOrigin, size: referencePillSize)
        let direction = menuDirection(forPillRect: baseRect, visibleFrame: visibleFrame)
        let effectiveSize = if let actualPillSize, actualPillSize.width > 0, actualPillSize.height > 0 {
            actualPillSize
        } else {
            referencePillSize
        }

        let minX = visibleFrame.minX + edgeInset
        let maxX = max(minX, visibleFrame.maxX - edgeInset - effectiveSize.width)
        let pillX = round(min(max(baseRect.midX - effectiveSize.width / 2, minX), maxX))

        let minY = visibleFrame.minY + edgeInset
        let maxY = max(minY, visibleFrame.maxY - edgeInset - effectiveSize.height)
        let desiredY = direction == .below
            ? (baseRect.maxY - effectiveSize.height)
            : baseRect.minY
        let pillY = round(min(max(desiredY, minY), maxY))

        let pillRect = CGRect(origin: CGPoint(x: pillX, y: pillY), size: effectiveSize)
        let origin = panelOrigin(
            forPillRect: pillRect,
            panelSize: panelSize,
            menuDirection: direction
        )
        let availableLeftOverhang = max(0, pillRect.minX - (visibleFrame.minX + menuScreenInset))
        let availableRightOverhang = max(0, (visibleFrame.maxX - menuScreenInset) - pillRect.maxX)

        return ResolvedPlacement(
            panelOrigin: origin,
            pillRect: pillRect,
            menuDirection: direction,
            availableLeftOverhang: availableLeftOverhang,
            availableRightOverhang: availableRightOverhang
        )
    }
}
