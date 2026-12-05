import AppKit
import XCTest
@testable import Resonant

/// APPLE-IOS-R3/10S: re-assigning an unchanged status item image re-rendered
/// the item and refreshed its menu-bar replicant over synchronous XPC.
@MainActor
final class StatusItemAppearanceTests: XCTestCase {
    private final class CountingButton: NSButton {
        private(set) var imageAssignments = 0
        private(set) var titleAssignments = 0
        private(set) var toolTipAssignments = 0

        override var image: NSImage? {
            didSet { imageAssignments += 1 }
        }

        override var title: String {
            didSet { titleAssignments += 1 }
        }

        override var toolTip: String? {
            didSet { toolTipAssignments += 1 }
        }
    }

    private func squareImage() -> NSImage {
        NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.black.setFill()
            rect.fill()
            return true
        }
    }

    func testUnchangedAppearanceAssignsNothing() {
        let button = CountingButton()
        let image = squareImage()
        let appearance = StatusItemAppearance(image: image, title: "", toolTip: "Resonant")

        appearance.apply(to: button)
        let assignments = (button.imageAssignments, button.titleAssignments, button.toolTipAssignments)
        for _ in 0..<5 {
            XCTAssertFalse(appearance.apply(to: button))
        }
        XCTAssertEqual(button.imageAssignments, assignments.0)
        XCTAssertEqual(button.titleAssignments, assignments.1)
        XCTAssertEqual(button.toolTipAssignments, assignments.2)
        XCTAssertTrue(button.image === image)
    }

    func testOnlyChangedFieldsAreAssigned() {
        let button = CountingButton()
        let idle = squareImage()
        let recording = squareImage()
        StatusItemAppearance(image: idle, title: "", toolTip: "Resonant").apply(to: button)
        let images = button.imageAssignments
        let titles = button.titleAssignments
        let toolTips = button.toolTipAssignments

        XCTAssertTrue(StatusItemAppearance(image: idle, title: " Saved", toolTip: "Resonant").apply(to: button))
        XCTAssertEqual(button.imageAssignments, images)
        XCTAssertEqual(button.titleAssignments, titles + 1)
        XCTAssertEqual(button.toolTipAssignments, toolTips)

        XCTAssertTrue(StatusItemAppearance(image: recording, title: " Saved", toolTip: "Resonant").apply(to: button))
        XCTAssertEqual(button.imageAssignments, images + 1)
        XCTAssertTrue(button.image === recording)
    }

    private func render(_ image: NSImage, scale: Int = 2) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(image.size.width) * scale,
            pixelsHigh: Int(image.size.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }

    /// Rows/columns (at 2x) that have any ink.
    private func inkBounds(_ bitmap: NSBitmapImageRep) -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
        var b = (minX: Int.max, maxX: -1, minY: Int.max, maxY: -1)
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.25 {
                b = (min(b.minX, x), max(b.maxX, x), min(b.minY, y), max(b.maxY, y))
            }
        }
        return b
    }

    func testGlyphIsTemplateWithSharedSizeAndOpticalAlignment() throws {
        XCTAssertEqual(StatusItemGlyph.opticalVerticalOffset, 0)
        for filled in [false, true] {
            let image = StatusItemGlyph.image(filled: filled)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.accessibilityDescription, "Resonant")
            XCTAssertEqual(image.size, StatusItemGlyph.size)

            for scale in [1, 2] {
                let bitmap = try render(image, scale: scale)
                let bounds = inkBounds(bitmap)
                XCTAssertEqual(bounds.minX, (bitmap.pixelsWide - 1) - bounds.maxX)

                if scale == 2 {
                    if !filled {
                        XCTAssertEqual(bounds.minY, 3)
                        XCTAssertEqual(bounds.maxY, 32)
                        XCTAssertLessThanOrEqual(bounds.minX, 3)
                        XCTAssertGreaterThanOrEqual(bounds.maxX, bitmap.pixelsWide - 4)
                    }
                    // Glyph is vertically centered on geometric midY.
                    XCTAssertEqual(bounds.minY + bounds.maxY, bitmap.pixelsHigh - 1)
                }
            }
        }
    }

    func testIdleBurstUsesMinimalSevenDotGeometryWithRadialHierarchy() throws {
        let rings = StatusItemGlyph.idleRings
        XCTAssertEqual(rings.count, 2)
        XCTAssertEqual(rings.reduce(0) { $0 + $1.count }, 7)
        XCTAssertGreaterThan(rings[0].alpha, rings[1].alpha)
        XCTAssertEqual(StatusItemGlyph.tileCutoutRings.reduce(0) { $0 + $1.count }, 7)

        let idle2x = try render(StatusItemGlyph.image(filled: false), scale: 2)
        XCTAssertGreaterThanOrEqual(idle2x.colorAt(x: 16, y: 18)?.alphaComponent ?? -1, 0.99)
        XCTAssertLessThanOrEqual(idle2x.colorAt(x: 0, y: 0)?.alphaComponent ?? -1, 0.01)
    }

    func testRecordingGlyphKnocksOutBurstWithoutErasingBackground() throws {
        let recording2x = try render(StatusItemGlyph.image(filled: true), scale: 2)
        let bounds = inkBounds(recording2x)
        XCTAssertEqual(bounds.minX, 1)
        XCTAssertEqual(bounds.maxX, 30)
        XCTAssertEqual(bounds.minY, 3)
        XCTAssertEqual(bounds.maxY, 32)
        XCTAssertGreaterThanOrEqual(recording2x.colorAt(x: 5, y: 7)?.alphaComponent ?? -1, 0.99)
        XCTAssertLessThanOrEqual(recording2x.colorAt(x: 16, y: 18)?.alphaComponent ?? -1, 0.01)

        let width = Int(StatusItemGlyph.size.width) * 2
        let height = Int(StatusItemGlyph.size.height) * 2
        let backdrop = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        backdrop.size = StatusItemGlyph.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: backdrop)
        NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1).setFill()
        NSRect(origin: .zero, size: StatusItemGlyph.size).fill()
        StatusItemGlyph.image(filled: true).draw(in: NSRect(origin: .zero, size: StatusItemGlyph.size))
        NSGraphicsContext.restoreGraphicsState()

        let cutoutCenter = try XCTUnwrap(backdrop.colorAt(x: 16, y: 18))
        XCTAssertGreaterThanOrEqual(cutoutCenter.redComponent, 0.95)
        XCTAssertGreaterThanOrEqual(cutoutCenter.alphaComponent, 0.99)
    }
}
