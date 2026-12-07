import AppKit
import Defaults
import SwiftUI
import XCTest
@testable import Resonant

@MainActor
final class GlassCircleTests: XCTestCase {
    private let screenVisible = CGRect(x: 0, y: 40, width: 1440, height: 860)

    // MARK: - 1. Geometry, Snapping & Throw

    func testGeometryTravelInsetAndNormalizedRoundTrip() {
        let travel = GlassCircleGeometry.travelRect(in: screenVisible)
        let expectedMargin = GlassCircleMetrics.edgeInset + GlassCircleMetrics.radius // 38
        XCTAssertEqual(travel.minX, screenVisible.minX + expectedMargin, accuracy: 0.001)
        XCTAssertEqual(travel.maxX, screenVisible.maxX - expectedMargin, accuracy: 0.001)
        XCTAssertEqual(travel.minY, screenVisible.minY + expectedMargin, accuracy: 0.001)
        XCTAssertEqual(travel.maxY, screenVisible.maxY - expectedMargin, accuracy: 0.001)

        // Home (0.5, 0) puts circle bottom edge 21 pt above visibleFrame.minY
        let homeCenter = GlassCircleGeometry.center(normalized: GlassCircleGeometry.defaultNormalizedPosition, visibleFrame: screenVisible)
        XCTAssertEqual(homeCenter.x, screenVisible.midX, accuracy: 0.001)
        XCTAssertEqual(homeCenter.y - GlassCircleMetrics.radius, screenVisible.minY + GlassCircleMetrics.edgeInset, accuracy: 0.001)

        // Round-trip for interior & corner points
        for nx in [0.0, 0.25, 0.5, 0.73, 1.0] {
            for ny in [0.0, 0.31, 0.5, 0.88, 1.0] {
                let norm = CGPoint(x: nx, y: ny)
                let c = GlassCircleGeometry.center(normalized: norm, visibleFrame: screenVisible)
                let back = GlassCircleGeometry.normalized(center: c, visibleFrame: screenVisible)
                XCTAssertEqual(back.x, norm.x, accuracy: 1e-6)
                XCTAssertEqual(back.y, norm.y, accuracy: 1e-6)
            }
        }
    }

    func testDualDistanceSnappingAndThrowCap() {
        let travel = GlassCircleGeometry.travelRect(in: screenVisible)

        // Edge threshold = 34 pt, center threshold = 21 pt:
        // Point 28 pt off left edge snaps to 0 (since 28 <= 34)
        let normNearLeftEdge = GlassCircleGeometry.normalized(
            center: CGPoint(x: travel.minX + 28, y: travel.minY + 120),
            visibleFrame: screenVisible
        )
        let snappedEdge = GlassCircleGeometry.snappedNormalized(normNearLeftEdge, visibleFrame: screenVisible)
        XCTAssertEqual(snappedEdge.point.x, 0, accuracy: 1e-6)

        // Point 28 pt off horizontal center line stays free (since 28 > 21)
        let normNearCenter = GlassCircleGeometry.normalized(
            center: CGPoint(x: travel.midX + 28, y: travel.midY + 40),
            visibleFrame: screenVisible
        )
        let unsnappedCenter = GlassCircleGeometry.snappedNormalized(normNearCenter, visibleFrame: screenVisible)
        XCTAssertEqual(unsnappedCenter.target, .free)
        XCTAssertEqual(unsnappedCenter.point.x, normNearCenter.x, accuracy: 1e-6)

        // Point 18 pt off center line snaps to 0.5
        let normInsideCenterSnap = GlassCircleGeometry.normalized(
            center: CGPoint(x: travel.midX + 18, y: travel.minY + 10),
            visibleFrame: screenVisible
        )
        let snappedBottomCenter = GlassCircleGeometry.snappedNormalized(normInsideCenterSnap, visibleFrame: screenVisible)
        XCTAssertEqual(snappedBottomCenter.target, .bottomCenter)
        XCTAssertEqual(snappedBottomCenter.point, CGPoint(x: 0.5, y: 0))

        // Verify all 9 canonical snap targets classify accurately
        let expectations: [(CGPoint, GlassCircleGeometry.SnapTarget)] = [
            (CGPoint(x: 0.5, y: 0), .bottomCenter),
            (CGPoint(x: 0, y: 0), .bottomLeft),
            (CGPoint(x: 1, y: 0), .bottomRight),
            (CGPoint(x: 0, y: 1), .topLeft),
            (CGPoint(x: 1, y: 1), .topRight),
            (CGPoint(x: 0.5, y: 1), .topCenter),
            (CGPoint(x: 0, y: 0.5), .leftCenter),
            (CGPoint(x: 1, y: 0.5), .rightCenter),
            (CGPoint(x: 0.5, y: 0.5), .center),
        ]
        for (p, target) in expectations {
            XCTAssertEqual(GlassCircleGeometry.snappedNormalized(p, visibleFrame: screenVisible).target, target)
        }

        // Throw distance capped at 240 pt even at huge velocity
        let originCenter = CGPoint(x: screenVisible.midX, y: screenVisible.midY - 20)
        let projected = GlassCircleGeometry.projectedReleaseTarget(
            center: originCenter,
            velocity: CGPoint(x: 4000, y: 0),
            visibleFrame: screenVisible
        )
        XCTAssertLessThanOrEqual(abs(projected.center.x - originCenter.x), 240 + GlassCircleGeometry.edgeSnapDistance + 1)
    }

    // MARK: - 2. Drop Placement, Quadrants, Clamping & Mirroring

    func testDropPlacementQuadrantsLeansAndClamping() {
        // Tie at midY rises (.above); lower rises; upper hangs (.below)
        XCTAssertEqual(GlassCircleDropLayout.edge(circleCenter: CGPoint(x: 720, y: screenVisible.midY - 10), visibleFrame: screenVisible), .above)
        XCTAssertEqual(GlassCircleDropLayout.edge(circleCenter: CGPoint(x: 720, y: screenVisible.midY), visibleFrame: screenVisible), .above)
        XCTAssertEqual(GlassCircleDropLayout.edge(circleCenter: CGPoint(x: 720, y: screenVisible.midY + 1), visibleFrame: screenVisible), .below)

        // Tie at midX leans right (.leading); left leans right; right leans left (.trailing)
        XCTAssertEqual(GlassCircleDropLayout.lean(circleCenter: CGPoint(x: screenVisible.midX - 10, y: 200), visibleFrame: screenVisible), .leading)
        XCTAssertEqual(GlassCircleDropLayout.lean(circleCenter: CGPoint(x: screenVisible.midX, y: 200), visibleFrame: screenVisible), .leading)
        XCTAssertEqual(GlassCircleDropLayout.lean(circleCenter: CGPoint(x: screenVisible.midX + 1, y: 200), visibleFrame: screenVisible), .trailing)

        // Row menus (w = 233): leading x == -13, trailing x == -186; icon slot aligns at x == 17 inside circle
        let slotInset = GlassPillMenuGeometry.padding + GlassPillMenuGeometry.rowInset + GlassPillMetrics.disc / 2 // 30
        let leftCircle = CGRect(x: 21, y: 61, width: 34, height: 34)
        let leadPlacement = GlassCircleDropLayout.placement(
            menuSize: GlassCircleMetrics.rootMenuSize,
            centred: false,
            lean: .leading,
            circleFrameOnScreen: leftCircle,
            visibleFrame: screenVisible
        )
        XCTAssertEqual(leadPlacement.target.minX, -13, accuracy: 0.001)
        XCTAssertEqual(leadPlacement.target.minX + slotInset, 17, accuracy: 0.001)

        let rightCircle = CGRect(x: screenVisible.maxX - 21 - 34, y: 61, width: 34, height: 34)
        let trailPlacement = GlassCircleDropLayout.placement(
            menuSize: GlassCircleMetrics.rootMenuSize,
            centred: false,
            lean: .trailing,
            circleFrameOnScreen: rightCircle,
            visibleFrame: screenVisible
        )
        XCTAssertEqual(trailPlacement.target.minX, -186, accuracy: 0.001)
        XCTAssertEqual(trailPlacement.target.minX + (233 - slotInset), 17, accuracy: 0.001)

        // Centred drops stay 8 pt inside visibleFrame & 13 pt past circle on all corners/edges
        let testCenters = [
            CGPoint(x: GlassCircleGeometry.travelRect(in: screenVisible).minX, y: GlassCircleGeometry.travelRect(in: screenVisible).minY),
            CGPoint(x: GlassCircleGeometry.travelRect(in: screenVisible).maxX, y: GlassCircleGeometry.travelRect(in: screenVisible).minY),
            CGPoint(x: GlassCircleGeometry.travelRect(in: screenVisible).minX, y: GlassCircleGeometry.travelRect(in: screenVisible).maxY),
            CGPoint(x: GlassCircleGeometry.travelRect(in: screenVisible).maxX, y: GlassCircleGeometry.travelRect(in: screenVisible).maxY),
        ]
        for width in [CGFloat(80), 180, GlassPillMenuContent.wordsMaxWidth] {
            for center in testCenters {
                let circleRect = CGRect(x: center.x - 17, y: center.y - 17, width: 34, height: 34)
                let p = GlassCircleDropLayout.placement(
                    menuSize: CGSize(width: width, height: 34),
                    centred: true,
                    lean: GlassCircleDropLayout.lean(circleCenter: center, visibleFrame: screenVisible),
                    circleFrameOnScreen: circleRect,
                    visibleFrame: screenVisible
                )
                let absMinX = circleRect.minX + p.target.minX
                let absMaxX = circleRect.minX + p.target.maxX
                XCTAssertGreaterThanOrEqual(absMinX, screenVisible.minX + 7.99)
                XCTAssertLessThanOrEqual(absMaxX, screenVisible.maxX - 7.99)
                XCTAssertLessThanOrEqual(p.target.minX, -13 + 0.001)
                XCTAssertGreaterThanOrEqual(p.target.maxX, 34 + 13 - 0.001)
            }
        }
    }

