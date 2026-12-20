import XCTest
@testable import Resonant

@MainActor
final class CursorPasteHintControllerTests: XCTestCase {

    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1080)
    private let hintSize = CGSize(width: 70, height: 32)

    func testHintSitsBelowRightOfPointer() {
        let origin = CursorPasteHintController.hintOrigin(
            mouseLocation: CGPoint(x: 400, y: 500),
            hintSize: hintSize,
            screenFrame: screen
        )

        XCTAssertEqual(origin.x, 400 + CursorPasteHintController.cursorOffset.x)
        XCTAssertEqual(origin.y, 500 + CursorPasteHintController.cursorOffset.y - hintSize.height)
    }

    func testHintFlipsLeftAtRightScreenEdge() {
        let origin = CursorPasteHintController.hintOrigin(
            mouseLocation: CGPoint(x: 1720, y: 500),
            hintSize: hintSize,
            screenFrame: screen
        )

        XCTAssertEqual(origin.x, 1720 - CursorPasteHintController.cursorOffset.x - hintSize.width)
        XCTAssertLessThanOrEqual(origin.x + hintSize.width, screen.maxX)
    }

    func testHintFlipsAbovePointerAtBottomScreenEdge() {
        let origin = CursorPasteHintController.hintOrigin(
            mouseLocation: CGPoint(x: 400, y: 4),
            hintSize: hintSize,
            screenFrame: screen
        )

        XCTAssertEqual(origin.y, 4 - CursorPasteHintController.cursorOffset.y)
        XCTAssertGreaterThanOrEqual(origin.y, screen.minY)
    }

    func testHintStaysOnScreenInCorner() {
        let origin = CursorPasteHintController.hintOrigin(
            mouseLocation: CGPoint(x: 1727, y: 1),
            hintSize: hintSize,
            screenFrame: screen
        )

        XCTAssertGreaterThanOrEqual(origin.x, screen.minX)
        XCTAssertGreaterThanOrEqual(origin.y, screen.minY)
        XCTAssertLessThanOrEqual(origin.x + hintSize.width, screen.maxX)
        XCTAssertLessThanOrEqual(origin.y + hintSize.height, screen.maxY)
    }

    func testSurfaceMetricsKeepShadowInsidePanelBleed() {
        XCTAssertEqual(
            CursorPasteHintSurfaceMetrics.outerPadding(usesSystemGlass: true),
            CursorPasteHintSurfaceMetrics.systemGlassOuterPadding
        )
        XCTAssertGreaterThan(CursorPasteHintSurfaceMetrics.systemGlassOuterPadding, 0)
        XCTAssertLessThan(
            CursorPasteHintSurfaceMetrics.systemGlassOuterPadding,
            CursorPasteHintSurfaceMetrics.legacyShadowBleed
        )
        XCTAssertEqual(
            CursorPasteHintSurfaceMetrics.outerPadding(usesSystemGlass: false),
            CursorPasteHintSurfaceMetrics.legacyShadowBleed
        )
        XCTAssertLessThanOrEqual(
            CursorPasteHintSurfaceMetrics.legacyShadowOffsetY
                + 2 * CursorPasteHintSurfaceMetrics.legacyShadowRadius,
            CursorPasteHintSurfaceMetrics.legacyShadowBleed
        )
        XCTAssertLessThanOrEqual(
            CursorPasteHintSurfaceMetrics.legacyShadowBleed,
            MemoryWhisperCaretGeometry.bleed
        )
        XCTAssertEqual(
            CursorPasteHintSurfaceMetrics.currentOuterPadding,
            CursorPasteHintSurfaceMetrics.outerPadding(
                usesSystemGlass: CursorPasteHintSurfaceMetrics.usesSystemGlass
            )
        )
        XCTAssertGreaterThan(CursorPasteHintSurfaceMetrics.legacyShadowOpacity(surfaceStyle: .clear), 0)
        XCTAssertLessThan(CursorPasteHintSurfaceMetrics.legacyShadowOpacity(surfaceStyle: .clear), 1)
        XCTAssertGreaterThan(CursorPasteHintSurfaceMetrics.legacyShadowOpacity(surfaceStyle: .dark), 0)
        XCTAssertLessThan(CursorPasteHintSurfaceMetrics.legacyShadowOpacity(surfaceStyle: .dark), 1)
    }

    func testAnchoredPanelOriginAlignsUnpaddedCapsuleToIndicatorAnchor() {
        let padding: CGFloat = 8
        let capsuleSize = CGSize(width: 68, height: 22)
        let panelSize = CGSize(
            width: capsuleSize.width + padding * 2,
            height: capsuleSize.height + padding * 2
        )
        let anchorRect = CGRect(x: 680, y: 120, width: 140, height: 36)
        let clampRect = CGRect(x: 8, y: 8, width: 1712, height: 1064)

        for edge in [FloatingTooltipEdge.above, .below] {
            let panelOrigin = CursorPasteHintController.anchoredPanelOrigin(
                panelSize: panelSize,
                anchorRect: anchorRect,
                edge: edge,
                clampRect: clampRect,
                outerPadding: padding
            )
            let visibleCapsuleOrigin = CGPoint(
                x: panelOrigin.x + padding,
                y: panelOrigin.y + padding
            )
            let expectedCapsuleOrigin = FloatingTooltipPlacement.cardOrigin(
                cardSize: capsuleSize,
                anchor: anchorRect,
                edge: edge,
                clampRect: clampRect
            )
            XCTAssertEqual(visibleCapsuleOrigin, expectedCapsuleOrigin)
        }
    }
}
