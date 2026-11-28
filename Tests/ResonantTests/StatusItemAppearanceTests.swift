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

    func testGlyphIsACentredTemplateThatFillsItsBox() throws {
        for filled in [false, true] {
            let image = StatusItemGlyph.image(filled: filled)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, StatusItemGlyph.size)
            let bounds = inkBounds(try render(image))
            // Tip to tip it spans the box (within a pixel of anti-aliasing) and
            // sits dead centre: the same margin on every side.
            XCTAssertLessThanOrEqual(bounds.minX, 1)
            XCTAssertGreaterThanOrEqual(bounds.maxX, 28)
            XCTAssertEqual(bounds.minX, 29 - bounds.maxX)
            XCTAssertEqual(bounds.minY, 29 - bounds.maxY)
            XCTAssertEqual(bounds.minX, bounds.minY)
        }
    }

    func testRecordingGlyphFillsTheSameOutline() throws {
        let idle = try render(StatusItemGlyph.image(filled: false))
        let recording = try render(StatusItemGlyph.image(filled: true))
        XCTAssertEqual(inkBounds(idle).minX, inkBounds(recording).minX)
        XCTAssertEqual(inkBounds(idle).maxY, inkBounds(recording).maxY)
        // The idle diamond is an outline (hollow centre); recording is solid.
        XCTAssertEqual(idle.colorAt(x: 15, y: 15)?.alphaComponent ?? -1, 0, accuracy: 0.01)
        XCTAssertEqual(recording.colorAt(x: 15, y: 15)?.alphaComponent ?? -1, 1, accuracy: 0.01)
    }
}