    func testMirroredBelowGooShapeEqualsVerticalMirrorAndStaysInPanel() {
        let placement = GlassCircleDropLayout.placement(
            menuSize: GlassCircleMetrics.rootMenuSize,
            centred: false,
            lean: .leading,
            circleFrameOnScreen: CGRect(x: 200, y: 200, width: 34, height: 34),
            visibleFrame: screenVisible
        )
        let blob = GlassPillBlob.settled(placement, progress: 1)
        let panelRect = CGRect(origin: .zero, size: GlassCircleMetrics.panelSize)
        let abovePath = GlassPillGooShape(cornerRadius: 17, blob: blob, margins: .circle, edge: .above).path(in: panelRect)
        let belowPath = GlassPillGooShape(cornerRadius: 17, blob: blob, margins: .circle, edge: .below).path(in: panelRect)

        XCTAssertTrue(panelRect.contains(abovePath.boundingRect))
        XCTAssertTrue(panelRect.contains(belowPath.boundingRect))

        let pillMidY = GlassCircleMetrics.circleCenterInPanel.y // 181
        let expectedBelowMinY = 2 * pillMidY - abovePath.boundingRect.maxY
        let expectedBelowMaxY = 2 * pillMidY - abovePath.boundingRect.minY
        XCTAssertEqual(belowPath.boundingRect.minX, abovePath.boundingRect.minX, accuracy: 0.05)
        XCTAssertEqual(belowPath.boundingRect.width, abovePath.boundingRect.width, accuracy: 0.05)
        XCTAssertEqual(belowPath.boundingRect.minY, expectedBelowMinY, accuracy: 0.05)
        XCTAssertEqual(belowPath.boundingRect.maxY, expectedBelowMaxY, accuracy: 0.05)

        // Also check GlassPillGooShape default pill margins match existing pill outline identically
        let capsuleRect = CGRect(x: 0, y: 0, width: 600, height: 198)
        let legacyPill = GlassPillGooShape(cornerRadius: 17, blob: nil).path(in: capsuleRect)
        let explicitPill = GlassPillGooShape(cornerRadius: 17, blob: nil, margins: .pill, edge: .above).path(in: capsuleRect)
        XCTAssertEqual(legacyPill.boundingRect, explicitPill.boundingRect)
    }

    // MARK: - 3. Optical Centering at 4x (Spec §2.4)

    func testMarksStayOpticallyCenteredWithinQuarterPointAcrossAllVendorsPalettesMorphsAndLift() throws {
        let palettes: [GlassPillPalette] = [.darkHud, .clearLight, .clearDark]
        let gathers: [Double] = [0, 0.25, 0.5, 0.75, 1.0]
        let liftScales: [CGFloat] = [1.0, 1.06]
        let scale: CGFloat = 4.0

        for palette in palettes {
            for vendor in SpeechModelVendor.allCases {
                for g in gathers {
                    for lift in liftScales {
                        let view = GlassCircleWellMarkSurface(
                            vendor: vendor,
                            gather: g,
                            chaseAngle: nil,
                            steady: false,
                            liftScale: lift,
                            palette: palette
                        )
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = scale
                        renderer.isOpaque = false
                        let cgImage = try XCTUnwrap(renderer.cgImage, "Missing image for \(vendor) \(palette.kind) g=\(g)")
                        let w = cgImage.width
                        let h = cgImage.height
                        let bpr = w * 4
                        let spp = 4
                        var data = [UInt8](repeating: 0, count: h * bpr)
                        guard let ctx = CGContext(
                            data: &data,
                            width: w,
                            height: h,
                            bitsPerComponent: 8,
                            bytesPerRow: bpr,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                        ) else {
                            XCTFail("Missing RGBA8 CGContext")
                            continue
                        }
                        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

                        var minX = w, maxX = -1, minY = h, maxY = -1
                        var mass = 0.0, sumX = 0.0, sumY = 0.0
                        for y in 0..<h {
                            for x in 0..<w {
                                let a = Double(data[y * bpr + x * spp + 3])
                                guard a > 12 else { continue }
                                minX = min(minX, x); maxX = max(maxX, x)
                                minY = min(minY, y); maxY = max(maxY, y)
                                mass += a
                                sumX += a * (Double(x) + 0.5)
                                sumY += a * (Double(y) + 0.5)
                            }
                        }
                        guard mass > 0 else {
                            XCTFail("No ink rendered for \(vendor) \(palette.kind) g=\(g) lift=\(lift)")
                            continue
                        }
                        let boundsCenterX = (Double(minX + maxX) + 1.0) / 2.0
                        let boundsCenterY = (Double(minY + maxY) + 1.0) / 2.0
                        let centroidX = sumX / mass
                        let centroidY = sumY / mass
                        let opticalPtX = ((boundsCenterX + centroidX) / 2.0) / Double(scale)
                        let opticalPtY = ((boundsCenterY + centroidY) / 2.0) / Double(scale)

                        XCTAssertLessThanOrEqual(
                            abs(opticalPtX - 17.0),
                            0.25,
                            "X drift \(opticalPtX - 17.0) for \(vendor) palette=\(palette.kind) g=\(g) lift=\(lift) [w=\(w) h=\(h) x=\(minX)...\(maxX) y=\(minY)...\(maxY) bpr=\(bpr) spp=\(spp)]"
                        )
                        XCTAssertLessThanOrEqual(
                            abs(opticalPtY - 17.0),
                            0.25,
                            "Y drift \(opticalPtY - 17.0) for \(vendor) palette=\(palette.kind) g=\(g) lift=\(lift) [w=\(w) h=\(h) x=\(minX)...\(maxX) y=\(minY)...\(maxY) bpr=\(bpr) spp=\(spp)]"
                        )
                    }
                }
            }
        }
    }

    // MARK: - 4. Voice Ring & Swirl Math

    func testVoiceRingSixFoldWeightTintAndMeetingSilenceSleep() {
        for i in 0..<GlassCircleVoiceRingModel.tickCount {
            XCTAssertEqual(GlassCircleVoiceRingModel.baseWeight(for: i), i % 3 == 0 ? 1.0 : 0.72, accuracy: 1e-6)
        }

        var model = GlassCircleVoiceRingModel()
        for stepIndex in 0..<30 {
            model.step(level: 1.0, time: Double(stepIndex) * 0.016, steady: true, isMeeting: false)
        }
        XCTAssertTrue(model.lengths.allSatisfy { $0 > GlassCircleMetrics.tickMinLength })
        XCTAssertTrue(model.tintAmounts.contains { $0 > 0.05 && $0 <= GlassPillWaveformModel.tintMax })

        // Meeting 2.0s silence puts ring to sleep
        var meetingRing = GlassCircleVoiceRingModel()
        meetingRing.step(level: 0.0, time: 0.0, steady: false, isMeeting: true)
        XCTAssertFalse(meetingRing.isSleepingInMeetingSilence)
        meetingRing.step(level: 0.0, time: 2.1, steady: false, isMeeting: true)
        XCTAssertTrue(meetingRing.isSleepingInMeetingSilence)
        meetingRing.step(level: 0.4, time: 2.15, steady: false, isMeeting: true)
        XCTAssertFalse(meetingRing.isSleepingInMeetingSilence)
    }

    func testSwirlMathCentroidDerivativeAndClosures() {
        // 1. Starting orbit centroid == (0, 0) for all t >= 0
        for t in stride(from: 0.0, through: 3.0, by: 0.05) {
            let dots = GlassCircleSwirlEngine.startingDotPoints(elapsed: t)
            let meanX = dots.map(\.center.x).reduce(0, +) / 6
            let meanY = dots.map(\.center.y).reduce(0, +) / 6
            XCTAssertEqual(meanX, 0, accuracy: 1e-5)
            XCTAssertEqual(meanY, 0, accuracy: 1e-5)
        }

        // 2. Ignition infall: Theta'(0) == omega0, r(1) == 0, centroid == (0, 0)
        let theta0 = 1.23
        let omega0 = 2.75
        let eps = 1e-6
        let p0 = GlassCircleSwirlEngine.ignitionInfallParams(u: 0, theta0: theta0, omega0: omega0)
        let pEps = GlassCircleSwirlEngine.ignitionInfallParams(u: eps / GlassCircleSwirlEngine.ignitionInfallDuration, theta0: theta0, omega0: omega0)
        let numericOmega0 = (pEps.theta - p0.theta) / eps
        XCTAssertEqual(numericOmega0, omega0, accuracy: 1e-3)

        let pEnd = GlassCircleSwirlEngine.ignitionInfallParams(u: 1, theta0: theta0, omega0: omega0)
        XCTAssertEqual(pEnd.radius, 0, accuracy: 1e-6)

        for t in stride(from: 0.0, through: 0.44, by: 0.02) {
            let rings = GlassCircleSwirlEngine.ignitionDotRings(elapsed: t, theta0: theta0, omega0: omega0)
            let meanX = rings.primary.map(\.center.x).reduce(0, +) / 6
            let meanY = rings.primary.map(\.center.y).reduce(0, +) / 6
            XCTAssertEqual(meanX, 0, accuracy: 1e-5)
            XCTAssertEqual(meanY, 0, accuracy: 1e-5)
        }

        // 3. Ignition ribbon closes to 2π at v = 1 (t = 0.76)
        let ribbonEnd = GlassCircleSwirlEngine.ignitionRibbon(elapsed: GlassCircleSwirlEngine.ignitionRibbonDuration)
        XCTAssertEqual(ribbonEnd?.length ?? 0, 2 * Double.pi, accuracy: 1e-5)

        // 4. Wrap-up unspool closes to 0 at v = 1 (t = 0.60)
        let unspoolEnd = GlassCircleSwirlEngine.wrapUpUnspoolRibbon(elapsed: GlassCircleSwirlEngine.wrapUpUnspoolStart + GlassCircleSwirlEngine.wrapUpUnspoolDuration)
        XCTAssertEqual(unspoolEnd?.length ?? -1, 0, accuracy: 1e-5)
    }

    // MARK: - 5. Pointer Regions & Fly-Through Guard

