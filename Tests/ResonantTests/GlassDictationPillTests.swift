import Defaults
import SwiftUI
import XCTest
@testable import Resonant

@MainActor
final class GlassDictationPillTests: XCTestCase {
    func testGeometryIsOneGoldenRatioSeries() {
        let phi = (1 + 5.0.squareRoot()) / 2
        XCTAssertEqual(GlassPillMetrics.height / GlassPillMetrics.disc, phi, accuracy: 0.01)
        XCTAssertEqual(GlassPillMetrics.disc / GlassPillMetrics.glyph, phi, accuracy: 0.01)
        XCTAssertEqual(GlassPillMetrics.glyph / GlassPillMetrics.gap, phi, accuracy: 0.01)
        // The disc's curve shares a centre with the pill's.
        XCTAssertEqual(GlassPillMetrics.cornerRadius, GlassPillMetrics.disc / 2 + GlassPillMetrics.inset)
        XCTAssertEqual(GlassPillMetrics.height, GlassPillMetrics.disc + 2 * GlassPillMetrics.inset)
        XCTAssertEqual(GlassPillMetrics.listeningWidth, 144)
        XCTAssertEqual(Double(GlassPillMetrics.listeningWidth), 34 * pow(phi, 3), accuracy: 0.05)
    }

    func testWordsKeepAStepMoreRoomFromTheCurveThanADisc() {
        XCTAssertEqual(GlassPillMetrics.textInset, GlassPillMetrics.glyph)
        XCTAssertEqual(GlassPillMetrics.textTrailingPadding, 6.5)
        // The pill's own inset stays the disc's; the row adds the rest.
        let metrics = BottomDictationPill.metrics(for: .glass)
        XCTAssertEqual(metrics.trailingPadding, GlassPillMetrics.inset)
        XCTAssertEqual(metrics.trailingPadding + GlassPillMetrics.textTrailingPadding, GlassPillMetrics.textInset)
        // Words in the pill, the live bubble and a whisper all end at the same distance.
        XCTAssertEqual(GlassPillMenuContent.wordsInset, GlassPillMetrics.textInset)
        XCTAssertEqual(GlassPillWhisper.inset, GlassPillMetrics.textInset)
    }

    func testGlassLayoutPadsThePillToItsGeometry() {
        let metrics = BottomDictationPill.metrics(for: .glass)
        XCTAssertEqual(metrics.orbSize + 2 * metrics.verticalPadding, GlassPillMetrics.height)
        XCTAssertEqual(metrics.leadingPadding, metrics.trailingPadding)
        XCTAssertEqual(metrics.cornerRadius, GlassPillMetrics.height / 2)
        XCTAssertEqual(metrics.minWidth, 0)
    }