    func testPointerRegionsConvexHullAndFlyThroughGuard() {
        let placement = GlassCircleDropLayout.placement(
            menuSize: GlassCircleMetrics.rootMenuSize,
            centred: false,
            lean: .leading,
            circleFrameOnScreen: CGRect(x: 200, y: 200, width: 34, height: 34),
            visibleFrame: screenVisible
        )
        let dropRect = GlassCircleDropLayout.panelTopLeftRect(forRisingTarget: placement.target, edge: .above)

        // Disc, neck and drop capture clicks & keep open
        let neckMid = CGPoint(
            x: GlassCircleMetrics.circleCenterInPanel.x,
            y: GlassCircleMetrics.circleFrameInPanel.minY - GlassCircleMetrics.dropGap / 2
        )
        XCTAssertTrue(GlassCirclePointerRegions.interactiveContains(pointInPanelTopLeft: GlassCircleMetrics.circleCenterInPanel, dropRectInPanelTopLeft: dropRect, edge: .above))
        XCTAssertTrue(GlassCirclePointerRegions.interactiveContains(pointInPanelTopLeft: neckMid, dropRectInPanelTopLeft: dropRect, edge: .above))
        XCTAssertTrue(GlassCirclePointerRegions.interactiveContains(pointInPanelTopLeft: CGPoint(x: dropRect.maxX - 10, y: dropRect.minY + 10), dropRectInPanelTopLeft: dropRect, edge: .above))

        // Point inside diagonal funnel between disc edge and drop's far near corner
        let funnelPoint = CGPoint(x: GlassCircleMetrics.circleFrameInPanel.maxX + 78, y: dropRect.maxY + 11)
        XCTAssertFalse(GlassCirclePointerRegions.interactiveContains(pointInPanelTopLeft: funnelPoint, dropRectInPanelTopLeft: dropRect, edge: .above))
        XCTAssertTrue(GlassCirclePointerRegions.keepOpenContains(pointInPanelTopLeft: funnelPoint, dropRectInPanelTopLeft: dropRect, edge: .above))

        // Point well outside funnel
        let outsidePoint = CGPoint(x: dropRect.maxX - 28, y: GlassCircleMetrics.circleCenterInPanel.y + 29)
        XCTAssertFalse(GlassCirclePointerRegions.keepOpenContains(pointInPanelTopLeft: outsidePoint, dropRectInPanelTopLeft: dropRect, edge: .above))

        // Fly-through guard: slow entry (< 1400 pt/s) opens immediately; fast entry (>= 1400 pt/s) delays 70ms and cancels on leave
        var guardState = GlassCircleFlyThroughGuard()
        _ = guardState.evaluate(inDisc: false, screenPoint: CGPoint(x: 100, y: 100), timestamp: 1.0, anyMouseButtonDown: false)
        let slowAction = guardState.evaluate(inDisc: true, screenPoint: CGPoint(x: 110, y: 100), timestamp: 1.02, anyMouseButtonDown: false) // 500 pt/s
        XCTAssertEqual(slowAction, .openNow)

        guardState.reset()
        _ = guardState.evaluate(inDisc: false, screenPoint: CGPoint(x: 100, y: 100), timestamp: 2.0, anyMouseButtonDown: false)
        let fastEnter = guardState.evaluate(inDisc: true, screenPoint: CGPoint(x: 150, y: 100), timestamp: 2.01, anyMouseButtonDown: false) // 5000 pt/s
        XCTAssertEqual(fastEnter, .scheduleOpen(after: 0.070))
        let fastLeave = guardState.evaluate(inDisc: false, screenPoint: CGPoint(x: 200, y: 100), timestamp: 2.02, anyMouseButtonDown: false)
        XCTAssertEqual(fastLeave, .cancelPending)
    }

    // MARK: - 6. Live Integration (Adapter Switching, Right-Click Pin, Drag vs Click, Reset)

    func testAdapterSwitchesToCircleControllerAndSupportsRightClickDragAndReset() async throws {
        try await withSavedIndicatorSettings { settings in
            let root = try makeTempDirectory("GlassCircleLiveIntegration")
            defer { try? FileManager.default.removeItem(at: root) }
            let loaded = StubCircleTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            appState.settingsManager.dictationIndicatorStyle = .bottomPill
            appState.settingsManager.bottomPillLayout = .glass
            appState.settingsManager.glassCircleEnabled = false

            let adapter = BottomPillVisualizationAdapter(coordinator: appState.notchCoordinator, appState: appState)
            adapter.setup()
            defer { adapter.teardown() }

            appState.settingsManager.glassCircleEnabled = true
            let snapshot = IndicatorVisualizationSnapshot(
                activeDictationStyle: .bottomPill,
                activeMeetingStyle: .screenEdge,
                overlayState: .idle,
                isRecordingLocked: false,
                liveText: nil,
                micInfo: nil,
                isAudioInputSilent: false,
                isOverlayReadyForPresentation: true,
                modelTransfer: nil,
                learningPromptSurface: nil,
                isNotchHiddenSetting: false,
                isMeetingRecording: false,
                isHotMicActive: false
            )
            adapter.render(snapshot: snapshot, isActiveForSelection: true)
            XCTAssertNotNil(adapter.indicatorAnchor())

            // Direct controller test for right-click pin, drag >= 4 pt not triggering click, and reset
            let controller = GlassCircleController(coordinator: appState.notchCoordinator, appState: appState)
            controller.setup()
            defer { controller.teardown() }

            XCTAssertTrue(controller.isPanelVisibleForTesting)
            let initialCenter = CGPoint(
                x: controller.circleScreenRectForTesting.midX,
                y: controller.circleScreenRectForTesting.midY
            )

            controller.simulateRightClickForTesting()
            XCTAssertEqual(controller.presentationModelForTesting.dropMode, .fullMenu)
            XCTAssertTrue(controller.presentationModelForTesting.hoverModel.isPinned)

            let movedTarget = CGPoint(x: initialCenter.x + 120, y: initialCenter.y + 80)
            controller.simulateDragForTesting(from: initialCenter, to: movedTarget, immediateSettle: true)
            XCTAssertFalse(appState.isRecording)
            XCTAssertNotEqual(controller.presentationModelForTesting.dropMode, .fullMenu)

            appState.settingsManager.resetGlassCirclePosition()
            try? await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(appState.settingsManager.isGlassCircleAtHome)
        }
    }

    func testAllDropsStayReadableInsideVisibleFrameAndPanelAtEveryEdgeAndCorner() {
        let modelOpts = (0..<5).map { i in
            GlassPillModelOption(id: "m\(i)", name: "Model \(i)", vendor: .nvidia, isActive: i == 0)
        }
        let micOpts = (0..<5).map { i in
            MicSwitcherOption(id: "mic\(i)", name: "Microphone \(i)", isSelected: i == 0)
        }
        let meetingMics = (0..<3).map { i in
            MicSwitcherOption(id: "mm\(i)", name: "Meeting Mic \(i)", isSelected: i == 0)
        }
        let listeningFrom = GlassPillListeningFrom.resolve(
            micName: "MacBook Pro Mic",
            captureMode: .onlineCall,
            systemDeviceName: "ZoomAudioDevice",
            detectedAppName: "Zoom",
            healthSubtype: nil,
            hasHealthWarning: false
        )
        let allContents: [GlassCircleMenuContent] = [
            .root(modelName: "Parakeet v3", vendor: .nvidia, micName: "MacBook Pro Mic", micFallback: false, holdHint: nil, meetingShortcut: "⌥M", isFullMenu: false),
            .root(modelName: "Parakeet v3", vendor: .nvidia, micName: "MacBook Pro Mic", micFallback: false, holdHint: nil, meetingShortcut: "⌥M", isFullMenu: true),
            .models(modelOpts),
            .mics(micOpts, pendingName: "AirPods Pro"),
            .meetingMenu(isPaused: false, isNotesOpen: false, listeningFrom: listeningFrom, manager: nil),
            .meetingMics(meetingMics, listeningFrom: listeningFrom),
            .meetingBanner(isAuto: true, title: "Weekly Architecture Review With Team", manager: nil),
            .meetingStarting,
            .meetingSaved(wordCount: 420),
            .modelReady(modelName: "Parakeet v3"),
            .words("Hi", isHint: false),
            .words(String(repeating: "Readable live words at any corner ", count: 3), isHint: false),
            .issue(GlassPillIssue(message: "Microphone access is off in System Settings", solution: .init(label: "Open Settings", fix: .standard))),
            // A memory whisper at each of its widths: spoken, resolved, with Undo, and a question.
            .whisper(Self.circleWhisper(isMorphed: false)),
            .whisper(Self.circleWhisper()),
            .whisper(Self.circleWhisper(isHovered: true)),
            .whisper(GlassPillWhisper(WordLearningPrompt(
                kind: .confirmSuggestion(pair: WordLearningPair(spoken: "savior complex", written: "Xavier Complex"))
            ).whisper)),
        ]

        let screens = [
            CGRect(x: 0, y: 40, width: 1440, height: 860),
            CGRect(x: 0, y: 38, width: 1280, height: 680),
            CGRect(x: 0, y: 0, width: 400, height: 600),
        ]
        let snapTargets: [GlassCircleGeometry.SnapTarget] = [
            .topLeft, .topCenter, .topRight,
            .leftCenter, .center, .rightCenter,
            .bottomLeft, .bottomCenter, .bottomRight,
        ]
        let panelRect = CGRect(origin: .zero, size: GlassCircleMetrics.panelSize)

        for vf in screens {
            for snap in snapTargets {
                let norm = GlassCircleGeometry.normalized(for: snap)
                let center = GlassCircleGeometry.center(normalized: norm, visibleFrame: vf)
                let origin = GlassCircleGeometry.panelOrigin(forCircleCenter: center)
                let circleRect = GlassCircleGeometry.circleFrameOnScreen(panelOrigin: origin)
                let preferredEdge = GlassCircleDropLayout.edge(circleCenter: center, visibleFrame: vf)
                let lean = GlassCircleDropLayout.lean(circleCenter: center, visibleFrame: vf)

                for content in allContents {
                    let dropEdge = GlassCircleDropLayout.resolvedEdge(
                        preferred: preferredEdge,
                        menuHeight: content.size.height,
                        circleFrameOnScreen: circleRect,
                        visibleFrame: vf
                    )
                    let placement = GlassCircleDropLayout.placement(
                        menuSize: content.size,
                        centred: content.isCentred,
                        lean: lean,
                        circleFrameOnScreen: circleRect,
                        visibleFrame: vf
                    )
                    let screenRect = GlassCircleDropLayout.screenRect(
                        forRisingTarget: placement.target,
                        edge: dropEdge,
                        panelOrigin: origin
                    )
                    let safeBounds = vf.insetBy(dx: 7.5, dy: 7.5)
                    XCTAssertTrue(
                        safeBounds.contains(screenRect),
                        "Drop clipped screen vf=\(vf) snap=\(snap) edge=\(dropEdge) content=\(content) rect=\(screenRect)"
                    )

                    let topLeftRect = GlassCircleDropLayout.panelTopLeftRect(forRisingTarget: placement.target, edge: dropEdge)
                    XCTAssertTrue(
                        panelRect.contains(topLeftRect),
                        "Drop exceeded panel bounds vf=\(vf) snap=\(snap) edge=\(dropEdge) rect=\(topLeftRect)"
                    )
                    let blob = GlassPillBlob.settled(placement, progress: 1)
                    let gooBounds = GlassPillGooShape(
                        cornerRadius: GlassCircleMetrics.radius,
                        blob: blob,
                        margins: .circle,
                        edge: dropEdge
                    ).path(in: panelRect).boundingRect
                    XCTAssertTrue(
                        panelRect.contains(gooBounds),
                        "Goo outline exceeded panel bounds vf=\(vf) snap=\(snap) edge=\(dropEdge) goo=\(gooBounds)"
                    )
                }
            }
        }

        // Verify resolvedEdge flips when the preferred side lacks vertical room for a tall menu.
        let nearTopCircle = CGRect(x: 200, y: 500, width: 34, height: 34)
        let compactVF = CGRect(x: 0, y: 0, width: 800, height: 600)
        XCTAssertEqual(
            GlassCircleDropLayout.resolvedEdge(preferred: .above, menuHeight: 161, circleFrameOnScreen: nearTopCircle, visibleFrame: compactVF),
            .below
        )
        let nearBottomCircle = CGRect(x: 200, y: 40, width: 34, height: 34)
        XCTAssertEqual(
            GlassCircleDropLayout.resolvedEdge(preferred: .below, menuHeight: 161, circleFrameOnScreen: nearBottomCircle, visibleFrame: compactVF),
            .above
        )
    }

    func testFullMenuOmitsResetPositionAndMatchesFourRowHeight() async throws {
        XCTAssertEqual(GlassCircleMetrics.fullMenuSize.height, 123)
        XCTAssertEqual(
            GlassCircleMenuContent.root(
                modelName: "Parakeet v3",
                vendor: .nvidia,
                micName: "MacBook Pro Mic",
                micFallback: false,
                holdHint: nil,
                meetingShortcut: nil,
                isFullMenu: true
            ).size.height,
            123
        )

        try await withSavedIndicatorSettings { settings in
            let root = try makeTempDirectory("GlassCircleFullMenu")
            defer { try? FileManager.default.removeItem(at: root) }
            let loaded = StubCircleTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            settings.dictationIndicatorStyle = .bottomPill
            settings.bottomPillLayout = .glass
            settings.glassCircleEnabled = true

            let controller = GlassCircleController(coordinator: appState.notchCoordinator, appState: appState)
            controller.setup()
            defer { controller.teardown() }

            XCTAssertTrue(controller.isPanelVisibleForTesting)
            controller.simulateRightClickForTesting()
            XCTAssertEqual(controller.presentationModelForTesting.dropMode, .fullMenu)
            XCTAssertTrue(controller.presentationModelForTesting.hoverModel.isPinned)

            let panel = try XCTUnwrap(NSApp.windows.first(where: { $0.frame.size == GlassCircleMetrics.panelSize && $0.isVisible }))
            func customActions(in view: NSView) -> [String] {
                var result = (view.accessibilityCustomActions() ?? []).map(\.name)
                for sub in view.subviews {
                    result.append(contentsOf: customActions(in: sub))
                }
                return result
            }
            if let contentView = panel.contentView {
                XCTAssertFalse(customActions(in: contentView).contains("Reset position"))
            }
        }
    }

    func testPositionPinningBlocksDragAllowsResetAndPreservesEdgeClamping() async throws {
        try await withSavedIndicatorSettings { settings in
            let root = try makeTempDirectory("GlassCirclePositionPin")
            defer { try? FileManager.default.removeItem(at: root) }
            let loaded = StubCircleTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            settings.dictationIndicatorStyle = .bottomPill
            settings.bottomPillLayout = .glass
            settings.glassCircleEnabled = true
            settings.glassCirclePosition = CGPoint(x: 0.25, y: 0.4)
            settings.glassCirclePositionPinned = true

            let controller = GlassCircleController(coordinator: appState.notchCoordinator, appState: appState)
            controller.setup()
            defer { controller.teardown() }

            XCTAssertTrue(controller.isPanelVisibleForTesting)
            let beforePos = settings.glassCirclePosition
            let beforeCenter = CGPoint(
                x: controller.circleScreenRectForTesting.midX,
                y: controller.circleScreenRectForTesting.midY
            )
            controller.simulateDragForTesting(
                from: beforeCenter,
                to: CGPoint(x: beforeCenter.x + 150, y: beforeCenter.y + 120),
                immediateSettle: true
            )
            XCTAssertEqual(settings.glassCirclePosition.x, beforePos.x, accuracy: 1e-6)
            XCTAssertEqual(settings.glassCirclePosition.y, beforePos.y, accuracy: 1e-6)
            XCTAssertEqual(controller.circleScreenRectForTesting.midX, beforeCenter.x, accuracy: 1.0)
            XCTAssertEqual(controller.circleScreenRectForTesting.midY, beforeCenter.y, accuracy: 1.0)

            // Reset from menu bar/controller still returns pinned circle to home while preserving pin state.
            settings.resetGlassCirclePosition()
            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(settings.isGlassCircleAtHome)
            XCTAssertTrue(settings.glassCirclePositionPinned)

            // Unpinning allows drags again.
            settings.glassCirclePositionPinned = false
            let homeCenter = CGPoint(
                x: controller.circleScreenRectForTesting.midX,
                y: controller.circleScreenRectForTesting.midY
            )
            controller.simulateDragForTesting(
                from: homeCenter,
                to: CGPoint(x: homeCenter.x + 140, y: homeCenter.y + 110),
                immediateSettle: true
            )
            XCTAssertFalse(settings.isGlassCircleAtHome)
        }
    }

    func testDisplayPinningPriorityOverStoredDraggedDisplay() throws {
        // 1. Connected pinnedDisplayId overrides storedDisplayId and fallbackDisplayID.
        XCTAssertEqual(
            GlassCircleDisplayTarget.resolve(
                availableDisplayIDs: [10, 20],
                pinnedDisplayId: 20,
                storedDisplayId: 10,
                fallbackDisplayID: 10
            ),
            20
        )
        // 2. Disconnected pinnedDisplayId falls back to connected storedDisplayId.
        XCTAssertEqual(
            GlassCircleDisplayTarget.resolve(
                availableDisplayIDs: [10, 20],
                pinnedDisplayId: 99,
                storedDisplayId: 10,
                fallbackDisplayID: 20
            ),
            10
        )
        // 3. Unpinned uses storedDisplayId when connected.
        XCTAssertEqual(
            GlassCircleDisplayTarget.resolve(
                availableDisplayIDs: [10, 20],
                pinnedDisplayId: nil,
                storedDisplayId: 20,
                fallbackDisplayID: 10
            ),
            20
        )
        // 4. Disconnected storedDisplayId falls back to fallbackDisplayID.
        XCTAssertEqual(
            GlassCircleDisplayTarget.resolve(
                availableDisplayIDs: [10, 20],
                pinnedDisplayId: nil,
                storedDisplayId: 99,
                fallbackDisplayID: 10
            ),
            10
        )

        let settings = SettingsManager.shared
        let prevPinned = settings.pinnedDisplayId
        let prevStored = settings.glassCircleDisplayID
        let prevPos = settings.glassCirclePosition
        defer {
            settings.pinnedDisplayId = prevPinned
            settings.glassCircleDisplayID = prevStored
            settings.glassCirclePosition = prevPos
        }
        settings.pinnedDisplayId = 20
        settings.glassCircleDisplayID = 20
        settings.glassCirclePosition = GlassOrbGeometry.defaultPosition
        XCTAssertTrue(settings.isGlassCircleAtHome)
        settings.glassCircleDisplayID = 10
        XCTAssertFalse(settings.isGlassCircleAtHome)
    }

    // MARK: - Local Test Helpers

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedAppState(root: URL, modelRegistry: ModelRegistry? = nil) async -> AppState {
        let dataStore = DataStore(storeURLOverride: root.appendingPathComponent("Resonant.store"))
        await dataStore.setup()
        let recoveryStore = RecoveryStore(rootURL: root)
        let registry = modelRegistry ?? ModelRegistry(
            adapters: [],
            captureAnalytics: { _, _ in },
            diskSpaceCheck: { _ in }
        )
        let appState = AppState(
            audioInputDeviceManager: AudioInputDeviceManager(
                deviceProvider: { [] }, lidStateProvider: { false }, observeHardware: false
            ),
            modelRegistry: registry,
            dataStore: dataStore,
            activityStreamWriter: ActivityStreamWriter(fileManager: .default, supportRoot: root),
            archiveWriter: ArchiveWriter(appSupportRoot: root),
            recoveryStore: recoveryStore
        )
        appState.authManager.onActiveSessionChanged = nil
        appState.memoManager.supportRootOverrideForTesting = root
        return appState
    }

    private func withSavedIndicatorSettings(_ body: (SettingsManager) async throws -> Void) async throws {
        let settings = SettingsManager.shared
        let indicatorStyle = settings.dictationIndicatorStyle
        let indicatorAtBottom = settings.dictationIndicatorAtBottom
        let notchHidden = settings.notchHidden
        let bottomPillLayout = settings.bottomPillLayout
        let glassCircleEnabled = settings.glassCircleEnabled
        let glassCirclePosition = settings.glassCirclePosition
        let glassCircleDisplayID = settings.glassCircleDisplayID
        let glassCirclePositionPinned = settings.glassCirclePositionPinned
        let pinnedDisplayId = settings.pinnedDisplayId
        defer {
            settings.dictationIndicatorStyle = indicatorStyle
            settings.dictationIndicatorAtBottom = indicatorAtBottom
            settings.notchHidden = notchHidden
            settings.bottomPillLayout = bottomPillLayout
            settings.glassCircleEnabled = glassCircleEnabled
            settings.glassCirclePosition = glassCirclePosition
            settings.glassCircleDisplayID = glassCircleDisplayID
            settings.glassCirclePositionPinned = glassCirclePositionPinned
            settings.pinnedDisplayId = pinnedDisplayId
        }
        try await body(settings)
    }

    private final class StubCircleTranscriber: Transcriber, @unchecked Sendable {
        let id: String
        let displayName: String
        let description = "Stub circle transcriber"
        let requiresDownload = true
        let downloadSizeBytes: Int64 = 1
        let modelURL: URL? = nil
        let supportedLanguageCodes: Set<String> = []
        let supportsAutoLanguageDetection = true
        private let lock = NSLock()
        private var downloaded: Bool
        private var loaded: Bool
        var isDownloaded: Bool { lock.withLock { downloaded } }
        var isLoaded: Bool { lock.withLock { loaded } }
        init(id: String, displayName: String, downloaded: Bool, loaded: Bool) {
            self.id = id; self.displayName = displayName; self.downloaded = downloaded; self.loaded = loaded
        }
        func download(onProgress: @escaping @Sendable (ModelDownloadProgress) -> Void) async throws { lock.withLock { downloaded = true } }
        func load() async throws { lock.withLock { loaded = true } }
        func transcribe(audioURL: URL, language: String?) async throws -> String { "" }
        func transcribe(audioSamples: [Float], language: String?) async throws -> String { "" }
        func unload() { lock.withLock { loaded = false } }
        func purgeDownloadedModel() { lock.withLock { downloaded = false; loaded = false } }
    }