    func testVendorFollowsTheModelsScreenMapping() {
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: "parakeet-tdt-0.6b-v3"), .nvidia)
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: "nemotron-3.5-transcribe-lite"), .nvidia)
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: "cohere-transcribe-q8"), .cohere)
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: "qwen3-asr-0.6b"), .qwen)
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: "bark-3.0-clean"), .fluid)
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: nil), .unknown)
        XCTAssertEqual(SpeechModelVendor.resolve(modelID: ""), .unknown)
        for id in ["parakeet-tdt-0.6b-v3", "cohere-transcribe-q8", "qwen3-asr-0.6b", "bark-3.0-clean"] {
            XCTAssertEqual(SpeechModelVendor.resolve(modelID: id).rawValue, WebUIBridge.modelMaker(forModelID: id))
        }
    }

    func testEveryMarkSitsDeadCentreInTheDisc() throws {
        for vendor in SpeechModelVendor.allCases {
            let artwork = try XCTUnwrap(vendor.artwork(), "\(vendor) has no mark")
            XCTAssertEqual(artwork.isTemplate, vendor.logoFill != nil, "\(vendor)")

            let placement = artwork.placement(inkSize: vendor.logoSize)
            let disc = GlassPillMetrics.disc
            // Where the ink lands inside the 21 disc once the mark is offset.
            let origin = CGPoint(
                x: (disc - placement.size.width) / 2 + placement.offset.width,
                y: (disc - placement.size.height) / 2 + placement.offset.height
            )
            let ink = CGRect(
                x: origin.x + artwork.inkBounds.minX * placement.size.width,
                y: origin.y + artwork.inkBounds.minY * placement.size.height,
                width: artwork.inkBounds.width * placement.size.width,
                height: artwork.inkBounds.height * placement.size.height
            )
            let optical = CGPoint(
                x: origin.x + artwork.opticalCentre.x * placement.size.width,
                y: origin.y + artwork.opticalCentre.y * placement.size.height
            )
            XCTAssertEqual(optical.x, disc / 2, accuracy: 0.01, "\(vendor) is off centre across")
            XCTAssertEqual(optical.y, disc / 2, accuracy: 0.01, "\(vendor) is off centre down")
            XCTAssertEqual(max(ink.width, ink.height), vendor.logoSize, accuracy: 0.01, "\(vendor)")

            // The ink's own bounds never drift more than a point from centre,
            // and every corner of it stays inside the well.
            XCTAssertEqual(ink.midX, disc / 2, accuracy: 1, "\(vendor)")
            XCTAssertEqual(ink.midY, disc / 2, accuracy: 1, "\(vendor)")
            for corner in [CGPoint(x: ink.minX, y: ink.minY), CGPoint(x: ink.maxX, y: ink.maxY),
                           CGPoint(x: ink.minX, y: ink.maxY), CGPoint(x: ink.maxX, y: ink.minY)] {
                XCTAssertLessThanOrEqual(hypot(corner.x - disc / 2, corner.y - disc / 2), disc / 2, "\(vendor) spills out of the disc")
            }
        }
    }

    func testMenuGrowsFromItsOwnPartOfThePillAndLinesUpWithIt() {
        let pill = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let size = CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: 3))
        let model = GlassPillMenuGeometry(zone: .model, pillSize: pill, menuSize: size)
        let mic = GlassPillMenuGeometry(zone: .mic, pillSize: pill, menuSize: size)
        let words = GlassPillMenuGeometry(zone: .waveform, pillSize: pill, menuSize: size)

        // A row's icon slot sits exactly above the disc, and the mic menu's icon slot above the mic.
        let iconMidX = GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowInset + GlassPillMetrics.disc / 2
        XCTAssertEqual(model.menuRect.minX + iconMidX, model.anchor.midX, accuracy: 0.001)
        XCTAssertEqual(mic.menuRect.maxX - iconMidX, mic.anchor.midX, accuracy: 0.001)
        XCTAssertEqual(words.menuRect.midX, pill.width / 2, accuracy: 0.001)
        for geometry in [model, mic, words] {
            XCTAssertEqual(geometry.menuRect.maxY, -GlassPillMenuGeometry.gap)
        }
        XCTAssertEqual(Double(GlassPillMenuGeometry.width), 144 * (1 + 5.0.squareRoot()) / 2, accuracy: 0.5)
        // Five rows still fit above the pill inside its panel.
        let tallest = GlassPillMenuGeometry.menuHeight(rows: 9) + GlassPillMenuGeometry.gap
        XCTAssertLessThanOrEqual(
            tallest + GlassPillMetrics.height + BottomDictationPillController.shadowBottomPadding,
            BottomDictationPillController.panelSize.height
        )
        XCTAssertLessThanOrEqual(tallest, GlassPillGooShape.topMargin)
    }

    func testPillAndMenuAreOneOutline() {
        let pill = CGRect(x: 300, y: 200, width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let menu = GlassPillMenuGeometry(
            zone: .model,
            pillSize: pill.size,
            menuSize: CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: 3))
        )
        let closed = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, menu: menu, progress: 0)
        XCTAssertEqual(closed.boundingRect, pill, "closed: just the pill")

        let open = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, menu: menu, progress: 1)
        let target = menu.menuRect.offsetBy(dx: pill.minX, dy: pill.minY)
        XCTAssertEqual(open.boundingRect.minY, target.minY, accuracy: 0.5)
        XCTAssertEqual(open.boundingRect.maxY, pill.maxY, accuracy: 0.5)
        // Fused along the width they share, with a waist at each end.
        let waistY = pill.minY - GlassPillMenuGeometry.gap / 2
        XCTAssertTrue(open.contains(CGPoint(x: pill.midX, y: waistY)))
        XCTAssertTrue(open.contains(CGPoint(x: pill.minX + menu.anchor.midX + 8, y: waistY)))
        XCTAssertFalse(open.contains(CGPoint(x: pill.minX + 4, y: waistY)))
        XCTAssertFalse(open.contains(CGPoint(x: pill.maxX - 4, y: waistY)))
        XCTAssertFalse(open.contains(CGPoint(x: target.maxX - 20, y: waistY)), "past the pill the menu floats free")
        XCTAssertTrue(open.contains(CGPoint(x: target.midX, y: target.midY)))

        // Half way, the menu is still rising out of the pill.
        let rising = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, menu: menu, progress: 0.5)
        XCTAssertGreaterThan(rising.boundingRect.minY, target.minY)
        XCTAssertLessThan(rising.boundingRect.minY, pill.minY)
    }

    private func samplePlacement(_ zone: GlassPillZone) -> GlassPillMenuPlacement {
        GlassPillMenuPlacement(GlassPillMenuGeometry(
            zone: zone,
            pillSize: CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height),
            menuSize: CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: 3))
        ))
    }

    func testDropLeavesFastAndThinLandsWithASoftCatchAndSettlesExactly() {
        let placement = samplePlacement(.model)
        let travel = placement.anchor.maxY - placement.target.maxY
        var motion = GlassPillMotion()
        var peakRise = 0.0
        var peakStretch: CGFloat = 0
        var narrowest: CGFloat = 1
        var firstAtRest: Int?
        var lastOffRest = 0
        for frame in 0..<90 {
            motion.advance(open: true, dt: 1.0 / 60)
            let blob = motion.blob(toward: placement)
            peakRise = max(peakRise, motion.rise.value)
            if firstAtRest == nil, motion.rise.value >= 1 { firstAtRest = frame + 1 }
            if abs(motion.rise.value - 1) * Double(travel) > 0.25 { lastOffRest = frame + 1 }
            peakStretch = max(peakStretch, blob.stretch)
            if frame < 6 {
                // While it is moving fast it runs thinner than a drop at rest would.
                let still = GlassPillBlob(placement: placement, rise: blob.rise, spread: blob.spread)
                narrowest = min(narrowest, blob.rect.width / still.rect.width)
                XCTAssertGreaterThan(motion.rise.value, motion.spread.value, "it rises ahead of its own spread")
            }
        }
        let overshoot = (peakRise - 1) * Double(travel)
        XCTAssertGreaterThan(overshoot, 1.0, "elastic: catches visibly past its rest (pt)")
        XCTAssertLessThan(overshoot, 4.0, "controlled elastic overshoot under 4 pt")
        XCTAssertLessThanOrEqual(firstAtRest ?? .max, 8, "it arrives fast")
        XCTAssertLessThanOrEqual(lastOffRest, 14, "and settles within a quarter point by frame 14")
        XCTAssertGreaterThan(peakStretch, 0.4)
        XCTAssertLessThan(narrowest, 0.95)
        XCTAssertTrue(motion.isSettled(open: true), "at rest inside a second and a half")

        let rest = motion.blob(toward: placement)
        XCTAssertEqual(rest.rect.minX, placement.target.minX, accuracy: 0.5)
        XCTAssertEqual(rest.rect.minY, placement.target.minY, accuracy: 0.5)
        XCTAssertEqual(rest.rect.width, placement.target.width, accuracy: 0.5)
        XCTAssertEqual(rest.cornerRadius, GlassPillMenuGeometry.cornerRadius, accuracy: 0.1)
        XCTAssertFalse(rest.reveal.carrying, "at rest the row draws its own icon")
        for row in 0..<3 { XCTAssertEqual(rest.reveal.rowOpacity(row, of: 3), 1, accuracy: 0.01) }
    }

    func testMenuContentIsNeverStretchedAndStaysInsideTheDrop() {
        let placement = samplePlacement(.model)
        var motion = GlassPillMotion()
        var frames: [GlassPillBlob] = []
        for _ in 0..<90 { motion.advance(open: true, dt: 1.0 / 60); frames.append(motion.blob(toward: placement)) }
        for _ in 0..<60 { motion.advance(open: false, dt: 1.0 / 60); frames.append(motion.blob(toward: placement)) }
        for blob in frames {
            let target = blob.placement.target
            let scale = GlassPillMenuHost<EmptyView>.contentScale(rect: blob.rect, target: target)
            XCTAssertGreaterThanOrEqual(scale, GlassPillMenuHost<EmptyView>.minScale)
            XCTAssertLessThanOrEqual(scale, 1, "rows never grow past their own size")
            // The window the rows are seen through is exactly the drop's body.
            let window = GlassPillMenuHost<EmptyView>.window(rect: blob.rect, target: target)
            let origin = CGPoint(x: target.minX, y: blob.rect.maxY - target.height)
            XCTAssertEqual(window.offsetBy(dx: origin.x, dy: origin.y).minX, blob.rect.minX, accuracy: 0.001)
            XCTAssertEqual(window.offsetBy(dx: origin.x, dy: origin.y).maxY, blob.rect.maxY, accuracy: 0.001)
            XCTAssertEqual(window.size.width, blob.rect.width, accuracy: 0.001)
            XCTAssertEqual(window.size.height, blob.rect.height, accuracy: 0.001)
        }

        // At rest: full size, sharp, and laid out exactly where the menu sits.
        let rest = GlassPillBlob.settled(placement)
        XCTAssertEqual(GlassPillMenuHost<EmptyView>.contentScale(rect: rest.rect, target: placement.target), 1)
        XCTAssertEqual(GlassPillMenuHost<EmptyView>.contentBlur(opacity: 1), 0)
        XCTAssertGreaterThan(GlassPillMenuHost<EmptyView>.contentBlur(opacity: 0.3), 0)
        XCTAssertEqual(rest.rect.minX, placement.target.minX, accuracy: 0.001)
        XCTAssertEqual(rest.rect.maxY - placement.target.height, placement.target.minY, accuracy: 0.001)
    }

    func testDropIsPulledBackInWithoutBouncing() {
        let placement = samplePlacement(.mic)
        var motion = GlassPillMotion()
        motion.snap(open: true)
        var lowest = 1.0
        var prevMinY = motion.blob(toward: placement).rect.minY
        for frame in 0..<60 {
            motion.advance(open: false, dt: 1.0 / 60)
            lowest = min(lowest, motion.rise.value, motion.spread.value)
            let blob = motion.blob(toward: placement)
            XCTAssertGreaterThanOrEqual(blob.rect.minY, prevMinY - 0.001, "frame \(frame): closes downward without kicking up")
            prevMinY = blob.rect.minY
            if frame == 3 {
                XCTAssertLessThan(motion.spread.value, motion.rise.value, "it narrows before it drops")
                let reveal = blob.reveal
                XCTAssertLessThan(reveal.rowOpacity(0, of: 3), 0.5, "the top row goes first")
                XCTAssertGreaterThan(reveal.rowOpacity(2, of: 3), reveal.rowOpacity(0, of: 3), "the row by the pill goes last")
                XCTAssertTrue(reveal.carrying, "and the icon rides the drop home")
            }
        }
        XCTAssertGreaterThan(lowest, -0.02, "absorbed, no rebound out of the pill")
        XCTAssertTrue(motion.isSettled(open: false))
    }

    func testSpringIsStableAtAnyFrameRate() {
        var slow = GlassPillSpring()
        var fast = GlassPillSpring()
        for _ in 0..<30 { slow.step(toward: 1, stiffness: 560, damping: 44, dt: 1.0 / 30) }
        for _ in 0..<120 { fast.step(toward: 1, stiffness: 560, damping: 44, dt: 1.0 / 120) }
        XCTAssertEqual(slow.value, 1, accuracy: 0.01)
        XCTAssertEqual(slow.value, fast.value, accuracy: 0.01)
    }

    func testHoveringAnotherPartSlidesTheSameDropAcross() {
        let hover = GlassPillHoverModel()
        let model = samplePlacement(.model)
        let mic = samplePlacement(.mic)
        hover.hover(.model, true)
        var time = 100.0
        for _ in 0..<60 { time += 1.0 / 60; _ = hover.frame(toward: model, at: time) }

        hover.hover(.model, false)
        hover.hover(.mic, true)
        XCTAssertEqual(hover.zone, .mic)
        time += 1.0 / 60
        let first = hover.frame(toward: mic, at: time)
        XCTAssertEqual(first.blob.rise, 1, accuracy: 0.05, "it stays out, it does not regrow")
        XCTAssertEqual(first.blob.rect.midX, model.target.midX, accuracy: 12, "and starts where it was")
        XCTAssertLessThan(first.contentOpacity, 0.1, "the new rows arrive after the old ones have started to go")
        for _ in 0..<60 { time += 1.0 / 60; _ = hover.frame(toward: mic, at: time) }
        let last = hover.frame(toward: mic, at: time)
        XCTAssertEqual(last.blob.rect.midX, mic.target.midX, accuracy: 0.5)
        XCTAssertEqual(last.contentOpacity, 1, accuracy: 0.01)
        // Asking twice for the same instant does not move time twice.
        XCTAssertEqual(hover.frame(toward: mic, at: time).blob, last.blob)
    }

    func testGlassPullsTogetherWithNoJumpInCurvature() {
        // The join leaves a surface with no curvature: it lifts as the
        // cube of how far inside the pull's reach the other surface is.
        let k = GlassPillLiquid.blend
        XCTAssertEqual(GlassPillLiquid.union(0, k, k), 0, "out of reach: the surface is where it was")
        XCTAssertEqual(GlassPillLiquid.union(0, 2 * k, k), 0)
        let pull = { (far: CGFloat) in -GlassPillLiquid.union(0, far, k) }
        XCTAssertEqual(pull(k - 2) / pull(k - 1), 8, accuracy: 0.001, "cubic")
        XCTAssertEqual(pull(0), k / 6, accuracy: 0.001)

        let pill = CGRect(x: 300, y: 200, width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let placement = samplePlacement(.waveform)
        let blob = GlassPillBlob(placement: placement, rise: 0.5, spread: 0.3)
        let outline = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, blob: blob)
        let body = blob.rect.offsetBy(dx: pill.minX, dy: pill.minY)
        XCTAssertLessThan(body.maxY, pill.maxY)
        XCTAssertGreaterThan(body.maxY, pill.minY, "still joined to the pill")
        // The inside corner where the drop leaves the pill is filled in.
        XCTAssertTrue(outline.contains(CGPoint(x: body.minX - 1, y: pill.minY - 1)))
        XCTAssertFalse(outline.contains(CGPoint(x: body.minX - 8, y: pill.minY - 8)))
        // Nothing grows past the shapes themselves.
        XCTAssertEqual(outline.boundingRect.maxY, pill.maxY, accuracy: 0.1)
        XCTAssertEqual(outline.boundingRect.minY, body.minY, accuracy: 0.1)
        XCTAssertEqual(outline.boundingRect.minX, pill.minX, accuracy: 0.1)
        XCTAssertEqual(outline.boundingRect.maxX, pill.maxX, accuracy: 0.1)
    }

    func testDropCornersEaseInLikeApplesAndStayRoundWhenSmall() {
        let menu = GlassPillCorner(radius: GlassPillMenuGeometry.cornerRadius, in: CGSize(width: 233, height: 88))
        XCTAssertEqual(menu.reach, GlassPillMenuGeometry.cornerRadius * (1 + GlassPillCorner.smoothing), accuracy: 0.001)
        // Leaving the flat, the edge lifts as u³ (curvature starts at zero),
        // not as u² the way a circular corner does.
        let lift = { (u: CGFloat) in menu.point(at: u).point.y }
        XCTAssertEqual(lift(0.8) / lift(0.4), 8, accuracy: 0.6)
        XCTAssertEqual(lift(0), 0)
        // Too small to ease: a plain round corner, so a dome is still a capsule.
        let dome = GlassPillCorner(radius: 30, in: CGSize(width: 40, height: 40))
        XCTAssertEqual(dome.reach, 20)
        let (p, t) = dome.point(at: 10)
        XCTAssertEqual(hypot(p.x - 0, p.y - 20), 20, accuracy: 0.05, "on the circle")
        XCTAssertEqual(t.dx * (p.x - 0) + t.dy * (p.y - 20), 0, accuracy: 0.05, "and tangent to it")
        // At rest the waist lands on the pill's flat top, clear of its cap.
        let pill = CGRect(x: 0, y: 0, width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let open = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, blob: .settled(samplePlacement(.model)))
        XCTAssertTrue(open.contains(CGPoint(x: 21, y: -0.3)), "the foot eases onto the flat")
        XCTAssertFalse(open.contains(CGPoint(x: 21, y: -1.5)))
        XCTAssertFalse(open.contains(CGPoint(x: 14, y: -0.1)), "and is gone before the cap")
        XCTAssertEqual(open.boundingRect.minX, -GlassPillMenuGeometry.overhang, accuracy: 0.05, "the menu is exactly its rectangle")
        XCTAssertEqual(open.boundingRect.maxY, pill.maxY, accuracy: 0.05, "and the pill exactly a pill")
    }

    func testModelMenuListsWhatIsOnThisMacAndAlwaysTheOneInUse() {
        let models = (1...8).map { (id: "m\($0)", name: "Model \($0)", isDownloaded: $0 != 2) }
        let listed = GlassPillModelOption.listed(models, activeID: "m8", vendor: { _ in .unknown })
        XCTAssertEqual(listed.count, GlassPillMenuGeometry.maxRows)
        XCTAssertFalse(listed.contains { $0.id == "m2" }, "not downloaded: switching would not be instant")
        XCTAssertEqual(listed.filter(\.isActive).map(\.id), ["m8"])
        // A model in use is listed even while it is still downloading.
        let fresh = GlassPillModelOption.listed(
            [(id: "a", name: "A", isDownloaded: false), (id: "b", name: "B", isDownloaded: true)],
            activeID: "a",
            vendor: { _ in .unknown }
        )
        XCTAssertEqual(fresh.map(\.id), ["a", "b"])
    }

    func testWordsBubbleIsAlwaysOneRowAndWiderThanThePillWhenLong() {
        let short = GlassPillMenuContent.words("Hold fn to talk", isHint: true).size
        XCTAssertEqual(short.height, GlassPillMetrics.height)
        XCTAssertLessThan(short.width, GlassPillMenuGeometry.width)
        XCTAssertFalse(GlassPillMenuContent.wordsOverflow("Hold fn to talk"))

        let longText = String(repeating: "ship the level meter then the glass pill ", count: 4)
        let long = GlassPillMenuContent.words(longText, isHint: false).size
        // Never a second row: exactly the pill's height, however much you say.
        XCTAssertEqual(long.height, GlassPillMetrics.height)
        XCTAssertEqual(long.width, GlassPillMenuContent.wordsMaxWidth)
        XCTAssertTrue(GlassPillMenuContent.wordsOverflow(longText))
        // Past the 144 pt pill on both sides, but no wider than ~270.
        XCTAssertGreaterThan(long.width, GlassPillMetrics.listeningWidth + 2 * GlassPillMetrics.disc)
        XCTAssertLessThanOrEqual(long.width, 280)
        XCTAssertGreaterThanOrEqual(long.width, 260)
    }

    func testWordsBubbleGrowsInStepsAndSitsCentredOverThePill() {
        var last: CGFloat = 0
        var text = ""
        for word in ["so", "the", "plan", "for", "today", "is", "to", "ship", "it", "and", "then", "rest"] {
            text += (text.isEmpty ? "" : " ") + word
            let size = GlassPillMenuContent.wordsSize(text)
            XCTAssertEqual(size.height, GlassPillMetrics.height)
            XCTAssertGreaterThanOrEqual(size.width, last, "never shrinks while you add words")
            if size.width < GlassPillMenuContent.wordsMaxWidth {
                XCTAssertEqual(size.width.truncatingRemainder(dividingBy: GlassPillMetrics.gap), 0, accuracy: 0.001)
            }
            last = size.width
        }
        let pill = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let geometry = GlassPillMenuGeometry(
            zone: .waveform,
            pillSize: pill,
            menuSize: GlassPillMenuContent.wordsSize(String(repeating: "word ", count: 80))
        )
        let rect = geometry.menuRect
        XCTAssertEqual(rect.midX, pill.width / 2, accuracy: 0.001)
        XCTAssertLessThan(rect.minX, 0, "reaches past the pill's left end")
        XCTAssertGreaterThan(rect.maxX, pill.width, "and past its right end")
        XCTAssertEqual(-rect.minX, rect.maxX - pill.width, accuracy: 0.001)
    }

    func testWordsBubbleStaysCentredOverWiderLockedPill() {
        let shortSize = GlassPillMenuContent.wordsSize("Hold fn to talk")
        let longSize = GlassPillMenuContent.wordsSize(String(repeating: "word ", count: 80))

        for pillWidth: CGFloat in [177.5, 184, 89] {
            let pillSize = CGSize(width: pillWidth, height: GlassPillMetrics.height)
            for menuSize in [shortSize, longSize] {
                for centred in [false, true] {
                    let geometry = GlassPillMenuGeometry(
                        zone: .waveform,
                        pillSize: pillSize,
                        menuSize: menuSize,
                        centred: centred
                    )
                    XCTAssertEqual(geometry.anchor.midX, pillWidth / 2, accuracy: 0.001)
                    let rect = geometry.menuRect
                    XCTAssertEqual(rect.midX, pillWidth / 2, accuracy: 0.001)
                    if menuSize.width > pillWidth {
                        XCTAssertLessThan(rect.minX, 0)
                        XCTAssertGreaterThan(rect.maxX, pillWidth)
                        XCTAssertEqual(-rect.minX, rect.maxX - pillWidth, accuracy: 0.001)
                    } else {
                        XCTAssertGreaterThanOrEqual(rect.minX, 0)
                        XCTAssertLessThanOrEqual(rect.maxX, pillWidth)
                        XCTAssertEqual(rect.minX, pillWidth - rect.maxX, accuracy: 0.001)
                    }
                }
            }

            let lockedPillRect = CGRect(x: 211.5, y: 164, width: pillWidth, height: GlassPillMetrics.height)
            let outlineGeometry = GlassPillMenuGeometry(
                zone: .waveform,
                pillSize: lockedPillRect.size,
                menuSize: longSize,
                centred: true
            )
            let outline = GlassPillGooShape.outline(
                pill: lockedPillRect,
                cornerRadius: GlassPillMetrics.cornerRadius,
                menu: outlineGeometry,
                progress: 1
            )
            XCTAssertEqual(outline.boundingRect.midX, lockedPillRect.midX, accuracy: 0.5)
        }
    }

    func testStreamingTailKeepsTheNewestWholeWordsWithoutAnEllipsis() {
        let said = (1...200).map { "word\($0)" }.joined(separator: "  ")
        let tail = BottomDictationPill.streamingTail(said)
        XCTAssertFalse(tail.contains("\u{2026}"))
        XCTAssertFalse(tail.contains("..."))
        XCTAssertTrue(tail.hasSuffix("word200"))
        XCTAssertFalse(tail.contains("  "))
        XCTAssertLessThanOrEqual(
            GlassPillMenuContent.wordsTextWidth(tail),
            2 * GlassPillMenuContent.wordsMaxWidth
        )
        XCTAssertTrue(tail.split(separator: " ").allSatisfy { $0.hasPrefix("word") }, "only whole words")
        XCTAssertEqual(BottomDictationPill.streamingTail("  hello   there "), "hello there")
        let giant = String(repeating: "x", count: 600)
        let giantTail = BottomDictationPill.streamingTail(giant)
        XCTAssertFalse(giantTail.isEmpty)
        XCTAssertLessThanOrEqual(GlassPillMenuContent.wordsTextWidth(giantTail), 2 * GlassPillMenuContent.wordsMaxWidth)
    }

    func testWordsGlideByTheWidthOfWhatWasAdded() {
        XCTAssertEqual(GlassPillWordsStream.appendedWidth(from: "", to: "hello"), 0)
        XCTAssertEqual(GlassPillWordsStream.appendedWidth(from: "hello", to: "hello"), 0)
        let added = GlassPillWordsStream.appendedWidth(from: "hello there", to: "hello there friend")
        XCTAssertEqual(
            added,
            GlassPillMenuContent.wordsTextWidth("hello there friend") - GlassPillMenuContent.wordsTextWidth("hello there"),
            accuracy: 0.001
        )
        // The start was trimmed away: still glides by the new words only.
        let trimmed = GlassPillWordsStream.appendedWidth(from: "one two three four", to: "three four five")
        XCTAssertEqual(trimmed, GlassPillMenuContent.wordsTextWidth(" five"), accuracy: 0.001)
        // A rewrite settles in place.
        XCTAssertEqual(GlassPillWordsStream.appendedWidth(from: "red car", to: "blue bus"), 0)
    }

    func testWordsDissolveAtBothEdgesOnlyWhenTheyOverflow() {
        XCTAssertEqual(GlassPillMenuContent.wordsTrailingFeather, GlassPillMetrics.disc)
        let width = GlassPillMenuContent.wordsMaxWidth
        let trailStop = 1 - GlassPillMenuContent.wordsTrailingFeather / width
        let sharp = GlassPillWordsStream.edgeStops(width: width, sharp: true)
        let soft = GlassPillWordsStream.edgeStops(width: width, sharp: false)
        XCTAssertEqual(sharp.first?.opacity, 0, "clear at the left edge")
        XCTAssertEqual(sharp.last?.opacity, 0, "clear at the right edge")
        // Crisp from just inside the left feather to just inside the right one.
        let crisp = sharp.filter { $0.opacity == 1 }.map(\.location)
        XCTAssertLessThan(crisp.min() ?? 1, 0.15)
        XCTAssertGreaterThan(crisp.max() ?? 0, 0.9)
        XCTAssertEqual(sharp.first { abs($0.location - trailStop) < 0.0001 }?.opacity, 1, "newest word at rest is crisp")
        XCTAssertEqual(soft.first { abs($0.location - trailStop) < 0.0001 }?.opacity, 0, "no blur on settled newest word")
        XCTAssertEqual(soft.filter { $0.location > trailStop }.map(\.opacity).max() ?? 0, 0.8, accuracy: 0.001, "soft blur peaks at 0.8 in right feather")
        XCTAssertTrue(soft.contains { $0.opacity > 0.5 && $0.location < 0.15 }, "blur peaks near the left edge")
        XCTAssertTrue(soft.contains { $0.opacity > 0.5 && $0.location > 0.9 }, "and near the right edge")
        XCTAssertEqual(soft.first?.opacity, 0)
        XCTAssertEqual(soft.last?.opacity, 0)
        for stops in [sharp, soft] {
            XCTAssertEqual(stops.map(\.location), stops.map(\.location).sorted())
        }
    }

    func testWordsStreamByThemselvesOnlyWhenShowWordsIsOn() {
        XCTAssertEqual(
            BottomDictationPill.glassRestingZone(
                isGlass: true, liveTranscriptPreviewEnabled: true, rowKind: .listening, liveText: "hello there"
            ),
            .waveform
        )
        XCTAssertNil(
            BottomDictationPill.glassRestingZone(
                isGlass: true, liveTranscriptPreviewEnabled: false, rowKind: .listening, liveText: "hello there"
            ),
            "off: the pill stays quiet while you speak"
        )
        XCTAssertNil(BottomDictationPill.glassRestingZone(
            isGlass: true, liveTranscriptPreviewEnabled: true, rowKind: .listening, liveText: "  "
        ))
        XCTAssertNil(BottomDictationPill.glassRestingZone(
            isGlass: true, liveTranscriptPreviewEnabled: true, rowKind: .listening, liveText: nil
        ))
        XCTAssertNil(BottomDictationPill.glassRestingZone(
            isGlass: true, liveTranscriptPreviewEnabled: true, rowKind: .working, liveText: "hello"
        ))
        XCTAssertNil(BottomDictationPill.glassRestingZone(
            isGlass: true, liveTranscriptPreviewEnabled: true, rowKind: .issue, liveText: "hello"
        ), "a problem's fix takes priority")
        XCTAssertNil(BottomDictationPill.glassRestingZone(
            isGlass: false, liveTranscriptPreviewEnabled: true, rowKind: .listening, liveText: "hello"
        ))
        XCTAssertNil(BottomDictationPill.glassRestingZone(
            isGlass: true, liveTranscriptPreviewEnabled: true, rowKind: .listening, showsCard: true, liveText: "hello"
        ))
    }

    func testRestingWordsOpenByThemselvesAndHoverSlidesAwayAndBack() async throws {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.setResting(.waveform)
        XCTAssertTrue(hover.isOpen, "words come out without a hover")
        XCTAssertEqual(hover.zone, .waveform)

        // Hovering the model disc slides the same drop to the models.
        hover.hover(.model, true)
        XCTAssertEqual(hover.zone, .model)
        XCTAssertTrue(hover.isOpen)

        // Leaving: back to the words, not into the pill.
        hover.hover(.model, false)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertTrue(hover.isOpen)
        XCTAssertEqual(hover.zone, .waveform)

        // The mic too.
        hover.hover(.mic, true)
        XCTAssertEqual(hover.zone, .mic)
        hover.close()
        XCTAssertEqual(hover.zone, .waveform, "a pick goes back to the words")
        XCTAssertTrue(hover.isOpen)

        // Hovering the words themselves and leaving keeps them out.
        hover.hover(.waveform, true)
        hover.hover(.waveform, false)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertTrue(hover.isOpen)
        XCTAssertEqual(hover.zone, .waveform)

        // You stop talking: the words go back in.
        hover.setResting(nil)
        XCTAssertFalse(hover.isOpen)
    }

    func testRestingWordsWaitForAHoveredMenu() async throws {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.hover(.mic, true)
        hover.setResting(.waveform)
        XCTAssertEqual(hover.zone, .mic, "the menu under the pointer stays")
        hover.hover(.mic, false)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertEqual(hover.zone, .waveform)
        XCTAssertTrue(hover.isOpen)
        hover.close(immediately: true)
        XCTAssertNil(hover.zone)
    }

    func testWithoutRestingWordsHoverStillClosesAfterABeat() async throws {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.setResting(nil)
        XCTAssertFalse(hover.isOpen, "nothing comes out by itself")
        hover.hover(.waveform, true)
        XCTAssertTrue(hover.isOpen)
        hover.hover(.waveform, false)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertFalse(hover.isOpen)
    }

    func testResizingKeepsTheWordsSteady() {
        var motion = GlassPillMotion()
        motion.snap(open: true)
        let old = GlassPillMenuPlacement(
            anchor: CGRect(x: 30, y: 6, width: 84, height: 21),
            target: CGRect(x: 20, y: -47, width: 104, height: 34)
        )
        motion.resize(from: old)
        XCTAssertTrue(motion.resizing)
        XCTAssertEqual(motion.slideOpacity, 1, "words never dissolve while the bubble widens")
        XCTAssertEqual(motion.outgoingOpacity, 0)
        let wider = GlassPillMenuPlacement(
            anchor: old.anchor,
            target: CGRect(x: 0, y: -47, width: 144, height: 34)
        )
        XCTAssertTrue(motion.blob(toward: wider).steady)
        for _ in 0..<120 { motion.advance(open: true, dt: 1.0 / 60) }
        XCTAssertFalse(motion.resizing)
        XCTAssertFalse(motion.blob(toward: wider).steady)
        motion.retarget(from: wider)
        XCTAssertFalse(motion.resizing, "a slide to another menu still dissolves")
    }

    func testMenusOpenAtOnceAndCloseAfterABeat() async throws {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        hover.hover(.model, true)
        XCTAssertEqual(hover.zone, .model)
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(hover.isOpen, "no open delay")

        // Crossing from the disc into the menu keeps it open.
        hover.hover(.model, false)
        hover.hoverMenu(true)
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(80))
        XCTAssertTrue(hover.isOpen)

        hover.hoverMenu(false)
        XCTAssertTrue(hover.isOpen, "still open during the grace beat")
        try await Task.sleep(for: GlassPillHoverModel.closeGrace + .milliseconds(120))
        XCTAssertFalse(hover.isOpen)

        hover.hover(.mic, true)
        XCTAssertEqual(hover.zone, .mic)
        hover.close(immediately: true)
        XCTAssertNil(hover.zone)
    }

    func testModelTooltipNamesTheModelThenItsMaker() {
        XCTAssertEqual(
            BottomDictationPill.glassModelTooltip(modelName: "Parakeet v3", vendor: .nvidia),
            "Parakeet v3 · NVIDIA"
        )
        XCTAssertEqual(
            BottomDictationPill.glassModelTooltip(modelName: "Cohere Transcribe", vendor: .cohere),
            "Cohere Transcribe"
        )
        XCTAssertEqual(BottomDictationPill.glassModelTooltip(modelName: nil, vendor: .qwen), "Qwen")
        XCTAssertNil(BottomDictationPill.glassModelTooltip(modelName: " ", vendor: .unknown))
    }

    func testBarsRestInSilenceAndRiseHighestInTheMiddle() {
        var model = GlassPillWaveformModel()
        for frame in 0..<120 {
            model.step(mode: .live, level: 0, time: Double(frame) / 60, steady: false)
        }
        XCTAssertTrue(model.heights.allSatisfy { abs($0 - GlassPillMetrics.barRest) < 0.01 })

        // Steady (Reduce Motion) takes the wobble out, so the shape is exact.
        let middle = GlassPillWaveformModel.liveTarget(index: 7, level: 1, time: 3, steady: true)
        let edge = GlassPillWaveformModel.liveTarget(index: 0, level: 1, time: 3, steady: true)
        XCTAssertGreaterThan(middle, edge + 4)
        XCTAssertEqual(
            GlassPillWaveformModel.liveTarget(index: 3, level: 1, time: 3, steady: true),
            GlassPillWaveformModel.liveTarget(index: 11, level: 1, time: 3, steady: true),
            accuracy: 0.001
        )
    }

    func testBarsFollowLoudnessAndStayInsideThePill() {
        var model = GlassPillWaveformModel()
        var peak: CGFloat = 0
        for frame in 0..<240 {
            model.step(mode: .live, level: 1, time: Double(frame) / 60, steady: false)
            peak = max(peak, model.heights.max() ?? 0)
            XCTAssertTrue(model.heights.allSatisfy { $0 <= GlassPillMetrics.barMax + 0.001 })
            XCTAssertTrue(model.heights.allSatisfy { $0 >= GlassPillMetrics.barRest - 0.001 })
        }
        XCTAssertGreaterThan(peak, 14, "a loud voice should push the middle bars near the top")
        XCTAssertLessThanOrEqual(GlassPillMetrics.barMax, GlassPillMetrics.disc)

        // Bars jump up faster than they settle.
        var rising = GlassPillWaveformModel()
        rising.step(mode: .live, level: 1, time: 0, steady: true)
        rising.step(mode: .live, level: 1, time: 1.0 / 60, steady: true)
        let up = rising.heights[7] - GlassPillMetrics.barRest
        var falling = rising
        falling.step(mode: .live, level: 0, time: 2.0 / 60, steady: true)
        let down = rising.heights[7] - falling.heights[7]
        XCTAssertGreaterThan(up, down)
    }

    func testWorkingBarsStayAtRestAndSweep() {
        var model = GlassPillWaveformModel()
        for frame in 0..<60 {
            model.step(mode: .working, level: 1, time: Double(frame) / 60, steady: false)
        }
        XCTAssertTrue(model.heights.allSatisfy { abs($0 - GlassPillMetrics.barRest) < 0.01 })
        XCTAssertGreaterThan((model.opacities.max() ?? 0) - (model.opacities.min() ?? 0), 0.3)

        var steady = GlassPillWaveformModel()
        steady.step(mode: .working, level: 0, time: 1, steady: true)
        XCTAssertEqual(Set(steady.opacities).count, 1, "Reduce Motion: no sweep")
    }

    func testGlassDrawsItsOwnRowOnlyForSimpleStates() {
        typealias Pill = BottomDictationPill
        XCTAssertEqual(Pill.glassRowKind(for: .recording(mode: .dictation, level: 0, elapsed: 0), activity: nil), .listening)
        XCTAssertEqual(Pill.glassRowKind(for: .command(stage: .listening(level: 0, elapsed: 0)), activity: nil), .listening)
        XCTAssertEqual(Pill.glassRowKind(for: .processing(progress: 0, stage: "Transcribing"), activity: nil), .working)
        XCTAssertEqual(Pill.glassRowKind(for: .command(stage: .thinking(status: "Working")), activity: nil), .working)
        XCTAssertEqual(Pill.glassRowKind(for: .done(text: "Pasted"), activity: nil), .done)
        // A problem keeps the pill's shape: hazard in the right disc, fix in a drop.
        XCTAssertEqual(Pill.glassRowKind(for: .error(message: "No microphone", subtype: .microphone), activity: nil), .issue)
        XCTAssertNil(Pill.glassRowKind(for: .idle, activity: nil))
    }

    func testOnlyWordlessLayoutsMoveCommandDetailAboveThePill() {
        XCTAssertTrue(BottomPillLayout.glass.hidesCommandThinkingDetail)
        XCTAssertTrue(BottomPillLayout.minimal.hidesCommandThinkingDetail)
        XCTAssertFalse(BottomPillLayout.classic.hidesCommandThinkingDetail)
        XCTAssertFalse(BottomPillLayout.compact.hidesCommandThinkingDetail)
    }
    func testMenuContentArrivesWithTheDrop() {
        var motion = GlassPillMotion()
        let placement = samplePlacement(.model)
        let pillTop: CGFloat = 0
        var sawAbovePill = false
        var lastBottomRow: CGFloat = 0
        for _ in 0..<60 {
            motion.advance(open: true, dt: 1.0 / 60)
            let blob = motion.blob(toward: placement)
            let reveal = blob.reveal
            if blob.rect.minY < pillTop - 2, !blob.isAtRest {
                sawAbovePill = true
                // The carried icon is in it from the first frame it shows.
                XCTAssertTrue(reveal.carrying, "never an empty slab")
                if blob.rise > 0.15 { XCTAssertEqual(reveal.carriedOpacity, 1, accuracy: 0.001) }
            }
            // Rows fill from the pill upward.
            XCTAssertGreaterThanOrEqual(reveal.rowOpacity(2, of: 3) + 1e-6, reveal.rowOpacity(1, of: 3))
            XCTAssertGreaterThanOrEqual(reveal.rowOpacity(1, of: 3) + 1e-6, reveal.rowOpacity(0, of: 3))
            lastBottomRow = max(lastBottomRow, reveal.rowOpacity(2, of: 3))
        }
        XCTAssertTrue(sawAbovePill)
        XCTAssertEqual(lastBottomRow, 1, accuracy: 0.001)
    }

    func testCarriedIconTravelsStraightUpInsideTheDropAndLandsInItsRow() {
        // Each menu's icon column is exactly above the part it grew from:
        // the model menu's above the left disc, the mic menu's (mirrored)
        // above the right one.
        let pill = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let size = CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: 3))
        let slot = GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowInset + GlassPillMetrics.disc / 2
        for zone in [GlassPillZone.model, .mic] {
            let geometry = GlassPillMenuGeometry(zone: zone, pillSize: pill, menuSize: size)
            let discCentre = zone == .model
                ? GlassPillMetrics.inset + GlassPillMetrics.disc / 2
                : pill.width - GlassPillMetrics.inset - GlassPillMetrics.disc / 2
            XCTAssertEqual(geometry.anchor.midX, discCentre, accuracy: 0.001)
            XCTAssertEqual(geometry.anchor.midY, pill.height / 2, accuracy: 0.001)
            let rowX = zone == .model ? slot : size.width - slot
            XCTAssertEqual(geometry.menuRect.minX + rowX, discCentre, accuracy: 0.001, "\(zone): icon column over its disc")

            // Out and back: the icon is on that one vertical line at every
            // frame, inside the drop with room to spare, and ends in its row.
            let placement = GlassPillMenuPlacement(geometry)
            for rowIndex in 0..<3 {
                let row = CGPoint(
                    x: rowX,
                    y: GlassPillMenuGeometry.padding + (CGFloat(rowIndex) + 0.5) * GlassPillMenuGeometry.rowHeight
                )
                var motion = GlassPillMotion()
                var lastY = CGFloat.greatestFiniteMagnitude
                for frame in 0..<140 {
                    motion.advance(open: frame < 80, dt: 1.0 / 60)
                    let blob = motion.blob(toward: placement)
                    let reveal = blob.reveal
                    guard reveal.carrying else { continue }
                    let seen = reveal.carriedPoint(row: row)
                    // In the pill's coordinates.
                    let x = placement.target.minX + seen.x
                    let y = blob.rect.maxY - placement.target.height + seen.y
                    XCTAssertEqual(x, discCentre, accuracy: 0.001, "\(zone) frame \(frame): straight up")
                    let half = GlassPillMetrics.glyph / 2
                    XCTAssertGreaterThanOrEqual(y - blob.rect.minY, half + 3.5, "frame \(frame): clear of the top edge")
                    XCTAssertGreaterThanOrEqual(blob.rect.maxY - y, half + 3.5, "frame \(frame): clear of the bottom edge")
                    XCTAssertGreaterThanOrEqual(x - blob.rect.minX, half + 2, "frame \(frame): clear of the left edge")
                    XCTAssertGreaterThanOrEqual(blob.rect.maxX - x, half + 2, "frame \(frame): clear of the right edge")
                    // (The elastic catch at the top lets the drop settle back by ~2 pt.)
                    if frame < 80 { XCTAssertLessThanOrEqual(y, lastY + 1.2, "frame \(frame): only ever upward on the way out") }
                    lastY = frame < 79 ? y : .greatestFiniteMagnitude
                    // Drawn inside the scaled rows, it is seen where it should be.
                    let drawn = reveal.carriedCentre(row: row)
                    XCTAssertEqual(reveal.drop.midX + (drawn.x - reveal.drop.midX) * reveal.scale, seen.x, accuracy: 0.001)
                    XCTAssertEqual(reveal.drop.maxY + (drawn.y - reveal.drop.maxY) * reveal.scale, seen.y, accuracy: 0.001)
                }
            }

            // It starts on the pill's own glyph, to the hundredth of a point,
            // and at that glyph's size.
            let start = GlassPillBlob(placement: placement, rise: 0, spread: 0).reveal
            let first = start.carriedPoint(row: CGPoint(x: rowX, y: 18))
            XCTAssertEqual(placement.target.minX + first.x, geometry.anchor.midX, accuracy: 0.01)
            XCTAssertEqual(geometry.anchor.maxY - placement.target.height + first.y, geometry.anchor.midY, accuracy: 0.01)
            XCTAssertEqual(start.carriedScale(from: 15.0 / 13.0), 15.0 / 13.0, accuracy: 0.001)
            // And is exactly in its row before the row takes it over.
            let landed = GlassPillBlob(placement: placement, rise: 1, spread: GlassPillMenuReveal.landing).reveal
            XCTAssertEqual(landed.carriedPoint(row: CGPoint(x: rowX, y: 44)).x, rowX, accuracy: 0.001)
            XCTAssertEqual(landed.carriedScale(from: 15.0 / 13.0), 1, accuracy: 0.001)
            let rest = GlassPillBlob.settled(placement).reveal
            XCTAssertEqual(GlassPillMenuReveal(spread: 1, carrying: true, drop: rest.drop, size: size, source: rest.source, corner: 13)
                .carriedPoint(row: CGPoint(x: rowX, y: 44)).y, 44, accuracy: 0.001)
        }
    }

    func testThereIsOnlyEverOneOfTheIconInFlight() {
        let placement = samplePlacement(.mic)
        var motion = GlassPillMotion()
        var sawEmptyPill = false
        for frame in 0..<160 {
            motion.advance(open: frame < 90, dt: 1.0 / 60)
            let reveal = motion.blob(toward: placement).reveal
            if !reveal.carrying {
                XCTAssertEqual(reveal.sourceOpacity, 1, "at rest the pill has its glyph and the row its own")
                XCTAssertEqual(reveal.carriedOpacity, 0)
                continue
            }
            let handingOver = reveal.rise < GlassPillMenuReveal.handover
            let refilling = reveal.carriedProgress > GlassPillMenuReveal.refill.lowerBound
            if !handingOver, !refilling {
                XCTAssertEqual(reveal.sourceOpacity, 0, accuracy: 0.001, "frame \(frame): the pill's glyph is the one in flight")
                XCTAssertEqual(reveal.carriedOpacity, 1, accuracy: 0.001)
                sawEmptyPill = true
            }
            if handingOver {
                // The same glyph in the same place (it has moved under 2.5 pt),
                // one dissolving into the other.
                XCTAssertEqual(reveal.sourceOpacity + reveal.carriedOpacity, 1, accuracy: 0.001)
            }
        }
        XCTAssertTrue(sawEmptyPill)
        // Nor does it cross another row's icon: a row it passes through
        // shows its icon only once the carried one is clear of it.
        var crossing = GlassPillMotion()
        for frame in 0..<140 {
            crossing.advance(open: frame < 80, dt: 1.0 / 60)
            let reveal = crossing.blob(toward: placement).reveal
            guard reveal.carrying else {
                XCTAssertEqual(reveal.iconOpacity(row: 2, active: 0), 1)
                XCTAssertEqual(reveal.iconOpacity(row: 0, active: 0), 1, "at rest the row draws its own")
                continue
            }
            XCTAssertEqual(reveal.iconOpacity(row: 0, active: 0), 0, "the carried one stands in for its row's")
            XCTAssertEqual(reveal.iconOpacity(row: 0, active: 1), 1, "rows beyond its own are never crossed")
            let carried = reveal.carriedPoint(row: CGPoint(x: reveal.source.x, y: 18)).y
            for row in 1...2 where reveal.iconOpacity(row: row, active: 0) > 0.02 {
                let centre = GlassPillMenuGeometry.padding + (CGFloat(row) + 0.5) * GlassPillMenuGeometry.rowHeight
                XCTAssertGreaterThanOrEqual(centre - carried, GlassPillMetrics.glyph, "frame \(frame): row \(row)'s icon under the carried one")
            }
        }
        // Closed again: the pill's glyph is whole.
        XCTAssertEqual(motion.blob(toward: placement).reveal.sourceOpacity, 1, accuracy: 0.01)

        // A glyph the pill does not show (the lock is there): the pill keeps
        // its own, and the mic appears once it is clear of it.
        var other = GlassPillBlob(placement: placement, rise: 0.1, spread: 0.05).reveal
        other.carriesSource = false
        XCTAssertEqual(other.sourceOpacity, 1)
        XCTAssertEqual(other.carriedOpacity, 0)

        let hover = GlassPillHoverModel()
        hover.hover(.mic, true)
        var time = 10.0
        for _ in 0..<4 { time += 1.0 / 60; _ = hover.frame(toward: placement, at: time) }
        XCTAssertLessThan(hover.sourceOpacity(for: .mic), 0.05)
        XCTAssertEqual(hover.sourceOpacity(for: .model), 1, "another part's glyph is not touched")
        hover.keepsOwnGlyph = [.mic]
        XCTAssertEqual(hover.sourceOpacity(for: .mic), 1)
    }

    func testNothingInTheMenuIsCutByTheDropsEdge() {
        for zone in [GlassPillZone.model, .mic] {
            let placement = samplePlacement(zone)
            let count = 3
            var motion = GlassPillMotion()
            for frame in 0..<140 {
                motion.advance(open: frame < 80, dt: 1.0 / 60)
                let blob = motion.blob(toward: placement)
                let reveal = blob.reveal
                // A row shows only once its glyphs (12 pt type, about 9 pt
                // tall) are under the drop's top edge.
                for row in 0..<count where reveal.rowOpacity(row, of: count) > 0.02 {
                    let centre = GlassPillMenuGeometry.padding + (CGFloat(row) + 0.5) * GlassPillMenuGeometry.rowHeight
                    XCTAssertGreaterThanOrEqual(centre - 4.5, reveal.drop.minY - 1.6, "\(zone) frame \(frame) row \(row)")
                }
                // Names are fully uncovered only well inside the drop, and
                // gone before its edge, on the side that is still spreading.
                if reveal.isWiping {
                    if reveal.drop.minX > 0.05 {
                        XCTAssertEqual(reveal.wipeOpacity(at: reveal.drop.minX), 0, accuracy: 0.001)
                    }
                    if reveal.size.width - reveal.drop.maxX > 0.05 {
                        XCTAssertEqual(reveal.wipeOpacity(at: reveal.drop.maxX), 0, accuracy: 0.001)
                    }
                    XCTAssertGreaterThanOrEqual(reveal.wipe.clear.lowerBound, reveal.drop.minX)
                    XCTAssertLessThanOrEqual(reveal.wipe.clear.upperBound, reveal.drop.maxX)
                }
            }
            // At rest nothing is dimmed, blurred or moved.
            let rest = GlassPillBlob.settled(placement).reveal
            XCTAssertFalse(rest.isWiping)
            for x in stride(from: CGFloat(0), through: GlassPillMenuGeometry.width, by: 7) {
                XCTAssertEqual(rest.wipeOpacity(at: x), 1)
            }
            for row in 0..<count {
                XCTAssertEqual(rest.rowOpacity(row, of: count), 1)
                XCTAssertEqual(rest.rowBlur(row, of: count), 0)
                XCTAssertEqual(rest.rowOffset(row, of: count), 0)
            }
            XCTAssertEqual(rest.opacity(centreY: GlassPillMetrics.height / 2), 1, "a one-line bubble too")
        }
        // The far edge wipes softly; the edge by the icons barely moves.
        let half = GlassPillBlob(placement: samplePlacement(.model), rise: 1, spread: 0.5).reveal
        XCTAssertGreaterThan(half.wipe.clear.upperBound - half.wipe.full.upperBound, 20)
        XCTAssertLessThan(half.wipe.full.lowerBound - half.wipe.clear.lowerBound, 6)
        // The selected row is one of the rows: it is all there by the time
        // the drop is 95 % spread, not after.
        let late = GlassPillBlob(placement: samplePlacement(.model), rise: 1, spread: 0.95).reveal
        XCTAssertEqual(late.rowOpacity(0, of: 3), 1, accuracy: 0.001)
    }

    func testOutlineHasNoKinkAtAnyFrame() {
        let pillSize = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let pill = CGRect(origin: .zero, size: pillSize)
        func placement(_ zone: GlassPillZone, rows: Int) -> GlassPillMenuPlacement {
            GlassPillMenuPlacement(GlassPillMenuGeometry(
                zone: zone, pillSize: pillSize,
                menuSize: CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: rows))
            ))
        }
        let model = placement(.model, rows: 4), mic = placement(.mic, rows: 3)
        let words = placement(.waveform, rows: 1)
        var tightest = CGFloat.greatestFiniteMagnitude
        func check(_ blob: GlassPillBlob, _ what: String) {
            let path = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, blob: blob).cgPath
            let bend = Self.tightestBend(path)
            XCTAssertEqual(bend.loops, 1, "\(what): one outline, no holes, nothing pinched off")
            XCTAssertGreaterThan(bend.radius, 2.5, "\(what): a bend tighter than 2.5 pt at \(bend.at)")
            XCTAssertLessThan(bend.turn, 30, "\(what): a corner at \(bend.at)")
            tightest = min(tightest, bend.radius)
            // The pill's ends and underside are exactly the pill's.
            let box = path.boundingBoxOfPath
            XCTAssertEqual(box.maxY, pill.maxY, accuracy: 0.05, what)
            XCTAssertGreaterThanOrEqual(box.minX, min(pill.minX, blob.rect.minX) - 0.05, what)
            XCTAssertLessThanOrEqual(box.maxX, max(pill.maxX, blob.rect.maxX) + 0.05, what)
            XCTAssertTrue(path.contains(CGPoint(x: 0.3, y: 17)) && !path.contains(CGPoint(x: -0.3, y: 17)), what)
            XCTAssertTrue(path.contains(CGPoint(x: 143.7, y: 17)) && !path.contains(CGPoint(x: 144.3, y: 17)), what)
        }
        // Out, across to the mic, back in.
        var motion = GlassPillMotion()
        for frame in 0..<40 { motion.advance(open: true, dt: 1.0 / 60); check(motion.blob(toward: model), "open \(frame)") }
        motion.retarget(from: model)
        for frame in 0..<36 {
            motion.carrySlide(toward: mic)
            motion.advance(open: true, dt: 1.0 / 60)
            check(motion.blob(toward: mic), "slide \(frame)")
        }
        for frame in 0..<40 { motion.advance(open: false, dt: 1.0 / 60); check(motion.blob(toward: mic), "close \(frame)") }
        // Turned back part of the way out, then sent across while rising.
        motion = GlassPillMotion()
        for frame in 0..<5 { motion.advance(open: true, dt: 1.0 / 60); check(motion.blob(toward: model), "out \(frame)") }
        for frame in 0..<7 { motion.advance(open: false, dt: 1.0 / 60); check(motion.blob(toward: model), "turned back \(frame)") }
        for frame in 0..<5 { motion.advance(open: true, dt: 1.0 / 60); check(motion.blob(toward: model), "out again \(frame)") }
        motion.retarget(from: model)
        for frame in 0..<30 {
            motion.carrySlide(toward: mic)
            motion.advance(open: true, dt: 1.0 / 60)
            check(motion.blob(toward: mic), "across while rising \(frame)")
        }
        // The words bubble, from the middle of the pill.
        motion = GlassPillMotion()
        for frame in 0..<30 { motion.advance(open: true, dt: 1.0 / 60); check(motion.blob(toward: words), "words \(frame)") }
        XCTAssertGreaterThan(tightest, 2.5)

        // At rest the join is as round as the menu's padding or rounder
        // (4 pt and up), and the same on both sides of the neck.
        let rest = Self.tightestBend(GlassPillGooShape.outline(pill: pill, cornerRadius: 17, blob: .settled(model)).cgPath)
        XCTAssertGreaterThan(rest.radius, 3.8)
        // A drop that has not moved leaves the pill exactly a pill.
        let still = GlassPillGooShape.outline(pill: pill, cornerRadius: 17, blob: GlassPillBlob(placement: model, rise: 0.002, spread: 0)).cgPath
        XCTAssertEqual(still.boundingBoxOfPath.minY, 0, accuracy: 0.05)
        XCTAssertEqual(still.boundingBoxOfPath.height, pill.height, accuracy: 0.06)
    }

    func testSpringsKeepTheirPlaceAndSpeedWhenTurnedOrSentElsewhere() {
        // Snappy elastic open, non-rebounding close, crisp slide.
        for tuning in [GlassPillMotion.openRise, GlassPillMotion.openSpread, GlassPillMotion.closeRise,
                       GlassPillMotion.closeSpread, GlassPillMotion.slideAcross] {
            XCTAssertGreaterThanOrEqual(tuning.response, 0.12)
            XCTAssertLessThanOrEqual(tuning.response, 0.24)
            XCTAssertGreaterThanOrEqual(tuning.damping, 0.60)
            XCTAssertLessThanOrEqual(tuning.damping, 1)
        }
        XCTAssertLessThan(GlassPillMotion.openRise.damping, 0.8)
        XCTAssertLessThan(GlassPillMotion.openSpread.damping, 0.8)
        XCTAssertGreaterThanOrEqual(GlassPillMotion.closeRise.damping, 0.9)
        XCTAssertGreaterThanOrEqual(GlassPillMotion.closeSpread.damping, 0.9)
        // Turned back about 45 % of the way out: no jump in place or speed.
        var motion = GlassPillMotion()
        for _ in 0..<2 { motion.advance(open: true, dt: 1.0 / 60) }
        XCTAssertEqual(motion.rise.value, 0.45, accuracy: 0.15)
        let before = motion
        motion.advance(open: false, dt: 1.0 / 1000)
        XCTAssertEqual(motion.rise.value, before.rise.value + before.rise.velocity / 1000, accuracy: 0.012, "no jump in place")
        XCTAssertEqual(motion.rise.velocity, before.rise.velocity, accuracy: 2.5, "nor in speed: it is still going up")
        XCTAssertGreaterThan(motion.rise.velocity, 0)
        var peak = motion.rise.value
        for _ in 0..<60 { motion.advance(open: false, dt: 1.0 / 60); peak = max(peak, motion.rise.value) }
        XCTAssertGreaterThan(peak, before.rise.value, "it coasts past where it was turned")
        XCTAssertTrue(motion.isSettled(open: false))
        // Out again from part way back: same again.
        for _ in 0..<60 { motion.advance(open: true, dt: 1.0 / 60) }
        XCTAssertTrue(motion.isSettled(open: true))

        // Sent to another part mid-slide: it carries on from where it is,
        // at the speed it had.
        let model = samplePlacement(.model), mic = samplePlacement(.mic)
        motion.retarget(from: model)
        motion.carrySlide(toward: mic)
        XCTAssertEqual(motion.slide.velocity, 0, "from rest: no speed to carry")
        for _ in 0..<6 { motion.carrySlide(toward: mic); motion.advance(open: true, dt: 1.0 / 60) }
        let midway = motion.placement(toward: mic)
        let speed = motion.slide.velocity * Double(mic.target.midX - model.target.midX)
        XCTAssertLessThan(speed, -100, "sliding left, toward the mic's menu")
        motion.retarget(from: mic)
        motion.carrySlide(toward: model)
        XCTAssertEqual(motion.placement(toward: model), midway, "no jump in place")
        let carried = motion.slide.velocity * Double(model.target.midX - midway.target.midX)
        XCTAssertEqual(carried, speed, accuracy: 1, "nor in speed (pt a second)")
        for _ in 0..<90 { motion.carrySlide(toward: model); motion.advance(open: true, dt: 1.0 / 60) }
        XCTAssertNil(motion.slideFrom)
        XCTAssertEqual(motion.blob(toward: model).rect.midX, model.target.midX, accuracy: 0.5)

        // The hover model slides from wherever the drop is, even early in
        // its rise, instead of starting a second drop.
        let hover = GlassPillHoverModel()
        hover.hover(.model, true)
        hover.showing(.words("model rows", isHint: false))
        var time = 50.0
        for _ in 0..<3 { time += 1.0 / 60; _ = hover.frame(toward: model, at: time) }
        let rising = hover.frame(toward: model, at: time).blob
        XCTAssertLessThan(rising.rise, 0.6)
        hover.hover(.mic, true)
        XCTAssertNotNil(hover.outgoing, "the menu it leaves is kept to dissolve out")
        time += 1.0 / 60
        let next = hover.frame(toward: mic, at: time)
        XCTAssertGreaterThan(next.blob.rise, rising.rise, "it keeps rising")
        // (Its middle also moves because it is still spreading.)
        XCTAssertEqual(next.blob.rect.midX, rising.rect.midX, accuracy: 24, "from where it was")
        XCTAssertEqual(next.blob.placement.anchor.midX, model.anchor.midX, accuracy: 20, "one frame on, still by the disc it left")
        XCTAssertGreaterThan(next.outgoingOpacity, 0.6)
        XCTAssertLessThan(next.contentOpacity, 0.1)
        for _ in 0..<80 { time += 1.0 / 60; _ = hover.frame(toward: mic, at: time) }
        XCTAssertNil(hover.outgoing)
        XCTAssertEqual(hover.frame(toward: mic, at: time).outgoingOpacity, 0)
    }

    func testDropStartsMovingOnFirstRealFrameAndPausesWhenSettled() async throws {
        let hover = GlassPillHoverModel()
        let model = samplePlacement(.model)
        hover.open(.model)
        XCTAssertTrue(hover.isAnimating)
        var time = Date.timeIntervalSinceReferenceDate + 0.012
        let first = hover.frame(toward: model, at: time)
        XCTAssertGreaterThan(first.blob.rise, 0, "starts moving on frame 0 with no dead delay")
        for _ in 0..<45 {
            time += 1.0 / 60
            _ = hover.frame(toward: model, at: time)
        }
        for _ in 0..<20 where hover.isAnimating {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(hover.isAnimating, "idle TimelineView pauses once open drop settles")

        hover.close()
        XCTAssertTrue(hover.isAnimating)
        time = Date.timeIntervalSinceReferenceDate + 0.012
        let closing = hover.frame(toward: model, at: time)
        XCTAssertLessThan(closing.blob.rise, 1, "starts closing immediately on frame 0")
        for _ in 0..<45 {
            time += 1.0 / 60
            _ = hover.frame(toward: model, at: time)
        }
        for _ in 0..<20 where hover.zone != nil || hover.isAnimating {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(hover.zone)
        XCTAssertFalse(hover.isAnimating)
    }

    func testReduceMotionDissolvesTheMenuInPlace() {
        let hover = GlassPillHoverModel()
        hover.reduceMotion = true
        let placement = samplePlacement(.model)
        hover.hover(.model, true)
        var time = 5.0
        let first = hover.frame(toward: placement, at: time)
        XCTAssertTrue(first.blob.isAtRest, "nothing travels: the menu is there at once")
        XCTAssertEqual(first.contentOpacity, 0, "and its contents dissolve in")
        XCTAssertEqual(hover.sourceOpacity(for: .model), 1, "nothing is carried")
        var last: CGFloat = 0
        for _ in 0..<12 {
            time += 1.0 / 60
            let frame = hover.frame(toward: placement, at: time)
            XCTAssertTrue(frame.blob.isAtRest)
            XCTAssertGreaterThanOrEqual(frame.contentOpacity, last)
            last = frame.contentOpacity
        }
        XCTAssertEqual(last, 1, accuracy: 0.001, "in \(GlassPillMotion.calmFade) s")
        hover.close()
        time += 1.0 / 60
        let leaving = hover.frame(toward: placement, at: time)
        XCTAssertTrue(leaving.blob.isAtRest, "it stays while its contents dissolve out")
        XCTAssertLessThan(leaving.contentOpacity, 1)
        for _ in 0..<12 { time += 1.0 / 60; _ = hover.frame(toward: placement, at: time) }
        XCTAssertEqual(hover.frame(toward: placement, at: time).blob.rise, 0, "then it is gone")
    }

    /// Flattens an outline and measures how tightly it bends: the smallest
    /// radius of curvature (over runs of 3 pt) and the sharpest turn from
    /// one 0.75 pt step to the next, in degrees.
    private static func tightestBend(_ path: CGPath) -> (loops: Int, radius: CGFloat, at: CGPoint, turn: CGFloat) {
        var loops: [[CGPoint]] = []
        var current: [CGPoint] = []
        var last = CGPoint.zero
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint:
                if current.count > 2 { loops.append(current) }
                current = [e.points[0]]
                last = e.points[0]
            case .addLineToPoint:
                current.append(e.points[0])
                last = e.points[0]
            case .addQuadCurveToPoint:
                let c = e.points[0], p = e.points[1]
                for step in 1...4 {
                    let t = CGFloat(step) / 4, m: CGFloat = 1 - t
                    let x: CGFloat = m * m * last.x + 2 * m * t * c.x + t * t * p.x
                    let y: CGFloat = m * m * last.y + 2 * m * t * c.y + t * t * p.y
                    current.append(CGPoint(x: x, y: y))
                }
                last = p
            case .addCurveToPoint:
                let c1 = e.points[0], c2 = e.points[1], p = e.points[2]
                for step in 1...16 {
                    let t = CGFloat(step) / 16, m: CGFloat = 1 - t
                    let w0: CGFloat = m * m * m, w1: CGFloat = 3 * m * m * t, w2: CGFloat = 3 * m * t * t, w3: CGFloat = t * t * t
                    let x: CGFloat = w0 * last.x + w1 * c1.x + w2 * c2.x + w3 * p.x
                    let y: CGFloat = w0 * last.y + w1 * c1.y + w2 * c2.y + w3 * p.y
                    current.append(CGPoint(x: x, y: y))
                }
                last = p
            case .closeSubpath:
                if current.count > 2 { loops.append(current) }
                current = []
            @unknown default:
                break
            }
        }
        if current.count > 2 { loops.append(current) }
        var minRadius = CGFloat.greatestFiniteMagnitude, at = CGPoint.zero, maxTurn: CGFloat = 0
        for raw in loops {
            // Even steps, so the measure does not depend on how the path was cut.
            var points: [CGPoint] = []
            let step: CGFloat = 0.75
            var carry: CGFloat = 0
            for i in raw.indices {
                let a = raw[i], b = raw[(i + 1) % raw.count]
                let length = hypot(b.x - a.x, b.y - a.y)
                var d = carry
                while d < length {
                    let t = d / max(length, 1e-9)
                    points.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                    d += step
                }
                carry = d - length
            }
            let n = points.count
            guard n > 8 else { continue }
            for i in 0..<n {
                let a = points[(i + n - 2) % n], b = points[i], c = points[(i + 2) % n]
                let ab = hypot(b.x - a.x, b.y - a.y), bc = hypot(c.x - b.x, c.y - b.y), ca = hypot(a.x - c.x, a.y - c.y)
                let cross = abs((b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x))
                let radius = cross > 1e-9 ? ab * bc * ca / (2 * cross) : CGFloat.greatestFiniteMagnitude
                if radius < minRadius {
                    minRadius = radius
                    at = b
                }
                let p = points[(i + n - 1) % n], q = points[(i + 1) % n]
                var turn = abs(atan2(q.y - b.y, q.x - b.x) - atan2(b.y - p.y, b.x - p.x))
                if turn > .pi { turn = 2 * .pi - turn }
                maxTurn = max(maxTurn, turn * 180 / .pi)
            }
        }
        return (loops.count, minRadius, at, maxTurn)
    }

    // MARK: Processing

    func testProcessingMarkIsTheMenuBarMark() {
        let rest = GlassPillProcessingMark.frame(gather: 1, angle: 0, steady: true)
        XCTAssertEqual(rest.vendorOpacity, 0, accuracy: 0.0001)
        XCTAssertEqual(rest.dots.count, 1 + 6, "one dot with six around it, as the menu bar draws it")
        // Same proportions as StatusItemGlyph.idleRings.
        let menuBar = StatusItemGlyph.idleRings
        let ring = GlassPillProcessingMark.rings[1]
        XCTAssertEqual(GlassPillProcessingMark.rings[0].dot / ring.radius, menuBar[0].radius / menuBar[1].distance, accuracy: 0.001)
        XCTAssertEqual(ring.dot / ring.radius, menuBar[1].radius / menuBar[1].distance, accuracy: 0.001)
        XCTAssertEqual(ring.count, menuBar[1].count)
        // Its ink is a glyph wide and stays clear of the disc's rim.
        let extent = rest.dots.map { hypot($0.centre.x, $0.centre.y) + $0.radius }.max() ?? 0
        XCTAssertEqual(extent * 2, GlassPillMetrics.glyph, accuracy: 0.01)
        XCTAssertLessThan(extent, GlassPillMetrics.disc / 2 - 2)
        // Reduce Motion: the mark's own still shading.
        XCTAssertEqual(Set(rest.dots.map { ($0.opacity * 100).rounded() }), [100, 85])
        XCTAssertEqual(GlassPillProcessingMark.angle(time: 12.34, reduceMotion: true), 0)
        XCTAssertEqual(GlassPillProcessingMark.frame(gather: 0, angle: 1, steady: false), .logo)
    }

    func testProcessingRingSpiralsOutOfTheCentreDotAndBack() {
        func outerRadius(_ g: Double) -> CGFloat {
            let frame = GlassPillProcessingMark.frame(gather: g, angle: 0, steady: false)
            return frame.dots.suffix(6).map { hypot($0.centre.x, $0.centre.y) }.max() ?? 0
        }
        let full = GlassPillProcessingMark.rings[1].radius * GlassPillProcessingMark.scale
        XCTAssertEqual(outerRadius(1), full, accuracy: 0.001)
        XCTAssertEqual(outerRadius(0.25), 0, accuracy: 0.001, "still inside the centre dot")
        var last: CGFloat = -1
        for step in 0...20 {
            let r = outerRadius(0.25 + 0.75 * Double(step) / 20)
            XCTAssertGreaterThanOrEqual(r, last - 1e-6, "out without overshoot")
            XCTAssertLessThanOrEqual(r, full + 1e-6)
            last = r
        }
        // The logo leaves as the mark arrives, never both at full.
        let half = GlassPillProcessingMark.frame(gather: 0.5, angle: 0, steady: false)
        XCTAssertEqual(half.vendorOpacity, 0, accuracy: 0.001)
        let early = GlassPillProcessingMark.frame(gather: 0.15, angle: 0, steady: false)
        XCTAssertGreaterThan(early.vendorOpacity, 0.5)
        XCTAssertLessThan(early.vendorScale, 1)

        // In over its duration, back over its own, from wherever it was.
        typealias M = GlassPillProcessingMark
        XCTAssertEqual(M.gather(from: 0, working: true, elapsed: 0, reduceMotion: false), 0)
        XCTAssertEqual(M.gather(from: 0, working: true, elapsed: M.enterDuration, reduceMotion: false), 1, accuracy: 0.0001)
        XCTAssertEqual(M.gather(from: 1, working: false, elapsed: M.exitDuration, reduceMotion: false), 0, accuracy: 0.0001)
        XCTAssertEqual(M.gather(from: 0.6, working: false, elapsed: 0, reduceMotion: false), 0.6, accuracy: 0.0001, "no jump on a quick change")
        XCTAssertEqual(M.gather(from: 0, working: true, elapsed: M.steadyDuration, reduceMotion: true), 1, accuracy: 0.0001)
        XCTAssertTrue(M.isSettled(working: false, elapsed: M.exitDuration, reduceMotion: false))
    }

    func testTheSixLightInTurnClockwiseWithoutMoving() {
        typealias M = GlassPillProcessingMark
        let a0 = M.angle(time: 100, reduceMotion: false)
        let a1 = M.angle(time: 100 + M.period / 8, reduceMotion: false)
        XCTAssertEqual(a1 - a0, .pi / 4, accuracy: 0.0001)
        let start = Array(M.frame(gather: 1, angle: 0, steady: false).dots.suffix(6))
        let sixth = Array(M.frame(gather: 1, angle: .pi / 3, steady: false).dots.suffix(6))
        // The dots stay where the mark has them: the first at twelve o'clock,
        // the second to its right (clockwise on screen, y down).
        XCTAssertEqual(start.map(\.centre), sixth.map(\.centre))
        XCTAssertEqual(start[0].centre.x, 0, accuracy: 0.001)
        XCTAssertLessThan(start[0].centre.y, 0)
        XCTAssertGreaterThan(start[1].centre.x, 0)
        // The light is on the first, then a sixth of a turn later on the second.
        XCTAssertEqual(start[0].opacity, 1, accuracy: 0.001)
        XCTAssertEqual(sixth[1].opacity, 1, accuracy: 0.001)
        XCTAssertLessThan(sixth[0].opacity, 1)
        // It fades behind: the one just lit is brighter than the one before it.
        XCTAssertGreaterThan(sixth[0].opacity, sixth[5].opacity)
        XCTAssertTrue(start.allSatisfy { $0.opacity >= M.rings[1].tail - 0.001 })
        // The centre dot stays lit. White only, never brighter than white.
        XCTAssertEqual(M.frame(gather: 1, angle: 1, steady: false).dots[0].opacity, 1, accuracy: 0.001)
        XCTAssertNil(M.rings.first { ($0.head ?? 0) > 1 })
    }

    func testAProblemsDropIsCentredOverThePillAndShowsNothingCut() {
        let pill = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let issue = GlassPillIssue(message: "Microphone access is off", solution: .init(label: "Open Settings", fix: .standard))
        let geometry = GlassPillMenuGeometry(zone: .mic, pillSize: pill, menuSize: issue.size, centred: true)
        XCTAssertEqual(geometry.menuRect.midX, pill.width / 2, accuracy: 0.001)
        XCTAssertEqual(geometry.anchor.midX, pill.width / 2, accuracy: 0.001, "it rises from the middle too")
        // Menus still sit over their own disc.
        XCTAssertNotEqual(GlassPillMenuGeometry(zone: .mic, pillSize: pill, menuSize: issue.size).menuRect.midX, pill.width / 2)
        // Content waits until the drop can hold it whole.
        XCTAssertEqual(GlassPillIssue.fit(drop: CGSize(width: issue.size.width * 0.8, height: issue.size.height), full: issue.size), 0)
        XCTAssertEqual(GlassPillIssue.fit(drop: CGSize(width: issue.size.width, height: issue.size.height * 0.6), full: issue.size), 0)
        XCTAssertEqual(GlassPillIssue.fit(drop: issue.size, full: issue.size), 1)
    }

    // MARK: Waveform

    func testBarsAnswerTheVoiceEachInTheirOwnWayAndRepeatExactly() {
        var a = GlassPillWaveformModel()
        var b = GlassPillWaveformModel()
        var asymmetric = false
        var spread: CGFloat = 0
        for frame in 0..<180 {
            let t = Double(frame) / 60
            let level = 0.55 + 0.35 * sin(t * 9)
            a.step(mode: .live, level: level, time: t, steady: false)
            b.step(mode: .live, level: level, time: t, steady: false)
            XCTAssertEqual(a.heights, b.heights, "deterministic")
            if abs(a.heights[6] - a.heights[8]) > 1 { asymmetric = true }
            spread = max(spread, (a.heights[4...10].max() ?? 0) - (a.heights[4...10].min() ?? 0))
        }
        XCTAssertTrue(asymmetric, "mirror bars differ: not one block")
        XCTAssertGreaterThan(spread, 4, "neighbours stand at different heights")
        XCTAssertNotEqual(GlassPillWaveformModel.character(3), GlassPillWaveformModel.character(4))
    }

    func testLoudnessReachesTheMiddleFirstAndTravelsOut() {
        var model = GlassPillWaveformModel()
        for frame in 0..<30 { model.step(mode: .live, level: 0, time: Double(frame) / 60, steady: false) }
        model.step(mode: .live, level: 1, time: 30.0 / 60, steady: false)
        XCTAssertGreaterThan(model.heights[7], GlassPillMetrics.barRest + 0.5)
        XCTAssertEqual(model.heights[0], GlassPillMetrics.barRest, accuracy: 0.001)
        XCTAssertEqual(model.heights[14], GlassPillMetrics.barRest, accuracy: 0.001)
        for frame in 31..<40 { model.step(mode: .live, level: 1, time: Double(frame) / 60, steady: false) }
        XCTAssertGreaterThan(model.heights[0], GlassPillMetrics.barRest + 0.5, "the ends hear it a moment later")
    }

    func testOnlyTallBarsPickUpTheMakersColourAndOnlyAtTheirTips() {
        typealias W = GlassPillWaveformModel
        XCTAssertEqual(W.tint(height: GlassPillMetrics.barRest), 0, "invisible at rest")
        XCTAssertEqual(W.tint(height: GlassPillMetrics.barMax * 0.55), 0)
        XCTAssertEqual(W.tint(height: GlassPillMetrics.barMax), W.tintMax, accuracy: 0.0001)
        XCTAssertLessThan(W.tintMax, 1, "a tint, never a coloured bar")
        XCTAssertLessThanOrEqual(W.tintLength * 2, GlassPillMetrics.barMax / 2)
    }

    func testEveryMakerHasAColourAndTheRestAreResonantOrange() {
        XCTAssertEqual(SpeechModelVendor.resonantOrangeHex, 0xEE6A3A)
        XCTAssertEqual(SpeechModelVendor.nvidia.accentHex, 0x8FD400)
        XCTAssertEqual(SpeechModelVendor.cohere.accentHex, 0xFF7759)
        XCTAssertEqual(SpeechModelVendor.qwen.accentHex, 0x9A96FF)
        XCTAssertEqual(SpeechModelVendor.fluid.accentHex, 0x38BDF8)
        XCTAssertEqual(SpeechModelVendor.apple.accentHex, 0xEE6A3A)
        XCTAssertEqual(SpeechModelVendor.unknown.accentHex, 0xEE6A3A)
    }

    // MARK: Problems

    func testEveryProblemSaysWhatWentWrongAndOffersOneFix() {
        typealias I = GlassPillIssue
        let mics = [
            MicSwitcherOption(id: "yeti", name: "Yeti Stereo Microphone", isSelected: true),
            MicSwitcherOption(id: "mbp", name: "MacBook Pro Microphone", isSelected: false),
        ]

        let permission = I.make(message: DictationMicrophoneGuidance.permissionGuidanceMessage, subtype: .microphone, offersRetry: false)
        XCTAssertEqual(permission.message, "Microphone access is off")
        XCTAssertEqual(permission.solution, .init(label: "Open Settings", fix: .standard))

        let denied = I.make(message: DictationMicrophoneGuidance.permissionDeniedMessage, subtype: .microphone, offersRetry: true)
        XCTAssertEqual(denied.message, "Microphone access is off")
        XCTAssertEqual(denied.solution?.label, "Open Settings")

        let silent = I.make(message: "No sound from Yeti Stereo Microphone", subtype: .microphone, offersRetry: false, mics: mics)
        XCTAssertEqual(silent.message, "No sound from Yeti Stereo Microphone")
        XCTAssertEqual(silent.solution?.fix, .useMic(id: "mbp"))
        XCTAssertTrue(silent.solution?.label.hasPrefix("Use ") ?? false)

        let unplugged = I.make(message: DictationMicrophoneGuidance.noInputDeviceMessage, subtype: .microphone, offersRetry: false, mics: mics)
        XCTAssertEqual(unplugged.message, "No microphone found")
        XCTAssertEqual(unplugged.solution?.fix, .useMic(id: "mbp"))
        let alone = I.make(message: DictationMicrophoneGuidance.noInputDeviceMessage, subtype: .microphone, offersRetry: false)
        XCTAssertEqual(alone.solution, .init(label: "Choose Mic", fix: .standard), "no other mic: open the picker")

        let noSpeech = I.make(message: "No speech detected from AirPods", subtype: .transcription, offersRetry: true)
        XCTAssertEqual(noSpeech.solution, .init(label: "Try again", fix: .retry))

        let modelMissing = I.make(message: "Model not loaded", subtype: .model, offersRetry: false)
        XCTAssertEqual(modelMissing.message, "The model isn’t ready")
        XCTAssertEqual(modelMissing.solution, .init(label: "Open Models", fix: .standard))
        XCTAssertEqual(I.make(message: "Model not loaded", subtype: .model, offersRetry: true).solution?.fix, .retry)

        let download = IndicatorModelTransferState(
            modelName: "Parakeet v3", statusText: "Downloading Parakeet v3", detailText: nil, progress: 0.42, isLoading: false
        )
        let downloading = I.make(message: "Model still downloading", subtype: .model, offersRetry: true, download: download)
        XCTAssertEqual(downloading.message, "Downloading Parakeet v3")
        XCTAssertEqual(downloading.progress ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertNil(downloading.solution, "the progress is the answer")

        let paste = I.make(message: "Enable Resonant in Accessibility to paste", subtype: .paste, offersRetry: false)
        XCTAssertEqual(paste.message, "Couldn’t paste here")
        XCTAssertEqual(paste.solution?.label, "Open Settings")

        let generic = I.make(message: "Something broke", subtype: .generic, offersRetry: false)
        XCTAssertEqual(generic.message, "Something broke")
        XCTAssertEqual(generic.solution?.label, "Open Settings")

        let subtypes: [NotchOverlayState.ErrorSubtype?] = [.transcription, .paste, .generic, .meetingSystemAudio, .model, .microphone, nil]
        for subtype in subtypes {
            let issue = I.make(message: "It failed", subtype: subtype, offersRetry: false)
            XCTAssertFalse(issue.message.isEmpty, "\(String(describing: subtype))")
            XCTAssertLessThanOrEqual(issue.lines, 2)
        }
    }

    func testAProblemKeepsThePillsShapeAndItsFixGrowsFromTheHazard() {
        let row = HStack(spacing: GlassPillMetrics.gap) {
            GlassPillModelDisc(mark: .vendor(.nvidia))
            GlassPillRestingBars()
            GlassPillIssueSlot(message: "No microphone found")
        }
        .padding(GlassPillMetrics.inset)
        let host = NSHostingView(rootView: row)
        XCTAssertEqual(host.fittingSize.width, GlassPillMetrics.listeningWidth, accuracy: 0.01)
        XCTAssertEqual(host.fittingSize.height, GlassPillMetrics.height, accuracy: 0.01)

        typealias M = GlassPillIssue.LayoutMetrics
        let issue = GlassPillIssue(message: "No microphone found", solution: .init(label: "Use MacBook Pro", fix: .useMic(id: "m")))
        XCTAssertEqual(
            issue.size.height,
            M.headerTopInset + GlassPillIssue.lineHeight + M.actionGap + M.tileHeight + M.footerGutter
        )
        XCTAssertLessThan(issue.size.width, GlassPillMenuGeometry.width, "a short problem gets a small drop")
        XCTAssertGreaterThan(issue.size.width, GlassPillMetrics.listeningWidth / 2)
        let geometry = GlassPillMenuGeometry(
            zone: .mic,
            pillSize: CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height),
            menuSize: issue.size
        )
        // The hazard lands exactly above the one in the pill's right disc.
        let hazardX = geometry.menuRect.maxX - GlassPillMenuGeometry.padding - GlassPillMenuGeometry.rowInset
            - GlassPillMetrics.disc / 2
        XCTAssertEqual(hazardX, geometry.anchor.midX, accuracy: 0.001)
        XCTAssertEqual(GlassPillMenuContent.issue(issue).size, issue.size)
        // A long raw message wraps to two lines at most, and the drop grows by one line.
        let long = GlassPillIssue(message: String(repeating: "The meeting audio could not be captured ", count: 3), solution: nil)
        XCTAssertEqual(long.lines, 2)
        XCTAssertEqual(
            long.size.height,
            M.headerTopInset + 2 * GlassPillIssue.lineHeight + M.infoBottomInset
        )
    }

    func testIssueDropConcentricFooterTilesAndLayoutInvariants() {
        typealias M = GlassPillIssue.LayoutMetrics

        // Concentric footer tiles match the outer drop corner radius less the gutter.
        XCTAssertEqual(GlassPillMenuGeometry.cornerRadius - M.footerGutter, M.tileCornerRadius)
        XCTAssertEqual(M.tileCornerRadius, 8)
        XCTAssertEqual(M.tileHeight, 34)

        // No phantom 29 pt hazard-slot waste: medium messages stay on one line cleanly.
        let oneLine = GlassPillIssue(message: "Downloading Parakeet TDT v3…", solution: nil)
        XCTAssertEqual(oneLine.lines, 1)

        // Secondary-only, primary-only, and dismiss-only issues are all interactive.
        let secondaryOnly = GlassPillIssue(
            message: "Use fallback",
            solution: nil,
            secondarySolution: .init(label: "Try again", fix: .retry)
        )
        XCTAssertTrue(secondaryOnly.isInteractive)
        XCTAssertTrue(GlassPillIssue(message: "Copy", solution: .init(label: "Copy", fix: .copyDictation)).isInteractive)
        XCTAssertTrue(GlassPillIssue(message: "Notice", solution: nil, showsDismiss: true).isInteractive)
        XCTAssertFalse(GlassPillIssue(message: "Plain notice", solution: nil, showsDismiss: false).isInteractive)

        // Progress + top-right dismiss allocates no footer action tile row.
        let downloadingNext = GlassPillIssue.makeModelStatus(
            PillModelStatus(
                id: UUID(),
                kind: .downloadingForNext(
                    modelID: "qwen",
                    modelName: "Qwen3 ASR",
                    isLoading: false,
                    progress: 0.35,
                    currentModelName: "Parakeet v3"
                )
            )
        )
        XCTAssertFalse(downloadingNext.hasActionTiles)
        XCTAssertLessThan(
            downloadingNext.size.height,
            M.headerTopInset + GlassPillIssue.lineHeight + M.actionGap + M.tileHeight + M.footerGutter
        )

        // Adaptive footer tile sizing: 50/50 split for balanced pairs, natural split for long asymmetric labels.
        let balanced = GlassPillIssue(
            message: "Accessibility is off",
            detail: "“Meeting notes at 3pm”",
            solution: .init(label: "Copy", fix: .copyDictation, icon: "doc.on.clipboard"),
            secondarySolution: .init(label: "Open Settings", fix: .standard),
            showsDismiss: true
        ).layout
        XCTAssertEqual(balanced.tileWidths.count, 2)
        XCTAssertEqual(balanced.tileWidths[0], balanced.tileWidths[1], accuracy: 0.01)

        let asymmetric = GlassPillIssue(
            message: "The model isn’t ready",
            detail: "Saved audio ready to transcribe",
            solution: .init(label: "Use Whisper Large v3 Turbo", fix: .switchModel(id: "whisper-large-v3-turbo", retryPendingAudio: true)),
            secondarySolution: .init(label: "Try again", fix: .retry),
            showsDismiss: true
        ).layout
        XCTAssertLessThanOrEqual(asymmetric.size.width, M.maxExpandedWidth)
        XCTAssertEqual(asymmetric.tileWidths.count, 2)
        XCTAssertGreaterThan(asymmetric.tileWidths[0], asymmetric.tileWidths[1])
        XCTAssertEqual(
            asymmetric.tileWidths[0] + asymmetric.tileWidths[1] + M.tileGap + 2 * M.footerGutter,
            asymmetric.size.width,
            accuracy: 0.5
        )

        // Tallest composite still fits inside the upward panel headroom with the 13 pt neck gap.
        let tallest = GlassPillIssue(
            message: "Still recording. No sound from MacBook Pro Microphone right now",
            detail: "1.5 GB · keeps recording with Parakeet v3 while downloading",
            solution: .init(label: "Download", fix: .downloadModel(id: "qwen"), icon: "arrow.down.circle"),
            secondarySolution: .init(label: "Use Parakeet v3", fix: .switchModel(id: "parakeet-v3", retryPendingAudio: false)),
            progress: 0.42,
            showsDismiss: true
        )
        XCTAssertEqual(tallest.lines, 2)
        XCTAssertLessThan(tallest.size.height + GlassPillMenuGeometry.gap, GlassPillGooShape.topMargin)
        let pill = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let centredGeometry = GlassPillMenuGeometry(zone: .mic, pillSize: pill, menuSize: tallest.size, centred: true)
        XCTAssertEqual(centredGeometry.menuRect.midX, pill.width / 2, accuracy: 0.001)
    }

    // MARK: Clear glass (beta)

    func testClearGlassIsOffUnlessSomethingAsksForIt() {
        func style(
            local: Bool = false,
            explicit: Bool = false,
            env: [String: String] = [:],
            remote: Any? = nil
        ) -> GlassPillSurfaceStyle {
            GlassPillFeatureFlag.resolveSurfaceStyle(
                localValue: local,
                hasExplicitLocalValue: explicit,
                environment: env,
                remoteFlag: remote
            )
        }
        XCTAssertEqual(GlassPillSurfaceStyle.allCases, [.dark, .clear])
        XCTAssertEqual(GlassPillFeatureFlag.defaultsKey, "glassPillClearGlass")
        XCTAssertEqual(GlassPillFeatureFlag.envKey, "RESONANT_GLASS_CLEAR")
        XCTAssertEqual(GlassPillFeatureFlag.postHogFlagKey, "glass_pill_clear_glass")

        // Nothing set: the dark glass the pill shipped with.
        XCTAssertEqual(style(), .dark)
        XCTAssertEqual(style(remote: false), .dark)
        XCTAssertEqual(style(remote: "control"), .dark)
        XCTAssertEqual(style(remote: 7), .dark)

        // The environment decides before anything else, both ways.
        for on in ["1", "true", "TRUE", " yes\n"] {
            XCTAssertEqual(style(env: ["RESONANT_GLASS_CLEAR": on]), .clear, on)
            XCTAssertEqual(style(local: false, explicit: true, env: ["RESONANT_GLASS_CLEAR": on], remote: false), .clear, on)
        }
        for off in ["0", "false", "False", "no"] {
            XCTAssertEqual(style(env: ["RESONANT_GLASS_CLEAR": off]), .dark, off)
            XCTAssertEqual(style(local: true, explicit: true, env: ["RESONANT_GLASS_CLEAR": off], remote: true), .dark, off)
        }
        // A value it does not know is no override.
        XCTAssertEqual(style(local: true, explicit: true, env: ["RESONANT_GLASS_CLEAR": "maybe"]), .clear)
        XCTAssertEqual(style(env: ["RESONANT_GLASS_CLEAR": ""], remote: true), .clear)
        XCTAssertNil(GlassPillFeatureFlag.environmentOverride(in: ["OTHER": "1"]))

        // The toggle, once used, wins over the remote flag both ways.
        XCTAssertEqual(style(local: true, explicit: true, remote: false), .clear)
        XCTAssertEqual(style(local: false, explicit: true, remote: true), .dark)
        XCTAssertEqual(style(local: false, explicit: true, remote: "clear"), .dark)
        // A value held in memory and never written still turns it on.
        XCTAssertEqual(style(local: true, explicit: false), .clear)

        // The remote flag decides only when the toggle has never been used.
        XCTAssertEqual(style(remote: true), .clear)
        XCTAssertEqual(style(remote: "clear"), .clear)
        XCTAssertEqual(style(remote: "True"), .clear)
        XCTAssertEqual(style(remote: NSNumber(value: true)), .clear)
    }

    func testPaletteFollowsTheSurfaceAndTheAppearance() {
        // Dark glass is the same in both appearances, and is the default.
        XCTAssertEqual(GlassPillPalette.resolve(surfaceStyle: .dark, colorScheme: .light), .darkHud)
        XCTAssertEqual(GlassPillPalette.resolve(surfaceStyle: .dark, colorScheme: .dark), .darkHud)
        XCTAssertEqual(EnvironmentValues().glassPillPalette, .darkHud)
        XCTAssertEqual(GlassPillPalette.resolve(surfaceStyle: .clear, colorScheme: .light), .clearLight)
        XCTAssertEqual(GlassPillPalette.resolve(surfaceStyle: .clear, colorScheme: .dark), .clearDark)
        XCTAssertEqual(GlassPillPalette.clearLight.kind, .clearLight)
        XCTAssertEqual(GlassPillPalette.clearDark.kind, .clearDark)
        XCTAssertNotEqual(GlassPillPalette.clearLight, .clearDark)
        XCTAssertNotEqual(GlassPillPalette.clearDark, .darkHud)

        // The values the pill shipped with, to the number.
        let hud = GlassPillPalette.darkHud
        XCTAssertEqual(hud.ink, .white)
        XCTAssertEqual(hud.primary, .white.opacity(0.92))
        XCTAssertEqual(hud.rowTitle, .white.opacity(0.8))
        XCTAssertEqual(hud.rowTitleSelected, .white.opacity(0.96))
        XCTAssertEqual(hud.detail, .white.opacity(0.5))
        XCTAssertEqual(hud.hint, .white.opacity(0.62))
        XCTAssertEqual(hud.timer, .white.opacity(0.60))
        XCTAssertEqual(hud.check, .white.opacity(0.9))
        XCTAssertEqual(hud.micSelected, .white.opacity(0.9))
        XCTAssertEqual(hud.micUnselected, .white.opacity(0.55))
        XCTAssertEqual(hud.symbol, .white.opacity(0.86))
        XCTAssertEqual(hud.rowHover, .white.opacity(0.12))
        XCTAssertEqual(hud.wellFill, .black.opacity(0.34))
        XCTAssertEqual(hud.wellShadow, .black.opacity(0.6))
        XCTAssertEqual(hud.wellRim, .white.opacity(0.2))
        XCTAssertEqual(hud.bar, .white.opacity(0.94))
        XCTAssertEqual(hud.restingBar(opacity: 0.34), .white.opacity(0.34))
        XCTAssertEqual(hud.warning, Color(red: 1, green: 0xB2 / 255, blue: 0x3E / 255))
        XCTAssertEqual(hud.hazard, SpeechModelVendor.resonantOrange)
        XCTAssertEqual(hud.fixText, .white)
        XCTAssertEqual(hud.fixFill, .white.opacity(0.13))
        XCTAssertEqual(hud.fixFillHover, .white.opacity(0.2))
        XCTAssertEqual(hud.fixBorder, .white.opacity(0.18))
        XCTAssertEqual(hud.progressLabel, .white.opacity(0.6))
        XCTAssertEqual(hud.progressTrack, .white.opacity(0.14))
        XCTAssertEqual(hud.progressFill, .white.opacity(0.9))
        XCTAssertEqual(GlassPillStateSlot.amber, hud.warning)
        XCTAssertEqual(GlassPillHazard.color, hud.hazard)

        // By day the ink is the pill's own warm near-black, never white.
        let day = GlassPillPalette.clearLight
        XCTAssertEqual(day.ink, SpeechModelVendor.color(0x141312))
        XCTAssertEqual(day.primary, day.ink.opacity(0.92))
        XCTAssertEqual(day.bar, day.ink.opacity(0.84))
        XCTAssertEqual(day.restingBar(opacity: 0.34), day.ink.opacity(0.28))
        XCTAssertEqual(day.warning, SpeechModelVendor.color(0xD97A00))
        XCTAssertEqual(day.hazard, day.warning)
        XCTAssertEqual(day.fixText, day.ink)
        // By night it is white again.
        XCTAssertEqual(GlassPillPalette.clearDark.ink, .white)
        XCTAssertEqual(GlassPillPalette.clearDark.primary, .white.opacity(0.96))
    }

    func testMakerColoursDeepenOnLightGlass() throws {
        for vendor in SpeechModelVendor.allCases {
            // Dark glass, of either kind, keeps the colours the pill shipped with.
            for palette in [GlassPillPalette.darkHud, .clearDark] {
                XCTAssertEqual(vendor.accent(for: palette), vendor.accent, "\(vendor)")
                XCTAssertEqual(vendor.logoFill(for: palette), vendor.logoFill, "\(vendor)")
            }
            XCTAssertNotEqual(vendor.accent(for: .clearLight), vendor.accent, "\(vendor)")
            // A one-colour mark stays one colour, a mark with its own colours keeps them.
            XCTAssertEqual(vendor.logoFill(for: .clearLight) == nil, vendor.logoFill == nil, "\(vendor)")
            XCTAssertNotEqual(vendor.logoFill(for: .clearLight), .white, "\(vendor)")
        }
        XCTAssertEqual(SpeechModelVendor.apple.logoFill(for: .clearLight), SpeechModelVendor.color(0x141312))
        XCTAssertEqual(SpeechModelVendor.unknown.logoFill(for: .clearLight), SpeechModelVendor.color(0x141312))
        XCTAssertEqual(SpeechModelVendor.nvidia.logoFill(for: .clearLight), SpeechModelVendor.color(0x558A00))
        XCTAssertEqual(SpeechModelVendor.nvidia.accent(for: .clearLight), SpeechModelVendor.color(0x558A00))
        XCTAssertEqual(SpeechModelVendor.cohere.accent(for: .clearLight), SpeechModelVendor.color(0xE05436))
        XCTAssertEqual(SpeechModelVendor.qwen.accent(for: .clearLight), SpeechModelVendor.color(0x6258E0))
        XCTAssertEqual(SpeechModelVendor.fluid.accent(for: .clearLight), SpeechModelVendor.color(0x0284C7))
        XCTAssertEqual(SpeechModelVendor.apple.accent(for: .clearLight), SpeechModelVendor.color(0xD95324))

        // FluidAudio's light drawing has the same ink in the same place, so
        // the mark does not move when the glass changes.
        let dark = try XCTUnwrap(SpeechModelVendor.fluid.artwork())
        let light = try XCTUnwrap(SpeechModelVendor.fluid.artwork(onLightGlass: true))
        XCTAssertFalse(light.isTemplate)
        XCTAssertEqual(light.inkBounds.minX, dark.inkBounds.minX, accuracy: 0.02)
        XCTAssertEqual(light.inkBounds.width, dark.inkBounds.width, accuracy: 0.02)
        XCTAssertEqual(light.inkBounds.height, dark.inkBounds.height, accuracy: 0.02)
        XCTAssertEqual(light.opticalCentre.x, dark.opticalCentre.x, accuracy: 0.02)
        XCTAssertEqual(light.opticalCentre.y, dark.opticalCentre.y, accuracy: 0.02)
        // The others have one drawing for both.
        let nvidia = try XCTUnwrap(SpeechModelVendor.nvidia.artwork(onLightGlass: true))
        XCTAssertTrue(nvidia.image === SpeechModelVendor.nvidia.artwork()?.image)
    }

    func testClearGlassOnlyGoesUnderTheGlassRows() {
        let recording = NotchOverlayState.recording(mode: .dictation, level: 0, elapsed: 0)
        XCTAssertTrue(BottomDictationPill.drawsGlassRow(layout: .glass, state: recording, activity: nil))
        XCTAssertTrue(BottomDictationPill.drawsGlassRow(layout: .glass, state: .processing(progress: 0, stage: "Transcribing"), activity: nil))
        XCTAssertTrue(BottomDictationPill.drawsGlassRow(layout: .glass, state: .done(text: "Pasted"), activity: nil))
        XCTAssertTrue(BottomDictationPill.drawsGlassRow(layout: .glass, state: .error(message: "No microphone found", subtype: .microphone), activity: nil))
        // Other layouts, and what the pill shows outside a dictation (a word
        // prompt, a download), are drawn in white: they keep dark glass.
        XCTAssertFalse(BottomDictationPill.drawsGlassRow(layout: .classic, state: recording, activity: nil))
        XCTAssertFalse(BottomDictationPill.drawsGlassRow(layout: .glass, state: .idle, activity: nil))
    }

    func testTheLitRimSpansThePillAndItsDrop() {
        let size = CGSize(
            width: GlassPillMetrics.listeningWidth + 2 * GlassPillGooShape.sideMargin,
            height: GlassPillMetrics.height + GlassPillGooShape.topMargin
        )
        let pill = CGRect(
            x: GlassPillGooShape.sideMargin,
            y: GlassPillGooShape.topMargin,
            width: GlassPillMetrics.listeningWidth,
            height: GlassPillMetrics.height
        )
        XCTAssertEqual(GlassPillSurface.litBounds(in: size, blob: nil), pill)
        let geometry = GlassPillMenuGeometry(
            zone: .model,
            pillSize: pill.size,
            menuSize: CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: 4))
        )
        let lit = GlassPillSurface.litBounds(in: size, blob: .settled(GlassPillMenuPlacement(geometry)))
        XCTAssertEqual(lit.minX, pill.minX + geometry.menuRect.minX, accuracy: 0.001)
        XCTAssertEqual(lit.minY, pill.minY + geometry.menuRect.minY, accuracy: 0.001)
        XCTAssertEqual(lit.maxY, pill.maxY, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(lit.minX, 0, "the drop stays inside the surface's margins")
        XCTAssertGreaterThanOrEqual(lit.minY, 0)
        // A drop still inside the pill changes nothing.
        XCTAssertEqual(GlassPillSurface.litBounds(in: size, blob: .settled(GlassPillMenuPlacement(geometry), progress: 0)), pill)
    }

    func testClearGlassSettingIsOffByDefaultAndStaysOnThisMac() {
        let settings = SettingsManager.shared
        let suite = AppDefaults.suite
        let key = GlassPillFeatureFlag.defaultsKey
        let savedValue = settings.glassPillClearGlass
        let savedObject = suite.persistentDomain(forName: AppRuntime.defaultsSuiteName)?[key]
        defer {
            settings.glassPillClearGlass = savedValue
            if let savedObject {
                suite.set(savedObject, forKey: key)
            } else {
                suite.removeObject(forKey: key)
            }
        }

        XCTAssertEqual(Defaults.Keys.glassPillClearGlass.defaultValue, false)
        XCTAssertEqual(Defaults.Keys.glassPillClearGlass.name, key)
        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains(key))
        XCTAssertTrue(AppDefaults.managedKeys.contains(key))

        // Never used: no key, so a remote flag may still decide.
        suite.removeObject(forKey: key)
        XCTAssertFalse(settings.hasExplicitGlassPillClearGlassPreference)
        XCTAssertFalse(SettingsManager.hasExplicitGlassPillClearGlassPreference(in: suite))

        settings.glassPillClearGlass = true
        XCTAssertEqual(suite.object(forKey: key) as? Bool, true)
        XCTAssertTrue(settings.hasExplicitGlassPillClearGlassPreference)
        XCTAssertEqual(Defaults[.glassPillClearGlass], true)

        // Turned off again is a choice too: it is written, not removed.
        settings.glassPillClearGlass = false
        XCTAssertEqual(suite.object(forKey: key) as? Bool, false)
        XCTAssertTrue(settings.hasExplicitGlassPillClearGlassPreference)

        // Saving everything at quit does not invent a choice.
        suite.removeObject(forKey: key)
        settings.persistUserDefaultsBackedValues()
        XCTAssertFalse(settings.hasExplicitGlassPillClearGlassPreference)
        // The default every key registers is not a choice either.
        XCTAssertEqual(suite.object(forKey: key) as? Bool, false)
        XCTAssertFalse(SettingsManager.hasExplicitGlassPillClearGlassPreference(in: suite, domain: AppRuntime.defaultsSuiteName))
    }

    func testHoverModelCoalescesSameFrameSubMillisecondTimestamps() {
        let hover = GlassPillHoverModel()
        let placement = samplePlacement(.model)
        hover.open(.model)

        var time = 100.0
        _ = hover.frame(toward: placement, at: time)
        time += 1.0 / 60
        let baseline = hover.frame(toward: placement, at: time)
        let sameFrameSubMs = hover.frame(toward: placement, at: time + 0.0005)
        XCTAssertEqual(sameFrameSubMs.blob, baseline.blob)

        let nextFrame = hover.frame(toward: placement, at: time + 1.0 / 120)
        XCTAssertGreaterThan(nextFrame.blob.rise, baseline.blob.rise)
    }

    func testLiquidOutlineMatchesAcrossReusedScratchBuffers() {
        let pillSize = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        let tallMenu = GlassPillMenuGeometry(
            zone: .model,
            pillSize: pillSize,
            menuSize: CGSize(width: GlassPillMenuGeometry.width, height: GlassPillMenuGeometry.menuHeight(rows: 9))
        )
        let smallMenu = GlassPillMenuGeometry(
            zone: .waveform,
            pillSize: pillSize,
            menuSize: GlassPillMenuContent.words("hello", isHint: true).size
        )

        let tallBlob = GlassPillBlob.settled(GlassPillMenuPlacement(tallMenu), progress: 0.7)
        let smallBlob = GlassPillBlob.settled(GlassPillMenuPlacement(smallMenu), progress: 0.7)

        var scratch = GlassPillLiquid.Scratch()
        _ = GlassPillLiquid(pillSize: pillSize, pillRadius: GlassPillMetrics.cornerRadius, blob: tallBlob)
            .outline(using: &scratch)
        let reusedPath = GlassPillLiquid(pillSize: pillSize, pillRadius: GlassPillMetrics.cornerRadius, blob: smallBlob)
            .outline(using: &scratch)
        let freshPath = GlassPillLiquid(pillSize: pillSize, pillRadius: GlassPillMetrics.cornerRadius, blob: smallBlob)
            .outline()

        XCTAssertEqual(reusedPath.boundingBoxOfPath.minX, freshPath.boundingBoxOfPath.minX, accuracy: 0.001)
        XCTAssertEqual(reusedPath.boundingBoxOfPath.minY, freshPath.boundingBoxOfPath.minY, accuracy: 0.001)
        XCTAssertEqual(reusedPath.boundingBoxOfPath.width, freshPath.boundingBoxOfPath.width, accuracy: 0.001)
        XCTAssertEqual(reusedPath.boundingBoxOfPath.height, freshPath.boundingBoxOfPath.height, accuracy: 0.001)

        let insidePoint = CGPoint(x: pillSize.width / 2, y: GlassPillMetrics.height / 2)
        XCTAssertTrue(reusedPath.contains(insidePoint))
        XCTAssertEqual(
            reusedPath.contains(CGPoint(x: smallBlob.rect.midX, y: smallBlob.rect.midY)),
            freshPath.contains(CGPoint(x: smallBlob.rect.midX, y: smallBlob.rect.midY))
        )
    }
}