    // MARK: - 7. Visual Gallery Capture (Environment-Gated)

    private struct GalleryCellSpec {
        enum WellMode {
            case resonant(opacity: Double)
            case vendor(SpeechModelVendor, sheen: Bool)
            case processing(angle: Double)
            case check(emeraldRipple: Bool)
            case hazard
            case download(Double)
            case dictatingInMeeting
            case detectedMeeting(angle: Double)
            case meetingStarting(elapsed: Double)
            case meetingIgnition(elapsed: Double)
            case meetingRecording
            case meetingWrapUp(elapsed: Double)
        }

        let label: String
        let style: GlassPillSurfaceStyle
        let colorScheme: ColorScheme
        let edge: GlassPillGooShape.DropEdge
        let lean: GlassCircleDropLayout.Lean
        let circleOriginInCell: CGPoint
        let wellMode: WellMode
        let showVoiceTicks: Bool
        let isLocked: Bool
        let meetingAccentMix: Double
        let menuContent: GlassCircleMenuContent?
    }

    private struct GalleryBackdrop: View {
        let light: Bool
        let size: CGSize

        var body: some View {
            ZStack {
                if light {
                    Color(red: 0.93, green: 0.92, blue: 0.96)
                    RadialGradient(colors: [Color(red: 1, green: 0.85, blue: 0.8), .clear], center: UnitPoint(x: 0.9, y: 1.2), startRadius: 0, endRadius: 260)
                    RadialGradient(colors: [Color(red: 0.81, green: 0.86, blue: 1), .clear], center: UnitPoint(x: 0.1, y: -0.2), startRadius: 0, endRadius: 260)
                } else {
                    Color(red: 0.15, green: 0.137, blue: 0.13)
                    RadialGradient(colors: [Color(red: 0.85, green: 0.545, blue: 0.3), .clear], center: UnitPoint(x: 0.1, y: 1.2), startRadius: 0, endRadius: 260)
                    RadialGradient(colors: [Color(red: 0.37, green: 0.51, blue: 0.66), .clear], center: UnitPoint(x: 0.9, y: -0.2), startRadius: 0, endRadius: 260)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
    }

    private struct GalleryCellOverlay: View {
        let spec: GalleryCellSpec
        let cellSize: CGSize

        var body: some View {
            let palette = GlassPillPalette.resolve(surfaceStyle: spec.style, colorScheme: spec.colorScheme)
            let screenVF = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let circleRect = CGRect(x: spec.lean == .leading ? 120 : 1280, y: spec.edge == .above ? 120 : 760, width: 34, height: 34)
            let placement = spec.menuContent.map {
                GlassCircleDropLayout.placement(
                    menuSize: $0.size,
                    centred: $0.isCentred,
                    lean: spec.lean,
                    circleFrameOnScreen: circleRect,
                    visibleFrame: screenVF
                )
            }
            let blob = placement.map { GlassPillBlob.settled($0, progress: 1) }

            ZStack(alignment: .topLeading) {
                Color.clear

                ZStack {
                    wellAndTrack(palette: palette)
                        .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)
                        .background {
                            GlassPillSurface(
                                cornerRadius: GlassCircleMetrics.radius,
                                blob: blob,
                                style: spec.style,
                                margins: .circle,
                                edge: spec.edge
                            )
                        }
                        .overlay {
                            if case .vendor(_, true) = spec.wellMode {
                                Circle()
                                    .fill(
                                        RadialGradient(
                                            colors: [Color.white.opacity(0.28), .clear],
                                            center: UnitPoint(x: 0.66, y: 0.34),
                                            startRadius: 0,
                                            endRadius: 13
                                        )
                                    )
                                    .blendMode(.plusLighter)
                                    .clipShape(Circle())
                            }
                        }
                }
                .overlay(alignment: .topLeading) {
                    if let blob, let content = spec.menuContent {
                        GlassPillMenuHost(
                            blob: blob,
                            opacity: 1,
                            carriesSource: content.carriesVendorMark,
                            edge: spec.edge,
                            pillHeight: GlassCircleMetrics.diameter
                        ) {
                            GlassCircleMenuView(
                                content: content,
                                edge: spec.edge,
                                lean: spec.lean,
                                carriedVendor: nil
                            )
                        }
                        .frame(width: 0, height: 0, alignment: .topLeading)
                    }
                }
                .offset(x: spec.circleOriginInCell.x, y: spec.circleOriginInCell.y)
                .environment(\.glassPillPalette, palette)
                .environment(\.colorScheme, spec.colorScheme)

                Text(spec.label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(spec.colorScheme == .light ? Color.black.opacity(0.65) : Color.white.opacity(0.68))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            .frame(width: cellSize.width, height: cellSize.height)
            .clipped()
        }

        @ViewBuilder
        private func wellAndTrack(palette: GlassPillPalette) -> some View {
            ZStack {
                Circle()
                    .fill(palette.wellFill.shadow(.inner(color: palette.wellShadow, radius: 0.75, x: 0, y: 1)))
                Circle()
                    .strokeBorder(
                        LinearGradient(colors: [.white.opacity(0), palette.wellRim], startPoint: .center, endPoint: .bottom),
                        lineWidth: 0.5
                    )
            }
            .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)

            Canvas { graphics, size in
                let mid = CGPoint(x: size.width / 2, y: size.height / 2)

                if case .download(let p) = spec.wellMode {
                    let trackRect = CGRect(
                        x: mid.x - GlassCircleMetrics.trackRadius,
                        y: mid.y - GlassCircleMetrics.trackRadius,
                        width: GlassCircleMetrics.trackRadius * 2,
                        height: GlassCircleMetrics.trackRadius * 2
                    )
                    graphics.stroke(Path(ellipseIn: trackRect), with: .color(palette.progressTrack), lineWidth: 2)
                    var arc = Path()
                    arc.addArc(
                        center: mid,
                        radius: GlassCircleMetrics.trackRadius,
                        startAngle: .radians(-Double.pi / 2),
                        endAngle: .radians(-Double.pi / 2 + 2 * Double.pi * p),
                        clockwise: false
                    )
                    graphics.stroke(arc, with: .color(palette.progressFill), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }

                if spec.isLocked {
                    let trackRect = CGRect(
                        x: mid.x - GlassCircleMetrics.trackRadius,
                        y: mid.y - GlassCircleMetrics.trackRadius,
                        width: GlassCircleMetrics.trackRadius * 2,
                        height: GlassCircleMetrics.trackRadius * 2
                    )
                    graphics.stroke(Path(ellipseIn: trackRect), with: .color(palette.ink.opacity(0.22)), lineWidth: 1)
                }

                if spec.showVoiceTicks {
                    let accent = spec.meetingAccentMix > 0.5
                        ? GlassPillMeetingColors.systemAccent
                        : (spec.meetingAccentMix > 0 ? GlassPillMeetingColors.micAccent : SpeechModelVendor.nvidia.accent(for: palette))
                    for i in 0..<GlassCircleVoiceRingModel.tickCount {
                        let a = GlassCircleVoiceRingModel.angle(for: i)
                        let factor = 0.35 + 0.65 * abs(sin(Double(i) * 0.85 + 0.4))
                        let base = GlassCircleVoiceRingModel.baseWeight(for: i)
                        let len = GlassCircleMetrics.tickMinLength + (GlassCircleMetrics.tickMaxLength - GlassCircleMetrics.tickMinLength) * CGFloat(factor * base)
                        var ctx = graphics
                        ctx.translateBy(
                            x: mid.x + CGFloat(cos(a)) * GlassCircleMetrics.trackRadius,
                            y: mid.y + CGFloat(sin(a)) * GlassCircleMetrics.trackRadius
                        )
                        ctx.rotate(by: .radians(a))
                        let rect = CGRect(x: -len / 2, y: -1, width: len, height: 2)
                        let shape = Path(roundedRect: rect, cornerRadius: 1)
                        ctx.fill(shape, with: .color(palette.bar))
                        if factor * base > 0.55 {
                            let inner = max(0, (len - 2) / len)
                            ctx.fill(
                                shape,
                                with: .linearGradient(
                                    Gradient(stops: [
                                        .init(color: accent.opacity(0), location: inner),
                                        .init(color: accent.opacity(0.75), location: 1),
                                    ]),
                                    startPoint: CGPoint(x: rect.minX, y: 0),
                                    endPoint: CGPoint(x: rect.maxX, y: 0)
                                )
                            )
                        }
                    }
                }

                switch spec.wellMode {
                case .check(let emeraldRipple):
                    if emeraldRipple {
                        let r = GlassCircleSwirlEngine.wellRadius + 3.8
                        let rect = CGRect(x: mid.x - r, y: mid.y - r, width: r * 2, height: r * 2)
                        graphics.stroke(Path(ellipseIn: rect), with: .color(GlassPillMeetingColors.savedEmerald.opacity(0.45)), lineWidth: 1.5)
                    } else {
                        let r = GlassCircleSwirlEngine.wellRadius + 3.4
                        let rect = CGRect(x: mid.x - r, y: mid.y - r, width: r * 2, height: r * 2)
                        graphics.stroke(Path(ellipseIn: rect), with: .color(palette.ink.opacity(0.24)), lineWidth: 1.5)
                    }
                case .detectedMeeting(let angle):
                    let dots = GlassPillProcessingMark.resonantDots()
                    let phase = angle / (2 * Double.pi)
                    for (idx, dot) in dots.enumerated() {
                        if idx == 0 {
                            let r = GlassCircleSwirlEngine.rho0
                            graphics.stroke(
                                Path(ellipseIn: CGRect(x: mid.x - r, y: mid.y - r, width: r * 2, height: r * 2)),
                                with: .color(GlassPillMeetingColors.crimson),
                                lineWidth: 1
                            )
                        } else {
                            let lag = phase - Double(idx - 1) / 6.0
                            let behind = lag - lag.rounded(.down)
                            let op = 0.30 + 0.55 * pow(1 - behind, 2.2)
                            graphics.fill(
                                Path(ellipseIn: CGRect(x: mid.x + dot.centre.x - dot.radius, y: mid.y + dot.centre.y - dot.radius, width: dot.radius * 2, height: dot.radius * 2)),
                                with: .color(palette.ink.opacity(op))
                            )
                        }
                    }
                case .meetingStarting(let elapsed):
                    let dots = GlassCircleSwirlEngine.startingDotPoints(elapsed: elapsed)
                    for d in dots {
                        graphics.fill(
                            Path(ellipseIn: CGRect(x: mid.x + d.center.x - d.radius, y: mid.y + d.center.y - d.radius, width: d.radius * 2, height: d.radius * 2)),
                            with: .color(palette.ink.opacity(d.opacity))
                        )
                    }
                    let r0 = GlassCircleSwirlEngine.rho0
                    graphics.fill(
                        Path(ellipseIn: CGRect(x: mid.x - r0, y: mid.y - r0, width: r0 * 2, height: r0 * 2)),
                        with: .color(GlassPillMeetingColors.crimson.opacity(GlassCircleSwirlEngine.startingCenterOpacity(elapsed: elapsed, reduceMotion: false)))
                    )
                case .meetingIgnition(let elapsed):
                    if let ribbon = GlassCircleSwirlEngine.ignitionRibbon(elapsed: elapsed) {
                        let tail = ribbon.headAngle - ribbon.length
                        for s in 0..<24 {
                            let t0 = Double(s) / 24, t1 = Double(s + 1) / 24
                            var p = Path()
                            p.addArc(center: mid, radius: ribbon.radius, startAngle: .radians(tail + ribbon.length * t0), endAngle: .radians(tail + ribbon.length * t1), clockwise: false)
                            graphics.stroke(p, with: .color(GlassPillMeetingColors.crimson.opacity(0.95 * ((t0 + t1) / 2))), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        }
                    }
                    let rings = GlassCircleSwirlEngine.ignitionDotRings(elapsed: elapsed, theta0: 0.4, omega0: 2.2)
                    for g in rings.ghosts {
                        for d in g.dots {
                            graphics.fill(
                                Path(ellipseIn: CGRect(x: mid.x + d.center.x - d.radius, y: mid.y + d.center.y - d.radius, width: d.radius * 2, height: d.radius * 2)),
                                with: .color(palette.ink.opacity(d.opacity))
                            )
                        }
                    }
                    for d in rings.primary {
                        graphics.fill(
                            Path(ellipseIn: CGRect(x: mid.x + d.center.x - d.radius, y: mid.y + d.center.y - d.radius, width: d.radius * 2, height: d.radius * 2)),
                            with: .color(palette.ink.opacity(d.opacity))
                        )
                    }
                    let core = GlassCircleSwirlEngine.ignitionCoreState(elapsed: elapsed, startedFromStarting: true)
                    graphics.fill(
                        Path(ellipseIn: CGRect(x: mid.x - core.radius, y: mid.y - core.radius, width: core.radius * 2, height: core.radius * 2)),
                        with: .color(GlassPillMeetingColors.crimson)
                    )
                case .meetingWrapUp(let elapsed):
                    if let unspool = GlassCircleSwirlEngine.wrapUpUnspoolRibbon(elapsed: elapsed) {
                        var p = Path()
                        p.addArc(center: mid, radius: unspool.radius, startAngle: .radians(unspool.headAngle - unspool.length), endAngle: .radians(unspool.headAngle), clockwise: false)
                        graphics.stroke(p, with: .color(GlassPillMeetingColors.crimson.opacity(unspool.headAlpha)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                    let g = GlassPillProcessingMark.gather(from: 0, working: true, elapsed: max(0, elapsed - 0.12), reduceMotion: false, duration: 0.26)
                    let frame = GlassPillProcessingMark.frame(gather: g, angle: 0.8, steady: false)
                    for (idx, dot) in frame.dots.enumerated() where idx > 0 {
                        graphics.fill(
                            Path(ellipseIn: CGRect(x: mid.x + dot.centre.x - dot.radius, y: mid.y + dot.centre.y - dot.radius, width: dot.radius * 2, height: dot.radius * 2)),
                            with: .color(palette.ink.opacity(dot.opacity))
                        )
                    }
                    let core = GlassCircleSwirlEngine.wrapUpCoreState(elapsed: elapsed)
                    graphics.fill(
                        Path(ellipseIn: CGRect(x: mid.x - core.radius, y: mid.y - core.radius, width: core.radius * 2, height: core.radius * 2)),
                        with: .color(GlassPillMeetingColors.crimson.opacity(core.crimsonMix))
                    )
                default:
                    break
                }
            }
            .frame(width: GlassCircleMetrics.diameter, height: GlassCircleMetrics.diameter)

            switch spec.wellMode {
            case .resonant(let opacity):
                GlassCircleWellMarkSurface(vendor: .nvidia, gather: 1.0, palette: palette)
                    .opacity(opacity)
            case .vendor(let v, _):
                GlassCircleWellMarkSurface(vendor: v, gather: 0.0, palette: palette)
            case .processing(let angle):
                GlassCircleWellMarkSurface(vendor: .nvidia, gather: 1.0, chaseAngle: angle, palette: palette)
            case .check:
                MeetingSavedCheckmarkShape()
                    .stroke(palette.ink.opacity(0.92), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(width: 11, height: 11)
            case .hazard:
                GlassPillHazard()
            case .download:
                GlassCircleWellMarkSurface(vendor: .nvidia, gather: 1.0, palette: palette)
                    .opacity(0.62)
            case .dictatingInMeeting:
                let dots = GlassPillProcessingMark.resonantDots()
                Canvas { graphics, size in
                    let mid = CGPoint(x: size.width / 2, y: size.height / 2)
                    for (i, d) in dots.enumerated() {
                        graphics.fill(
                            Path(ellipseIn: CGRect(x: mid.x + d.centre.x - d.radius, y: mid.y + d.centre.y - d.radius, width: d.radius * 2, height: d.radius * 2)),
                            with: .color(i == 0 ? GlassPillMeetingColors.crimson : palette.ink.opacity(d.opacity))
                        )
                    }
                }
                .frame(width: GlassCircleMetrics.wellDiameter, height: GlassCircleMetrics.wellDiameter)
            case .meetingRecording:
                Circle()
                    .fill(GlassPillMeetingColors.crimson)
                    .frame(width: 8, height: 8)
                    .shadow(color: GlassPillMeetingColors.crimson.opacity(0.45), radius: 3)
            case .detectedMeeting, .meetingStarting, .meetingIgnition, .meetingWrapUp:
                EmptyView()
            }
        }
    }

    func testCaptureGlassCircleGallery() throws {
        guard let dir = ProcessInfo.processInfo.environment["RESONANT_GLASS_CIRCLE_GALLERY_DIR"] else {
            throw XCTSkip("set RESONANT_GLASS_CIRCLE_GALLERY_DIR to capture")
        }
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let stdCell = CGSize(width: 290, height: 210)
        let quadCell = CGSize(width: 340, height: 245)
        let listeningFrom = GlassPillListeningFrom.resolve(
            micName: "MacBook Pro Mic",
            captureMode: .onlineCall,
            systemDeviceName: "ZoomAudioDevice",
            detectedAppName: "Zoom",
            healthSubtype: nil,
            hasHealthWarning: false
        )

        let statesSpecs: [GalleryCellSpec] = [
            GalleryCellSpec(
                label: "1. Idle (0.62 ink)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .resonant(opacity: 0.62), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: nil
            ),
            GalleryCellSpec(
                label: "2. Hover · Maker Mark + Root Menu",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 34, y: 140),
                wellMode: .vendor(.nvidia, sheen: true), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .root(modelName: "Parakeet v3", vendor: .nvidia, micName: "MacBook Pro Mic", micFallback: false, holdHint: nil, meetingShortcut: nil, isFullMenu: false)
            ),
            GalleryCellSpec(
                label: "3. Listening (Locked + Live Words)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .resonant(opacity: 1.0), showVoiceTicks: true, isLocked: true, meetingAccentMix: 0,
                menuContent: .words("Glass Circle keeps every drop inside", isHint: false)
            ),
            GalleryCellSpec(
                label: "4. Processing (Clockwise 6-Dot Chase)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .processing(angle: 1.1), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .words("Transcribing…", isHint: true)
            ),
            GalleryCellSpec(
                label: "5. Done (Check + Ink Ripple)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .check(emeraldRipple: false), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: nil
            ),
            GalleryCellSpec(
                label: "6. Problem (Hazard + Fix Drop)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .hazard, showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .issue(GlassPillIssue(message: "Microphone access is off", solution: .init(label: "Open Settings", fix: .standard)))
            ),
            GalleryCellSpec(
                label: "7. Model Download (62% Track Arc)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .download(0.62), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .issue(GlassPillIssue(message: "Downloading Parakeet v3…", solution: nil, progress: 0.62))
            ),
            GalleryCellSpec(
                label: "8. Dictating During Meeting",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .dictatingInMeeting, showVoiceTicks: true, isLocked: true, meetingAccentMix: 0,
                menuContent: .words("Send summary to channel", isHint: false)
            ),
        ]

        let swirlSpecs: [GalleryCellSpec] = [
            GalleryCellSpec(
                label: "1. Meeting Detected (Auto-Start Off)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .detectedMeeting(angle: 1.0), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .issue(GlassPillIssue.makeDetectedMeeting(title: nil, appName: "Zoom", continuableTitle: nil))
            ),
            GalleryCellSpec(
                label: "2. Starting Orbit (Crimson Breathe)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .meetingStarting(elapsed: 0.55), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .meetingStarting
            ),
            GalleryCellSpec(
                label: "3. Ignition · Infall (220 ms)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .meetingIgnition(elapsed: 0.22), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: nil
            ),
            GalleryCellSpec(
                label: "4. Ignition · Banner (600 ms)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .meetingRecording, showVoiceTicks: true, isLocked: false, meetingAccentMix: 0.3,
                menuContent: .meetingBanner(isAuto: true, title: "Zoom", manager: nil)
            ),
            GalleryCellSpec(
                label: "5. Recording + Meeting Menu (233 × 93)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 34, y: 140),
                wellMode: .meetingRecording, showVoiceTicks: true, isLocked: false, meetingAccentMix: 0.85,
                menuContent: .meetingMenu(isPaused: false, isNotesOpen: true, listeningFrom: listeningFrom, manager: nil)
            ),
            GalleryCellSpec(
                label: "6. Wrap-up Unspool (320 ms)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .meetingWrapUp(elapsed: 0.32), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: nil
            ),
            GalleryCellSpec(
                label: "7. Meeting Saved (Emerald Ripple)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .check(emeraldRipple: true), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .meetingSaved(wordCount: 420)
            ),
            GalleryCellSpec(
                label: "8. Clear Light · Meeting Saved",
                style: .clear, colorScheme: .light, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 128, y: 140),
                wellMode: .check(emeraldRipple: true), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .meetingSaved(wordCount: 420)
            ),
        ]

        let quadSpecs: [GalleryCellSpec] = [
            GalleryCellSpec(
                label: "Bottom-Left · Rising Leading (Dark Glass)",
                style: .dark, colorScheme: .dark, edge: .above, lean: .leading,
                circleOriginInCell: CGPoint(x: 56, y: 174),
                wellMode: .vendor(.cohere, sheen: true), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .root(modelName: "Cohere Transcribe", vendor: .cohere, micName: "Yeti Stereo", micFallback: false, holdHint: nil, meetingShortcut: nil, isFullMenu: false)
            ),
            GalleryCellSpec(
                label: "Bottom-Right · Rising Trailing (Clear Dark)",
                style: .clear, colorScheme: .dark, edge: .above, lean: .trailing,
                circleOriginInCell: CGPoint(x: 250, y: 174),
                wellMode: .vendor(.qwen, sheen: true), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .root(modelName: "Qwen3 ASR", vendor: .qwen, micName: "AirPods Pro", micFallback: true, holdHint: nil, meetingShortcut: nil, isFullMenu: false)
            ),
            GalleryCellSpec(
                label: "Top-Left · Hanging Full Menu (Dark Glass)",
                style: .dark, colorScheme: .dark, edge: .below, lean: .leading,
                circleOriginInCell: CGPoint(x: 56, y: 20),
                wellMode: .vendor(.fluid, sheen: false), showVoiceTicks: false, isLocked: false, meetingAccentMix: 0,
                menuContent: .root(modelName: "Bark 3.0", vendor: .fluid, micName: "Studio Mic", micFallback: false, holdHint: nil, meetingShortcut: nil, isFullMenu: true)
            ),
            GalleryCellSpec(
                label: "Top-Right · Hanging Meeting Menu (Clear Light)",
                style: .clear, colorScheme: .light, edge: .below, lean: .trailing,
                circleOriginInCell: CGPoint(x: 250, y: 20),
                wellMode: .meetingRecording, showVoiceTicks: true, isLocked: false, meetingAccentMix: 0.3,
                menuContent: .meetingMenu(isPaused: false, isNotesOpen: false, listeningFrom: listeningFrom, manager: nil)
            ),
        ]

        try renderGallerySheet(specs: statesSpecs, cols: 4, rows: 2, cellSize: stdCell, outputPath: "\(dir)/sheet-states.png")
        try renderGallerySheet(specs: swirlSpecs, cols: 4, rows: 2, cellSize: stdCell, outputPath: "\(dir)/sheet-swirl.png")
        try renderGallerySheet(specs: quadSpecs, cols: 2, rows: 2, cellSize: quadCell, outputPath: "\(dir)/sheet-quadrants.png")
    }

    private func renderGallerySheet(
        specs: [GalleryCellSpec],
        cols: Int,
        rows: Int,
        cellSize: CGSize,
        outputPath: String
    ) throws {
        let totalSize = CGSize(width: cellSize.width * CGFloat(cols), height: cellSize.height * CGFloat(rows))
        let backGrid = VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { r in
                HStack(spacing: 0) {
                    ForEach(0..<cols, id: \.self) { c in
                        let idx = r * cols + c
                        let isLight = idx < specs.count ? specs[idx].colorScheme == .light : false
                        GalleryBackdrop(light: isLight, size: cellSize)
                    }
                }
            }
        }
        let frontGrid = VStack(spacing: 0) {
            ForEach(0..<rows, id: \.self) { r in
                HStack(spacing: 0) {
                    ForEach(0..<cols, id: \.self) { c in
                        let idx = r * cols + c
                        if idx < specs.count {
                            GalleryCellOverlay(spec: specs[idx], cellSize: cellSize)
                        } else {
                            Color.clear.frame(width: cellSize.width, height: cellSize.height)
                        }
                    }
                }
            }
        }

        // Attempt live macOS 26 window compositing + screencapture so real Liquid Glass refracts the backdrop.
        if let screen = NSScreen.screens.first {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let rect = NSRect(
                origin: CGPoint(x: screen.frame.minX + 60, y: screen.frame.maxY - 80 - totalSize.height),
                size: totalSize
            )
            let backWin = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            backWin.level = .screenSaver
            backWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            backWin.contentView = NSHostingView(rootView: backGrid)
            backWin.orderFrontRegardless()

            let frontWin = NonActivatingPillPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            frontWin.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            frontWin.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            frontWin.backgroundColor = .clear
            frontWin.isOpaque = false
            frontWin.hasShadow = false
            frontWin.contentView = NSHostingView(rootView: frontGrid)
            frontWin.orderFrontRegardless()

            RunLoop.main.run(until: Date().addingTimeInterval(0.75))

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = [
                "-x",
                "-R",
                "\(Int(rect.minX - screen.frame.minX)),\(Int(screen.frame.maxY - rect.maxY)),\(Int(totalSize.width)),\(Int(totalSize.height))",
                outputPath,
            ]
            try? task.run()
            task.waitUntilExit()
            frontWin.orderOut(nil)
            backWin.orderOut(nil)

            if task.terminationStatus == 0, FileManager.default.fileExists(atPath: outputPath) {
                return
            }
        }

        // Fallback if Screen Recording TCC permission is unavailable in headless runner: 2x ImageRenderer composite.
        let combined = ZStack {
            backGrid
            frontGrid
        }
        .frame(width: totalSize.width, height: totalSize.height)
        let renderer = ImageRenderer(content: combined)
        renderer.scale = 2.0
        renderer.isOpaque = true
        let cg = try XCTUnwrap(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: cg)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: outputPath))
    }
}

// MARK: - Memory whisper: the circle's own drop and its absorbing ring

extension GlassCircleTests {
    /// One prompt for every stage: a whisper that morphs or is hovered is
    /// still the same whisper (`MemoryWhisper.promptID`).
    fileprivate static let circleWhisperPromptID = UUID()

    fileprivate static func circleWhisper(isMorphed: Bool = true, isHovered: Bool = false) -> GlassPillWhisper {
        GlassPillWhisper(
            WordLearningPrompt(
                id: circleWhisperPromptID,
                kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")])
            ).whisper,
            isMorphed: isMorphed,
            isHovered: isHovered
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 3,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), description)
    }

    func testWhisperDropIsACentredOneRowDropLikeTheReadyBanner() {
        let resting = Self.circleWhisper()
        let content = GlassCircleMenuContent.whisper(resting)
        XCTAssertTrue(content.isCentred)
        XCTAssertFalse(content.carriesVendorMark)
        XCTAssertEqual(content.size, resting.size)
        XCTAssertEqual(content.size.height, GlassPillMetrics.height)
        XCTAssertEqual(content.size.height, GlassCircleMenuContent.modelReady(modelName: "Parakeet v3").size.height)

        XCTAssertEqual(content, .whisper(Self.circleWhisper()))
        XCTAssertNotEqual(content, .whisper(Self.circleWhisper(isHovered: true)))
        XCTAssertNotEqual(content, .whisper(Self.circleWhisper(isMorphed: false)))
        XCTAssertNotEqual(content, .modelReady(modelName: "Parakeet v3"))

        // Hover reveals Undo: the same row, wider.
        let hovered = GlassCircleMenuContent.whisper(Self.circleWhisper(isHovered: true))
        XCTAssertGreaterThan(hovered.size.width, content.size.width)
        XCTAssertEqual(hovered.size.height, content.size.height)

        // Quadrant-aware: it rises from a circle low on the screen and
        // hangs from one high on it.
        let visible = CGRect(x: 0, y: 40, width: 1440, height: 860)
        let low = GlassCircleGeometry.center(
            normalized: GlassCircleGeometry.normalized(for: .bottomCenter), visibleFrame: visible
        )
        let high = GlassCircleGeometry.center(
            normalized: GlassCircleGeometry.normalized(for: .topCenter), visibleFrame: visible
        )
        XCTAssertEqual(GlassCircleDropLayout.edge(circleCenter: low, visibleFrame: visible), .above)
        XCTAssertEqual(GlassCircleDropLayout.edge(circleCenter: high, visibleFrame: visible), .below)
        for center in [low, high] {
            let origin = GlassCircleGeometry.panelOrigin(forCircleCenter: center)
            let circle = GlassCircleGeometry.circleFrameOnScreen(panelOrigin: origin)
            let preferred = GlassCircleDropLayout.edge(circleCenter: center, visibleFrame: visible)
            XCTAssertEqual(
                GlassCircleDropLayout.resolvedEdge(
                    preferred: preferred,
                    menuHeight: content.size.height,
                    circleFrameOnScreen: circle,
                    visibleFrame: visible
                ),
                preferred,
                "one row always fits on the side it prefers"
            )
        }
    }

    func testCircleHoverModelOpensAWhisperByItselfAndResizesItInPlace() {
        let hover = GlassCircleHoverModel()
        hover.reduceMotion = true
        let spoken = GlassCircleMenuContent.whisper(Self.circleWhisper(isMorphed: false))
        let resolved = GlassCircleMenuContent.whisper(Self.circleWhisper())
        let hovered = GlassCircleMenuContent.whisper(Self.circleWhisper(isHovered: true))

        // Out by itself: no hover asked for it.
        hover.setResting(spoken)
        XCTAssertTrue(hover.isOpen)
        XCTAssertFalse(hover.isPinned)
        XCTAssertEqual(hover.activeContent, spoken)

        // 0.4 s: it resolves in the same drop.
        hover.setResting(resolved)
        XCTAssertTrue(hover.isOpen)
        XCTAssertEqual(hover.activeContent, resolved)
        XCTAssertNil(hover.outgoing, "a resize, not a second drop")

        // The pointer rests on it: held out, and Undo comes out in place.
        hover.pointerUpdated(insideKeepOpenRegion: true)
        hover.setResting(hovered)
        hover.resizeHeldWhisper(to: hovered)
        XCTAssertTrue(hover.isOpen)
        XCTAssertEqual(hover.activeContent, hovered)
        XCTAssertNil(hover.outgoing)
        // Only a whisper changing width is eased this way.
        hover.resizeHeldWhisper(to: .modelReady(modelName: "Parakeet v3"))
        XCTAssertEqual(hover.activeContent, hovered)

        // The prompt is gone: the drop flows back into the circle.
        hover.close()
        hover.setResting(nil)
        XCTAssertFalse(hover.isOpen)
    }

    func testPresentationKeepsTheCircleForAWhisperAndItsAbsorb() {
        let presentation = GlassCirclePresentationModel()
        XCTAssertNil(presentation.whisper)
        XCTAssertFalse(presentation.keepsOwnGlyph)
        XCTAssertFalse(presentation.hasActiveWorkOrOverlay)

        presentation.whisper = Self.circleWhisper()
        XCTAssertTrue(presentation.keepsOwnGlyph, "Resonant is speaking: its mark stays in the well")
        XCTAssertTrue(presentation.hasActiveWorkOrOverlay, "a circle hidden at rest comes out for it")

        // The drop is flowing back in and the ring going out.
        presentation.whisper = nil
        presentation.isWhisperSettling = true
        XCTAssertFalse(presentation.keepsOwnGlyph)
        XCTAssertTrue(presentation.hasActiveWorkOrOverlay)
        presentation.whisperAbsorbedAt = 100
        XCTAssertTrue(presentation.shouldAnimateCircleClock(at: 100))
        XCTAssertTrue(presentation.shouldAnimateCircleClock(at: 100 + GlassCircleMetrics.whisperRippleDuration))
        XCTAssertFalse(presentation.shouldAnimateCircleClock(at: 100 + GlassCircleMetrics.whisperRippleDuration + 0.2))

        presentation.isWhisperSettling = false
        presentation.whisperAbsorbedAt = nil
        XCTAssertFalse(presentation.hasActiveWorkOrOverlay)
        XCTAssertFalse(presentation.shouldAnimateCircleClock(at: 100.1))
    }

    func testAbsorbedWhisperSendsOneInkRingFromTheWellToTheRim() throws {
        XCTAssertEqual(GlassCircleMetrics.whisperRippleDuration, 0.42, accuracy: 0.0001)
        XCTAssertEqual(GlassCircleMetrics.whisperRippleAlpha, 0.35, accuracy: 0.0001)
        XCTAssertEqual(GlassCircleMetrics.whisperRippleLineWidth, 1.5, accuracy: 0.0001)

        XCTAssertNil(GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: -0.001))
        XCTAssertNil(GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: 0.4201))

        let start = try XCTUnwrap(GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: 0))
        XCTAssertEqual(start.radius, 10.5, accuracy: 0.0001)
        XCTAssertEqual(start.alpha, 0.35, accuracy: 0.0001)
        XCTAssertEqual(start.lineWidth, 1.5, accuracy: 0.0001)
        XCTAssertFalse(start.isEmerald, "monochrome ink, never the meeting's green")

        let end = try XCTUnwrap(GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: 0.42))
        XCTAssertEqual(end.radius, 17, accuracy: 0.0001)
        XCTAssertEqual(end.alpha, 0, accuracy: 0.0001)

        var lastRadius = 0.0
        var lastAlpha = 1.0
        for step in 0...42 {
            let ring = try XCTUnwrap(GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: min(Double(step) * 0.01, 0.42)))
            XCTAssertGreaterThanOrEqual(ring.radius, lastRadius)
            XCTAssertLessThanOrEqual(ring.alpha, lastAlpha)
            XCTAssertGreaterThanOrEqual(ring.radius, 10.5 - 0.0001)
            XCTAssertLessThanOrEqual(ring.radius, 17 + 0.0001, "never past the circle's rim")
            XCTAssertFalse(ring.isEmerald)
            lastRadius = ring.radius
            lastAlpha = ring.alpha
        }
        XCTAssertEqual(
            GlassCircleSwirlEngine.whisperAbsorbRipple(elapsed: 0.2),
            GlassCircleSwirlEngine.ripple(elapsed: 0.2, duration: 0.42, startAlpha: 0.35, lineWidth: 1.5, isEmerald: false)
        )
        // The ring has left before the circle lets go of the absorb.
        XCTAssertLessThan(
            MemoryWhisperTimeline.pulseDelay + GlassCircleMetrics.whisperRippleDuration,
            MemoryWhisperTimeline.absorbTail
        )
    }

    func testDesiredDropPrefersAMenuYouOpenedOverAWhisper() async throws {
        try await withSavedIndicatorSettings { _ in
            let root = try makeTempDirectory("GlassCircleWhisperDrop")
            defer { try? FileManager.default.removeItem(at: root) }
            let appState = await makeIsolatedAppState(root: root)
            defer { appState.shutdown() }

            let presentation = GlassCirclePresentationModel()
            let whisper = Self.circleWhisper()
            presentation.whisper = whisper
            XCTAssertEqual(presentation.desiredDropContent(appState: appState), .whisper(whisper))

            // It comes out by itself, as a resting drop.
            presentation.syncHoverLifecycle(appState: appState, reduceMotion: true)
            XCTAssertTrue(presentation.hoverModel.isOpen)
            XCTAssertFalse(presentation.hoverModel.isPinned)
            XCTAssertEqual(presentation.hoverModel.activeContent, .whisper(whisper))

            // Hover: the held drop widens for Undo.
            let hovered = Self.circleWhisper(isHovered: true)
            presentation.hoverModel.pointerUpdated(insideKeepOpenRegion: true)
            presentation.whisper = hovered
            presentation.syncHoverLifecycle(appState: appState, reduceMotion: true)
            XCTAssertEqual(presentation.hoverModel.activeContent, .whisper(hovered))

            // A dictation takes the circle back.
            presentation.renderedState = .recording(mode: .dictation, level: 0, elapsed: 0)
            XCTAssertNotEqual(presentation.desiredDropContent(appState: appState), .whisper(hovered))
            presentation.renderedState = .idle

            // The "is ready" banner and a menu you opened come first.
            presentation.modelReadyBannerName = "Parakeet v3"
            XCTAssertEqual(presentation.desiredDropContent(appState: appState), .modelReady(modelName: "Parakeet v3"))
            presentation.modelReadyBannerName = nil
            presentation.dropMode = .fullMenu
            guard case .root? = presentation.desiredDropContent(appState: appState) else {
                return XCTFail("a menu you opened outranks a whisper")
            }
        }
    }

    func testControllerShowsACircleWhisperNativelyAndRipplesOnAbsorb() async throws {
        try await withSavedIndicatorSettings { settings in
            let root = try makeTempDirectory("GlassCircleWhisperController")
            defer { try? FileManager.default.removeItem(at: root) }
            // A whisper follows a dictation, so a model is loaded: the circle
            // only comes out once the overlay is ready for presentation.
            let loaded = StubCircleTranscriber(id: "parakeet-tdt-0.6b-v3", displayName: "Parakeet v3", downloaded: true, loaded: true)
            let registry = ModelRegistry(
                adapters: [loaded],
                captureAnalytics: { _, _ in },
                diskSpaceCheck: { _ in }
            )
            let appState = await makeIsolatedAppState(root: root, modelRegistry: registry)
            defer { appState.shutdown() }

            settings.dictationIndicatorStyle = .bottomPill
            settings.bottomPillLayout = .glass
            settings.glassCircleEnabled = true
            // With the circle on screen, the bottom pill routes to it.
            XCTAssertEqual(
                LearningPromptSurfaceRouter.resolve(
                    style: settings.dictationIndicatorStyle,
                    notchHidden: settings.notchHidden,
                    glassCircleEnabled: settings.glassCircleEnabled && settings.bottomPillLayout == .glass
                ),
                .glassCircle
            )

            let coordinator = appState.notchCoordinator
            coordinator.learningWhisperAbsorbTail = 1.5
            let controller = GlassCircleController(coordinator: coordinator, appState: appState)
            controller.setup()
            defer { controller.teardown() }
            let presentation = controller.presentationModelForTesting
            XCTAssertNil(presentation.whisper)

            let prompt = WordLearningPrompt(
                kind: .autoLearned(pairs: [WordLearningPair(spoken: "grafanna", written: "Grafana")]),
                duration: WordLearningPrompt.passiveWhisperDuration
            )
            coordinator.presentLearningPrompt(
                prompt,
                on: .glassCircle,
                countdown: WordLearningCountdown(duration: prompt.duration)
            )
            XCTAssertTrue(coordinator.showsLearningPromptInGlassCircle)
            XCTAssertFalse(coordinator.showsLearningPromptInFloatingPopover, "not the popover fallback")

            await waitUntil("the circle takes the whisper as its own drop") {
                presentation.whisper?.whisper.promptID == prompt.id
            }
            XCTAssertEqual(presentation.whisper?.whisper.lead, "grafanna")
            XCTAssertEqual(presentation.whisper?.whisper.text, "Grafana")
            XCTAssertTrue(controller.isPanelVisibleForTesting)
            await waitUntil("the drop is out") {
                if case .whisper? = presentation.hoverModel.activeContent { return presentation.hoverModel.isOpen }
                return false
            }
            await waitUntil("the spoken form resolves into the written one") {
                presentation.whisper?.isMorphed == true
            }

            // Hover holds it and brings out Undo.
            coordinator.setLearningPromptHovered(true)
            await waitUntil("Undo comes out under the pointer") {
                presentation.whisper?.actions == [.undo]
            }
            coordinator.setLearningPromptHovered(false)

            // Kept: the drop goes back in and one ink ring leaves the well.
            coordinator.clearLearningPrompt(exit: .absorb)
            await waitUntil("the whisper is absorbed") {
                presentation.whisper == nil && presentation.isWhisperSettling
            }
            XCTAssertNotNil(presentation.whisperAbsorbedAt)
            XCTAssertTrue(presentation.hasActiveWorkOrOverlay)

            // Taken back: it only recedes.
            coordinator.presentLearningPrompt(
                prompt,
                on: .glassCircle,
                countdown: WordLearningCountdown(duration: prompt.duration)
            )
            await waitUntil("a new whisper replaces the absorb") {
                presentation.whisper != nil && !presentation.isWhisperSettling
            }
            XCTAssertNil(presentation.whisperAbsorbedAt)
            coordinator.clearLearningPrompt(exit: .recede)
            await waitUntil("the drop recedes") {
                presentation.whisper == nil && presentation.isWhisperSettling
            }
            XCTAssertNil(presentation.whisperAbsorbedAt, "no ring for a learning that was taken back")
        }
    }
}