// MARK: - Memory whisper: the drop's size and the mark's absorption pulse

extension GlassDictationPillTests {
    private func whisper(
        spoken: String? = "acme",
        written: String = "Acme",
        isMorphed: Bool = true,
        isHovered: Bool = false
    ) -> GlassPillWhisper {
        let pairs = [WordLearningPair(spoken: spoken ?? "", written: written)]
        return GlassPillWhisper(
            WordLearningPrompt(kind: .autoLearned(pairs: pairs)).whisper,
            isMorphed: isMorphed,
            isHovered: isHovered
        )
    }

    private func editWhisper(_ before: String, _ after: String, in surface: String? = nil) -> GlassPillWhisper {
        GlassPillWhisper(WordLearningPrompt(kind: .memory(.editLearned(EditExemplarActivation(
            eventID: UUID(),
            before: before,
            after: after,
            surfaceName: surface
        )))).whisper)
    }

    func testLearnedWordIsTwoLinesThatNeverMoveWhileTheyAreRead() {
        let spoken = whisper(isMorphed: false)
        let resolved = whisper(isMorphed: true)
        let hovered = whisper(isMorphed: true, isHovered: true)

        XCTAssertTrue(spoken.showsLeadOnly)
        XCTAssertFalse(resolved.showsLeadOnly)
        XCTAssertEqual(resolved.headline, "Learned word")
        // Undo is in sight the whole time; the pointer only fills it in.
        for stage in [spoken, resolved, hovered] {
            XCTAssertEqual(stage.buttons, [.undo])
            XCTAssertEqual(stage.size, resolved.size, "neither the morph nor the pointer resizes the drop")
        }
        XCTAssertEqual(resolved.size.height, GlassPillWhisper.twoLineHeight)
        XCTAssertEqual(GlassPillWhisper.twoLineHeight, GlassPillMetrics.height + GlassPillMetrics.disc)
        XCTAssertEqual(resolved.size.width.truncatingRemainder(dividingBy: GlassPillMetrics.gap), 0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(resolved.size.width, GlassPillWhisper.minLearningWidth)
        XCTAssertEqual(GlassPillMenuContent.whisper(resolved).size, resolved.size)
        XCTAssertEqual(GlassPillWhisper.minWidth, 56)
        XCTAssertEqual(GlassPillWhisper.height, 34)
        // Concentric: 5 in from a 13 pt corner.
        XCTAssertEqual(GlassPillWhisper.buttonRadius, 8)

        // However long the words, it stays inside the widest drop.
        let long = whisper(
            spoken: String(repeating: "supercalifragilistic", count: 4),
            written: String(repeating: "Expialidocious", count: 6),
            isHovered: true
        )
        XCTAssertEqual(long.size, CGSize(width: GlassPillWhisper.maxWidth, height: GlassPillWhisper.threeLineHeight))
    }

    func testWordsAndEditsAreToldApart() {
        let edit = editWhisper("I will send it", "I'll send it", in: "Slack")
        XCTAssertEqual(edit.headline, "Learned edit")
        XCTAssertEqual(edit.scope, "in Slack")
        XCTAssertEqual(edit.spokenSummary, "Learned edit in Slack I will send it → I'll send it")
        XCTAssertNotEqual(edit.glyph, whisper().glyph)
        XCTAssertNil(whisper().scope)
        XCTAssertFalse(edit.isStacked)
        XCTAssertEqual(edit.size.height, GlassPillWhisper.twoLineHeight)

        // A long edit stacks before over after within the widest drop.
        let stacked = editWhisper("we should probably move the meeting", "let's move Thursday's sync to 3pm")
        XCTAssertTrue(stacked.isStacked)
        XCTAssertEqual(stacked.size.height, GlassPillWhisper.threeLineHeight)
        XCTAssertLessThanOrEqual(stacked.naturalWidth, GlassPillWhisper.maxWidth, "stacked edit fits within max width without clipping")

        // A maximum-length 42-character edit clamps cleanly to the widest drop.
        let beforeMax = "we should probably move the meeting to"
        let afterMax = "let's push our Thursday planning sync to w"
        XCTAssertEqual(afterMax.count, EditExemplarDiffSummary.maxSideCharacters)
        let clamped = editWhisper(beforeMax, afterMax)
        XCTAssertTrue(clamped.isStacked)
        XCTAssertEqual(clamped.size, CGSize(width: GlassPillWhisper.maxWidth, height: GlassPillWhisper.threeLineHeight))

        // A habit with nothing to put before it still says what it is.
        let habit = GlassPillWhisper(WordLearningPrompt(
            kind: .memory(.formatHabit(written: "No periods in Slack", preferenceID: nil))
        ).whisper)
        XCTAssertEqual(habit.headline, "Learned edit")
        XCTAssertEqual(habit.buttons, [], "a style policy cannot be undone from the whisper")

        for symbol in [edit.glyph, whisper().glyph, habit.glyph] {
            XCTAssertFalse(symbol?.contains("sparkle") ?? true)
            XCTAssertFalse(symbol?.contains("star") ?? true)
        }
    }

    func testWhisperQuestionKeepsItsAnswersOutAndAnsweredShowsOnlyStatus() {
        var prompt = WordLearningPrompt(
            kind: .confirmSuggestion(pair: WordLearningPair(spoken: "savior", written: "Xavier"))
        )
        let question = GlassPillWhisper(prompt.whisper, isMorphed: true, isHovered: false)
        XCTAssertEqual(question.actions, [.keep, .skip])
        XCTAssertEqual(GlassPillWhisper(prompt.whisper, isMorphed: true, isHovered: true).actions, [.keep, .skip])
        XCTAssertEqual(question.headline, "Save word?")
        XCTAssertEqual(question.writtenForm, "Xavier", "the label already asks")
        XCTAssertEqual(question.size.height, GlassPillWhisper.twoLineHeight)
        XCTAssertGreaterThan(
            question.size.width,
            GlassPillWhisper.buttonWidth("Keep") + GlassPillWhisper.buttonWidth("Skip")
        )
        // Until the morph, only what was heard.
        XCTAssertEqual(GlassPillWhisper(prompt.whisper, isMorphed: false).actions, [])

        prompt.feedback = .confirmed(label: "Saved")
        let answered = GlassPillWhisper(prompt.whisper, isMorphed: true, isHovered: true)
        XCTAssertEqual(answered.actions, [])
        XCTAssertFalse(answered.showsLeadOnly)
        XCTAssertNil(answered.headline)
        XCTAssertEqual(answered.glyph, "checkmark")
        XCTAssertEqual(answered.size.height, GlassPillMetrics.height)
        XCTAssertLessThan(answered.size.width, question.size.width)
        prompt.feedback = .undone(label: "Undone")
        XCTAssertEqual(GlassPillWhisper(prompt.whisper).glyph, "arrow.uturn.backward")
    }

    func testWhisperMessagesWithAGlyphAreOneRowToo() {
        for note in [MemoryNote.voiceprint, .recipientMatch(name: "Anna")] {
            let row = WordLearningPrompt(kind: .memory(note)).whisper
            let resting = GlassPillWhisper(row, isMorphed: false, isHovered: false)
            // Nothing to resolve: it is whole from the first frame.
            XCTAssertFalse(resting.showsLeadOnly)
            XCTAssertEqual(resting.size, GlassPillWhisper(row, isMorphed: true).size)
            XCTAssertEqual(resting.size.height, GlassPillMetrics.height)
            XCTAssertGreaterThan(
                resting.naturalWidth,
                GlassPillWhisper.textWidth(row.text, max: GlassPillWhisper.maxTextWidth) + GlassPillWhisper.symbolWidth
            )
        }
    }

    func testWhisperDropSitsCentredOverThePill() {
        let pill = CGSize(width: GlassPillMetrics.listeningWidth, height: GlassPillMetrics.height)
        for content in [whisper(isMorphed: false), whisper(), whisper(isHovered: true)] {
            let rect = GlassPillMenuGeometry(zone: .waveform, pillSize: pill, menuSize: content.size).menuRect
            XCTAssertEqual(rect.midX, pill.width / 2, accuracy: 0.001)
            XCTAssertEqual(rect.height, content.size.height)
            XCTAssertEqual(rect.maxY, -GlassPillMenuGeometry.gap)
        }
    }

    func testWhisperIsAGlassRowOnDarkAndOnClearGlass() {
        // The row is drawn by the glass path (palette ink on whichever glass
        // is on), never by the dark card.
        XCTAssertTrue(BottomDictationPill.drawsGlassRow(layout: .glass, state: .idle, activity: nil, hasWhisper: true))
        XCTAssertFalse(BottomDictationPill.drawsGlassRow(layout: .glass, state: .idle, activity: nil, hasWhisper: false))
        XCTAssertFalse(BottomDictationPill.drawsGlassRow(layout: .classic, state: .idle, activity: nil, hasWhisper: true))

        XCTAssertEqual(
            BottomDictationPill.glassMenuScope(for: .idle, activity: nil, showsCard: false, showsWhisper: true),
            BottomDictationPill.GlassMenuScope.whisper
        )
        // A whisper outranks a card: the glass pill never shows the card for it.
        XCTAssertEqual(
            BottomDictationPill.glassMenuScope(for: .idle, activity: nil, showsCard: true, showsWhisper: true),
            BottomDictationPill.GlassMenuScope.whisper
        )
        // A dictation takes the pill back at once.
        let recording = NotchOverlayState.recording(mode: .dictation, level: 0, elapsed: 0)
        XCTAssertNotEqual(
            BottomDictationPill.glassMenuScope(for: recording, activity: nil, showsCard: false, showsWhisper: true),
            BottomDictationPill.GlassMenuScope.whisper
        )

        XCTAssertTrue(BottomDictationPill.glassWhisperRests(isGlass: true, showsWhisper: true, isDictationFlow: false))
        XCTAssertFalse(BottomDictationPill.glassWhisperRests(isGlass: false, showsWhisper: true, isDictationFlow: false))
        XCTAssertFalse(BottomDictationPill.glassWhisperRests(isGlass: true, showsWhisper: false, isDictationFlow: false))
        XCTAssertFalse(BottomDictationPill.glassWhisperRests(isGlass: true, showsWhisper: true, isDictationFlow: true))
        XCTAssertFalse(BottomDictationPill.glassWhisperRests(
            isGlass: true, showsWhisper: true, isDictationFlow: false, isDragging: true
        ))
    }

    func testAbsorptionPulseIsOneBeatOf250Milliseconds() throws {
        typealias Mark = GlassPillProcessingMark
        XCTAssertEqual(Mark.absorptionDuration, 0.25, accuracy: 0.0001)
        XCTAssertEqual(Mark.absorptionRingPeak, 1.24, accuracy: 0.0001)
        XCTAssertEqual(Mark.absorptionCentrePeak, 1.12, accuracy: 0.0001)
        XCTAssertEqual(Mark.absorptionHaloAlpha, 0.35, accuracy: 0.0001)

        // Nothing before it starts or after it ends.
        XCTAssertNil(Mark.absorptionPulse(elapsed: -0.001, reduceMotion: false))
        XCTAssertNil(Mark.absorptionPulse(elapsed: 0.2501, reduceMotion: false))

        // At rest at both ends, so there is no jump into or out of the beat.
        let start = try XCTUnwrap(Mark.absorptionPulse(elapsed: 0, reduceMotion: false))
        XCTAssertEqual(start.progress, 0, accuracy: 0.0001)
        XCTAssertEqual(start.ringScale, 1, accuracy: 0.0001)
        XCTAssertEqual(start.centreScale, 1, accuracy: 0.0001)
        XCTAssertEqual(start.haloAlpha, 0.35, accuracy: 0.0001)
        XCTAssertEqual(start.haloRadius, Mark.inkSize / 2, accuracy: 0.0001)

        let end = try XCTUnwrap(Mark.absorptionPulse(elapsed: 0.25, reduceMotion: false))
        XCTAssertEqual(end.progress, 1, accuracy: 0.0001)
        XCTAssertEqual(end.ringScale, 1, accuracy: 0.0001)
        XCTAssertEqual(end.centreScale, 1, accuracy: 0.0001)
        XCTAssertEqual(end.haloAlpha, 0, accuracy: 0.0001)
        XCTAssertEqual(end.haloRadius, GlassPillMetrics.disc / 2, accuracy: 0.0001)

        // The top of the beat: the six at ×1.24, the centre at ×1.12.
        let peak = try XCTUnwrap(Mark.absorptionPulse(elapsed: 0.125, reduceMotion: false))
        XCTAssertEqual(peak.progress, 0.5, accuracy: 0.0001)
        XCTAssertEqual(peak.ringScale, 1.24, accuracy: 0.0001)
        XCTAssertEqual(peak.centreScale, 1.12, accuracy: 0.0001)
        // The ring fades as 0.35 · (1 − p)².
        XCTAssertEqual(peak.haloAlpha, 0.35 * 0.25, accuracy: 0.0001)

        var lastRadius: CGFloat = 0
        var lastAlpha = 1.0
        for step in 0...25 {
            let elapsed = min(Double(step) * 0.01, 0.25)
            let pulse = try XCTUnwrap(Mark.absorptionPulse(elapsed: elapsed, reduceMotion: false))
            let p = elapsed / 0.25
            XCTAssertEqual(pulse.haloAlpha, 0.35 * (1 - p) * (1 - p), accuracy: 0.0001)
            XCTAssertGreaterThanOrEqual(pulse.haloRadius, lastRadius, "the ring only travels out")
            XCTAssertLessThanOrEqual(pulse.haloAlpha, lastAlpha, "and only fades")
            XCTAssertGreaterThanOrEqual(pulse.ringScale, 1)
            XCTAssertLessThanOrEqual(pulse.ringScale, 1.24 + 0.0001)
            XCTAssertLessThanOrEqual(pulse.haloRadius, GlassPillMetrics.disc / 2 + 0.0001, "never past the disc")
            lastRadius = pulse.haloRadius
            lastAlpha = pulse.haloAlpha
        }

        // Another duration keeps the same shape.
        let slow = try XCTUnwrap(Mark.absorptionPulse(elapsed: 0.5, reduceMotion: false, duration: 1))
        XCTAssertEqual(slow.ringScale, 1.24, accuracy: 0.0001)
        XCTAssertNil(Mark.absorptionPulse(elapsed: 0.1, reduceMotion: false, duration: 0))
    }

    func testAbsorptionPulseHoldsStillUnderReduceMotion() {
        for elapsed in [0, 0.05, 0.125, 0.2, 0.25] {
            XCTAssertNil(GlassPillProcessingMark.absorptionPulse(elapsed: elapsed, reduceMotion: true))
        }
        // No pulse: exactly the mark at rest.
        XCTAssertEqual(GlassPillProcessingMark.absorptionDots(nil), GlassPillProcessingMark.resonantDots())
        XCTAssertEqual(
            GlassPillProcessingMark.absorptionDots(.rest),
            GlassPillProcessingMark.resonantDots()
        )
    }

    func testAbsorptionPulseMovesTheSixOutAndSwellsTheCentre() throws {
        let rest = GlassPillProcessingMark.resonantDots()
        XCTAssertEqual(rest.count, 7, "the 1 + 6 mark")
        let peak = try XCTUnwrap(GlassPillProcessingMark.absorptionPulse(elapsed: 0.125, reduceMotion: false))
        let dots = GlassPillProcessingMark.absorptionDots(peak)
        XCTAssertEqual(dots.count, rest.count)

        // The centre dot stays put and swells by ×1.12.
        XCTAssertEqual(dots[0].centre, .zero)
        XCTAssertEqual(dots[0].radius, rest[0].radius * 1.12, accuracy: 0.0001)
        // The six keep their size and step out to ×1.24 of their radius.
        for index in 1..<rest.count {
            XCTAssertEqual(dots[index].radius, rest[index].radius, accuracy: 0.0001)
            XCTAssertEqual(dots[index].opacity, rest[index].opacity, accuracy: 0.0001)
            let before = hypot(rest[index].centre.x, rest[index].centre.y)
            let after = hypot(dots[index].centre.x, dots[index].centre.y)
            XCTAssertEqual(after, before * 1.24, accuracy: 0.0001)
            // Even at the top of the beat the mark stays inside its disc.
            XCTAssertLessThanOrEqual(after + dots[index].radius, GlassPillMetrics.disc / 2 + 0.0001)
        }
    }
}
